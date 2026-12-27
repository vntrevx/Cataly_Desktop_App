-- These sheets own presentation and unsubmitted input only. Host effects use
-- the workspace and chat routes; a search result never enters an original pane.
local input = require('omp_input')
local drafts = require('composer')
local el = tern.kit.el
local checkEnter = {enter = 'no-enter', ['ctrl+enter'] = 'no-enter', ['cmd+enter'] = 'no-enter'}
local modes = {
    projects = {'프로젝트 선택', '폴더를 열거나 최근 프로젝트로 돌아가세요.', 'folder'},
    settings = {'설정', 'Cataly의 알림, 화면과 대화 환경을 설정하세요.', 'settings'},
    inbox = {'확인할 작업', '현재 Tern 세션에서 확인이 필요한 작업이에요.', 'bell'},
    attach = {'파일 첨부', '파일 선택기를 열거나 읽을 수 있는 파일의 전체 경로를 입력하세요.', 'paperclip'},
    preview = {'보낼 메시지 확인', '첨부 경로를 포함해 아래 내용 그대로 OMP에 보냅니다.', 'paperclip'},
    discard = {'작성한 내용 버리기', '작업 공간을 닫으면 아직 보내지 않은 메시지, 메모와 첨부가 사라집니다.', 'x'},
    clean = {'Tern으로 돌아가기', '작성 중인 내용은 없어요. Cataly 작업 공간을 닫고 Tern으로 돌아갑니다.', 'terminal'},
    search = {'검색', '현재 작업, 작성 중인 초안과 대화에 불러온 메시지를 검색해요.', 'search'},
}
local titleId, descId = 'cataly-desk-title', 'cataly-desk-description'

-- The dialog owns its render generation. No module-level reference to a
-- dismissed sheet, its input, or the model its callbacks used.
local function active(frame)
    return not frame.closed and frame.ctx.current(frame.state) and frame.state.pass == frame.pass
end

local function currentScope(frame)
    local data, state = frame.data, frame.state
    return active(frame) and data.localHost and not data.error and not data.paused
        and state.panelSession == data.session and state.panelRoot == data.root
end

local function localScope(frame)
    return currentScope(frame) and not frame.data.picker and not frame.state.blocked
end

local function canAct(frame)
    return localScope(frame) and not frame.data.reviewing
end

local function canNavigate(frame)
    local data = frame.data
    return localScope(frame) and (not data.reviewing or (data.files and not data.files.busy))
end

local function dismiss(ui, frame, ctx)
    if not active(frame) then return end
    frame.closed = true
    ctx.close(ui)
end

local function text(parent, key, class, content, role)
    return el(parent, key, 'p', {class = class, role = role, text = content})
end

local function section(parent, key, title, class)
    local group = el(parent, key, 'section', {class = class or 'desk-group', ['aria-label'] = title})
    el(group, 'title', 'h3', {class = 'desk-caption', text = title})
    return group
end

local function row(parent, key, class, glyph, name, detail, ctx, click, disabled, tag, current)
    local item = el(parent, key, if click then 'button' else 'div', {
        type = if click then 'button' else nil, class = 'desk-row ' .. class, title = detail,
        disabled = if disabled then 'true' else nil, ['aria-current'] = if current then 'true' else nil,
        on = if click and not disabled then {click = click} else nil,
    })
    ctx.icon(item, glyph, 'glyph desk-row-icon')
    local copy = el(item, 'copy', 'span', {class = 'desk-row-copy'})
    ctx.label(copy, 'name', 'desk-row-name ellipsis', name)
    if detail and detail ~= '' then ctx.label(copy, 'detail', 'desk-row-detail ellipsis', detail) end
    if tag then ctx.label(item, 'tag', 'desk-tag', tag) end
    if click then
        local trail = el(item, 'trail', 'span', {['aria-hidden'] = 'true'})
        ctx.icon(trail, 'chevron', 'glyph tiny desk-row-next')
    end
end

