-- A debug view of the notplayer's path planner, for a living player. With the mod setting
-- "nav_debug" on, the key of "rebind_nav_debug" plans a path from the player to the mouse and
-- draws it in the world: the floors the planner saw, the flights it worked out, and the path.
-- Squares of the air quadtree show as outlines: blue for those the flight searches expanded,
-- yellow for those the plan's flights pass through.
-- It also asks the host's proxy for the same plan over the whole explored world, and draws that
-- one as a line of link dots when it comes. Shift and the key pin the mouse position as the goal,
-- for plans to places off the screen.
local nav = dofile_once("mods/quant.ew/files/system/notplayer_ai/nav.lua")

local module = {}

do -- MARK: Drawing
	local SPRITES = "mods/quant.ew/files/system/notplayer_ai/nav_debug/"

	-- How long the drawing stays, in frames.
	local SHOW_FRAMES = 60 * 10

	-- The most sprites one drawing makes. Floors and links are thinned out to stay under it.
	local MAX_FLOOR_DOTS = 2500
	local MAX_LINKS      = 150
	local MAX_SQUARES    = 2000

	-- Floors of neighbouring platforms get different colours.
	local FLOOR_SPRITES = { "floor_a.png", "floor_b.png", "floor_c.png", "floor_d.png" }

	-- Pixels between the dots of a line.
	local LINK_SPACING = 12
	local PATH_SPACING = 5

	-- Floors and links further than this from the path's box are not drawn.
	local DRAW_MARGIN = 160

	local function dot(sprite, x, y)
		GameCreateSpriteForXFrames(SPRITES .. sprite, x, y, true, 0, 0, SHOW_FRAMES, true)
	end

	local function line(sprite, from, to, spacing)
		local dx    = to[1] - from[1]
		local dy    = to[2] - from[2]
		local steps = math.max(1, math.floor(math.sqrt(dx * dx + dy * dy) / spacing))

		for i = 0, steps do
			dot(sprite, from[1] + dx * i / steps, from[2] + dy * i / steps)
		end
	end

	-- The box around two points, grown by DRAW_MARGIN: { minX, minY, maxX, maxY }.
	local function drawBox(startX, startY, goalX, goalY)
		return {
			math.min(startX, goalX) - DRAW_MARGIN,
			math.min(startY, goalY) - DRAW_MARGIN,
			math.max(startX, goalX) + DRAW_MARGIN,
			math.max(startY, goalY) + DRAW_MARGIN,
		}
	end

	local function inBox(box, point)
		return point[1] >= box[1] and point[1] <= box[3] and point[2] >= box[2] and point[2] <= box[4]
	end

	local function drawFloors(plan, box)
		local visible = {}
		for _, floor in ipairs(plan.floors) do
			for _, point in ipairs(floor.points) do
				if inBox(box, point) then
					table.insert(visible, { point, FLOOR_SPRITES[floor.platform % #FLOOR_SPRITES + 1] })
				end
			end
		end

		local stride = math.ceil(#visible / MAX_FLOOR_DOTS)
		for i = 1, #visible, stride do
			-- The floor itself is under the body's centre.
			dot(visible[i][2], visible[i][1][1], visible[i][1][2] + 2)
		end
	end

	local function drawLinks(plan, box)
		local drawn = 0

		for _, link in ipairs(plan.links) do
			if drawn >= MAX_LINKS then return end

			if inBox(box, link.from) and inBox(box, link.to) then
				line("link.png", link.from, link.to, LINK_SPACING)
				drawn = drawn + 1
			end
		end
	end

	local function drawPath(plan)
		for _, leg in ipairs(plan.legs) do
			local sprite = "walk.png"
			if leg.fly then
				sprite = "fly.png"
			end

			for i = 1, #leg.points - 1 do
				line(sprite, leg.points[i], leg.points[i + 1], PATH_SPACING)
			end

			-- Where a leg ends, the body is on the ground again.
			local last = leg.points[#leg.points]
			dot("landing.png", last[1], last[2])
		end
	end

	-- A square of the air quadtree as one outline sprite of its size; see nav_debug/square_*.png.
	local function drawSquare(style, square)
		local half = square[3] / 2
		dot(style .. "_" .. square[3] .. ".png", square[1] + half, square[2] + half)
	end

	-- The squares the flight searches expanded, thinned out to MAX_SQUARES, and all the squares
	-- the plan's flights pass through, over them.
	local function drawSquares(plan, box)
		local visible = {}
		for _, square in ipairs(plan.searched) do
			local side = square[3]
			local corner = { square[1] + side, square[2] + side }
			if inBox(box, square) or inBox(box, corner) then
				table.insert(visible, square)
			end
		end

		local stride = math.ceil(#visible / MAX_SQUARES)
		for i = 1, #visible, stride do
			drawSquare("square", visible[i])
		end

		for _, square in ipairs(plan.pathSquares) do
			drawSquare("pathsquare", square)
		end
	end

	function module.Draw(plan, startX, startY, goalX, goalY)
		local box = drawBox(startX, startY, goalX, goalY)

		drawSquares(plan, box)
		drawFloors(plan, box)
		drawLinks(plan, box)
		drawPath(plan)
		dot("goal.png", goalX, goalY)
	end

	function module.DrawGoal(x, y)
		dot("goal.png", x, y)
	end

	-- A plan from the host has only its legs. They are drawn as a line of link dots, so that they
	-- show beside the local plan.
	function module.DrawHostPlan(plan)
		for _, leg in ipairs(plan.legs) do
			for i = 1, #leg.points - 1 do
				line("link.png", leg.points[i], leg.points[i + 1], PATH_SPACING)
			end
		end
	end
end

do -- MARK: Planning
	local DEFAULT_KEY = 17 -- N

	-- A short text about a plan for the screen: what it found, and how long it took.
	local function describe(plan)
		local flights  = 0
		local mostFuel = 0
		for _, leg in ipairs(plan.legs) do
			if leg.fly then
				flights  = flights + 1
				mostFuel = math.max(mostFuel, leg.fuel)
			end
		end

		local result = string.format("no way found, gave up after %.2f ms", plan.stats.call_ms)
		if plan.reached then
			result = string.format("path found in %.2f ms", plan.stats.call_ms)
		end

		return string.format("nav: %s; %d legs, %d flights, most fuel %.2f s", result, #plan.legs, flights,
			mostFuel)
	end

	-- A goal pinned with Shift and the key, for plans to places off the screen; nil when none.
	local pinnedGoal

	-- The host plan asked for last, until it comes: { id, startX, startY, goalX, goalY }.
	local hostRequest

	local function logLegs(plan)
		for i, leg in ipairs(plan.legs) do
			local last = leg.points[#leg.points]
			local kind = "walk"
			if leg.fly then
				kind = string.format("fly (fuel %.2f)", leg.fuel)
			end
			print(string.format("nav: leg %d: %s to %d,%d", i, kind, last[1], last[2]))
		end
	end

	-- Draw and log the host plan when it has come.
	local function takeHostPlan()
		if hostRequest == nil then return end

		local plan = nav.TakePlan(hostRequest.id)
		if plan == nil then return end

		module.DrawHostPlan(plan)

		local text = "host " .. describe(plan)
		GamePrint(text)
		print(string.format("%s; from %.0f,%.0f to %.0f,%.0f", text, hostRequest.startX, hostRequest.startY,
			hostRequest.goalX, hostRequest.goalY))
		print("nav: host stats " .. plan.statsText)
		logLegs(plan)

		hostRequest = nil
	end

	local function planToMouse()
		local player         = ctx.my_player.entity
		local startX, startY = EntityGetTransform(player)
		local goalX, goalY   = DEBUG_GetMouseWorld()
		local data           = EntityGetFirstComponentIncludingDisabled(player, "CharacterDataComponent")
		local fuel           = ComponentGetValue2(data, "mFlyingTimeLeft")

		if pinnedGoal ~= nil then
			goalX, goalY = pinnedGoal[1], pinnedGoal[2]
		end

		-- The host plans over the whole explored world; its answer comes in a later frame.
		hostRequest = {
			id     = nav.RequestPlan(startX, startY, goalX, goalY, fuel),
			startX = startX,
			startY = startY,
			goalX  = goalX,
			goalY  = goalY,
		}

		local plan, err = nav.Plan(startX, startY, goalX, goalY, fuel, true)
		if plan == nil then
			GamePrint("nav: the planner failed: " .. tostring(err))
			print("nav: the planner failed: " .. tostring(err))

			return
		end

		module.Draw(plan, startX, startY, goalX, goalY)

		local text = describe(plan)
		GamePrint(text)
		print(string.format("%s; from %.0f,%.0f to %.0f,%.0f, fuel %.2f", text, startX, startY, goalX,
			goalY, fuel))
		print("nav: stats " .. plan.statsText)
		print(string.format("nav: %d squares searched, %d squares on the flights", #plan.searched,
			#plan.pathSquares))
		logLegs(plan)
	end

	-- Shift and the key pin the mouse position as the goal, or remove the pin.
	local function togglePin()
		if pinnedGoal ~= nil then
			pinnedGoal = nil
			GamePrint("nav: goal pin removed")

			return
		end

		local x, y = DEBUG_GetMouseWorld()
		pinnedGoal = { x, y }
		module.DrawGoal(x, y)
		GamePrint(string.format("nav: goal pinned at %.0f,%.0f", x, y))
	end

	function module.on_world_update()
		if not ModSettingGet("quant.ew.nav_debug") then return end

		takeHostPlan()

		local key = tonumber(ModSettingGet("quant.ew.rebind_nav_debug")) or DEFAULT_KEY
		if not InputIsKeyJustDown(key) then return end

		-- 225 and 229: left and right Shift.
		if InputIsKeyDown(225) or InputIsKeyDown(229) then
			togglePin()
		else
			planToMouse()
		end
	end
end

return module
