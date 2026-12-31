-- Only the local pawn tick supplies identities. Never retain UE callback objects.
local pawnPath = "/Game/VR/Blueprints/Characters/Player/BP_MVR_PlayerCharacter.BP_MVR_PlayerCharacter_C:"
local controllerPath = "/Game/VR/Blueprints/GameFramework/BP_MVR_PlayerController.BP_MVR_PlayerController_C:"
local statePath = "/Game/VR/Blueprints/GameFramework/BP_MVR_PlayerState.BP_MVR_PlayerState_C:"

return function(address, emit)
    local pawnId, controllerId, stateId
    local previous, active, room, traveling, ended, roomPoll, wave

    local function newMission()
        previous, active = {}, {}
        room, traveling, ended, roomPoll = nil, false, false, 0
        wave = nil
    end

    local function reset()
        pawnId, controllerId, stateId = nil, nil, nil
        newMission()
    end
    reset()

    local function matches(context, expected)
        return expected ~= nil and address(context:get()) == expected
    end

    -- /Script/MGSVR.EMVRRoomState. A first snapshot may be a late join.
    local function updateRoom(nextRoom)
        if type(nextRoom) ~= "number" or nextRoom == room then return end
        local old = room
        room = nextRoom
        if room == 0 or room == 1 or room == 2 then traveling = false end
        if old == 2 and room == 3 then
            emit("RoomCleared", "Combat -> Cleared")
        elseif old == 3 and room == 4 then
            emit("RoomReward", "Cleared -> RewardCollected")
        end
    end

    local function increased(field, value)
        local old = previous[field]
        previous[field] = value
        return type(old) == "number" and type(value) == "number" and old >= 0 and value > old
    end

    local function sample(pawn, controller, state, dt)
        local p, c, s = address(pawn), address(controller), address(state)
        if p ~= pawnId or c ~= controllerId then
            reset()
            pawnId, controllerId = p, c
        end
        if s ~= stateId then
            stateId, previous, active = s, {}, {}
        end
        if not p or not c then return end

        -- The replicated state also covers clients that miss the Blueprint notification.
        roomPoll = roomPoll - (dt or 0)
        if roomPoll <= 0 and controller.GetWorld then
            roomPoll = 0.1
            local world = controller:GetWorld()
            local game = address(world) and world.GameState
            if address(game) then updateRoom(game.CurrentRoomState) end
        end
        if not s or traveling or ended then return end

        local money, xp, rank, charges = state.Money, state.XP, state.Rank, state.PartUpgradeCharges
        if increased("Money", money) then emit("MoneyGain", "Money=" .. money) end
        local gainedXP = increased("XP", xp)
        if increased("Rank", rank) then
            emit("RankUp", "Rank=" .. rank)
        elseif gainedXP then
            emit("ExperienceGain", "XP=" .. xp)
        end
        if increased("PartUpgradeCharges", charges) then
            emit("UpgradeChargeGain", "PartUpgradeCharges=" .. charges)
        end
    end

    local hooks = {}
    hooks[controllerPath .. "Client_OnItemPurchased"] = function(context, pedestal, purchaser)
        if matches(context, controllerId) and address(purchaser:get()) == pawnId and address(pedestal:get()) then
            emit("Purchase", "local shop purchase")
        end
    end
    hooks[controllerPath .. "Client_StartDangerRoomCountdown"] = function(context, number)
        if not matches(context, controllerId) then return end
        local nextWave = number:get()
        if type(nextWave) == "number" and nextWave >= 0 and nextWave ~= wave then
            wave = nextWave
            emit("DangerWave", "countdown wave=" .. wave)
        end
    end
    -- Restoring saved values can happen after the first local tick.
    for _, field in ipairs({"Money", "XP", "Rank", "PartUpgradeCharges"}) do
        hooks[statePath .. "Initialize" .. field] = function(context)
            if matches(context, stateId) then previous[field] = nil end
        end
    end
    hooks[pawnPath .. "OnRoomStateChanged"] = function(context, newState)
        if matches(context, pawnId) then updateRoom(newState:get()) end
    end
    hooks[controllerPath .. "OnLoadingNextRoom"] = function(context)
        if traveling or ended or not matches(context, controllerId) then return end
        traveling, previous = true, {}
        emit("RoomTravel", "OnLoadingNextRoom")
    end
    hooks[controllerPath .. "Client_StartNewMission"] = function(context)
        if matches(context, controllerId) then newMission() end
    end
    hooks[controllerPath .. "Client_EndMission"] = function(context, completed)
        if ended or not matches(context, controllerId) then return end
        ended = true
        if completed:get() == true then emit("MissionVictory", "Completed=true") end
    end
    hooks[pawnPath .. "ExecuteStomp"] = function(context)
        -- RetriggerStomp can execute a second real pulse. Listen only to execution.
        if matches(context, pawnId) then emit("PlayerStomp", "ExecuteStomp") end
    end
    hooks[statePath .. "ActivateTimedEffect"] = function(context, effectName, isActive)
        if not matches(context, stateId) then return end
        local name = effectName:get():ToString()
        local enabled = isActive:get()
        if name == "" or name == "None" or type(enabled) ~= "boolean" then return end
        if enabled == (active[name] == true) then return end
        active[name] = enabled or nil
        if enabled then emit("PowerUp", name) end
    end

    return {reset = reset, sample = sample, hooks = hooks}
end