local function pathEntry(parent, frame, ctx, name, hint, available, submit, browse, validate)
    local state, kind = frame.state, frame.state.kind
    local prefix = if kind == 'projects' then 'project' else 'attach'
    local labelId = 'cataly-desk-' .. prefix .. '-path'
    el(parent, 'label', 'label', {class = 'desk-caption', ['for'] = labelId, text = name})
    local line = el(parent, 'entry', 'div', {class = 'desk-path-entry'})
    local field = el(line, 'path', 'input', {
        id = labelId, class = 'desk-input ' .. prefix .. '-path', type = 'text', autocomplete = 'off',
        placeholder = hint, value = state.path or '', ['aria-label'] = name,
        on = {input = function(ui, ev)
            if not active(frame) then return end
            local wasEmpty = not state.path or state.path == ''
            local before = state.pathIssue
            state.path = ev.value
            state.pathIssue = if validate and ev.value ~= '' then validate(ev.value) else nil
            if wasEmpty ~= (ev.value == '') or before ~= state.pathIssue then ctx.render(ui) end
        end},
    })
    ctx.button(line, 'apply', 'primary desk-button ' .. prefix .. '-apply',
        if kind == 'projects' then '폴더 열기' else '첨부', nil, function(ui)
            if available() and state.path and state.path ~= '' and not state.pathIssue then submit(ui, state.path) end
        end, not available() or not state.path or state.path == '' or state.pathIssue ~= nil)
    ctx.button(line, 'browse', 'flat desk-button ' .. prefix .. '-browse', '찾아보기', 'folder', function(ui)
        if available() then browse(ui) end
    end, not available())
    if state.pathIssue then text(parent, 'syntax', 'desk-callout desk-error', state.pathIssue, 'status') end
    return field.key
end

local function projects(body, frame, ctx)
    local data = frame.data
    local project = data.projects
    local function available()
        return canNavigate(frame) and project and not project.busy
    end
    local entry = el(body, 'path-entry', 'div', {class = 'desk-group'})
    local function open(ui, path)
        if available() then ui.send('projects', 'open', path) end
    end
    local key = pathEntry(entry, frame, ctx, '프로젝트 폴더 경로', '/home/…/프로젝트', available, open, function(ui)
        ui.send('projects', 'browse', '')
    end)
    if project and project.error then
        text(entry, 'error', 'desk-callout desk-error', project.error, 'alert')
    elseif project and project.busy then
        text(entry, 'busy', 'desk-callout', '선택한 폴더를 확인하고 있어요…', 'status')
    elseif not available() then
        text(entry, 'locked', 'desk-callout', '현재 작업 공간에서는 폴더를 바꿀 수 없어요.', 'status')
    end
    local recent = section(body, 'recent', '최근 프로젝트')
    if not project or #project.items == 0 then
        text(recent, 'empty', 'desk-empty', '최근에 연 프로젝트가 없어요.')
    else
        -- Retain focus on the same project if the recent list is reordered.
        local state = frame.state
        local prior, ids = state.recentIds, {}
        for _, path in project.items do
            if ids[path] then continue end
            local id = prior and prior[path]
            if not id then
                state.recentSerial = (state.recentSerial or 0) + 1
                id = state.recentSerial
            end
            ids[path] = id
            local current = path == data.root
            row(recent, id, 'desk-project-chip', 'folder', path:match('([^/]+)/?$') or path, path, ctx,
                function(ui) open(ui, path) end, not available(), if current then '현재' else nil, current)
        end
        state.recentIds = ids
    end
    return key
end

local function settingToggle(parent, frame, ctx, id, name, detail)
    local preferences = frame.data.preferences
    local checked = preferences and preferences[id]
    local known = type(checked) == 'boolean'
    local enabled = known and canAct(frame)
    local item = el(parent, id, 'button', {
        type = 'button', class = 'desk-setting desk-toggle notify-' .. id,
        disabled = if enabled then nil else 'true', ['aria-label'] = name,
        ['aria-pressed'] = if known then tostring(checked) else nil,
        on = if enabled then {click = function(ui)
            if canAct(frame) then ui.send(id, 'notification', if checked then 'off' else 'on') end
        end} else nil,
    })
    local copy = el(item, 'copy', 'span', {class = 'desk-row-copy'})
    ctx.label(copy, 'label', 'desk-row-name', name)
    ctx.label(copy, 'detail', 'desk-row-detail', detail)
    ctx.label(item, 'state', 'desk-toggle-state', if not known then '확인 필요' elseif checked then '켜짐' else '꺼짐')
