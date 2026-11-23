local rpc = net.new_rpc_namespace()

local module = {}

ModLuaFileAppend(
    "data/scripts/magic/fungal_shift.lua",
    "mods/quant.ew/files/system/fungal_shift/append/fungal_shift.lua"
)

local log_messages = {
    "$log_reality_mutation_00",
    "$log_reality_mutation_01",
    "$log_reality_mutation_02",
    "$log_reality_mutation_03",
    "$log_reality_mutation_04",
    "$log_reality_mutation_05",
}

-- The games convert the chunks they have loaded. The proxy's stored copies of the other chunks
-- still hold the old materials, and a chunk that nobody has loaded is read back from there, so
-- the host's proxy has to convert them too.
local function tell_proxy(conversions)
    if ctx.my_id ~= ctx.host_id or #conversions == 0 then
        return
    end
    local parts = {}
    for _, conv in ipairs(conversions) do
        table.insert(parts, tostring(conv[1]) .. " " .. tostring(conv[2]))
    end
    net.proxy_send("convert_materials", table.concat(parts, " "))
end

rpc.opts_reliable()
function rpc.fungal_shift(conversions, iter, from_material_name)
    tell_proxy(conversions)
    local entity = ctx.my_player.entity
    local x, y = EntityGetTransform(entity)

    GlobalsSetValue("fungal_shift_iteration", iter)
    for _, conv in ipairs(conversions) do
        ConvertMaterialEverywhere(conv[1], conv[2])
        GameCreateParticle(
            CellFactory_GetName(conv[1]),
            x - 10,
            y - 10,
            20,
            rand(-100, 100),
            rand(-100, -30),
            true,
            true
        )
        GameCreateParticle(
            CellFactory_GetName(conv[1]),
            x + 10,
            y - 10,
            20,
            rand(-100, 100),
            rand(-100, -30),
            true,
            true
        )
    end

    -- remove tripping effect
    EntityRemoveIngestionStatusEffect(entity, "TRIP")

    -- audio
    GameTriggerMusicFadeOutAndDequeueAll(5.0)
    GameTriggerMusicEvent("music/oneshot/tripping_balls_01", false, x, y)

    -- particle fx
    local eye = EntityLoad("data/entities/particles/treble_eye.xml", x, y - 10)
    if eye ~= 0 then
        EntityAddChild(entity, eye)
    end

    -- log
    local log_msg = ""
    if from_material_name ~= "" then
        log_msg = GameTextGet("$logdesc_reality_mutation", from_material_name)
        GamePrint(log_msg)
    end
    GamePrintImportant(random_from_array(log_messages), log_msg, "data/ui_gfx/decorations/3piece_fungal_shift.png")
    local frame = GameGetFrameNum()
    GlobalsSetValue("fungal_shift_last_frame", tostring(frame))

    -- add ui icon
    local add_icon = true
    local children = EntityGetAllChildren(entity)
    if children ~= nil then
        for _, it in ipairs(children) do
            if EntityGetName(it) == "fungal_shift_ui_icon" then
                add_icon = false
                break
            end
        end
    end

    if add_icon then
        local icon_entity = EntityCreateNew("fungal_shift_ui_icon")
        EntityAddComponent(icon_entity, "UIIconComponent", {
            name = "$status_reality_mutation",
            description = "$statusdesc_reality_mutation",
            icon_sprite_file = "data/ui_gfx/status_indicators/fungal_shift.png",
        })
        EntityAddChild(entity, icon_entity)
    end
end

local conversions = {}

util.add_cross_call("ew_fungal_shift_conversion", function(from_mat, to_mat)
    table.insert(conversions, { from_mat, to_mat })
end)

util.add_cross_call("ew_fungal_shift", function(iter, from_material_name)
    rpc.fungal_shift(conversions, iter, from_material_name)
    tell_proxy(conversions)
    conversions = {}
end)

local function get_changed_materials()
    local world = GameGetWorldStateEntity()
    local com = EntityGetFirstComponentIncludingDisabled(world, "WorldStateComponent")
    if com == nil then
        return nil
    end
    return ComponentGetValue2(com, "changed_materials")
end

-- Sent by the host to bring a peer up to date with the shifts that happened before it joined.
-- Reliable, so it can be applied at once. A shift that is on its way as a fungal_shift message at
-- the same time is converted twice at worst, and converting a material that is already gone does
-- nothing.
rpc.opts_reliable()
function rpc.give_fungals(changed_materials, iter)
    local mine = get_changed_materials() or {}
    local n = #mine
    if #changed_materials > n then
        for i = n + 1, #changed_materials, 2 do
            ConvertMaterialEverywhere(changed_materials[i], changed_materials[i + 1])
        end
    end
    -- Vanilla reads this to limit the number of shifts and to pick the table of each one, so a
    -- peer that joined later has to continue from the host's count.
    local my_iter = tonumber(GlobalsGetValue("fungal_shift_iteration", "0")) or 0
    if iter ~= nil and iter > my_iter then
        GlobalsSetValue("fungal_shift_iteration", tostring(iter))
    end
end

local last_sent_count = -1

local function send_fungals()
    local changed_materials = get_changed_materials()
    if changed_materials == nil then
        return
    end
    local mats = {}
    for _, mat in ipairs(changed_materials) do
        table.insert(mats, CellFactory_GetType(mat))
    end
    last_sent_count = #changed_materials
    rpc.give_fungals(mats, tonumber(GlobalsGetValue("fungal_shift_iteration", "0")) or 0)
end

-- Called when a peer has connected: it may have missed shifts.
function module.on_should_send_updates()
    if ctx.my_id == ctx.host_id then
        send_fungals()
    end
end

function module.on_world_update()
    if ctx.my_id ~= ctx.host_id then
        return
    end
    local frame = GameGetFrameNum()
    -- Once a second: send again if the host's shifts changed, which also passes on shifts that
    -- another peer made.
    if frame % 60 == 34 then
        local changed_materials = get_changed_materials()
        if changed_materials ~= nil and #changed_materials ~= last_sent_count then
            send_fungals()
        end
    end
    -- A peer that was not ready for the message sent when it connected gets it from here, later.
    if frame % 1800 == 34 then
        send_fungals()
    end
end

return module
