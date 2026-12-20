-- A window owns one ephemeral board. Neither the model nor drafts are saved
-- into Tern's daemon, the agent's transcript or a project file.
local activity = require("./activity")
local chat = require("./chat")
local files = require("./files")
local picker = require("./picker_session")
local mount = "workspace"
local board, pending, urgent, reader, readingRoot, readingSession
local paused = {}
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
    local state = reader:state()
    if not state.pin or state.disconnected then disconnect() end
end

-- The chat target, any unsettled prompt and an open settings sheet outlive
-- the modal; the sheet stops reading until it shows again.
local function hide()
    stopTimer()
    releaseUnpinned()
    activity.clear()
    chat.hide()
    picker.hide()
    board = nil
end

local function close()
    hide()
    tern.ui.unmount(mount)
end

local function publish()
    if not board then releaseUnpinned(); return end
    board.paused = next(paused) ~= nil
    board.nativeLeaves = nil
    board.chat = chat.model(board)
    board.picker = if board.localHost then picker.model() else nil
    board.files = if reader then reader:state() else nil
    local file = board.files and board.files.view
    if board.files and not board.reviewing then
        board.files = { pin = board.files.pin }
    elseif file then
        board.files.view = { path = file.path, bytes = #file.text, offset = file.offset, total = file.total, diff = file.diff }
        if file.text ~= '' then
            board.nativeLeaves = { preview = { kind = if file.diff then 'diff' else 'code', text = file.text } }
        end
    end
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
-- Returns the board model and, apart from it, the agent blocks by pane.
local function collect(cx, priority)
    local ok, data = pcall(activity.snapshot, cx, priority)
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
    return data, blocks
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

local function snapshot(cx)
    local fresh, blocks = collect(cx, chat.pane())
    chat.update(cx, fresh, blocks)
    if reader then
        if not fresh.localHost or fresh.session ~= readingSession or fresh.root ~= readingRoot then
            disconnect()
            fresh.notice = changedFolder
        else
            fresh.files = { pin = reader:state().pin }
        end
    end
    return fresh
end

refresh = function(cx)
    local fresh = snapshot(cx)
    board = fresh
    picker.update(cx)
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
local function enter(cx, key)
    local chosen, original
    for _, n in board.nodes do if n.key == key then chosen = n; break end end
    if not chosen then return end
    for _, n in board.nodes do
        if n.kind == 'agent' and n.pane == chosen.pane then original = n; break end
    end
    local fresh = collect(cx, chosen.pane)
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
                if not focused then break end
                close()
                return
            end
        end
    end
    refresh(cx)
    notice('원본 작업을 찾지 못했어요. 다시 선택해 주세요.')
end

local function review(cx, op, value)
    if op == 'open' then
        if not board.localHost or not board.root or value ~= board.root then return end
        local fresh = collect(cx)
        if not fresh.localHost or fresh.session ~= board.session or fresh.root ~= value then
            refresh(cx)
            notice('작업 폴더가 바뀌었어요. 경로를 다시 확인해 주세요.')
            return
        end
        stopTimer()
        board.reviewing = true
        if not reader or reader:state().disconnected or readingRoot ~= value then
            disconnect()
            readingRoot, readingSession = value, fresh.session
            reader = files.open(value, publish)
        end
    elseif op == 'leave' then
        releaseUnpinned()
        refresh(cx)
        return
    elseif reader and board.reviewing and not reader:state().busy then
        local state = reader:state()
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
    board.notice = nil
    if picker.handle(cx, board, ev.key, ev.ev, ev.value) then
        if picker.active() then publish() else refresh(cx) end
        return
    end
    if ev.ev == 'close' then close()
    elseif ev.ev == 'refresh' then refresh(cx)
    -- Under an open sheet nothing reaches the original panes or files.
    elseif picker.active() and (ev.ev == 'join' or ev.key == 'review') then publish()
    elseif ev.ev == 'join' then enter(cx, ev.key)
    elseif ev.key == 'review' then review(cx, ev.ev, ev.value)
    elseif chat.handle(cx, board, ev.key, ev.ev, ev.value) then
        publish()
        if chat.busy() then schedule(250) end
    end
end

local function show(cx)
    if board then close(); return end
    board = snapshot(cx)
    picker.resume(cx)
    board.paused = next(paused) ~= nil
    board.picker = if board.localHost then picker.model() else nil
    tern.ui.mount(mount, {
        slot = 'overlay.modal', model = board, event = handle,
        closed = function(reason, _, current)
            hide()
            if reason == 'failed' then
                disconnect()
                current:toast('error', 'Cataly 화면을 열지 못했어요.')
            end
        end,
    })
    if board.working or board.unread then schedule(900) end
end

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
        if not next(paused) and not board.reviewing then refresh(cx) else publish() end
    end
end)
-- No polling while hidden. Revoke a pin on a project change even if the
-- user navigates away and back before reopening the board.
local function inProject(cx)
    if readingSession ~= cx.sessions:current().id or cx.hosts:current().kind ~= 'local' then return false end
    local focused = cx.session:focused()
    for _, pane in cx.session:panes() do
        if pane.pane == focused then return pane.cwd == readingRoot end
    end
    return false
end

for _, name in { 'agent_state', 'agent_finished', 'pane_created', 'pane_closed', 'focus',
    'session_ended', 'command_started', 'command_finished', 'cwd', 'title' } do
    local scopeEvent = name == 'focus' or name == 'cwd' or name == 'session_ended' or name == 'pane_closed'
    tern.on(name, function(_, cx)
        if reader and scopeEvent and not inProject(cx) then
            disconnect()
            cx:toast('info', changedFolder)
            if board and board.reviewing then refresh(cx) end
        end
        if board and (board.session ~= cx.sessions:current().id or cx.hosts:current().kind ~= 'local') then
            disconnect()
            close()
        elseif board and not board.reviewing then
            schedule(250)
        end
    end)
end
