local body = dofile_once("mods/quant.ew/files/system/notplayer_ai/body.lua")
local wandfinder = dofile_once("mods/quant.ew/files/system/notplayer_ai/wandfinder.lua")
local tether = dofile_once("mods/quant.ew/files/system/player_tether/player_tether.lua")
local spectate = dofile_once("mods/quant.ew/files/system/spectate/spectate.lua")

--TODO lake music box

--TODO inventory bug, maybe from unobtainable status?

--TODO lukki legs prob need time to init before being killed from load in

local MAX_RADIUS = 128 * 5

local INVIS_RANGE = 30

local state

local module = {}

local no_shoot_time = body.NO_SHOOT_TIME

local ignore_spell = {
    "ANTIHEAL",
    "BLACK_HOLE",
    "BLACK_HOLE_DEATH_TRIGGER",
    "POWERDIGGER",
    "DIGGER",
    "PIPE_BOMB",
    "PIPE_BOMB_DEATH_TRIGGER",
    "GRENADE_LARGE",
    "CRUMBLING_EARTH",
    "HEAL_BULLET",
    "FISH",
    "TELEPORT_PROJECTILE_CLOSER",
    "TELEPORT_PROJECTILE_STATIC",
    "SWAPPER_PROJECTILE",
    "TELEPORT_PROJECTILE",
    "TELEPORT_PROJECTILE_SHORT",
    "WHITE_HOLE",
    "CESSATION",
    "ADD_TRIGGER",
    "ADD_TIMER",
    "ADD_DEATH_TRIGGER",
    "DIVIDE_2",
    "DIVIDE_3",
    "DIVIDE_4",
    "DIVIDE_10",
    "GAMMA",
    "MU",
    "ALPHA",
    "OMEGA",
    "PHI",
    "SIGMA",
    "TAU",
    "SUMMON_PORTAL",
    "DUPLICATE",
    "IF_PROJECTILE",
    "IF_HP",
    "IF_ENEMY",
    "IF_HALF",
    "IF_ELSE",
    "IF_END",
    "ALL_SPELLS",
    "SUMMON_ROCK",
    "SUMMON_EGG",
    "SUMMON_HOLLOW_EGG",
    "PEBBLE",
    "COMMON_GRUB",
    "TORCH",
    "TORCH_ELECTRIC",
}

local function combine_tables(a, b)
    if b == nil then
        return a
    end
    local c = {}
    for _, v in ipairs(a) do
        table.insert(c, v)
    end
    for _, v in ipairs(b) do
        table.insert(c, v)
    end
    return c
end

local function find_teleport_wand()
    for _, ent in ipairs(wandfinder.get_all_wands({}) or {}) do
        for _, child in pairs(EntityGetAllChildren(ent) or {}) do
            local spell = EntityGetFirstComponentIncludingDisabled(child, "ItemActionComponent")
            local spell_name = ComponentGetValue2(spell, "action_id")
            if spell_name == "TELEPORT_PROJECTILE" or spell_name == "TELEPORT_PROJECTILE_SHORT" then
                return ent
            end
        end
    end
end

-- The list in `lists` (bad_wands or good_wands) for the current target, created if missing.
local function list_for_target(lists)
    local key = state.target or 1
    local list = lists[key]
    if list == nil then
        list = {}
        lists[key] = list
    end
    return list
end

-- The best wand that is neither empty nor known to be bad against the current target.
local function find_usable_wand()
    return wandfinder.find_attack_wand(combine_tables(state.emptyWands, state.badWands[state.target or 1]))
end

local function find_new_wand()
    local children = EntityGetAllChildren(state.attackWand)
    local kick_mode
    if children == nil then
        table.insert(state.emptyWands, state.attackWand)
        state.attackWand, kick_mode = find_usable_wand()
        state.changedHeld = true
    else
        local bad_mod = false
        local is_any_not_empty = false
        for _, child in pairs(children or {}) do
            local is_proj = false
            local is_bad_proj = false
            if
                not state.isElectricImmune
                and ComponentGetValue2(state.damageModel, "mLiquidCount") > 10
                and (
                    EntityGetFirstComponent(child, "ElectricChargeComponent") ~= nil
                    or EntityGetFirstComponent(child, "ElectricitySourceComponent") ~= nil
                )
            then
                table.insert(list_for_target(state.badWands), state.attackWand)
                state.attackWand = find_usable_wand()
                state.changedHeld = true
                return
            end
            local sprites = EntityGetComponentIncludingDisabled(child, "SpriteComponent")
            for _, sprite in pairs(sprites) do
                local image = ComponentGetValue2(sprite, "image_file")
                if
                    image == "data/ui_gfx/inventory/item_bg_projectile.png"
                    or image == "data/ui_gfx/inventory/item_bg_other.png"
                then
                    is_proj = true
                    break
                elseif
                    image == "data/ui_gfx/inventory/item_bg_material.png"
                    or image == "data/ui_gfx/inventory/item_bg_static_projectile.png"
                then
                    is_bad_proj = true
                    break
                end
            end
            if (is_proj or is_bad_proj) and bad_mod then
                bad_mod = false
                goto continue
            end
            local spell = EntityGetFirstComponentIncludingDisabled(child, "ItemActionComponent")
            local spell_name = ComponentGetValue2(spell, "action_id")
            if spell_name == "NOLLA" or spell_name == "ZERO_DAMAGE" then
                bad_mod = true
                goto continue
            end
            local dont_use = table.contains(ignore_spell, spell_name)
            local item = EntityGetFirstComponentIncludingDisabled(child, "ItemComponent")
            if ComponentGetValue2(item, "uses_remaining") ~= 0 and is_proj and not dont_use then
                is_any_not_empty = true
                break
            end
            ::continue::
        end
        if not is_any_not_empty then
            table.insert(state.emptyWands, state.attackWand)
            if state.attackWand == state.teleportWand then
                state.attackWand, kick_mode = wandfinder.find_attack_wand(state.emptyWands)
            else
                state.attackWand, kick_mode = find_usable_wand()
            end
            state.changedHeld = true
        end
    end
    if kick_mode then
        state.kickMode = true
        state.attackWand = state.teleportWand
    end
