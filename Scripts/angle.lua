-- PlayAngle numbers sectors 1..8. Sector 8 straddles the camera's forward axis.
local function sectorFor(angle)
    angle = angle % 360
    if angle <= 22.5 then return 8 end
    return math.floor((angle - 22.5) / 45) + 1
end

local function rotate(index, sector)
    if sector == 8 then return index end
    if index < 50 then
        local column = index % 4
        if sector <= column then return index - sector end
        if sector <= column + 4 then
            return index - column + 99 + sector - column
        end
        return index + 2
    end
    local column = 3 - index % 4
    if sector <= column then return index + sector end
    if sector <= column + 4 then
        return index + column - 99 - (sector - column)
    end
    return index - 2
end

local function electrodes(sector)
    if sector == 1 or sector == 8 or sector == 4 or sector == 5 then
        return {0, 100}
    end
    if sector <= 4 then return {0} end
    return {100}
end

return function(sdk, effects)
    local function PlayAngle(event, tmpAngle, tmpVertical)
        local template = effects[event]
        if not template or type(template.tracks) ~= "table" then
            return false, "missing angle template " .. tostring(event)
        end
        local effect = sdk.copy_effect(template)
        local sector = sectorFor(tmpAngle)
        local offset = tmpVertical > 0.1 and -4 or (tmpVertical < 0 and 8 or 0)
        -- Only ArmorBreak shares a template with its undirected variant.
        local frontOnly = event == "ArmorBreak"
        local tracks = {}
        for _, track in ipairs(effect.tracks) do
            if track.action_type == "Shake" then
                local indices = {}
                for _, index in ipairs(track.index) do
                    if not frontOnly or index < 20 then
                        local point = rotate(index + offset, sector)
                        if (point >= 0 and point <= 19) or (point >= 100 and point <= 119) then
                            indices[#indices + 1] = point
                        end
                    end
                end
                track.index = indices
            elseif track.action_type == "Electrical" then
                track.index = electrodes(sector)
            end
            if #track.index > 0 then tracks[#tracks + 1] = track end
        end
        effect.tracks = tracks
        if #tracks == 0 then return false, "no valid angle tracks" end
        return sdk.play_effect_by_content(effect)
    end
    return PlayAngle
end
