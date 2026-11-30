-- Keeping away from projectiles that sit still (mines, black holes and the like) and from
-- teleporters.
local hazards = {}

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

	function hazards.Init(state)
		state.ignore   = {} -- set of projectiles and teleporters already looked at
		state.sampledX = {} -- projectile x and y sampled to see whether the projectile moves,
		state.sampledY = {} -- by projectile
		state.stayAway = {} -- points to keep away from: { x, y, entity, expiry frame }
	end

	-- Avoid projectiles that sit still and teleporters.
	function hazards.AvoidHazards(state)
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

return hazards
