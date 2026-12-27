-- Window only. The result is evidence of a tool invocation, never a verdict
-- on the assistant's prose, the test count, the workspace or another agent.
local observation = require("./observation")
local excerpt, word = observation.excerpt, observation.word
local MAX_EVENTS = 6
local EMPTY = {}
local STATES = {
    working = "working", running = "working", run = "working",
    pending = "pending", queued = "pending",
    waiting = "waiting", waiting_input = "waiting", ask = "waiting", blocked = "waiting",
    idle = "idle", parked = "idle",
    done = "done", ok = "done", success = "done", failed = "failed", error = "failed", err = "failed",
    expired = "failed", exited = "exited", stopped = "exited", aborted = "exited", cancelled = "exited",
}
local function state(value)
    return STATES[value] or "unknown"
end

-- Match a single, complete command head. Don't parse shell, guess from intent,
-- trust tool output or accept flags such as --help, --collect-only or --no-run.
local TEST, CHECK, LINT = "테스트", "코드 검사", "린트"
local commands = {
    pytest = TEST, ["python -m pytest"] = TEST, ["python3 -m pytest"] = TEST,
    ["python -m unittest"] = TEST, ["python3 -m unittest"] = TEST, ["node --test"] = TEST,
    ["go test"] = TEST, ["cargo test"] = TEST, ["bun test"] = TEST, ["vitest run"] = TEST,
    ["npm test"] = TEST, ["npm run test"] = TEST, ["pnpm test"] = TEST, ["yarn test"] = TEST,
    ["cargo check"] = CHECK, ["go vet"] = CHECK, ["tsc --noEmit"] = CHECK, mypy = CHECK,
    ["npm run check"] = CHECK, ["bun run check"] = CHECK, ["pnpm check"] = CHECK,
    eslint = LINT, ["ruff check"] = LINT, ["cargo clippy"] = LINT, ["npm run lint"] = LINT,
    ["pnpm lint"] = LINT, ["bun run lint"] = LINT, ["yarn lint"] = LINT,
}
local function check(p)
    if p.name ~= "bash" or (p.role and p.role ~= "omp.tool.bash") then return nil end
    local raw = p.command
    if raw == nil and p.targetKind == "command" then raw = p.target end
    if type(raw) ~= "string" or #raw > 512 or raw:find("[^%w_./ %-]") then return nil end
    local head, kind = "", nil
    for token in raw:gmatch("[^ ]+") do
        if kind then
            if token == "..." or (token:sub(1, 1) == "-" and token ~= "-q" and token ~= "--quiet") then return nil end
        else
            if #head > 16 then return nil end
            head = if head == "" then token else head .. " " .. token
            kind = commands[head]
        end
    end
    return kind
end

-- Only a stock settled `done` can substantiate a successful command. OMP
-- omits exit on zero. A missing, pending, cancelled or clipped result cannot.
local function toolEvent(row, current, dialog)
    local p = row.p
    local event = { tool = p.name, target = "", state = state(p.status), check = check(p) }
    local exit = p.exit
    if type(exit) == "number" and exit % 1 == 0 and math.abs(exit) <= 2147483647 then event.exit = exit end
    local intact = not (row.more or p.partial or p.truncated or p.interrupted)
    if (event.exit and event.exit ~= 0) or p.expired or p.note == "timed out"
        or (event.state == "failed" and p.status ~= "error") then
        event.state = "failed"
    elseif intact and exit == nil and not p.note and p.approved == "denied" and event.state ~= "unknown" then
        event.state = "denied"
    elseif p.status == "error" then
        event.state = if current and p.approved == nil and observation.reportedDenial(row) then "reported" else "failed"
    elseif not intact or (exit ~= nil and not event.exit) or p.approved == "denied" then
        event.state = "unknown"
    elseif p.status == "ask" then
        event.state = if exit == nil and not p.note and p.approved == nil then "approval" else "unknown"
    elseif dialog and event.state == "working" and p.approved ~= "once"
        and p.approved ~= "session" and p.approved ~= "always" then
        -- OMP can queue multiple approvals. The visible title neither
        -- identifies the waiting call nor rules out waits for other tools.
        event.state = "unknown"
    elseif event.check and ((event.state == "done" and (p.status ~= "done" or p.note))
        or (event.state == "working" and p.status ~= "running")) then
        event.state = "unknown"
    end
    return event
end

-- Child activity lines are short presentation labels. They do not carry a
-- typed command; never classify their text or a live tool's intent as one.
local function tailEvent(row)
    local tool, where
    for _, child in ipairs(row.c or EMPTY) do
        local p = child.p or EMPTY
        if child.k ~= "text" then continue end
        if observation.private(child, p) then break end
        if tool == nil then tool = word(p.text) or ""
        else where = p.text; break end
    end
    if tool and tool ~= "" then return { tool = tool, state = state(row.p.state), target = "" }, where end
