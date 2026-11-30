-- Steering that chasing and pathing share: left or right, air and flight, walls beside it, points
-- to keep away from, and getting out of harmful liquid and gas.
local body = dofile_once("mods/quant.ew/files/system/notplayer_ai/body.lua")

local steering = {}

-- A timed move (out of liquid, away from material damage) lasts this long.
steering.ESCAPE_FRAMES = 120

-- The step the horizontal gap it keeps from the target (giveSpace) grows or shrinks by.
steering.GIVE_SPACE_STEP = 10

do -- MARK: Helpers
	-- Air in lungs and flight time below which it heads for air: up with flight left, else down.
	local LOW_AIR = 2
	local LOW_FLY = 0.5

	-- Out of flight below OUT_OF_FLY it stops.
	local OUT_OF_FLY = 0.1

	-- How long a point is avoided.
	local AVOID_DURATION = 60 * 60

	function steering.SteerLeft(state, left)
		state.controlA = left
		state.controlD = not left
	end

	function steering.SeekAir(state, air, fly)
		if air >= LOW_AIR then return end

		if fly < LOW_FLY then
			state.controlS = true
			state.controlW = false
		else
			state.controlW = true
			state.controlS = false
		end
	end

	-- Head for air when out of breath, and stop flying once flight has run out.
	function steering.LimitFlight(state, air, fly)
		steering.SeekAir(state, air, fly)

		if fly < OUT_OF_FLY then
			state.controlW = false
		end
	end

	function steering.AvoidPoint(state, x, y)
		table.insert(state.stayAway, { x, y, nil, GameGetFrameNum() + AVOID_DURATION })
	end

	-- The distance from a point to the line segment between two others.
	function steering.DistanceToSegment(x, y, fromX, fromY, toX, toY)
		local segmentX = toX - fromX
		local segmentY = toY - fromY
		local length   = segmentX * segmentX + segmentY * segmentY

		local along = 0
		if length > 0 then
			along = ((x - fromX) * segmentX + (y - fromY) * segmentY) / length
			along = math.max(0, math.min(1, along))
		end

		local dx = x - (fromX + segmentX * along)
		local dy = y - (fromY + segmentY * along)

		return math.sqrt(dx * dx + dy * dy)
	end

	-- While a timed move is active, fly and steer; once it runs out, clear it.
	function steering.ContinueMove(state, left)
		if state.move > GameGetFrameNum() then
			state.controlW = true
			steering.SteerLeft(state, left)
		else
			state.move = -1
		end
	end
end

do -- MARK: Walls
	-- How far to the sides it checks for walls.
	local WALL_CHECK = 16

	-- Whether there is a wall within WALL_CHECK to the right, and to the left.
	function steering.Walls(x, y)
		local wallRight = RaytracePlatforms(x, y, x + WALL_CHECK, y)
		local wallLeft  = RaytracePlatforms(x, y, x - WALL_CHECK, y)

		return wallRight, wallLeft
	end
end

do -- MARK: Avoid Points
	-- An avoid point steers it away when it is within this box; points further than
	-- AVOID_SEARCH are ignored.
	local AVOID_HALF_WIDTH  = 55
	local AVOID_HALF_HEIGHT = 60
	local AVOID_SEARCH      = 500

	-- Steer away from the closest avoid point within the box. Points that expired or whose entity
	-- died are dropped.
	function steering.AvoidPoints(state, x, y)
		local closestDist = AVOID_SEARCH * AVOID_SEARCH
		local closestDx   = AVOID_SEARCH
		local closestDy   = AVOID_SEARCH

		for i = #state.stayAway, 1, -1 do
			local point   = state.stayAway[i]
			local dead    = point[3] ~= nil and not EntityGetIsAlive(point[3])
			local expired = point[4] ~= nil and point[4] < GameGetFrameNum()

			if dead or expired then
				table.remove(state.stayAway, i)
			else
				local dx   = point[1] - x
				local dy   = point[2] - y
				local dist = dx * dx + dy * dy

				if dist < closestDist then
					closestDist = dist
					closestDx   = dx
					closestDy   = dy
				end
			end
		end

		if math.abs(closestDy) < AVOID_HALF_HEIGHT and math.abs(closestDx) < AVOID_HALF_WIDTH then
			steering.SteerLeft(state, closestDx >= 0)
			state.controlW = closestDy >= 0
		end
	end
end

do -- MARK: Escaping Material
	-- Material damage in gas: it checks GAS_FLOOR_CHECK down and GAS_SIDE_CHECK to the right, puts
	-- an avoid point AVOID_OFFSET away and keeps escaping for GAS_ESCAPE_FRAMES.
	local GAS_FLOOR_CHECK   = 10
	local GAS_SIDE_CHECK    = 100
	local AVOID_OFFSET      = 8
	local GAS_ESCAPE_FRAMES = 30

	-- Get out of gas that does material damage, or out of liquid after material damage.
	function steering.EscapeMaterial(state, x, y, targetX, dist, wallRight, wallLeft)
		local hurt   = state.damageType == body.DAMAGE_MATERIAL
		local toward = x > targetX

		if ComponentGetValue2(state.damageModel, "mLiquidCount") ~= 0 then
			if hurt or state.initTimer < body.NO_SHOOT_TIME then
				steering.AvoidPoint(state, x, y + AVOID_OFFSET)
				state.move     = GameGetFrameNum() + steering.ESCAPE_FRAMES
				state.controlW = true
				steering.SteerLeft(state, toward)
			else
				steering.ContinueMove(state, toward)
			end

			return
		end

		if not (hurt or state.materialGas > GameGetFrameNum()) then
			state.materialGas = -1
			steering.ContinueMove(state, toward)

			return
		end

		if RaytracePlatforms(x, y, x, y + GAS_FLOOR_CHECK) then
			if not RaytracePlatforms(x, y, x + GAS_SIDE_CHECK, y) then
				steering.AvoidPoint(state, x - AVOID_OFFSET, y + AVOID_OFFSET)
			else
				steering.AvoidPoint(state, x + AVOID_OFFSET, y + AVOID_OFFSET)
			end

			return
		end

		steering.AvoidPoint(state, x, y - AVOID_OFFSET)
		state.materialGas = GameGetFrameNum() + GAS_ESCAPE_FRAMES

		if (dist > 0 and wallLeft) or (dist < 0 and wallRight) then
			state.giveSpace = state.giveSpace + steering.GIVE_SPACE_STEP
		else
			state.swapSide = true
		end

		state.controlW = false
	end
end

return steering
