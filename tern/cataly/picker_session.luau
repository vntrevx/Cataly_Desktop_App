-- The model and agents sheet over this window's chat: its OMP's own model
-- switcher, saved roles (`/model`) or `/agents`, projected by `picker` and
-- driven only by explicit user actions. Opening may start one empty OMP for
-- a draft; nothing else is started, typed or resent. Every event goes to the
-- surface of the pane the chat is bound to, after a fresh read matches what
-- the user saw.
local adapter = require("./picker")
local reservation = require("./reservation")
local chat = require("./chat")
local scope = require("./scope")

local KINDS = { switch = true, roles = true, agents = true }
local MAX_QUERY, MAX_ID, MAX_TOKENS = 120, 32, 256
-- Bounded reads after an event, never a standing poll of the whole list.
local STEPS = { 70, 180, 400, 800, 1500 }
local OPEN_STEPS = { 70, 180, 400, 800, 1500, 3000 }
local BOOT_MS, BUSY_MS, IDLE_READ_MS = 30000, 15000, 5000
-- A confirmation's cancel, a back and a close: each to a newly seen state.
local MAX_CLOSES = 4

local STARTING = "OMP를 준비하고 있어요."
local OPENING = "설정을 여는 중이에요."
local CLOSING = "설정을 닫는 중이에요."
local BOOT_TIMEOUT = "OMP가 준비되지 않았어요. 잠시 후 다시 시도해 주세요."
local NO_SWITCH = "이 OMP에서 모델 전환 메뉴를 찾지 못했어요."
local OPEN_FAILED = "설정을 열지 못했어요."
local OPEN_TIMEOUT = "설정 창이 아직 열리지 않았어요. 다시 시도하면 화면만 다시 확인해요."
local READ_FAILED = "설정 화면을 읽지 못했어요."
local CHANGED = "목록이 바뀌었어요. 다시 확인하고 선택해 주세요."
local CHANGED_CLOSE = "화면이 바뀌었어요. 확인한 뒤 다시 닫아 주세요."
local BUSY = "아직 불러오는 중이에요. 잠시 후 다시 선택해 주세요."
local SEND_FAILED = "요청을 보내지 못했어요. 다시 보내지 않았어요."
local INVALID = "지금은 선택할 수 없는 항목이에요."
local STILL_BUSY = "화면이 계속 바뀌고 있어요. 다시 시도를 눌러 확인해 주세요."
local CLOSE_STUCK = "설정을 닫지 못했어요. 다시 닫아 주세요."
local LEFT_OPEN = "OMP 설정 창이 원본 대화에 남아 있을 수 있어요. 원본 대화에서 확인해 주세요."
local TARGET_CHANGED = "대화 대상이 바뀌어 설정을 닫았어요."

-- One sheet per window VM. `stage`: boot (binding or waiting for an idle,
-- sendable OMP), opening (its open event sent), ready, inflight (an event
-- sent, resampling), closing or error. `opened` once an event reached the
-- pane.
local P, timer, publish = nil, nil, nil
local serial = 0

local function cancel()
    if timer then timer:cancel(); timer = nil end
end

-- `lineage` holds the tokens since the last rotation that was not a local
-- search, so a quick query typed over a reply still lands; `issued` every
-- token of this sheet, for close.
local function rotate(search)
    serial += 1
    local token = string.format("p%d_%06x", serial, math.random(0, 0xffffff))
    if not search then P.lineage = {} end
    P.count += 1
    if P.count > MAX_TOKENS then
        P.issued, P.count = table.clone(P.lineage), 1
    end
    P.lineage[token], P.issued[token], P.token = true, true, token
end

local function fail(message)
    cancel()
    P.stage, P.message, P.notice = "error", message, nil
    rotate()
end

-- Drops the sheet; never sends anything.
local function finish(cx, message)
    cancel()
    P = nil
    chat.release(cx)
    if message then chat.notice(message) end
end

