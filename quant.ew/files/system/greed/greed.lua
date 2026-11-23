-- The curse effect is also on the puppets of a player who has it, and its script runs there too.
-- Every copy loaded a converter and asked every other peer for one, so each peer built about as many
-- converters as there are peers. Only the player's own copy does it now: the others get theirs from
-- the request.
util.prepend(
    "data/scripts/status_effects/effect_curse_radioactive.lua",
    'EntityLoad( "data/entities/misc/convert_radioactive_with_delay.xml", x,y )',
    'if not EntityHasTag( EntityGetRootEntity( entity_id ), "ew_client" ) then\n'
        .. 'CrossCall("ew_greed", x,y)\n'
        .. 'EntityLoad( "data/entities/misc/convert_radioactive_with_delay.xml", x,y )\n'
        .. "end"
)

local rpc = net.new_rpc_namespace()

function rpc.greed(x, y)
    EntityLoad("data/entities/misc/convert_radioactive_with_delay.xml", x, y)
end

util.add_cross_call("ew_greed", function(x, y)
    rpc.greed(x, y)
end)

return {}
