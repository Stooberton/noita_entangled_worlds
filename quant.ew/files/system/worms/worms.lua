local worms = {}

local function get_closest_alive(x, y)
    local min_dist
    local min_ent
    for _, player in pairs(ctx.players) do
        if not EntityHasTag(player.entity, "ew_notplayer") then
            local tx, ty = EntityGetTransform(player.entity)
            if tx ~= nil then
                local dx, dy = tx - x, ty - y
                local dist = dx * dx + dy * dy
                if min_dist == nil or dist < min_dist then
                    min_dist = dist
                    min_ent = player.entity
                end
            end
        end
    end
    return min_ent
end

-- Enemies that have none of the components below. An entity never gets one later, and almost every
-- enemy is like this, so each of them is looked at once, not three lookups every 10 frames.
local irrelevant = {}

function worms.on_world_update()
    local frame = GameGetFrameNum()
    if frame % 10 ~= 0 then
        return
    end
    if frame % 600 == 0 then
        for ent in pairs(irrelevant) do
            if not EntityGetIsAlive(ent) then
                irrelevant[ent] = nil
            end
        end
    end
    for _, ent in ipairs(EntityGetWithTag("enemy") or {}) do
        if irrelevant[ent] then
            goto continue
        end
        local dragon = EntityGetFirstComponentIncludingDisabled(ent, "BossDragonComponent")
        if dragon ~= nil then
            local x, y = EntityGetTransform(ent)
            local min_ent = get_closest_alive(x, y)
            if min_ent ~= nil then
                ComponentSetValue2(dragon, "mTargetEntityId", min_ent)
            end
        else
            local worm = EntityGetFirstComponentIncludingDisabled(ent, "WormAIComponent")
            if worm ~= nil and EntityHasTag(ComponentGetValue2(worm, "mTargetEntityId"), "ew_notplayer") then
                local x, y = EntityGetTransform(ent)
                local min_ent = get_closest_alive(x, y)
                if min_ent ~= nil then
                    ComponentSetValue2(worm, "mTargetEntityId", min_ent)
                end
            else
                local ghost = EntityGetFirstComponentIncludingDisabled(ent, "GhostComponent")
                if ghost ~= nil then
                    local x, y = EntityGetTransform(ent)
                    local min_ent = get_closest_alive(x, y)
                    if min_ent ~= nil then
                        ComponentSetValue2(ghost, "mTargetEntityId", min_ent)
                    end
                elseif worm == nil then
                    irrelevant[ent] = true
                end
            end
        end
        ::continue::
    end
end

return worms
