-- All geometry is ephemeral. A link is drawn only for an observed ownership
-- edge. Moving a sheet never changes execution order or what owns the task.
local W, H, DX, DY = 252, 122, 334, 154
local CX, CY = 1100, 750 -- centre of the CSS drawing surface
local states = {
    working = { '진행 중', '--pulse' }, waiting = { '입력 대기', '--signal' },
    pending = { '시작 대기', '--quiet' }, idle = { '대기 중', '--quiet' },
    done = { '완료', '--positive' }, failed = { '오류', '--signal' },
    unknown = { '확인 필요', '--amber' }, exited = { '종료', '--quiet' },
}
local function state(row)
    if row.stale then return '이전 관측', '--quiet' end
    return table.unpack(states[row.state] or states.unknown)
end

local function activity(n)
    local e = n.events[#n.events]
    if e then return e.tool .. (if e.target ~= '' then '  ' .. e.target else '  ·  ' .. state(e)) end
    if n.reply then return n.reply:match('^[^\r\n]+') end
    return n.model or (if n.kind == 'task' then '도구 기록 없음' else '원본에서 확인')
end

local function tile(items, p, node, selected, hovered)
    local x, y = p.x - W/2, p.y - H/2
    table.insert(items, { 'rect', x, y+4, W, H, radius = 17, fill = '--shade' })
    table.insert(items, { 'rect', x, y, W, H, radius = 17, fill = '--tile',
        stroke = if selected then '--pulse' elseif hovered then '--quiet' else '--edge',
        width = if selected then 1.7 else 1, hit = node.key })
    for i, step in node.events do
        local _, color = state(step)
        table.insert(items, { 'rect', x+16+(i-1)*20, y+104, 16, 3, radius = 2, fill = color })
    end
end

local function layout(nodes)
    local children, roots, points = {}, {}, {}
    for _, row in nodes do
        children[row.key] = {}
        table.insert(children[row.owner] or roots, row.key)
    end
    -- Independent work has no edges; wrap it instead of shrinking a single
    -- column to a handful of pixels. A wide delegation fans out on both sides.
    if #roots == #nodes and #nodes > 3 then
        local cols = math.ceil(math.sqrt(#nodes))
        local rows = math.ceil(#nodes / cols)
        for i, key in roots do
            points[key] = {
                x = ((i-1) % cols - (cols-1)/2) * (W+24),
                y = (math.floor((i-1)/cols) - (rows-1)/2) * DY,
            }
        end
        return points
    end
    if #roots == 1 and #nodes > 5 and #children[roots[1]] == #nodes - 1 then
        points[roots[1]] = { x = 0, y = 0 }
        local height = math.ceil((#nodes-1)/2)
        for i, key in children[roots[1]] do
            points[key] = {
                x = if i <= height then DX else -DX,
                y = ((i-1) % height - (height-1)/2) * DY,
            }
        end
        return points
    end
    local leaves, deepest = 0, 0
    local function place(key, depth)
        local start = leaves
        for _, child in children[key] do place(child, depth + 1) end
        if leaves == start then leaves += 1 end
        deepest = math.max(depth, deepest)
        points[key] = { x = depth * DX, y = (start + leaves - 1) * DY / 2 }
    end
    for _, root in roots do place(root, 0) end
    for _, point in points do
        point.x -= deepest * DX/2
        point.y -= (leaves - 1) * DY/2
    end
    return points
end

local function new()
    local camera = { x = 0, y = 0, zoom = 1 }
    local points, moved, rows = {}, {}, {}
    local drag, down, suppressClick
    local function aim(key)
        local p = points[key]
        if p then
            camera.zoom = math.max(camera.zoom, .85)
            camera.x, camera.y = -p.x * camera.zoom, -p.y * camera.zoom
        end
    end
    local function fit()
        local x0, y0, x1, y1 = math.huge, math.huge, -math.huge, -math.huge
        for _, p in points do
            x0, y0 = math.min(x0, p.x), math.min(y0, p.y)
            x1, y1 = math.max(x1, p.x), math.max(y1, p.y)
        end
        if x1 < x0 then return end
        camera.zoom = math.min(1, 820/(x1-x0+W+32), 496/(y1-y0+H+28))
        camera.x, camera.y = -(x1+x0)*camera.zoom/2, -(y1+y0)*camera.zoom/2
    end
    local function sync(nodes)
        local initial = #rows == 0
        local changed = #rows ~= #nodes
        if not changed then
            for i, row in nodes do
                if rows[i].key ~= row.key or rows[i].owner ~= row.owner then changed = true; break end
            end
        end
        rows = nodes
        if changed then
            points = layout(nodes)
            for key, point in moved do
                if points[key] then points[key] = point else moved[key] = nil end
            end
            if initial or not next(moved) and not drag and not camera.manual then fit() end
        end
    end
    local function position(key)
        local p = points[key]
        return CX + camera.x + p.x*camera.zoom, CY + camera.y + p.y*camera.zoom, camera.zoom
    end
    local function drawing(selected, hovered)
        local items = {}
        for _, row in rows do
            local a, b = points[row.owner], points[row.key]
            if a then
                local side = if b.x >= a.x then 1 else -1
                local from, to = a.x+side*W/2, b.x-side*W/2
                local d = side * math.max(32, math.abs(to-from)/2)
                local _, color = state(row)
                -- Only path strings use the replica's fixed-point units.
                local path = string.format('M%.0f %.0fC%.0f %.0f %.0f %.0f %.0f %.0f',
                    from*100, a.y*100, (from+d)*100, a.y*100, (to-d)*100, b.y*100, to*100, b.y*100)
                local lit = row.key == selected or row.key == hovered
                table.insert(items, { 'path', path, stroke = if lit then color else '--wire', width = if lit then 2.4 else 1.7 })
                for _, port in { {from, a.y}, {to, b.y} } do
                    table.insert(items, { 'rect', port[1]-4, port[2]-4, 8, 8, radius = 4, fill = color })
                end
            end
        end
        for _, row in rows do tile(items, points[row.key], row, selected == row.key, hovered == row.key) end
        return { { 'transform', { camera.zoom, 0, 0, camera.zoom, CX+camera.x, CY+camera.y }, items } }
    end
    local function zoom(factor, x, y)
        local before = camera.zoom
        camera.zoom = math.clamp(camera.zoom * factor, .065, 1.8)
        local ratio = camera.zoom / before
        camera.x = x + (camera.x - x)*ratio
        camera.y = y + (camera.y - y)*ratio
        camera.manual = true
    end
    local function pointer(ev)
        if ev.ev == 'wheel' then
            if ev.dx == 0 and ev.dy == 0 then return false end
            if ev.primary then zoom(if ev.dy > 0 then .87 else 1.15, ev.x-CX, ev.y-CY)
            else camera.x -= ev.dx; camera.y -= ev.dy end
            camera.manual = true
            return true
        elseif ev.ev == 'pointerdown' and ev.button == 'primary' then
            local target = points[ev.value] or camera
            drag = { id = ev.pointerId, target = target, key = ev.value, x = target.x, y = target.y }
            down = { x = ev.x, y = ev.y }
            suppressClick = false
        elseif drag and ev.pointerId == drag.id then
            if ev.ev == 'pointercancel' then
                drag.target.x, drag.target.y = drag.x, drag.y
                drag = nil
                return true
            end
            local dx, dy = ev.x - down.x, ev.y - down.y
            if dx*dx + dy*dy > 16 or suppressClick then
                suppressClick = true
                local scale = if drag.target == camera then 1 else camera.zoom
                drag.target.x, drag.target.y = drag.x + dx/scale, drag.y + dy/scale
                if drag.target ~= camera then moved[drag.key] = drag.target end
                camera.manual = true
            end
            if ev.ev == 'pointerup' then drag = nil end
            return suppressClick
        end
        return false
    end
    return {
        sync = sync, drawing = drawing, position = position, aim = aim, pointer = pointer,
        readable = function(key) if camera.zoom < .62 then aim(key) end end,
        accept = function(key) return not suppressClick and points[key] ~= nil end,
        zoom = function(factor) zoom(factor, 0, 0) end,
        percent = function() return tostring(math.round(100 * camera.zoom)) .. '%' end,
        fit = function() camera.manual = false; fit() end,
        reset = function() moved = {}; points = layout(rows); camera.manual = false; fit() end,
    }
end
return { new = new, state = state, activity = activity }
