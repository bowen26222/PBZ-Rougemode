local source = debug.getinfo(1, 'S').source:gsub('^@', ''):gsub('\\', '/')
local mod_directory = assert(source:match('^(.*)/Scripts/main%.lua$'), 'Mod must be installed under Scripts/main.lua')
local MenuEntry = require('MenuEntry')
local Native = require('Native')
local Locale = require('Locale')
local Run = require('Run')
local Gm = require('Gm')
local ModeUI = require('ModeUI')
local isolated = Run.is_isolated_process()
local pending, run
local failed_menu, launch_serial = nil, 0

local function quoted_path(path)
    assert(not path:find('[%z\r\n"&|<>^%%!]'), 'Unsupported shell character in installation path')
    return '"' .. path:gsub('/', '\\') .. '"'
end

local function show_error(button, message)
    print('[PBZRogue] Mode entry refused: ' .. tostring(message) .. '\n')
    if Native.valid(button) then
        button:SetButtonText(Native.text(Locale.text('无尽修炼：启动失败（查看 UE4SS 日志）', 'Endless Trials: launch failed (see UE4SS log)')))
        button:SetIsEnabled(true)
    end
end

local function launch_isolated(context, button)
    if pending then return end
    local project = Native.name(Native.cdo('/Script/Engine.Default__KismetSystemLibrary'):GetProjectDirectory()):gsub('\\', '/')
    local game_root = assert(project:match('^(.*)/ProjectPBZ/$'), 'Unexpected native project directory')
    local launcher = game_root .. '/Launch-Endless-Trials.exe'
    local file = assert(io.open(launcher, 'rb'), 'Launch-Endless-Trials.exe is missing from the game root; reinstall the complete mod package')
    file:close()
    launch_serial = launch_serial + 1
    local status_path = mod_directory .. '/launch-status-' .. os.time() .. '-' .. launch_serial .. '.txt'
    local command = 'start "" /b ' .. quoted_path(launcher) .. ' -GameRoot ' .. quoted_path(game_root)
        .. ' -WaitForGameExit -ReadyFile ' .. quoted_path(status_path)
        .. ' -Language ' .. Locale.language()
    local ok, _, code = os.execute(command)
    assert(ok and (code == nil or code == 0), 'Cannot start Launch-Endless-Trials.exe; check the installation and security software')
    pending = {context = context, button = button, started = os.time(), status_path = status_path}
    if Native.valid(button) then
        button:SetIsEnabled(false)
        button:SetButtonText(Native.text(Locale.text('无尽修炼：准备重启游戏（独立存档）…', 'Endless Trials: preparing to restart (isolated save)...')))
    end
end

local function cancel_pending(message)
    local file = assert(io.open(pending.status_path .. '.cancel', 'wb'), 'Cannot cancel pending launcher')
    file:write('cancelled'); file:close()
    show_error(pending.button, message)
    pending = nil
end

local function update_pending()
    local file = io.open(pending.status_path, 'rb')
    if file then
        local state, detail = file:read('*l'), file:read('*a')
        file:close()
        if state == 'ready' then
            if not Native.valid(pending.context) then cancel_pending('World changed before profile switch'); return end
            if not pending.quitting then
                pending.quitting = true
                print('[PBZRogue] Isolated profile prepared: ' .. detail .. '\n')
                Native.cdo('/Script/Engine.Default__KismetSystemLibrary'):QuitGame(
                    pending.context, Native.controller(pending.context), 0, false)
            end
            return
        elseif state == 'error' then
            show_error(pending.button, detail)
            pending = nil
            return
        end
    end
    if os.time() - pending.started > 30 then
        cancel_pending('Independent launcher readiness timed out; check Launch-Endless-Trials.exe in the game root and whether security software blocked it')
    end
end

