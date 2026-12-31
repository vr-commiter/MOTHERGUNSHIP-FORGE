-- PartName keys from this build's Data_MVR_GunParts table.
local types = {
    BAR_002 = "Pistol", BAR_035 = "Pistol",
    BAR_016 = "Rifle", BAR_018 = "Rifle", BAR_044 = "Rifle",
    BAR_004 = "Shotgun", BAR_010 = "Shotgun", BAR_033 = "Shotgun",
    BAR_005 = "MachineGun", BAR_009 = "Railgun",
    BAR_006 = "Launcher", BAR_011 = "Launcher", BAR_015 = "Launcher",
    BAR_020 = "Launcher", BAR_026 = "Launcher", BAR_037 = "Launcher", BAR_046 = "Launcher",
    BAR_017 = "Energy", BAR_034 = "Energy", BAR_036 = "Energy",
    BAR_041 = "Energy", BAR_043 = "Energy",
    BAR_042 = "Spray", BAR_045 = "Spray"
}

local function partName(part)
    return part.PartName:ToString():upper()
end

local function category(name)
    return types[name] or "Pulse"
end

-- One hand can have several independent animations. Merge a blueprint override,
-- its native parent and the matching animation edge within the same sample.
local function record(events, name, reason)
    local kind = category(name)
    if not events[kind] then events[kind] = reason .. " " .. name end
end

return function(address, findHand, emit, report)
    local function fired(context)
        local anim = context:get()
        if not address(anim) then return end
        local part = anim.OwningGunPart
        if not address(part) then return end
        local gun = part.OwningGun
        if not address(gun) then return end
        local hand = findHand(gun.OwningMotionController)
        if hand and hand.gun == address(gun) then
            record(hand.shots, partName(part), "FireBarrel")
        end
    end

    local function inspect(part, old, current, events)
        local id = address(part)
        if not id or address(part.OwningGun) ~= current.gun then return end
        local previous = old and old.barrels[id]
        local name = partName(part)
        local sample = {name=name, active=part.IsGunPartFiring == true}
        current.barrels[id] = sample
        local behavior = part.GunPartBehavior
        if not address(behavior) then return end
        sample.active = sample.active or behavior.IsGunPartFiring == true
        local anim = behavior.CachedBarrelAnimInstance
        local animId = address(anim)
        if not animId then return end
        sample.anim = animId
        local cooldown = anim.CurrentAnimationCoolDownTime
        if type(cooldown) ~= "number" then return end
        sample.cooldown = cooldown
        sample.playing = anim.IsPlayingFiringAnim
        sample.group = anim.FiringSocketGroupIndex
        if not previous or not previous.cooldown or previous.anim ~= animId or previous.name ~= name then return end
        local restarted = sample.cooldown > previous.cooldown + 0.00001
        local started = sample.playing and (not previous.playing or sample.group ~= previous.group)
        if restarted or started then record(events, name, "animation") end
    end

    -- If only the hand pulse was observable, prefer a unique active type.
    -- An ambiguous mixed loadout gets a single same-side generic pulse.
    local function fallback(barrels)
        local first, active, mixed
        for _, part in pairs(barrels) do
            if first and category(first) ~= category(part.name) then mixed = true end
            first = part.name
            if part.active then
                if active and category(active) ~= category(part.name) then return "mixed" end
                active = part.name
            end
        end
        if active then return active end
        if mixed then return "mixed" end
        return first or "unknown"
    end

    local function scan(parts, old, current, events)
        if not parts or #parts == 0 then return end
        -- UE4SS passes borrowed object parameters to the array visitor.
        parts:ForEach(function(_, entry)
            inspect(entry:get(), old, current, events)
        end)
    end

    local function sample(gun, old, current)
        local same = old and old.gun == current.gun
        local events = same and old.shots or {}
        local ok, err = pcall(scan, gun.AttachedBarrels, same and old, current, events)
        if not ok then report("shot sample", err) end
        if not same then return end
        if not next(events) and current.recoil and old.recoil and current.recoil > old.recoil + 0.0001 then
            record(events, fallback(current.barrels), "hand pulse")
        end
        for kind, reason in pairs(events) do
            emit(current.side .. "Hand" .. kind, reason)
        end
    end

    local hooks = {["/Script/MGSVR.MVRGunPartAnimInstanceBarrel:FireBarrel"] = fired}
    for _, name in ipairs({"BAR_002", "BAR_044"}) do
        local anim = "AnimBP_" .. name
        local path = "/Game/VR/Crafting/Parts/Barrels/" .. name .. "/" .. anim .. "." .. anim .. "_C:FireBarrel"
        hooks[path] = fired
    end
    return {hooks=hooks, sample=sample}
end
