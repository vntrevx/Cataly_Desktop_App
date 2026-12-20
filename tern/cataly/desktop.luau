-- Window-only operations. Files stay where the user selected them: OMP
-- resolves its own quoted file mentions only after explicit submission.
-- Nothing here reads file contents, saves state or reaches an agent.
local mac = tern.runtime.os == 'macos'
local preferences = {
    attention = 'agents.notify_needs_attention',
    finished = 'agents.notify_turn_finished',
}
-- Unacknowledged receipts plus checks in flight for one composer. A native
-- drop sends at most 20 paths and the UI acknowledges only on its next
-- event, so three full drops fit before one is refused.
local MAX_ATTACHMENTS = 64
local MAX_PATH = 4090
local BAD_PATH = '전체 경로를 확인하세요. 따옴표, 역슬래시, 제어 문자는 지원하지 않아요.'
local NOT_FILE = '읽을 수 있는 일반 파일을 선택하세요. 폴더와 링크는 첨부할 수 없어요.'
local CHECK_FAILED = '선택한 파일을 확인할 수 없어요.'
local NO_CHOOSER = '파일 선택기를 열 수 없어요. 전체 경로를 입력하세요.'
local TOO_MANY = '한 번에 확인할 수 있는 첨부가 너무 많아요. 일부는 추가하지 않았어요.'
local NOT_NOW = '대화 입력창이 열려 있을 때만 파일을 첨부할 수 있어요.'
local NOTIFY_FAILED = '알림 설정을 변경하지 못했어요.'

local settings = {}
-- `chooser` is the open native file chooser; `queue` holds requests in the
-- order the user made them until their checks finish; `receipts` are the
-- finished ones the UI has not acknowledged yet, in delivery order.
local chooser, queue, receipts, receiptScope, serial = nil, {}, {}, nil, 0
-- Tern agent state by pane, for panes of the current local session only.
local attention, foreign, attentionSession = {}, {}, nil
local current, publish

local function bind(getBoard, update)
    current, publish = getBoard, update
end

-- The composer a request belongs to. A different token, draft, pane, root or
-- session is a different message; nothing crosses between them.
local function scopeOf(b)
    local c = b and b.chat
    if not (b and b.localHost and not b.paused and not b.picker and not b.reviewing
        and c and c.visible and c.token and c.phase ~= 'exited' and c.root ~= nil) then
        return nil
    end
    return { session = b.session, token = c.token, draft = c.draftKey, root = c.root, pane = c.pane }
end

local function same(a, b)
    return a ~= nil and b ~= nil and a.session == b.session and a.token == b.token and a.draft == b.draft
        and a.root == b.root and a.pane == b.pane
end

local function eligible(token)
    local scope = scopeOf(current())
    if scope and scope.token == token then return scope end
    return nil
end

local function dropAll()
    if chooser then chooser.dropped = true end
    for _, job in queue do job.dropped = true end
    chooser, receiptScope = nil, nil
    table.clear(queue)
    table.clear(receipts)
end

local function reset()
    dropAll()
    table.clear(attention)
    table.clear(foreign)
    attentionSession = nil
end

