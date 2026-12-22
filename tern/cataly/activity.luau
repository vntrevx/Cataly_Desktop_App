local scope = require("./scope")

local MAX_NODES, MAX_EVENTS = 32, 6
local MAIN_READS, ROTATION_READS = 4, 2
local SURFACE = { nodes = 128, depth = 12, max_chars = 4800 }
local DOCK = { root = "dock", nodes = 48, depth = 8, max_chars = 1200 }
local EMPTY = {}
local NO_SUMMARY = "작업 요약 없음"
-- The board read only the start of a long chat: its latest part is unknown.
local GAP = "대화가 길어 최근 내용을 읽지 못함"

-- Tern gives each window its own VM. Retain only projected fields, never a TSP
-- tree or an unscoped agent record, and drop the cache when its scope changes.
local cache, cachedSession, serial = {}, nil, 0

local function clear()
    table.clear(cache)
    cachedSession, serial = nil, 0
end

local STATES = {
    working = "working", running = "working", run = "working",
    pending = "pending", queued = "pending",
    waiting = "waiting", waiting_input = "waiting", ask = "waiting", blocked = "waiting",
    idle = "idle", parked = "idle",
    done = "done", ok = "done", failed = "failed", error = "failed", err = "failed",
    expired = "failed", exited = "exited", stopped = "exited", aborted = "exited", cancelled = "exited",
}

local function state(value)
    return STATES[value] or "unknown"
end

