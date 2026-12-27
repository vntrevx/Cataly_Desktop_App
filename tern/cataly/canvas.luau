-- All geometry is ephemeral. A link is drawn only for an observed ownership
-- edge. Moving a sheet never changes execution order or what owns the task.
local W, H, DX, DY = 252, 122, 334, 154
local CX, CY = 1100, 750 -- centre of the CSS drawing surface
-- Logical boxes around that centre the stylesheet keeps in view at every
-- board size: the fitted extent (at most the fit box) while `.dense` scales
-- the plane, else the safe box. `slim`/`shallow` mark small fitted extents.
local VIEW_W, VIEW_H = 820, 496
local SAFE_W, SAFE_H = 460, 290
local SLIM_W, SHALLOW_H = 640, 190
local states = {
    working = { '진행 중', '--pulse' }, waiting = { '입력 대기', '--signal' },
    approval = { '승인 대기', '--amber' }, denied = { '승인 거절', '--quiet' }, reported = { '거절 보고', '--quiet' },
    pending = { '시작 대기', '--quiet' }, idle = { '대기 중', '--quiet' },
    done = { '완료', '--positive' }, failed = { '오류', '--signal' },
    unknown = { '확인 필요', '--amber' }, exited = { '종료', '--quiet' },
}
local function state(row)
    if row.stale then return '이전 관측', '--quiet' end
    if row.dialog == 'approval' or row.attention == '승인 대기' then return table.unpack(states.approval) end
    return table.unpack(states[row.state] or states.unknown)
end

