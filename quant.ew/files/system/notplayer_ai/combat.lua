-- The notplayer's fighting: which wand to use, whom to attack, where to aim, and when to
-- fire, throw or kick.
local body = dofile_once("mods/quant.ew/files/system/notplayer_ai/body.lua")

local combat = {}

-- Each section adds the function that sets up its part of the state; combat.Init runs them in order.
local initializers = {}

do -- MARK: Wand Finder
	local function isWand(entity)
		local ability = EntityGetFirstComponentIncludingDisabled(entity, "AbilityComponent")
		if ability == nil then return false end

		return ComponentGetValue2(ability, "use_gun_script") == true
	end

	-- Whether `item` is in either exclusion list. Both lists are optional.
	local function isExcluded(item, exclude, alsoExclude)
		if exclude ~= nil and table.contains(exclude, item) then return true end

		return alsoExclude ~= nil and table.contains(alsoExclude, item)
	end

	-- The wand outside both exclusion lists (either may be nil) that the player shot with most,
	-- and how many wands were outside the lists.
	local function bestWand(exclude, alsoExclude)
		local best
		local bestCount = -1
		local candidates = 0

		for _, item in ipairs(GameGetAllInventoryItems(ctx.my_player.entity) or body.EMPTY) do
			if isWand(item) and not isExcluded(item, exclude, alsoExclude) then
				local ability   = EntityGetFirstComponentIncludingDisabled(item, "AbilityComponent")
				local fireCount = ComponentGetValue2(ability, "stat_times_player_has_shot")

				candidates = candidates + 1

				if fireCount > bestCount then
					best      = item
					bestCount = fireCount
				end
			end
		end

		return best, candidates
	end

	-- A random wand from the inventory.
	local function randomWand()
		local picked
		local seen = 0

		for _, item in ipairs(GameGetAllInventoryItems(ctx.my_player.entity) or body.EMPTY) do
			if isWand(item) then
				seen = seen + 1

				if Random(1, seen) == 1 then
					picked = item
				end
			end
		end

		return picked
	end

	-- The wand outside both exclusion lists (either may be nil) that the player shot with most.
	-- When every wand is excluded, a random wand and true, which tells the caller it has run out of
	-- wands to try. With no wand at all, nil and true.
	function combat.FindAttackWand(exclude, alsoExclude)
		local best, candidates = bestWand(exclude, alsoExclude)
		if candidates > 0 then return best end

		return randomWand(), true
	end

	local TELEPORT_SPELLS = {
		TELEPORT_PROJECTILE       = true,
		TELEPORT_PROJECTILE_SHORT = true,
	}

	local function findTeleportWand()
		for _, wand in ipairs(GameGetAllInventoryItems(ctx.my_player.entity) or body.EMPTY) do
			if isWand(wand) then
				for _, card in ipairs(body.Children(wand)) do
					local action = EntityGetFirstComponentIncludingDisabled(card, "ItemActionComponent")

					if TELEPORT_SPELLS[ComponentGetValue2(action, "action_id")] then
						return wand
					end
				end
			end
		end
	end

	table.insert(initializers, function(state)
		state.attackWand   = combat.FindAttackWand()
		state.teleportWand = findTeleportWand()
		state.emptyWands   = {}
		state.badWands     = {}
		state.goodWands    = {}
		state.kickMode     = false
	end)
end

