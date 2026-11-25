-- The notplayer's movement: chasing and keeping its distance from the target, getting out of
-- liquid, gas and dangers, and teleporting to keep up with the living players.
local body   = dofile_once("mods/quant.ew/files/system/notplayer_ai/body.lua")
local combat = dofile_once("mods/quant.ew/files/system/notplayer_ai/combat.lua")
local tether = dofile_once("mods/quant.ew/files/system/player_tether/player_tether.lua")

local movement = {}

-- Each section adds the function that sets up its part of the state; movement.Init runs them in order.
local initializers = {}

do -- MARK: Helpers
	-- Air in lungs and flight time below which it heads for air: up with flight left, else down.
	local LOW_AIR = 2
	local LOW_FLY = 0.5

	-- How long a point is avoided.
	local AVOID_DURATION = 60 * 60

	function movement.SteerLeft(state, left)
		state.controlA = left
		state.controlD = not left
	end

	function movement.SeekAir(state, air, fly)
		if air >= LOW_AIR then return end

		if fly < LOW_FLY then
			state.controlS = true
			state.controlW = false
		else
			state.controlW = true
			state.controlS = false
		end
	end

	function movement.AvoidPoint(state, x, y)
		table.insert(state.stayAway, { x, y, nil, GameGetFrameNum() + AVOID_DURATION })
	end

	-- While a timed move is active, fly and steer; once it runs out, clear it.
	function movement.ContinueMove(state, left)
		if state.move > GameGetFrameNum() then
			state.controlW = true
			movement.SteerLeft(state, left)
		else
			state.move = -1
		end
	end
end

do -- MARK: Paths
	-- A path to a player comes from the host's proxy, which knows the terrain of the explored
	-- world. A new one is asked for every PATH_INTERVAL frames, or PATH_RETRY frames after the last
	-- request once the waypoints have run out. A waypoint is reached within WAYPOINT_REACH.
	local PATH_INTERVAL  = 60 * 3
	local PATH_RETRY     = 60
	local WAYPOINT_REACH = 12

	-- Request ids count up for the whole session, so an answer meant for an earlier life is never
	-- taken for a new request.
	local lastPathId = 0

	-- The newest answer from the proxy until UpdatePath takes it: { id, waypoints }.
	local pathResult

	-- "path_result <id> <x,y,x,y,...>", or "none" in place of the list when there is no path.
	net.net_handling.proxy.path_result = function(_, id, points)
		local waypoints = {}

		if points ~= "none" then
			local numbers = {}
			for number in string.gmatch(points, "[^,]+") do
				table.insert(numbers, tonumber(number))
			end
			for i = 1, #numbers - 1, 2 do
				table.insert(waypoints, { numbers[i], numbers[i + 1] })
			end
		end

		pathResult = { id = tonumber(id), waypoints = waypoints }
	end

	table.insert(initializers, function(state)
		state.pathGoal  = nil -- the entity the path leads to
		state.pathId    = nil -- id of the last request
		state.pathFrame = nil -- frame of the last request
		state.path      = {}  -- waypoints { x, y }, in order
		state.pathIndex = 1   -- the waypoint it steers to
	end)

	local function requestPath(state, goal, x, y)
		local goalX, goalY = EntityGetTransform(goal)

		lastPathId      = lastPathId + 1
		state.pathId    = lastPathId
		state.pathFrame = GameGetFrameNum()

		local request = string.format("%d %d %d %d %d", lastPathId, math.floor(x), math.floor(y),
			math.floor(goalX), math.floor(goalY))
		net.proxy_send("path_request", request)
	end

	-- Ask for a path to `goal` when the goal changed, when the path is old, or soon after it ran
	-- out, and take the answer once it has come.
	function movement.UpdatePath(state, goal, x, y)
		if goal ~= state.pathGoal then
			state.pathGoal  = goal
			state.path      = {}
			state.pathIndex = 1
			requestPath(state, goal, x, y)
		else
			local since    = GameGetFrameNum() - state.pathFrame
			local finished = state.pathIndex > #state.path

			if since >= PATH_INTERVAL or (finished and since >= PATH_RETRY) then
				requestPath(state, goal, x, y)
			end
		end

		if pathResult ~= nil and pathResult.id == state.pathId then
			state.path      = pathResult.waypoints
			state.pathIndex = 1
			pathResult      = nil
		end
	end

	-- The waypoint to steer to, after skipping those already reached, or nil when the path ran out.
	function movement.NextWaypoint(state, x, y)
		while state.pathIndex <= #state.path do
			local waypoint = state.path[state.pathIndex]
			local dx       = waypoint[1] - x
			local dy       = waypoint[2] - y

			if dx * dx + dy * dy > WAYPOINT_REACH * WAYPOINT_REACH then
				return waypoint[1], waypoint[2]
			end

			state.pathIndex = state.pathIndex + 1
		end

		return nil
	end
