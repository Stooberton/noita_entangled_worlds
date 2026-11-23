local mod = {}

local alive = {}

local hole_last = {}

local nxml = dofile_once("mods/quant.ew/files/lib/nxml.lua")

local mats = {}

local rpc = net.new_rpc_namespace()

local function send_mats()
    local content_materials = ModTextFileGetContent("data/materials.xml")
    local xml_orig = nxml.parse(content_materials)
    local inp = ""
    local i = 0
    local name = CellFactory_GetName(i)
    while name ~= "unknown" do
        mats[name] = i
        i = i + 1
        name = CellFactory_GetName(i)
    end
    local info = {}
    for element in xml_orig:each_child() do
        if element.name == "CellDataChild" or element.name == "CellData" then
            local hp = element.attr.hp or 100
            local dur = element.attr.durability or 0
            local cell_type = element.attr.cell_type or "liquid"
            local liquid_sand = element.attr.liquid_sand or 0
            local liquid_static = element.attr.liquid_static or 0
            if element.attr._parent ~= nil then
                local p = info[element.attr._parent]
                if p ~= nil then
                    dur = element.attr.durability or p[1]
                    hp = element.attr.hp or p[2]
                    cell_type = element.attr.cell_type or p[3]
                    liquid_sand = element.attr.liquid_sand or p[4]
                    liquid_static = element.attr.liquid_static or p[5]
                end
            end
            info[element.attr.name] = { dur, hp, cell_type, liquid_sand, liquid_static }
            inp = inp
                .. mats[element.attr.name]
                .. " "
                .. dur
                .. " "
                .. hp
                .. " "
                .. cell_type
                .. " "
                .. tostring(liquid_sand)
                .. " "
                .. tostring(liquid_static)
                .. " "
                .. tostring(element.attr.wang_color)
                .. " "
        end
    end
    net.proxy_send("material_list", string.sub(inp, 0, -2))
end

local first = true

-- The cell eater of an item that eats terrain as it moves, or nil. The checks tell the ones that do
-- from the ones that only stain or only eat some materials, or that are physics bodies; `checked`
-- says they were done a short while ago.
local function eater_component(item, checked)
    local ce = EntityGetFirstComponent(item, "CellEaterComponent")
    if ce == nil then
        return nil
    end
    if
        not checked
        and (
            ComponentGetValue2(ce, "only_stain")
            or ComponentGetValue2(ce, "limited_materials")
            or EntityGetFirstComponent(item, "PhysicsBodyComponent") ~= nil
        )
    then
        return nil
    end
    return ce
end

local function hole(item, checked)
    local ce = eater_component(item, checked)
    if ce == nil then
        return
    end
    local r = 0
    local x, y = EntityGetTransform(item)
    local n = ComponentGetValue2(ce, "radius")
    if hole_last[item] ~= nil then
        local lx, ly = hole_last[item][1], hole_last[item][2]
        if lx ~= x or y ~= ly then
            local dx = x - lx
            local dy = y - ly
            r = math.sqrt(dx * dx + dy * dy)
            local inp = math.floor(x)
                .. " "
                .. math.floor(lx)
                .. " "
                .. math.floor(y)
                .. " "
                .. math.floor(ly)
                .. " "
                .. n
                .. " "
                .. math.floor(ComponentGetValue2(ce, "eat_probability"))
            net.proxy_send("cut_through_world_line", inp)
        end
    else
        local inp = math.floor(x)
            .. " "
            .. math.floor(y)
            .. " "
            .. math.floor(n)
            .. " "
            .. math.floor(0)
            .. " "
            .. math.floor(ComponentGetValue2(ce, "eat_probability"))
        net.proxy_send("cut_through_world_circle", inp)
    end
    hole_last[item] = { x, y }
    return r
end

local CONFIG_REFRESH_FRAMES = 30

-- What an entity can cause when it ends: a terrain explosion, a conversion of solid material, a cell
-- eater. Read from its components.
local function read_config(ent, frame)
    local cfg = { frame = frame, explosive = false, expl = false, del = false, eater = false }
    local proj = EntityGetFirstComponentIncludingDisabled(ent, "ProjectileComponent")
    if
        proj ~= nil
        and (ComponentGetValue2(proj, "on_death_explode") or ComponentGetValue2(proj, "on_lifetime_out_explode"))
    then
        cfg.explosive = true
        local r = ComponentObjectGetValue2(proj, "config_explosion", "explosion_radius")
        if r > 4 then
            cfg.expl = {
                r,
                ComponentObjectGetValue2(proj, "config_explosion", "max_durability_to_destroy"),
                ComponentObjectGetValue2(proj, "config_explosion", "ray_energy"),
                ComponentObjectGetValue2(proj, "config_explosion", "hole_enabled"),
                ComponentObjectGetValue2(proj, "config_explosion", "hole_destroy_liquid"),
                ComponentObjectGetValue2(proj, "config_explosion", "create_cell_material"),
                ComponentObjectGetValue2(proj, "config_explosion", "create_cell_probability"),
            }
        end
    end
    local mat = EntityGetFirstComponent(ent, "MagicConvertMaterialComponent")
    if mat ~= nil and ComponentGetValue2(mat, "from_material_tag") == "[solid]" then
        cfg.del = { ComponentGetValue2(mat, "radius"), ComponentGetValue2(mat, "to_material") }
    end
    cfg.eater = eater_component(ent, false) ~= nil
    return cfg
