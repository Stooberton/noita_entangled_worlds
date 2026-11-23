-- The notplayer's awareness of itself: its status, what it carries, what it holds, and
-- the buttons it presses.
local spectate = dofile_once("mods/quant.ew/files/system/spectate/spectate.lua")

local body = {}

do -- MARK: Shared Constants
	-- Frames after the notplayer appears before it starts to attack.
	body.NO_SHOOT_TIME = 100

	-- Bit of GetDamageDetails().damage_types. The engine lists the types as DAMAGE_MELEE (1),
	-- DAMAGE_PROJECTILE (2), DAMAGE_EXPLOSION (4), DAMAGE_BITE (8), DAMAGE_FIRE (16), DAMAGE_MATERIAL (32).
	body.DAMAGE_MATERIAL = 32
end

do -- MARK: Status
	-- StatusEffectDataComponent.stain_effects is indexed by position in
	-- data/scripts/status_effects/status_list.lua, plus one.
	local STAIN_POISONED       = 8
	local STAIN_CHARM          = 17
	local STAIN_PROTECTION_ALL = 24

	-- A stain weaker than this does not count.
	local STAIN_THRESHOLD = 0.15

	-- At or below this share of max hp, radioactivity is no longer a reason to douse.
	local TOXIC_IGNORE_HP_FRACTION = 0.05

	-- Whether a stain is strong enough to count. nil when the entity has no StatusEffectDataComponent.
	local function hasStain(entity, index)
		local com = EntityGetFirstComponentIncludingDisabled(entity, "StatusEffectDataComponent")
		if com == nil then return end

		local stains = ComponentGetValue2(com, "stain_effects")

		return stains ~= nil and stains[index] ~= nil and stains[index] >= STAIN_THRESHOLD
	end

	-- The effects of an entity's game effect children, as a set of effect names.
	local function effectsOf(entity)
		local effects = {}

		for _, child in ipairs(EntityGetAllChildren(entity) or {}) do
			local com = EntityGetFirstComponent(child, "GameEffectComponent")

			if com ~= nil then
				effects[ComponentGetValue2(com, "effect")] = true
			end
		end

		return effects
	end

	function body.IsCharmed(entity)
		return hasStain(entity, STAIN_CHARM)
	end

	-- Ambrosia gives the PROTECTION_ALL stain.
	function body.HasAmbrosia(entity)
		return hasStain(entity, STAIN_PROTECTION_ALL)
	end

	function body.IsFrozen(entity)
		local effects = effectsOf(entity)

		return effects.FROZEN == true and not effects.PROTECTION_MELEE
	end

	-- Whether the entity is burning, radioactive or poisoned, and has no protection against it.
	function body.NeedsDouse(entity)
		local damageModel = EntityGetFirstComponentIncludingDisabled(entity, "DamageModelComponent")
		local effects     = effectsOf(entity)
		local fireProof   = effects.PROTECTION_FIRE == true
		local toxicProof  = effects.PROTECTION_RADIOACTIVITY == true

		if damageModel ~= nil then
			local hp    = ComponentGetValue2(damageModel, "hp")
			local maxHp = ComponentGetValue2(damageModel, "max_hp")

			if hp / maxHp <= TOXIC_IGNORE_HP_FRACTION then
				toxicProof = true
			end
		end

		local burning = effects.ON_FIRE and not fireProof
		local toxic   = effects.RADIOACTIVE and not toxicProof
		if burning or toxic then return true end

		return hasStain(entity, STAIN_POISONED) == true
	end

	-- World position of the notplayer's hand, where shots and throws start.
	function body.HandPos()
		local arm = EntityGetAllChildren(ctx.my_player.entity, "player_arm_r")[1]

		return EntityGetHotspot(arm, "hand", true)
	end
end

