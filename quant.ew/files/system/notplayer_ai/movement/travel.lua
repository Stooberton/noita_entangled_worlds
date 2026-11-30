-- Teleporting to keep up with the living players: to the holy mountain of the area they are in,
-- and out of the cursed edge where the world wraps.
local combat = dofile_once("mods/quant.ew/files/system/notplayer_ai/combat.lua")
local tether = dofile_once("mods/quant.ew/files/system/player_tether/player_tether.lua")

local travel = {}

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

	function travel.Travel()
		if GameGetFrameNum() % TRAVEL_INTERVAL ~= TRAVEL_FRAME then return end

		teleportToNextHm()
		teleportOutsideCursed()
	end
end

return travel
