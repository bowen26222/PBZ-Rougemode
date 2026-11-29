local Native = require('Native')
local Locale = require('Locale')
local Rng = require('Rng')
local BattleMusic = {}
BattleMusic.__index = BattleMusic
local fade_seconds = 2.0 -- Original BP_PlayerAudioComponent ClearMusic duration.

function BattleMusic.new(player, config, seed)
    return setmetatable({player = player, config = config, rng = Rng.new(seed),
        subsystem = Native.subsystem(player, '/Script/ProjectPBZ.MusicSubsystem')}, BattleMusic)
end

function BattleMusic:mob_track()
    -- Cosmetic draws must not change enemy, spawn-location, or shop randomness.
    return self.config.mobs[self.rng:integer(#self.config.mobs)]
end

function BattleMusic:boss_track(id)
    return self.config.bosses[id] or self:mob_track()
end

function BattleMusic:play(track)
    local event, state = Native.load_object(track.event), Native.load_object(track.state)
    assert(event:IsA('/Script/AkAudio.AkAudioEvent') and state:IsA('/Script/AkAudio.AkStateValue'),
        Locale.text('战斗音乐配置必须引用原生 AkAudioEvent / AkStateValue',
            'Battle music must reference native AkAudioEvent / AkStateValue assets'))
    -- The gameplay-disable flag has no reflected getter. Force this track
    -- without borrowing a global mute flag whose prior value we cannot restore.
    self.held = true
    -- No delayed callbacks or tick-loop replay; native settings/mix remain intact.
    self.subsystem:PlayMusicAndSetState(event, state, 1, true)
end

function BattleMusic:stop(restore_scene)
    if not self.held then return end
    if not Native.valid(self.subsystem) then
        self.held = nil
        return
    end
    self.subsystem:ClearMusic(fade_seconds, true, false)
    self.held = nil
    if restore_scene then
        self.subsystem:UpdateGameplayMusicWithDelay(fade_seconds)
    end
end

return BattleMusic
