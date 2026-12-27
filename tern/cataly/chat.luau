-- Native composer over the installed OMP agent blocks of this window's local
-- session. The stock pane owns all work. Read its bounded history on entry,
-- for outstanding receipts and on turn end. Stream the rest from the agent
-- list. Only an explicit send or interruption writes; never replay a prompt.

local scope = require("./scope")
local input = require("./omp_input")
local queue = require("./queue")
local instructions = require("./instructions")

-- The only program started and the only agent command a follow-up may reach.
local COMMAND = "omp"
local MAX_PROMPT = input.maxPrompt
local MAX_REPLY = 3000
local MAX_HELD = 8
-- The first read shows HISTORY messages; each explicit `older` adds as many,
-- up to MAX_HISTORY. Streamed replies share the same hard cap.
local HISTORY, MAX_HISTORY, STREAM = instructions.history, 48, 4
-- Past this without an echo, a queued prompt's delivery is unknown.
local QUEUE_MS = 120000
local PROBE = { depth = 1, nodes = 1, max_chars = 64 }
local LIVE_DOCK = { root = "dock", nodes = 320, depth = 20, max_chars = 1024 }

local NO_ROOT = "작업 폴더를 확인할 수 없어요. 폴더가 열린 창을 선택한 뒤 새 대화를 시작해 주세요."
local ROOT_CHANGED = "작업 폴더가 바뀌었어요. 새 대화를 다시 시작해 주세요."
local STALE = "대화 대상이 바뀌었어요. 다시 확인하고 보내 주세요."
local BAD_TEXT = "비어 있지 않은 4 KiB 이내의 일반 텍스트만 보낼 수 있어요."
local HELD = "보낸 요청이 아직 확인되지 않았어요."
local NOT_READY = "에이전트가 입력을 기다릴 때만 보낼 수 있어요."
local LOST = "원래 대화를 확인할 수 없어 연결을 끊었어요. 대화를 다시 선택해 주세요."
local SELECT_FAILED = "선택한 대화를 확인할 수 없어요. 설치된 OMP 에이전트 대화만 이어갈 수 있어요."
local START_FAILED = "OMP 대화를 시작하지 못했어요. 보내지 않았어요."
local ASK_FAILED = "요청을 전달하지 못했어요. 보내지 않았어요."
local NO_HISTORY = "대화 내용을 확인할 수 없어 보내지 않았어요."
local UNDELIVERED = "요청이 아직 전달되지 않았어요. Tern이 보관 중이며 다시 보내지 않아요."
local UNKNOWN = "요청의 전달 여부를 확인할 수 없어요. 다시 보내지 말고 상단 터미널 버튼을 눌러 Tern의 원래 탭에서 확인하세요."
local NO_STOP = "이 대화에서 보낸 요청이 진행 중일 때만 중지할 수 있어요."
local STOP_FAILED = "중지 요청을 보내지 못했어요."
local LOCKED = "모델 설정 창을 닫은 뒤 이용할 수 있어요."
local NOT_IDLE = "에이전트가 입력을 기다릴 때만 열 수 있어요."
local NOT_OMP = "Tern의 기본 에이전트가 OMP여야 사용할 수 있어요."
local REPLACES = "새 에이전트가 현재 셸을 대체할 수 있어 열지 않았어요. Tern 설정에서 분할이나 새 탭으로 바꿔 주세요."
local WORKPLANE = "Workplane에서는 열 수 없어요. 일반 탭을 선택해 주세요."
local LAUNCH_FAILED = "OMP를 시작하지 못했어요. 다시 시작하지 않았어요."
local LAUNCH_UNKNOWN = "OMP가 시작됐는지 확인할 수 없어요. 새로 시작하지 않았어요. 잠시 후 다시 시도해 주세요."
local LAUNCH_MISMATCH = "새로 열린 블록을 확인할 수 없어 연결하지 않았어요. 탭을 확인해 주세요."
local NOT_SENDABLE = "OMP 입력창이 아직 준비되지 않았어요."
local REPLACED = "원래 대화가 다른 대화로 바뀌었어요. 새 대상에는 보내지 않았어요."
local NO_READ = "원래 대화의 기록을 읽지 못했어요. 연결을 다시 확인해 주세요."
local NOT_WORKING = "응답 중인 원래 대화를 확인할 수 없어 지시를 보내지 않았어요."
local NOT_PLAIN = "작업 중에는 일반 메시지만 보낼 수 있어요. 명령은 원본 OMP에서 확인해 주세요."
local NO_WITHDRAW = "같은 대기 지시를 확인할 수 없어 회수하지 않았어요. 원본 OMP에서 확인해 주세요."
local MODEL_CHANGED = "모델이 예상과 다르게 바뀌어 연결을 끊었어요. 대화를 다시 선택해 주세요."
local PREPARED_FULL = "아직 보내지 않은 빈 OMP 대화가 이미 3개 있어요. 이전 대화를 선택해 이어 쓰거나 쓰지 않는 탭을 닫은 뒤 다시 시도해 주세요."
local NO_OLDER = "이전 대화를 불러올 수 없어요. 대화를 다시 선택해 주세요."
-- Live empty blocks this window started for settings and nothing was sent to.
local MAX_PREPARED = 3
-- A launch whose block is not found yet is adopted, never repeated, within this.
local LAUNCH_HOLD_MS, ADOPT_MS = 60000, 3000
-- After a settings screen, OMP may report no model for a moment.
local MODEL_GRACE_MS = 3000
local EMPTY = {}

-- One chat per window VM. `target` is nil for a new conversation; `held`
-- keeps conversations switched away from, by pane, until rebound or reset.
-- `locked` while the model sheet is open: no send, stop or switch. `hold` is
-- the pane whose OMP may show its own settings screens meanwhile. `launch`
-- is an agent block started for the sheet but not bound yet, for `draft`:
-- the conversation shown, renumbered by every new draft or selection.
-- `newPane` is the focused pane a new draft started from; `keys` maps a new
-- draft's session, pane and folder, or a thread's pane, surface and folder,
-- to its opaque draft key. `first` is the id of the first message shown,
-- `limit` how many recent messages are read and `more` whether older exist.
local S = {
    serial = 0, token = nil, accepted = nil, rejected = nil, consumed = {}, session = nil, root = nil,
    target = nil, held = {}, visible = false, messages = {}, partial = false, error = nil,
    locked = false, hold = nil, launch = nil, draft = 0, prepared = {}, orphan = nil,
    newPane = nil, keys = {}, keySerial = 0, first = 1, limit = HISTORY, more = false,
}

-- AgentBlock leaves unknown optional fields as tern.json.null, which is truthy.
local function str(value)
    return if type(value) == "string" then value else nil
end

local function newToken()
    S.serial += 1
    return string.format("c%d_%06x", S.serial, math.random(0, 0xffffff))
end

local function clearView()
    S.token, S.messages, S.partial = newToken(), {}, false
    S.first, S.limit, S.more = 1, HISTORY, false