local function inspect(cx)
    P.readAt = tern.now()
    local ok, snap, err = pcall(adapter.inspect, cx, P.pane, P.kind, P.base)
    if not ok then return nil, READ_FAILED end
    if snap == nil then
        if err == nil then return nil, nil end
        return nil, if type(err) == "string" then err else READ_FAILED
    end
    if type(snap) ~= "table" or type(snap.surface) ~= "string" or type(snap.identity) ~= "string"
        or (snap.mode ~= "inline" and snap.mode ~= "screen") then
        return nil, READ_FAILED
    end
    if P.defer or P.auto then
        local valid, allowed = pcall(reservation.inspect, snap, P)
        if not valid or not allowed then return nil, reservation.unsafe end
        snap.reserving = true
    end
    return snap, nil
end

-- The same session, local host and chat pane the sheet was opened for.
-- `here` is the board refresh's scope.view; without it Tern is read now.
local function inScope(cx, here, target)
    local current, host
    target = target or P
    if here then current, host = here.current, here.host else current, host = scope.current(cx) end
    if not current or current.id ~= target.session then return false end
    if not target.pane then return true end
    return chat.pane() == target.pane and scope.hosts(host, target.pane)
end

-- Projects `snap`; a token stands for one projection, so a changed one
-- rotates it and a click on the old one is consumed, not applied elsewhere.
local function project(snap, search)
    if P.snap and (snap.surface ~= P.snap.surface or snap.mode ~= P.snap.mode) then
        P.query, P.page = "", 1
    end
    local ok, view = pcall(adapter.view, snap, P.query, P.page)
    if not ok or type(view) ~= "table" then
        fail(READ_FAILED)
        return false
    end
    local page = if type(view.page) == "number" then view.page else 1
    local changed = not P.snap or snap.identity ~= P.snap.identity or P.query ~= P.view.query or page ~= P.view.page
    P.snap, P.view, P.seen, P.page = snap, view, true, page
    P.hint, P.busy = view.hint, view.busy == true or snap.busy == true
    P.busySince = if P.busy then P.busySince or tern.now() else nil
    if changed then rotate(search) end
    return true
end

local tick
local function arm(ms)
    cancel()
    timer = tern.timer(ms, function(cx)
        timer = nil
        if not P or not cx then return end
        tick(cx)
        if publish then publish(cx) end
    end)
end

local function resample(steps)
    P.steps, P.step = steps, 1
    arm(steps[1])
end

local function nextStep()
    P.step += 1
    local ms = P.steps[P.step]
    if not ms then return false end
    arm(ms)
    return true
end

-- The one event that opens `kind` on the ready base composer `info`: the
-- model chip's own status.model action, or `/model` and `/agents` into its
-- one sendable, empty editor.
local function opener(info, kind)
    if kind == "switch" then
        if not info.switch then return nil end
        return { sf = info.surface, ev = "action", id = info.switch, act = "status.model" }
    end
    return { sf = info.surface, ev = "send", id = info.editor, text = if kind == "roles" then "/model" else "/agents" }
end

local function waitBoot()
    if tern.now() - P.started > BOOT_MS then return fail(BOOT_TIMEOUT) end
    P.wait = math.min((P.wait or 35) * 2, 600)
    arm(P.wait)
end

-- Only the temporary switcher may open on a running turn. Pin that mode
-- before showing any controls; a change of state cannot promote a schedule
-- confirmation into an immediate apply.
local function boot(cx)
    local info, err, waiting = chat.openBase(cx, P)
    if not info then
        if waiting then return waitBoot() end
        return fail(err)
    end
    P.pane, P.base = info.pane, info.surface
    chat.lock(info.pane)
    if P.kind == "switch" then
        P.defer, P.model, P.effort, P.chip = info.working == true, info.model, info.effort, info.switch
        if P.defer and not info.model then return fail(reservation.unsafe) end
    end
    local event = opener(info, P.kind)
    if not event then return fail(NO_SWITCH) end
    if not pcall(cx.session.event, cx.session, info.pane, event) then return fail(OPEN_FAILED) end
    P.stage, P.message, P.opened = "opening", OPENING, true
    resample(OPEN_STEPS)
end

