-- A window owns one ephemeral board. Neither the model nor drafts are saved
-- into Tern's daemon, the agent's transcript or a project file.
local activity = require("./activity")
local briefing = require("./briefing")
local chat = require("./chat")
local desktop = require("./desktop")
local files = require("./files")
local picker = require("./picker_session")
local projects = require("./projects")
local projection = require("./projection")
local identity = require("./result_identity")
local scope = require("./scope")
local voice = require("./voice")
local mount = "workspace"
local board, roots, pending, urgent, reader, readingRoot, readingSession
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
    briefing.hide()
    roots = nil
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

local function nodeAt(key)
    for _, n in board.nodes do
        if n.key == key then return n end
    end
end

-- Only the active node with the same source and an observed reply backs the
-- result sheet's rich view; never its parent or a review preview.
local function projectResult(leaves)
    board.resultKey = nil
    if not resultTarget then return leaves end
    local node = nodeAt(resultTarget.key)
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
    board.reservation = if board.localHost then picker.reservation(board.chat) else nil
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
        if activated ~= nil and changed ~= nil then
            resultTarget = nil
            briefing.hide()
        end
        activated = changed
    end
    board.nativeLeaves = projectResult(board.nativeLeaves)
    board.closeRequest = if closeRequests > 0 then closeRequests else nil
    desktop.project(board)
    briefing.project(board, roots)
end

local function publish(briefEvent)
    if not board then releaseUnpinned(); return end
    decorate()
    if briefEvent then briefing.handle(board, briefEvent) end
    tern.ui.update(mount, board)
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
local function snapshot(cx, priority)
    local fresh, here, byPane = projection.collect(cx, priority or chat.pane(), board)
    roots = byPane
    fresh.shortcut, fresh.sendShortcut = shortcut, sendShortcut
    projects.update(cx, fresh, here)
    chat.update(cx, fresh, here, voice.model() ~= nil, voice.observedCall())
    desktop.observeBlocks(fresh, here and here.blocks)
    if reader and (not fresh.localHost or fresh.session ~= readingSession or fresh.root ~= readingRoot) then
        disconnect()
        fresh.notice = changedFolder
    end
    return fresh, here
end

local function finishRefresh(cx, here, briefEvent)
    if not voice.model() and not next(paused) then picker.update(cx, here) end
    publish(briefEvent)
    if board.working or board.unread or (here and here.pendingActivity) or chat.busy() or picker.pending() then
        schedule(900)
    elseif pending and not urgent and not board.error then
        -- An explicit refresh already settled the work behind this poll.
        stopTimer()
    end
end

refresh = function(cx, briefEvent)
    local here
    board, here = snapshot(cx)
    finishRefresh(cx, here, briefEvent)
end

local function notice(message)
    board.notice = message
    publish()
end

-- Deliberate access to the original pane (approvals, diagnostics). Look up
-- the owning pane again after the click, not the pane in the same position
-- in the next snapshot. No key injection, send, resume or clipboard.
local function enter(cx, key, setup)
    local chosen, original = nodeAt(key)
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
    local fresh = projection.collect(cx, chosen.pane, board)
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
                and n.model == original.model and (setup or (n.surface and not n.cached and not n.unread)) then
                matched = true
            end
        end
        for _, row in fresh.nodes do
            if matched and row.key == key and row.state ~= 'exited' and not row.stale
                and (setup or not (row.unread or row.cached)) then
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
    local n = nodeAt(key)
    resultTarget = n and { key = key, pane = n.pane, kind = n.kind, source = n.source }
end

-- A stable pane key alone does not identify a turn or its evidence.
local function sameResult(old, n)
    if not old or not n or old.stale or n.stale or n.unread or n.cached
        or old.name ~= n.name or old.title ~= n.title or old.delivery ~= n.delivery
        or old.partial ~= n.partial or not identity.sameNode(old, n) then return false end
    -- Elapsed time changes on every read. Command boundaries below
    -- invalidate the old row even when an identical command restarts.
    if n.kind == 'terminal' and n.state == 'working' then return old.state == 'working' end
    return (n.source or n.kind == 'terminal') and identity.matches(old, n)
end

