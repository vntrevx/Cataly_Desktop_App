-- A window owns one ephemeral board. Neither the model nor drafts are saved
-- into Tern's daemon, the agent's transcript or a project file.
local activity = require("./activity")
local chat = require("./chat")
local desktop = require("./desktop")
local files = require("./files")
local picker = require("./picker_session")
local projects = require("./projects")
local scope = require("./scope")
local voice = require("./voice")
local mount = "workspace"
local board, pending, urgent, reader, readingRoot, readingSession
local paused = {}
-- What the user chose in this window, kept across board refreshes: the
-- result sheet's node, a review excerpt with the view it came from, how
-- often the Cataly command asked to leave while unsent work was shown
-- (`dirty`, as the UI reports it) and the last project activation seen.
local resultTarget, excerpt, excerptScope, excerptSerial, closeRequests = nil, nil, nil, 0, 0
local dirty, activated = false, nil
-- A reason the last mount ended without the user's choice, shown once on
-- the next mount in this VM. Never saved.
local carried
local MAX_EXCERPT = 3072
local REVIEW_STALE = '표시된 파일이 바뀌었거나 아직 불러오는 중이에요. 다시 확인해 주세요.'
local NOT_TEXT = '이 파일은 텍스트로 발췌할 수 없어요.'
local PROJECT_LOCKED = '파일 검토나 모델 설정을 닫은 뒤 폴더를 열 수 있어요.'
local LOST_DRAFT = '작업 공간이 닫히면서 보내지 않은 초안과 첨부가 사라졌어요. 저장하지 않았어요.'
local LOST_SESSION = '세션이 바뀌어 작업 공간을 닫았어요. 보내지 않은 초안과 첨부는 저장하지 않았어요.'
local LOST_PIN = '작업 폴더가 바뀌어 고정한 파일 비교를 해제했어요.'
local UNRESOLVED = '보낸 요청이 아직 확인되지 않아 원본으로 이동하지 않았어요. 확인된 뒤 다시 시도해 주세요.'
local NOT_FOCUSED = '원본 작업으로 이동하지 못했어요. 다시 선택해 주세요.'
local mac = tern.runtime.os == 'macos'
local shortcut = if mac then '⌘⌥Y' else 'Alt+Shift+Y'
local sendShortcut = if mac then '⌘ Enter' else 'Ctrl + Enter'

local function stopTimer()
    if pending then pending:cancel(); pending, urgent = nil, false end
end

local function disconnect()
    if reader then reader:close() end
    reader, readingRoot, readingSession = nil, nil, nil
end

-- A baseline belongs to the window and its project, not to the modal. Keep
-- just that host connection while the user works in the original agent pane.
local function releaseUnpinned()
    if not reader then return end
    local state = reader.snap
    if not state.pin or state.disconnected then disconnect() end
end

-- The chat target, any unsettled prompt and an open settings sheet outlive
-- the modal; the sheet stops reading until it shows again.
local function hide()
    stopTimer()
    voice.hide()
    releaseUnpinned()
    activity.clear()
    chat.hide()
    picker.hide()
    projects.hide()
    desktop.reset()
    resultTarget, excerpt, excerptScope = nil, nil, nil
    dirty, activated, closeRequests = false, nil, 0
    board = nil
end

-- Unsent work the UI reported or attachment work it may not have seen yet.
local function unsent()
    return dirty or desktop.staged()
end

local function close()
    hide()
    tern.ui.unmount(mount)
end

-- Only the active node with the same source and an observed reply backs the
-- result sheet's rich view; never its parent or a review preview.
local function projectResult(leaves)
    board.resultKey = nil
    if not resultTarget then return leaves end
    local node
    for _, n in board.nodes do
        if n.key == resultTarget.key then node = n; break end
    end
    if not node or node.pane ~= resultTarget.pane or node.kind ~= resultTarget.kind
        or node.source ~= resultTarget.source then
        resultTarget = nil
    elseif not board.reviewing and type(node.reply) == 'string' and node.reply ~= '' then
        board.resultKey = node.key
        leaves = leaves or {}
        leaves.result = { kind = 'markdown', text = node.reply }
    end
    return leaves
end