local function activity(n)
    local e = n.events[#n.events]
    if e and (e.state == 'approval' or e.state == 'denied' or e.state == 'reported' or e.state == 'unknown') then
        if n.cached or n.stale or n.unread or not n.proof then return '최신 상태 미확인' end
        return e.tool .. '  ·  ' .. state(e)
    end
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
    -- A wide delegation fans out on both sides.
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
    -- One delegation shouldn't turn every independent chat into a single
    -- long column. Keep connected trees together and wrap the rest below.
    local singles = 0
    for _, root in roots do
        if #nodes > 3 and #children[root] == 0 then singles += 1
        else place(root, 0) end
    end
    local cols = math.min(singles, math.ceil(math.sqrt(#nodes)))
    local rows = if singles == 0 then 0 else math.ceil(singles / cols)
    local middle = (leaves + rows - 1) * DY/2
    for _, point in points do
        point.x -= deepest * DX/2
        point.y -= middle
    end
    if singles > 0 then
        local i = 0
        for _, key in roots do
            if not points[key] then
                points[key] = {
                    x = (i % cols - (cols-1)/2) * (W+24),
                    y = (leaves + math.floor(i/cols)) * DY - middle,
                }
                i += 1
            end
        end
    end
    return points
end

local function new()
    local camera = { x = 0, y = 0, zoom = 1 }
    local points, moved, rows = {}, {}, {}
    local drag, down, suppressClick
    -- Panning and zooming change only the outer transform. Keep one set of
    -- unscaled card and wire primitives until the board or its highlights change.
    local art, marked, over
    local function aim(key)
        local p = points[key]
        if p then
            camera.zoom = math.max(camera.zoom, .85)
            camera.x, camera.y = -p.x * camera.zoom, -p.y * camera.zoom
            camera.fitted = nil
        end
    end
    -- Keep the zoom and pan only as far as needed to show the whole card in
    -- the box in view; a card too small to read is aimed at instead.
    local function reveal(key)
        local p = points[key]
        if not p then return end
        if camera.zoom < .62 then aim(key); return end
        local box = camera.fitted
        local w = if box then box.w else SAFE_W
        local h = if box then box.h else SAFE_H
        local hx = math.max(0, (w - W*camera.zoom)/2)
        local hy = math.max(0, (h - H*camera.zoom)/2)
        local x, y = camera.x + p.x*camera.zoom, camera.y + p.y*camera.zoom
        camera.x -= x - math.clamp(x, -hx, hx)
        camera.y -= y - math.clamp(y, -hy, hy)
    end
    local function fit()
        local x0, y0, x1, y1 = math.huge, math.huge, -math.huge, -math.huge
        for _, p in points do
            x0, y0 = math.min(x0, p.x), math.min(y0, p.y)
            x1, y1 = math.max(x1, p.x), math.max(y1, p.y)
        end
        if x1 < x0 then return end
        local sx, sy = x1-x0+W+32, y1-y0+H+28
        camera.zoom = math.min(1, VIEW_W/sx, VIEW_H/sy)
        camera.x, camera.y = -(x1+x0)*camera.zoom/2, -(y1+y0)*camera.zoom/2
        local w, h = camera.zoom*sx, camera.zoom*sy
        camera.fitted = {w = w, h = h, class = ' dense' .. (if w <= SLIM_W then ' slim' else '')
            .. (if h <= SHALLOW_H then ' shallow' else '')}
    end
    -- `hold` keeps the camera where the user left it while a card is inspected.
    -- Without a fit, `anchor` (a key the user chose) keeps its place on screen
    -- across a re-layout; a card being dragged keeps its own point.
    local function sync(nodes, hold, anchor)
        local initial = #rows == 0
        local changed = #rows ~= #nodes
        if not changed then
            for i, row in nodes do
                if rows[i].key ~= row.key or rows[i].owner ~= row.owner then changed = true; break end
            end
        end
        rows, art = nodes, nil
        if changed then
            local before = anchor and points[anchor]
            local bx = before and before.x
            local by = before and before.y
            points = layout(nodes)
            for key, point in moved do
                if points[key] then points[key] = point else moved[key] = nil end
            end
            if drag and drag.target ~= camera then
                if points[drag.key] then points[drag.key] = drag.target end
            end
            if initial or not next(moved) and not drag and not camera.manual and not hold then
                fit()
            elseif before and points[anchor] and not drag then
                local p = points[anchor]
                camera.x += (bx - p.x)*camera.zoom
                camera.y += (by - p.y)*camera.zoom
            end
        end
    end
    local function position(key)
        local p = points[key]
        return CX + camera.x + p.x*camera.zoom, CY + camera.y + p.y*camera.zoom, camera.zoom
    end
    local function drawCards(selected, hovered)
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
        return items
    end
    local function drawing(selected, hovered)
        if not art or marked ~= selected or over ~= hovered then
            art, marked, over = drawCards(selected, hovered), selected, hovered
        end
        return { { 'transform', { camera.zoom, 0, 0, camera.zoom, CX+camera.x, CY+camera.y }, art } }
    end
    local function zoom(factor, x, y)
        local before = camera.zoom
        camera.zoom = math.clamp(before * factor, .065, 1.8)
        if camera.zoom == before then return false end
        local ratio = camera.zoom / before
        camera.x = x + (camera.x - x)*ratio
        camera.y = y + (camera.y - y)*ratio
        camera.manual = true
        return true
    end
    local function pointer(ev)
        if ev.ev == 'wheel' then
            if ev.primary then
                return ev.dy ~= 0 and zoom(if ev.dy > 0 then .87 else 1.15, ev.x-CX, ev.y-CY)
            end
            if ev.dx == 0 and ev.dy == 0 then return false end
            camera.x -= ev.dx
            camera.y -= ev.dy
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
                if drag.target ~= camera then art = nil end
                drag = nil
                return true
            end
            local dx, dy = ev.x - down.x, ev.y - down.y
            if dx*dx + dy*dy > 16 or suppressClick then
                suppressClick = true
                local scale = if drag.target == camera then 1 else camera.zoom
                drag.target.x, drag.target.y = drag.x + dx/scale, drag.y + dy/scale
                if drag.target ~= camera then moved[drag.key], art = drag.target, nil end
                camera.manual = true
            end
            if ev.ev == 'pointerup' then drag = nil end
            return suppressClick
        end
        return false
    end
    return {
        sync = sync, drawing = drawing, position = position, aim = aim, pointer = pointer, reveal = reveal,
        readable = function(key) if camera.zoom < .62 then aim(key) end end,
        -- Board classes while the camera came from a fit and has not been aimed
        -- since; panning and zooming by hand keep them so the fit scale never jumps.
        shape = function() return if camera.fitted then camera.fitted.class else '' end,
        accept = function(key) return not suppressClick and points[key] ~= nil end,
        zoom = function(factor) zoom(factor, 0, 0) end,
        percent = function() return tostring(math.round(100 * camera.zoom)) .. '%' end,
        fit = function() camera.manual = false; fit() end,
        reset = function() moved, art = {}, nil; points = layout(rows); camera.manual = false; fit() end,
    }
end
return { new = new, state = state, activity = activity }
