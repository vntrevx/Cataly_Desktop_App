-- Per chat binding, not a second submission queue. Only views go to the
-- replica. An unresolved observation keeps enough information to reject a
-- duplicate, never to submit, retry or recover work by matching text alone.
local scope = require("./scope")
local input = require("./omp_input")
local queue = require("./queue")
local LIMIT, HISTORY, CHECK_MS = 8, 12, 8000
local EMPTY = {}
local DUPLICATE = "같은 내용의 지시가 대기 중이거나 전달 여부를 확인할 수 없어요. 원본 OMP에서 확인해 주세요."
local UNCERTAIN = "이전 지시의 전달 여부가 불확실해요. 다시 보내지 말고 원본 OMP에서 확인해 주세요."
local CHECKING = "이전 지시를 확인 중이에요. 잠시 기다려 주세요."

-- Record only bounded user anchors: assistant text may change on every
-- frame. The transcript API has no request id, so an equal old prompt alone
-- never counts; a missing anchor or two possible new matches is ambiguous.
local function users(window)
    local list = {}
    for i = math.max(1, #window - HISTORY + 1), #window do
        local m = window[i]
        if m.role == "user" then list[#list + 1] = if #m.text <= 8192 then input.trim(m.text) else false end
    end
    return list
end

local function matches(a, current, full)
    local prior = a.before
    if not prior then return nil end
    local overlap = math.min(#prior, #current)
    while overlap > 0 do
        local same = true
        for i = 1, overlap do
            if not current[i] or prior[#prior - overlap + i] ~= current[i] then same = false; break end
        end
        if same then break end
        overlap -= 1
    end
    if overlap == 0 and (#prior > 0 or full) then return nil end
    if overlap < #prior and not full then return nil end
    local count = 0
    for i = overlap + 1, #current do
        if current[i] == a.want then count += 1 end
    end
    if count > 1 or (count == 1 and full and table.find(prior, a.want)) then return nil end
    if a.view.kind == "prompt" and #current - overlap > 1 then return nil end
    return count
end

local function same(anchor, current)
    if not anchor or #current ~= #anchor then return false end
    for i, text in ipairs(current) do
        if not text or anchor[i] ~= text then return false end
    end
    return true
end

-- The displayed user tail pins a gesture, not permission to interrupt.
-- Retain its identity across updates to the assistant's streamed text.
local function remember(t, window)
    local current = users(window)
    if same(t.turn, current) then return false end
    local changed = t.turn ~= nil
    t.turn = if #current > 0 and not table.find(current, false) then current else nil
    if t.echoed and not same(t.echoed, current) then t.echoed = nil end
    return changed
end

local function sameTurn(t, window)
    return same(t.turn, users(window))
end

local function ownsTurn(t, window)
    return t.echoed ~= nil and same(t.echoed, users(window))
end

-- Never evict an unresolved attempt in order to make another one.
local function slot(t)
    if not t.records or #t.records < LIMIT then return 0 end
    for i, record in ipairs(t.records) do
        if not t.watch[record.id] then return i end
    end
    return nil
end

local function guard(t, dock)
    if t.barrier then return UNCERTAIN end
    if t.live then
        for _, a in t.watch do
            if a.view.state == "checking" or a.view.state == "restoring" then return CHECKING end
            if dock and a.view.state == "pending" then
                local item = queue.match(dock, a.want)
                if not item or item.id ~= a.pill or item.kind ~= a.kind or dock.editor ~= a.editor then return UNCERTAIN end
            end
        end
    end
    return nil
end

local function problem(t, text, c)
    local locked = guard(t, c)
    if locked then return locked end
    local want = input.trim(text)
    for _, a in t.watch or EMPTY do
        if a.want == want then return DUPLICATE end
    end
    if c then
        local item, ambiguous = queue.match(c, want)
        if item or ambiguous then return DUPLICATE end
    end
    if not slot(t) then return UNCERTAIN end
    return nil
end

local function begin(t, a, window)
    if not t.records then t.records, t.watch = {}, {} end
    local replace = slot(t)
    if replace > 0 then table.remove(t.records, replace) end
    a.want, a.before = input.trim(a.text), users(window)
    local excerpt = scope.prefix(a.want, 120):gsub("%s+", " "):gsub("\226\128[\168\169]", " ")
    if #a.want > 120 then excerpt ..= "…" end
    a.view = { id = a.id, text = excerpt, kind = a.kind, state = "checking" }
    t.records[#t.records + 1] = a.view
    t.watch[a.id] = a
    if a.kind == "prompt" then
        t.pending, t.prompt, t.sentAt, t.turn = a.text, a, a.at, nil
    else
        t.live = true
    end
    a.text = nil
end

local function finish(t, a, state)
    a.view.state, a.before = state, nil
    if state == "unknown" then
        if a.kind == "prompt" then t.unknown = true else t.barrier = true end
    else
        t.watch[a.id] = nil
    end
end

-- A normal Tern send may have a late echo after a timeout. Retiring it
-- on confirmed idle or losing the binding ends that observation forever.
local function pending(t, window)
    local a = t.prompt
    if not a or not a.before then return false end
    local current = users(window)
    local count = matches(a, current, #window >= HISTORY)
    if not count then finish(t, a, "unknown"); return false end
    if count == 0 then return false end
    finish(t, a, "observed")
    t.pending, t.prompt, t.sentAt, t.unknown, t.delivery = nil, nil, nil, nil, nil
    t.echoed = if t.state == "working" then current else nil
    return true
end

local function abandon(t)
    for _, a in t.watch or EMPTY do
        if a.before then finish(t, a, "unknown") end
    end
    t.pending, t.prompt, t.sentAt, t.live, t.dequeue, t.echoed = nil, nil, nil, nil, nil, nil
end

local function resolve(a, snapshot, count)
    local c, view = snapshot.dock, a.view
    if not count or not c or c.issue or c.editor ~= a.editor then return "unknown" end
    local item, ambiguous = queue.match(c, a.want)
    if ambiguous or (item and (item.kind ~= a.kind or (a.pill and a.pill ~= item.id))) then return "unknown" end
    local expired = snapshot.now - a.at >= CHECK_MS
    if expired and view.state ~= "pending" then return "unknown" end
    if view.state == "restoring" then
        if count > 0 then return "unknown" end
        if #c.items == 0 and c.text == (if a.kind == "after" then "=> " .. a.want else a.want) then
            return "restored"
        end
        if c.text ~= "" or #c.items > 1 then return "unknown" end
        return "restoring"
    end
    if count == 1 then return if item then "unknown" else "observed" end
    if item then
        a.pill = item.id
        return "pending"
    end
    if view.state == "pending" or snapshot.idle then return "unknown" end
    return "checking"
end

-- A fresh, single stock edit action is required both at projection and at
-- the gesture. Losing a queue row is not a receipt and does not restore it.
local function withdrawal(t, c, window)
    if not t.live or queue.issue(c, true) or #c.items ~= 1 or guard(t, c) then return nil end
    local item = c.items[1]
    if not item.edit then return nil end
    for _, a in t.watch do
        if a.view.state == "pending" and a.pill == item.id and a.editor == c.editor
            and item.kind == a.kind and item.text == a.want then
            if window and matches(a, users(window), #window >= HISTORY) ~= 0 then return nil end
            return a.id, item.edit
        end
    end
    return nil
end

local function observe(t, snapshot)
    local current = snapshot.window and users(snapshot.window)
    local changed = false
    t.live = nil
    for _, a in t.watch do
        if not a.before then continue end
        local count = current and matches(a, current, #snapshot.window >= HISTORY)
        local state = resolve(a, snapshot, count)
        if state == "pending" or state == "checking" or state == "restoring" then
            t.live, a.view.state = true, state
        else
            finish(t, a, state)
            if state == "observed" then changed, t.echoed = true, nil end
        end
    end
    if snapshot.release and current and not queue.issue(snapshot.dock, false) then t.barrier = nil end
    return changed
end

-- A thrown event has an uncertain outcome, but cannot erase evidence for
-- another instruction or grant/revoke ownership of the original turn.
local function failed(t, id)
    finish(t, t.watch[id], "unknown")
end

local function delivery(t)
    if t.barrier then return "unconfirmed" end
    if not t.live then return nil end
    if guard(t) then return "queued" end
    return nil, true
end

return {
    history = HISTORY, begin = begin, problem = problem, guard = guard, pending = pending, ownsTurn = ownsTurn,
    remember = remember, sameTurn = sameTurn,
    observe = observe, withdrawal = withdrawal, abandon = abandon, failed = failed, delivery = delivery,
}