do -- MARK: Potions
	-- Liquids worth throwing at a target.
	local BAD_MATERIALS = {
		"magic_liquid_random_polymorph",
		"magic_liquid_polymorph",
		"magic_liquid_unstable_polymorph",
		"acid",
		"creepy_liquid",
		"cursed_liquid",
		"liquid_fire",
		"liquid_fire_weak",
		"poison",
		"just_death",
		"lava",
		"pus",
		"material_confusion",
		"material_darkness",
		"mimic_liquid",
		"void_liquid",
		"magic_liquid_weakness",
		--"magic_liquid_teleportation",
		--"magic_liquid_unstable_teleportation",
		"beer",
		"alcohol",
		"sima",
		"blood_cold",
		"juhannussima",
		"slime",
		"slime_yellow",
		"slime_green",
	}

	-- Liquids worth pouring on itself.
	local GOOD_MATERIALS = {
		"magic_liquid_movement_faster",
		"magic_liquid_protection_all",
		"magic_liquid_berserk",
		"magic_liquid_mana_regeneration",
		"magic_liquid_faster_levitation_and_movement",
		"magic_liquid_hp_regeneration",
		--"magic_liquid_invisibility",
		"magic_liquid_faster_levitation",
		"magic_liquid_hp_regeneration_unstable",
	}

	-- Liquids that put out fire and wash off stains.
	local WATER_MATERIALS = { "water", "swamp", "water_swamp", "water_salt", "blood", "mud", "snow" }

	-- Fewest units of a matching liquid for a flask to count, and the lower limit for water.
	local MIN_POTION_AMOUNT = 500
	local MIN_WATER_AMOUNT  = 100

	local DIE_FILE       = "data/entities/items/pickup/physics_die.xml"
	local GREED_DIE_FILE = "data/entities/items/pickup/physics_greed_die.xml"

	-- The material lists as sets, built on first use, so a membership test is one lookup.
	local nameSets = {}

	local function nameSet(list)
		local set = nameSets[list]
		if set ~= nil then return set end

		set = {}
		for _, name in ipairs(list) do
			set[name] = true
		end
		nameSets[list] = set

		return set
	end

	local function quickInventory(entity)
		local items

		for _, child in ipairs(EntityGetAllChildren(entity) or {}) do
			if EntityGetName(child) == "inventory_quick" then
				items = child
			end
		end

		return items
	end

	-- How much of a container's contents is a material in `list`, and how much is not.
	local function materialAmounts(item, list)
		local mat = EntityGetFirstComponent(item, "MaterialInventoryComponent")
		if mat == nil then return 0, 0 end

		local names    = nameSet(list)
		local matching = 0
		local other    = 0

		for id, amount in pairs(ComponentGetValue2(mat, "count_per_material_type") or {}) do
			if amount ~= 0 then
				if names[CellFactory_GetName(id - 1)] then
					matching = matching + amount
				else
					other = other + amount
				end
			end
		end

		return matching, other
	end

	-- Flasks in the quick inventory with enough of a liquid from `list`. The bad list also
	-- takes the throwable items: tablets, thunderstones, evil eyes and dice.
	local function getPotionsOfType(list)
		local potions = {}
		local items   = quickInventory(ctx.my_player.entity)
		if items == nil then return potions end

		local isBad   = list == BAD_MATERIALS
		local isWater = list == WATER_MATERIALS

		for _, item in ipairs(EntityGetAllChildren(items) or {}) do
			if EntityHasTag(item, "potion") then
				local total = materialAmounts(item, list)

				if total >= MIN_POTION_AMOUNT or (isWater and total >= MIN_WATER_AMOUNT) then
					table.insert(potions, item)
				end
			elseif isBad then
				local name      = EntityGetFilename(item)
				local isTablet  = EntityHasTag(item, "evil_eye")
					or EntityHasTag(item, "thunderstone")
					or EntityHasTag(item, "normal_tablet")
				local isDie     = name == DIE_FILE or name == GREED_DIE_FILE

				if isTablet or isDie then
					table.insert(potions, item)
				end
			end
		end

		return potions
	end

	local function isPotionOfType(item, list)
		local matching, other = materialAmounts(item, list)

		return matching >= other and matching ~= 0
	end

	function body.Init(state)
		state.items        = quickInventory(ctx.my_player.entity)
		state.expectedHeld = nil
		state.changedHeld  = false
		state.stopPotion   = false
		state.bathe        = false
		state.throwWater   = false
		state.hadPotion    = false

		state.badPotions   = getPotionsOfType(BAD_MATERIALS)
		state.goodPotions  = getPotionsOfType(GOOD_MATERIALS)
		state.waterPotions = getPotionsOfType(WATER_MATERIALS)
		state.badPotion    = nil
		state.goodPotion   = nil
		state.waterPotion  = nil
	end

	do -- MARK: Held Item
		-- The potion cycle: within each POTION_CYCLE frames, bad potions are only picked up after
		-- BAD_POTION_WINDOW, good ones only before GOOD_POTION_WINDOW. bathe ends at BATHE_END,
		-- and a stopped potion may be tried again from POTION_RETRY.
		local POTION_CYCLE       = 120
		local BAD_POTION_WINDOW  = 100
		local GOOD_POTION_WINDOW = 20
		local BATHE_END          = 40
		local POTION_RETRY       = 60

		-- Frames after the notplayer appears before it uses potions at all.
		local POTION_START_TIME = 120

		-- How far below a good potion needs ground, since it is thrown straight down.
		local GROUND_CHECK_DEPTH = 25

		-- mLiquidCount above which the target counts as standing in liquid.
		local TARGET_IN_LIQUID = 20

		local PITY_CHECK_INTERVAL = 10
		local EMPTY_POTION_FILE   = "data/entities/items/pickup/potion_empty.xml"

		local function dropWaterPotion(state)
			state.waterPotion = nil
			state.throwWater  = false
			state.bathe       = false
			state.changedHeld = true
		end

		-- Hold `item`. If `field` (a state key such as "badPotion") is empty, record the item there.
		local function holdItem(state, item, field)
			state.expectedHeld = item
			np.SetActiveHeldEntity(ctx.my_player.entity, item, false, false)

			if field ~= nil and state[field] == nil then
				state[field]      = item
				state.changedHeld = true
			end
		end

		-- Which bad potion slot to use: a tablet at a polymorphed target, a thunderstone at a target
		-- standing in liquid, otherwise the first. The second value is whether a tablet was chosen.
		local function chooseThrowable(state)
			if state.target == nil then return 1, false end

			local polied  = EntityHasTag(state.target, "polymorphed")
			local damage  = EntityGetFirstComponentIncludingDisabled(state.target, "DamageModelComponent")
			local inWater = ComponentGetValue2(damage, "mLiquidCount") > TARGET_IN_LIQUID

			for index, item in ipairs(state.badPotions) do
				if polied and EntityHasTag(item, "normal_tablet") then
					return index, true
				elseif inWater and EntityHasTag(item, "thunderstone") then
					return index, true
				end
			end

			return 1, false
		end

		-- When the last flask is gone, add an empty one to the quick inventory.
		local function givePityPotion(state)
			local hasPotion = false

			for _, item in ipairs(EntityGetAllChildren(state.items)) do
				if EntityHasTag(item, "potion") then
					hasPotion = true
				end
			end

			state.hadPotion = false
			if hasPotion then return end

			local potion = EntityLoad(EMPTY_POTION_FILE, 0, 0)
			EntityAddChild(state.items, potion)
			EntitySetComponentsWithTagEnabled(potion, "enabled_in_world", false)
			EntitySetComponentsWithTagEnabled(potion, "enabled_in_hand", false)
			EntitySetComponentsWithTagEnabled(potion, "enabled_in_inventory", true)

			local emitter = EntityGetFirstComponentIncludingDisabled(potion, "SpriteParticleEmitterComponent")
			EntitySetComponentIsEnabled(potion, emitter, false)
		end

		-- Decide what to hold this frame (water, a bad potion, a good potion or the attack wand) and
		-- put it in hand.
		function body.HoldSomething(state)
			local player    = ctx.my_player.entity
			local x, y      = EntityGetTransform(player)
			local inventory = EntityGetFirstComponent(player, "Inventory2Component")
			local holding   = ComponentGetValue2(inventory, "mActualActiveItem")

			local throwIndex, tablet = chooseThrowable(state)

			-- A potion that was in hand and no longer is has been used up.
			if state.badPotion ~= nil and holding ~= state.badPotion then
				table.remove(state.badPotions, throwIndex)
				state.badPotion   = nil
				state.stopPotion  = true
				state.changedHeld = true
			end

			if state.goodPotion ~= nil and holding ~= state.goodPotion then
				table.remove(state.goodPotions, 1)
				state.goodPotion  = nil
				state.stopPotion  = true
				state.bathe       = true
				state.changedHeld = true
			end

			local douse            = body.NeedsDouse(player)
			local targetIsAmbrosia = body.HasAmbrosia(state.target) and not state.lastDidHit
			local firstWater       = state.waterPotions[1]

			if firstWater == nil or not isPotionOfType(firstWater, WATER_MATERIALS) then
				table.remove(state.waterPotions, 1)

				if state.waterPotion ~= nil then
					dropWaterPotion(state)
				end
			end

			if state.waterPotion ~= nil then
				local attacking  = state.initTimer >= body.NO_SHOOT_TIME and not state.lastDidHit
				local putAway    = holding ~= state.waterPotion
				local thrownDone = state.throwWater and not targetIsAmbrosia

				if attacking or not douse or putAway or thrownDone then
					dropWaterPotion(state)
				end
			end

			local cycleFrame = GameGetFrameNum() % POTION_CYCLE

			if cycleFrame == BATHE_END then
				state.bathe = false
			end

			if cycleFrame == POTION_RETRY then
				state.stopPotion = false
			end

			local groundBelow   = RaytracePlatforms(x, y, x, y + GROUND_CHECK_DEPTH)
			local isAmbrosia    = body.HasAmbrosia(player)
			local canHoldPotion = state.damageType ~= body.DAMAGE_MATERIAL

			if ComponentGetValue2(state.damageModel, "mLiquidCount") == 0 then
				canHoldPotion = true
			elseif state.initTimer < body.NO_SHOOT_TIME then
				canHoldPotion = false
			end

			local hasPotions = false

			for _, item in ipairs(state.badPotions) do
				if EntityHasTag(item, "potion") then
					hasPotions = true
				end
			end

			local readyForPotions = state.initTimer > POTION_START_TIME and not state.stopPotion
			local wantWater       = canHoldPotion
				and (not isAmbrosia or targetIsAmbrosia)
				and #state.waterPotions ~= 0
				and (douse or targetIsAmbrosia)
				and (state.initTimer < body.NO_SHOOT_TIME or state.lastDidHit or targetIsAmbrosia)
			local wantBad         = canHoldPotion
				and not wantWater
				and not isAmbrosia
				and (hasPotions or tablet)
				and not state.lastDidHit
				and ((cycleFrame > BAD_POTION_WINDOW and readyForPotions) or tablet)
			local wantGood        = canHoldPotion
				and not wantWater
				and not isAmbrosia
				and #state.goodPotions ~= 0
				and not state.lastDidHit
				and cycleFrame < GOOD_POTION_WINDOW
				and readyForPotions
				and groundBelow

			local outOfPotions = not hasPotions and #state.goodPotions == 0

			if GameGetFrameNum() % PITY_CHECK_INTERVAL == 0 and state.hadPotion and outOfPotions then
				givePityPotion(state)
			end

			-- The held item changed without the AI choosing it, so the spectating player changed it.
			if state.expectedHeld ~= nil and state.expectedHeld ~= holding then
				spectate.nofun = true
				spectate.disable_throwing(true, player)
			end

			local throwable = state.badPotions[throwIndex]

			if (wantWater or state.waterPotion ~= nil) and state.waterPotions[1] ~= nil then
				holdItem(state, state.waterPotions[1], "waterPotion")
				state.throwWater = targetIsAmbrosia
				if state.throwWater then
					state.hadPotion = true
				end
				state.bathe = not targetIsAmbrosia
			elseif (wantBad or state.badPotion ~= nil or tablet) and throwable ~= nil then
				if EntityHasTag(throwable, "potion") then
					state.hadPotion = true
				end
				holdItem(state, throwable, "badPotion")
			elseif (wantGood or state.goodPotion ~= nil) and state.goodPotions[1] ~= nil then
				if EntityHasTag(state.goodPotions[1], "potion") then
					state.hadPotion = true
				end
				holdItem(state, state.goodPotions[1], "goodPotion")
			elseif state.attackWand ~= nil then
				holdItem(state, state.attackWand)
			end

			if ComponentGetValue2(inventory, "mActualActiveItem") ~= holding then
				state.changedHeld = true
			end
		end
	end
end

do -- MARK: Buttons
	-- Hold or release a ControlsComponent button ("Fire", "Left", ...). On the frame it goes down
	-- (down and not wasDown) also set its press frame, which the game reads as a new press.
	function body.Press(state, button, down, wasDown)
		ComponentSetValue2(state.controlComponent, "mButtonDown" .. button, down)

		if down and not wasDown then
			ComponentSetValue2(state.controlComponent, "mButtonFrame" .. button, GameGetFrameNum() + 1)
		end
	end
end

return body