end

-- Where to aim at an entity: its hitbox center, or its position if it has no hitbox.
local function target_center(entity)
    local x, y = EntityGetFirstHitboxCenter(entity)
    if x == nil then
        x, y = EntityGetTransform(entity)
    end
    return x, y
end

local function set_aim(dx, dy, nx, ny)
    ComponentSetValue2(state.controlComponent, "mAimingVector", dx, dy)
    ComponentSetValue2(state.controlComponent, "mAimingVectorNormalized", nx, ny)
end

-- Vertical offsets to try, in order, when the straight line to a target is blocked.
local AIM_OFFSETS = { 0, -7, 7 }

local function set_aim_offset(offset)
    state.aimUp = offset < 0
    state.aimDown = offset > 0
end

local function arc_potion(world_x, world_y)
    local ch_x, ch_y = body.HandPos()
    local dx, dy = world_x - ch_x, world_y - ch_y

    ComponentSetValue2(state.controlComponent, "mMousePosition", world_x, world_y)
    local v = 180
    local g = 156
    dy = -dy
    local is_behind = dx < 0
    if is_behind then
        dx = -dx
    end
    local lhs = v * v / (g * dx)
    local interior = v * v * v * v - g * g * dx * dx - 2 * g * dy * v * v
    if interior < 0 then
        state.dontThrow = true
        state.badPotion = nil
        state.stopPotion = true
        return
    end
    local rhs = math.sqrt(interior) / (g * dx)
    local theta1 = lhs + rhs
    local theta2 = lhs - rhs
    local theta
    if dy < 0 then
        if theta1 > theta2 then
            theta = theta2
        else
            theta = theta1
        end
    else
        if theta1 > theta2 then
            theta = theta1
        else
            theta = theta2
        end
    end
    local cos = 1 / math.sqrt(theta * theta + 1)
    local sin = theta * cos
    if theta > theta1 or theta > theta2 then
        local t = v * sin / g
        local x = v * t * cos
        local y = v * t * sin - g * t * t / 2
        if is_behind then
            x = -x
        end
        local did_hit_1, _, _ = RaytracePlatforms(ch_x, ch_y, ch_x + x, ch_y + y)
        local did_hit_2, _, _ = RaytracePlatforms(ch_x + x, ch_y + y, world_x, world_y)
        if did_hit_1 or did_hit_2 then
            if theta == theta1 then
                theta = theta2
            else
                theta = theta1
            end
            cos = 1 / math.sqrt(theta * theta + 1)
            sin = theta * cos
        end
    end
    if is_behind then
        cos = -cos
    end
    set_aim(cos * 312, -sin * 312, cos, -sin)
end

local function aim_at(world_x, world_y)
    if state.goodPotion ~= nil then
        set_aim(0, 312, 0, 1)
        ComponentSetValue2(state.controlComponent, "mMousePosition", world_x, world_y)
        return
    elseif state.waterPotion ~= nil and not state.throwWater then
        set_aim(0, -312, 0, -1)
        ComponentSetValue2(state.controlComponent, "mMousePosition", world_x, world_y)
        return
    end

    if state.badPotion ~= nil or state.throwWater then
        arc_potion(world_x, world_y)
    else
        local ch_x, ch_y = body.HandPos()
        local dx, dy = world_x - ch_x, world_y - ch_y

        local dist = math.min(math.sqrt(dx * dx + dy * dy), 320)
        local t = math.atan2(dy, dx)

        dx = dist * math.cos(t)
        dy = dist * math.sin(t)

        ComponentSetValue2(state.controlComponent, "mAimingVector", dx, dy)

        ComponentSetValue2(state.controlComponent, "mMousePosition", ch_x + dx, ch_y + dy)

        if dist > 0 then
            -- ComponentSetValue2(state.control_component, "mAimingVectorNonZeroLatest", dx, dy)
            ComponentSetValue2(state.controlComponent, "mAimingVectorNormalized", dx / dist, dy / dist)
        end
    end
end