end

do -- MARK: Choosing Movement
	-- How far below it checks for ground. On the ground it holds up, left and right, with the
	-- press frames set TAKEOFF_PRESS_DELAY frames into the future.
	local GROUND_CHECK_DEPTH  = 2
	local TAKEOFF_PRESS_DELAY = 100
	local TAKEOFF_BUTTONS     = { "Up", "Fly", "Left", "Right" }

	-- With ambrosia it stops chasing once it has been active this long past NO_SHOOT_TIME.
	local AMBROSIA_IDLE_DELAY = 4

	-- With no target it moves towards the nearest living player, chosen again this often. Players
	-- far away move slowly compared with this, so it does not need to be quick.
	local HUNT_INTERVAL = 60 * 3

	-- Following a path, it steers sideways only when further than this from the waypoint.
	local WAYPOINT_SLACK = 2

	-- A timed move (out of liquid, away from material damage) lasts this long. With no target it
	-- goes left if that way is open for ESCAPE_CHECK_DISTANCE, else right.
	local ESCAPE_FRAMES         = 120
	local ESCAPE_CHECK_DISTANCE = 128

	-- Further from the target than this, it switches to its teleport wand, at most every
	-- TELEPORT_WAND_INTERVAL frames.
	local TELEPORT_WAND_DISTANCE = 132
	local TELEPORT_WAND_INTERVAL = 100

	-- The horizontal gap it keeps from the target (giveSpace): the default, the gap for a frozen
	-- target or kick mode, the step it grows or shrinks by, the smallest it shrinks to, and the gap
	-- above which it looks for an open side instead. It shrinks every GIVE_SPACE_DECAY_INTERVAL
	-- frames while it has a clear shot.
	local DEFAULT_GIVE_SPACE        = 100
	local CLOSE_GIVE_SPACE          = 4
	local GIVE_SPACE_STEP           = 10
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

	-- How far to the sides it checks for walls, and how far for an open side.
	local WALL_CHECK      = 16
	local OPEN_SIDE_CHECK = 100

	-- An avoid point steers it away when it is within this box; points further than
	-- AVOID_SEARCH are ignored.
	local AVOID_HALF_WIDTH  = 55
	local AVOID_HALF_HEIGHT = 60
	local AVOID_SEARCH      = 500

	-- Material damage in gas: it checks GAS_FLOOR_CHECK down and GAS_SIDE_CHECK to the right, puts
	-- an avoid point AVOID_OFFSET away and keeps escaping for GAS_ESCAPE_FRAMES.
	local GAS_FLOOR_CHECK   = 10
	local GAS_SIDE_CHECK    = 100
	local AVOID_OFFSET      = 8
	local GAS_ESCAPE_FRAMES = 30

	-- Over a frozen target, or in kick mode, it stops flying within CLOSE_X of it.
	local CLOSE_X = 10

	-- With a ceiling within HEADROOM_CHECK it holds down; out of flight below OUT_OF_FLY it stops.
	local HEADROOM_CHECK = 40
	local OUT_OF_FLY     = 0.1

	-- Keep more distance from the target: start from the current distance, then grow by a step.
	local function widenSpace(state, dist)
		if state.giveSpace == DEFAULT_GIVE_SPACE then
			state.giveSpace = math.abs(dist)
		else
			state.giveSpace = state.giveSpace + GIVE_SPACE_STEP
		end

		state.swapSide = false
	end

	local function takeOff(state)
		local frame = GameGetFrameNum()

		state.controlW = true
		state.controlA = true
		state.controlD = true
		state.wasA     = true
		state.wasD     = true
		state.wasW     = true

		for _, button in ipairs(TAKEOFF_BUTTONS) do
			ComponentSetValue2(state.controlComponent, "mButtonFrame" .. button, frame + TAKEOFF_PRESS_DELAY)
		end
	end

	-- No target: stand still, except to escape liquid after material damage or right after it
	-- appears.
	local function idle(state, x, y, air, fly)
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
				state.move = GameGetFrameNum() + ESCAPE_FRAMES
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

		movement.SeekAir(state, air, fly)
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

	-- React to walls beside it. Returns which sides are blocked within WALL_CHECK.
	local function checkWalls(state, x, y, targetX, targetY, dist)
		if state.lastDidHit and targetY < y + LEDGE_MARGIN then
			local acrossBlocked = RaytracePlatforms(x, y, targetX, y)
			local downBlocked   = RaytracePlatforms(targetX, y, targetX, targetY)

			if acrossBlocked and not downBlocked then
				state.swapSide = true
				state.onRight  = x > targetX
			end
		end

		local wallRight = RaytracePlatforms(x, y, x + WALL_CHECK, y)
		local wallLeft  = RaytracePlatforms(x, y, x - WALL_CHECK, y)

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

	-- Steer away from the closest avoid point within the box. Points that expired or whose entity
	-- died are dropped.
	local function avoidPoints(state, x, y)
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
			movement.SteerLeft(state, closestDx >= 0)
			state.controlW = closestDy >= 0
		end
	end

	-- Get out of gas that does material damage, or out of liquid after material damage.
	local function escapeMaterial(state, x, y, targetX, dist, wallRight, wallLeft)
		local hurt   = state.damageType == body.DAMAGE_MATERIAL
		local toward = x > targetX

		if ComponentGetValue2(state.damageModel, "mLiquidCount") ~= 0 then
			if hurt or state.initTimer < body.NO_SHOOT_TIME then
				movement.AvoidPoint(state, x, y + AVOID_OFFSET)
				state.move     = GameGetFrameNum() + ESCAPE_FRAMES
				state.controlW = true
				movement.SteerLeft(state, toward)
			else
				movement.ContinueMove(state, toward)
			end

			return
		end

		if not (hurt or state.materialGas > GameGetFrameNum()) then
			state.materialGas = -1
			movement.ContinueMove(state, toward)

			return
		end

		if RaytracePlatforms(x, y, x, y + GAS_FLOOR_CHECK) then
			if not RaytracePlatforms(x, y, x + GAS_SIDE_CHECK, y) then
				movement.AvoidPoint(state, x - AVOID_OFFSET, y + AVOID_OFFSET)
			else
				movement.AvoidPoint(state, x + AVOID_OFFSET, y + AVOID_OFFSET)
			end

			return
		end

		movement.AvoidPoint(state, x, y - AVOID_OFFSET)
		state.materialGas = GameGetFrameNum() + GAS_ESCAPE_FRAMES

		if (dist > 0 and wallLeft) or (dist < 0 and wallRight) then
			state.giveSpace = state.giveSpace + GIVE_SPACE_STEP
		else
			state.swapSide = true
		end

		state.controlW = false
	end

	-- Move towards `goal`: the target, or with no target the living player it hunts.
	local function chase(state, goal, x, y, air, fly)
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
		avoidPoints(state, x, y)
		escapeMaterial(state, x, y, targetX, dist, wallRight, wallLeft)

		state.damageType = 0

		if (targetFrozen or state.kickMode) and math.abs(dist) < CLOSE_X and y < targetY then
			state.controlW = false
		end

		local ceiling = RaytracePlatforms(x, y, x, y - HEADROOM_CHECK)
		state.controlS = ceiling
		if ceiling and state.waterPotion ~= nil then
			state.controlW = false
		end

		movement.SeekAir(state, air, fly)

		if fly < OUT_OF_FLY then
			state.controlW = false
		end
	end

	-- Steer straight for a waypoint: sideways towards it, and up while it is above.
	local function followPath(state, x, y, waypointX, waypointY, air, fly)
		local dist = x - waypointX

		state.controlA = dist > WAYPOINT_SLACK
		state.controlD = dist < -WAYPOINT_SLACK
		state.controlW = waypointY < y
		state.controlS = false

		local wallRight = RaytracePlatforms(x, y, x + WALL_CHECK, y)
		local wallLeft  = RaytracePlatforms(x, y, x - WALL_CHECK, y)

		avoidPoints(state, x, y)
		escapeMaterial(state, x, y, waypointX, dist, wallRight, wallLeft)

		state.damageType = 0

		movement.SeekAir(state, air, fly)

		if fly < OUT_OF_FLY then
			state.controlW = false
		end
	end

	table.insert(initializers, function(state)
		state.stopY       = false
		state.swapSide    = false
		state.giveSpace   = DEFAULT_GIVE_SPACE
		state.onRight     = false
		state.rest        = false
		state.move        = -1
		state.materialGas = -1
		state.stick       = false
		state.huntTarget  = nil -- the living player it moves towards while it has no target
	end)

	-- The nearest living player at any distance, or nil.
	local function nearestLivingPlayer(x, y)
		local nearest, nearestLength

		for peerId, playerData in pairs(ctx.players) do
			local player = playerData.entity

			if peerId ~= ctx.my_id and combat.IsSuitableTarget(player) then
				local playerX, playerY = EntityGetTransform(player)
				local dx               = playerX - x
				local dy               = playerY - y
				local length           = dx * dx + dy * dy

				if nearestLength == nil or length < nearestLength then
					nearest       = player
					nearestLength = length
				end
			end
		end

		return nearest
	end

	-- Pick the player to hunt again every HUNT_INTERVAL frames, or at once when it has none or
	-- the one it had died.
	local function updateHunt(state, x, y)
		local stale = state.huntTarget == nil or not combat.IsSuitableTarget(state.huntTarget)

		if stale or GameGetFrameNum() % HUNT_INTERVAL == 0 then
			state.huntTarget = nearestLivingPlayer(x, y)
		end
	end

	function movement.ChooseMovement(state)
		local player = ctx.my_player.entity
		local x, y   = EntityGetTransform(player)

		if RaytracePlatforms(x, y, x, y + GROUND_CHECK_DEPTH) then
			takeOff(state)

			return
		end

		local air       = ComponentGetValue2(state.damageModel, "air_in_lungs")
		local fly       = ComponentGetValue2(state.dataComponent, "mFlyingTimeLeft")
		local ambrosia  = body.HasAmbrosia(player) and state.initTimer > body.NO_SHOOT_TIME + AMBROSIA_IDLE_DELAY

		if ambrosia then
			idle(state, x, y, air, fly)

			return
		end

		local goal = state.target
		if goal == nil then
			updateHunt(state, x, y)
			goal = state.huntTarget
		end

		if goal == nil then
			idle(state, x, y, air, fly)

			return
		end

		-- A player it has no clear line to is reached along a path. With a clear line, at a
		-- creature, or while no path has come, it moves the usual way.
		if state.lastDidHit and EntityHasTag(goal, "ew_client") then
			movement.UpdatePath(state, goal, x, y)

			local waypointX, waypointY = movement.NextWaypoint(state, x, y)
			if waypointX ~= nil then
				followPath(state, x, y, waypointX, waypointY, air, fly)

				return
			end
		end

		chase(state, goal, x, y, air, fly)
	end