end

local function reset(session, root, pane)
    S.session, S.root, S.newPane, S.target, S.held = session, root, pane, nil, {}
    S.locked, S.hold, S.launch, S.prepared, S.orphan = false, nil, nil, {}, nil
    clearView()
end

-- A model change the sheet allowed (`expect`: the exact label; `allowOne`:
-- one change after a confirmed, persistent roles apply), open until `grace`.
local function settleModel(t)
    t.expect, t.allowOne, t.grace = nil, nil, nil
end

-- Opaque, stable draft keys: the same new draft for the same session, pane
-- and folder; one per thread pane, surface and folder.
local function keyFor(combo, prefix)
    local key = S.keys[combo]
    if not key then
        S.keySerial += 1
        key = prefix .. S.keySerial
        S.keys[combo] = key
    end
    return key
end

local function newCombo()
    return string.format("n\0%s\0%s\0%s", tostring(S.session), tostring(S.newPane), S.root or "")
end

-- A target bound from the new draft takes its key along; the next new
-- draft for the same pane and folder starts with a key of its own.
local function takeNewKey()
    local combo = newCombo()
    local key = keyFor(combo, "d")
    S.keys[combo] = nil
    return key
end

-- A thread started or prepared from a new draft keeps that draft's key for
-- life. Once its surface is bound, the key is also recorded under the
-- thread's session, pane, surface and folder, so a later selection of the
-- same thread finds it, but never over another thread's key. Other threads
-- get their own key under that identity.
local function draftKey(t)
    if not t then return keyFor(newCombo(), "d") end
    local combo = if t.surface and t.cwd and t.session
        then string.format("t\0%s\0%s\0%s\0%s", tostring(t.session), tostring(t.pane), t.surface, t.cwd)
        else nil
    if t.inherit then
        if combo and not t.lost and S.keys[combo] == nil then S.keys[combo] = t.inherit end
        return t.inherit
    end
    return combo and keyFor(combo, "t")
end

-- Keep the current conversation for an explicit return to the same pane.
local function stash()
    local t = S.target
    S.target = nil
    if not t then return end
    settleModel(t)
    t.lastSeen, t.replied = nil, nil
    if not t.pane or (t.lost and not t.surface) then return end
    S.serial += 1
    t.stashed = S.serial
    S.held[t.pane] = t
    local count, oldest = 0, nil
    for _, other in S.held do
        count += 1
        if not oldest or other.stashed < oldest.stashed then oldest = other end
    end
    if count > MAX_HELD then S.held[oldest.pane] = nil end
end

-- Plain text bounded at a codepoint boundary, without control characters.
local function clip(text, limit)
    local cut = #text > limit
    text = scope.prefix(text, limit)
    text = string.gsub(string.gsub(text, "[%z\1-\8\11-\31\127]", ""), "\194[\128-\159]", "")
    return text, cut
end


local function outgoing(text)
    if type(text) ~= "string" or #text > MAX_PROMPT or not string.find(text, "%S")
        or utf8.len(text) == nil or input.hasControl(text) then
        return nil
    end
    return text
end

local function same(a, b)
    return a.role == b.role and a.text == b.text
end