local function fire_wand(enable)
    if state.isPheromoned ~= -120 then
        if state.isPheromoned >= ComponentGetValue2(state.damageModel, "mLastDamageFrame") then
            if body.IsCharmed(ctx.my_player.entity) then
                enable = false
            else
                state.isPheromoned = -120
            end
        else
            EntityRemoveStainStatusEffect(ctx.my_player.entity, "CHARM")
            state.isPheromoned = 0
        end
    end
    if state.badPotion ~= nil or state.goodPotion ~= nil or state.throwWater then
        ComponentSetValue2(state.controlComponent, "mButtonDownFire", false)
        ComponentSetValue2(state.controlComponent, "mButtonDownFire2", false)
        if state.dontThrow then
            return
        end
        body.Press(state, "RightClick", true, state.throw)
        body.Press(state, "Throw", true, state.throw)
        state.throw = true
    else
        if state.waterPotion ~= nil then
            aim_at(0, 0)
            enable = true
        end
        body.Press(state, "RightClick", false)
        body.Press(state, "Throw", false)
        body.Press(state, "Fire", enable, state.wasFiringWand)
        ComponentSetValue2(state.controlComponent, "mButtonDownFire2", enable)
        if enable then
            ComponentSetValue2(state.controlComponent, "mButtonLastFrameFire", GameGetFrameNum())
        end
        state.throw = false
        state.wasFiringWand = enable
    end
end

local function init_state()
    EntityAddTag(ctx.my_player.entity, "teleportable")
    EntityAddComponent2(ctx.my_player.entity, "SpriteComponent", {
        _tags = "aiming_reticle",
        alpha = 1,
        image_file = "data/ui_gfx/mouse_cursor.png",
        ui_is_parent = false,
        offset_x = 6,
        offset_y = 35,
        has_special_scale = true,
        special_scale_x = 1,
        special_scale_y = 1,
        z_index = -10000,
        emissive = true,
    })
    local damage_model = EntityGetFirstComponentIncludingDisabled(ctx.my_player.entity, "DamageModelComponent")
    if ctx.proxy_opt.no_material_damage then
        ComponentSetValue2(damage_model, "materials_damage", false)
        LoadGameEffectEntityTo(ctx.my_player.entity, "data/entities/misc/effect_protection_fire.xml")
        LoadGameEffectEntityTo(ctx.my_player.entity, "data/entities/misc/effect_protection_radioactivity.xml")
        LoadGameEffectEntityTo(ctx.my_player.entity, "data/entities/misc/effect_breath_underwater.xml")
        LoadGameEffectEntityTo(ctx.my_player.entity, "data/entities/misc/effect_stun_protection_electricity.xml")
        LoadGameEffectEntityTo(ctx.my_player.entity, "data/entities/misc/effect_stun_protection_freeze.xml")
    end
    local children = EntityGetAllChildren(ctx.my_player.entity)
    local attack_foot = false
    local has_electric = false
    for _, child in pairs(children or {}) do
        if EntityHasTag(child, "attack_foot_walker") then
            attack_foot = true
        end
        local com = EntityGetFirstComponentIncludingDisabled(child, "GameEffectComponent")
        if com ~= nil then
            if ComponentGetValue2(com, "effect") == "CHARM" then
                EntityKill(child)
            end
            if ComponentGetValue2(com, "effect") == "PROTECTION_ELECTRICITY" then
                has_electric = true
            end
        end
    end
    local genome = EntityGetFirstComponentIncludingDisabled(ctx.my_player.entity, "GenomeDataComponent")
    ComponentSetValue2(genome, "berserk_dont_attack_friends", true)
    state = {
        controlComponent = EntityGetFirstComponentIncludingDisabled(ctx.my_player.entity, "ControlsComponent"),
        invComponent = EntityGetFirstComponentIncludingDisabled(ctx.my_player.entity, "InventoryGuiComponent"),
        inv2Component = EntityGetFirstComponentIncludingDisabled(ctx.my_player.entity, "Inventory2Component"),
        dataComponent = EntityGetFirstComponentIncludingDisabled(ctx.my_player.entity, "CharacterDataComponent"),
        damageModel = damage_model,
        isElectricImmune = has_electric,

        dontThrow = true,
        kickMode = false,

        attackWand = wandfinder.find_attack_wand({}),
        teleportWand = find_teleport_wand(),
        emptyWands = {},
        badWands = {},
        goodWands = {},

        isPheromoned = -120,
        aimUp = false,
        aimDown = false,

        wasFiringWand = false,
        wasA = false,
        wasS = false,
        wasW = false,
        wasD = false,
        initTimer = 0,

        controlA = false,
        controlW = false,
        controlD = false,
        controlS = false,

        hasAttackFoot = attack_foot,

        damageType = 0,

        target = nil,
        targetHp = { -1, -1 },

        lastLength = nil,

        lastDidHit = true,

        ignore = {}, --moving projectiles

        stationaryCheck = {}, --projectiles that may be stationary

        stayAway = {}, --tries to stay 64 pixels away from these set of points

        herdId = ComponentGetValue2(genome, "herd_id"),

        -- Firing.
        throw = false,
        kickWait = 0,
        targetHasAmbrosia = false,
        targetIsPolied = false,

        -- Movement memory.
        stopY = false,
        swapSide = false,
        giveSpace = 100,
        onRight = false,
        rest = false,
        move = -1,
        materialGas = -1,
        stick = false,
    }
    body.Init(state)
    EntityAddComponent2(ctx.my_player.entity, "LuaComponent", {
        script_damage_received = "mods/quant.ew/files/system/notplayer_ai/damage_tracker.lua",
    })
    EntityAddComponent2(ctx.my_player.entity, "VariableStorageComponent", {
        _tags = "ew_damage_tracker",
        name = "ew_damage_tracker",
        value_int = 0,
    })
