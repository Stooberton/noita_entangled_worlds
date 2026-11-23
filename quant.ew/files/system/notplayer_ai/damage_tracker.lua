-- Runs on the notplayer as a LuaComponent script: records the damage types of each hit in the
-- ew_damage_tracker VariableStorageComponent, which the AI reads and clears every frame.
dofile_once("data/scripts/lib/utilities.lua")

-- Called by the engine; the name is fixed.
function damage_received(damage, desc, entity_who_caused, is_fatal)
	local entity  = GetUpdatedEntityID()
	local tracker = EntityGetFirstComponentIncludingDisabled(
		entity,
		"VariableStorageComponent",
		"ew_damage_tracker"
	)
	if tracker == nil then return end

	ComponentSetValue2(tracker, "value_int", GetDamageDetails().damage_types)
end