end

local function settings(body, frame, ctx)
    local data = frame.data
    local alerts = section(body, 'alerts', '알림')
    settingToggle(alerts, frame, ctx, 'attention', '확인이 필요한 작업', '에이전트가 입력을 기다릴 때 알려요.')
    settingToggle(alerts, frame, ctx, 'finished', '응답 완료', '에이전트가 응답을 마치면 알려요.')
    if data.notice then text(alerts, 'status', 'desk-callout', data.notice, 'status') end

    local looks = section(body, 'appearance', '화면')
    local appearance = el(looks, 'appearance', 'button', {
        type = 'button', class = 'desk-setting desk-appearance', ['aria-label'] = '라이트 모드와 다크 모드 전환',
        on = {click = function(ui) if active(frame) then ctx.theme(ui) end end},
    })
    ctx.label(appearance, 'label', 'desk-row-name', '화면 모드')
    local dark = el(appearance, 'dark', 'span', {class = 'desk-theme-option to-dark'})
    ctx.icon(dark, 'moon', 'glyph tiny')
    ctx.label(dark, 'text', '', '다크 모드로 전환')
    local light = el(appearance, 'light', 'span', {class = 'desk-theme-option to-light'})
    ctx.icon(light, 'sun', 'glyph tiny')
    ctx.label(light, 'text', '', '라이트 모드로 전환')

    local chat = section(body, 'chat-settings', '대화')
    text(chat, 'info', 'desk-help', 'OMP 설정은 대화에서 열어요. 작성한 메시지는 보내지 않아요.')
    local actions = el(chat, 'actions', 'div', {class = 'desk-actions desk-settings-actions'})
    for _, option in {{'switch', '모델 선택', 'agent'}, {'roles', '모델 역할', 'adjust'}, {'agents', '에이전트 설정', 'team'}} do
        ctx.button(actions, option[1], 'flat desk-button', option[2], option[3], function(ui)
            if canAct(frame) and not frame.state.chatLocked then ctx.switchPicker(ui, option[1]) end
        end, not canAct(frame) or frame.state.chatLocked)
    end

    local keyboard = section(body, 'keyboard', '키보드 단축키')
    local list = el(keyboard, 'keys', 'dl', {class = 'desk-shortcuts'})
    local function shortcut(key, label, chord)
        local item = el(list, key, 'div', {class = 'desk-shortcut'})
        el(item, 'label', 'dt', {text = label})
        local value = el(item, 'value', 'dd')
        el(value, 'key', 'kbd', {class = 'desk-key', text = chord})
    end
    local mac = data.sendShortcut and data.sendShortcut:sub(1, #'⌘') == '⌘'
    shortcut('search', '작업과 대화 검색', if mac then '⌘K' else 'Ctrl+K')
    shortcut('board', '작업 보드', if mac then '⌘3' else 'Ctrl+3')
    shortcut('model', '모델 선택 (대화 작성창)', 'Alt+P')
    if data.sendShortcut then shortcut('send', '메시지 전송 (대화 작성창)', data.sendShortcut) end
    shortcut('back', '이 화면 닫기', 'Esc')
end

local attentionUI
local inboxControls = {text = text, row = row, section = section, canAct = canAct, dismiss = dismiss}

local function inbox(body, frame, ctx)
    local data = frame.data
    if data.reviewing then
        text(body, 'review', 'desk-callout',
            if (data.attentionCount or 0) > 0 then tostring(data.attentionCount) .. '건이 입력을 기다려요. 파일 검토 중에는 작업 상세를 새로 읽지 않아요.'
            else '파일 검토 중에는 입력 대기 알림만 갱신해요. 작업 상세는 검토를 나가면 다시 읽어요.', 'status')
        local actions = el(body, 'actions', 'div', {class = 'desk-actions'})
        ctx.button(actions, 'leave', 'flat desk-button inbox-leave-review', '파일 검토를 나가고 새로고침', 'refresh', function(ui)
            if localScope(frame) and data.reviewing then
                frame.state.reviewLeaving = true
                ctx.leaveReview(ui)
            end
        end, not localScope(frame))
        return
    end
    if not currentScope(frame) then
        text(body, 'unavailable', 'desk-callout', if data.paused then '업데이트가 일시 중단됐어요. 다시 연결되면 새로고침하세요.'
            else '현재 작업 상태를 확인할 수 없어요.', 'status')
        return
    end
    attentionUI = attentionUI or require('attention_ui')
    attentionUI.render(body, frame, inboxControls)
end

local function attachment(body, frame, ctx)
    local data = frame.data
    local c = data.chat
    local token = frame.state.attachToken
    local function available()
        return canAct(frame) and not data.choosing and token ~= nil and c and c.visible and c.token == token
            and c.phase ~= 'exited' and c.root ~= nil
    end
    local entry = el(body, 'path-entry', 'div', {class = 'desk-group'})
    local function attach(ui, op, value)
        if not available() then return end
        ui.send(token, op, value)
        dismiss(ui, frame, ctx)
    end
    local key = pathEntry(entry, frame, ctx, '첨부할 파일 경로', '/home/…/파일 이름.png', available,
        function(ui, path) attach(ui, 'attach', path) end, function(ui) attach(ui, 'browse-file', '') end, input.attachmentIssue)
    text(body, 'policy', 'desk-help', '파일을 복사하지 않아요. 메시지를 보낼 때 OMP가 이 경로를 참조해요.')
    if not available() then
        text(body, 'busy', 'desk-callout', if data.choosing then '파일 선택기가 열려 있어요.' else '현재 대화에서는 파일을 첨부할 수 없어요.', 'status')
    end
    return key
end

local function confirm(footer, frame, ctx, ready)
    local state = frame.state
    local leaving = state.kind == 'discard'
    local discard = leaving and not state.clean
    local cancel = ctx.button(footer, 'cancel', 'flat desk-button', '취소', nil, function(ui)
        dismiss(ui, frame, ctx)
    end)
    ready = ready and type(state.confirm) == 'function'
    -- Return may still be held from opening the sheet. Keep deliberate
    -- activation available by pointer or Space on the focused button.
    local send = el(footer, 'confirm', 'button', {
        type = 'button', class = if discard then 'desk-button desk-danger discard-apply'
            elseif leaving then 'primary desk-button desk-return' else 'primary desk-button preview-send',
        disabled = if ready then nil else 'true', keys = checkEnter, title = '스페이스바로 실행',
        on = if ready then {click = function(ui)
            if not active(frame) or (not leaving and not canAct(frame)) then return end
            state.confirm(ui)
        end} else nil,
    })
    if not discard then ctx.icon(send, if leaving then 'terminal' else 'up', 'glyph tiny') end
    ctx.label(send, 'label', 'btn-label', if discard then '버리고 닫기' elseif leaving then 'Tern으로 돌아가기'
        elseif state.intent == 'steer' then '지금 전달' elseif state.intent == 'after' then '다음에 전달' else '메시지 보내기')
    return cancel.key
end

-- Cache text work, never actions or model identities. Unchanged fields keep
-- their last hit (including misses) across snapshots and their ASCII fold
-- across keystrokes. Only fields visited in the new snapshot survive.
local function hit(value, search)
    local query = search.query
    if not value or #value < #query then return end
    local item = search.values[value]
    if not item then
        item = search.prior and search.prior[value] or {}
        search.values[value] = item
    end
    if item.query ~= query then
        local at = value:find(query, 1, true)
        local folded = search.folded
        if not at and folded then
            if folded ~= query then at = value:find(folded, 1, true) end
            if not at then
                if item.lower == nil then item.lower = value:find('[A-Z]') and value:lower() or false end
                if item.lower then at = item.lower:find(folded, 1, true) end
            end
        end
        if item.at ~= at then item.excerpt = nil end
        item.query, item.at = query, at
    end
    if item.at then return item end
end

local function excerpt(value, item)
    if item.excerpt then return item.excerpt end
    local at = item.at
    local start = utf8.offset(value, 0, math.max(1, at - 28))
    local limit = start + 140
    local stop = if limit > #value then #value else utf8.offset(value, 0, limit) - 1
    local trimmed = value:sub(start, stop):gsub('%s+', ' '):match('^%s*(.-)%s*$')
    item.excerpt = (if start > 1 then '…' else '') .. trimmed .. (if stop < #value then '…' else '')
    return item.excerpt
end

local function taskMatch(n, search)
    if hit(n.title, search) or hit(n.name, search) then return n.name end
    local item = hit(n.prompt, search)
    if item then return excerpt(n.prompt, item) end
    item = hit(n.reply, search)
    if item then return excerpt(n.reply, item) end
end

local function searchField(head, frame, ctx, count)
    local well = el(head, 'well', 'div', {class = 'desk-search-well'})
    ctx.icon(well, 'search')
    local field = el(well, 'query', 'input', {
        type = 'text', autocomplete = 'off', class = 'desk-input search-query', value = frame.state.query or '',
        placeholder = '작업 이름, 초안, 대화 내용…', ['aria-label'] = '작업과 대화 검색',
        on = {input = function(ui, ev)
            if not active(frame) or frame.state.query == ev.value then return end
            frame.state.query = ev.value
            ctx.render(ui)
        end},
    })
    if count then
        text(well, 'summary', 'desk-help desk-count', '검색 결과 ' .. tostring(count) .. '개', 'status')
    end
    return field.key
end

local kindLabel = {agent = '대화', task = '작업', terminal = '터미널'}

-- Use the transcript's own scoped ids, not a text occurrence or array
-- position: duplicate messages can roll off or be prepended under focus.
local function searchMessages(body, frame, ctx, search)
    local c = frame.data.chat
    if not c or not c.visible or not c.pane or not c.draftKey then return 0 end
    local group, count = nil, 0
    for i, m in c.messages do
        if m.role ~= 'user' and m.role ~= 'assistant' then continue end
        local item = hit(m.text, search)
        if not item then continue end
        count += 1
        group = group or section(body, 'messages-' .. c.draftKey, '현재 대화')
        row(group, m.id, 'search-result search-message', 'chat', excerpt(m.text, item), nil, ctx, function(ui)
            if not canAct(frame) or frame.data.chat ~= c or c.messages[i] ~= m then return end
            dismiss(ui, frame, ctx)
            ctx.jump(ui, m)
        end, false, if m.role == 'user' then '내 메시지' else '응답')
    end
    return count
end

-- Only the current composer's text, never attachment paths or another
-- project's hidden drafts. Opening a hit uses its original binding.
local function searchDraft(body, frame, ctx, search)
    local c = frame.data.chat
    if not c or not c.draftKey or c.phase == 'exited'
        or (not c.visible and (not c.root or c.root ~= frame.data.root)) then return 0 end
    local d = drafts.draft(c.draftKey)
    local item = d and hit(d.text, search)
    if not item then return 0 end
    local edit = d.edit
    local group = section(body, 'draft', '작성 중인 초안')
    row(group, c.draftKey, 'search-result search-draft', 'chat', excerpt(d.text, item), nil, ctx, function(ui)
        if not canNavigate(frame) or frame.data.chat ~= c or drafts.draft(c.draftKey) ~= d or d.edit ~= edit then return end
        dismiss(ui, frame, ctx)
        ctx.draft(ui, c)
    end, false, '미전송')
    return 1
end

local function searchResults(body, frame, ctx)
    local search = tern.kit.slot(body)
    local raw = frame.state.query or ''
    if #raw > 512 then
        table.clear(search)
        text(body, 'long', 'desk-empty', '검색어를 조금 줄여 주세요.', 'status')
        return
    end
    local query = raw:match('^%s*(.-)%s*$')
    if query == '' then
        table.clear(search)
        text(body, 'empty', 'desk-empty', '찾을 이름이나 내용을 입력하세요.', 'status')
        return
    end
    if not canNavigate(frame) or frame.state.reviewSearch ~= frame.data.reviewSearch then
        table.clear(search)
        text(body, 'blocked', 'desk-empty', if frame.data.reviewing then '작업을 확인하고 있어요…'
            else '현재 작업 공간에서는 검색할 수 없어요.', 'status')
        return
    end
    if search.nodes ~= frame.data.nodes then
        search.nodes, search.prior, search.values = frame.data.nodes, search.values, {}
    end
    if search.query ~= query then
        search.query = query
        search.folded = if query:find('[a-zA-Z]') then query:lower() else nil
    end
    local group, count = nil, searchDraft(body, frame, ctx, search)
    for _, n in frame.data.nodes do
        if n.stale then continue end
        local detail = taskMatch(n, search)
        if not detail then continue end
        count += 1
        group = group or section(body, 'tasks', '작업')
        local glyph = if kindLabel[n.kind] then n.kind else 'task'
        row(group, n.key, 'search-result search-task', glyph, n.title or n.name, detail, ctx, function(ui)
            if not canNavigate(frame) then return end
            dismiss(ui, frame, ctx)
            ctx.choose(ui, n)
        end, false, kindLabel[n.kind])
    end
    count += searchMessages(body, frame, ctx, search)
    search.prior = nil
    if count == 0 then
        text(body, 'summary', 'desk-empty', '일치하는 작업이나 메시지가 없어요.', 'status')
    end
    return count
end

local function render(app, _ui, data, state, ctx)
    local kind = state.kind
    if state.first then
        state.panelSession, state.panelRoot = data.session, data.root
        if kind == 'attach' then state.attachToken = data.chat and data.chat.token end
    end
    state.pass = (state.pass or 0) + 1
    local frame = {data = data, state = state, ctx = ctx, pass = state.pass}
    local clean = kind == 'discard' and state.clean
    local mode = modes[if clean then 'clean' else kind]
    local function back(ui) dismiss(ui, frame, ctx) end
    local dialog, head = ctx.deskFrame(app, 'desk-' .. kind, {
        class = 'desk-dialog desk-' .. kind, role = if kind == 'discard' and not clean then 'alertdialog' else 'dialog',
        ['aria-labelledby'] = titleId, ['aria-describedby'] = descId,
    }, back)
    local close = ctx.deskHeading(head, mode[3], mode[1], titleId, back)
    local description = mode[2]
    if kind == 'search' then
        local c = data.chat
        if not c or not c.visible or not c.pane then
            description = '현재 작업과 작성 중인 초안을 검색해요. 메시지는 대화를 연 뒤 검색하세요.'
        elseif c.partial then
            description = '현재 작업, 초안과 메시지에 표시된 부분만 검색해요. 전체 기록은 원본 OMP에서 확인하세요.'
        end
    elseif kind == 'projects' and data.reviewing then
        description = '다른 폴더를 열면 파일 검토가 끝나고 비교 기준이 해제돼요.'
    end
    el(head, 'description', 'p', {id = descId, class = 'desk-description', text = description})
    local focus
    if kind ~= 'discard' then
        local body = el(dialog, 'body', 'div', {class = 'desk-body'})
        if kind == 'projects' then focus = projects(body, frame, ctx)
        elseif kind == 'settings' then settings(body, frame, ctx)
        elseif kind == 'inbox' then inbox(body, frame, ctx)
        elseif kind == 'attach' then focus = attachment(body, frame, ctx)
        elseif kind == 'preview' then
            el(body, 'text', 'pre', {class = 'preview-text', ['aria-label'] = '보낼 메시지', tabindex = '0', text = state.text})
        elseif kind == 'search' then
            local count = searchResults(body, frame, ctx)
            focus = searchField(head, frame, ctx, count)
        end
    end
    if kind == 'preview' or kind == 'discard' then
        local footer = el(dialog, 'actions', 'footer', {class = 'desk-actions desk-footer'})
        focus = confirm(footer, frame, ctx, kind == 'discard' or canAct(frame))
    end
    if state.first then return focus or close.key end
    if kind == 'inbox' and state.reviewLeaving and not data.reviewing then
        state.reviewLeaving = nil
        return close.key
    end
end

return {render = render}