end

local function is_suitable_target(entity)
    return EntityGetIsAlive(entity) and not EntityHasTag(entity, "ew_notplayer") and EntityHasTag(entity, "mortal")
end

local function choose_wand_actions()
    if
        (state.attackWand ~= nil or state.badPotion ~= nil)
        and state.target ~= nil
        and EntityGetIsAlive(state.target)
    then
        local t_x, t_y = target_center(state.target)
        if state.aimUp then
            t_y = t_y - 7
        elseif state.aimDown then
            t_y = t_y + 7
        end
        state.dontThrow = false
        aim_at(t_x, t_y)
        fire_wand(
            not state.lastDidHit
                and state.initTimer > no_shoot_time
                and not state.changedHeld
                and (
                    state.teleportWand == nil
                    or state.teleportWand ~= state.attackWand
                    or state.lastLength > 100 * 100
                )
        )
        if state.changedHeld then
            state.changedHeld = false
        end
        return
    end
    fire_wand(false)
end

local function steer_left(left)
    state.controlA = left
    state.controlD = not left
end

-- Out of breath: go up while there is flight left, otherwise go down.
local function seek_air(air, fly)
    if air < 2 then
        if fly < 0.5 then
            state.controlS = true
            state.controlW = false
        else
            state.controlW = true
            state.controlS = false
        end
    end
end

-- Keep more distance from the target: start from the current distance, then grow by 10.
local function widen_space(dist)
    if state.giveSpace == 100 then
        state.giveSpace = math.abs(dist)
    else
        state.giveSpace = state.giveSpace + 10
    end
    state.swapSide = false
end

-- Avoid a point for one minute.
local function avoid_point(x, y)
    table.insert(state.stayAway, { x, y, nil, GameGetFrameNum() + 60 * 60 })
end

-- While a timed move is active, fly and steer; once it runs out, clear it.
local function continue_move(left)
    if state.move > GameGetFrameNum() then
        state.controlW = true
        steer_left(left)
    else
        state.move = -1
    end
end