do -- MARK: Wand Choice
	-- Spells that make a wand useless as an attack wand.
	local IGNORE_SPELLS = {
		ANTIHEAL                   = true,
		BLACK_HOLE                 = true,
		BLACK_HOLE_DEATH_TRIGGER   = true,
		POWERDIGGER                = true,
		DIGGER                     = true,
		PIPE_BOMB                  = true,
		PIPE_BOMB_DEATH_TRIGGER    = true,
		GRENADE_LARGE              = true,
		CRUMBLING_EARTH            = true,
		HEAL_BULLET                = true,
		FISH                       = true,
		TELEPORT_PROJECTILE_CLOSER = true,
		TELEPORT_PROJECTILE_STATIC = true,
		SWAPPER_PROJECTILE         = true,
		TELEPORT_PROJECTILE        = true,
		TELEPORT_PROJECTILE_SHORT  = true,
		WHITE_HOLE                 = true,
		CESSATION                  = true,
		ADD_TRIGGER                = true,
		ADD_TIMER                  = true,
		ADD_DEATH_TRIGGER          = true,
		DIVIDE_2                   = true,
		DIVIDE_3                   = true,
		DIVIDE_4                   = true,
		DIVIDE_10                  = true,
		GAMMA                      = true,
		MU                         = true,
		ALPHA                      = true,
		OMEGA                      = true,
		PHI                        = true,
		SIGMA                      = true,
		TAU                        = true,
		SUMMON_PORTAL              = true,
		DUPLICATE                  = true,
		IF_PROJECTILE              = true,
		IF_HP                      = true,
		IF_ENEMY                   = true,
		IF_HALF                    = true,
		IF_ELSE                    = true,
		IF_END                     = true,
		ALL_SPELLS                 = true,
		SUMMON_ROCK                = true,
		SUMMON_EGG                 = true,
		SUMMON_HOLLOW_EGG          = true,
		PEBBLE                     = true,
		COMMON_GRUB                = true,
		TORCH                      = true,
		TORCH_ELECTRIC             = true,
	}

	-- Modifiers that take the damage out of the projectile after them.
	local NULLING_SPELLS = {
		NOLLA       = true,
		ZERO_DAMAGE = true,
	}

	-- Card backgrounds: projectile-like cards, and cards that count as projectiles but are no use.
	local PROJECTILE_CARDS = {
		["data/ui_gfx/inventory/item_bg_projectile.png"] = true,
		["data/ui_gfx/inventory/item_bg_other.png"]      = true,
	}
	local USELESS_CARDS    = {
		["data/ui_gfx/inventory/item_bg_material.png"]          = true,
		["data/ui_gfx/inventory/item_bg_static_projectile.png"] = true,
	}

	-- mLiquidCount above which an electric wand would shock the notplayer itself.
	local WET_LIQUID_COUNT = 10

	-- A wand counts as bad against a target when the target's hp does not change for this many
	-- frames while it is used. A wand that hurt the target before gets the extra frames too.
	local WAND_TRIAL_FRAMES       = 64
	local GOOD_WAND_EXTRA_FRAMES  = 256

	-- How often the attack wand is checked for usable spells, and on which frame of the interval.
	local WAND_CHECK_INTERVAL = 20
	local WAND_CHECK_FRAME    = 5

	-- targetHp and targetHpFrame while no target's hp is being watched.
	local NO_HP = -1

	-- initTimer values at which the first wand choice is made again.
	local FIRST_RECHOOSE  = 10
	local SECOND_RECHOOSE = 40

	-- The list in `lists` (badWands or goodWands) for the current target, created if missing.
	local function listForTarget(state, lists)
		local key  = state.target or 1
		local list = lists[key]
		if list ~= nil then return list end

		list       = {}
		lists[key] = list

		return list
	end

	-- The best wand that is neither empty nor known to be bad against the current target.
	local function findUsableWand(state)
		return combat.FindAttackWand(state.emptyWands, state.badWands[state.target or 1])
	end

	-- "projectile", "useless" or nil, from the card's background sprite.
	local function cardKind(card)
		for _, sprite in ipairs(EntityGetComponentIncludingDisabled(card, "SpriteComponent")) do
			local image = ComponentGetValue2(sprite, "image_file")

			if PROJECTILE_CARDS[image] then return "projectile" end
			if USELESS_CARDS[image] then return "useless" end
		end
	end

	local function isElectric(card)
		return EntityGetFirstComponent(card, "ElectricChargeComponent") ~= nil
			or EntityGetFirstComponent(card, "ElectricitySourceComponent") ~= nil
	end

	-- Check the attack wand still has a usable projectile, and switch wands when it does not.
	-- Also drop an electric wand while standing in liquid without electricity protection.
	local function findNewWand(state)
		local cards = EntityGetAllChildren(state.attackWand)
		local kickMode

		if cards == nil then
			table.insert(state.emptyWands, state.attackWand)
			state.attackWand, kickMode = findUsableWand(state)
			state.changedHeld          = true
		else
			local skipNext  = false
			local hasUsable = false

			for _, card in ipairs(cards) do
				local wet = ComponentGetValue2(state.damageModel, "mLiquidCount") > WET_LIQUID_COUNT

				if not state.isElectricImmune and wet and isElectric(card) then
					table.insert(listForTarget(state, state.badWands), state.attackWand)
					state.attackWand  = findUsableWand(state)
					state.changedHeld = true

					return
				end

				local kind = cardKind(card)

				if kind ~= nil and skipNext then
					skipNext = false
				else
					local action     = EntityGetFirstComponentIncludingDisabled(card, "ItemActionComponent")
					local actionId   = ComponentGetValue2(action, "action_id")

					if NULLING_SPELLS[actionId] then
						skipNext = true
					else
						local ignored  = IGNORE_SPELLS[actionId] == true
						local item     = EntityGetFirstComponentIncludingDisabled(card, "ItemComponent")
						local usesLeft = ComponentGetValue2(item, "uses_remaining")

						if usesLeft ~= 0 and kind == "projectile" and not ignored then
							hasUsable = true
							break
						end
					end
				end
			end

			if not hasUsable then
				table.insert(state.emptyWands, state.attackWand)

				if state.attackWand == state.teleportWand then
					state.attackWand, kickMode = combat.FindAttackWand(state.emptyWands)
				else
					state.attackWand, kickMode = findUsableWand(state)
				end

				state.changedHeld = true
			end
		end

		if kickMode then
			state.kickMode   = true
			state.attackWand = state.teleportWand
		end
	end

	-- Wand choices made each frame just before the body decides what to hold.
	function combat.UpdateWands(state)
		if state.initTimer == FIRST_RECHOOSE then
			state.attackWand = combat.FindAttackWand({ state.attackWand })
		end

		if state.initTimer == SECOND_RECHOOSE then
			state.attackWand = combat.FindAttackWand()
		end

		if GameGetFrameNum() % WAND_CHECK_INTERVAL == WAND_CHECK_FRAME then
			findNewWand(state)
		end
	end

	-- Mark the attack wand as bad against the target when the target's hp stops changing, and
	-- as good when it changes. Shots at a target out of view are meant to miss, so they do not count.
	function combat.CycleWands(state)
		local noPotion = state.waterPotion == nil and state.goodPotion == nil and state.badPotion == nil
		local fighting = state.target ~= nil
			and noPotion
			and not state.lastDidHit
			and state.targetInView
			and state.initTimer > body.NO_SHOOT_TIME

		if not fighting then
			state.targetHp      = NO_HP
			state.targetHpFrame = NO_HP

			return
		end

		local hp        = util.get_ent_health(state.target)
		local goodWands = listForTarget(state, state.goodWands)

		if state.targetHp ~= hp then
			if state.targetHp ~= NO_HP and not table.contains(goodWands, state.attackWand) then
				table.insert(goodWands, state.attackWand)
			end
			state.targetHp      = hp
			state.targetHpFrame = GameGetFrameNum()

			return
		end

		local giveUpFrame = state.targetHpFrame + WAND_TRIAL_FRAMES
		if table.contains(goodWands, state.attackWand) then
			giveUpFrame = giveUpFrame + GOOD_WAND_EXTRA_FRAMES
		end
		if GameGetFrameNum() ~= giveUpFrame then return end

		local badWands = listForTarget(state, state.badWands)
		if not table.contains(badWands, state.attackWand) then
			table.insert(badWands, state.attackWand)
		end

		state.attackWand = findUsableWand(state)
		if state.attackWand == nil then
			state.badWands[state.target or 1] = {}
			state.attackWand                  = combat.FindAttackWand(state.emptyWands)
		end

		state.changedHeld   = true
		state.targetHp      = NO_HP
		state.targetHpFrame = NO_HP
	end

	table.insert(initializers, function(state)
		state.targetHp      = NO_HP
		state.targetHpFrame = NO_HP
	end)
