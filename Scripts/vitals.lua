return function(address, emit)
    local character = "/Game/VR/Blueprints/Characters/Player/BP_MVR_PlayerCharacter.BP_MVR_PlayerCharacter_C:"
    local enemyPath = "/Game/VR/Blueprints/Characters/BP_MVR_Enemy.BP_MVR_Enemy_C"
    local previous, candidate, confirmed, early, deathDelay, revived
    local projectilePath = "/Script/MGSVR.MVRProjectileActor"
    local contacts, changedSource = {}, nil
    local function recent(hit, limit)
        if not hit then return end
        local age = os.clock() - hit.time
        if age >= 0 and age <= limit then return hit end
    end

    local function reset()
        previous, candidate, confirmed, early = nil, nil, nil, nil
        contacts, changedSource = {}, nil
        deathDelay, revived = nil, false
    end
    reset()

    local function viewpoint(pawn)
        local vr = pawn.VRCamera
        if address(vr) then
            local pos = vr:K2_GetComponentLocation()
            local x, y, z = pos.X, pos.Y, pos.Z
            return x, y, z, vr:K2_GetComponentRotation().Yaw
        end
        local camera = pawn.Controller.PlayerCameraManager
        if not address(camera) then return end
        local eye = camera:GetCameraLocation()
        local x, y, z = eye.X, eye.Y, eye.Z
        return x, y, z, camera:GetCameraRotation().Yaw
    end

    local function bearing(yaw, dx, dy, dz, source)
        local horizontal = dx * dx + dy * dy
        if horizontal < 0.000001 then return end
        -- Unreal yaw increases to the right. The vest measures leftward from view.
        return {
            angle = (yaw - math.deg(math.atan(dy, dx))) % 360,
            vertical = dz / math.sqrt(horizontal + dz * dz),
            source = source
        }
    end

    local function isClass(actor, path)
        if not address(actor) then return false end
        local class = StaticFindObject(path)
        return address(class) and actor:IsA(class)
    end

    local function capture(pawn, source, instigator)
        local x, y, z, yaw = viewpoint(pawn)
        if not yaw then return end
        if isClass(source, projectilePath) then
            local movement = source.ProjectileMovementComponent
            if address(movement) then
                local v = movement.Velocity
                local incoming = bearing(yaw, -v.X, -v.Y, -v.Z, "velocity")
                if incoming then return incoming end
            end
            local owner = source.ProjectileOwningActor
            if not isClass(owner, enemyPath) then
                local controller = source.ProjectileOwningController
                if address(controller) then owner = controller.Pawn end
            end
            source = owner
        end
        if not isClass(source, enemyPath) then
            if not address(instigator) then return end
            source = instigator.Pawn
            if not isClass(source, enemyPath) then return end
        end
        local pos = source:K2_GetActorLocation()
        return bearing(yaw, pos.X - x, pos.Y - y, pos.Z - z, "enemy")
    end

    -- Capture before the collision handler can stop or recycle the projectile.
    -- Never retain borrowed UE objects, and never emit just because of contact.
    local function contact(context, other, result)
        if not previous then return end
        local pawn = other:get()
        if address(pawn) ~= previous.pawn then return end
        local projectile = context:get()
        local id = address(projectile)
        if not id then return end
        local _, _, _, yaw = viewpoint(pawn)
        if not yaw then return end
        local direction
        local movement = projectile.ProjectileMovementComponent
        if address(movement) then
            local v = movement.Velocity
            direction = bearing(yaw,-v.X,-v.Y,-v.Z,"contact")
        end
        if not direction and result then
            local hit = result:get()
            if hit and not hit.bStartPenetrating then
                local a,b = hit.TraceStart,hit.TraceEnd
                if a and b then direction = bearing(yaw,a.X-b.X,a.Y-b.Y,a.Z-b.Z,"sweep") end
            end
        end
        direction = direction or capture(pawn,projectile)
        local prior = recent(contacts[id],0.080)
        contacts[id] = {
            time=os.clock(), id=id, enemy=projectile.IsEnemyProjectile_Replicated == true,
            direction=direction or (prior and prior.direction)
        }
    end

    local function matchingContact(id)
        if id then return recent(contacts[id],0.180) end
        local only
        for _,hit in pairs(contacts) do
            if hit.enemy and recent(hit,0.100) then
                if only then return nil end
                only = hit
            end
        end
        return only
    end

    -- Some damage causers are child actors of an enemy. Resolve ownership first.
    local function indirect(pawn, source)
        if not address(source) or address(source)==address(pawn)
            or address(source)==address(pawn.Controller) then return end
        local owner = source:GetOwner()
        if isClass(owner,enemyPath) then return capture(pawn,owner) end
        local instigator = source:GetInstigator()
        if isClass(instigator,enemyPath) then return capture(pawn,instigator) end
        if isClass(source,projectilePath) or address(instigator)==address(pawn)
            or address(owner)==address(pawn) then return end
        -- A localized non-projectile damage actor can supply an approximate origin.
        local x,y,z,yaw = viewpoint(pawn)
        if not yaw then return end
        local pos = source:K2_GetActorLocation()
        if pos.X==0 and pos.Y==0 and pos.Z==0 then return end
        if (pos.X-x)^2+(pos.Y-y)^2 < 25^2 then return end
        return bearing(yaw,pos.X-x,pos.Y-y,pos.Z-z,"causer")
    end

    local function extra(pawn,source)
        -- The actor may already be leaving the world. Always preserve the
        -- health event if an optional lookup fails.
        local ok,dir = pcall(indirect,pawn,source)
        if ok then return dir end
    end

    local function fallback(pawn,hit)
        local saved = recent(early,0.150) or recent(changedSource,0.150)
        local id = (hit and hit.id) or (saved and saved.id)
        local collision = matchingContact(id)
        if collision and collision.direction then return collision.direction end
        if hit and hit.extra then return hit.extra end
        if saved and saved.id==id and (saved.direction or saved.extra) then
            return saved.direction or saved.extra
        end
        local source = pawn.LastDamageCauser
        if id and address(source)==id then
            return capture(pawn,source) or extra(pawn,source)
        end
    end

    -- A projectile can disappear before health replication. Keep scalar values
    -- only, and never treat a causer assignment alone as proof of damage.
    local function rememberSource(context, causer)
        local pawn = context:get()
        if not previous or address(pawn) ~= previous.pawn then return end
        local source = causer:get()
        early = nil
        local id = address(source)
        if id then
            local direction = capture(pawn,source)
            early = {time=os.clock(),id=id,direction=direction,extra=not direction and extra(pawn,source)}
        end
    end

    local function snapshot(pawn, source, instigator)
        local id = address(source)
        local saved = recent(early, 0.100)
        local direction = capture(pawn, source, instigator)
        if not direction and saved and saved.id == id then direction = saved.direction end
        local backup
        if not direction then
            backup = (saved and saved.id==id and saved.extra) or extra(pawn,source)
        end
        return {time=os.clock(), id=id, direction=direction, extra=backup}
    end

    local function damage(context, amount, _, instigator, causer)
        local pawn = context:get()
        if not previous or address(pawn) ~= previous.pawn then return end
        candidate = nil
        if amount:get() <= 0 then return end
        local source = causer:get()
        candidate = snapshot(pawn, source, instigator:get())
        -- Blueprint callbacks can finish in either order for the same hit.
        local accepted = recent(confirmed, 0.050)
        if accepted and accepted.id == candidate.id and not accepted.direction then
            accepted.direction = candidate.direction
            accepted.extra = accepted.extra or candidate.extra
        end
    end

    -- The blueprint sets LastDamageCauser before checking invulnerability. Save
    -- the accepted hit separately so a rejected hit cannot overwrite its bearing.
    local function acceptedHit(context)
        local pawn = context:get()
        if not previous or address(pawn) ~= previous.pawn then return end
        local source = pawn.LastDamageCauser
        local pending = recent(candidate, 0.100)
        local hit = snapshot(pawn, source)
        if pending and pending.id == hit.id then
            hit.direction = pending.direction or hit.direction
            hit.extra = pending.extra or hit.extra
        end
        confirmed = hit
    end

    local function onRevived(context)
        if previous and (previous.down or previous.hp <= 0) and address(context:get()) == previous.pawn then
            revived = true
        end
    end

    local statePath = "/Game/VR/Blueprints/GameFramework/BP_MVR_PlayerState.BP_MVR_PlayerState_C:"

    -- Blueprint callbacks and polling share one interval. Read committed values
    -- only. A requested heal may be clamped or converted to armor.
    local function observe(old, hp, maximum)
        local last = old.seenHP or old.hp
        if last > 0 and hp > last then
            old.heal = ("health %g->%g"):format(last, hp)
        elseif hp > 0 and hp < last then
            old.lostHP = true
        end
        old.seenHP = hp
        local cap = old.seenMax or old.maximum
        if maximum and cap and maximum > cap then
            old.gainMax = ("max %g->%g"):format(cap, maximum)
        end
        old.seenMax = maximum
    end

    local function observeState(state)
        if not previous or address(state) ~= previous.state then return end
        local hp = state.Health
        if type(hp) == "number" then observe(previous, hp, state.TotalHealth) end
    end

    local function stateChanged(context)
        observeState(context:get())
    end

    local function addedHealth(context)
        local pawn = context:get()
        if not previous or address(pawn) ~= previous.pawn then return end
        local controller = pawn.Controller
        if address(controller) then observeState(controller.PlayerState) end
    end

    local function sample(pawn, state, dt)
        local id = address(state)
        if not id then reset(); return end
        local hp, armor, maximum = state.Health, state.Armor, state.TotalHealth
        local down = state.IsIncapacitated == true
        if type(hp) ~= "number" or type(armor) ~= "number" then reset(); return end
        local old = previous
        confirmed = recent(confirmed, 0.200)
        candidate = recent(candidate, 0.100)
        early = recent(early, 0.100)
        local hit = confirmed or candidate
        local direction = hit and hit.direction
        local causer = pawn.LastDamageCauser
        local sourceId = address(causer)
        previous = {pawn=address(pawn), state=id, hp=hp, armor=armor, maximum=maximum, down=down, sourceId=sourceId}
        if not old or old.state ~= id or old.pawn ~= previous.pawn then
            candidate, confirmed, early = nil, nil, nil
            contacts, changedSource = {}, nil
            deathDelay, revived = nil, down
            return
        end

        for key,value in pairs(contacts) do
            if not recent(value,0.180) then contacts[key] = nil end
        end
        if sourceId ~= old.sourceId then
            changedSource = sourceId and snapshot(pawn,causer) or nil
        end
        if direction and direction.source == "enemy" and hit.id then
            local collision = matchingContact(hit.id)
            if collision and collision.direction then direction = collision.direction end
        end
        observe(old, hp, maximum)
        if not direction and (old.lostHP or armor < old.armor) then
            local ok, recovered = pcall(fallback,pawn,hit)
            if ok then direction = recovered end
        end
        -- Consume once on damage. A neutral frame may precede the health change.
        if old.lostHP or hp ~= old.hp or armor ~= old.armor or down or old.down or hp <= 0 then
            candidate, confirmed, early = nil, nil, nil
            contacts, changedSource = {}, nil
        end

        -- Replicated health and incapacitation can arrive on adjacent frames.
        if down then
            if not old.down then emit("PlayerDown", "incapacitated") end
            deathDelay, revived = nil, true
            return
        end
        if hp <= 0 then
            if old.hp > 0 or old.down then deathDelay = 0.15 end
            if deathDelay then
                deathDelay = deathDelay - dt
                if deathDelay <= 0 then
                    deathDelay, revived = nil, false
                    emit("PlayerDeath", "health depleted")
                end
            end
            return
        end
        deathDelay = nil
        if revived or old.down then
            revived = false
            emit("PlayerRevive", "active with positive health")
            return
        end
        if old.hp <= 0 then return end

        if old.lostHP then
            emit(direction and "PlayerDamage" or "PlayerDamageUnknown", "health loss", direction)
        elseif armor < old.armor then
            local event = armor == 0 and "ArmorBreak" or (direction and "ArmorHit" or "ArmorHitUnknown")
            emit(event, ("armor %g->%g"):format(old.armor, armor), direction)
        end
        if old.gainMax then
            emit("MaxHealthGain", old.gainMax .. (old.heal and " " .. old.heal or ""))
        elseif old.heal then
            emit("PlayerHeal", old.heal)
        end
        if armor > old.armor then emit("ArmorGain", ("armor %g->%g"):format(old.armor, armor)) end
    end

    return {
        reset = reset,
        sample = sample,
        hooks = {
            [statePath .. "SetHealth"] = stateChanged,
            [statePath .. "OnRep_Health"] = stateChanged,
            [statePath .. "SetTotalHealth"] = stateChanged,
            [statePath .. "OnRep_TotalHealth"] = stateChanged,
            [character .. "AddPlayerHealth"] = addedHealth,
            [projectilePath .. ":OnProjectileCollisionHit"] = function(context, _, other, _, _, hit)
                contact(context,other,hit)
            end,
            [projectilePath .. ":OnProjectileCollisionOverlapBegin"] = function(context, _, other, _, _, swept, hit)
                contact(context,other,swept:get() and hit or nil)
            end,
            [character .. "SetLastDamageCauser"] = rememberSource,
            [character .. "ReceiveAnyDamage"] = damage,
            [character .. "TriggerPlayerHitEffects"] = acceptedHit,
            [character .. "MultiCast_OnPlayerRevived"] = onRevived
        }
    }
end
