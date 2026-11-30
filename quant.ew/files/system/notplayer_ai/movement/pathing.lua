-- Getting to a player along a plan: legs that walk along a floor, and flights from one floor to the
-- next that need a known amount of flight. The plan comes from the native planner over the
-- terrain the game has loaded; when that does not reach the goal, the host's proxy, which keeps the
-- whole explored world, is asked as well. The legs are followed the way a player moves:
--
-- walk: run along the floor and jump over steps, with no flight.
-- fly:  wait on the ground for a full tank, then climb with a constant burn to a point above,
--       cross in pulses of flight at one height, and let go to fall to a point below.
local steering = dofile_once("mods/quant.ew/files/system/notplayer_ai/movement/steering.lua")
local nav      = dofile_once("mods/quant.ew/files/system/notplayer_ai/nav.lua")

local pathing = {}

do -- MARK: Logging
	-- Every line of the plan following starts with this, so a log can be searched for it. Lines
	-- come at events only: plans, answers from the host, legs, take-offs, landings, dropped plans.
	local LOG_PREFIX = "notplayer_nav: "

	-- The planner stats that matter most in a log; see plan_text in shared/src/nav.rs.
	local STAT_KEYS = { "call_ms", "tiles", "tiles_rebuilt", "cached_landings", "platforms", "flight_nodes",
		"expanded" }

	-- Each error of the planner is logged once.
	local loggedErrors = {}

	function pathing.Log(format, ...)
		print(LOG_PREFIX .. string.format(format, ...))
	end

	function pathing.LogError(err)
		local text = tostring(err)
		if loggedErrors[text] then return end

		loggedErrors[text] = true
		pathing.Log("the planner failed: %s", text)
	end

	-- The legs of a plan in short: "walk 96 px, fly 1.92 s, walk 152 px".
	function pathing.LegsText(plan)
		local parts = {}

		for _, leg in ipairs(plan.legs) do
			if leg.fly then
				table.insert(parts, string.format("fly %.2f s", leg.fuel))
			else
				local first = leg.points[1]
				local last  = leg.points[#leg.points]
				table.insert(parts, string.format("walk %d px", math.floor(math.abs(last[1] - first[1]))))
			end
		end

		if #parts == 0 then return "no legs" end

		return table.concat(parts, ", ")
	end

	function pathing.StatsText(plan)
		local parts = {}

		for _, key in ipairs(STAT_KEYS) do
			local value = plan.stats[key]
			if value ~= nil then
				table.insert(parts, key .. "=" .. value)
			end
		end

		return table.concat(parts, " ")
	end

	-- The start of a leg: where it goes, and for a flight what it needs.
	function pathing.LogLeg(state, fuel)
		local plan = state.plan
		local leg  = plan.legs[state.legIndex]
		if leg == nil then return end

		local last = leg.points[#leg.points]
		if leg.fly then
			pathing.Log("leg %d of %d: fly to %d,%d, needs %.2f s, has %.2f s", state.legIndex, #plan.legs, last[1],
				last[2], leg.fuel, fuel)
		else
			pathing.Log("leg %d of %d: walk to %d,%d", state.legIndex, #plan.legs, last[1], last[2])
		end
	end
end

do -- MARK: Plans
	-- A new plan is made every PLAN_INTERVAL frames while it is not in a flight, and PLAN_RETRY
	-- frames after it lost its plan. The host is asked at most every HOST_INTERVAL frames; it
	-- answers each peer at most once a second.
	local PLAN_INTERVAL = 60 * 3
	local PLAN_RETRY    = 20
	local HOST_INTERVAL = 60 * 2

	-- The point of the first leg to go to: the end of the part of the leg nearest the body. A plan
	-- from the host was made for where the body was a moment ago.
	local function firstPoint(leg, x, y)
		local best, bestDistance = 2, math.huge

		for i = 2, #leg.points do
			local from     = leg.points[i - 1]
			local to       = leg.points[i]
			local distance = steering.DistanceToSegment(x, y, from[1], from[2], to[1], to[2])

			if distance < bestDistance then
				best         = i
				bestDistance = distance
			end
		end

		return best
	end

	local function startPlan(state, plan, x, y, fuel, source)
		state.plan       = plan
		state.planSource = source
		state.legIndex   = 1
		state.pointIndex = 2
		state.tookOff    = false
		state.legFrame   = GameGetFrameNum()

		if #plan.legs > 0 then
			state.pointIndex = firstPoint(plan.legs[1], x, y)
		end

		pathing.ResetProgress(state)
		pathing.Log("following the %s plan from point %d: %s", source, state.pointIndex, pathing.LegsText(plan))
		pathing.LogLeg(state, fuel)
	end

	-- Whether it is in the air on a flight of its plan, where a new plan would waste the fuel it
	-- took off with.
	local function inFlight(state)
		local leg = state.plan ~= nil and state.plan.legs[state.legIndex]

		return leg and leg.fly and state.tookOff
	end

	local function replan(state, goal, x, y, fuel)
		local frame        = GameGetFrameNum()
		local goalX, goalY = EntityGetTransform(goal)

		state.planFrame = frame

		local plan, err = nav.Plan(x, y, goalX, goalY, fuel, false)
		if plan == nil then
			pathing.LogError(err)
		else
			pathing.Log("local plan from %.0f,%.0f to %.0f,%.0f with %.2f s: reaches goal %s; %s; %s", x, y, goalX,
				goalY, fuel, tostring(plan.reached), pathing.LegsText(plan), pathing.StatsText(plan))
		end

		if plan ~= nil and plan.reached then
			startPlan(state, plan, x, y, fuel, "local")

			return
		end

		-- Until the host answers, a plan that does not reach the goal still leads toward it.
		if plan ~= nil and #plan.legs > 0 then
			startPlan(state, plan, x, y, fuel, "local")
		else
			state.plan = nil
		end

		local hostFree = state.hostFrame == nil or frame - state.hostFrame >= HOST_INTERVAL
		if hostFree then
			state.hostId    = nav.RequestPlan(x, y, goalX, goalY, fuel)
			state.hostFrame = frame
			pathing.Log("asked the host for plan %d from %.0f,%.0f to %.0f,%.0f", state.hostId, x, y, goalX, goalY)
		end
	end

	-- Plan again soon: the plan was lost, or the body left it. `reason` says why, for the log.
	function pathing.Drop(state, reason, x, y)
		if state.plan ~= nil then
			pathing.Log("dropped the %s plan at %.0f,%.0f on leg %d, point %d: %s", state.planSource, x, y,
				state.legIndex, state.pointIndex, reason)
		end

		state.plan      = nil
		state.planFrame = GameGetFrameNum() - PLAN_INTERVAL + PLAN_RETRY
	end

	-- Keep a plan to `goal`: make one when the goal changed, when the plan is old and it is not in
	-- a flight, or soon after the plan was lost; and take the host's plan when it comes, unless the
	-- plan it has reaches the goal.
	function pathing.Update(state, goal, x, y, fuel)
		if goal ~= state.pathGoal then
			local goalX, goalY = EntityGetTransform(goal)
			pathing.Log("new goal %s at %.0f,%.0f", tostring(goal), goalX, goalY)

			state.pathGoal  = goal
			state.plan      = nil
			state.planFrame = nil
			state.hostId    = nil
		end

		local since = PLAN_INTERVAL
		if state.planFrame ~= nil then
			since = GameGetFrameNum() - state.planFrame
		end

		if since >= PLAN_INTERVAL and not inFlight(state) then
			replan(state, goal, x, y, fuel)
		end

		if state.hostId == nil then return end

		local plan = nav.TakePlan(state.hostId)
		if plan == nil then return end

		local waited = GameGetFrameNum() - state.hostFrame
		local id     = state.hostId
		state.hostId = nil

		local haveBetter = state.plan ~= nil and state.plan.reached
		local use        = not haveBetter and #plan.legs > 0 and not inFlight(state)

		local verdict = "used"
		if haveBetter then
			verdict = "not used: the local plan reaches the goal"
		elseif #plan.legs == 0 then
			verdict = "not used: it has no legs"
		elseif not use then
			verdict = "not used: in a flight"
		end
		pathing.Log("host plan %d after %d frames: reaches goal %s; %s; %s; %s", id, waited, tostring(plan.reached),
			pathing.LegsText(plan), pathing.StatsText(plan), verdict)

		if use then
			startPlan(state, plan, x, y, fuel, "host")
		end
	end
end

do -- MARK: Progress
	-- A plan is dropped when the body is further than OFF_COURSE from the part of the leg it is on,
	-- or when it comes no closer to its next point by PROGRESS_STEP in STUCK_FRAMES.
	local OFF_COURSE    = 48
	local PROGRESS_STEP = 2
	local STUCK_FRAMES  = 120

	function pathing.ResetProgress(state)
		state.progressFrame    = GameGetFrameNum()
		state.progressDistance = math.huge
	end

	-- Whether the body still follows its leg toward `point` from `from`, and if not, why.
	function pathing.OnCourse(state, x, y, from, point)
		local off = steering.DistanceToSegment(x, y, from[1], from[2], point[1], point[2])
		if off > OFF_COURSE then
			return false, string.format("off course by %.0f px from %d,%d to %d,%d", off, from[1], from[2], point[1],
				point[2])
		end

		local dx       = point[1] - x
		local dy       = point[2] - y
		local distance = math.sqrt(dx * dx + dy * dy)

		if distance < state.progressDistance - PROGRESS_STEP then
			state.progressDistance = distance
			state.progressFrame    = GameGetFrameNum()
		end

		if GameGetFrameNum() - state.progressFrame >= STUCK_FRAMES then
			return false, string.format("no closer to %d,%d for %d frames, %.0f px away", point[1], point[2],
				STUCK_FRAMES, distance)
		end

		return true
	end
end

do -- MARK: Legs
	-- A point of a flight is reached within REACH_X to the side, and from REACH_ABOVE below it to
	-- REACH_BELOW above it: a point passed in a fall still counts, and a climb comes close before
	-- it turns. A walk only needs the side. The end of a flight is reached on the ground within
	-- LANDING_REACH; over the landing within LANDING_OVER, it lets go.
	local REACH_X       = 6
	local REACH_ABOVE   = 3
	local REACH_BELOW   = 10
	local WALK_REACH_Y  = 16
	local LANDING_REACH = 16
	local LANDING_OVER  = 4

	-- Over a landing it lets go only with ground within LAND_PROBE below one of LAND_COLUMNS
	-- (beside its middle): the planner's cells are 4 px, so the edge of a floor can be a few pixels
	-- short of where the planner thinks it is.
	local LAND_PROBE   = 16
	local LAND_COLUMNS = { -2, 0, 2 }

	-- A point more than CLIMB_BAND above is climbed to with a constant burn; nearer, pulses of
	-- flight lift it. At the end of a line that is more level than steep, it climbs before it
	-- moves across, so that it does not go under the edge it climbs past.
	local CLIMB_BAND = 12

	-- It steers sideways only when further than this from the point. Standing, it brakes against a
	-- drift faster than BRAKE_SPEED (px/s), so it does not slide off a narrow ledge.
	local STEER_SLACK = 2
	local BRAKE_SPEED = 8

	-- A step more than STEP_UP above, within JUMP_AHEAD to the side, is jumped. Up alone jumps
	-- (about 12 px) and uses no flight.
	local STEP_UP    = 4
	local JUMP_AHEAD = 10

	-- Before a flight it waits on the ground until the tank holds FUEL_MARGIN times what the
	-- flight needs, or is FUEL_READY full. The tank fills in half a second on the ground, and only
	-- with Fly let go. A drop needs almost nothing, so it does not wait.
	local FUEL_MARGIN = 1.5
	local FUEL_READY  = 0.95

	-- Level flight: pulses of PULSE_ON frames of flight with PULSE_OFF frames between them, the
	-- pattern that flies furthest on a tank. Below the point by more than LEVEL_BAND it pulses at
	-- once.
	local PULSE_ON   = 9
	local PULSE_OFF  = 23
	local LEVEL_BAND = 6

	-- In a pulse it aims this far above itself, for the full thrust the planner counts on.
	local PULSE_TARGET = 10

	local function steerTo(state, x, pointX)
		local dx = pointX - x

		state.controlA = dx < -STEER_SLACK
		state.controlD = dx > STEER_SLACK
	end

	-- Press against the way it drifts, to stand still.
	local function brake(state)
		local vx = ComponentGetValue2(state.dataComponent, "mVelocity")

		state.controlA = vx > BRAKE_SPEED
		state.controlD = vx < -BRAKE_SPEED
	end

	local function nextPoint(state, leg, x, y, fuel)
		state.pointIndex = state.pointIndex + 1
		pathing.ResetProgress(state)

		if state.pointIndex <= #leg.points then return end

		if leg.fly then
			local airFrames = GameGetFrameNum() - state.takeOffFrame
			pathing.Log("landed at %.0f,%.0f: used %.2f s of flight, %.2f planned, %d frames in the air", x, y,
				state.takeOffFuel - fuel, leg.fuel, airFrames)
		else
			pathing.Log("walked to %.0f,%.0f in %d frames", x, y, GameGetFrameNum() - state.legFrame)
		end

		state.legIndex   = state.legIndex + 1
		state.pointIndex = 2
		state.tookOff    = false
		state.legFrame   = GameGetFrameNum()
		pathing.LogLeg(state, fuel)
	end

	-- Run along the floor to the next point, and jump where the floor steps up or a wall stops it.
	local function walk(state, leg, x, y, fuel, onGround)
		local point = leg.points[state.pointIndex]
		local dx    = point[1] - x
		local rise  = y - point[2]

		if math.abs(dx) <= REACH_X and math.abs(rise) <= WALK_REACH_Y then
			nextPoint(state, leg, x, y, fuel)

			return "walking"
		end

		steerTo(state, x, point[1])

		local blocked = ComponentGetValue2(state.dataComponent, "mCollidedHorizontally")
		local stepUp  = rise > STEP_UP and math.abs(dx) < JUMP_AHEAD

		-- A jump starts on the press, so Up is let go for a frame between jumps.
		if onGround and (stepUp or blocked) then
			state.controlJump = not state.wasUp
		end

		return "walking"
	end

	-- Hold flight in pulses to stay at the height of `pointY`.
	local function pulse(state, y, pointY)
		local frame = GameGetFrameNum()

		if frame < state.pulseUntil then
			state.controlW   = true
			state.flyTargetY = y - PULSE_TARGET

			return
		end

		local rested  = frame >= state.pulseUntil + PULSE_OFF
		local below   = y > pointY
		local dropped = y > pointY + LEVEL_BAND

		if (rested and below) or dropped then
			state.pulseUntil = frame + PULSE_ON
			state.controlW   = true
			state.flyTargetY = y - PULSE_TARGET
		end
	end

	local function groundBelow(x, y)
		for _, offset in ipairs(LAND_COLUMNS) do
			if RaytracePlatforms(x + offset, y, x + offset, y + LAND_PROBE) then return true end
		end

		return false
	end

	-- The way the flight goes to the side at its end: -1, 1, or 0 if it ends straight up or down.
	local function endDirection(leg)
		for i = #leg.points, 2, -1 do
			local dx = leg.points[i][1] - leg.points[i - 1][1]
			if dx ~= 0 then
				return dx > 0 and 1 or -1
			end
		end

		return 0
	end

	-- A flight: wait for a full tank, then climb, cross or fall from point to point, and land.
	local function fly(state, leg, x, y, fuel, onGround)
		if not state.tookOff then
			local start = leg.points[1]
			local tank  = ComponentGetValue2(state.dataComponent, "fly_time_max")
			local needs = math.min(tank * FUEL_READY, leg.fuel * FUEL_MARGIN)

			-- On the ground it stands at the take-off point until the tank is ready. Off the ground
			-- before the flight began, with less than the flight needs (it slid off the edge), it
			-- plans again from where it is, with the flight it has.
			if onGround then
				local away = math.abs(start[1] - x) > REACH_X
				if fuel < needs or away then
					if away then
						steerTo(state, x, start[1])
					else
						brake(state)
					end
					pathing.ResetProgress(state)

					return string.format("waiting for flight, %.1f of %.1f (flight needs %.1f)", fuel, tank, leg.fuel)
				end
			elseif fuel < leg.fuel then
				pathing.Drop(state, string.format("in the air before the take-off with %.2f s, flight needs %.2f s",
					fuel, leg.fuel), x, y)

				return "lost the take-off"
			end

			state.tookOff      = true
			state.pulseUntil   = -PULSE_OFF
			state.takeOffFrame = GameGetFrameNum()
			state.takeOffFuel  = fuel
			pathing.Log("took off at %.0f,%.0f with %.2f s after %d frames on the ground, flight needs %.2f s", x, y,
				fuel, GameGetFrameNum() - state.legFrame, leg.fuel)
		end

		local from    = leg.points[state.pointIndex - 1]
		local point   = leg.points[state.pointIndex]
		local landing = state.pointIndex == #leg.points
		local dx      = point[1] - x
		local dy      = point[2] - y

		if landing then
			local landed = onGround and math.abs(dx) <= LANDING_REACH and math.abs(dy) <= LANDING_REACH
			if landed then
				nextPoint(state, leg, x, y, fuel)

				return "landed"
			end
		elseif math.abs(dx) <= REACH_X and dy >= -REACH_ABOVE and dy <= REACH_BELOW then
			nextPoint(state, leg, x, y, fuel)

			return "flying"
		end

		-- Above: a constant burn. The engine aims for the point, so the climb slows near it.
		if dy < -CLIMB_BAND then
			local level = math.abs(point[1] - from[1]) > math.abs(point[2] - from[2])
			if level then
				steerTo(state, x, from[1])
			else
				steerTo(state, x, point[1])
			end

			state.controlW   = true
			state.flyTargetY = point[2]

			return "climbing"
		end

		steerTo(state, x, point[1])

		-- Over the landing: let go and come down on it, once there is ground below. Without it, go
		-- on the way the flight went, which leads onto the floor, and hold the height.
		if landing and math.abs(dx) <= LANDING_OVER then
			if groundBelow(x, y) then
				-- No steering now: a push toward the point, which can be a few pixels past the edge,
				-- would carry it off a narrow ledge.
				state.controlA = false
				state.controlD = false

				return "landing"
			end

			local direction = endDirection(leg)
			state.controlA  = direction < 0
			state.controlD  = direction > 0
			pulse(state, y, point[2])

			return "looking for the floor"
		end

		-- Below: let go and fall, which costs no flight.
		if dy > REACH_BELOW then
			return "falling"
		end

		-- Level with the point, or with the landing still to the side: hold the height in pulses.
		pulse(state, y, point[2])

		return "crossing"
	end

	-- Follow the plan this frame. Returns what it does, or nil when it has no plan to follow. It
	-- takes the engine's word for whether it stands, which is exact; a short ray is not.
	function pathing.Follow(state, x, y, air, fuel)
		local onGround = ComponentGetValue2(state.dataComponent, "is_on_ground")
		local plan     = state.plan
		if plan == nil then return nil end

		local leg = plan.legs[state.legIndex]
		if leg == nil then
			-- The plan is done. If it did not reach the goal, a new one is made soon.
			local result = "done, short of the goal"
			if plan.reached then
				result = "done, at the goal"
			end
			pathing.Drop(state, result, x, y)

			return nil
		end

		state.controlA = false
		state.controlD = false
		state.controlW = false
		state.controlS = false

		local from  = leg.points[state.pointIndex - 1]
		local point = leg.points[state.pointIndex]
		local onCourse, why = pathing.OnCourse(state, x, y, from, point)
		if not onCourse then
			pathing.Drop(state, why, x, y)

			return nil
		end

		local doing
		if leg.fly then
			doing = fly(state, leg, x, y, fuel, onGround)
		else
			doing = walk(state, leg, x, y, fuel, onGround)
		end

		local wallRight, wallLeft = steering.Walls(x, y)

		steering.AvoidPoints(state, x, y)
		steering.EscapeMaterial(state, x, y, point[1], x - point[1], wallRight, wallLeft)

		state.damageType = 0

		steering.LimitFlight(state, air, fuel)

		return doing
	end

	-- Where it is in its plan, for the logs.
	function pathing.Describe(state)
		local plan = state.plan
		if plan == nil then return "no plan" end

		local leg  = plan.legs[state.legIndex]
		local kind = "done"
		if leg ~= nil then
			kind = "walk"
			if leg.fly then
				kind = string.format("fly %.1f", leg.fuel)
			end
		end

		return string.format("leg %d of %d (%s), point %d, reaches goal %s", state.legIndex, #plan.legs, kind,
			state.pointIndex, tostring(plan.reached))
	end
end

function pathing.Init(state)
	state.pathGoal         = nil   -- the entity the plan leads to
	state.plan             = nil   -- the plan it follows: { reached, legs }, see nav.Plan
	state.planFrame        = nil   -- frame of the last plan made
	state.hostId           = nil   -- id of the request to the host that has not been answered
	state.hostFrame        = nil   -- frame of the last request to the host
	state.legIndex         = 1     -- the leg it is on
	state.pointIndex       = 2     -- the point of the leg it goes to
	state.planSource       = nil   -- where the plan came from: "local" or "host"
	state.legFrame         = 0     -- the frame the leg began
	state.takeOffFrame     = 0     -- on a flight: the frame it left the ground
	state.takeOffFuel      = 0     -- and the flight it had then
	state.tookOff          = false -- on a flight: it has left the ground
	state.pulseUntil       = 0     -- in level flight: the frame the pulse of flight ends
	state.progressFrame    = 0     -- the frame it last came closer to its point
	state.progressDistance = 0     -- how close it came
end

return pathing