end

-- Called every frame for the entities that are tracked and once for a new one. The configuration
-- (explosion radius and so on) hardly ever changes, so it is read again every 30 frames; only the
-- position, which the explosion is reported at, is read every frame.
local function update(ent)
    local frame = GameGetFrameNum()
    local entry = alive[ent]
    local cfg = entry ~= nil and entry.cfg or nil
    if cfg == nil or frame - cfg.frame >= CONFIG_REFRESH_FRAMES or frame < cfg.frame then
        cfg = read_config(ent, frame)
        if entry == nil and (cfg.expl or cfg.del or cfg.eater) then
            entry = {}
            alive[ent] = entry
        end
        if entry ~= nil then
            entry.cfg = cfg
        end
    end
    if entry == nil then
        return
    end
    if cfg.expl or cfg.del then
        local x, y = EntityGetTransform(ent)
        if cfg.expl then
            local e = entry.expl
            if e == nil then
                e = {}
                entry.expl = e
            end
            e[1], e[2] = x, y
            for i = 1, 7 do
                e[i + 2] = cfg.expl[i]
            end
        end
        if cfg.del then
            local d = entry.del
            if d == nil then
                d = {}
                entry.del = d
            end
            d[1], d[2], d[3], d[4] = x, y, cfg.del[1], cfg.del[2]
        end
    end
    if cfg.explosive and not cfg.expl then
        entry.expl = nil
    end
    if cfg.eater and hole(ent, true) ~= nil then
        entry.eater = true
    end
end

function rpc.check_mats(new_mats, ping)
    local is_true = false
    for a, b in pairs(mats) do
        if b ~= new_mats[a] then
            GamePrint("MATERIALS DIFFER BETWEEN YOU AND " .. ctx.rpc_player_data.name .. ", CHECK MOD ORDER")
            is_true = true
        end
    end
    if is_true and ping then
        rpc.check_mats(mats)
    end
end

local exists

local new_ents = {}

function mod.on_new_entity(arr)
    if ctx.is_host then
        for _, ent in ipairs(arr) do
            table.insert(new_ents, ent)
        end
    end
end

function mod.on_world_update()
    if first then
        send_mats()
        rpc.check_mats(mats, true)
        first = false
    end
    if not ctx.is_host then
        return
    end
    -- Everything is sent the frame it happens. This used to be capped per frame
    -- (summed explosion radii, cell eater travel) and the rest carried over, to
    -- spread the proxy's terrain work and the resulting world sync to peers.
    -- Peers now apply that terrain natively, so the spreading was just latency.
    for ent, data in pairs(alive) do
        if not EntityGetIsAlive(ent) then
            if data.expl ~= nil then
                local inp = math.floor(data.expl[1])
                    .. " "
                    .. math.floor(data.expl[2])
                    .. " "
                    .. math.floor(data.expl[3])
                    .. " "
                    .. math.floor(data.expl[4])
                    .. " "
                    .. math.floor(data.expl[5])
                    .. " "
                    .. tostring(data.expl[6])
                    .. " "
                    .. tostring(data.expl[7])
                    .. " "
                    .. (mats[data.expl[8] or "air"] or 0)
                    .. " "
                    .. math.floor(data.expl[9])
                net.proxy_send("cut_through_world_explosion", inp)
                exists = true
            end
            if data.del ~= nil then
                local inp = math.floor(data.del[1])
                    .. " "
                    .. math.floor(data.del[2])
                    .. " "
                    .. math.floor(data.del[3])
                    .. " "
                    .. math.floor(data.del[4])
                net.proxy_send("cut_through_world_circle", inp)
            end
            alive[ent] = nil
            hole_last[ent] = nil
        else
            update(ent)
        end
    end
    for _, ent in ipairs(new_ents) do
        update(ent)
    end
    new_ents = {}
    if exists then
        net.proxy_send("flush_exp", "")
        exists = nil
    end
end

return mod