local function choose_movement()
    local my_x, my_y = EntityGetTransform(ctx.my_player.entity)
    local did_hit_down, _, _ = RaytracePlatforms(my_x, my_y, my_x, my_y + 2)
    if did_hit_down then
        state.controlW = true
        state.controlA = true
        state.controlD = true
        state.wasA = true
        state.wasD = true
        state.wasW = true
        ComponentSetValue2(state.controlComponent, "mButtonFrameUp", GameGetFrameNum() + 100)
        ComponentSetValue2(state.controlComponent, "mButtonFrameFly", GameGetFrameNum() + 100)
        ComponentSetValue2(state.controlComponent, "mButtonFrameLeft", GameGetFrameNum() + 100)
        ComponentSetValue2(state.controlComponent, "mButtonFrameRight", GameGetFrameNum() + 100)
        return
    end
    local air = ComponentGetValue2(state.damageModel, "air_in_lungs")
    local fly = ComponentGetValue2(state.dataComponent, "mFlyingTimeLeft")
    if state.target == nil or (body.HasAmbrosia(ctx.my_player.entity) and state.initTimer > no_shoot_time + 4) then
        state.controlA = false
        state.controlD = false
        state.controlW = false
        state.controlS = false
        state.stopY = false
        state.swapSide = false
        state.onRight = false
        local start = (state.damageType == 32 or state.initTimer < no_shoot_time)
            and ComponentGetValue2(state.damageModel, "mLiquidCount") ~= 0
        state.damageType = 0
        if start or state.move > GameGetFrameNum() then
            if start then
                state.move = GameGetFrameNum() + 120
            end
            state.controlW = true
            local did_hit_4, _, _ = RaytracePlatforms(my_x, my_y, my_x - 128, my_y)
            if not did_hit_4 or state.stick then
                state.stick = true
                state.controlA = true
            else
                state.controlD = true
            end
        else
            state.move = -1
        end

        seek_air(air, fly)
        return
    end
    if state.attackFoot then
        state.stopY = false
        state.rest = false
    end
    local t_x, t_y = EntityGetTransform(state.target)
    local dist = my_x - t_x
    local dy = my_y - t_y
    if
        dist * dist + dy * dy > 132 * 132
        and state.teleportWand ~= nil
        and state.attackWand ~= state.teleportWand
        and GameGetFrameNum() % 100 == 0
        and not state.lastDidHit
    then
        state.attackWand = state.teleportWand
        state.changedHeld = true
    end
    local LIM = state.giveSpace
    if state.swapSide and (state.onRight ~= (my_x > t_x) or GameGetFrameNum() % 300 == 299) then
        state.swapSide = false
        state.giveSpace = 100
    end
    if state.swapSide then
        LIM = 0
        state.giveSpace = 100
    end
    local is_froze = body.IsFrozen(state.target)
    if is_froze or state.kickMode then
        state.giveSpace = 4
    end
    if dist > 0 then
        state.controlA = dist > LIM
        state.controlD = not state.controlA
    else
        state.controlD = -dist > LIM
        state.controlA = not state.controlD
    end
    if not state.stopY and ((state.lastDidHit and t_y < my_y + 80) or t_y < my_y) and (GameGetFrameNum() % 300) < 200 then
        state.controlW = true
        local did_hit, _, _ = RaytracePlatforms(my_x, my_y, my_x, my_y - 12)
        if did_hit then
            state.controlW = false
            state.stopY = true
            did_hit_down, _, _ = RaytracePlatforms(my_x, my_y, my_x, my_y + 12)
            if did_hit_down then
                widen_space(dist)
            end
        end
    else
        if state.stopY and (GameGetFrameNum() % 300) > 200 then
            state.stopY = false
        end
        state.controlW = (GameGetFrameNum() % 60) > 45
    end

    if state.lastDidHit and t_y < my_y + 40 then
        local did_hit_1, _, _ = RaytracePlatforms(my_x, my_y, t_x, my_y)
        local did_hit_2, _, _ = RaytracePlatforms(t_x, my_y, t_x, t_y)
        if did_hit_1 and not did_hit_2 then
            state.swapSide = true
            state.onRight = my_x > t_x
        end
    end

    local did_hit_1, _, _ = RaytracePlatforms(my_x, my_y, my_x + 16, my_y)
    local did_hit_2, _, _ = RaytracePlatforms(my_x, my_y, my_x - 16, my_y)
    if (dist > 0 and dist > state.giveSpace and did_hit_2) or (dist < 0 and -dist > state.giveSpace and did_hit_1) then
        widen_space(dist)
    elseif state.giveSpace > 200 then
        local did_hit_3, _, _ = RaytracePlatforms(my_x, my_y, my_x + 100, my_y)
        local did_hit_4, _, _ = RaytracePlatforms(my_x, my_y, my_x - 100, my_y)
        if (dist > 0 and not did_hit_3) or (dist < 0 and not did_hit_4) then
            state.swapSide = true
        end
    end
    if (did_hit_1 and my_x > t_x) or (did_hit_2 and my_x < t_x) then
        state.swapSide = true
        state.onRight = my_x > t_x
    end

    if fly < 0.2 and GameGetFrameNum() % 300 > 250 then
        state.rest = true
        state.giveSpace = state.giveSpace + 10
        state.swapSide = false
    end
    if state.rest and GameGetFrameNum() % 300 == 60 then
        state.rest = false
    end
    if state.rest or state.stopY then
        state.controlW = false
    end
    if state.bathe then
        state.controlA = false
        state.controlD = false
    end
    if GameGetFrameNum() % 20 == 0 and not state.lastDidHit then
        if state.giveSpace > 50 then
            state.giveSpace = state.giveSpace - 10
        else
            state.giveSpace = 100
        end
    end

    local closest = { 500 * 500, 500, 500 }
    for i = #state.stayAway, 1, -1 do
        local pos = state.stayAway[i]
        local x, y = pos[1], pos[2]
        if (pos[3] ~= nil and not EntityGetIsAlive(pos[3])) or (pos[4] ~= nil and pos[4] < GameGetFrameNum()) then
            table.remove(state.stayAway, i)
        else
            local pdx, pdy = x - my_x, y - my_y
            local r = pdx * pdx + pdy * pdy
            if r < closest[1] then
                closest = { r, pdx, pdy }
            end
        end
    end
    local pdx, pdy = closest[2], closest[3]
    if math.abs(pdy) < 60 and math.abs(pdx) < 55 then
        -- Move away from the point.
        steer_left(pdx >= 0)
        state.controlW = pdy >= 0
    end

    if ComponentGetValue2(state.damageModel, "mLiquidCount") == 0 then
        if state.damageType == 32 or state.materialGas > GameGetFrameNum() then
            local did_hit_down_10, _, _ = RaytracePlatforms(my_x, my_y, my_x, my_y + 10)
            if did_hit_down_10 then
                local did_hit_3, _, _ = RaytracePlatforms(my_x, my_y, my_x + 100, my_y)
                if not did_hit_3 then
                    avoid_point(my_x - 8, my_y + 8)
                else
                    avoid_point(my_x + 8, my_y + 8)
                end
            else
                avoid_point(my_x, my_y - 8)
                state.materialGas = GameGetFrameNum() + 30
                if (dist > 0 and did_hit_2) or (dist < 0 and did_hit_1) then
                    state.giveSpace = state.giveSpace + 10
                else
                    state.swapSide = true
                end
                state.controlW = false
            end
        else
            state.materialGas = -1
            continue_move(my_x > t_x)
        end
    elseif state.damageType == 32 or state.initTimer < no_shoot_time then
        avoid_point(my_x, my_y + 8)
        state.move = GameGetFrameNum() + 120
        state.controlW = true
        steer_left(my_x > t_x)
    else
        continue_move(my_x > t_x)
    end
    state.damageType = 0
    if (is_froze or state.kickMode) and math.abs(dist) < 10 and my_y < t_y then
        state.controlW = false
    end
    local did_hit_up, _, _ = RaytracePlatforms(my_x, my_y, my_x, my_y - 40)
    state.controlS = did_hit_up
    if did_hit_up and state.waterPotion ~= nil then
        state.controlW = false
    end
    seek_air(air, fly)
    if fly < 0.1 then
        state.controlW = false
    end
