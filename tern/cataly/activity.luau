local scope = require("./scope")
local observation = require("./observation")
local proof = require("./proof")
local excerpt, word, state = observation.excerpt, observation.word, proof.state

local MAX_NODES = 32
local MAIN_READS, ROTATION_READS = 4, 2
local SURFACE = { nodes = 128, depth = 12, max_chars = 4800 }
local DOCK = { root = "dock", nodes = 48, depth = 8, max_chars = 1200 }
local NO_SUMMARY = "작업 요약 없음"
-- The board read only the start of a long chat: its latest part is unknown.
local GAP = "대화가 길어 최근 내용을 읽지 못함"

-- Tern gives each window its own VM. Retain only projected fields, never a TSP
-- tree or an unscoped agent record, and drop the cache when its scope changes.
local cache, cachedSession, serial = {}, nil, 0
local changedThrough, latestPane = 0, nil

local function clear()
    table.clear(cache)
    cachedSession, serial = nil, 0
    changedThrough, latestPane = 0, nil
end

-- The native content hint carries no pane id. Every observation made before
-- it must rotate once, even on an otherwise idle board. Pane-specific events
-- can instead request just that pane, with the latest getting a spare read.
local function changed(pane)
    if not pane then
        changedThrough = serial
    elseif cache[pane] then
        cache[pane].changed, latestPane = true, pane
    end
end

local function project(path)
    if type(path) == "string" and #path <= 4096 then return scope.root(path) end
end