end

do -- MARK: Targeting
	-- How far to look for players, and how far one can get before it is dropped as the target.
	local TARGET_RADIUS      = 128 * 5
	local TARGET_KEEP_RADIUS = TARGET_RADIUS + 128

	-- Invisible players are only seen this close, and kept as the target a little further out.
	local INVISIBLE_RANGE         = 30
	local INVISIBLE_RANGE_SQUARED = INVISIBLE_RANGE * INVISIBLE_RANGE
	local INVISIBLE_KEEP_RANGE    = INVISIBLE_RANGE + 32

	-- Enemies are only targeted when no player can be shot, within this radius, and only if their
	-- herd relation to the notplayer is below HOSTILE_RELATION.
	local ENEMY_RADIUS     = 256
	local HOSTILE_RELATION = 40

	-- Half the size of a player's view. The camera follows its player, so the notplayer is on a
	-- player's screen when it is no farther than this from the player on each axis.
	local VIEW_HALF_WIDTH  = tonumber(MagicNumbersGetValue("VIRTUAL_RESOLUTION_X")) / 2
	local VIEW_HALF_HEIGHT = tonumber(MagicNumbersGetValue("VIRTUAL_RESOLUTION_Y")) / 2

	-- After the notplayer leaves a player's view it fires this many more frames at where the
	-- player was last seen, then holds fire until it is in view again.
	local LOST_FIRE_FRAMES = 60
	local NEVER_SEEN       = -1

	local LAST_KNOWN_POSITION_FILE = "data/entities/misc/invisibility_last_known_player_position.xml"
	local LUKKI_MINION_FILE        = "data/entities/misc/perks/lukki_minion.xml"

	-- Vertical offsets to try, in order, when the straight line to a target is blocked.
	combat.AIM_OFFSET  = 7
	local AIM_OFFSETS  = { 0, -combat.AIM_OFFSET, combat.AIM_OFFSET }

	function combat.IsSuitableTarget(entity)
		return EntityGetIsAlive(entity)
			and not EntityHasTag(entity, "ew_notplayer")
			and EntityHasTag(entity, "mortal")
	end

	-- Where to aim at an entity: its hitbox center, or its position if it has no hitbox.
	function combat.TargetCenter(entity)
		local x, y = EntityGetFirstHitboxCenter(entity)
		if x == nil then
			x, y = EntityGetTransform(entity)
		end

		return x, y
	end

	local function setAimOffset(state, offset)
		state.aimUp   = offset < 0
		state.aimDown = offset > 0
	end

	local function clearTarget(state)
		state.target            = nil
		state.lastLength        = nil
		state.lastDidHit        = true
		state.targetHasAmbrosia = false
		state.targetIsPolied    = false
	end

	local function isBetterTarget(state, length, blocked, hasAmbrosia, isPolied)
		if state.lastLength == nil then return true end
		if blocked then return false end

		local closer       = state.lastLength > length or state.lastDidHit
		local morePolied   = isPolied and not state.targetIsPolied
		local lessAmbrosia = not hasAmbrosia and state.targetHasAmbrosia

		return closer or morePolied or lessAmbrosia
	end

	-- Drop the current target if it is gone, unsuitable or too far, then work out how to aim at it.
	local function checkCurrentTarget(state, handX, handY)
		if state.target == nil then return end

		local x, y = EntityGetTransform(state.target)
		if x == nil then
			clearTarget(state)

			return
		end

		local dx = handX - x
		local dy = handY - y
		state.lastLength = dx * dx + dy * dy

		local tooFar      = state.lastLength > TARGET_KEEP_RADIUS * TARGET_KEEP_RADIUS
		local hiddenAway  = IsInvisible(state.target)
			and state.lastLength > INVISIBLE_KEEP_RANGE * INVISIBLE_KEEP_RANGE

		if not combat.IsSuitableTarget(state.target) or tooFar or hiddenAway then
			clearTarget(state)

			return
		end

		-- Aim at the first offset with a clear line; blocked stays true only if all are blocked.
		local targetX, targetY = combat.TargetCenter(state.target)
		local blocked

		state.aimUp   = false
		state.aimDown = false

		for _, offset in ipairs(AIM_OFFSETS) do
			blocked = RaytracePlatforms(handX, handY, targetX, targetY + offset)

			if not blocked then
				setAimOffset(state, offset)
				break
			end
		end

		state.lastDidHit        = blocked
		state.targetHasAmbrosia = body.HasAmbrosia(state.target)
		state.targetIsPolied    = EntityHasTag(state.target, "polymorphed")
	end

	-- Switch to `candidate` if it is a better target than the current one.
	local function considerPlayer(state, candidate, handX, handY)
		if not combat.IsSuitableTarget(candidate) then return end

		local targetX, targetY = combat.TargetCenter(candidate)
		local dx               = handX - targetX
		local dy               = handY - targetY
		local length           = dx * dx + dy * dy
		local invisible        = IsInvisible(candidate)

		if invisible and length > INVISIBLE_RANGE_SQUARED then return end
		if state.target == candidate then return end

		local hasAmbrosia = body.HasAmbrosia(candidate)
		local isPolied    = EntityHasTag(candidate, "polymorphed")

		-- Take the first offset that makes this a better target. A clear line that is not
		-- better stops the search, a blocked one tries the next offset.
		local straightBlocked
		local better = false

		for n, offset in ipairs(AIM_OFFSETS) do
			local blocked = RaytracePlatforms(handX, handY, targetX, targetY + offset)
			if n == 1 then
				straightBlocked = blocked
			end

			if isBetterTarget(state, length, blocked, hasAmbrosia, isPolied) then
				better = true
				setAimOffset(state, offset)
				break
			elseif not blocked then
				break
			end
		end

		if not better then return end
		if invisible and straightBlocked then return end

		state.lastLength        = length
		state.lastDidHit        = straightBlocked
		state.targetHasAmbrosia = hasAmbrosia
		state.targetIsPolied    = isPolied
		state.target            = candidate
	end

	-- The squared distance to the enemy if it is hostile, seen, in a clear line and nearer than
	-- bestLength (nil for no enemy found yet), otherwise nil. Every check only reads, so the order
	-- does not change the result. The checks that reject the most creatures go first, the rare
	-- rejections after them and the raycast last.
	local function enemyLength(player, enemy, handX, handY, bestLength)
		if EntityGetFirstComponent(enemy, "GenomeDataComponent") == nil then return nil end
		if EntityGetHerdRelation(player, enemy) >= HOSTILE_RELATION then return nil end

		local targetX, targetY = EntityGetTransform(enemy)
		local dx               = handX - targetX
		local dy               = handY - targetY
		local length           = dx * dx + dy * dy

		if bestLength ~= nil and length >= bestLength then return nil end

		local filename = EntityGetFilename(enemy)
		if filename == LAST_KNOWN_POSITION_FILE or filename == LUKKI_MINION_FILE then return nil end
		if EntityHasTag(enemy, "ew_notplayer") then return nil end

		if length > INVISIBLE_RANGE_SQUARED and IsInvisible(enemy) then return nil end
		if RaytracePlatforms(handX, handY, targetX, targetY) then return nil end

		return length
	end

	-- With no clear shot at a player, go for the nearest hostile creature in sight instead. The
	-- list is not sorted by distance, so every enemy is checked before the nearest one is known.
	local function considerEnemies(state, x, y, handX, handY)
		local player = ctx.my_player.entity

		-- Herd relations need a genome on both sides, so without one nothing is hostile.
		if EntityGetFirstComponent(player, "GenomeDataComponent") == nil then return end

		local best, bestLength

		for _, enemy in ipairs(EntityGetInRadiusWithTag(x, y, ENEMY_RADIUS, "mortal")) do
			local length = enemyLength(player, enemy, handX, handY, bestLength)

			if length ~= nil then
				best       = enemy
				bestLength = length
			end
		end

		if best == nil then return end

		state.lastDidHit        = false
		state.target            = best
		state.lastLength        = bestLength
		state.targetIsPolied    = false
		state.targetHasAmbrosia = false
	end

	-- Whether the notplayer is on the target's screen. A creature has no screen, so it always is.
	local function isInTargetView(target, x, y)
		if not EntityHasTag(target, "ew_client") then return true end

		local targetX, targetY = EntityGetTransform(target)

		return math.abs(targetX - x) <= VIEW_HALF_WIDTH and math.abs(targetY - y) <= VIEW_HALF_HEIGHT
	end

	-- Track when and where the target last had the notplayer in view, and whether it may still
	-- be fired at. A new target counts as never seen.
	local function updateView(state, x, y)
		local frame = GameGetFrameNum()

		if state.target ~= state.viewTarget then
			state.viewTarget = state.target
			state.seenFrame  = NEVER_SEEN
		end

		if state.target ~= nil and isInTargetView(state.target, x, y) then
			state.seenFrame          = frame
			state.seenX, state.seenY = combat.TargetCenter(state.target)
		end

		state.targetInView = state.target ~= nil and state.seenFrame == frame
		state.mayFire      = state.target ~= nil
			and state.seenFrame ~= NEVER_SEEN
			and frame - state.seenFrame <= LOST_FIRE_FRAMES
	end

	function combat.FindTarget(state)
		local x, y         = EntityGetTransform(ctx.my_player.entity)
		local players      = EntityGetInRadiusWithTag(x, y, TARGET_RADIUS, "ew_client") or body.EMPTY
		local handX, handY = body.HandPos()

		checkCurrentTarget(state, handX, handY)

		for _, candidate in ipairs(players) do
			considerPlayer(state, candidate, handX, handY)
		end

		if state.lastDidHit then
			considerEnemies(state, x, y, handX, handY)
		end

		updateView(state, x, y)
	end

	table.insert(initializers, function(state)
		state.target            = nil
		state.lastLength        = nil
		state.lastDidHit        = true
		state.targetHasAmbrosia = false
		state.targetIsPolied    = false
		state.aimUp             = false
		state.aimDown           = false
		state.viewTarget        = nil        -- the target that seenFrame belongs to
		state.seenFrame         = NEVER_SEEN -- last frame the notplayer was in the target's view
		state.seenX             = nil        -- the target's position at seenFrame
		state.seenY             = nil
		state.targetInView      = false
		state.mayFire           = false      -- in view, or out of view for LOST_FIRE_FRAMES or less
	end)