-- Fills the model from window state only; no host or file reads.
local function decorate()
    board.paused = next(paused) ~= nil
    board.nativeLeaves = nil
    board.chat = chat.model(board)
    board.voice, board.livePending = voice.model(), voice.pending()
    board.liveOrigin = voice.origin(board)
    board.picker = if board.localHost then picker.model() else nil
    board.files = if reader then reader.snap else nil
    local file = board.files and board.files.view
    if board.files and not board.reviewing then
        board.files = { pin = board.files.pin }
    elseif file then
        -- Keep the worker's text private; only the native leaf receives it.
        board.files = table.clone(board.files)
        board.files.view = { path = file.path, bytes = #file.text, offset = file.offset, total = file.total, diff = file.diff }
        if file.text ~= '' then
            board.nativeLeaves = { preview = { kind = if file.diff then 'diff' else 'code', text = file.text } }
        end
    end
    -- An excerpt belongs to the exact view it was cut from.
    if excerpt and not (board.reviewing and file and excerptScope.session == board.session
        and excerptScope.root == readingRoot and excerptScope.source == file.text and excerpt.path == file.path
        and excerpt.offset == file.offset and excerpt.diff == (file.diff == true)) then
        excerpt, excerptScope = nil, nil
    end
    board.reviewExcerpt = excerpt
    -- A deliberately opened folder starts at its fresh composer.
    local changed = board.projects and board.projects.changed
    if changed ~= activated then
        if activated ~= nil and changed ~= nil then resultTarget = nil end
        activated = changed
    end
    board.nativeLeaves = projectResult(board.nativeLeaves)
    board.closeRequest = if closeRequests > 0 then closeRequests else nil
    desktop.project(board)
end

local function publish()
    if not board then releaseUnpinned(); return end
    decorate()
    tern.ui.update(mount, board)
end

-- While OMP shows its own settings screens for the open sheet, the chat's
-- pane keeps its last projection and base surface: the same keys, model and
-- tasks, never a new conversation.
local function keepHeld(data, old)
    local pane, surface = picker.held()
    if not pane then return end
    local agent
    for _, node in data.nodes do
        if node.kind == 'agent' and node.pane == pane then agent = node; break end
    end
    if not agent or agent.surface == surface then return end
    agent.surface = surface
    local prev = old[agent.id]
    if not prev then return end
    agent.name, agent.title, agent.prompt, agent.reply = prev.name, prev.title, prev.prompt, prev.reply
    agent.events, agent.tools, agent.model = prev.events, prev.tools, agent.model or prev.model
    agent.gap = prev.gap
    if agent.gap then agent.partial = true end
    local nodes, placed = {}, false
    local function place()
        placed = true
        for _, node in board.nodes do
            if node.kind == 'task' and node.pane == pane then nodes[#nodes + 1] = table.clone(node) end
        end
    end
    for _, node in data.nodes do
        if not placed and node.kind == 'terminal' then place() end
        if not (node.kind == 'task' and node.pane == pane) then nodes[#nodes + 1] = node end
    end
    if not placed then place() end
    data.nodes = nodes
end

-- Stable UI keys, even when the host reorders its tabs. Never expose a
-- transcript ID as a DOM key, command name, selector or path.
-- Returns the board model and, apart from it, the agent blocks by pane and
-- the session view (scope.view) they were read from.
local function collect(cx, priority)
    local ok, data, here = pcall(activity.snapshot, cx, priority)
    if not ok then
        return { nodes = {}, name = "Tern", error = "작업 정보를 읽지 못했어요. 새로고침해 주세요." }
    end
    local blocks = data.blocks
    data.blocks = nil
    local old, keys, owners, rank = {}, {}, {}, -1
    data.serial = if board then board.serial or 0 else 0
    if board and board.session == data.session then
        for _, node in board.nodes do old[node.id] = node end
        keepHeld(data, old)
    end
    for _, node in data.nodes do
        local prev = old[node.id]
        if node.kind == 'agent' then owners[node.pane] = node end
        -- A restarted agent can reuse a pane and the same task names.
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
        -- Preserve a tie so sampling order cannot steal an explicit selection.
        if node.unread then data.unread = true end
        local score = if node.stale then 0 elseif node.state == 'waiting' then 8
            elseif node.state == 'working' then (if node.kind == 'task' then 6 else 4)
            elseif node.kind == 'agent' then 2 else 0
        if node.state == 'working' and not node.stale then data.working = true end
        if node.pane == data.focused then score += .25 end
        if board and board.focus == node.key then score += .5 end
        if score > rank then rank, data.focus = score, node.key end
    end
    data.shortcut = shortcut
    data.sendShortcut = sendShortcut
    data.checked = os.date('%H:%M:%S')
    return data, blocks, here
end

local refresh
local function schedule(ms)
    if not board or board.reviewing or next(paused) then return end
    if pending then
        if ms > 250 or urgent then return end
        stopTimer()
    end
    urgent = ms <= 250
    pending = tern.timer(ms, function(cx)
        pending, urgent = nil, false
        if board then refresh(cx) end
    end)
end

local changedFolder = '세션이나 작업 폴더가 바뀌어 파일 검토를 종료했어요.'

-- One session read per refresh: the projects and the sheet reuse the view
-- the board was built from, within this handler only.
local function snapshot(cx)
    local fresh, blocks, here = collect(cx, chat.pane())
    projects.update(cx, fresh, here)
    chat.update(cx, fresh, blocks)
    desktop.observeBlocks(fresh, blocks)
    if reader and (not fresh.localHost or fresh.session ~= readingSession or fresh.root ~= readingRoot) then
        disconnect()
        fresh.notice = changedFolder
    end
    return fresh, here
end

refresh = function(cx)
    local fresh, here = snapshot(cx)
    board = fresh
    picker.update(cx, here)
    publish()
    if fresh.working or fresh.unread or chat.busy() then schedule(900) end
end

local function notice(message)
    board.notice = message
    publish()
end

-- Deliberate access to the original pane (approvals, diagnostics). Look up
-- the owning pane again after the click, not the pane in the same position
-- in the next snapshot. No key injection, send, resume or clipboard.
local function enter(cx, key, setup)
    local chosen, original
    for _, n in board.nodes do if n.key == key then chosen = n; break end end
    if not chosen then return end
    -- An unresolved send to this owner stays here: never a second path to it.
    local c = board.chat
    local unresolved = c and c.pane == chosen.pane and (c.phase == 'queued' or c.phase == 'unconfirmed')
    for _, n in board.nodes do
        if n.pane == chosen.pane and n.delivery then unresolved = true end
        if n.kind == 'agent' and n.pane == chosen.pane and not original then original = n end
    end
    if unresolved then
        notice(UNRESOLVED)
        return
    end
    local fresh = collect(cx, chosen.pane)
    if setup then
        local target = chat.setup(cx)
        if not target or chosen.kind ~= 'agent' or target.session ~= board.session
            or target.pane ~= chosen.pane or target.surface ~= chosen.surface then
            refresh(cx)
            notice('OMP 설정 화면이 바뀌었어요. 원본으로 이동하거나 통화를 시작하지 않았어요.')
            return
        end
    end
    if fresh.localHost and fresh.session == board.session then
        local matched = chosen.kind == 'terminal'
        for _, n in fresh.nodes do
            if original and n.kind == 'agent' and n.pane == original.pane and n.surface == original.surface
                and n.model == original.model and (n.surface or chosen.kind == 'agent') then
                matched = true
            end
        end
        for _, row in fresh.nodes do
            if matched and row.key == key and row.state ~= 'exited' and not row.stale then
                local focused = pcall(function() cx.layout:focus(row.pane) end)
                local ok, now = pcall(cx.session.focused, cx.session)
                if not focused or not ok or now ~= row.pane then
                    refresh(cx)
                    notice(NOT_FOCUSED)
                    return
                end
                close()
                return
            end
        end
    end
    refresh(cx)
    notice('원본 작업을 찾지 못했어요. 다시 선택해 주세요.')
end

-- The file view the user sees right now, or nil while it changes or when
-- `value` (a path, or '' for the current one) names another file.
local function shown(value)
    if not (board.reviewing and reader and readingSession == board.session) then return nil end
    local state = reader.snap
    local view = state.view
    if state.busy or state.disconnected or not view or view.text == '' then return nil end
    if value ~= '' and value ~= view.path then return nil end
    return view
end

-- Copies the exact displayed preview, or exposes its first bytes as text the
-- user may select from. Nothing is sent to an agent.
local function capture(cx, op, value)
    local view = shown(value)
    if not view then
        board.notice = REVIEW_STALE
    elseif op == 'copy' then
        cx:copy(view.text)
        cx:toast('success', '표시된 내용을 복사했어요.')
    else
        local text, cut = view.text, nil
        if #text > MAX_EXCERPT then text, cut = scope.prefix(text, MAX_EXCERPT), true end
        if not utf8.len(text) then
            board.notice = NOT_TEXT
        else
            excerptSerial += 1
            excerpt = {
                id = excerptSerial, path = view.path, text = text, diff = view.diff == true,
                offset = view.offset, cut = cut,
            }
            excerptScope = { session = board.session, root = readingRoot, source = view.text }
        end
    end
    publish()
end

local function chooseResult(key)
    resultTarget = nil
    if key == 'workspace' then return end
    for _, n in board.nodes do
        if n.key == key then
            resultTarget = { key = key, pane = n.pane, kind = n.kind, source = n.source }
            return
        end
    end
end

local function review(cx, op, value)
    if op == 'copy' or op == 'excerpt' then
        capture(cx, op, value)
        return
    end
    if op == 'open' then
        if not board.localHost or not board.root or value ~= board.root then return end
        -- The session and focused folder only, read now: no board snapshot.
        local ok, here = pcall(scope.view, cx)
        if not ok or not here.localHost or here.session ~= board.session or here.root ~= value then
            refresh(cx)
            notice('작업 폴더가 바뀌었어요. 경로를 다시 확인해 주세요.')
            return
        end
        stopTimer()
        board.reviewing = true
        if not reader or reader.snap.disconnected or readingRoot ~= value then
            disconnect()
            readingRoot, readingSession = value, here.session
            reader = files.open(value, publish)
        end
    elseif op == 'leave' then
        releaseUnpinned()
        refresh(cx)
        return
    elseif reader and board.reviewing and not reader.snap.busy then
        local state = reader.snap
        local arg
        if op == 'up' then
            op, arg = 'list', string.match(state.dir, '^(.*)/[^/]+$') or ''
        elseif op == 'reload' then
            op, arg = 'list', state.dir
        elseif op == 'pick' then
            for _, entry in state.entries do
                local path = if state.dir == '' then entry.name else state.dir .. '/' .. entry.name
                if value == path then
                    op, arg = if entry.directory then 'list' else 'preview', path
                    break
                end
            end
            if not arg then return end
        elseif op == 'pin' then
            if not state.view or state.view.diff or value ~= state.view.path then return end
            arg = value
        elseif op ~= 'more' and op ~= 'next' and op ~= 'prev' and op ~= 'compare' and op ~= 'release' then
            return
        end
        local sent, reason = reader:request(op, arg)
        if not sent then board.notice = reason end
    end
    publish()
end

local function handle(ev, cx)
    if not board then return end
    if ev.key == 'workspace' and ev.ev == 'toggle-theme' then
        cx:command('toggle_appearance')
        return
    end
    -- A native hint that shown activity may have changed: at most one
    -- pending refresh, none during review or a paused budget. It never acts.
    if ev.key == 'workspace' and ev.ev == 'activity-changed' then
        if board.localHost then schedule(250) end
        return
    end
    -- Only decides how the command leaves; the model and notice stay.
    if ev.key == 'workspace' and ev.ev == 'dirty' then
        dirty = ev.value == '1'
        return
    end
    board.notice = nil
    if voice.handle(cx, board, ev) then
        if voice.model() then publish() else refresh(cx) end
        return
    end
    if voice.model() and ev.ev ~= 'attachments-seen' then return end
    if picker.handle(cx, board, ev.key, ev.ev, ev.value) then
        if picker.active() then publish() else refresh(cx) end
        return
    end
    if ev.ev == 'close' then close()
    elseif ev.ev == 'refresh' then refresh(cx)
    elseif desktop.handle(ev, cx) then publish()
    elseif ev.ev == 'result' then
        chooseResult(ev.key)
        publish()
    elseif ev.key == 'projects' then
        -- Cancelling a pending chooser is always allowed.
        if ev.ev ~= 'cancel' and (not board.localHost or board.reviewing or picker.active() or chat.locked()) then
            board.notice = PROJECT_LOCKED
        else
            projects.handle(cx, board, ev.key, ev.ev, ev.value, refresh)
        end
        publish()
    -- Under an open sheet nothing reaches the original panes or files.
    elseif picker.active() and (ev.ev == 'join' or ev.key == 'review') then publish()
    elseif ev.ev == 'join' then enter(cx, ev.key, ev.value == 'setup')
    elseif ev.key == 'review' then review(cx, ev.ev, ev.value)
    elseif chat.handle(cx, board, ev.key, ev.ev, ev.value) then
        publish()
        if chat.busy() then schedule(250) end
    end
end

-- While shown with unsent work, the command only asks the workspace to
-- leave: the UI confirms and sends 'workspace' 'close'.
local function show(cx)
    if board then
        if voice.model() then voice.dismiss(cx); publish(); return end
        if not unsent() then close(); return end
        closeRequests += 1
        publish()
        return
    end
    local here
    board, here = snapshot(cx)
    board.notice = carried or board.notice
    carried = nil
    picker.resume(cx, here)
    decorate()
    tern.ui.mount(mount, {
        slot = 'overlay.modal', model = board, event = handle,
        closed = function(reason, _, current)
            if reason == 'dismissed' and unsent() then carried = LOST_DRAFT end
            hide()
            if reason == 'failed' then
                disconnect()
                current:toast('error', 'Cataly 화면을 열지 못했어요.')
            end
        end,
    })
    if board.working or board.unread then schedule(900) end
end

desktop.bind(function() return board end, publish)
-- Meter ticks never collect the board or serialize the conversation.
voice.bind(function(view, cx)
    if board and cx and view.phase == 'setup' then refresh(cx)
    elseif board and board.voice == view then tern.ui.update(mount, {voiceDelta = view}) end
end)
picker.bind(function(cx)
    if not board then return end
    if picker.active() then publish() else refresh(cx) end
end)

tern.command({ id = 'show', title = 'Cataly 작업 공간', icon = 'layers', run = show,
    keys = { if mac then 'cmd+alt+y' else 'alt+shift+y' } })
if tern.getenv('CATALY_DESKTOP') == '1' then
    -- Reserve the corresponding side only while the workspace is visible.
    -- The native controls retain Tern's platform actions and close guard.
    tern.css('workspace-chrome', [[
        @scope (html:has(.plugin-mount[data-plugin="cataly"][data-mount="workspace"])) {
            :scope.csd .csd-ctl { top: 19px !important; right: 12px !important; left: auto !important; }
            :scope.csd .halo .bar { padding-right: 106px !important; }
            :scope:is(.csd-tl, .tl-sys) .halo .brand { padding-top: 10px; }
            @media (max-width: 820px) {
                :scope:is(.csd-tl, .tl-sys) .halo .bar { padding-left: 92px !important; }
            }
            @media (max-height: 680px) {
                :scope.csd .csd-ctl { top: 13px !important; }
            }
        }
    ]])
    tern.chrome.window_title(function(win) return 'Cataly  ·  ' .. win.space end)
    tern.chrome.status(function() return { { text = 'Cataly', icon = 'layers', command = 'plugin.cataly.show' } } end)
    tern.on('window_start', function(cx) if not board then show(cx) end end)
end
tern.on('unload', function()
    disconnect()
    hide()
end)
tern.on('budget', function(ev, cx)
    paused[ev.hook] = if ev.state == 'paused' then true else nil
    if board then
        stopTimer()
        if next(paused) then voice.check(cx, true) end
        if not next(paused) and not board.reviewing then refresh(cx) else publish() end
    end
end)
-- No polling while hidden. Revoke a pin on a project change even if the
-- user navigates away and back before reopening the board. `session` is
-- the current local session's id (scope.session) read by this handler.
local function inProject(cx, session)
    if readingSession ~= session then return false end
    local pane = scope.focused(cx)
    return pane ~= nil and pane.cwd == readingRoot
end

for _, name in { 'agent_state', 'agent_finished', 'pane_created', 'pane_closed', 'focus',
    'session_ended', 'command_started', 'command_finished', 'cwd', 'title' } do
    local scopeEvent = name == 'focus' or name == 'cwd' or name == 'session_ended' or name == 'pane_closed'
    local live = name == 'agent_state' or name == 'pane_closed'
    tern.on(name, function(ev, cx)
        local changed = live and desktop.observe(name, ev, cx)
        if not (reader or board) then return end
        local session = scope.session(cx)
        if reader and scopeEvent and not inProject(cx, session) then
            if not board and reader.snap.pin then carried = LOST_PIN end
            disconnect()
            cx:toast('info', changedFolder)
            if board and board.reviewing then refresh(cx) end
        end
        if board and (not session or board.session ~= session) then
            if unsent() then carried = LOST_SESSION end
            disconnect()
            close()
        elseif board and not board.reviewing then
            if scopeEvent and voice.model() then voice.check(cx, false) end
            schedule(250)
        end
        -- Review and paused polling keep their board; only the count moves.
        if changed and board and (board.reviewing or next(paused)) then publish() end
    end)
end
