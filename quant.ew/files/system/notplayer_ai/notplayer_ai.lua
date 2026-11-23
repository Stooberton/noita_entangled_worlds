local body = dofile_once("mods/quant.ew/files/system/notplayer_ai/body.lua")
local combat = dofile_once("mods/quant.ew/files/system/notplayer_ai/combat.lua")
local movement = dofile_once("mods/quant.ew/files/system/notplayer_ai/movement.lua")
local spectate = dofile_once("mods/quant.ew/files/system/spectate/spectate.lua")

--TODO lake music box

--TODO inventory bug, maybe from unobtainable status?

--TODO lukki legs prob need time to init before being killed from load in

local state

local module = {}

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

        initTimer = 0,

        hasAttackFoot = attack_foot,

        damageType = 0,

        herdId = ComponentGetValue2(genome, "herd_id"),
    }
    body.Init(state)
    combat.Init(state)
    movement.Init(state)
    EntityAddComponent2(ctx.my_player.entity, "LuaComponent", {
        script_damage_received = "mods/quant.ew/files/system/notplayer_ai/damage_tracker.lua",
    })
    EntityAddComponent2(ctx.my_player.entity, "VariableStorageComponent", {
        _tags = "ew_damage_tracker",
        name = "ew_damage_tracker",
        value_int = 0,
    })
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

    combat.FindTarget(state)

    combat.UpdateWands(state)
    body.HoldSomething(state)

    combat.NoticeCharm(state)
    combat.Kick(state)
    combat.ChooseWandActions(state)
    movement.ChooseMovement(state)
    movement.ApplyControls(state)
    movement.Travel()
    EntityRemoveIngestionStatusEffect(ctx.my_player.entity, "CHARM")

    combat.CycleWands(state)

    movement.AvoidHazards(state)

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