-- Bound copies at a codepoint boundary, including styled TSP spans.
local function appendText(buf, value)
    if type(value) ~= "string" or value == "" then return end
    local after = utf8.offset(value, buf.left + 1)
    if after and after <= #value then
        value = value:sub(1, after - 1)
        buf.cut = true
    end
    buf.left -= utf8.len(value)
    if value ~= "" then buf[#buf + 1] = value end
end

local function append(buf, value)
    if type(value) ~= "table" then
        appendText(buf, value)
        return
    end
    local spans = type(value.spans) == "table" and value.spans or value
    for i = 1, math.min(#spans, 256) do
        local span = spans[i]
        appendText(buf, type(span) == "table" and span.t or span)
        if buf.cut then return end
    end
    if #spans > 256 then buf.cut = true end
end

local function finish(buf, node, singleLine)
    if buf.cut then node.partial = true end
    if #buf == 0 then return nil end
    local text = table.concat(buf):gsub("[%z\1-\8\11\12\14-\31\127]", "")
    if singleLine then text = text:gsub("%s+", " ") end
    text = text:match("^%s*(.-)%s*$")
    return text ~= "" and text or nil
end

local function excerpt(value, limit, node)
    local buf = { left = limit }
    append(buf, value)
    return finish(buf, node, true)
end

local function private(node, p)
    local role = type(p.role) == "string" and p.role or ""
    return p.hidden == true or node.k == "trace" or p.chatPart == "thought"
        or p.chatPart == "note" or p.chatPart == "notice" or p.chatPart == "welcome"
        or p.chatPart == "system" or role == "omp.system" or role == "system"
        or role:sub(1, 12) == "omp.thinking" or role:sub(1, 13) == "omp.user.tool"
        or role == "omp.user.time" or role:sub(1, 11) == "omp.notice."
end

local function part(p)
    if p.chatPart ~= nil then return p.chatPart end
    if p.role == "omp.user" then return "prompt" end
    if p.role == "omp.assistant" then return "reply" end
end

local function messageText(n, p)
    if n.k == "md" or n.k == "text" or n.k == "message" then return p.spans or p.text end
end

local function bodyHidden(n, p)
    return private(n, p) or n.k == "tool" or n.k == "agent"
        or p.role == "omp.agent.out" or (type(p.role) == "string" and p.role:sub(1, 9) == "omp.tool.")
end

-- Presence is measured before trimming: a whitespace reply replaces the
-- previous one, while an empty shell around tools or private text does not.
local function body(root, limit, node)
    local buf, present = { left = limit }, false
    local function visit(n)
        local p = n.p or EMPTY
        if bodyHidden(n, p) then return end
        if n.more then node.partial = true end
        local text = messageText(n, p)
        if text then
            if text ~= "" then present = true end
            if #buf > 0 then appendText(buf, "\n") end
            if not buf.cut then append(buf, text) end
        end
        for _, child in ipairs(n.c or EMPTY) do
            if buf.cut then break end
            visit(child)
        end
    end
    visit(root)
    return finish(buf, node, false), present
end

local function word(value)
    if type(value) == "string" and #value <= 80 and value:match("^[%w_][%w_.+-]*$") then
        return value
    end
end

-- Tool targets are often literal shell commands or search arguments. Retain
-- typed file paths, and only path-shaped metadata from the untyped task tail.
local FILE_TOOLS = { read = true, edit = true, write = true }
local function target(tool, value, kind, node)
    if not FILE_TOOLS[tool] then return "" end
    if kind == "path" then return excerpt(value, 140, node) or "" end
    if kind == nil and type(value) == "string" and #value <= 560 and value:match("^[%w_./-][%w_./:%-]*$")
        and (value:find("/", 1, true) or value:find(".", 2, true)) then
        return excerpt(value, 140, node) or ""
    end
    return ""
end

-- Task rows arrive oldest first; the main turn is read newest first. Never
-- project an older discarded target: clipping it would mark this turn partial.
local function event(node, tool, where, kind, status, newestFirst)
    local events = node.events
    if #events == MAX_EVENTS then
        node.trimmed = true
        if newestFirst then return end
        table.remove(events, 1)
    end
    table.insert(events, if newestFirst then 1 else #events + 1, {
        tool = tool, target = target(tool, where, kind, node), state = state(status),
    })
end

-- An assembled record whose events were trimmed is partial; `eventsOnly`
-- when that rolling window is its only gap.
local function markTrimmed(node, trimmed)
    if not trimmed then return end
    node.eventsOnly = not node.partial or nil
    node.partial = true
end

local function walk(root, owner, visit, inTool)
    if not root then return end
    local p = root.p or EMPTY
    if private(root, p) then return end
    if root.more then owner.partial = true end
    if visit(root, p, inTool) == false then return end
    for _, child in ipairs(root.c or EMPTY) do walk(child, owner, visit, inTool or root.k == "tool") end
end

-- Whether the read of `main` stopped before its end. A capped node keeps its
-- first children, so only a cap on the path of last children can hide a later
-- prompt, reply or tool of the agent itself. Nodes `readAgent` reads no further
-- for those (private ones, child agents, tools and prompts) end that path.
local function tailCut(n)
    while n do
        if n.more then return true end
        local c = n.c or EMPTY
        n = c[#c]
        if n then
            local p = n.p or EMPTY
            if private(n, p) or n.k == "agent" or n.k == "tool" or part(p) == "prompt" then return false end
        end
    end
    return false
end

local function taskNode(row, ref, parent, pane, prefix)
    local p = row.p
    local node = {
        id = prefix .. ref, parent = parent, pane = pane, kind = "task", state = state(p.status), events = {},
    }
    node.name = excerpt(ref, 48, node) or "하위 작업"
    node.title = excerpt(p.task, 160, node)
    node.model = excerpt(p.model, 100, node)
    if type(p.stats) == "table" and type(p.stats.tools) == "number" then node.tools = p.stats.tools end
    walk(row, node, function(n, q)
        if n ~= row and (n.k == "agent" or n.k == "tool" or q.role == "omp.agent.out") then return false end
        if q.role == "omp.task.assignment" then
            node.prompt = body(n, 1200, node)
            return false
        elseif part(q) == "reply" then
            node.reply = body(n, 3000, node) or node.reply
            return false
        elseif q.role == "omp.agent.ev" then
            local tool, where
            for _, child in ipairs(n.c or EMPTY) do
                local prop = child.p or EMPTY
                if child.k == "text" and not private(child, prop) then
                    if tool == nil then tool = word(prop.text) or ""
                    else where = prop.text; break end
                end
            end
            if tool and tool ~= "" then event(node, tool, where, nil, q.state) end
            return false
        end
    end)
    local hover = p.hovercard
    if not node.prompt and type(hover) == "table" and hover.p and hover.p.role == "omp.task.assignment" then
        node.prompt = body(hover, 1200, node)
    end
    local active = type(p.tool) == "table" and word(p.tool.name)
    local last = node.events[#node.events]
    if node.state == "working" and active and not (last and last.tool == active and last.state == "working") then
        event(node, active, p.tool.intent, nil, "working")
    end
    node.title = node.title or (node.prompt and excerpt(node.prompt, 160, node)) or NO_SUMMARY
    local trimmed = node.trimmed
    node.trimmed = nil
    markTrimmed(node, trimmed)
    return node
end

local function agentRoot(pane, info)
    local node = {
        id = string.format("agent:%.0f", pane.pane), pane = pane.pane, kind = "agent",
        name = word(pane.program) or "에이전트", title = NO_SUMMARY,
        state = info and state(info.state) or (pane.busy and "working" or "unknown"), events = {},
    }
    if type(pane.error) == "string" or (type(pane.exited) == "number" and pane.exited ~= 0) then
        node.state = "failed"
    elseif type(pane.exited) == "number" then
        node.state = "exited"
    end
    if info then node.model = excerpt(info.model, 100, node) end
    return node
end

local function readAgent(cx, root, taskLimit, allowDock)
    local node = { events = {}, tasks = {} }
    local tree = cx.session:surface(root.pane, SURFACE)
    local surface = tree and type(tree.surface) == "table" and tree.surface
    if surface then
        if surface.role == "omp.session" then node.name = "OMP" end
        local id = surface.id
        if type(id) == "string" and id ~= "" then
            if #id <= 256 and not id:find("%c") then node.surface = id
            else node.partial = true end
        end
    end
    local refs, rows, usedDock, cut = {}, {}, false, false
    local function remember(ref, row, replace)
        if type(ref) ~= "string" then return end
        if #ref > 256 or ref:find("[%c]") then node.partial = true; return end
        if not ref:find("%S") then return end
        ref = ref:gsub(">", ".")
        if not rows[ref] then refs[#refs + 1] = ref
        elseif not replace then return end
        rows[ref] = row
    end
    if tree then
        if tree.more then node.partial = true end
        -- Tern's flattened transcript loses child ownership and hidden flags.
        -- Keep only references into this bounded read, never in the cache.
        local prompt, turn = nil, {}
        walk(tree.main, node, function(n, p, inTool)
            if n.k == "agent" then
                remember(p.name, n, true)
                return false
            elseif inTool then
                return
            elseif n.k == "tool" and word(p.name) then
                turn[#turn + 1] = n
            elseif part(p) == "prompt" then
                prompt = n
                table.clear(turn)
                return false
            elseif n.k ~= "tool" and part(p) == "reply" then
                turn[#turn + 1] = n
            end
        end)
        -- The last prompt, reply and tools of a capped read may be stale, never
        -- shown as the latest. Child agents read there are kept: each is
        -- identified by its own row.
        cut = tailCut(tree.main)
        if cut then
            node.gap, node.partial = true, true
        else
            if prompt then node.prompt = body(prompt, 1200, node) end
            local found = false
            for i = #turn, 1, -1 do
                local n = turn[i]
                if n.k == "tool" then
                    local p = n.p
                    node.tools = (node.tools or 0) + 1
                    event(node, p.name, p.target, p.targetKind or "text", p.status, true)
                elseif not found then
                    node.reply, found = body(n, 3000, node)
                end
            end
        end
        local dock = tree.dock
        if not dock and tree.more and allowDock then
            usedDock = true
            local extra = cx.session:surface(root.pane, DOCK)
            dock = extra and extra.main
        end
        walk(dock, node, function(n, p)
            if p.role == "omp.tray" then
                for _, card in ipairs(n.c or EMPTY) do
                    local q = card.p or EMPTY
                    if not private(card, q) and q.role == "omp.tray.card" and q.item == "agent" then
                        remember(q.ref, card, false)
                    end
                end
                return false
            end
        end)
    end
    node.title = if cut then GAP
        else (node.prompt and excerpt(node.prompt:match("^[^\r\n]+"), 160, node)) or NO_SUMMARY
    local prefix, emitted = string.format("task:%.0f:", root.pane), {}
    local function emit(ref)
        if emitted[ref] then return emitted[ref] end
        local parentRef = ref:match("^(.+)%.[^.]+$")
        local parent
        if not parentRef then parent = root.id
        elseif rows[parentRef] and #node.tasks < taskLimit then parent = emit(parentRef) end
        if #node.tasks == taskLimit then node.partial = true; return nil end
        local task = taskNode(rows[ref], ref, parent, root.pane, prefix)
        emitted[ref] = task.id
        node.tasks[#node.tasks + 1] = task
        return task.id
    end
    for _, ref in ipairs(refs) do
        if not emit(ref) then break end
    end
    return node, usedDock
end

local function refreshAgents(cx, result, entries, visible, paneToPrioritize)
    for pane in pairs(cache) do
        if not visible[pane] then cache[pane] = nil end
    end
    local taskLimit, allowDock = MAX_NODES - #entries, true
    local function refresh(entry)
        local pane, root = entry.pane, entry.root
        local detail, usedDock = readAgent(cx, root, taskLimit, allowDock)
        if usedDock then allowDock = false end
        entry.fresh, entry.detail = true, detail
        cache[root.pane] = {
            detail = detail, stamp = serial, state = root.state, model = root.model,
            program = pane.program, cwd = pane.cwd, limit = taskLimit,
        }
    end
    for _, entry in ipairs(entries) do
        local pane, root = entry.pane, entry.root
        local old = cache[root.pane]
        if old and old.program == pane.program and old.cwd == pane.cwd and old.state == root.state
            and old.model == root.model and old.limit >= taskLimit then
            entry.detail, entry.stamp = old.detail, old.stamp
        else
            cache[root.pane] = nil
        end
    end
    local budget = MAIN_READS
    local function choose(entry)
        if entry and not entry.fresh then
            refresh(entry)
            budget -= 1
        end
    end
    choose(visible[paneToPrioritize])
    if #entries <= MAIN_READS then
        for _, entry in ipairs(entries) do choose(entry) end
    else
        choose(visible[result.focused])
        if budget > ROTATION_READS then
            for _, entry in ipairs(entries) do
                if not entry.fresh and not entry.detail and entry.root.state == "working" then
                    choose(entry)
                    break
                end
            end
        end
        -- Reserve at least two reads for oldest observations. Continuous work in
        -- the focused pane cannot starve agents in other tabs.
        for _ = 1, budget do
            local oldest
            for _, entry in ipairs(entries) do
                if not entry.fresh and (not oldest or (entry.stamp or 0) < (oldest.stamp or 0)) then
                    oldest = entry
                end
            end
            choose(oldest)
        end
    end
    -- An unchanged eligible set can be revisited in one full rotation even
    -- when a distinct focused pane and explicit target both take priority.
    local rotation = math.ceil(#entries / ROTATION_READS)
    for _, entry in ipairs(entries) do
        local root, detail = entry.root, entry.detail
        local cached = not entry.fresh
        if cached then root.partial = true end
        if not detail then
            root.unread = true
        else
            local stale = cached and serial - entry.stamp >= rotation
            root.cached = cached or nil
            root.name, root.surface = detail.name or root.name, detail.surface
            root.title, root.prompt, root.reply = detail.title, detail.prompt, detail.reply
            root.events, root.tools, root.gap = detail.events, detail.tools, detail.gap
            root.partial = root.partial or detail.partial
            markTrimmed(root, detail.trimmed)
            for _, task in ipairs(detail.tasks) do
                if #result.nodes == MAX_NODES then result.truncated = true; break end
                if cached then
                    task = table.clone(task)
                    task.cached, task.partial, task.stale, task.eventsOnly = true, true, stale or nil, nil
                end
                result.nodes[#result.nodes + 1] = task
            end
        end
    end
end

local function terminal(pane)
    local run, last = pane.running, pane.last
    local status = run and "working" or (last.status == 0 and "done" or "failed")
    local ms = run and run.ms or last and last.took_ms
    local name = word(pane.program) or "터미널"
    local detail = ms and string.format("%.1f초", ms / 1000) or ""
    if not run then
        local exit = string.format("종료 코드 %d", last.status)
        detail = detail ~= "" and (exit .. " · " .. detail) or exit
    end
    return {
        id = string.format("terminal:%.0f", pane.pane), pane = pane.pane, kind = "terminal",
        name = name, title = run and "실행 중인 명령" or "마지막 명령", state = status,
        events = { { tool = "명령", target = detail, state = status } },
    }
end

-- Returns the board model and, apart from it, the session view it was read
-- from (scope.view) for the same refresh.
local function snapshot(cx, paneToPrioritize)
    local here = scope.view(cx)
    local localHost = here.localHost
    local result = {
        session = here.session, name = localHost and here.current.name or "원격 세션", localHost = localHost,
        nodes = {}, truncated = false,
    }
    if not localHost or cachedSession ~= here.session then
        clear()
        if localHost then cachedSession = here.session end
    end
    if not localHost then return result, here end
    serial += 1
    result.focused, result.root = here.focused, here.root
    -- Only this computer's panes in the session's tabs or parked.
    local panes, inTab, agents, candidates = here.panes, here.tabbed, {}, {}
    for _, pane in ipairs(panes) do
        if pane.kind == "agent" or pane.kind == "terminal" then candidates[pane.pane] = true end
    end
    if next(candidates) then
        for _, info in ipairs(cx.agents:list()) do
            -- The list can recognize a shell that became an agent, but spans hosts and sessions.
            if candidates[info.pane] and (info.session == here.session
                or (type(info.session) ~= "number" and inTab[info.pane])) then
                agents[info.pane] = info
            end
        end
    end
    local entries, visible = {}, {}
    for _, pane in ipairs(panes) do
        local info = agents[pane.pane]
        if (pane.kind == "agent" or info) and (inTab[pane.pane] or (pane.parked and info)) then
            if #entries == MAX_NODES then result.truncated = true; break end
            local root = agentRoot(pane, info)
            local entry = { pane = pane, root = root }
            entries[#entries + 1], visible[pane.pane] = entry, entry
            result.nodes[#result.nodes + 1] = root
        end
    end
    refreshAgents(cx, result, entries, visible, paneToPrioritize)
    for _, pane in ipairs(panes) do
        if inTab[pane.pane] and pane.kind == "terminal" and not agents[pane.pane] and (pane.running or pane.last) then
            if #result.nodes == MAX_NODES then result.truncated = true; break end
            result.nodes[#result.nodes + 1] = terminal(pane)
        end
    end
    for _, node in ipairs(result.nodes) do
        if node.partial then result.truncated = true; break end
    end
    -- The same session-scoped agent blocks, by pane, for the window's own use;
    -- the window removes them before publishing the model.
    result.blocks = agents
    return result, here
end

return { snapshot = snapshot, clear = clear }