end

do -- MARK: Aiming
	-- Throw speed and gravity of a thrown flask, for the throw arc.
	local THROW_SPEED   = 180
	local THROW_GRAVITY = 156

	-- Smallest sideways distance used for the throw arc. The arc divides by it, so a target
	-- straight above or below the hand is treated as this far to the side.
	local MIN_THROW_DX = 1

	-- Length of the aim vector the notplayer sets, and the farthest it aims a wand.
	local AIM_LENGTH       = 312
	local MAX_AIM_DISTANCE = 320

	local function setAim(state, dx, dy, nx, ny)
		ComponentSetValue2(state.controlComponent, "mAimingVector", dx, dy)
		ComponentSetValue2(state.controlComponent, "mAimingVectorNormalized", nx, ny)
	end

	-- Aim a throw so the flask lands on the world position. With two possible arcs, it takes the
	-- low one at targets below and the high one otherwise, and falls back to the other arc when
	-- the high one is blocked. A target out of reach cancels the throw.
	local function arcPotion(state, worldX, worldY)
		local handX, handY = body.HandPos()
		local dx           = worldX - handX
		local dy           = worldY - handY

		ComponentSetValue2(state.controlComponent, "mMousePosition", worldX, worldY)

		local v = THROW_SPEED
		local g = THROW_GRAVITY

		dy = -dy
		local isBehind = dx < 0
		if isBehind then
			dx = -dx
		end
		if dx < MIN_THROW_DX then
			dx = MIN_THROW_DX
		end

		-- tan(theta) = (v^2 +- sqrt(v^4 - g(g x^2 + 2 y v^2))) / (g x)
		local lhs      = v * v / (g * dx)
		local interior = v * v * v * v - g * g * dx * dx - 2 * g * dy * v * v

		if interior < 0 then
			state.dontThrow  = true
			state.badPotion  = nil
			state.stopPotion = true

			return
		end

		local rhs    = math.sqrt(interior) / (g * dx)
		local theta1 = lhs + rhs
		local theta2 = lhs - rhs
		local theta

		-- Compared by hand, not with math.min/max: those treat a NaN angle differently.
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

		local tookHighArc = theta > theta1 or theta > theta2
		if tookHighArc then
			-- Check the line to the top of the arc and from there to the target.
			local t    = v * sin / g
			local topX = v * t * cos
			local topY = v * t * sin - g * t * t / 2

			if isBehind then
				topX = -topX
			end

			local blockedUp   = RaytracePlatforms(handX, handY, handX + topX, handY + topY)
			local blockedDown = RaytracePlatforms(handX + topX, handY + topY, worldX, worldY)

			if blockedUp or blockedDown then
				if theta == theta1 then
					theta = theta2
				else
					theta = theta1
				end

				cos = 1 / math.sqrt(theta * theta + 1)
				sin = theta * cos
			end
		end

		if isBehind then
			cos = -cos
		end

		setAim(state, cos * AIM_LENGTH, -sin * AIM_LENGTH, cos, -sin)
	end

	-- A good potion is thrown straight down at its own feet, and water is poured straight up so
	-- it falls back on the notplayer. Bad potions and thrown water follow an arc to the target,
	-- and wands aim straight at it.
	function combat.AimAt(state, worldX, worldY)
		if state.goodPotion ~= nil then
			setAim(state, 0, AIM_LENGTH, 0, 1)
			ComponentSetValue2(state.controlComponent, "mMousePosition", worldX, worldY)

			return
		end

		if state.waterPotion ~= nil and not state.throwWater then
			setAim(state, 0, -AIM_LENGTH, 0, -1)
			ComponentSetValue2(state.controlComponent, "mMousePosition", worldX, worldY)

			return
		end

		if state.badPotion ~= nil or state.throwWater then
			arcPotion(state, worldX, worldY)

			return
		end

		local handX, handY = body.HandPos()
		local dx           = worldX - handX
		local dy           = worldY - handY
		local dist         = math.min(math.sqrt(dx * dx + dy * dy), MAX_AIM_DISTANCE)
		local angle        = math.atan2(dy, dx)

		dx = dist * math.cos(angle)
		dy = dist * math.sin(angle)

		ComponentSetValue2(state.controlComponent, "mAimingVector", dx, dy)
		ComponentSetValue2(state.controlComponent, "mMousePosition", handX + dx, handY + dy)

		if dist > 0 then
			ComponentSetValue2(state.controlComponent, "mAimingVectorNormalized", dx / dist, dy / dist)
		end
	end