-- A review search reads the board once, without resuming polling or
-- applying a model reservation. Only a verified selection leaves review.
local function reviewNavigation(cx, op, value)
    local selected = op == 'select' and nodeAt(value)
    local here
    board, here = snapshot(cx, selected and selected.pane)
    if reader then
        if op == 'select' and sameResult(selected, nodeAt(value)) then
            releaseUnpinned()
            chooseResult(value)
            board.reviewResult = value
        else
            board.reviewing = true
            if op == 'search' then board.reviewSearch = value
            else board.notice = '작업이 바뀌었거나 최신 상태를 확인하지 못했어요. 다시 선택해 주세요.' end
            publish()
            return
        end
    end
    finishRefresh(cx, here)
end

local function projectRefresh(cx)
    if not board.reviewing then refresh(cx); return end
    local changed, here = board.projects.changed
    board, here = snapshot(cx)
    if reader and board.projects.changed == changed then
        -- A cancelled chooser or an invalid path keeps the exact preview.
        board.reviewing = true
        publish()
        return
    end
    releaseUnpinned()
    finishRefresh(cx, here)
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
        if reader and (reader.snap.disconnected or readingRoot ~= value) then disconnect() end
        board.reviewing = true
        if not reader then
            readingRoot, readingSession = value, here.session
            reader = files.open(value, publish)
        end
    elseif op == 'leave' then
        releaseUnpinned()
        refresh(cx)
        return
    elseif reader and board.reviewing and not reader.snap.busy then
        if op == 'search' or op == 'select' then
            if not next(paused) and not board.projects.busy then reviewNavigation(cx, op, value) end
            return
        end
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