end

local FILE_TOOLS = { read = true, edit = true, write = true }
local function add(node, event, where, kind)
    if not event then return end
    if FILE_TOOLS[event.tool] and (kind == "path" or (kind == nil and type(where) == "string" and #where <= 560
        and where:match("^[%w_./-][%w_./:%-]*$") and (where:find("/", 1, true) or where:find(".", 2, true)))) then
        event.target = excerpt(where, 140, node) or ""
    end
    table.insert(node.events, 1, event)
end

-- A clipped title, reply or older tool history limits the turn summary,
-- not the evidence inside an intact tool row from this observation.
local function events(node, rows, current, dialog, active)
    local activeState = if dialog then "unknown" else "working"
    for i = #rows, 1, -1 do
        if #node.events == MAX_EVENTS then node.trimmed = true; break end
        local row = rows[i]
        local event, where, kind
        if row.k == "tool" then
            event, where, kind = toolEvent(row, current, dialog), row.p.target, row.p.targetKind or "text"
        else
            event, where = tailEvent(row)
            if event and dialog and event.state == "working" then event.state = "unknown" end
        end
        if active and event then
            if active ~= event.tool or (event.state ~= "working" and event.state ~= "approval" and event.state ~= activeState) then
                add(node, { tool = active, target = "", state = activeState })
            end
            active = nil
        end
        add(node, event, where, kind)
    end
    if active then add(node, { tool = active, target = "", state = activeState }) end
end

local labels = {
    failed = "검사 명령 실패", running = "검사 실행 중", passed = "검사 명령 성공",
    approval = "검사 승인 대기", denied = "검사 승인 거절", reported = "검사 거절 보고",
    none = "검사 근거 없음", unknown = "검사 결과 미확인",
}
local function status(node)
    if node.partial or node.trimmed or not node.turn
        or (node.tools and node.tools > #node.events) then return "unknown" end
    local result = "none"
    for _, event in ipairs(node.events) do
        if not event.check then continue end
        if event.state == "failed" then return "failed" end
        if event.state == "done" then
            if result == "none" then result = "passed" end
        else
            local value = if event.state == "working" then "running"
                elseif event.state == "approval" or event.state == "denied" or event.state == "reported" then event.state
                else "unknown"
            -- Do not describe concurrent checks with unlike states as one call.
            if result == "none" or result == "passed" then result = value
            elseif result ~= value then result = "unknown" end
        end
    end
    return result
end

local function summarize(node)
    if node.incomplete then node.partial, node.incomplete = true, nil end
    local value = status(node)
    node.proof = { status = value, label = labels[value] }
    if node.trimmed then
        node.eventsOnly = not node.partial or nil
        node.trimmed, node.partial = nil, true
    end
end

-- Keep bounded TSP identifiers only in the existing window cache. Expose an
-- opaque generation so even identical text on a new turn loses its review mark.
local function identify(source, node, prompt, reply)
    local detail, old = source.detail, source.old
    if not source.live or not detail.surface or not prompt or not node.prompt
        or #prompt.id > 256 or (reply and #reply.id > 256) then return end
    local key, answer = node.id or "main", reply and reply.id
    local prev = old and old.surface == detail.surface and old.turns[key]
    local same = prev and prev.prompt == prompt.id and prev.answer == answer
    node.turn = if same then prev.turn else source.serial
    detail.turns[key] = if same then prev else { turn = node.turn, prompt = prompt.id, answer = answer }
end

local function main(source, rows, prompt, reply)
    local node = source.detail
    if #rows > 0 then node.tools = #rows end
    if node.name == "OMP" then identify(source, node, prompt, reply) end
    events(node, rows, node.turn, node.dialog == "approval")
end

local function task(source, node, row, dialog)
    local p = row.p
    node.state = state(p.status)
    node.title = excerpt(p.task, 160, node)
    node.model = excerpt(p.model, 100, node)
    if type(p.stats) == "table" and type(p.stats.tools) == "number" then node.tools = p.stats.tools end
    local rows, prompt, reply = observation.turn(row, node)
    local hover = p.hovercard
    if not node.prompt and type(hover) == "table" and hover.p and hover.p.role == "omp.task.assignment" then
        node.prompt = observation.body(hover, 1200, node)
    end
    local active = node.state == "working" and type(p.tool) == "table" and word(p.tool.name)
    node.title = node.title or (node.prompt and excerpt(node.prompt, 160, node)) or "작업 요약 없음"
    if source and source.detail.incomplete then node.partial = true end
    if source and not source.detail.partial and not node.partial then identify(source, node, prompt, reply) end
    events(node, rows, source and source.live and source.detail.surface and node.prompt, dialog, active)
    summarize(node)
end

return { state = state, main = main, task = task, summarize = summarize }
