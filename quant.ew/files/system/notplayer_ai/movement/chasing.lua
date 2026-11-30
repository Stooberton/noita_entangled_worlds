-- Moving the usual way, with no path: chasing and keeping its distance from the target, taking
-- off from the ground, and standing still with nothing to do.
local body     = dofile_once("mods/quant.ew/files/system/notplayer_ai/body.lua")
local steering = dofile_once("mods/quant.ew/files/system/notplayer_ai/movement/steering.lua")

local chasing = {}

do -- MARK: Taking Off
	-- On the ground it holds up, left and right, with the press frames set TAKEOFF_PRESS_DELAY
	-- frames into the future.
	local TAKEOFF_PRESS_DELAY = 100
	local TAKEOFF_BUTTONS     = { "Up", "Fly", "Left", "Right" }

	function chasing.TakeOff(state)
		local frame = GameGetFrameNum()

		state.controlW = true
		state.controlA = true
		state.controlD = true
		state.wasA     = true
		state.wasD     = true
		state.wasW     = true
		state.wasUp    = true

		for _, button in ipairs(TAKEOFF_BUTTONS) do
			ComponentSetValue2(state.controlComponent, "mButtonFrame" .. button, frame + TAKEOFF_PRESS_DELAY)
		end
	end
end

do -- MARK: Idle
	-- With no target it goes left if that way is open for ESCAPE_CHECK_DISTANCE, else right.
	local ESCAPE_CHECK_DISTANCE = 128

	-- No target: stand still, except to escape liquid after material damage or right after it
	-- appears.
	function chasing.Idle(state, x, y, air, fly)
		state.controlA = false
		state.controlD = false
		state.controlW = false
		state.controlS = false
		state.stopY    = false
		state.swapSide = false
		state.onRight  = false

		local hurt     = state.damageType == body.DAMAGE_MATERIAL or state.initTimer < body.NO_SHOOT_TIME
		local inLiquid = ComponentGetValue2(state.damageModel, "mLiquidCount") ~= 0
		local start    = hurt and inLiquid

		state.damageType = 0

		if start or state.move > GameGetFrameNum() then
			if start then
				state.move = GameGetFrameNum() + steering.ESCAPE_FRAMES
			end

			state.controlW = true

			local leftBlocked = RaytracePlatforms(x, y, x - ESCAPE_CHECK_DISTANCE, y)
			if not leftBlocked or state.stick then
				state.stick    = true
				state.controlA = true
			else
				state.controlD = true
			end
		else
			-- The escape is over, so the next one picks its direction again.
			state.move  = -1
			state.stick = false
		end

		steering.SeekAir(state, air, fly)
	end
end

