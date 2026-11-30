-- Path plans from the native planner (ewext nav_plan), which works on the engine's own
-- pathfinding grid. A plan is a list of legs: a walk along the ground, or a flight from one
-- floor to the next that needs a known amount of flight time in the tank.
local nav = {}

-- The text of a plan into a table; see nav.Plan.
local readPlan

do -- MARK: Reading Plans
	-- "x,y x,y ..." from position `from` of `words` into a list of { x, y }.
	local function readPoints(words, from)
		local points = {}

		for i = from, #words do
			local x, y = string.match(words[i], "^(-?%d+),(-?%d+)$")
			table.insert(points, { tonumber(x), tonumber(y) })
		end

		return points
	end

	-- One function for each kind of line; see plan_text in shared/src/nav.rs for the format.
	local readers = {}

	function readers.plan(plan, words)
		plan.reached  = words[2] == "1"
		plan.expanded = tonumber(words[3])
		plan.millis   = tonumber(words[4])
	end

	-- "stats key=value ...": what the plan cost. The text is kept for the log as it is.
	function readers.stats(plan, words)
		plan.statsText = table.concat(words, " ", 2)
		for i = 2, #words do
			local key, value = string.match(words[i], "^([%w_]+)=(.+)$")
			plan.stats[key] = tonumber(value)
		end
	end

	function readers.walk(plan, words)
		table.insert(plan.legs, { fly = false, fuel = 0, points = readPoints(words, 2) })
	end

	function readers.fly(plan, words)
		table.insert(plan.legs, { fly = true, fuel = tonumber(words[2]), points = readPoints(words, 3) })
	end

	function readers.floor(plan, words)
		table.insert(plan.floors, { platform = tonumber(words[2]), points = readPoints(words, 3) })
	end

	function readers.link(plan, words)
		local points = readPoints(words, 3)
		table.insert(plan.links, { fuel = tonumber(words[2]), from = points[1], to = points[2] })
	end

	-- "left,top,side ..." from position 2 of `words` into a list of { left, top, side }.
	local function readSquares(words)
		local squares = {}

		for i = 2, #words do
			local left, top, side = string.match(words[i], "^(-?%d+),(-?%d+),(%d+)$")
			table.insert(squares, { tonumber(left), tonumber(top), tonumber(side) })
		end

		return squares
	end

	function readers.searched(plan, words)
		plan.searched = readSquares(words)
	end

	function readers.pathsquares(plan, words)
		plan.pathSquares = readSquares(words)
	end

	readPlan = function(text)
		local plan = {
			reached     = false,
			expanded    = 0,
			millis      = 0,
			stats       = {},
			statsText   = "",
			legs        = {},
			floors      = {},
			links       = {},
			searched    = {},
			pathSquares = {},
		}

		for line in string.gmatch(text, "[^\n]+") do
			local words = {}
			for word in string.gmatch(line, "%S+") do
				table.insert(words, word)
			end

			readers[words[1]](plan, words)
		end

		return plan
	end

	-- A plan from one point to another, in world pixels. `fuel` is the flight time left; plans are
	-- for the default tank of flight. With `debug`, the plan also has the floors and links the
	-- planner looked at.
	--
	-- Returns { reached, expanded, millis, stats, statsText, legs, floors, links, searched,
	-- pathSquares }, or nil and the error when the planner fails. `searched` and `pathSquares` are
	-- squares of the air quadtree as { left, top, side } in pixels: those the flight searches
	-- expanded, and those the plan's flights pass through. A leg is { fly, fuel, points }; if `reached` is false the legs lead to the place
	-- nearest the goal that the body can get to.
	function nav.Plan(startX, startY, goalX, goalY, fuel, debug)
		local ok, text = pcall(ewext.nav_plan, startX, startY, goalX, goalY, fuel, debug)
		if not ok then return nil, text end

		return readPlan(text)
	end
end

do -- MARK: Plans from the Host
	-- The game has terrain only near the camera, but the host's proxy keeps every chunk of the
	-- explored world. A plan that may leave the loaded area is asked of the host, which answers
	-- with the same text as nav_plan.

	-- Request ids count up for the whole session, so an answer for an earlier request is never
	-- taken for a new one.
	local lastId = 0

	-- The newest answer until it is taken: { id, plan }.
	local answer

	-- Binary proxy message 1: "<id>\n<plan text>"; see PathResult in noita_proxy/src/net.rs.
	net.net_handling.proxy[1] = function(_, value)
		local id, text = string.match(value, "^(%d+)\n(.*)$")
		if id == nil then return end

		answer = { id = tonumber(id), plan = readPlan(text) }
	end

	-- Ask the host for a plan; see nav.Plan for the arguments. Returns the id of the request.
	function nav.RequestPlan(startX, startY, goalX, goalY, fuel)
		lastId = lastId + 1
		net.proxy_send("path_request", string.format("%d %.1f %.1f %.1f %.1f %.3f",
			lastId, startX, startY, goalX, goalY, fuel))

		return lastId
	end

	-- The plan for request `id` if it has come, else nil. A plan is taken only once.
	function nav.TakePlan(id)
		if answer == nil or answer.id ~= id then return nil end

		local plan = answer.plan
		answer = nil

		return plan
	end
end

return nav
