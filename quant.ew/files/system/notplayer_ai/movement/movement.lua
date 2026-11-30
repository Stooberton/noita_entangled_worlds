-- The notplayer's movement. This file chooses what to do each frame and turns it into button
-- presses. The other files of this folder do the work:
--
-- steering.lua: what chasing and pathing share (air and flight, walls, avoid points, escapes).
-- chasing.lua:  moving the usual way, with no path: chasing, taking off, standing still.
-- pathing.lua:  plans to players, followed leg by leg: walks, and flights on a known tank.
-- hazards.lua:  keeping away from still projectiles and teleporters.
-- travel.lua:   teleporting to keep up with the living players.
local body    = dofile_once("mods/quant.ew/files/system/notplayer_ai/body.lua")
local combat  = dofile_once("mods/quant.ew/files/system/notplayer_ai/combat.lua")
local chasing = dofile_once("mods/quant.ew/files/system/notplayer_ai/movement/chasing.lua")
local hazards = dofile_once("mods/quant.ew/files/system/notplayer_ai/movement/hazards.lua")
local pathing = dofile_once("mods/quant.ew/files/system/notplayer_ai/movement/pathing.lua")
local travel  = dofile_once("mods/quant.ew/files/system/notplayer_ai/movement/travel.lua")

local movement = {}

movement.AvoidHazards = hazards.AvoidHazards
movement.Travel       = travel.Travel

do -- MARK: Choosing Movement
	-- How far below it checks for ground.
	local GROUND_CHECK_DEPTH = 2

	-- With ambrosia it stops chasing once it has been active this long past NO_SHOOT_TIME.
	local AMBROSIA_IDLE_DELAY = 4

	-- With no target it moves towards the nearest living player, chosen again this often. Players
	-- far away move slowly compared with this, so it does not need to be quick.
	local HUNT_INTERVAL = 60 * 3

	-- How often it prints what its movement does, for the logs of play tests.
	local REPORT_INTERVAL = 120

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

	-- Choose this frame's movement. Returns what it does, and the entity it moves towards.
	local function chooseMovement(state, x, y)
		local player   = ctx.my_player.entity
		local air      = ComponentGetValue2(state.damageModel, "air_in_lungs")
		local fly      = ComponentGetValue2(state.dataComponent, "mFlyingTimeLeft")
		local onGround = RaytracePlatforms(x, y, x, y + GROUND_CHECK_DEPTH)
		local ambrosia = body.HasAmbrosia(player) and state.initTimer > body.NO_SHOOT_TIME + AMBROSIA_IDLE_DELAY

		-- Only a plan jumps, or aims its flight at a height.
		state.controlJump = false
		state.flyTargetY  = nil

		local goal
		if not ambrosia then
			goal = state.target
			if goal == nil then
				updateHunt(state, x, y)
				goal = state.huntTarget
			end
		end

		-- A player it has no clear line to is reached along a plan. With a clear line, at a
		-- creature, or while it has no plan, it moves the usual way. A plan is followed before the
		-- take-off below, so on the ground it can stay to refill its flight.
		if goal ~= nil and state.lastDidHit and EntityHasTag(goal, "ew_client") then
			pathing.Update(state, goal, x, y, fly)

			local doing = pathing.Follow(state, x, y, air, fly)
			if doing ~= nil then
				return string.format("%s on a plan, flight %.1f", doing, fly), goal
			end
		end

		if onGround then
			chasing.TakeOff(state)

			return "taking off", goal
		end

		if ambrosia then
			chasing.Idle(state, x, y, air, fly)

			return "idle (ambrosia)"
		end

		if goal == nil then
			chasing.Idle(state, x, y, air, fly)

			return "idle"
		end

		chasing.Chase(state, goal, x, y, air, fly)

		return "chasing", goal
	end

	function movement.ChooseMovement(state)
		local x, y       = EntityGetTransform(ctx.my_player.entity)
		local mode, goal = chooseMovement(state, x, y)

		if GameGetFrameNum() % REPORT_INTERVAL ~= 0 then return end

		local goalText = "none"
		if goal ~= nil then
			local goalX, goalY = EntityGetTransform(goal)
			goalText = string.format("%.0f,%.0f", goalX, goalY)
		end
		print(string.format("notplayer_ai: %s at %.0f,%.0f, goal %s, %s", mode, x, y, goalText,
			pathing.Describe(state)))
	end
end

do -- MARK: Controls
	-- It aims to fly this far above where it is, unless a plan aims at a height.
	local FLYING_TARGET_OFFSET = 10

	-- Turn the chosen movement into button presses. Up also jumps on its own, which a plan uses to
	-- jump without flight.
	function movement.ApplyControls(state)
		body.Press(state, "Left", state.controlA, state.wasA)
		state.wasA = state.controlA

		body.Press(state, "Right", state.controlD, state.wasD)
		state.wasD = state.controlD

		local down = state.controlS and not state.controlW
		local up   = state.controlW or state.controlJump
		body.Press(state, "Down", down, state.wasS)
		body.Press(state, "Up", up, state.wasUp)
		body.Press(state, "Fly", state.controlW, state.wasW)
		state.wasS  = down
		state.wasUp = up
		state.wasW  = state.controlW

		local targetY = state.flyTargetY
		if targetY == nil then
			local _, y = EntityGetTransform(ctx.my_player.entity)
			targetY = y - FLYING_TARGET_OFFSET
		end
		ComponentSetValue2(state.controlComponent, "mFlyingTargetY", targetY)
	end
end

function movement.Init(state)
	pathing.Init(state)
	chasing.Init(state)
	hazards.Init(state)

	state.huntTarget  = nil   -- the living player it moves towards while it has no target
	state.controlA    = false
	state.controlW    = false
	state.controlD    = false
	state.controlS    = false
	state.controlJump = false -- Up alone, for a jump with no flight
	state.flyTargetY  = nil   -- the height its flight aims for, if not just above itself
	state.wasUp       = false
	state.wasA        = false
	state.wasS        = false
	state.wasW        = false
	state.wasD        = false
end

return movement