end

do -- MARK: Controls
	-- It aims to fly this far above where it is.
	local FLYING_TARGET_OFFSET = 10

	table.insert(initializers, function(state)
		state.controlA = false
		state.controlW = false
		state.controlD = false
		state.controlS = false
		state.wasA     = false
		state.wasS     = false
		state.wasW     = false
		state.wasD     = false
	end)

	-- Turn the chosen movement into button presses.
	function movement.ApplyControls(state)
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

		local _, y = EntityGetTransform(ctx.my_player.entity)
		ComponentSetValue2(state.controlComponent, "mFlyingTargetY", y - FLYING_TARGET_OFFSET)
	end
end

do -- MARK: Hazards
	local HAZARD_RADIUS = 256

	-- Projectiles are sampled on one frame of each PROJECTILE_CYCLE and checked again
	-- PROJECTILE_RECHECK frames later; one that has not moved is avoided. Teleporters are looked
	-- for on TELEPORTER_FRAME of each TELEPORTER_CYCLE.
	local PROJECTILE_CYCLE   = 4
	local PROJECTILE_SAMPLE  = 0
	local PROJECTILE_RECHECK = 2
	local TELEPORTER_CYCLE   = 10
	local TELEPORTER_FRAME   = 6

	-- Frames between removals of dead entities from state.ignore, which otherwise grows for the
	-- whole life. Entity ids are not used again, so a dead entry can never match a new entity.
	local IGNORE_SWEEP_INTERVAL = 60

	-- Spell fields that are safe to stand in.
	local HARMLESS_FIELDS = {
		["data/entities/projectiles/deck/regeneration_field.xml"] = true,
		["data/entities/projectiles/deck/shield_field.xml"]       = true,
		["data/entities/projectiles/deck/temporary_wall.xml"]     = true,
		["data/entities/projectiles/deck/temporary_platform.xml"] = true,
	}

	-- Its own projectiles that cannot hurt it, and harmless fields.
	local function isHarmless(state, projectile)
		local com  = EntityGetFirstComponentIncludingDisabled(projectile, "ProjectileComponent")
		local name = EntityGetFilename(projectile)

		if HARMLESS_FIELDS[name] then return true end
		if com == nil then return false end
		if ComponentGetValue2(com, "mShooterHerdId") ~= state.herdId then return false end

		return ComponentGetValue2(com, "friendly_fire")
			or (
				ComponentGetValue2(com, "collide_with_shooter_frames") == -1
				and ComponentGetValue2(com, "mWhoShot") == ctx.my_player.entity
			)
	end

	local function sampleProjectile(state, projectile)
		if state.ignore[projectile] then return end

		if isHarmless(state, projectile) then
			state.ignore[projectile] = true

			return
		end

		local x, y = EntityGetTransform(projectile)
		state.sampledX[projectile] = x
		state.sampledY[projectile] = y
	end

	-- Remove every entry from a table.
	local function clear(tbl)
		for key in pairs(tbl) do
			tbl[key] = nil
		end
	end

	table.insert(initializers, function(state)
		state.ignore   = {} -- set of projectiles and teleporters already looked at
		state.sampledX = {} -- projectile x and y sampled to see whether the projectile moves,
		state.sampledY = {} -- by projectile
		state.stayAway = {} -- points to keep away from: { x, y, entity, expiry frame }
	end)

	-- Avoid projectiles that sit still (mines, black holes and the like) and teleporters.
	function movement.AvoidHazards(state)
		local x, y  = EntityGetTransform(ctx.my_player.entity)
		local frame = GameGetFrameNum()
		local phase = frame % PROJECTILE_CYCLE

		if frame % IGNORE_SWEEP_INTERVAL == 0 then
			for entity in pairs(state.ignore) do
				if not EntityGetIsAlive(entity) then
					state.ignore[entity] = nil
				end
			end
		end

		if phase == PROJECTILE_SAMPLE then
			for _, projectile in ipairs(EntityGetInRadiusWithTag(x, y, HAZARD_RADIUS, "projectile")) do
				sampleProjectile(state, projectile)
			end
		elseif phase == PROJECTILE_RECHECK then
			for _, projectile in ipairs(EntityGetInRadiusWithTag(x, y, HAZARD_RADIUS, "projectile")) do
				local projX, projY = EntityGetTransform(projectile)
				local sampledX     = state.sampledX[projectile]

				if sampledX ~= nil then
					state.ignore[projectile] = true

					if sampledX == projX and state.sampledY[projectile] == projY then
						table.insert(state.stayAway, { projX, projY, projectile })
					end
				end
			end

			clear(state.sampledX)
			clear(state.sampledY)
		end

		if frame % TELEPORTER_CYCLE ~= TELEPORTER_FRAME then return end

		for _, entity in ipairs(EntityGetInRadius(x, y, HAZARD_RADIUS)) do
			local isTeleporter = EntityGetFirstComponentIncludingDisabled(entity, "TeleportComponent") ~= nil

			if isTeleporter and not state.ignore[entity] then
				state.ignore[entity] = true

				local entX, entY = EntityGetTransform(entity)
				table.insert(state.stayAway, { entX, entY, entity })
			end
		end
	end