end

local function float()
    local character_data = EntityGetFirstComponentIncludingDisabled(ctx.my_player.entity, "CharacterDataComponent")
    ComponentSetValue2(character_data, "mVelocity", 0, -40)
end

local no_tp

-- Set the position, and set it again 30 frames later in case the body was moved
-- while the area loaded, then give a small upward push.
local function teleport(x, y)
    async(function()
        EntitySetTransform(ctx.my_player.entity, x, y)
        wait(30)
        EntitySetTransform(ctx.my_player.entity, x, y)
        float()
    end)
end

-- Where to put the notplayer for an area number, for each layout of the world.
-- Points marked `once` share the no_tp flag: only the first of them is ever used.
local AREA_EXITS = {
    -- np.GetGameModeNr() == 2
    nightmare = {
        [1] = { 191, 1514 },
        [2] = { 191, 4066 },
        [3] = { 191, 6626 },
        [4] = { 191, 10722 },
        [5] = { 3244, 13084, once = true },
        [6] = { 1900, 13100, once = true },
        [8] = { 6400, 15000 },
    },
    new_game_plus = {
        [1] = { 191, 1514 },
        [2] = { 191, 3040 },
        [3] = { 191, 6626 },
        [4] = { 191, 10722 },
        [5] = { 3244, 13084, once = true },
        [6] = { 1900, 13100, once = true },
        [8] = { 6400, 15000 },
    },
    normal = {
        [1] = { 191, 1514 },
        [2] = { 191, 3066 },
        [3] = { 191, 5114 },
        [4] = { 191, 6634 },
        [5] = { 191, 8696 },
        [6] = { 191, 10730 },
        [7] = { 3244, 13084, once = true },
        [8] = { 1900, 13100, once = true },
        [10] = { 6400, 15000 },
    },
}

local function teleport_to_area(area)
    local exits
    if np.GetGameModeNr() == 2 then
        exits = AREA_EXITS.nightmare
    elseif tonumber(SessionNumbersGetValue("NEW_GAME_PLUS_COUNT")) > 0 then
        exits = AREA_EXITS.new_game_plus
    else
        exits = AREA_EXITS.normal
    end
    local exit = exits[area]
    if exit == nil then
        return
    end
    if exit.once then
        if no_tp ~= nil then
            return
        end
        no_tp = true
    end
    teleport(exit[1], exit[2])
end

local function teleport_to_next_hm()
    -- main x area -5646 < x < 5120
    -- main y area -1400 < y < 14336
    -- 1st area, y < 1104, exit  191,  1514
    -- 2nd area, y < 2640, exit  191,  3066
    -- 3rd area, y < 4688, exit  191,  5114
    -- 4th area, y < 6224, exit  191,  6634
    -- 5th area, y < 8272, exit  191,  8696
    -- 6th area, y < 10320, exit 191,  10730
    -- 7th area, y < 12880, exit 3244, 13084
    local my_area_num = -1
    local others_area_num = 100
    for peer_id, player_data in pairs(ctx.players) do
        local player = player_data.entity
        local x, y = EntityGetTransform(player)
        if x == nil or tether.not_in_normal_area(x, y) then
            return
        end
        if peer_id == ctx.my_id then
            my_area_num = tether.position_to_area_number(x, y, true)
        elseif is_suitable_target(player) then
            local area_num = tether.position_to_area_number(x, y)
            if area_num < others_area_num then
                others_area_num = area_num
            end
        end
    end
    if my_area_num < others_area_num then
        teleport_to_area(others_area_num - 1)
    end
end

local function teleport_outside_cursed()
    if np.GetGameModeNr() == 2 then
        return
    end
    local x, _ = EntityGetTransform(ctx.my_player.entity)
    local how_far_right = (x - (BiomeMapGetSize() * 256)) % (BiomeMapGetSize() * 512)
    if how_far_right <= 512 or how_far_right >= (BiomeMapGetSize() * 512) - 512 then
        teleport(14074, -820)
    end
end

-- Wand choices made each frame just before the body decides what to hold.
local function update_wands()
    if state.initTimer == 10 then
        state.attackWand = wandfinder.find_attack_wand({ state.attackWand })
    end
    if state.initTimer == 40 then
        state.attackWand = wandfinder.find_attack_wand({})
    end
    if GameGetFrameNum() % 20 == 5 then
        find_new_wand()
    end
end

local function better_player(length, did_hit, new_has_ambrosia, new_target_is_polied)
    return (
        state.lastLength == nil
        or (
            not did_hit
            and (
                (state.lastLength > length or state.lastDidHit)
                or (new_target_is_polied and not state.targetIsPolied)
                or (not new_has_ambrosia and state.targetHasAmbrosia)
            )
        )
    )
end

local function clear_target()
    state.target = nil
    state.lastLength = nil
    state.lastDidHit = true
    state.targetHasAmbrosia = false
    state.targetIsPolied = false
end

