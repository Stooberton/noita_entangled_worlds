-- The AI that plays a dead player's body (the notplayer) in local health mode. It runs only on
-- the dead player's own machine; other peers see the body through the usual player sync.
--
-- body.lua knows the notplayer itself (status, potions, held item, buttons), combat.lua does
-- the fighting and movement/ the getting around. This file sets them up and runs one frame.
local body     = dofile_once("mods/quant.ew/files/system/notplayer_ai/body.lua")
local combat   = dofile_once("mods/quant.ew/files/system/notplayer_ai/combat.lua")
local movement = dofile_once("mods/quant.ew/files/system/notplayer_ai/movement/movement.lua")
local spectate = dofile_once("mods/quant.ew/files/system/spectate/spectate.lua")

-- TODO lake music box

-- TODO inventory bug, maybe from unobtainable status?

-- TODO lukki legs prob need time to init before being killed from load in

local module = {}

-- The AI's state for the current notplayer; nil while there is none.
local state

-- Builds a fresh state for a new notplayer. Defined in the Setup section.
local initState

do -- MARK: Setup
	local RETICLE = {
		_tags             = "aiming_reticle",
		alpha             = 1,
		image_file        = "data/ui_gfx/mouse_cursor.png",
		ui_is_parent      = false,
		offset_x          = 6,
		offset_y          = 35,
		has_special_scale = true,
		special_scale_x   = 1,
		special_scale_y   = 1,
		z_index           = -10000,
		emissive          = true,
	}

	-- Effects given with the no_material_damage option.
	local MATERIAL_PROTECTION_EFFECTS = {
		"data/entities/misc/effect_protection_fire.xml",
		"data/entities/misc/effect_protection_radioactivity.xml",
		"data/entities/misc/effect_breath_underwater.xml",
		"data/entities/misc/effect_stun_protection_electricity.xml",
		"data/entities/misc/effect_stun_protection_freeze.xml",
	}

	-- damage_tracker.lua writes the damage types it takes into the VariableStorageComponent.
	local DAMAGE_TRACKER = {
		script_damage_received = "mods/quant.ew/files/system/notplayer_ai/damage_tracker.lua",
	}
	local DAMAGE_STORAGE = {
		_tags     = "ew_damage_tracker",
		name      = "ew_damage_tracker",
		value_int = 0,
	}

	function initState()
		local player = ctx.my_player.entity

		EntityAddTag(player, "teleportable")
		EntityAddComponent2(player, "SpriteComponent", RETICLE)

		local damageModel = EntityGetFirstComponentIncludingDisabled(player, "DamageModelComponent")

		if ctx.proxy_opt.no_material_damage then
			ComponentSetValue2(damageModel, "materials_damage", false)

			for _, effect in ipairs(MATERIAL_PROTECTION_EFFECTS) do
				LoadGameEffectEntityTo(player, effect)
			end
		end

		-- Remove a charm it died with, and note what else it has.
		local hasAttackFoot    = false
		local isElectricImmune = false

		for _, child in ipairs(body.Children(player)) do
			if EntityHasTag(child, "attack_foot_walker") then
				hasAttackFoot = true
			end

			local com = EntityGetFirstComponentIncludingDisabled(child, "GameEffectComponent")

			if com ~= nil then
				if ComponentGetValue2(com, "effect") == "CHARM" then
					EntityKill(child)
				end

				if ComponentGetValue2(com, "effect") == "PROTECTION_ELECTRICITY" then
					isElectricImmune = true
				end
			end
		end

		local genome = EntityGetFirstComponentIncludingDisabled(player, "GenomeDataComponent")
		ComponentSetValue2(genome, "berserk_dont_attack_friends", true)

		state = {
			controlComponent = EntityGetFirstComponentIncludingDisabled(player, "ControlsComponent"),
			invComponent     = EntityGetFirstComponentIncludingDisabled(player, "InventoryGuiComponent"),
			inv2Component    = EntityGetFirstComponentIncludingDisabled(player, "Inventory2Component"),
			dataComponent    = EntityGetFirstComponentIncludingDisabled(player, "CharacterDataComponent"),
			damageModel      = damageModel,
			isElectricImmune = isElectricImmune,
			hasAttackFoot    = hasAttackFoot,
			herdId           = ComponentGetValue2(genome, "herd_id"),

			-- Frames since this notplayer started.
			initTimer = 0,

			-- Damage types taken since the last frame, from damage_tracker.lua.
			damageType = 0,
		}

		body.Init(state)
		combat.Init(state)
		movement.Init(state)

		EntityAddComponent2(player, "LuaComponent", DAMAGE_TRACKER)
		EntityAddComponent2(player, "VariableStorageComponent", DAMAGE_STORAGE)
	end
end

do -- MARK: Update
	-- Tab on the keyboard, and the gamepad button, that open the inventory for the spectating player.
	local INVENTORY_KEY            = 43
	local INVENTORY_GAMEPAD_BUTTON = 16

	-- The spectating player can still open the notplayer's inventory, but cannot take control.
	local function handleSpectatorInput()
		local useGamepad     = not (ModSettingGet("quant.ew.no_gamepad") or false)
		local gamepadPressed = useGamepad and InputIsJoystickButtonJustDown(0, INVENTORY_GAMEPAD_BUTTON)

		if not (InputIsKeyJustDown(INVENTORY_KEY) or gamepadPressed) then return end

		local active = not ComponentGetValue2(state.invComponent, "mActive")
		ComponentSetValue2(state.invComponent, "mActive", active)
		spectate.disable_throwing(active)
	end

	local function update()
		local player  = ctx.my_player.entity
		local tracker = EntityGetFirstComponentIncludingDisabled(
			player,
			"VariableStorageComponent",
			"ew_damage_tracker"
		)

		state.damageType = ComponentGetValue2(tracker, "value_int")

		-- No taking control back, even after pressing esc.
		ComponentSetValue2(state.controlComponent, "enabled", false)
		handleSpectatorInput()

		if GameHasFlagRun("ending_game_completed") then return end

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
		EntityRemoveIngestionStatusEffect(player, "CHARM")

		combat.CycleWands(state)
		movement.AvoidHazards(state)

		ComponentSetValue2(tracker, "value_int", 0)
	end

	function module.on_world_update()
		local player = ctx.my_player.entity
		local active = GameHasFlagRun("ew_flag_notplayer_active")
			and not ctx.proxy_opt.perma_death
			and not ctx.proxy_opt.no_notplayer
		local isNotplayer = EntityGetIsAlive(player) and EntityHasTag(player, "ew_notplayer")

		if not (active and isNotplayer) then
			state = nil

			return
		end

		if state == nil then
			initState()
		end

		update()
	end
end

return module