-- A model change is tolerated only as the label a controlled switch expects,
-- or while the model sheet holds the pane (OMP's settings screens report none).
local function modelOk(t, model)
    if t.grace and tern.now() >= t.grace then settleModel(t) end
    if not t.model or model == t.model then return true end
    local held = S.hold ~= nil and S.hold == t.pane
    if model ~= nil and (held or t.grace) and ((t.expect and model == t.expect) or t.allowOne) then
        t.model = model
        settleModel(t)
        return true
    end
    if model == nil and t.grace then return true end
    return held
end

-- The pane's omp.session surface id and mode.
local function surfaceId(cx, pane)
    local ok, tree = pcall(cx.session.surface, cx.session, pane, PROBE)
    local surface = ok and type(tree) == "table" and tree.surface
    if type(surface) == "table" and surface.role == "omp.session" and str(surface.id) and surface.id ~= "" then
        return surface.id, surface.mode
    end
end

local function idle(block)
    return block and block.state == "idle" and not str(block.delivery_error)
end

local function editable(cx, pane, id)
    local c = queue.base(cx, pane, id)
    local issue = queue.issue(c, false)
    if issue then return nil, issue end
    return c
end

-- Last messages, oldest first, as raw role/text pairs, and how many entries
-- the transcript gave; nil when unreadable.
local function read(cx, pane, last)
    local ok, list = pcall(cx.agents.transcript, cx.agents, pane, { last = last })
    if not ok or type(list) ~= "table" then return nil, 0 end
    -- Each transcript is a fresh Tern snapshot. Compact it in place without
    -- retaining tool arguments or output in the pending prompt's `before`.
    local kept, total = 0, #list
    for i = math.max(1, total - last + 1), total do
        local m = list[i]
        if type(m) == "table" and (m.role == "user" or m.role == "assistant") and str(m.text) then
            local role, text = m.role, m.text
            table.clear(m)
            m.role, m.text = role, text
            kept += 1
            list[kept] = m
        end
    end
    for i = kept + 1, total do list[i] = nil end
    return list, total
end

-- A message as shown: bounded plain text, `cut` when clipped; nil if empty.
local function shown(role, text)
    local body, cut = clip(text, if role == "user" then MAX_PROMPT else MAX_REPLY)
    if body == "" then return nil end
    return { role = role, text = body, cut = cut or nil }
end

-- Every message keeps one id while shown: ids run consecutively from
-- S.first. Dropping the oldest advances S.first.
local function push(role, text)
    local m = shown(role, text)
    if not m then return end
    if m.cut then S.partial = true end
    m.id = S.first + #S.messages
    S.messages[#S.messages + 1] = m
    if #S.messages > math.min(S.limit + STREAM, MAX_HISTORY) then
        table.remove(S.messages, 1)
        S.first += 1
        S.partial = true
    end
end

-- The id of `list[1]` keeping each message still shown at its old id: the
-- offset with the longest consistent overlap wins. No overlap: fresh ids.
local function align(old, list)
    local best, at = 0, nil
    for d = 1 - #list, #old - 1 do
        local overlap = 0
        for i = math.max(1, 1 - d), math.min(#list, #old - d) do
            if not same(list[i], old[i + d]) then overlap = 0; break end
            overlap += 1
        end
        if overlap > best then best, at = overlap, d end
    end
    return S.first + (at or #old)
end

local function tailIsReply()
    local tail = S.messages[#S.messages]
    return tail ~= nil and tail.role == "assistant"
end

-- Local tab, exact command, directory and model. The temporary setup page
-- belongs to the agent but must never count as its conversation surface.
local function boundAgent(cx, t)
    local pane = scope.member(cx, t.session, t.pane)
    if not pane or pane.kind ~= "agent" or (t.cwd and str(pane.cwd) ~= t.cwd) then return nil end
    local block = scope.agent(cx, t.pane)
    if not block or block.command ~= COMMAND or not str(block.cwd)
        or (t.cwd and block.cwd ~= t.cwd)
        or not modelOk(t, str(block.model))
        or (type(block.session) == "number" and block.session ~= t.session) then
        return nil
    end
    return block
end

local function fresh(cx, t, surface)
    local block = boundAgent(cx, t)
    if not block then return nil end
    local id, mode = surfaceId(cx, t.pane)
    local want = surface or t.surface
    if not id or (want and id ~= want) then return nil end
    return block, id, mode
end

-- Both the startup animation and interactive onboarding use omp.app.setup.
-- Only a visible scene needs the user's attention. Do not send wizard keys.
local SETUP = { depth = 6, nodes = 24, max_chars = 16 }
local function setup(cx)
    local t = S.target
    if not t or t.lost or not t.prepared or t.surface or t.pending then return end
    local ok, tree = pcall(cx.session.surface, cx.session, t.pane, SETUP)
    local sf = ok and type(tree) == "table" and tree.surface
    if type(sf) ~= "table" or sf.mode ~= "screen" or sf.role ~= "omp.app.setup" or not str(sf.id) then return end
    local scene = false
    queue.walk(tree.main, function(_, p)
        if p.role == "omp.setup.scene" then scene = true end
    end)
    if not scene or not boundAgent(cx, t) then return end
    t.setup = sf.id
    return { session = t.session, pane = t.pane, surface = sf.id }
end

local function lose(t, kind)
    t.lost, t.lossKind = true, kind or "missing"
    t.directEditor, t.dequeue, t.edit, t.stopping = nil, nil, nil, nil
    settleModel(t)
    instructions.abandon(t)
end

-- Binds a prepared block's surface once it idles inline, free and sendable.
local function confirm(cx, t)
    local block, id, mode = fresh(cx, t)
    local c = idle(block) and mode == "inline" and editable(cx, t.pane, id)
    if c then t.surface, t.effort = id, c.effort or t.effort end
end

local function display(t, block, window, total)
    local full = total >= S.limit
    local list, partial = {}, full
    for _, m in window do
        local item = shown(m.role, m.text)
        if item then
            list[#list + 1] = item
            if item.cut then partial = true end
        end
    end
    local first = align(S.messages, list)
    for i, item in list do item.id = first + i - 1 end
    S.messages, S.first, S.partial = list, first, partial
    S.more = full and S.limit < MAX_HISTORY
    if block then t.lastSeen = str(block.last_message) end
    -- Only a running turn's trailing reply is the one the list streams.
    t.replied = t.state == "working" and tailIsReply() or nil
end

-- A hidden inbox recheck still needs the original transcript for receipts
-- and ownership, but not a clipped copy for display.
local function reload(cx, t, block, window, total)
    if not window then window, total = read(cx, t.pane, S.limit) end
    t.unread = not window or nil
    if not window then
        if S.visible then S.partial = true end
        return nil
    end
    if S.visible then display(t, block, window, total) end
    if t.pending and not t.delivery and not t.failed then instructions.pending(t, window) end
    -- A new user turn invalidates a preview, even on the same pane. A
    -- passive voice sheet is exclusive and has no live gesture to revoke.
    if not t.pending and instructions.remember(t, window) and not S.capture then S.token = newToken() end
    return window
end

-- A finished or lost turn no longer belongs to this chat's stop button.
local function endTurn(t)
    t.sawWorking, t.echoed, t.replied, t.stopping = nil, nil, nil, nil
end

-- Tern reports `working` while it holds a prompt. An unknown prompt still
-- unmatched after a successful read of a freshly idle, unchanged binding
-- without a delivery error is retired, never counted as delivered or resent;
-- UNKNOWN is shown once. `block` is the binding the caller just checked with
-- `fresh`, else it is checked here. Returns whether it re-read the chat and,
-- when that read succeeded, the window read.
local function retire(cx, t, block)
    block = block or fresh(cx, t)
    if not idle(block) then return false end
    t.state, t.delivery = "idle", nil
    local window = reload(cx, t, block)
    if window and t.pending then
        instructions.abandon(t)
        t.unknown = nil
        endTurn(t)
        S.error = UNKNOWN
    end
    return true, window
end

local function observe(t, block, node)
    t.state, t.delivery = block.state, str(block.delivery_error)
    t.failed = node and node.state == "failed" or nil
end

-- An unresolved send, shown or held: queued until its echo, unconfirmed
-- once its delivery is unknown. Never an approval, never resent.
local function deliveryOf(t, n, now)
    if not t or t.lost then return nil end
    if t.surface and n.surface and n.surface ~= t.surface then return nil end
    if not t.pending then return instructions.delivery(t) end
    if t.delivery or t.unknown or n.state == "exited" or now - t.sentAt > QUEUE_MS then return "unconfirmed" end
    return "queued"
end

-- The board's agent node for `pane`; nil when it lists none.
local function agentNode(board, pane)
    for _, n in board.nodes do
        if n.kind == "agent" and n.pane == pane then return n end
    end
    return nil
end

local function mark(board)
    local now, t = tern.now(), S.target
    for _, n in board.nodes do
        if n.kind == "agent" then
            local target = if t and t.pane == n.pane then t else S.held[n.pane]
            n.delivery, n.deliveryPending = deliveryOf(target, n, now)
        end
    end
end

-- Reuse a read the caller already made. While the exact verified pills are
-- still present there's no need to sample the transcript on every tick.
-- The picker owns the layer while locked, not the queue underneath it.
local function reconcile(cx, t, b, dock, window)
    if not t.live and not t.barrier then return end
    if not window and dock and not dock.issue and not instructions.guard(t, dock) then return end
    local total
    if not window then window, total = read(cx, t.pane, S.limit) end
    t.unread = not window or nil
    local changed = instructions.observe(t, {
        dock = dock, window = window, now = tern.now(), idle = idle(b),
        release = t.barrier and idle(b) and not S.locked,
    })
    if window and total and (changed or not instructions.sameTurn(t, window)) then reload(cx, t, b, window, total) end
end

local function sameCall(t, call)
    return t and t.surface and t.session == call.session and t.pane == call.pane and t.surface == call.surface
end

-- Only observe a live handoff on its own visible binding. Never keep a
-- dock snapshot for a later write; the editor and action ids are guards.
local function sample(cx, t, b, window, call)
    t.directEditor, t.directSwitch, t.dockIssue, t.dequeue, t.edit, t.covered = nil, nil, nil, nil, nil, nil
    if not t.surface or t.pending or t.lost then return end
    local working = b.state == "working"
    if not working and not t.live and not t.barrier then return end
    if t.failed or b.state == "exited" or t.delivery then
        if t.live then instructions.abandon(t) end
        if t.delivery then t.dockIssue = UNKNOWN end
        return
    end
    if b.state == "waiting_input" or (t.barrier and not t.live and not idle(b)) then return end
    -- The visible Live card already owns this dock. No composer rights
    -- underneath it; pending steering still needs its own reconciliation.
    if working and call and sameCall(t, call) and not t.live and not t.barrier then
        t.covered = true
        return
    end
    local c = queue.base(cx, t.pane, t.surface)
    if c and c.covered then
        t.covered = true
        if not c.request then t.dockIssue = queue.issue(c, working) end
        return
    end
    if c and c.effort then t.effort = c.effort end
    reconcile(cx, t, b, c, window)
    t.dockIssue = queue.issue(c, working)
    if not working or t.stopping or t.dockIssue or t.unread or instructions.guard(t) then return end
    if not t.turn then t.dockIssue = NO_READ; return end
    if not t.model or str(b.model) ~= t.model then t.dockIssue = "원래 대화의 모델을 확인할 수 없어요."; return end
    t.directEditor = c.editor
    t.directSwitch = c.switches == 1
    t.dequeue, t.edit = instructions.withdrawal(t, c)
end

local function track(cx, board, here, call)
    local t = S.target
    if not t or t.lost then return end
    local b, node = here.blocks[t.pane], here.owners[t.pane]
    if not b or not node then
        -- A just-started block may not be listed yet.
        t.misses = (t.misses or 0) + 1
        if t.observed or t.misses > 3 then lose(t) end
        return
    end
    local model = str(b.model)
    -- The sheet's own checks own the pane's surface while it holds it.
    local held = S.hold == t.pane
    if b.command ~= COMMAND or b.cwd ~= t.cwd or board.session ~= t.session
        or (type(b.session) == "number" and b.session ~= t.session) or not modelOk(t, model)
        or (not held and t.surface and node.surface and not node.cached and node.surface ~= t.surface) then
        lose(t, "replaced")
        return
    end
    -- A started agent may report its model only once it is up.
    t.model = t.model or model
    t.observed = true
    -- A prepared block's surface is bound only once it is confirmed ready (`base`).
    local probed
    if not t.surface and S.visible and not held then
        if not t.prepared then
            probed = surfaceId(cx, t.pane)
            t.surface = probed
        elseif b.state == "idle" then
            confirm(cx, t)
        end
    end
    observe(t, b, node)
    if held then return end
    if t.surface and not probed and (not node.surface or node.cached or t.pending or t.live)
        and surfaceId(cx, t.pane) ~= t.surface then
        lose(t, "unreadable")
        return
    end
    local state = b.state
    if state ~= "working" then t.stopping = nil end
    -- This refresh's successful full read of the chat. A rebuild settles an
    -- echo in that window too, so a later step of the same refresh reuses it;
    -- a failed read is never reused and leaves the reads that follow as they were.
    local window
    if t.pending then
        local wasUnknown = t.unknown
        if state == "working" then t.sawWorking = true end
        local ended = t.sawWorking and state ~= "working"
        -- `working` alone is no evidence: only the echo settles a prompt.
        if S.visible and t.surface and not t.delivery and not t.failed and state ~= "exited" then
            -- Retired only on a later visible refresh, never on the one that labelled it.
            if wasUnknown and state == "idle" then
                local _retired
                _retired, window = retire(cx, t)
            end
            -- A finished turn is rebuilt in full anyway.
            if not window and ended then window = reload(cx, t, b) end
            if not window and t.pending and t.prompt.before then
                local tail, total = read(cx, t.pane, S.limit)
                t.unread = not tail or nil
                if tail and instructions.pending(t, tail) then
                    window = reload(cx, t, b, tail, total)
                end
            end
        end
        if t.pending and (t.delivery or t.failed or state == "exited") then
            t.prompt.before, t.unknown = nil, true
        end
        if t.pending and (tern.now() - t.sentAt > QUEUE_MS
            or (ended and S.visible)) then
            t.unknown = true
        end
        if t.pending then
            if t.unknown or t.delivery then t.prompt.view.state = "unknown" end
            return
        end
    end
    if S.visible then
        if not window and ((not t.sawWorking and state == "working")
            or (t.sawWorking and state ~= "working" and (not t.live or state ~= "waiting_input"))) then
            window = reload(cx, t, b)
        end
        sample(cx, t, b, window, call)
    end
    if state == "working" then t.sawWorking = true end
    -- Stream this turn's reply from the agent list; no transcript per tick.
    local last = S.visible and state == "working" and str(b.last_message)
    if last and last ~= t.lastSeen then
        t.lastSeen = last
        if t.replied and tailIsReply() then
            local tail = S.messages[#S.messages]
            local text, cut = clip(last, MAX_REPLY)
            tail.text, tail.cut = text, cut or nil
            if cut then S.partial = true end
        else
            push("assistant", last)
            t.replied = true
        end
    end
    if t.sawWorking and state ~= "working" then endTurn(t) end
end

local function update(cx, board, here, capture, call)
    if not board.localHost then return end
    if S.session ~= board.session then reset(board.session, board.root, board.focused) end
    if not S.target and not S.root then S.root, S.newPane = board.root, board.focused end
    for pane, n in here.owners do
        local b = here.blocks[pane]
        if b and b.command == COMMAND and n.surface and not n.stale
            and n.state ~= "exited" and n.state ~= "failed" then
            n.chat = true
        end
    end
    S.capture = capture
    track(cx, board, here, call)
    S.capture = nil
    for pane, held in S.held do
        local b, node = here.blocks[pane], here.owners[pane]
        if not b or not node then
            lose(held)
        elseif b.command ~= COMMAND or b.cwd ~= held.cwd or not modelOk(held, str(b.model))
            or (held.surface and node.surface and not node.cached and node.surface ~= held.surface) then
            lose(held, "replaced")
        end
    end
    mark(board)
end

local function originKey(board, t)
    if not t or t.lost or t.session ~= board.session then return nil end
    local n = agentNode(board, t.pane)
    return n and (not t.surface or n.surface == t.surface) and n.key or nil
end

local function model(board)
    if not board.localHost then return nil end
    if S.session ~= board.session then reset(board.session, board.root, board.focused) end
    local t = S.target
    local phase, err, canSend, canInterrupt = "draft", nil, false, false
    local recovery, recoveryKind
    if not t then
        canSend = S.root ~= nil
        if not S.root then err = NO_ROOT end
    elseif t.lost then
        phase, recoveryKind = "unavailable", t.lossKind or "missing"
        recovery = if recoveryKind == "replaced" then REPLACED elseif recoveryKind == "unreadable" then NO_READ else LOST
        err = if t.unknown or t.barrier then UNKNOWN else recovery
    elseif t.pending then
        if t.delivery then
            phase, err = "unconfirmed", UNDELIVERED .. " (" .. clip(t.delivery, 160) .. ")"
        elseif t.unknown then
            -- Still tracked: a late echo settles it. Never resent or replaced.
            phase, err = "unconfirmed", UNKNOWN
        else
            phase = "queued"
        end
    elseif t.failed then
        phase = "failed"
    elseif t.setup and not t.surface and (agentNode(board, t.pane) or EMPTY).surface == t.setup then
        phase = "setup"
    elseif t.state == "working" then
        phase = if t.stopping then "stopping" else "working"
        canInterrupt = t.echoed ~= nil and not t.stopping and not t.covered
    elseif t.state == "waiting_input" then
        phase = "waiting"
    elseif t.state == "idle" then
        phase, canSend = "ready", t.surface ~= nil and not t.live and not t.barrier and not t.unread
    elseif t.state == "exited" then
        phase = "exited"
    else
        phase = "unavailable"
    end
    if t and not t.lost then
        if t.unread then recovery, recoveryKind = NO_READ, "unreadable"
        elseif t.failed then recovery = "원래 대화의 오류를 확인해 주세요."
        elseif t.state == "exited" then recovery = "원래 대화가 종료됐어요. 새 대화를 시작해 주세요."
        elseif phase == "unconfirmed" or t.barrier then recovery = UNKNOWN
        elseif phase ~= "waiting" then recovery = t.dockIssue end
    end
    if S.locked then canSend, canInterrupt = false, false end
    local direct = phase == "working" and S.visible and not S.locked and t.directEditor ~= nil and not t.unread
    local key = draftKey(t)
    return {
        draftKey = key,
        more = S.more and t ~= nil and not t.lost, first = S.first,
        token = S.token, visible = S.visible, pane = t and t.pane, root = if t then t.cwd else S.root,
        model = t and t.model and (clip(t.model, 100)), phase = phase, messages = S.messages,
        partial = S.partial or nil, error = S.error or err, canSend = canSend,
        canInterrupt = canInterrupt, pending = if S.visible and t then t.pending else nil, accepted = S.accepted,
        rejected = S.rejected, origin = originKey(board, t),
        canDirect = direct, canSwitch = canSend or (direct and t.directSwitch == true),
        records = S.visible and t and t.records or EMPTY, dequeue = if direct then t.dequeue else nil,
        recovery = recovery, recoveryKind = recoveryKind,
        prepared = t and not t.lost and t.prepared or nil,
        effort = t and not t.lost and t.effort or nil,
    }
end

-- Tokens never recur. Keep just the recent answers so duplicate clicks can
-- be ignored silently; older tokens are stale and cannot perform an action.
local function respond(accepted, token)
    token = token or S.token
    if #S.consumed == 16 then table.remove(S.consumed, 1) end
    S.consumed[#S.consumed + 1] = token
    if accepted then S.accepted = token else S.rejected = token end
    if token == S.token then S.token = newToken() end
end

-- Rebinds a conversation switched away from only if its exact binding holds;
-- its prompt and stop eligibility come back with it.
local function restore(cx, t, node)
    local block, id = fresh(cx, t)
    if not block then return false end
    -- A prepared block's first surface is no evidence: `confirm` binds it.
    if not t.prepared then t.surface = id end
    observe(t, block, node)
    if block.state == "working" then t.sawWorking = true else endTurn(t) end
    S.target = t
    local window
    if not (t.pending and t.unknown and retire(cx, t, block)) then window = reload(cx, t, block) end
    if t.lost and window then
        t.lost, t.lossKind, t.unknown = nil, nil, nil
        S.token = newToken()
    end
    -- A turn someone else started meanwhile is not this chat's to stop.
    if t.echoed and not (window and instructions.ownsTurn(t, window)) then t.echoed, t.stopping = nil, nil end
    sample(cx, t, block, window)
    return true
end

local function select(cx, board, key)
    local node
    for _, n in board.nodes do
        if n.key == key and n.kind == "agent" then node = n; break end
    end
    stash()
    clearView()
    S.draft += 1
    local held = node and S.held[node.pane]
    if held then
        S.held[node.pane] = nil
        if node.chat and node.surface == held.surface and restore(cx, held, node) then return end
    end
    local t = { pane = node and node.pane, session = board.session, surface = node and node.surface }
    S.target = t
    local block, id
    if node and node.chat and t.surface then block, id = fresh(cx, t) end
    if not block then
        t.lost = true
        S.error = SELECT_FAILED
        return
    end
    t.cwd, t.model, t.surface, t.observed = block.cwd, str(block.model), id, true
    observe(t, block, node)
    t.sawWorking = block.state == "working" or nil
    local window = reload(cx, t, block)
    if t.sawWorking then sample(cx, t, block, window)
    else
        local c = queue.read(cx, t.pane, id)
        t.effort = c and c.effort
    end
end

-- The new conversation's folder must still be the focused local pane's cwd.
-- Returns that folder and the focused pane as read.
local function focusedRoot(cx, host)
    local p = scope.focused(cx)
    if not p or not scope.hosts(host, p.pane) then return nil end
    return str(p.cwd), p
end

-- The inline base must be unobstructed with an empty composer. Only a
-- temporary model switch or passive dictation can also use a working one.
-- Returns its pane, surface, editor and model chip ids; else nil and why,
-- or nil, nil and true while a block started for the sheet is still coming
-- up: its surface is bound only once all of this holds, never the first
-- one seen. No target at all is nil, nil, false: the caller may prepare one.
local function base(cx, allowWorking, auto)
    local t = S.target
    if not t then return nil, nil, false end
    if t.lost then return nil, (if t.unknown then UNKNOWN else LOST), false end
    if t.pending or t.stopping or t.unread or t.failed or instructions.guard(t) then return nil, HELD, false end
    local starting = t.prepared and not t.surface
    local block, id, mode = fresh(cx, t)
    if not block then
        if starting then return nil, nil, true end
        lose(t)
        return nil, LOST, false
    end
    local working = block.state == "working"
    if not idle(block) and not (allowWorking and working and not starting and not str(block.delivery_error)) then
        if starting and not str(block.delivery_error) then return nil, nil, true end
        return nil, NOT_IDLE, false
    end
    local c = mode == "inline" and queue.base(cx, t.pane, id)
    local why = queue.issue(c, working)
    if why then
        if starting and not str(block.delivery_error) then return nil, nil, true end
        -- OMP can momentarily report idle between draining follow-ups.
        -- Only a fully verified queue (and no other obstacle) is waitable.
        if auto and not working and not queue.issue(c, true) and not instructions.guard(t, c) then
            return nil, nil, true
        end
        return nil, why, false
    end
    if instructions.guard(t, c) then return nil, HELD, false end
    if working and (not t.model or str(block.model) ~= t.model or c.editor ~= t.directEditor) then return nil, STALE, false end
    t.surface, t.model, t.effort = id, t.model or str(block.model), c.effort or t.effort
    observe(t, block, nil)
    return { pane = t.pane, surface = id, prepared = t.prepared == true, editor = c.editor,
        working = working, model = str(block.model), effort = c.effort,
        switch = if c.switches == 1 then c.switch else nil }
end

-- Before each settings event: the held target's exact binding (session,
-- local tabbed pane, command, folder) on the surface the sheet just read,
-- idle by default. A switch also verifies the still-mounted base composer
-- and returns the live model, effort and (only when unique) chip identity.
local function guard(cx, surface, allowWorking)
    local t = S.target
    if not t or t.lost or t.pane ~= S.hold then return nil, LOST end
    local block, id, mode = fresh(cx, t, surface)
    if not block then return nil, LOST end
    local working = block.state == "working"
    if not idle(block) and not (allowWorking and working and not str(block.delivery_error)) then return nil, NOT_IDLE end
    if allowWorking == nil then return true, nil, false end
    if id ~= t.surface or mode ~= "inline" or t.pending or t.failed or t.unread then return nil, STALE end
    local c = queue.read(cx, t.pane, id)
    local why = queue.issue(c, working)
    if why then return nil, why end
    -- Tracking pauses under the sheet. A missing pill may have been
    -- consumed, but only a new, unique transcript echo clears that guard.
    if t.live and not t.barrier then reconcile(cx, t, block, c) end
    why = instructions.guard(t, c)
    if why then return nil, why end
    return true, nil, working, str(block.model), c.effort, if c.switches == 1 then c.switch else nil
end

-- Binds the one block `prepare` started: a new, focused, tabbed local agent
-- pane of this session running exactly COMMAND in the draft's folder.
-- Returns "bound", "wait" while it may still appear, or nil and why. A
-- launch whose outcome is unknown blocks another until LAUNCH_HOLD_MS.
local function adopt(cx)
    local l = S.launch
    if not l then return nil, LAUNCH_UNKNOWN end
    local current, host = scope.current(cx)
    if l.draft ~= S.draft or not current or current.id ~= l.session then
        S.launch = nil
        return nil, STALE
    end
    local found, count = nil, 0
    for _, p in ipairs(cx.session:panes()) do
        if not l.before[p.pane] then count += 1; found = p end
    end
    local early = tern.now() - l.at <= ADOPT_MS
    if count == 0 then
        if early then return "wait" end
        return nil, LAUNCH_UNKNOWN
    end
    if count > 1 then
        S.launch, S.orphan = nil, l.at
        return nil, LAUNCH_MISMATCH
    end
    local block = scope.agent(cx, found.pane)
    if not block then
        if early then return "wait" end
        return nil, LAUNCH_UNKNOWN
    end
    S.launch = nil
    -- Started here either way: it holds a slot while it lives, bound or not.
    S.prepared[found.pane] = true
    if not scope.hosts(host, found.pane) or not scope.inTab(cx, found, current.id)
        or found.kind ~= "agent" or cx.session:focused() ~= found.pane
        or block.command ~= COMMAND or block.cwd ~= l.root or str(found.cwd) ~= l.root
        or (type(block.session) == "number" and block.session ~= current.id) then
        return nil, LAUNCH_MISMATCH
    end
    -- A split beside the user's pane gets a tab of its own; staying put is harmless.
    local layout = cx.session:layout(found.tab)
    if layout and layout.root and layout.root.pane ~= found.pane and not found.floating then
        pcall(cx.layout.move_to_new_tab, cx.layout, found.pane, current.id)
    end
    -- Unobserved: the board may list a new block only a few refreshes later.
    local t = { pane = found.pane, session = current.id, cwd = l.root, prepared = true, inherit = takeNewKey() }
    t.model = str(block.model)
    observe(t, block, nil)
    S.target = t
    return "bound"
end

-- Empty blocks started here still alive in this window and never sent to,
-- plus a launch not resolved yet; a closed or exited pane frees its slot.
local function preparedCount(cx, here)
    local count = 0
    if next(S.prepared) then
        local live = {}
        for _, b in ipairs(cx.agents:list()) do
            if S.prepared[b.pane] and b.state ~= "exited" then live[b.pane] = true end
        end
        for pane in S.prepared do
            if live[pane] and here[pane] then count += 1 else S.prepared[pane] = nil end
        end
    end
    if S.orphan and tern.now() - S.orphan >= LAUNCH_HOLD_MS then S.orphan = nil end
    if S.launch then count += 1 end
    if S.orphan then count += 1 end
    return count
end

-- An explicit settings open on a draft starts exactly one block with no
-- prompt through Tern's own New agent block, for this draft only: another
-- draft's block, held or still launching, is never taken over. Repeated
-- opens of the same draft keep its bound target. Same results as `adopt`.
local function prepare(cx, session)
    if S.target then return "bound" end
    if not S.root then return nil, NO_ROOT end
    local current, host = scope.current(cx)
    if not current or current.id ~= S.session or current.id ~= session then return nil, STALE end
    local root, focused = focusedRoot(cx, host)
    if root ~= S.root then return nil, ROOT_CHANGED end
    if S.launch then
        if S.launch.draft == S.draft and S.launch.root == S.root and tern.now() - S.launch.at < LAUNCH_HOLD_MS then
            return adopt(cx)
        end
        -- Another draft's unresolved launch keeps its slot until it expires.
        S.launch, S.orphan = nil, S.launch.at
    end
    -- Use the same pane inventory for capacity, Workplane detection and
    -- identifying the new block after dispatch.
    local tab, before, workplane = focused.tab, {}, false
    for _, p in ipairs(cx.session:panes()) do
        before[p.pane] = true
        if p.kind == "workplane" and (p.pane == focused.pane or (tab and p.tab == tab)) then workplane = true end
    end
    if preparedCount(cx, before) >= MAX_PREPARED then return nil, PREPARED_FULL end
    local okCommand, command = pcall(cx.settings.get, cx.settings, "agent_command")
    if not okCommand or command ~= COMMAND then return nil, NOT_OMP end
    local okPlacement, placement = pcall(cx.settings.get, cx.settings, "agent_placement")
    if not okPlacement or placement == "replace_if_alone" then return nil, REPLACES end
    if workplane then return nil, WORKPLANE end
    if not pcall(cx.command, cx, "new_agent_block") then return nil, LAUNCH_FAILED end
    S.launch = { before = before, at = tern.now(), root = S.root, session = current.id, draft = S.draft }
    return adopt(cx)
end

-- Settings and Live both open from a checked, empty composer. A slow launch
-- may only be adopted, never repeated by a timer.
local function openBase(cx, sheet)
    if sheet.auto then
        if not S.target or sheet.pane ~= S.target.pane or sheet.session ~= S.target.session
            or sheet.base ~= S.target.surface then return nil, STALE, false end
        return base(cx, true, true)
    end
    local info, err, waiting = base(cx, sheet.kind == "switch")
    if info or err or waiting then return info, err, waiting end
    local status
    if sheet.launched then
        status, err = adopt(cx)
    else
        sheet.launched = true
        status, err = prepare(cx, sheet.session)
    end
    if status ~= "bound" then return nil, err, status == "wait" end
    return base(cx, sheet.kind == "switch")
end

-- Dictation must never prepare a chat or touch an original editor.
local function canCapture(cx, session)
    if S.target then
        if S.locked or S.target.session ~= session then return false, STALE end
        local info, err = base(cx, true)
        return info ~= nil, err or NOT_SENDABLE
    end
    local current, host = scope.current(cx)
    if not current or current.id ~= session or S.session ~= session then return false, STALE end
    return S.root and focusedRoot(cx, host) == S.root, ROOT_CHANGED
end

-- Live can run work. Its end control must remain reachable even when
-- `guard` would refuse a settings change because the agent is not idle.
local function liveDock(cx, call)
    local t = S.target
    if not sameCall(t, call) or t.lost then return end
    local block = boundAgent(cx, t)
    if not block or block.state == "exited" then return end
    -- The fresh dock itself carries the surface id, mode and role.
    local tree = cx.session:surface(t.pane, LIVE_DOCK)
    if tree and queue.inline(tree.surface, call.surface) and (tree.more or 0) == 0 then return tree.main end
end

local function afterLive(cx, call)
    local t = S.target
    if not sameCall(t, call) then return end
    S.prepared[t.pane], t.prepared = nil, nil
    reload(cx, t, nil)
end

-- Only for a freshly checked inline target. Acceptance is not execution.
local function dispatch(cx, target, event)
    event.sf = target.surface
    return pcall(cx.session.event, cx.session, target.pane, event)
end

-- Validate again at dispatch: a previously published action is not a
-- capability to write after a draft, turn or stock queue has changed.
local function liveAction(cx, t, action)
    if not t or t.lost or not t.surface or not t.directEditor or t.state ~= "working"
        or t.pending or t.stopping or t.failed or t.unread then S.error = NOT_WORKING; return false end
    local block, id, mode = fresh(cx, t)
    if not block then lose(t); S.error = LOST; return false end
    if mode ~= "inline" or block.state ~= "working" or str(block.delivery_error)
        or not t.model or str(block.model) ~= t.model then S.error = NOT_WORKING; return false end
    local c = queue.base(cx, t.pane, id)
    local problem = queue.issue(c, true)
    if problem then S.error = problem; return false end
    if c.editor ~= t.directEditor then S.error = STALE; return false end
    local before, total = read(cx, t.pane, S.limit)
    if not before then S.error = NO_HISTORY; return false end
    if not instructions.sameTurn(t, before) then
        -- The original pane may have advanced since the last publication.
        -- Show the new turn, retain the draft and consume only the gesture.
        reconcile(cx, t, block, c, before)
        reload(cx, t, block, before, total)
        t.directEditor, t.dequeue, t.edit = nil, nil, nil
        S.error = STALE
        return false
    end
    local event, receipt = nil, action.id
    if action.kind == "withdraw" then
        local record, edit = instructions.withdrawal(t, c, before)
        if not record or record ~= t.dequeue or edit ~= t.edit or action.text ~= record then
            S.error = NO_WITHDRAW
            return false
        end
        receipt = record
        local a = t.watch[record]
        a.view.state, a.at = "restoring", tern.now()
        event = { ev = "action", id = edit, act = "queue.edit" }
    else
        local issue = instructions.problem(t, action.text, c)
        if issue then S.error = issue; return false end
        -- Only OMP interprets queue shorthand (including ordered lists).
        local wire = if action.kind == "after" then "=> " .. action.text else action.text
        event = { ev = "send", id = c.editor, text = wire }
        action.editor = c.editor
        instructions.begin(t, action, before)
    end
    t.dequeue, t.edit, t.directEditor, t.dockIssue = nil, nil, nil, nil
    if not dispatch(cx, t, event) then
        instructions.failed(t, receipt)
        S.error = UNKNOWN
        return false
    end
    return true
end

local function send(cx, board, action)
    local t = S.target
    if action.kind == "withdraw" then return liveAction(cx, t, action) end
    local text = outgoing(action.text)
    if not text or (action.kind == "after" and #text + 3 > MAX_PROMPT) then S.error = BAD_TEXT; return false end
    -- Never put an audio toggle in Tern's regular prompt queue.
    if input.liveCommand(text) then S.error = "마이크 버튼에서 안내를 확인한 뒤 Live를 시작해 주세요."; return false end
    if action.kind ~= "prompt" then
        if not input.instruction(text) then S.error = NOT_PLAIN; return false end
        return liveAction(cx, t, action)
    end
    if not t then
        if not S.root then S.error = NO_ROOT; return false end
        local current, host = scope.current(cx)
        if not current or current.id ~= S.session or current.id ~= board.session then
            S.error = STALE
            return false
        end
        if focusedRoot(cx, host) ~= S.root then S.error = ROOT_CHANGED; return false end
        local ok, pane = pcall(cx.agents.start, cx.agents,
            { prompt = text, cwd = S.root, command = COMMAND, how = "tab" })
        if not ok or type(pane) ~= "number" then S.error = START_FAILED; return false end
        -- Bound at once: another click asks this pane, never starts a second agent.
        S.target = { pane = pane, session = current.id, cwd = S.root, inherit = takeNewKey() }
        instructions.begin(S.target, action, EMPTY)
        return true
    end
    if t.lost then S.error = LOST; return false end
    if t.pending or t.live or t.unread then S.error = HELD; return false end
    local problem = instructions.problem(t, text)
    if problem then S.error = problem; return false end
    local block, id, mode = fresh(cx, t)
    -- A send ends any change window the sheet left open, adopted or not.
    settleModel(t)
    if not block then lose(t); S.error = LOST; return false end
    if not idle(block) or mode ~= "inline" then S.error = NOT_READY; return false end
    local c, why = editable(cx, t.pane, id)
    if not c then S.error = why; return false end
    t.effort = c.effort or t.effort
    local before = read(cx, t.pane, HISTORY)
    if not before then S.error = NO_HISTORY; return false end
    if not pcall(cx.agents.ask, cx.agents, t.pane, text) then S.error = ASK_FAILED; return false end
    t.surface, t.state, t.prepared = id, block.state, nil
    S.prepared[t.pane] = nil
    instructions.begin(t, action, before)
    t.lastSeen, t.unknown, t.delivery = str(block.last_message), nil, nil
    endTurn(t)
    return true
end

local function interrupt(cx)
    local t = S.target
    if not t or t.lost or t.pending or not t.echoed or t.stopping then S.error = NO_STOP; return end
    local block = fresh(cx, t)
    if not block then lose(t); S.error = LOST; return end
    if block.state ~= "working" or str(block.delivery_error) or t.covered then S.error = NO_STOP; return end
    -- A disabled editor is normal during an answer. A covering dialog,
    -- however, must never receive an interrupt meant for the original turn.
    local dock = queue.base(cx, t.pane, t.surface)
    if not dock or dock.covered then S.error = NO_STOP; return end
    local window = read(cx, t.pane, HISTORY)
    if not (window and instructions.ownsTurn(t, window)) then
        t.echoed = nil
        S.error = NO_STOP
        return
    end
    if not pcall(cx.agents.interrupt, cx.agents, t.pane) then S.error = STOP_FAILED; return end
    -- One Ctrl-C per running turn.
    t.stopping = true
end

-- One explicit step back in the shown thread's own chat, re-read only while
-- its exact binding holds. Ids of the messages already shown are kept.
local function older(cx)
    local t = S.target
    if not t or t.lost or not S.more then return end
    if not fresh(cx, t) then S.error = NO_OLDER; return end
    S.limit = math.min(S.limit + HISTORY, MAX_HISTORY)
    if not reload(cx, t, nil) then S.error = NO_OLDER end
end

-- Reading is the only recovery effect. A successor in the same pane is
-- never adopted. After a loss, abandon() has revoked all old write rights.
local function recheck(cx, board)
    local t = S.target
    if not t or not t.surface or not t.cwd or t.session ~= board.session then S.error = LOST; return end
    local node = agentNode(board, t.pane)
    if node and node.surface and not node.cached and node.surface ~= t.surface then
        lose(t, "replaced")
        S.error = REPLACED
        return
    end
    if not restore(cx, t, node) then
        lose(t, t.lossKind)
        S.error = LOST
        return
    end
    if t.unread then S.error = NO_READ; return end
    mark(board)
end

-- Keep the requested depth and the binding (including unresolved receipts),
-- not the display snapshot. Returning must verify the surface before reading.
local function hide()
    S.visible, S.partial, S.more = false, false, false
    S.first += #S.messages
    table.clear(S.messages)
    local t = S.target
    if t then t.lastSeen, t.replied = nil, nil end
end
local writes = { send = "prompt", steer = "steer", after = "after", withdraw = "withdraw" }

-- Returns true for a chat event; the caller publishes once afterwards.
local function handle(cx, board, key, ev, value)
    local own = key == "chat" and (ev == "new" or ev == "select" or ev == "show" or ev == "hide")
    local kind = writes[ev]
    if not own and not kind and ev ~= "interrupt" and ev ~= "older" and ev ~= "recheck" then return false end
    if board.localHost and S.session ~= board.session then reset(board.session, board.root, board.focused) end
    -- Navigation still changes the visible page if a snapshot failed. Do
    -- not keep suppressing the home briefing when the session recovers.
    if ev == "hide" then
        hide()
        S.error = nil
        return true
    end
    if not board.localHost then return true end
    if not own and key ~= S.token then
        if not table.find(S.consumed, key) then S.error = STALE end
        return true
    end
    S.error = nil
    -- Nothing reaches or replaces the agent while the settings sheet is open.
    if (S.locked and ev ~= "show") or (not own and (board.paused or board.reviewing or board.choosing or board.error)) then
        S.error = if S.locked then LOCKED else STALE
        if kind then respond(false) end
        return true
    end
    if not own then
        if ev == "recheck" then
            recheck(cx, board)
        elseif not S.visible or (kind and (board.livePending or not board.chat or board.chat.token ~= key
            or (kind == "prompt" and not board.chat.canSend) or (kind ~= "prompt" and not board.chat.canDirect))) then
            S.error = STALE
            if kind then respond(false) end
        elseif ev == "older" then
            older(cx)
        elseif ev == "interrupt" then
            interrupt(cx)
        else
            local action = {id = key, kind = kind, text = value, at = tern.now()}
            respond(send(cx, board, action), key)
            mark(board)
        end
        return true
    end
    S.visible = true
    local t = S.target
    if ev == "show" or (ev == "select" and t and not t.lost and originKey(board, t) == value) then
        if t and not t.lost and t.surface and (#S.messages == 0
            or (ev == "show" and (t.pending or t.live or t.state == "working"))) then
            recheck(cx, board)
        end
    elseif ev == "new" then
        stash()
        clearView()
        S.root, S.newPane, S.draft = board.root, board.focused, S.draft + 1
    else
        select(cx, board, value)
    end
    return true
end

local function pane()
    local t = S.target
    return t and not t.lost and t.pane or nil
end

-- Poll only while the chat page shows a starting, queued or running turn.
local function busy()
    local t = S.target
    return S.visible and t ~= nil and not t.lost
        and ((t.pending ~= nil and not t.unknown and not t.delivery)
            or t.state == "working" or t.live == true or t.observed ~= true)
end

local function owns(key)
    return S.token ~= nil and key == S.token
end

-- The sheet locks the chat first and holds its pane once it targets it.
local function lock(pane)
    S.locked, S.hold = true, pane
end

-- Called by the sheet right before an event on the held pane: `label` is the
-- exact model label a change may bring; `any` allows one change of any label,
-- only after a confirmed, persistent roles apply.
local function expect(label, any)
    local t = S.target
    if not t or t.pane ~= S.hold then return end
    if label then t.expect = label end
    if any then t.allowOne = true end
end

-- Unlocks after the sheet. The held binding must be back on its inline base
-- surface with its model unchanged or the change the sheet allowed;
-- anything else disconnects it. An allowed change or a model OMP does not
-- report yet may still arrive within MODEL_GRACE_MS (`update` decides).
local function release(cx)
    local pane = S.hold
    S.locked, S.hold = false, nil
    local t = S.target
    if not t or t.lost or not pane or t.pane ~= pane then
        if t then settleModel(t) end
        return
    end
    local listed = scope.agent(cx, t.pane)
    local model = listed and str(listed.model)
    if t.expect or t.allowOne or model == nil then t.grace = tern.now() + MODEL_GRACE_MS end
    if model == nil then return end
    if not modelOk(t, model) then
        settleModel(t)
        lose(t)
        S.error = MODEL_CHANGED
        return
    end
    local block, id, mode = fresh(cx, t)
    if not block or mode ~= "inline" then
        settleModel(t)
        lose(t)
        S.error = LOST
        return
    end
    local c = queue.read(cx, t.pane, id)
    if c and c.effort then t.effort = c.effort end
end

local function notice(message)
    S.error = message
end

local function locked()
    return S.locked
end

-- A folder the user just activated: a new draft for it from `pane`, the
-- same as an explicit new conversation there, shown at once: the UI moves to
-- it on the publication. Nothing is started or sent. Refused while the
-- settings sheet holds the chat.
local function project(path, pane, session)
    if S.locked then return false end
    if S.session ~= session then reset(session, path, pane) end
    stash()
    clearView()
    S.root, S.newPane, S.draft, S.error = path, pane, S.draft + 1, nil
    S.visible = true
    return true
end

return {
    update = update, model = model, handle = handle, pane = pane, busy = busy, hide = hide,
    owns = owns, openBase = openBase, guard = guard, lock = lock, expect = expect,
    command = COMMAND, canCapture = canCapture, liveDock = liveDock, afterLive = afterLive, setup = setup,
    originKey = originKey, dispatch = dispatch,
    release = release, notice = notice, locked = locked, project = project,
}