local function find_target()
    local ch_x, ch_y = EntityGetTransform(ctx.my_player.entity)
    local potential_targets = EntityGetInRadiusWithTag(ch_x, ch_y, MAX_RADIUS, "ew_client") or {}
    local x, y = body.HandPos()

    if state.target ~= nil then
        local x1, y1 = EntityGetTransform(state.target)
        if x1 == nil then
            clear_target()
        else
            local dx = x - x1
            local dy = y - y1
            state.lastLength = dx * dx + dy * dy
            if
                not is_suitable_target(state.target)
                or (state.lastLength > (MAX_RADIUS + 128) * (MAX_RADIUS + 128))
                or (IsInvisible(state.target) and state.lastLength > (INVIS_RANGE + 32) * (INVIS_RANGE + 32))
            then
                clear_target()
            end
        end
    end
    if state.target ~= nil then
        local t_x, t_y = target_center(state.target)
        state.aimUp = false
        state.aimDown = false
        -- Aim at the first offset with a clear line; did_hit stays true only if all are blocked.
        local did_hit
        for _, offset in ipairs(AIM_OFFSETS) do
            did_hit = RaytracePlatforms(x, y, t_x, t_y + offset)
            if not did_hit then
                set_aim_offset(offset)
                break
            end
        end
        state.lastDidHit = did_hit
        state.targetHasAmbrosia = body.HasAmbrosia(state.target)
        state.targetIsPolied = EntityHasTag(state.target, "polymorphed")
    end

    for _, potential_target in ipairs(potential_targets) do
        if is_suitable_target(potential_target) then
            local t_x, t_y = target_center(potential_target)
            local dx = x - t_x
            local dy = y - t_y
            local length = dx * dx + dy * dy
            if
                (IsInvisible(potential_target) and length > INVIS_RANGE * INVIS_RANGE)
                or state.target == potential_target
            then
                goto continue
            end
            local new_has_ambrosia = body.HasAmbrosia(potential_target)
            local new_target_is_polied = EntityHasTag(state.target, "polymorphed")
            -- Take the first offset that makes this a better target. A clear line that
            -- isn't better stops the search, a blocked one tries the next offset.
            local did_hit
            local success = false
            for n, offset in ipairs(AIM_OFFSETS) do
                local hit = RaytracePlatforms(x, y, t_x, t_y + offset)
                if n == 1 then
                    did_hit = hit
                end
                if better_player(length, hit, new_has_ambrosia, new_target_is_polied) then
                    success = true
                    set_aim_offset(offset)
                    break
                elseif not hit then
                    break
                end
            end
            if success and (not IsInvisible(potential_target) or not did_hit) then
                state.lastLength = length
                state.lastDidHit = did_hit
                state.targetHasAmbrosia = new_has_ambrosia
                state.targetIsPolied = new_target_is_polied
                state.target = potential_target
            end
            ::continue::
        end
    end
    if state.lastDidHit then
        local root_id = ctx.my_player.entity
        local pos_x, pos_y = EntityGetTransform(root_id)
        for _, id in pairs(EntityGetInRadiusWithTag(pos_x, pos_y, 256, "mortal")) do
            if
                EntityGetFilename(id) ~= "data/entities/misc/invisibility_last_known_player_position.xml"
                and EntityGetComponent(id, "GenomeDataComponent") ~= nil
                and EntityGetComponent(root_id, "GenomeDataComponent") ~= nil
                and EntityGetHerdRelation(root_id, id) < 40
                and EntityGetFilename(id) ~= "data/entities/misc/perks/lukki_minion.xml"
                and not EntityHasTag(id, "ew_notplayer")
            then
                local t_x, t_y = EntityGetTransform(id)
                local did_hit, _, _ = RaytracePlatforms(x, y, t_x, t_y)
                local dx = x - t_x
                local dy = y - t_y
                local length = dx * dx + dy * dy
                if
                    not did_hit
                    and (state.lastDidHit or length < state.lastLength)
                    and not (IsInvisible(id) and length > INVIS_RANGE * INVIS_RANGE)
                then
                    state.lastDidHit = false
                    state.target = id
                    state.lastLength = length
                    state.targetIsPolied = false
                    state.targetHasAmbrosia = false
                end
            end
        end
    end
end

local function cycle_wands()
    if
        state.target ~= nil
        and state.waterPotion == nil
        and state.goodPotion == nil
        and state.badPotion == nil
        and not state.lastDidHit
        and state.initTimer > no_shoot_time
    then
        local hp = util.get_ent_health(state.target)
        local good_wands = list_for_target(state.goodWands)
        if state.targetHp[1] == hp then
            local f = state.targetHp[2] + 64
            if table.contains(good_wands, state.attackWand) then
                f = f + 256
            end
            if GameGetFrameNum() == f then
                local bad_wands = list_for_target(state.badWands)
                if not table.contains(bad_wands, state.attackWand) then
                    table.insert(bad_wands, state.attackWand)
                end
                state.attackWand = find_usable_wand()
                if state.attackWand == nil then
                    state.badWands[state.target or 1] = {}
                    state.attackWand = wandfinder.find_attack_wand(state.emptyWands)
                end
                state.changedHeld = true
                state.targetHp = { -1, -1 }
            end
        else
            if state.targetHp[1] ~= -1 and not table.contains(good_wands, state.attackWand) then
                table.insert(good_wands, state.attackWand)
            end
            state.targetHp = { hp, GameGetFrameNum() }
        end
    else
        state.targetHp = { -1, -1 }
    end
