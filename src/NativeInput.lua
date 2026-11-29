local NativeInput = {}
local click_path = '/Script/CommonUI.CommonButtonGroupBase:OnHandleButtonBaseClicked'
local click_routes = {}
local watching

function NativeInput.watch(group, receive)
    if not watching then
        -- AddWidget binds this exact receiver for the real CommonUI click
        -- broadcast, whichever device produced it. No Lua delegate marshaling.
        RegisterHook(click_path, function(context, clicked)
            local receiver = context:get()
            local route = click_routes[receiver:GetAddress()]
            if route then route(clicked:get()) end
        end)
        watching = true
    end
    local address = group:GetAddress()
    assert(not click_routes[address], 'Native button group already has an input owner')
    click_routes[address] = receive
    return function()
        if click_routes[address] == receive then click_routes[address] = nil end
    end
end

return NativeInput
