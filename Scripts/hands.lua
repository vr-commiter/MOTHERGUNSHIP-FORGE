-- Keep only addresses and scalar state between game-thread callbacks.
return function(address, emit, shotModule, report)
    local hands = {}
    local hintGap = 0.100
    local repeatGap, pairGap = 0.180, 0.350
    local localController, unassignedHit
    local routes = {
        MVR_Haptics_Gun_PartChanged = "PartChanged",
        MVR_Haptics_Hand_PartUpgradeMode = "UpgradeMode",
        MVR_Haptics_MeleeFistHit = "Melee",
        MVR_Haptics_Gun_MeleeHit = "Melee",
        MVR_Haptics_AmmoCanisterDepleted = "EnergyEmpty"
    }
    local order = {
        "Interact", "Magnet", "PartChanged", "UpgradeMode",
        "Upgrade", "Melee", "EnergyEmpty"
    }

    local function findHand(object)
        local id = address(object)
        if not id then return end
        if hands.Left and hands.Left.id == id then return hands.Left end
        if hands.Right and hands.Right.id == id then return hands.Right end
    end

    -- The game supplies no shared attack ID in these two callbacks.
    -- Match by hand and time, including hits delivered before the wave.
    local function recent(now, stamp, limit)
        return stamp and now >= stamp and now - stamp <= limit
    end

    local function melee(hand, kind, source)
        local now = os.clock()
        local attack = hand.attack
        local same = attack and recent(now, attack[kind], repeatGap)
        if attack and not same then
            if kind == "damage" then
                same = recent(now, attack.wave, pairGap)
            elseif not attack.wave then
                same = recent(now, attack.damage, pairGap)
            end
        end
        if not same then
            attack = {}
            hand.attack = attack
            hand.pending.Melee = source or kind
        end
        attack[kind] = now
    end

    local function meleeType(kind)
        if not address(kind) then return false end
        local name = kind:GetClass():GetFName():ToString()
        return name == "MVR_DamageType_PlayerFist_C" or name == "MVR_DamageType_PlayerMelee_C"
    end

    local function enemyDamage(_, amount, kind, instigator, causer)
        if amount:get() <= 0 or not meleeType(kind:get()) then return end
        local owner = address(instigator:get())
        if owner and owner ~= localController then return end
        local id = address(causer:get())
        for _,hand in pairs(hands) do
            if id and (id == hand.id or id == hand.gun) then
                melee(hand, "damage")
                hand.hint = nil
                unassignedHit = nil
                return
            end
        end
        if owner and owner == localController then unassignedHit = os.clock() end
    end

    -- A controller pulse can identify the side of a confirmed hit in either
    -- callback order. Neither a pulse nor a punch animation proves contact.
    local function beginFrame(controller)
        localController = address(controller)
        if not unassignedHit then return end
        local now = os.clock()
        if now < unassignedHit or now-unassignedHit > hintGap then unassignedHit=nil; return end
        local match
        for _,hand in pairs(hands) do
            if hand.hint and math.abs(hand.hint-unassignedHit) <= hintGap then
                if match then unassignedHit=nil; return end
                match = hand
            end
        end
        if match then
            melee(match, "damage")
            match.hint, unassignedHit = nil, nil
        end
    end

    local function haptic(context, effect, scale)
        local hand = findHand(context:get())
        if not hand or scale:get() <= 0 then return end
        local asset = effect:get()
        if not address(asset) then return end
        local name = asset:GetFName():ToString()
        local kind = routes[name]
        if kind == "Melee" then
            hand.hint = os.clock()
        elseif kind then
            hand.pending[kind] = name
        end
    end

    local handPath = "/Game/VR/Blueprints/Characters/Player/BP_MVR_MotionController_HandGun.BP_MVR_MotionController_HandGun_C:"
    local shieldPath = "/Game/VR/Blueprints/GunParts/Custom/BP_MVR_GunPart_Cap_Shield.BP_MVR_GunPart_Cap_Shield_C:"
    local hooks = {
        ["/Game/VR/Blueprints/Characters/BP_MVR_Enemy.BP_MVR_Enemy_C:ReceiveAnyDamage"] = enemyDamage,
        [shieldPath .. "PlayShieldHitFX"] = function(context)
            local shield = context:get()
            if not address(shield) then return end
            local gun = shield.OwningGun
            local id = address(gun)
            if not id then return end
            local hand = findHand(gun.OwningMotionController)
            if hand and hand.gun == id then
                emit(hand.side .. "HandShieldHit", "PlayShieldHitFX")
            end
        end,
        [handPath .. "PlayMeleePunchFX"] = function(context)
            local object = context:get()
            local hand = findHand(object)
            if not hand then return end
            hand.hint = os.clock()
            -- Controller input does not require the hand-tracking clench flag.
            -- Prefer the actual visual once this hand has reported a wave.
            if not hand.confirmedWave and object.IsMeleeFistActive == true then
                hand.punchRequest = true
            end
        end,
        [handPath .. "ChooseFistBatchFXBasedOnAutoFire"] = function(context)
            local hand = findHand(context:get())
            if not hand then return end
            hand.confirmedWave = true
            melee(hand, "wave", "wave-fx")
        end,
        [handPath .. "PlayPartUpgradeCompleteFX"] = function(context, part)
            local hand = findHand(context:get())
            if hand and address(part:get()) then hand.pending.Upgrade = "PlayPartUpgradeCompleteFX" end
        end
    }

    local shots = shotModule(address, findHand, emit, report)
    for path, callback in pairs(shots.hooks) do hooks[path] = callback end

    -- Compare the same canister across samples. Equipping an empty one is silent.
    local function sampleEnergy(canisters, previous, signals)
        if not canisters then return end
        local depleted = {}
        for i = 1, #canisters do
            local part = canisters[i]
            local behavior = address(part) and part.GunPartBehavior
            local id = address(behavior)
            if id then
                local empty = behavior.IsDepleted
                depleted[id] = empty
                if empty and previous and previous[id] == false then
                    signals.EnergyEmpty = "canister depleted"
                end
            end
        end
        return depleted
    end

    local function sample(side, hand)
        local id = address(hand)
        if not id then hands[side] = nil; return end
        local old = hands[side]
        if old and old.id ~= id then old = nil end
        local signals = old and old.pending or {}
        if old and old.punchRequest and not old.confirmedWave then
            melee(old, "wave", "wave-request")
        end
        local gun = hand.Gun
        local current = {
            id = id, side = side, gun = address(gun), held = address(hand.PickedUpActor),
            recoil = hand.DesiredRecoilValue, upgraded = hand.PartJustUpgraded,
            mode = hand.IsPartUpgradeModeActive, pulling = hand.IsMagneticHookPulling,
            attack = old and old.attack, hint = old and old.hint,
            confirmedWave = old and old.confirmedWave,
            pending = {}, shots = {}, barrels = {}
        }
        if current.gun then
            local same = old and old.gun == current.gun
            local parts = gun.AttachedParts
            current.count = parts and #parts
            local ok, depleted = pcall(sampleEnergy, gun.AttachedAmmoCanisters, same and old.depleted, signals)
            if ok then
                current.depleted = depleted
            else
                report("energy sample", depleted)
            end
            shots.sample(gun, old, current)
            if same and current.count and old.count and current.count ~= old.count then
                signals.PartChanged = "attached part count changed"
            end
        end
        hands[side] = current
        if not old then return end
        if current.held and current.held ~= old.held then signals.Interact = "pickup" end
        if current.upgraded and not old.upgraded then signals.Upgrade = "upgrade complete" end
        if current.mode and not old.mode then signals.UpgradeMode = "upgrade mode entered" end
        if current.pulling and not old.pulling then signals.Magnet = "magnetic pull started" end
        for _, kind in ipairs(order) do
            if signals[kind] then emit(side .. "Hand" .. kind, signals[kind]) end
        end
    end

    return {
        reset = function() hands, localController, unassignedHit = {}, nil, nil end,
        beginFrame = beginFrame,
        sample = sample, haptic = haptic, hooks = hooks
    }
end
