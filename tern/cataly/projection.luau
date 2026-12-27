-- Window-only. Keep the replica identities stable across tab reordering, but
-- never across a new conversation using the same pane and task names.
local activity = require('./activity')
local picker = require('./picker_session')

local function keepHeld(data, previous, board)
    local pane, surface = picker.held()
    if not pane then return end
    local agent
    for _, node in data.nodes do
        if node.kind == 'agent' and node.pane == pane then agent = node; break end
    end
    if not agent or agent.surface == surface then return end
    agent.surface, agent.proof, agent.dialog = surface, nil, nil
    local prev = previous[agent.id]
    if not prev or prev.surface ~= surface then return end
    agent.name, agent.title, agent.prompt, agent.reply = prev.name, prev.title, prev.prompt, prev.reply
    agent.events, agent.tools, agent.model = prev.events, prev.tools, agent.model or prev.model
    agent.gap = prev.gap
    if agent.gap then agent.partial = true end
    local nodes, placed = {}, false
    local function place()
        placed = true
        for _, node in board.nodes do
            if node.kind == 'task' and node.pane == pane then
                local held = table.clone(node)
                held.proof, held.dialog, held.cached = nil, nil, true
                nodes[#nodes + 1] = held
            end
        end
    end
    for _, node in data.nodes do
        if not placed and node.kind == 'terminal' then place() end
        if not (node.kind == 'task' and node.pane == pane) then nodes[#nodes + 1] = node end
    end
    if not placed then place() end
    data.nodes = nodes
end

local function collect(cx, priority, board)
    local ok, data, here = pcall(activity.snapshot, cx, priority)
    if not ok then
        return { nodes = {}, name = 'Tern', error = '작업 정보를 읽지 못했어요. 새로고침해 주세요.' }
    end
    local old, keys, owners, roots, rank = {}, {}, {}, {}, -1
    data.serial = if board then board.serial or 0 else 0
    if board and board.session == data.session then
        for _, node in board.nodes do old[node.id] = node end
        keepHeld(data, old, board)
    end
    for _, node in data.nodes do
        local prev = old[node.id]
        if node.kind == 'agent' then owners[node.pane] = node end
        -- One private path per pane also covers all its child tasks.
        if node.project then roots[node.pane], node.project = node.project, nil end
        local owner = owners[node.pane]
        node.source = owner and owner.surface
        if prev and prev.pane == node.pane and prev.kind == node.kind and prev.source == node.source then
            node.key = prev.key
        else
            data.serial += 1
            node.key = 'n' .. data.serial
        end
        keys[node.id] = node.key
        node.owner = if node.parent then keys[node.parent] else nil
        if node.unread then data.unread = true end
        local score = if node.stale then 0 elseif node.state == 'waiting' then 8
            elseif node.state == 'working' then (if node.kind == 'task' then 6 else 4)
            elseif node.kind == 'agent' then 2 else 0
        -- A retained surface can still say a child was running when its
        -- process ended. Keep that observation, but it cannot tick on its own.
        if node.state == 'working' and not node.stale
            and not (owner and (owner.state == 'exited' or owner.state == 'failed')) then
            data.working = true
        end
        if node.pane == data.focused then score += .25 end
        if board and board.focus == node.key then score += .5 end
        if score > rank then rank, data.focus = score, node.key end
    end
    data.checked = os.date('%H:%M:%S')
    here.owners = owners
    return data, here, roots
end

return {collect = collect}