do -- MARK: Chasing
	local GIVE_SPACE_STEP = steering.GIVE_SPACE_STEP

	-- Further from the target than this, it switches to its teleport wand, at most every
	-- TELEPORT_WAND_INTERVAL frames.
	local TELEPORT_WAND_DISTANCE = 132
	local TELEPORT_WAND_INTERVAL = 100

	-- The horizontal gap it keeps from the target (giveSpace): the default, the gap for a frozen
	-- target or kick mode, the smallest it shrinks to, and the gap above which it looks for an open
	-- side instead. It shrinks every GIVE_SPACE_DECAY_INTERVAL frames while it has a clear shot.
	local DEFAULT_GIVE_SPACE        = 100
	local CLOSE_GIVE_SPACE          = 4
	local MIN_GIVE_SPACE            = 50
	local WIDE_GIVE_SPACE           = 200
	local GIVE_SPACE_DECAY_INTERVAL = 20

	-- Climbing runs on a CLIMB_CYCLE frame cycle: it climbs during the first CLIMB_WINDOW frames, a
	-- side swap ends on the last frame, it rests after REST_START when low on flight (REST_FLY),
	-- and the rest ends at REST_END. Outside the climb it hops for the last frames of each HOP_CYCLE.
	local CLIMB_CYCLE  = 300
	local CLIMB_WINDOW = 200
	local REST_START   = 250
	local REST_END     = 60
	local REST_FLY     = 0.2
	local HOP_CYCLE    = 60
	local HOP_START    = 45

	-- It climbs to a target above it, or to one up to TARGET_ABOVE_MARGIN below it when the shot
	-- is blocked. It checks CEILING_CHECK up and FLOOR_CHECK down when it hits a ceiling.
	local TARGET_ABOVE_MARGIN = 80
	local CEILING_CHECK       = 12
	local FLOOR_CHECK         = 12

	-- With a blocked shot at a target no more than LEDGE_MARGIN below, it checks whether going
	-- round the other side would help.
	local LEDGE_MARGIN = 40

	-- How far to the sides it checks for an open side.
	local OPEN_SIDE_CHECK = 100

	-- Over a frozen target, or in kick mode, it stops flying within CLOSE_X of it.
	local CLOSE_X = 10

	-- With a ceiling within HEADROOM_CHECK it holds down.
	local HEADROOM_CHECK = 40

	-- Keep more distance from the target: start from the current distance, then grow by a step.
	local function widenSpace(state, dist)
		if state.giveSpace == DEFAULT_GIVE_SPACE then
			state.giveSpace = math.abs(dist)
		else
			state.giveSpace = state.giveSpace + GIVE_SPACE_STEP
		end

		state.swapSide = false
	end

	-- Climb towards a target above it, or hop.
	local function climb(state, x, y, targetY, dist)
		local frame       = GameGetFrameNum()
		local targetAbove = (state.lastDidHit and targetY < y + TARGET_ABOVE_MARGIN) or targetY < y

		if not state.stopY and targetAbove and frame % CLIMB_CYCLE < CLIMB_WINDOW then
			state.controlW = true

			if RaytracePlatforms(x, y, x, y - CEILING_CHECK) then
				state.controlW = false
				state.stopY    = true

				if RaytracePlatforms(x, y, x, y + FLOOR_CHECK) then
					widenSpace(state, dist)
				end
			end

			return
		end

		if state.stopY and frame % CLIMB_CYCLE > CLIMB_WINDOW then
			state.stopY = false
		end

		state.controlW = frame % HOP_CYCLE > HOP_START
	end

	-- React to walls beside it. Returns which sides are blocked, see steering.Walls.
	local function checkWalls(state, x, y, targetX, targetY, dist)
		if state.lastDidHit and targetY < y + LEDGE_MARGIN then
			local acrossBlocked = RaytracePlatforms(x, y, targetX, y)
			local downBlocked   = RaytracePlatforms(targetX, y, targetX, targetY)

			if acrossBlocked and not downBlocked then
				state.swapSide = true
				state.onRight  = x > targetX
			end
		end

		local wallRight, wallLeft = steering.Walls(x, y)

		local wallTowardsLeft  = dist > 0 and dist > state.giveSpace and wallLeft
		local wallTowardsRight = dist < 0 and -dist > state.giveSpace and wallRight

		if wallTowardsLeft or wallTowardsRight then
			widenSpace(state, dist)
		elseif state.giveSpace > WIDE_GIVE_SPACE then
			local rightBlocked = RaytracePlatforms(x, y, x + OPEN_SIDE_CHECK, y)
			local leftBlocked  = RaytracePlatforms(x, y, x - OPEN_SIDE_CHECK, y)

			if (dist > 0 and not rightBlocked) or (dist < 0 and not leftBlocked) then
				state.swapSide = true
			end
		end

		if (wallRight and x > targetX) or (wallLeft and x < targetX) then
			state.swapSide = true
			state.onRight  = x > targetX
		end

		return wallRight, wallLeft
	end

	local function restAndSpace(state, fly)
		local frame = GameGetFrameNum()

		if fly < REST_FLY and frame % CLIMB_CYCLE > REST_START then
			state.rest      = true
			state.giveSpace = state.giveSpace + GIVE_SPACE_STEP
			state.swapSide  = false
		end

		if state.rest and frame % CLIMB_CYCLE == REST_END then
			state.rest = false
		end

		if state.rest or state.stopY then
			state.controlW = false
		end

		if state.bathe then
			state.controlA = false
			state.controlD = false
		end

		if frame % GIVE_SPACE_DECAY_INTERVAL == 0 and not state.lastDidHit then
			if state.giveSpace > MIN_GIVE_SPACE then
				state.giveSpace = state.giveSpace - GIVE_SPACE_STEP
			else
				state.giveSpace = DEFAULT_GIVE_SPACE
			end
		end
	end

	-- Move towards `goal`: the target, or with no target the living player it hunts.
	function chasing.Chase(state, goal, x, y, air, fly)
		if state.hasAttackFoot then
			state.stopY = false
			state.rest  = false
		end

		local targetX, targetY = EntityGetTransform(goal)
		local dist             = x - targetX
		local dy               = y - targetY
		local frame            = GameGetFrameNum()

		local farAway     = dist * dist + dy * dy > TELEPORT_WAND_DISTANCE * TELEPORT_WAND_DISTANCE
		local canTeleport = state.teleportWand ~= nil and state.attackWand ~= state.teleportWand

		if farAway and canTeleport and frame % TELEPORT_WAND_INTERVAL == 0 and not state.lastDidHit then
			state.attackWand  = state.teleportWand
			state.changedHeld = true
		end

		local limit = state.giveSpace

		if state.swapSide and (state.onRight ~= (x > targetX) or frame % CLIMB_CYCLE == CLIMB_CYCLE - 1) then
			state.swapSide  = false
			state.giveSpace = DEFAULT_GIVE_SPACE
		end

		if state.swapSide then
			limit           = 0
			state.giveSpace = DEFAULT_GIVE_SPACE
		end

		local targetFrozen = body.IsFrozen(goal)

		if targetFrozen or state.kickMode then
			state.giveSpace = CLOSE_GIVE_SPACE
		end

		if dist > 0 then
			state.controlA = dist > limit
			state.controlD = not state.controlA
		else
			state.controlD = -dist > limit
			state.controlA = not state.controlD
		end

		climb(state, x, y, targetY, dist)

		local wallRight, wallLeft = checkWalls(state, x, y, targetX, targetY, dist)

		restAndSpace(state, fly)
		steering.AvoidPoints(state, x, y)
		steering.EscapeMaterial(state, x, y, targetX, dist, wallRight, wallLeft)

		state.damageType = 0

		if (targetFrozen or state.kickMode) and math.abs(dist) < CLOSE_X and y < targetY then
			state.controlW = false
		end

		local ceiling = RaytracePlatforms(x, y, x, y - HEADROOM_CHECK)
		state.controlS = ceiling
		if ceiling and state.waterPotion ~= nil then
			state.controlW = false
		end

		steering.LimitFlight(state, air, fly)
	end

	function chasing.Init(state)
		state.stopY       = false
		state.swapSide    = false
		state.giveSpace   = DEFAULT_GIVE_SPACE
		state.onRight     = false
		state.rest        = false
		state.move        = -1
		state.materialGas = -1
		state.stick       = false
	end
end

return chasing