end

do -- MARK: Travel
	-- How often it checks whether to teleport, and on which frame of the interval.
	local TRAVEL_INTERVAL = 60
	local TRAVEL_FRAME    = 59

	-- A teleport sets the position again after TELEPORT_SETTLE_FRAMES, then pushes it up.
	local TELEPORT_SETTLE_FRAMES = 30
	local FLOAT_SPEED            = -40

	-- Within CURSED_EDGE of the seam where the world wraps, it is moved to a fixed spot.
	local CURSED_EDGE    = 512
	local CURSED_ESCAPE_X = 14074
	local CURSED_ESCAPE_Y = -820

	-- Higher than any area number, so no living player means no teleport.
	local NO_AREA = 100

	-- Where to put the notplayer for an area number, for each layout of the world.
	-- Points marked `once` share noTp: only the first of them is ever used in a session.
	local AREA_EXITS = {
		-- np.GetGameModeNr() == 2
		nightmare     = {
			[1] = { 191, 1514 },
			[2] = { 191, 4066 },
			[3] = { 191, 6626 },
			[4] = { 191, 10722 },
			[5] = { 3244, 13084, once = true },
			[6] = { 1900, 13100, once = true },
			[8] = { 6400, 15000 },
		},
		newGamePlus   = {
			[1] = { 191, 1514 },
			[2] = { 191, 3040 },
			[3] = { 191, 6626 },
			[4] = { 191, 10722 },
			[5] = { 3244, 13084, once = true },
			[6] = { 1900, 13100, once = true },
			[8] = { 6400, 15000 },
		},
		normal        = {
			[1]  = { 191, 1514 },
			[2]  = { 191, 3066 },
			[3]  = { 191, 5114 },
			[4]  = { 191, 6634 },
			[5]  = { 191, 8696 },
			[6]  = { 191, 10730 },
			[7]  = { 3244, 13084, once = true },
			[8]  = { 1900, 13100, once = true },
			[10] = { 6400, 15000 },
		},
	}

	-- Kept for the whole session, not per life: see AREA_EXITS.
	local noTp

	local function float()
		local player        = ctx.my_player.entity
		local characterData = EntityGetFirstComponentIncludingDisabled(player, "CharacterDataComponent")

		ComponentSetValue2(characterData, "mVelocity", 0, FLOAT_SPEED)
	end

	-- Set the position, and set it again a little later in case the body was moved while the
	-- area loaded, then give a small upward push.
	local function teleport(x, y)
		async(function()
			EntitySetTransform(ctx.my_player.entity, x, y)
			wait(TELEPORT_SETTLE_FRAMES)
			EntitySetTransform(ctx.my_player.entity, x, y)
			float()
		end)
	end

	local function teleportToArea(area)
		local exits

		if np.GetGameModeNr() == 2 then
			exits = AREA_EXITS.nightmare
		elseif tonumber(SessionNumbersGetValue("NEW_GAME_PLUS_COUNT")) > 0 then
			exits = AREA_EXITS.newGamePlus
		else
			exits = AREA_EXITS.normal
		end

		local exit = exits[area]
		if exit == nil then return end

		if exit.once then
			if noTp ~= nil then return end

			noTp = true
		end

		teleport(exit[1], exit[2])
	end

	-- When the notplayer is in an earlier area than every living player, move it to the holy
	-- mountain at the top of the area of the living player who is furthest behind.
	local function teleportToNextHm()
		local myArea     = -1
		local othersArea = NO_AREA

		for peerId, playerData in pairs(ctx.players) do
			local player = playerData.entity
			local x, y   = EntityGetTransform(player)
			if x == nil or tether.not_in_normal_area(x, y) then return end

			if peerId == ctx.my_id then
				myArea = tether.position_to_area_number(x, y, true)
			elseif combat.IsSuitableTarget(player) then
				local area = tether.position_to_area_number(x, y)

				if area < othersArea then
					othersArea = area
				end
			end
		end

		if myArea < othersArea then
			teleportToArea(othersArea - 1)
		end
	end

	local function teleportOutsideCursed()
		if np.GetGameModeNr() == 2 then return end

		local x            = EntityGetTransform(ctx.my_player.entity)
		local worldWidth   = BiomeMapGetSize() * 512
		local howFarRight  = (x - BiomeMapGetSize() * 256) % worldWidth

		if howFarRight <= CURSED_EDGE or howFarRight >= worldWidth - CURSED_EDGE then
			teleport(CURSED_ESCAPE_X, CURSED_ESCAPE_Y)
		end
	end

	function movement.Travel()
		if GameGetFrameNum() % TRAVEL_INTERVAL ~= TRAVEL_FRAME then return end

		teleportToNextHm()
		teleportOutsideCursed()
	end
end

function movement.Init(state)
	for _, init in ipairs(initializers) do
		init(state)
	end
end

return movement