local function closeStep(cx, snap)
    local ok, event = pcall(adapter.close, snap)
    -- Nothing goes to a pane whose binding no longer holds: dropped here.
    if not ok or type(event) ~= "table" or not chat.guard(cx, snap.surface, P.defer) then return finish(cx, LEFT_OPEN) end
    P.closing = P.closing or { seen = {}, sent = 0 }
    P.closing.seen[snap.identity] = true
    P.closing.sent += 1
    P.stage, P.message, P.notice = "closing", CLOSING, nil
    rotate()
    if not pcall(cx.session.event, cx.session, P.pane, event) then
        -- Never repeated by itself: the user may close again.
        P.closing = nil
        if not project(snap) then return end
        P.stage, P.notice = "ready", CLOSE_STUCK
        return
    end
    resample(STEPS)
end

-- The same sheet timer bounds every post-confirmation read. Never expose
-- retry/close controls for an automatic step: even close may commit effort.
local function automatic(cx, event)
    if not event then return finish(cx) end
    if event == "read" then
        if nextStep() then return end
    elseif pcall(cx.session.event, cx.session, P.pane, event) then
        return resample(if P.stage == "opening" then OPEN_STEPS else STEPS)
    end
    reservation.stop()
    finish(cx)
end

tick = function(cx, here)
    if not inScope(cx, here) then
        if P.auto then reservation.stop() end
        return finish(cx, TARGET_CHANGED)
    end
    local stage = P.stage
    if stage == "boot" then return boot(cx) end
    local snap, err = inspect(cx)
    if P.auto then return automatic(cx, reservation.advance(cx, snap, err)) end
    if stage == "opening" then
        if snap then
            if not project(snap) then return end
            P.stage, P.message = "ready", nil
            if P.busy then resample(STEPS) end
        elseif not nextStep() then
            fail(err or OPEN_TIMEOUT)
        end
    elseif stage == "inflight" then
        if not snap and not err then return finish(cx) end
        if snap and snap.identity ~= P.sent then
            if not project(snap) then return end
            if not P.busy then P.stage = "ready"; cancel(); return end
        end
        if not nextStep() then
            if snap then
                P.stage = "ready"
                if P.busy then P.notice = STILL_BUSY end
            else
                fail(err)
            end
        end
    elseif stage == "closing" then
        local closing = P.closing
        if not snap and not err then
            if closing.sent > 0 or not nextStep() then finish(cx) end
            return
        end
        -- Backing out one level is a new state of this sheet: close it too.
        if snap and not snap.busy and not closing.seen[snap.identity] and closing.sent < MAX_CLOSES then
            return closeStep(cx, snap)
        end
        if not nextStep() then
            P.closing = nil
            if snap then
                if not project(snap) then return end
                P.stage, P.message, P.notice = "ready", nil, CLOSE_STUCK
            else
                fail(err)
            end
        end
    elseif stage == "ready" then
        if not snap and not err then return finish(cx) end
        if not snap then return fail(err) end
        if snap.identity ~= P.snap.identity or snap.busy ~= P.snap.busy then
            if not project(snap) then return end
        end
        -- Still loading: a few more bounded reads, then the user's retry.
        if P.busy then
            if tern.now() - P.busySince > BUSY_MS then
                P.notice = STILL_BUSY
            elseif not (P.steps and nextStep()) then
                arm(STEPS[#STEPS])
            end
        end
    end
end

local function open(cx, board, kind)
    if P or reservation.pending() or not KINDS[kind] or not board.localHost then return end
    reservation.clear()
    P = {
        kind = kind, session = board.session, draft = board.chat.draftKey, stage = "boot", message = STARTING, started = tern.now(),
        query = "", page = 1, lineage = {}, issued = {}, count = 0,
    }
    rotate()
    -- Inert from the first click: nothing typed reaches the agent meanwhile.
    chat.lock(nil)
    boot(cx)
end

local function close(cx)
    local stage = P.stage
    if stage == "closing" then return end
    if not P.opened then return finish(cx) end
    cancel()
    local snap, err = inspect(cx)
    if not snap and not err then
        if P.seen or stage ~= "opening" then return finish(cx) end
        -- The sheet asked for may still come up: close it once it does.
        P.stage, P.message, P.closing = "closing", CLOSING, { seen = {}, sent = 0 }
        rotate()
        return resample(STEPS)
    end
    if not snap then return finish(cx, LEFT_OPEN) end
    if P.snap and snap.identity ~= P.snap.identity then
        if not project(snap) then return end
        P.stage, P.message, P.notice = "ready", nil, CHANGED_CLOSE
        return
    end
    closeStep(cx, snap)
end

local function retry(cx)
    local stage = P.stage
    if stage ~= "error" and stage ~= "ready" then return end
    P.notice = nil
    if not P.opened then
        -- Nothing was sent: resume waiting; a started block is only adopted.
        P.stage, P.message, P.started, P.wait = "boot", STARTING, tern.now(), nil
        rotate()
        return boot(cx)
    end
    cancel()
    P.busySince = nil
    local snap, err = inspect(cx)
    if snap then
        if not project(snap) then return end
        P.stage, P.message = "ready", nil
        if P.busy then resample(STEPS) end
    elseif err then
        fail(err)
    elseif P.seen then
        finish(cx)
    else
        fail(OPEN_TIMEOUT)
    end
end

local function dispatch(cx, id, confirmed)
    if P.stage ~= "ready" or not P.snap then return end
    if P.busy then P.notice = BUSY; rotate(); return end
    if type(id) ~= "string" or id == "" or #id > MAX_ID then P.notice = INVALID; rotate(); return end
    local snap, err = inspect(cx)
    if not snap then
        if err then return fail(err) end
        return finish(cx)
    end
    if snap.identity ~= P.snap.identity then
        if not project(snap) then return end
        P.notice = CHANGED
        return
    end
    -- The projection the user acted on, never the newer read.
    local ok, event, why, expect = pcall(adapter.event, P.snap, P.view, id, confirmed)
    if not ok or type(event) ~= "table" then
        P.notice = if ok and type(why) == "string" then why else INVALID
        rotate()
        return
    end
    local held, denied, working, model, effort, chip = chat.guard(cx, snap.surface, P.defer)
    if not held then return fail(denied) end
    if P.defer then
        if not working or model ~= P.model or effort ~= P.effort or chip ~= P.chip then
            return fail("작업 상태나 모델이 바뀌었어요. 설정을 닫고 다시 선택해 주세요.")
        end
        if not snap.plan or not P.snap.plan then return fail(reservation.unsafe) end
        if event.ev == "activate" then
            if not confirmed or not expect.reservation or snap.plan.reason or event.item ~= snap.selected.id then
                return fail(reservation.unsafe)
            end
            P = reservation.begin(P, expect.reservation)
            return automatic(cx, adapter.close(snap))
        end
        if not reservation.choose(snap, event) then P.notice = reservation.unsafe; rotate(); return end
        if event.act == "level" then
            P.notice = nil
            if project(snap) then rotate() end
            return
        end
    end
    if type(expect) == "table" then
        -- One chip change of any label only after an explicitly confirmed,
        -- persistent roles apply; otherwise only the exact expected label.
        local label = if type(expect.model) == "string" then expect.model else nil
        local any = confirmed and P.kind == "roles" and expect.persistent == true
        if label or any then chat.expect(label, any) end
    end
    P.sent, P.notice = P.snap.identity, nil
    -- A failed call may still have reached OMP: never resent, only re-read.
    local sent = pcall(cx.session.event, cx.session, P.pane, event)
    if not sent then P.notice = SEND_FAILED end
    P.stage = "inflight"
    rotate()
    resample(STEPS)
end

-- Bounded at a codepoint boundary, without control characters.
local function query(value)
    if type(value) ~= "string" or utf8.len(value) == nil then return "" end
    value = string.gsub(string.gsub(value, "[%z\1-\31\127]", ""), "\194[\128-\159]", "")
    return scope.prefix(value, MAX_QUERY)
end

-- Returns true for a sheet event; the caller publishes afterwards.
local function handle(cx, board, key, ev, value)
    if ev == "picker-open" then
        if chat.owns(key) then open(cx, board, value) end
        return true
    end
    if type(ev) ~= "string" or string.sub(ev, 1, 7) ~= "picker-" then return false end
    if ev == "picker-unschedule" then reservation.cancel(key); return true end
    if not P or P.auto then return true end
    if not inScope(cx) then
        finish(cx, TARGET_CHANGED)
        return true
    end
    if ev == "picker-close" then
        if P.issued[key] then close(cx) end
    elseif ev == "picker-search" then
        local stage = P.stage
        if P.lineage[key] and P.snap and (stage == "ready" or stage == "inflight") then
            P.query, P.page = query(value), 1
            project(P.snap, true)
        end
    elseif key ~= P.token then
        -- A repeated click on a sheet that has moved on: consumed.
        return true
    elseif ev == "picker-retry" then
        retry(cx)
    elseif ev == "picker-page" then
        local page = tonumber(value)
        if P.stage == "ready" and P.snap and not P.busy and page and page >= 1 and page <= 100000
            and page == math.floor(page) then
            P.page, P.notice = page, nil
            project(P.snap)
        end
    elseif ev == "picker-pick" or ev == "picker-apply" then
        dispatch(cx, value, ev == "picker-apply")
    end
    return true
end

local function model()
    if not P or P.auto then return nil end
    local stage = P.stage
    local ready = (stage == "ready" or stage == "inflight") and P.view ~= nil
    local view = nil
    if ready then
        view = P.view
        view.busy = (P.busy or stage == "inflight") or nil
        view.hint = P.notice or P.hint
    end
    return {
        kind = P.kind, token = P.token, view = view, message = if ready then nil else P.message,
        phase = if ready then "ready" elseif stage == "error" then "error" else "loading",
    }
end

-- The pane and base surface whose projection the window keeps while OMP may
-- show its own settings screens instead.
local function held()
    if P and P.pane and P.opened then return P.pane, P.base end
    return nil
end

-- A board refresh re-reads a settled sheet at most every IDLE_READ_MS, not
-- on each poll of other agents; it never rotates a token unless what the
-- user sees changed. `here` is the refresh's scope.view, if it read one.
local function update(cx, here)
    if not P then
        local target = reservation.waiting()
        if not target then return end
        -- A live binding is mandatory before openBase: it must never take
        -- its other path of starting a new OMP for an unbound draft.
        if not inScope(cx, here, target) then return reservation.stop() end
        -- No editor reads or locks while OMP runs, stops, waits for input
        -- or drains a follow-up. A listed idle alone is never permission.
        -- Reuse this refresh's scoped observation only to defer a busy
        -- target. openBase still re-reads the binding and dock before acting.
        local agent = here and here.blocks and here.blocks[target.pane] or scope.agent(cx, target.pane)
        if agent and (agent.state == "working" or agent.state == "waiting_input") then return end
        local info, _, waiting = chat.openBase(cx, target)
        if waiting or not reservation.ready(info) then return end
        P = target
        chat.lock(P.pane)
        return automatic(cx, opener(info, P.kind))
    end
    if timer then return end
    if not inScope(cx, here) then return finish(cx, TARGET_CHANGED) end
    if P.stage == "ready" and tern.now() - (P.readAt or 0) >= IDLE_READ_MS then tick(cx, here) end
end

-- An ordinary sheet can resume, a confirmed reservation cannot.
local function hide()
    cancel()
    reservation.stop()
end

local function resume(cx, here)
    if not P then return end
    if P.auto then return finish(cx) end
    if not inScope(cx, here) then return finish(cx, TARGET_CHANGED) end
    local stage = P.stage
    if stage == "boot" then
        P.started, P.wait = tern.now(), nil
        arm(70)
    elseif stage == "opening" or stage == "inflight" or stage == "closing" then
        resample(STEPS)
    elseif stage == "ready" then
        tick(cx, here)
    end
end

local function bind(fn)
    publish = fn
end

local function active()
    return P ~= nil
end

return {
    handle = handle, model = model, held = held, update = update, hide = hide, resume = resume,
    bind = bind, active = active, reservation = reservation.view, pending = reservation.pending,
}