-- The replica already has the board during a voice gesture. Send only the
-- sheet unless its owner, visibility or the pending call changed.
local function voiceChanged(view, cx, hadNotice)
    if not board then return end
    if not view or view.phase == 'setup' then refresh(cx)
    elseif hadNotice or board.voice ~= view or board.livePending ~= voice.pending() then publish()
    else tern.ui.update(mount, {voiceDelta = view}) end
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
        if board.localHost then
            activity.changed()
            schedule(250)
        end
        return
    end
    -- Only decides how the command leaves; the model and notice stay.
    if ev.key == 'workspace' and ev.ev == 'dirty' then
        dirty = ev.value == '1'
        return
    end
    local hadNotice = board.notice ~= nil
    board.notice = nil
    if ev.ev == 'brief-start' or ev.ev == 'brief-stop' then
        local brief = board.brief
        if not brief or brief.token ~= ev.key then return end
        if ev.ev == 'brief-stop' then
            -- Leaving home also sends a stop in case start was still in flight.
            if brief.phase == 'speaking' then publish(ev)
            elseif hadNotice then publish() end
        elseif not brief.speaking and not board.reviewing and not next(paused) then refresh(cx, ev) end
        return
    end
    if voice.handle(cx, board, ev) then
        voiceChanged(voice.model(), cx, hadNotice)
        return
    end
    if voice.model() and ev.ev ~= 'attachments-seen' then return end
    if picker.handle(cx, board, ev.key, ev.ev, ev.value) then
        if picker.active() then publish() else refresh(cx) end
        return
    end
    if ev.ev == 'close' then close()
    elseif ev.ev == 'refresh' then
        if not board.reviewing and not next(paused) and not picker.active() then refresh(cx) end
    elseif desktop.handle(ev, cx) then publish()
    elseif ev.ev == 'result' then
        chooseResult(ev.key)
        publish()
    elseif ev.key == 'projects' then
        projects.handle(cx, board, ev.key, ev.ev, ev.value, projectRefresh)
        publish()
    -- Under an open sheet nothing reaches the original panes or files.
    elseif picker.active() and (ev.ev == 'join' or ev.key == 'review') then publish()
    elseif ev.ev == 'join' then enter(cx, ev.key, ev.value == 'setup')
    elseif ev.key == 'review' then review(cx, ev.ev, ev.value)
    elseif chat.handle(cx, board, ev.key, ev.ev, ev.value) then
        if ev.ev == 'recheck' and not board.reviewing and not next(paused) then refresh(cx) else publish() end
        if chat.busy() or picker.pending() then schedule(250) end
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
briefing.bind(publish)
voice.bind(voiceChanged)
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
        /* OMP's approval belongs to the pane, not to a specific tool id.
           Keep the command and choices intact; don't time it as running. */
        @scope (#panel .tn-pane:has(.sf-col[data-role="omp.approval"]:not(.sf-hidden))) {
            :scope .sf-work-head.working .sf-work-label {
                font-size: 0 !important;
                animation: none !important;
            }
            :scope .sf-work-head.working .sf-work-label::before {
                content: "작업 내역";
                font: 500 13px/1.4 var(--sans);
                color: var(--t2);
            }
            :scope .sf-row[data-role="omp.approval.bar"]::before {
                content: "승인 대기";
                flex: none;
                font: 600 12px/1 var(--sans);
                color: var(--t1);
            }
            :scope .sf-row[data-role="omp.working"] > :is(.sf-spinner, [data-role="omp.working.sep"], [data-role="omp.working.label"]),
            :scope .sf-tool.st-running > .sf-tool-head .sf-tool-time,
            :scope .sf-tool.st-running [data-role="omp.run.state"][data-tone="pending"],
            :scope .sf-tool.st-running [data-role="omp.run.state"][data-tone="pending"] + [data-role="omp.run.time"] {
                display: none !important;
            }
            :scope .sf-tool.st-running > .sf-tool-head > .sf-tool-ic {
                color: var(--t3) !important;
            }
            :scope .sf-tool.st-running > .sf-tool-head > .sf-tool-ic .ico {
                animation: none !important;
            }
        }
        @scope (html:has(.plugin-mount[data-plugin="cataly"][data-mount="workspace"])) {
            :scope.csd .csd-ctl { top: 19px !important; right: 12px !important; left: auto !important; }
            :scope.csd .halo .bar { padding-right: 106px !important; }
            :scope:is(.csd-tl, .tl-sys) .halo .brand { padding-top: 10px; }
            /* Skip compositing behind the opaque workspace without reflowing
               panes. Native web views and plugin surfaces need their own visibility. */
            :scope #tabbar .tb-tabs,
            :scope #sidebar .tn-vt,
            :scope #panel > .tn-stage > .tn-pane:not(.off):has(> .tn-body > .tv):not(:has(.sf-web, .kit-web-page, .plugin-mount)) {
                opacity: 0;
            }
            /* Transparency alone doesn't stop these loops. Unmounting restores
               Tern's own motion policy, including reduced motion. */
            :scope #tabbar .tt.working .nm,
            :scope #sidebar .tn-vt .nav-row.working .lbl,
            :scope :is(#tabbar, #sidebar) .tn-face[data-st="working"]:not([data-still]),
            :scope :is(#tabbar, #sidebar) .tn-dk-c[data-st="working"]:not([data-still])::before,
            :scope :is(#tabbar, #sidebar) .tn-dk-c[data-st="working"]:not([data-still])::after,
            :scope #panel :is(.sf-editor, .sf-input).focused .sf-caret,
            :scope #panel .sf-md .md.streaming > :is(p, h1, h2, h3, h4):last-child::after,
            :scope #panel .sf-md .md.streaming > :is(ul, ol):last-child > li:last-child > .li-t::after,
            :scope #panel .sf-shell.sv-stream .sf-shell-visual > .sf-shell-row:last-child .sf-shell-t::after {
                animation-play-state: paused !important;
            }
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
    local command = name == 'command_started' or name == 'command_finished'
    tern.on(name, function(ev, cx)
        local changed = live and desktop.observe(name, ev, cx)
        if not (reader or board) then return end
        -- A frozen terminal entry belongs to one invocation. Invalidate it
        -- without retaining private command lines or resuming board polling.
        if command and board and board.reviewing then
            for _, n in board.nodes do
                if n.kind == 'terminal' and n.pane == ev.pane then n.stale = true; break end
            end
        end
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
        elseif board then
            if name == 'title' or name == 'agent_finished' or name == 'agent_state' then
                activity.changed(ev.pane)
            end
            if not board.reviewing then
                if scopeEvent and voice.model() then voice.check(cx, false) end
                schedule(250)
            end
        end
        -- Review and paused polling keep their board; only the count moves.
        if changed and board and (board.reviewing or next(paused)) then publish() end
    end)
end