end

do -- MARK: Firing
	-- isPheromoned holds this while the notplayer is not charmed, and otherwise the frame the
	-- charm was noticed.
	local NOT_CHARMED = -120

	-- A wand with teleport spells is not fired at targets closer than this.
	local TELEPORT_MIN_DISTANCE = 100

	-- Kick targets closer than this, at most once every KICK_COOLDOWN frames.
	local KICK_RANGE    = 10
	local KICK_COOLDOWN = 24

	-- While firing at a player out of view, the aim sways this far around the last seen position,
	-- at these speeds in radians per frame. Different speeds on each axis keep it from looping.
	local LOST_AIM_SWAY     = 24
	local LOST_SWAY_SPEED_X = 0.21
	local LOST_SWAY_SPEED_Y = 0.13

	-- While charmed it holds fire. Once it takes damage after being charmed, it shakes the charm off.
	local function fireWand(state, enable)
		local player = ctx.my_player.entity

		if state.isPheromoned ~= NOT_CHARMED then
			if state.isPheromoned >= ComponentGetValue2(state.damageModel, "mLastDamageFrame") then
				if body.IsCharmed(player) then
					enable = false
				else
					state.isPheromoned = NOT_CHARMED
				end
			else
				EntityRemoveStainStatusEffect(player, "CHARM")
				state.isPheromoned = 0
			end
		end

		local atTarget = state.badPotion ~= nil or state.throwWater
		local throwing = atTarget or state.goodPotion ~= nil

		if throwing then
			ComponentSetValue2(state.controlComponent, "mButtonDownFire", false)
			ComponentSetValue2(state.controlComponent, "mButtonDownFire2", false)

			-- Out of reach, or at a target that cannot see the notplayer: hold the throw. The
			-- buttons are let go, so the next throw is a new press.
			if state.dontThrow or (atTarget and not state.targetInView) then
				body.Press(state, "RightClick", false)
				body.Press(state, "Throw", false)
				state.throw = false

				return
			end

			body.Press(state, "RightClick", true, state.throw)
			body.Press(state, "Throw", true, state.throw)
			state.throw = true

			return
		end

		if state.waterPotion ~= nil then
			combat.AimAt(state, 0, 0)
			enable = true
		end

		body.Press(state, "RightClick", false)
		body.Press(state, "Throw", false)
		body.Press(state, "Fire", enable, state.wasFiringWand)
		ComponentSetValue2(state.controlComponent, "mButtonDownFire2", enable)

		if enable then
			ComponentSetValue2(state.controlComponent, "mButtonLastFrameFire", GameGetFrameNum())
		end

		state.throw         = false
		state.wasFiringWand = enable
	end

	-- Aim at the target and fire or throw when there is a clear shot.
	function combat.ChooseWandActions(state)
		local armed = state.attackWand ~= nil or state.badPotion ~= nil

		if not (armed and state.target ~= nil and EntityGetIsAlive(state.target)) then
			fireWand(state, false)

			return
		end

		local targetX, targetY

		if state.mayFire and not state.targetInView then
			-- Lost from view: spray around the last place the target was seen.
			local frame = GameGetFrameNum()
			targetX = state.seenX + LOST_AIM_SWAY * math.sin(frame * LOST_SWAY_SPEED_X)
			targetY = state.seenY + LOST_AIM_SWAY * math.cos(frame * LOST_SWAY_SPEED_Y)
		else
			targetX, targetY = combat.TargetCenter(state.target)

			if state.aimUp then
				targetY = targetY - combat.AIM_OFFSET
			elseif state.aimDown then
				targetY = targetY + combat.AIM_OFFSET
			end
		end

		state.dontThrow = false
		combat.AimAt(state, targetX, targetY)

		-- One chain, so the distance is only read once the shot is otherwise clear.
		local shouldFire = not state.lastDidHit
			and state.mayFire
			and state.initTimer > body.NO_SHOOT_TIME
			and not state.changedHeld
			and (
				state.teleportWand == nil
				or state.teleportWand ~= state.attackWand
				or state.lastLength > TELEPORT_MIN_DISTANCE * TELEPORT_MIN_DISTANCE
			)

		fireWand(state, shouldFire)

		if state.changedHeld then
			state.changedHeld = false
		end
	end

	function combat.NoticeCharm(state)
		if state.isPheromoned == NOT_CHARMED and body.IsCharmed(ctx.my_player.entity) then
			state.isPheromoned = GameGetFrameNum()
		end
	end

	function combat.Kick(state)
		local inRange = state.lastLength ~= nil and state.lastLength < KICK_RANGE * KICK_RANGE

		if inRange and state.kickWait + KICK_COOLDOWN < GameGetFrameNum() then
			state.kickWait = GameGetFrameNum()
			body.Press(state, "Kick", true)
		else
			body.Press(state, "Kick", false)
		end
	end

	table.insert(initializers, function(state)
		state.dontThrow     = true
		state.isPheromoned  = NOT_CHARMED
		state.wasFiringWand = false
		state.throw         = false
		state.kickWait      = 0
	end)
end

function combat.Init(state)
	for _, init in ipairs(initializers) do
		init(state)
	end
end

return combat
