local rpc = net.new_rpc_namespace()

ModLuaFileAppend("data/scripts/items/gold_orb.lua", "mods/quant.ew/files/system/shiny_orb/append.lua")

ModLuaFileAppend("data/scripts/items/gold_orb_greed.lua", "mods/quant.ew/files/system/shiny_orb/append_greed.lua")

rpc.opts_everywhere()
function rpc.kicked_orb(gid, rx, ry, greed)
    local entity_id = ewext.find_by_gid(gid)
    if entity_id == nil then
        return
    end
    -- The orb script seeds from its own position and asks for the updated entity. Point both at
    -- the synced values for this call only: these are globals of the whole mod VM, and leaving
    -- them replaced would make every later SetRandomSeed(x, y) ignore its arguments.
    local old_set_random_seed = SetRandomSeed
    local old_get_updated_entity_id = GetUpdatedEntityID
    SetRandomSeed = function()
        old_set_random_seed(rx, ry)
    end
    GetUpdatedEntityID = function()
        return entity_id
    end
    local ok, err = pcall(function()
        if greed then
            dofile("data/scripts/items/gold_orb_greed.lua")
        else
            dofile("data/scripts/items/gold_orb.lua")
        end
        drop()
    end)
    SetRandomSeed = old_set_random_seed
    GetUpdatedEntityID = old_get_updated_entity_id
    if not ok then
        print("kicked_orb: " .. tostring(err))
    end
end

util.add_cross_call("ew_kicked_orb", function(entity, entity_who_kicked, greed)
    if entity_who_kicked ~= ctx.my_player.entity then
        return
    end
    local x, y = EntityGetTransform(entity)
    local gid
    for _, v in ipairs(EntityGetComponent(entity, "VariableStorageComponent") or {}) do
        if ComponentGetValue2(v, "name") == "ew_gid_lid" then
            gid = v
            break
        end
    end
    if gid ~= nil then
        rpc.kicked_orb(ComponentGetValue2(gid, "value_string"), x + entity, y - GameGetFrameNum(), greed)
    end
end)

return {}