if isolated then
    ModeUI.setup()
    -- First playable world can be ServerCheck, not the title. Request arena
    -- travel as soon as the native prerequisites exist, without menu input.
    local deadline = os.time() + 180
    local presentation_configured = false
    local startup
    local saves_class = Native.load_class('/Script/ProjectPBZ.PBZSaveLoadSubsystem')
    startup = LoopInGameThreadWithDelay(0, function()
        local ok, message = xpcall(function()
            local instance = FindFirstOf('PBZGameInstance')
            if Native.valid(instance) then
                local gameplay = Native.cdo('/Script/Engine.Default__GameplayStatics')
                local controller = gameplay:GetPlayerController(instance, 0)
                local pbz = Native.cdo('/Script/ProjectPBZ.Default__PBZBlueprintFunctionLibrary')
                if Native.valid(controller) and pbz:IsGameWorld(controller)
                    and Native.same(gameplay:GetGameInstance(controller), instance)
                    and Native.valid(Native.cdo('/Script/CommonGame.Default__CommonUIExtensions'):GetLocalPlayerFromController(controller)) then
                    if not presentation_configured then
                        ModeUI.configure_startup(controller)
                        presentation_configured = true
                    end
                    local library = Native.cdo('/Script/Engine.Default__SubsystemBlueprintLibrary')
                    local saves = library:GetGameInstanceSubsystem(controller, saves_class)
                    if Native.valid(saves) and saves:IsSummaryCacheReady() then
                        run = Run.new(mod_directory)
                        print('[PBZRogue] Direct startup from ' .. Native.name(gameplay:GetCurrentLevelName(controller, true)) .. '\n')
                        run:begin(controller)
                        CancelDelayedAction(startup)
                        return
                    end
                end
            end
            assert(os.time() < deadline, 'No live local world with an initialized native save index')
        end, debug.traceback)
        if not ok then
            CancelDelayedAction(startup)
            show_error(nil, message)
            if run then pcall(run.fail, run, message) end
        end
    end)
end

-- Keep Lua execution on the game thread. The pinned loader does not serialize
-- async enqueueing against execution of callbacks on its shared hook Lua state.
LoopInGameThreadWithDelay(250, function()
    if pending then
        local ok, message = pcall(update_pending)
        if not ok then show_error(pending and pending.button, message) end
        return
    end
    local dispatched, result = xpcall(MenuEntry.dispatch_pending, debug.traceback)
    if not dispatched then show_error(nil, result); return end
    if result then return end
    if isolated and run and run.phase ~= 'menu' and run.phase ~= 'resume_ready' then
        local gm_ok, gm_message = pcall(Gm.tick, run)
        if not gm_ok then print('[PBZRogue] GM menu error: ' .. tostring(gm_message) .. '\n') end
    end
    if isolated then
        if not run then return end
        local ok, message = xpcall(function() run:tick(run.instance) end, debug.traceback)
        if not ok then
            local displayed, display_error = pcall(run.fail, run, message)
            if not displayed then print('[PBZRogue] Failure display: ' .. tostring(display_error) .. '\n') end
        end
    end
    if isolated and not run.returned_to_menu then return end
    local menu = FindFirstOf('WB_StartMenu_V2_C')
    if not Native.valid(menu) or not menu:IsActivated() then return end
    if failed_menu == menu:GetAddress() then return end
    local ok, message = pcall(function()
        if isolated then
            local button
            button = MenuEntry.install(menu, function(active_menu)
                if run.phase ~= 'menu' then return end
                local entered, message = pcall(run.resume_from_menu, run, active_menu)
                if not entered then show_error(button, message) end
            end)
            if run.phase == 'menu' then
                local resume = run.saves:has_checkpoint()
                button:SetButtonText(Native.text(resume and Locale.text('无尽修炼 · 继续独立存档', 'Endless Trials · Resume Isolated Save') or Locale.text('无尽修炼 · 独立新局', 'Endless Trials · New Isolated Run')))
            end
        else
            local button
            button = MenuEntry.install(menu, function(active_menu)
                local entered, error_message = pcall(function()
                    launch_isolated(active_menu, button)
                end)
                if not entered then show_error(button, error_message) end
            end)
        end
    end)
    if not ok then
        failed_menu = menu:GetAddress()
        show_error(nil, message)
        if run then pcall(run.fail, run, message) end
    end
end)