end

local function stay_away_from()
    local mx, my = EntityGetTransform(ctx.my_player.entity)
    if GameGetFrameNum() % 4 == 0 then
        for _, proj in ipairs(EntityGetInRadiusWithTag(mx, my, 256, "projectile")) do
            if not table.contains(state.ignore, proj) then
                local com = EntityGetFirstComponentIncludingDisabled(proj, "ProjectileComponent")
                local name = EntityGetFilename(proj)
                if
                    name == "data/entities/projectiles/deck/regeneration_field.xml"
                    or name == "data/entities/projectiles/deck/shield_field.xml"
                    or name == "data/entities/projectiles/deck/temporary_wall.xml"
                    or name == "data/entities/projectiles/deck/temporary_platform.xml"
                    or (
                        com ~= nil
                        and ComponentGetValue2(com, "mShooterHerdId") == state.herdId
                        and (
                            ComponentGetValue2(com, "friendly_fire")
                            or (
                                ComponentGetValue2(com, "collide_with_shooter_frames") == -1
                                and ComponentGetValue2(com, "mWhoShot") == ctx.my_player.entity
                            )
                        )
                    )
                then
                    table.insert(state.ignore, proj)
                    goto continue
                end
                local x, y = EntityGetTransform(proj)
                state.stationaryCheck[proj] = { x, y }
            end
            ::continue::
        end
    elseif GameGetFrameNum() % 4 == 2 then
        for _, proj in ipairs(EntityGetInRadiusWithTag(mx, my, 256, "projectile")) do
            local x, y = EntityGetTransform(proj)
            local p = state.stationaryCheck[proj]
            if p ~= nil then
                table.insert(state.ignore, proj)
                if p[1] == x and p[2] == y then
                    table.insert(state.stayAway, { x, y, proj })
                end
            end
        end
        state.stationaryCheck = {}
    end
    if GameGetFrameNum() % 10 == 6 then
        for _, ent in ipairs(EntityGetInRadius(mx, my, 256)) do
            if
                EntityGetFirstComponentIncludingDisabled(ent, "TeleportComponent") ~= nil
                and not table.contains(state.ignore, ent)
            then
                table.insert(state.ignore, ent)
                local x, y = EntityGetTransform(ent)
                table.insert(state.stayAway, { x, y, ent })
            end
        end
    end
end

local function update()
    local var =
        EntityGetFirstComponentIncludingDisabled(ctx.my_player.entity, "VariableStorageComponent", "ew_damage_tracker")
    state.damageType = ComponentGetValue2(var, "value_int")
    -- No taking control back, even after pressing esc.
    ComponentSetValue2(state.controlComponent, "enabled", false)
    if
        InputIsKeyJustDown(43)
        or (not (ModSettingGet("quant.ew.no_gamepad") or false) and InputIsJoystickButtonJustDown(0, 16))
    then
        local active = not ComponentGetValue2(state.invComponent, "mActive")
        ComponentSetValue2(state.invComponent, "mActive", active)
        spectate.disable_throwing(active)
    end
    if GameHasFlagRun("ending_game_completed") then
        return
    end

    state.initTimer = state.initTimer + 1

    find_target()

    local do_kick = state.lastLength ~= nil and state.lastLength < 100

    update_wands()
    body.HoldSomething(state)

    if state.isPheromoned == -120 and body.IsCharmed(ctx.my_player.entity) then
        state.isPheromoned = GameGetFrameNum()
    end
    if do_kick and state.kickWait + 24 < GameGetFrameNum() then
        state.kickWait = GameGetFrameNum()
        body.Press(state, "Kick", true)
    else
        body.Press(state, "Kick", false)
    end
    choose_wand_actions()
    choose_movement()

    body.Press(state, "Left", state.controlA, state.wasA)
    state.wasA = state.controlA

    body.Press(state, "Right", state.controlD, state.wasD)
    state.wasD = state.controlD

    local down = state.controlS and not state.controlW
    body.Press(state, "Down", down, state.wasS)
    body.Press(state, "Up", state.controlW, state.wasW)
    body.Press(state, "Fly", state.controlW, state.wasW)
    state.wasS = down
    state.wasW = state.controlW
    local _, y_n = EntityGetTransform(ctx.my_player.entity)
    ComponentSetValue2(state.controlComponent, "mFlyingTargetY", y_n - 10)

    if (GameGetFrameNum() % 60) == 59 then
        teleport_to_next_hm()
        teleport_outside_cursed()
    end
    EntityRemoveIngestionStatusEffect(ctx.my_player.entity, "CHARM")

    cycle_wands()

    stay_away_from()

    ComponentSetValue2(var, "value_int", 0)
end

function module.on_world_update()
    local active = GameHasFlagRun("ew_flag_notplayer_active")
        and not ctx.proxy_opt.perma_death
        and not ctx.proxy_opt.no_notplayer
    if active and EntityGetIsAlive(ctx.my_player.entity) and EntityHasTag(ctx.my_player.entity, "ew_notplayer") then
        if state == nil then
            init_state()
        end
        update()
    else
        state = nil
    end
end

return module