local function agentRoot(pane, info)
    local node = {
        id = string.format("agent:%.0f", pane.pane), pane = pane.pane, kind = "agent",
        name = word(pane.program) or "에이전트", title = NO_SUMMARY, project = project(pane.cwd) or project(info and info.cwd),
        state = info and state(info.state) or (pane.busy and "working" or "unknown"),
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
    local tree = cx.session:surface(root.pane, SURFACE)
    -- A pane can be listed without a surface. This is a current observation,
    -- not unread work; never keep the old turn or poll just for its absence.
    if not tree then return { title = NO_SUMMARY, events = {}, tasks = {} }, false end
    local node = { events = {}, tasks = {}, turns = {} }
    local prior = cache[root.pane]
    local source = { detail = node, old = prior and prior.detail, serial = serial,
        live = root.state ~= "failed" and root.state ~= "exited" }
    local surface = type(tree.surface) == "table" and tree.surface
    if surface then
        if surface.role == "omp.session" then node.name = "OMP" end
        local id = surface.id
        if type(id) == "string" and id ~= "" then
            if #id <= 256 and not id:find("%c") then node.surface = id
            else node.partial = true end
        end
    end
    local refs, rows, origins
    local usedDock = false
    local function remember(ref, row, ownerPrompt)
        if type(ref) ~= "string" then return end
        if #ref > 256 or ref:find("[%c]") then node.partial = true; return end
        if not ref:find("%S") then return end
        if taskLimit == 0 or node.gap then node.partial = true; return end
        if not refs then refs, rows, origins = {}, {}, {} end
        ref = ref:gsub(">", ".")
        if not rows[ref] then refs[#refs + 1] = ref
        elseif row.k ~= "agent" then return end
        rows[ref], origins[ref] = row, ownerPrompt
    end
    if tree.more then node.partial = true end
    local tools, prompt, reply = observation.turn(tree.main, node, remember)
    -- Tree-level `more` counts whole omitted regions, not a missing turn.
    -- A dock can still carry a live dialog even when the main tail was cut.
    local liveDialog = source.live and node.surface and node.name == "OMP"
    local dock = tree.dock
    if not dock and tree.more and allowDock and node.surface and (liveDialog or (taskLimit > 0 and not node.gap)) then
        usedDock = true
        local extra = cx.session:surface(root.pane, DOCK)
        if extra and extra.surface and extra.surface.id == node.surface and extra.surface.role == surface.role then
            dock = extra.main
        end
    end
    local dialog = observation.chrome(dock, node, remember)
    if liveDialog then node.dialog = observation.chrome(tree.layer, node, remember) or dialog end
    if node.gap then
        -- Dock dialogs are independently observable; tray references cannot
        -- be attributed to a turn whose end we did not read.
        node.title = GAP
        return node, usedDock
    end
    node.title = (node.prompt and excerpt(node.prompt:match("^[^\r\n]+"), 160, node)) or NO_SUMMARY
    proof.main(source, tools, prompt, reply)
    if not refs then return node, usedDock end
    local prefix, emitted = string.format("task:%.0f:", root.pane), {}
    local function emit(ref)
        if emitted[ref] then return emitted[ref] end
        local parentRef = ref:match("^(.+)%.[^.]+$")
        local parent
        if not parentRef then parent = root.id
        elseif rows[parentRef] and #node.tasks < taskLimit then parent = emit(parentRef) end
        if #node.tasks == taskLimit then node.partial = true; return nil end
        local task = { id = prefix .. ref, parent = parent, pane = root.pane, kind = "task", events = {} }
        task.name = excerpt(ref, 48, task) or "하위 작업"
        local current = node.name == "OMP" and prompt and origins[ref] == prompt
        proof.task(current and source, task, rows[ref], node.dialog == "approval")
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
    local target = visible[latestPane]
    latestPane = nil
    if #entries == 0 then table.clear(cache); return false end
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
    local newWork
    for _, entry in ipairs(entries) do
        local pane, root = entry.pane, entry.root
        local old = cache[root.pane]
        if old and old.program == pane.program and old.cwd == pane.cwd and old.state == root.state
            and old.model == root.model and old.limit >= taskLimit then
            entry.detail, entry.stamp = old.detail, old.stamp
        else
            cache[root.pane] = nil
            if not newWork and root.state == "working" and root.pane ~= paneToPrioritize
                and root.pane ~= result.focused then newWork = entry end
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
        if budget > ROTATION_READS then choose(newWork) end
        if budget > ROTATION_READS then choose(target) end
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
    local pending = false
    for _, entry in ipairs(entries) do
        local root, detail = entry.root, entry.detail
        local cached = not entry.fresh
        if cached then root.partial = true end
        if not detail then
            root.unread, root.events = true, {}
        else
            if cached and (entry.stamp <= changedThrough or cache[root.pane].changed) then pending = true end
            local stale = cached and serial - entry.stamp >= rotation
            root.cached = cached or nil
            root.name, root.surface = detail.name or root.name, detail.surface
            root.title, root.prompt, root.reply = detail.title, detail.prompt, detail.reply
            root.events, root.tools, root.gap = detail.events, detail.tools, detail.gap
            root.partial = root.partial or detail.partial
            if not cached then root.turn, root.dialog = detail.turn, detail.dialog end
            root.trimmed, root.incomplete = detail.trimmed, detail.incomplete
            for _, task in ipairs(detail.tasks) do
                if #result.nodes == MAX_NODES then result.truncated = true; break end
                if cached then
                    task = table.clone(task)
                    task.cached, task.partial, task.stale, task.eventsOnly = true, true, stale or nil, nil
                    task.turn, task.proof = nil, nil
                end
                result.nodes[#result.nodes + 1] = task
                if task.partial then result.truncated = true end
            end
        end
        proof.summarize(root)
        if root.partial then result.truncated = true end
    end
    return pending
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
        name = name, title = run and "실행 중인 명령" or "마지막 명령", state = status, project = project(pane.cwd),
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
    local inTab, agents, entries, visible = here.tabbed, {}, {}, {}
    local listed, firstCommand
    for i, pane in ipairs(here.panes) do
        if pane.kind == "agent" then
            -- Tern reports even a shell running OMP as kind "agent". Avoid
            -- extracting every session's last messages for plain terminals.
            if not listed then
                listed = {}
                for _, info in ipairs(cx.agents:list()) do
                    if info.session == here.session or (type(info.session) ~= "number" and inTab[info.pane]) then
                        listed[info.pane] = info
                    end
                end
            end
            local info = listed[pane.pane]
            if not inTab[pane.pane] and not (pane.parked and info) then continue end
            -- Even agents beyond the node limit count for live attention.
            if info then agents[pane.pane] = info end
            if #entries == MAX_NODES then result.truncated = true; continue end
            local root = agentRoot(pane, info)
            local entry = { pane = pane, root = root }
            entries[#entries + 1], visible[pane.pane] = entry, entry
            result.nodes[#result.nodes + 1] = root
        elseif not firstCommand and pane.kind == "terminal" and inTab[pane.pane] and (pane.running or pane.last) then
            firstCommand = i
        end
    end
    here.pendingActivity = refreshAgents(cx, result, entries, visible, paneToPrioritize)
    if firstCommand then
        for i = firstCommand, #here.panes do
            local pane = here.panes[i]
            if pane.kind ~= "terminal" or not inTab[pane.pane] or not (pane.running or pane.last) then continue end
            if #result.nodes == MAX_NODES then result.truncated = true; break end
            result.nodes[#result.nodes + 1] = terminal(pane)
        end
    end
    -- Keep raw blocks on the handler-local view, never on the UI model.
    here.blocks = agents
    return result, here
end

return { snapshot = snapshot, clear = clear, changed = changed }
