local root = assert(debug.getinfo(1, "S").source:match("^@(.+)[/\\]Scripts[/\\]main%.lua$"))
local sdk = dofile(root .. "/SDK/TrueGearSDK.lua")
local json = dofile(root .. "/SDK/json.lua")
local function readJson(path)
    local file = assert(io.open(root .. "/" .. path, "rb"))
    local bytes = file:read("*a")
    file:close()
    return json.decode(bytes)
end

local catalog = readJson("event-contract.json")
local effects = {}
for _, event in ipairs(catalog.events) do
    local name = event.name
    local effect = readJson("Effects/" .. name .. ".asset_json")
    assert(effect.uuid == name and effect.name == name and #effect.tracks > 0, name)
    effects[name] = effect
end
local PlayAngle = dofile(root .. "/Scripts/angle.lua")(sdk, effects)

-- Keep diagnostics out of the event stream. Repeated identical errors are suppressed.
local diagnostics = {}
local function report(key, value)
    -- A failed hook may return borrowed userdata. Never invoke its __tostring.
    local kind = type(value)
    if kind ~= "string" then value = "Lua error (" .. kind .. ")" end
    if diagnostics[key] == value then return end
    diagnostics[key] = value
    local file = io.open(root .. "/errors.log", "a")
    if file then
        file:write(os.date("%Y-%m-%d %H:%M:%S "), key, " ", value, "\n")
        file:close()
    end
end

-- Log the trigger once, even if the Player is offline or playback expires.
local queue, ready = {}, false
local function emit(name, reason, direction)
    local detail = ""
    if direction then
        local angle = (math.floor(direction.angle * 100 + 0.5) % 36000) / 100
        detail = (" angle=%.2f vertical=%.3f"):format(angle, direction.vertical)
    elseif name == "LeftHandMelee" or name == "RightHandMelee" then
        detail = " source=" .. reason
    elseif name == "PlayerHeal" or name == "MaxHealthGain" or name == "ArmorGain" then
        detail = " " .. reason
    elseif name == "PlayerDamageUnknown" or name == "ArmorHitUnknown" or name == "ArmorBreak" then
        detail = " angle=unknown"
    end
    print("[MGSVR_TrueGear] " .. name .. detail .. "\n")
    if not ready then return end
    if #queue >= 32 then table.remove(queue, 1) end
    queue[#queue + 1] = {name = name, time = os.clock(), direction = direction}
end

local initialized, nextPoll = false, 0
local function pump()
    local now = os.clock()
    if now >= nextPoll then
        nextPoll = now + 1
        if not initialized then
            local ok, err = sdk.init("1931240", "MOTHERGUNSHIP FORGE")
            if not ok then error(err or "bridge init failed") end
            initialized = true
        end
        ready = sdk.get_status()
    end
    local batch = queue
    queue = {}
    for _, item in ipairs(batch) do
        if ready and os.clock() - item.time <= 0.25 then
            local sent, err
            if item.direction then
                sent, err = PlayAngle(item.name, item.direction.angle, item.direction.vertical)
            else
                sent, err = sdk.play_effect_by_content(effects[item.name])
            end
            if not sent then
                ready = false
                report("send", err)
            end
        end
    end
end

LoopAsync(15, function()
    local ok, err = pcall(pump)
    if not ok then
        ready = false
        report("SDK error", err)
    end
    return false
end)

local function address(obj)
    if obj and obj:IsValid() then return obj:GetAddress() end
end

local function guarded(key, fn, ...)
    local ok, err = pcall(fn, ...)
    if not ok then report(key, err) end
end


local shotModule = dofile(root .. "/Scripts/shots.lua")
local hands = dofile(root .. "/Scripts/hands.lua")(address, emit, shotModule, report)
local vitals = dofile(root .. "/Scripts/vitals.lua")(address, emit)
local progress = dofile(root .. "/Scripts/progress.lua")(address, emit)
local player = {}

local function reset()
    player = {}
    hands.reset()
    vitals.reset()
    progress.reset()
    -- Travel and victory may be followed by LoadMap before the worker runs.
    local final = {}
    for _, item in ipairs(queue) do
        if item.name == "RoomTravel" or item.name == "MissionVictory" then
            final[#final + 1] = item
        end
    end
    queue = final
end

local function tick(context, delta)
    local pawn = context:get()
    local id = address(pawn)
    if not id then return end
    local controller = pawn.Controller
    if not address(controller) or not controller:IsLocalPlayerController()
        or address(controller.Pawn) ~= id then
        if player.id == id then reset() end
        return
    end
    local owner = address(controller)
    if player.id ~= id or player.owner ~= owner then
        reset()
        player.id, player.owner = id, owner
    end
    local dash = pawn.IsDashing
    if dash and player.dash == false then emit("PlayerDash", "dash started") end
    player.dash = dash
    local dt = math.max(0, math.min(delta:get(), 0.25))
    local state = controller.PlayerState
    guarded("vitals", vitals.sample, pawn, state, dt)
    guarded("progress", progress.sample, pawn, controller, state, dt)
    guarded("melee", hands.beginFrame, controller)
    guarded("left", hands.sample, "Left", pawn.LeftController)
    guarded("right", hands.sample, "Right", pawn.RightController)
end

local tickPath = "/Game/VR/Blueprints/Characters/Player/BP_MVR_PlayerCharacter.BP_MVR_PlayerCharacter_C:ReceiveTick"
local hapticPath = "/Script/MGSVR.MVRMotionControllerActor:PlayHapticEffect"
local hooks = {}
local function bind(path, callback)
    -- Animation blueprints can appear before their script functions are linked.
    if not player.id and path:find("/Game/VR/Crafting/Parts/Barrels/", 1, true) == 1 then return end
    local id = address(StaticFindObject(path))
    if not id then hooks[path] = nil; return end
    if hooks[path] and hooks[path].id == id then return end
    local pre, post = RegisterHook(path, function(...)
        guarded(path, callback, ...)
    end)
    hooks[path] = {id=id, pre=pre, post=post}
end

local targets = {[tickPath] = tick, [hapticPath] = hands.haptic}
for _, group in ipairs({hands.hooks, vitals.hooks, progress.hooks}) do
    for path, callback in pairs(group) do
        assert(not targets[path], path)
        targets[path] = callback
    end
end

RegisterLoadMapPreHook(function() reset() end)
-- Bind from EngineTick, outside hook iteration. The SDK worker must never
-- push callbacks onto the Lua stack used by running game hooks.
local bindingLoop
bindingLoop = LoopInGameThreadWithDelay(1500, function()
    if not bindingLoop then return end
    for path, callback in pairs(targets) do
        guarded("bind " .. path, bind, path, callback)
    end
end)
ModRef.OnUnload = function()
    local handle = bindingLoop
    bindingLoop = nil
    if handle then CancelDelayedAction(handle) end
end
