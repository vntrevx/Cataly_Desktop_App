-- Native composer over the installed OMP agent blocks of this window's local
-- session. Only an explicit send starts or asks an agent, and only an explicit
-- stop interrupts one. Nothing is saved: the conversation shown is a bounded
-- view of the agent's own chat, read once per selection, show or finished
-- turn, plus the reply streamed from the agent list. A prompt is never resent.

local scope = require("./scope")
local input = require("./omp_input")

-- The only program started and the only agent command a follow-up may reach.
local COMMAND = "omp"
local MAX_PROMPT = 4096
local MAX_REPLY = 3000
local MAX_HELD = 8
-- The first read shows HISTORY messages; each explicit `older` adds as many,
-- up to MAX_HISTORY. A streamed reply may briefly add STREAM more.
local HISTORY, MAX_HISTORY, STREAM, ECHO = 12, 48, 4, 4
-- Past this without an echo, a queued prompt's delivery is unknown.
local QUEUE_MS = 120000
local PROBE = { depth = 1, nodes = 1, max_chars = 64 }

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
local OVERLAY = "원본 대화에 다른 창이 열려 있어요. 원본 대화에서 먼저 닫아 주세요."
local NOT_SENDABLE = "OMP 입력창이 아직 준비되지 않았어요."
local PANE_DRAFT = "원본 대화 입력창에 작성 중인 내용이 있어요. 원본 대화에서 먼저 정리해 주세요."
local MODEL_CHANGED = "모델이 예상과 다르게 바뀌어 연결을 끊었어요. 대화를 다시 선택해 주세요."
local PREPARED_FULL = "아직 보내지 않은 빈 OMP 대화가 이미 3개 있어요. 이전 대화를 선택해 이어 쓰거나 쓰지 않는 탭을 닫은 뒤 다시 시도해 주세요."
local NO_OLDER = "이전 대화를 불러올 수 없어요. 대화를 다시 선택해 주세요."
-- Live empty blocks this window started for settings and nothing was sent to.
local MAX_PREPARED = 3
-- A launch whose block is not found yet is adopted, never repeated, within this.
local LAUNCH_HOLD_MS, ADOPT_MS = 60000, 3000
-- After a settings screen, OMP may report no model for a moment.
local MODEL_GRACE_MS = 3000
local DOCK = { root = "dock", nodes = 240, depth = 16, max_chars = 64 }
local LAYER = { root = "layer", depth = 1, nodes = 4, max_chars = 16 }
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
    if t then settleModel(t) end
    if not t or t.lost or not t.pane then return end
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

local function trim(text)
    return string.match(text, "^%s*(.-)%s*$")
end

local function outgoing(text)
    if type(text) ~= "string" or #text > MAX_PROMPT or not string.find(text, "%S")
        or utf8.len(text) == nil or string.find(text, "[%z\1-\8\11-\31\127]")
        or string.find(text, "\194[\128-\159]") then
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

local function inline(surface, id)
    return type(surface) == "table" and surface.id == id and surface.mode == "inline" and surface.role == "omp.session"
end