-- Moves finished checks to receipts strictly in request order; a later
-- quick answer waits for an earlier slow one. True when one was added.
local function flush()
    local added = false
    while queue[1] and queue[1].done do
        local job = table.remove(queue, 1)
        if not same(receiptScope, job.scope) then table.clear(receipts) end
        receiptScope = job.scope
        serial += 1
        receipts[#receipts + 1] = { id = serial, token = job.scope.token, path = job.path, issue = job.issue }
        added = true
    end
    return added
end

local function resolve(job, issue, quiet)
    if job.dropped or job.done then return end
    job.done = true
    if issue then job.path, job.issue = nil, issue end
    if flush() and not quiet then publish() end
end

local function validPath(path)
    return type(path) == 'string' and path:sub(1, 1) == '/' and #path <= MAX_PATH and utf8.len(path) ~= nil
        and not path:find('[%c"\\]') and not path:find('\194[\128-\159]')
end

-- Queues one request. A synchronous outcome is left for the caller's publish.
local function enqueue(scope, path, issue)
    if #queue + #receipts >= MAX_ATTACHMENTS then
        local last = queue[#queue] or receipts[#receipts]
        if last and last.issue == TOO_MANY then return nil end
        path, issue = nil, TOO_MANY
    end
    local job = { scope = scope, path = path }
    queue[#queue + 1] = job
    if issue then resolve(job, issue, true) end
    return job
end

local function attach(token, path)
    local scope = eligible(token)
    if not scope then return false end
    if not validPath(path) then
        enqueue(scope, nil, BAD_PATH)
        return true
    end
    local job = enqueue(scope, path)
    if not job or job.done then return true end
    -- Never load the contents, even for a preview. Only a readable local
    -- regular file that is not a link is an eligible reference.
    local ok = pcall(tern.process.run, { '/bin/test', '-f', path, '-a', '-r', path, '-a', '!', '-L', path },
        { timeout_ms = 4000 }, function(result, cx)
            if job.dropped then return end
            if cx and (cx.sessions:current().id ~= scope.session or cx.hosts:current().kind ~= 'local') then
                job.dropped = true
                local at = table.find(queue, job)
                if at then table.remove(queue, at) end
                if flush() then publish() end
                return
            end
            resolve(job, if result.status == 0 then nil else NOT_FILE)
        end)
    if not ok then resolve(job, CHECK_FAILED, true) end
    return true
end

local function browse(token)
    local scope = eligible(token)
    if chooser or not scope then return end
    local job = { scope = scope }
    local args = if mac then { '/usr/bin/osascript', '-e', 'POSIX path of (choose file with prompt "첨부할 파일 선택")' }
        else { '/usr/bin/zenity', '--file-selection', '--title=Cataly · 첨부할 파일 선택' }
    local ok = pcall(tern.process.run, args, function(result)
        if job.dropped or chooser ~= job then return end
        chooser = nil
        if not same(eligible(token), scope) then publish(); return end
        if result.status == 0 and #result.stdout > 1 then
            attach(token, (result.stdout:gsub('\r?\n$', '')))
        elseif result.status ~= 1 then
            enqueue(scope, nil, NO_CHOOSER)
        end
        publish()
    end)
    if ok then chooser = job else enqueue(scope, nil, NO_CHOOSER) end
end

local function acknowledge(token, value)
    local scope = eligible(token)
    local seen = type(value) == 'string' and #value <= 15 and value:match('^%d+$') and tonumber(value)
    if not scope or not seen then return end
    local kept = 0
    for _, receipt in receipts do
        if receipt.id > seen then
            kept += 1
            receipts[kept] = receipt
        end
    end
    for i = #receipts, kept + 1, -1 do receipts[i] = nil end
end

-- Seeds agent states from a fresh session-scoped snapshot.
local function observeBlocks(board, blocks)
    table.clear(attention)
    table.clear(foreign)
    attentionSession = if board.localHost then board.session else nil
    if not attentionSession or not blocks then return end
    for pane, info in blocks do attention[pane] = info.state end
end

-- A pane this snapshot did not know, checked once against the current
-- local session's tabs.
local function inSession(cx, pane)
    local session, host = cx.sessions:current(), cx.hosts:current()
    if session.id ~= attentionSession or host.kind ~= 'local' or session.host ~= host.id then return false end
    local localPane = false
    for _, id in host.panes do
        if id == pane then localPane = true; break end
    end
    if not localPane then return false end
    local tabs = {}
    for _, tab in cx.session:tabs() do
        if tab.session == session.id then tabs[tab.id] = true end
    end
    for _, p in cx.session:panes() do
        if p.pane == pane then return tabs[p.tab] == true or p.parked == true end
    end
    return false
end

-- Cheap live notices: an agent_state or pane_closed payload. Never reads a
-- transcript and never touches the board. True when the count may change.
local function observe(name, ev, cx)
    if not attentionSession or type(ev) ~= 'table' or type(ev.pane) ~= 'number' then return false end
    local pane = ev.pane
    if name == 'pane_closed' then
        foreign[pane] = nil
        if attention[pane] == nil then return false end
        attention[pane] = nil
        return true
    end
    if attention[pane] == nil then
        if foreign[pane] then return false end
        local ok, member = pcall(inSession, cx, pane)
        if not ok or not member then
            foreign[pane] = true
            return false
        end
    end
    local before = attention[pane]
    attention[pane] = ev.new
    return (before == 'waiting_input') ~= (ev.new == 'waiting_input')
end

local function project(board)
    local scope = scopeOf(board)
    if chooser and not same(chooser.scope, scope) then
        chooser.dropped = true
        chooser = nil
    end
    -- Late picker answers or file checks cannot jump to another composer.
    if receipts[1] and not same(receiptScope, scope) then
        table.clear(receipts)
        receiptScope = nil
    end
    if queue[1] then
        local kept = 0
        for _, job in queue do
            if same(job.scope, scope) then
                kept += 1
                queue[kept] = job
            else
                job.dropped = true
            end
        end
        if kept < #queue then
            for i = #queue, kept + 1, -1 do queue[i] = nil end
            flush()
        end
    end
    local count = 0
    if board.localHost and board.session == attentionSession then
        for _, state in attention do
            if state == 'waiting_input' then count += 1 end
        end
    end
    board.attachments, board.choosing, board.preferences = receipts, chooser ~= nil, settings
    board.attentionCount = count
end

-- Attachment work the UI may not have reported yet: an open chooser, a check
-- in flight or an unacknowledged accepted path.
local function staged()
    if chooser or queue[1] then return true end
    for _, receipt in receipts do
        if receipt.path then return true end
    end
    return false
end

local function readSettings(cx)
    for id, path in preferences do
        local ok, value = pcall(cx.settings.get, cx.settings, path)
        settings[id] = if ok and type(value) == 'boolean' then value else nil
    end
end

-- True for a window-only event; the caller publishes once afterwards.
local function handle(ev, cx)
    local board = current()
    if ev.ev == 'attach' then
        if not attach(ev.key, ev.value) then board.notice = NOT_NOW end
    elseif ev.ev == 'browse-file' then
        if eligible(ev.key) then browse(ev.key) else board.notice = NOT_NOW end
    elseif ev.ev == 'attachments-seen' then
        acknowledge(ev.key, ev.value)
    elseif ev.key == 'workspace' and ev.ev == 'file-drop' then
        local c = board.chat
        if not (c and attach(c.token, ev.value)) then board.notice = NOT_NOW end
    elseif ev.key == 'workspace' and ev.ev == 'copy' then
        if type(ev.value) == 'string' and ev.value ~= '' then
            cx:copy(ev.value)
            cx:toast('success', '클립보드에 복사했어요.')
        end
    elseif ev.key == 'workspace' and ev.ev == 'preferences' then
        readSettings(cx)
    elseif ev.ev == 'notification' and preferences[ev.key] then
        if ev.value == 'on' or ev.value == 'off' then
            local ok, actual = pcall(cx.settings.set, cx.settings, preferences[ev.key], ev.value == 'on')
            if ok and type(actual) == 'boolean' then settings[ev.key] = actual else board.notice = NOTIFY_FAILED end
        end
    else
        return false
    end
    return true
end

return {
    bind = bind, reset = reset, project = project, handle = handle,
    observeBlocks = observeBlocks, observe = observe, staged = staged,
}