-- Nothing, neither a settings sheet nor another dialog, over surface `id`.
local function layerFree(cx, pane, id)
    local ok, tree = pcall(cx.session.surface, cx.session, pane, LAYER)
    if not ok or type(tree) ~= "table" or not inline(tree.surface, id) then return false end
    local root = tree.main
    if root == nil then return true end
    return type(root) == "table" and not (type(root.c) == "table" and #root.c > 0)
        and not ((tonumber(root.more) or 0) > 0)
end

local function walk(node, visit, effort)
    if type(node) ~= "table" then return end
    local p = if type(node.p) == "table" then node.p else EMPTY
    if p.hidden == true then return end
    visit(node, p, effort)
    if type(node.c) == "table" then
        effort = effort or p.role == "omp.composer.effort"
        for _, child in ipairs(node.c) do walk(child, visit, effort) end
    end
end

-- One read of the base composer: its sendable editors (`editors`, the last
-- `editor` id, `typed` when it holds text), the model chip's status.model
-- node (`switch`, `switches`) and the thinking effort the chip shows.
local function composer(cx, pane, id)
    local ok, tree = pcall(cx.session.surface, cx.session, pane, DOCK)
    if not ok or type(tree) ~= "table" or not inline(tree.surface, id) or type(tree.main) ~= "table" then return nil end
    local c = { editors = 0, switches = 0 }
    walk(tree.main, function(n, p, inEffort)
        -- Tern leaves the editor mounted underneath in-place dialogs.
        if (n.more or 0) > 0 then c.incomplete = true end
        if p.role == "omp.composer.mode" or p.role == "omp.composer.to" or p.role == "omp.composer.focus" then
            c.redirected = true
        end
        if p.role == "omp.dock.dialog" or p.role == "omp.app.live"
            or (p.role == "omp.composer.dictation" and (p.tone == "pending" or p.tone == "error")) then
            c.covered = true
        end
        if (n.k == "editor" or n.k == "input") and p.sendable == true and p.readonly ~= true and p.disabled ~= true
            and str(n.id) then
            c.editors += 1
            c.editor, c.typed = n.id, type(p.text) == "string" and p.text ~= ""
        end
        local actions = p.actions
        if p.role == "omp.composer.model" and type(actions) == "table" and actions.click == "status.model" and str(n.id) then
            c.switches += 1
            c.switch = n.id
        end
        if n.k == "effort" and (inEffort or p.role == "omp.composer.model.effort") and str(p.level) and not c.effort then
            c.effort = (clip(p.level, 32))
        end
    end)
    return c
end

local function idle(block)
    return block and block.state == "idle" and not str(block.delivery_error)
end

-- Tern would queue behind a sheet or a typed draft. Require the same idle
-- inline surface and one empty editor for both settings and a prompt.
local function sendable(cx, pane, block, id, mode, notIdle)
    if not idle(block) then return nil, notIdle end
    if mode ~= "inline" or not layerFree(cx, pane, id) then return nil, OVERLAY end
    local c = composer(cx, pane, id)
    if c and c.covered then return nil, OVERLAY end
    if not c or c.editors ~= 1 then return nil, NOT_SENDABLE end
    if c.typed then return nil, PANE_DRAFT end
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
    if #S.messages > S.limit + STREAM then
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
    walk(tree.main, function(_, p)
        if p.role == "omp.setup.scene" then scene = true end
    end)
    if not scene or not boundAgent(cx, t) then return end
    t.setup = sf.id
    return { session = t.session, pane = t.pane, surface = sf.id }
end

local function lose(t)
    t.lost = true
    if t.pending then t.unknown = true end
end

-- Binds a prepared block's surface once it idles inline, free and sendable.
local function confirm(cx, t)
    local block, id, mode = fresh(cx, t)
    local c = sendable(cx, t.pane, block, id, mode)
    if c then t.surface, t.effort = id, c.effort or t.effort end
end

-- How many messages at the end of `window` follow the send-time `before`
-- tail: the longest consistent overlap wins, so repeated history counts as old.
local function arrived(before, window)
    if #before == 0 then return #window end
    for m = #window, 0, -1 do
        local overlaps = true
        for j = 1, math.min(m, #before) do
            if not same(window[m - j + 1], before[#before - j + 1]) then overlaps = false; break end
        end
        if overlaps then return #window - m end
    end
    return #window
end

local function findEcho(t, window)
    for i = #window - arrived(t.before, window) + 1, #window do
        local m = window[i]
        if m.role == "user" and #m.text <= 2 * MAX_PROMPT and trim(m.text) == t.want then return i end
    end
end

-- `unknown` is only a label: a late echo still settles the prompt.
local function settle(t)
    t.lastUser = t.want
    t.pending, t.want, t.before, t.sentAt = nil, nil, nil, nil
    t.echoed, t.unknown, t.delivery = true, nil, nil
end

-- Whether the window's last user message is still this chat's prompt.
local function ownsTurn(t, window)
    for i = #window, 1, -1 do
        local m = window[i]
        if m.role == "user" then
            return t.lastUser ~= nil and #m.text <= 2 * MAX_PROMPT and trim(m.text) == t.lastUser
        end
    end
    return false
end

-- Replace the view with the agent's own last S.limit messages, keeping the
-- ids of those still shown; settles an echo too.
local function reload(cx, t, block)
    local window, total = read(cx, t.pane, S.limit)
    t.stale = nil
    if not window then
        S.partial = true
        return nil
    end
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
    if t.pending and findEcho(t, window) then settle(t) end
    if block then t.lastSeen = str(block.last_message) end
    -- Only a running turn's trailing reply is the one the list streams.
    t.replied = t.state == "working" and tailIsReply() or nil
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
        t.pending, t.want, t.before, t.sentAt, t.unknown = nil, nil, nil, nil, nil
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
    if not t or t.lost or not t.pending then return nil end
    if t.surface and n.surface and not n.cached and n.surface ~= t.surface then return nil end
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
            n.delivery = deliveryOf(if t and t.pane == n.pane then t else S.held[n.pane], n, now)
        end
    end
end

local function track(cx, board, blocks)
    local t = S.target
    if not t or t.lost then return end
    local b, node = blocks[t.pane], agentNode(board, t.pane)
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
        or not modelOk(t, model)
        or (not held and t.surface and node.surface and not node.cached and node.surface ~= t.surface) then
        lose(t)
        return
    end
    -- A started agent may report its model only once it is up.
    t.model = t.model or model
    t.observed = true
    -- A prepared block's surface is bound only once it is confirmed ready (`base`).
    if not t.surface and S.visible and not held then
        if not t.prepared then
            t.surface = surfaceId(cx, t.pane)
        elseif b.state == "idle" then
            confirm(cx, t)
        end
    end
    observe(t, b, node)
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
        if S.visible and not t.delivery then
            -- Retired only on a later visible refresh, never on the one that labelled it.
            if wasUnknown and state == "idle" then
                local _retired
                _retired, window = retire(cx, t)
            end
            -- A finished turn is rebuilt in full anyway.
            if not window and ended then window = reload(cx, t, b) end
            if not window then
                local tail = read(cx, t.pane, ECHO)
                if tail and findEcho(t, tail) then
                    -- One rebuild from the agent's chat, never an appended copy;
                    -- a finished turn's follows below.
                    settle(t)
                    if not ended then window = reload(cx, t, b) end
                end
            end
        end
        if t.pending and (state == "exited" or tern.now() - t.sentAt > QUEUE_MS
            or (ended and S.visible)) then
            t.unknown = true
        end
        if t.pending then return end
    end
    if state == "working" then t.sawWorking = true end
    local last = str(b.last_message)
    -- Stream this turn's reply from the agent list; no transcript per tick.
    if state == "working" and last and last ~= t.lastSeen then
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
    if t.sawWorking and state ~= "working" then
        endTurn(t)
        if not S.visible then t.stale = true elseif not window then reload(cx, t, b) end
    end
end

local function update(cx, board, blocks)
    if not board.localHost then return end
    if S.session ~= board.session then reset(board.session, board.root, board.focused) end
    if not S.target and not S.root then S.root, S.newPane = board.root, board.focused end
    blocks = blocks or {}
    for _, n in board.nodes do
        local b = n.kind == "agent" and blocks[n.pane]
        if b and b.command == COMMAND and n.surface and not n.stale
            and n.state ~= "exited" and n.state ~= "failed" then
            n.chat = true
        end
    end
    track(cx, board, blocks)
    mark(board)
end

local function originKey(board, t)
    if not t or t.lost then return nil end
    local n = agentNode(board, t.pane)
    return n and n.key
end

local function model(board)
    if not board.localHost then return nil end
    if S.session ~= board.session then reset(board.session, board.root, board.focused) end
    local t = S.target
    local phase, err, canSend, canInterrupt = "draft", nil, false, false
    if not t then
        canSend = S.root ~= nil
        if not S.root then err = NO_ROOT end
    elseif t.lost then
        phase, err = "unavailable", if t.unknown then UNKNOWN else LOST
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
        canInterrupt = t.echoed == true and not t.stopping
    elseif t.state == "waiting_input" then
        phase = "waiting"
    elseif t.state == "idle" then
        phase, canSend = "ready", t.surface ~= nil
    elseif t.state == "exited" then
        phase = "exited"
    else
        phase = "unavailable"
    end
    if S.locked then canSend, canInterrupt = false, false end
    local key = draftKey(t)
    return {
        draftKey = key,
        more = S.more and t ~= nil and not t.lost, first = S.first,
        token = S.token, visible = S.visible, pane = t and t.pane, root = if t then t.cwd else S.root,
        model = t and t.model and (clip(t.model, 100)), phase = phase, messages = S.messages,
        partial = S.partial or nil, error = S.error or err, canSend = canSend,
        canInterrupt = canInterrupt, pending = t and t.pending, accepted = S.accepted,
        rejected = S.rejected, origin = originKey(board, t),
        prepared = t and not t.lost and t.prepared or nil,
        effort = t and not t.lost and t.effort or nil,
    }
end

-- Every explicit send consumes its token: accepted or rejected, never both.
local function accept()
    S.consumed[S.token] = true
    S.accepted, S.token = S.token, newToken()
end

local function reject()
    S.consumed[S.token] = true
    S.rejected, S.token = S.token, newToken()
end

-- Rebinds a conversation switched away from only if its exact binding holds;
-- its prompt and stop eligibility come back with it.
local function restore(cx, t, node)
    local block, id = fresh(cx, t)
    if not block then return false end
    -- A prepared block's first surface is no evidence: `confirm` binds it.
    if not t.prepared then t.surface = id end
    t.stale = nil
    observe(t, block, node)
    if block.state == "working" then t.sawWorking = true else endTurn(t) end
    S.target = t
    local window
    if not (t.pending and t.unknown and retire(cx, t, block)) then window = reload(cx, t, block) end
    -- A turn someone else started meanwhile is not this chat's to stop.
    if t.echoed and not (window and ownsTurn(t, window)) then t.echoed, t.stopping = nil, nil end
    return true
end

local function select(cx, board, key)
    local t = S.target
    -- Selecting the shown chat again resumes it.
    if t and not t.lost and originKey(board, t) == key then
        if t.stale or #S.messages == 0 then reload(cx, t, nil) end
        return
    end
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
        if node.chat and restore(cx, held, node) then return end
    end
    t = { pane = node and node.pane, session = board.session, surface = node and node.surface }
    S.target = t
    local block, id
    if node and node.chat and t.surface then block, id = fresh(cx, t) end
    if not block then
        t.lost = true
        S.error = SELECT_FAILED
        return
    end
    t.cwd, t.model, t.surface, t.observed = block.cwd, str(block.model), id, true
    local c = composer(cx, t.pane, id)
    t.effort = c and c.effort
    observe(t, block, node)
    t.sawWorking = block.state == "working" or nil
    reload(cx, t, block)
end

-- The new conversation's folder must still be the focused local pane's cwd.
-- Returns that folder and the focused pane as read.
local function focusedRoot(cx, host)
    local p = scope.focused(cx)
    if not p or not scope.hosts(host, p.pane) then return nil end
    return str(p.cwd), p
end

-- The settings sheet needs this target as it is: fresh, idle, holding
-- nothing, its inline surface free and its composer sendable and empty.
-- Returns its pane, surface, editor and model chip ids; else nil and why,
-- or nil, nil and true while a block started for the sheet is still coming
-- up: its surface is bound only once all of this holds, never the first
-- one seen. No target at all is nil, nil, false: the caller may prepare one.
local function base(cx)
    local t = S.target
    if not t then return nil, nil, false end
    if t.lost then return nil, (if t.unknown then UNKNOWN else LOST), false end
    if t.pending then return nil, HELD, false end
    local starting = t.prepared and not t.surface
    local block, id, mode = fresh(cx, t)
    if not block then
        if starting then return nil, nil, true end
        lose(t)
        return nil, LOST, false
    end
    local c, why = sendable(cx, t.pane, block, id, mode, NOT_IDLE)
    if not c then
        if starting and not str(block.delivery_error) then return nil, nil, true end
        return nil, why, false
    end
    if c.incomplete then return nil, NOT_SENDABLE, false end
    if c.redirected then return nil, "원본 OMP에서 기본 대화 입력창으로 돌아와 주세요.", false end
    t.surface, t.model, t.effort = id, t.model or str(block.model), c.effort or t.effort
    observe(t, block, nil)
    return { pane = t.pane, surface = id, prepared = t.prepared == true, editor = c.editor,
        switch = if c.switches == 1 then c.switch else nil }
end

-- Before each settings event: the held target's exact binding (session,
-- local tabbed pane, command, folder) on the surface the sheet just read,
-- idle with no delivery error. Returns true, else nil and why.
local function guard(cx, surface)
    local t = S.target
    if not t or t.lost or t.pane ~= S.hold then return nil, LOST end
    local block = fresh(cx, t, surface)
    if not block then return nil, LOST end
    if not idle(block) then return nil, NOT_IDLE end
    return true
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
local function preparedCount(cx)
    local live, here, count = {}, {}, 0
    for _, b in ipairs(cx.agents:list()) do
        if b.state ~= "exited" then live[b.pane] = true end
    end
    for _, p in ipairs(cx.session:panes()) do here[p.pane] = true end
    for pane in S.prepared do
        if live[pane] and here[pane] then count += 1 else S.prepared[pane] = nil end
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
    if preparedCount(cx) >= MAX_PREPARED then return nil, PREPARED_FULL end
    local okCommand, command = pcall(cx.settings.get, cx.settings, "agent_command")
    if not okCommand or command ~= COMMAND then return nil, NOT_OMP end
    local okPlacement, placement = pcall(cx.settings.get, cx.settings, "agent_placement")
    if not okPlacement or placement == "replace_if_alone" then return nil, REPLACES end
    -- Tern deals a new agent onto a Workplane holding the focus instead.
    local tab = focused.tab
    local before = {}
    for _, p in ipairs(cx.session:panes()) do
        before[p.pane] = true
        if p.kind == "workplane" and (p.pane == focused.pane or (tab and p.tab == tab)) then return nil, WORKPLANE end
    end
    if not pcall(cx.command, cx, "new_agent_block") then return nil, LAUNCH_FAILED end
    S.launch = { before = before, at = tern.now(), root = S.root, session = current.id, draft = S.draft }
    return adopt(cx)
end

-- Settings and Live both open from a checked, empty composer. A slow launch
-- may only be adopted, never repeated by a timer.
local function openBase(cx, sheet)
    local info, err, waiting = base(cx)
    if info or err or waiting then return info, err, waiting end
    local status
    if sheet.launched then
        status, err = adopt(cx)
    else
        sheet.launched = true
        status, err = prepare(cx, sheet.session)
    end
    if status ~= "bound" then return nil, err, status == "wait" end
    return base(cx)
end

-- Dictation must never prepare a chat or touch an original editor.
local function canCapture(cx, session)
    if S.target then
        local info, err = base(cx)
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
    if not t or t.lost or t.pane ~= call.pane or t.surface ~= call.surface or t.session ~= call.session then return end
    local block, id, mode = fresh(cx, t)
    if not block or mode ~= "inline" or block.state == "exited" then return end
    local tree = cx.session:surface(t.pane, {root = "dock", nodes = 320, depth = 20, max_chars = 1024})
    if tree and inline(tree.surface, id) then return tree.main end
end

local function afterLive(cx, call)
    local t = S.target
    if not t or t.pane ~= call.pane or t.surface ~= call.surface or t.session ~= call.session then return end
    S.prepared[t.pane], t.prepared = nil, nil
    reload(cx, t, nil)
end

-- Sets S.error and returns false when nothing was sent.
local function send(cx, board, value)
    local text = outgoing(value)
    if not text then S.error = BAD_TEXT; return false end
    -- Never put an audio toggle in Tern's regular prompt queue.
    if input.liveCommand(text) then S.error = "마이크 버튼에서 안내를 확인한 뒤 Live를 시작해 주세요."; return false end
    local t = S.target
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
        S.target = {
            pane = pane, session = current.id, cwd = S.root, pending = text, want = trim(text),
            before = {}, sentAt = tern.now(), inherit = takeNewKey(),
        }
        return true
    end
    if t.lost then S.error = LOST; return false end
    if t.pending then S.error = HELD; return false end
    local block, id, mode = fresh(cx, t)
    -- A send ends any change window the sheet left open, adopted or not.
    settleModel(t)
    if not block then lose(t); S.error = LOST; return false end
    local c, why = sendable(cx, t.pane, block, id, mode, NOT_READY)
    if not c then S.error = why; return false end
    t.effort = c.effort or t.effort
    local before = read(cx, t.pane, ECHO)
    if not before then S.error = NO_HISTORY; return false end
    if not pcall(cx.agents.ask, cx.agents, t.pane, text) then S.error = ASK_FAILED; return false end
    t.surface, t.state, t.prepared = id, block.state, nil
    S.prepared[t.pane] = nil
    t.pending, t.want, t.before, t.sentAt = text, trim(text), before, tern.now()
    t.lastSeen, t.unknown, t.delivery = str(block.last_message), nil, nil
    endTurn(t)
    return true
end

local function interrupt(cx)
    local t = S.target
    if not t or t.lost or t.pending or not t.echoed or t.stopping then S.error = NO_STOP; return end
    local block = fresh(cx, t)
    if not block then lose(t); S.error = LOST; return end
    if block.state ~= "working" or str(block.delivery_error) then S.error = NO_STOP; return end
    local window = read(cx, t.pane, HISTORY)
    if not (window and ownsTurn(t, window)) then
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

-- Returns true for a chat event; the caller publishes once afterwards.
local function handle(cx, board, key, ev, value)
    local own = key == "chat" and (ev == "new" or ev == "select" or ev == "show" or ev == "hide")
    if not own and ev ~= "send" and ev ~= "interrupt" and ev ~= "older" then return false end
    if not board.localHost then return true end
    if S.session ~= board.session then reset(board.session, board.root, board.focused) end
    S.error = nil
    if ev == "hide" then
        S.visible = false
        return true
    end
    -- Nothing reaches or replaces the agent while the settings sheet is open.
    if S.locked and ev ~= "show" then
        S.error = LOCKED
        if ev == "send" and key == S.token then reject() end
        return true
    end
    if not own then
        -- A consumed token repeats an already answered send: ignore it.
        if key ~= S.token then
            if not S.consumed[key] then S.error = STALE end
            return true
        end
        S.visible = true
        if ev == "older" then
            older(cx)
        elseif ev == "interrupt" then
            interrupt(cx)
        elseif send(cx, board, value) then
            accept()
        else
            reject()
        end
        return true
    end
    S.visible = true
    if ev == "show" then
        local t = S.target
        if t and not t.lost and not (t.pending and t.unknown and retire(cx, t))
            and (t.stale or t.pending or #S.messages == 0) then
            reload(cx, t, nil)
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
            or t.state == "working" or t.observed ~= true)
end

local function hide()
    S.visible = false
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
    local c = composer(cx, t.pane, id)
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
    release = release, notice = notice, locked = locked, project = project,
}
