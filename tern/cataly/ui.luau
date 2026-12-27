-- The restricted client VM owns only display state. All outside effects go
-- through the window entry, including navigation to a real agent pane.
local kit = tern.kit
local el = kit.el
local view = kit.view()
local symbols = require('symbols')
local map = require('canvas')
local results = require('results')
local identity = require('result_identity')
local drafts = require('composer')
local MAX_PROMPT = require('omp_input').maxPrompt
-- Tern's initialization deadline includes module compilation. Load secondary
-- views when first shown, outside the home screen's startup budget.
local picker, panels, inspector, voice, controls, briefing
local graph = map.new()
local icon = symbols.icon
local pages = { { 'home', '홈' }, { 'chat', '대화' }, { 'graph', '작업' }, { 'machine', '컴퓨터' } }
local data, selected, page, previous = nil, nil, 1, 3
local sidebar, follow, hovered = true, true, nil
local opening, sending, focusEditor, editor
local pickerRequest, olderRequest, voiceRequest, inserted
local editorRevision = 0
local fileEmbed, resultEmbed, transcript
-- `pin` is the inspected card's identity only, never its node or reply. The
-- keys are what the last render declared, so events never match a stale path.
local pin, mapKey, sheetTrack, inspectorKey
local inspectorFocus = false
local dialog, reviewSelection, reviewFocus, uiNotice
local reviewSearch = 0
local seenAttachment, attachmentAck, seenClose, seenExcerpt
local reportedDirty = false
local byKey = {}
local render, showPanel, closePanel, requestExit, switchPicker
local resultControls, inspectorControls

local function label(parent, key, class, text)
    return el(parent, key, 'span', { class = class, text = text })
end
local function button(parent, key, class, name, glyph, run, disabled)
    local props = { class = class }
    if disabled then props.disabled = 'true' else props.on = { click = run } end
    local compact = class:sub(1, 4) == 'icon'
    props.title = name
    if compact then props['aria-label'] = name end
    local b = el(parent, key, 'button', props)
    if glyph then icon(b, glyph) end
    if not compact then label(b, 'label', 'btn-label', name) end
    return b
end
local function displayState(n)
    if n.stale then return 'idle' end
    if n.dialog == 'approval' or n.attention == '승인 대기' then return 'approval' end
    return n.state
end
local function status(parent, n)
    if n.delivery then
        label(parent, 'status', 'status waiting', if n.delivery == 'queued' then '전달 확인 중' else '전달 미확인')
    else
        label(parent, 'status', 'status ' .. displayState(n), map.state(n))
    end
end
local function ring(parent)
    el(parent, 'ring', 'span', { class = 'halo-ring', ['aria-hidden'] = 'true' })
end
local modal = {tier = 'modal', trap = 'modal'}
local function deskFrame(app, key, props, dismiss)
    local layer = el(app, key, 'div', {class = 'desk-layer', layer = modal, on = {dismiss = dismiss}})
    props['aria-modal'] = 'true'
    local sheet = el(layer, 'dialog', 'section', props)
    return sheet, el(sheet, 'header', 'header', {class = 'desk-head'})
end

local function deskHeading(head, glyph, title, titleId, dismiss, endCall, disabled)
    local row = el(head, 'top', 'div', {class = 'desk-head-row'})
    icon(el(row, 'mark', 'div', {class = 'desk-emblem', ['aria-hidden'] = 'true'}), glyph)
    el(row, 'title', 'h2', {id = titleId, class = 'desk-title', text = title})
    return button(row, 'close', 'icon desk-close', if endCall then '통화 종료 (Esc)' else '닫기 (Esc)', 'x', dismiss, disabled)
end

local function handoff(parent, key, class, name, title, run, disabled)
    local b = el(parent, key, 'button', {class = class, keys = {enter = 'stay', ['shift+enter'] = 'stay'},
        ['aria-keyshortcuts'] = 'Space', title = 'Space 키로 ' .. title, disabled = if disabled then 'true' else nil,
        on = {click = run, shortcut = function() end}})
    icon(b, 'terminal')
    label(b, 'label', 'btn-label', name)
end

local panelControls = {el=el, label=label, button=button, ring=ring, icon=icon, render=function(ui) render(ui) end,
    deskFrame=deskFrame, deskHeading=deskHeading, handoff=handoff}
local function active()
    return byKey[selected]
end
local function agentAt(pane)
    if not pane then return end
    for _, n in data.nodes do
        if n.kind == 'agent' and n.pane == pane then return n end
    end
end

local function blocked()
    return sending or opening or pickerRequest or data.picker or data.choosing or voiceRequest or data.voice
end

local function navigationLocked()
    return blocked() or data.paused or data.error or (data.reviewing and (not data.files or data.files.busy))
end

local function linuxExitKey(ev)
    return data.shortcut == 'Alt+Shift+Y' and ev.alt and ev.shift and not ev.primary and not ev.secondary
        and ev.value:lower() == 'y'
end

local function isCurrent(node)
    return node and byKey[node.key] == node
end

-- The pinned card, only while the same session, root and node hold it.
local function inspected()
    local n = pin and byKey[pin.key]
    if n and pin.session == data.session and pin.root == data.root and identity.sameNode(pin, n) then return n end
end

-- The card the board marks: a pinned one that is gone marks none, so a reused
-- key never looks like the inspected owner.
local function highlight()
    if pin and page == 3 then
        local n = inspected()
        return n and n.key
    end
    return selected
end

local function identify(n)
    return {key = n.key, id = n.id, kind = n.kind, source = n.source, pane = n.pane,
        session = data.session, root = data.root}
end

-- Focus leaves the inspector only when it was inside it.
local function within(target)
    return inspectorKey ~= nil and target ~= nil and target:sub(1, #inspectorKey) == inspectorKey
end

local function release(ui, target)
    if within(target) then ui.focus('app') end
    pin, inspectorFocus = nil, false
end

local function leaveReview(ui)
    ui.send('review', 'leave', '')
end

local function leavePage(ui, nextPage)
    if page == 1 and nextPage ~= 1 and data.brief then ui.send(data.brief.token, 'brief-stop', '') end
    ui.focus('app')
    inspectorFocus = false
    if page == 3 and nextPage ~= 3 then results.observe(false) end
    if page == 2 and nextPage ~= 2 then ui.send('chat', 'hide', '') end
    if page == 5 and nextPage ~= 5 then ui.send('workspace', 'result', '') end
    page, uiNotice = nextPage, nil
    if nextPage ~= 2 then focusEditor = false end
end

local function choose(ui, node)
    if not isCurrent(node) or blocked() then return end
    if data.reviewing then
        -- The window must recheck the selected task against the live pane.
        if not navigationLocked() then ui.send('review', 'select', node.key) end
        return
    end
    if page ~= 5 then previous = page end
    leavePage(ui, 5)
    selected, follow = node.key, false
    ui.send(node.key, 'result', '')
    render(ui)
end

-- On the board a card opens in place: pinning reads nothing and pauses follow.
local function inspect(ui, node)
    if page ~= 3 or data.reviewing then choose(ui, node); return end
    if not isCurrent(node) or blocked() then return end
    pin = identify(node)
    selected, follow = node.key, false
    graph.reveal(node.key)
    render(ui)
    if sheetTrack then ui.scroll_into_view(kit.key(sheetTrack, node.key), 'nearest') end
end

local function openChat(ui, op, node, content, neutralized)
    if blocked() or not data.localHost or data.paused or data.error then return end
    local owner = node and isCurrent(node) and agentAt(node.pane)
    if node and (not owner or not owner.chat or owner.stale or not drafts.memoKey(data.session, owner, node)) then return end
    if data.reviewing then
        if node then return end
        -- Both requests come from the same gesture. The window refreshes on
        -- leave before handling chat navigation; the draft still checks root.
        leaveReview(ui)
    end
    leavePage(ui, 2)
    follow = false
    -- An old composer cannot send while the window changes its target. Drafts
    -- themselves are never retargeted by an unrelated model update.
    opening = {op = op, session = data.session, root = data.root, owner = owner, node = node,
        token = data.chat and data.chat.token, memo = node and not content and drafts.memoKey(data.session, owner, node),
        text = content, neutralized = neutralized}
    focusEditor = true
    ui.send('chat', op, if owner then owner.key else '')
    render(ui)
end

local function newChat(ui)
    openChat(ui, 'new')
end

local function quoteInChat(ui, op, node, content)
    -- Literal file mentions belong only to user input or confirmed attachment
    -- paths, not to observational text copied into a draft.
    local text, replaced = content:gsub('@', '＠')
    openChat(ui, op, node, text, replaced > 0)
end

local function navigate(ui, nextPage)
    if blocked() then return end
    if nextPage == 2 then openChat(ui, 'show'); return end
    leavePage(ui, nextPage)
    if nextPage == 3 and pin then selected = pin.key end
    if nextPage == 3 and follow then graph.readable(selected) end
    if data.reviewing and nextPage ~= 4 then leaveReview(ui) end
    render(ui)
end

local function join(ui, row, setup)
    if not isCurrent(row) or blocked() or data.reviewing or data.paused or row.stale or row.delivery
        or row.state == 'exited' or (not setup and row.kind ~= 'terminal' and (not row.source or row.unread or row.cached)) then return end
    local session = data.session
    local owner = agentAt(row.pane)
    if owner and owner.delivery then return end
    requestExit(ui, function(u)
        local current = byKey[row.key]
        local original = current and agentAt(current.pane)
        if session == data.session and current and current.source == row.source and current.pane == row.pane
            and not current.stale and not current.delivery and not (original and original.delivery)
            and not blocked() and not data.reviewing and not data.paused then
            u.send(current.key, 'join', if setup then 'setup' else '')
        end
    end)
end

local function copy(ui, text)
    ui.send('workspace', 'copy', text)
end

local function refresh(ui)
    if blocked() then return end
    uiNotice = nil
    ui.send('workspace', 'refresh', '')
end

local function reading(ui, op, value)
    if blocked() then return end
    ui.focus('app')
    ui.send('review', op, value or '')
end
local function focusBoard(ui, target)
    release(ui, target)
    follow = true
    if data.focus then selected = data.focus end
    graph.aim(selected)
    render(ui)
end

local function pageName(n)
    return if n.kind == 'agent' then n.title else n.name
end

local function rail(parent, underlay)
    local side = el(parent, 'side', 'aside', { class = 'rail', ['aria-label'] = 'Cataly 메뉴' })
    if kit.memo(side, underlay) then return end
    local brand = el(side, 'brand', 'div', { class = 'brand' })
    ring(brand)
    label(brand, 'name', 'wordmark', 'Cataly')
    local nav = el(side, 'nav', 'nav', { class = 'navigation' })
    for i, spec in pages do
        local on = i == page or (i == 3 and page == 5)
        local row = button(nav, spec[1], if on then 'nav-row chosen' else 'nav-row', spec[2], spec[1],
            function(ui) navigate(ui, i) end, blocked())
        if i == 4 and data.files and data.files.pin then el(row, 'pin', 'span', {class = 'dot working count'}) end
    end
    local list = el(side, 'recent', 'section', { class = 'recents' })
    label(list, 'title', 'section-label', '작업 페이지')
    local mark = highlight()
    for _, n in data.nodes do
        local class = 'recent' .. (if n.key == mark and page ~= 1 then ' chosen' else '') .. (if n.owner then ' child' else '')
        local row = el(list, n.key, 'button', { class = class, title = n.title, motion = { flip = 210 },
            on = { click = function(ui) inspect(ui, n) end } })
        el(row, 'dot', 'span', { class = 'dot ' .. displayState(n) })
        label(row, 'text', 'grow ellipsis', pageName(n))
        local badge = results.badge(n)
        if badge then label(row, 'badge', 'small result-tag', badge) end
    end
    if #data.nodes == 0 then label(list, 'none', 'muted rail-note', '아직 열린 작업이 없어요.') end
    local bottom = el(side, 'source', 'button', { class = 'source', on = { click = function(ui) navigate(ui, 4) end } })
    icon(bottom, 'terminal', 'source-icon')
    local machine = el(bottom, 'id', 'div', { class = 'column grow' })
    label(machine, 'session', 'ellipsis', data.name)
    label(machine, 'hint', 'small', if data.localHost then 'Tern  ·  이 컴퓨터' else '로컬 연결 필요')
end

local function toggleTheme(ui)
    ui.send('workspace', 'toggle-theme', '')
end

local function header(parent)
    local bar = el(parent, 'header', 'header', { class = 'bar' })
    button(bar, 'side', 'icon', '사이드바 전환', 'panel', function(ui) sidebar = not sidebar; render(ui) end)
    if page == 5 then
        button(bar, 'back', 'icon', '이전 화면', 'back', function(ui) navigate(ui, previous) end)
    end
    local title = if page == 5 then '작업  /  ' .. (if active() then active().name else '연결 종료') else pages[page][2]
    label(bar, 'title', 'crumb ellipsis', title)
    local compact = el(bar, 'compact', 'div', { class = 'compact-nav' })
    for i, spec in pages do
        button(compact, spec[1], if i == page or i == 3 and page == 5 then 'icon chosen' else 'icon',
            spec[2], spec[1], function(ui) navigate(ui, i) end, blocked())
    end
    el(bar, 'spring', 'div', {class = 'grow'})
    if not data.reviewing then
        label(bar, 'connection', 'connection', if data.paused then '업데이트 일시 중단' elseif data.checked then '확인  ' .. data.checked else '연결 확인 필요')
        button(bar, 'refresh', 'icon desktop-refresh', '실제 상태 새로고침', 'refresh', refresh, blocked())
    end
    if data.localHost then
        if page ~= 2 then
            button(bar, 'search', 'icon workspace-search', '대화와 작업 검색', 'search',
                function(ui) showPanel(ui, 'search') end, navigationLocked())
        end
        button(bar, 'projects', 'icon project-open', '프로젝트 열기', 'folder',
            function(ui) showPanel(ui, 'projects') end, navigationLocked())
        local count = data.attentionCount or 0
        local name = if count == 0 then '확인이 필요한 작업' else '확인이 필요한 작업 ' .. count .. '건'
        local attention = button(bar, 'inbox', 'icon attention-open', name, 'bell',
            function(ui) showPanel(ui, 'inbox') end, blocked())
        if count > 0 then
            el(attention, 'count', 'span', {class = 'attention-count', ['aria-hidden'] = 'true',
                text = if count > 99 then '99+' else tostring(count)})
        end
        button(bar, 'settings', 'icon settings-open', 'Cataly 설정', 'settings',
            function(ui) showPanel(ui, 'settings') end, blocked())
    end
    local theme = button(bar, 'theme', 'icon theme-toggle', '다크 모드와 라이트 모드 전환', nil, toggleTheme)
    local dark = el(theme, 'dark', 'span', {class = 'theme-option to-dark'})
    icon(dark, 'moon')
    label(dark, 'text', 'btn-label', '다크 모드')
    local light = el(theme, 'light', 'span', {class = 'theme-option to-light'})
    icon(light, 'sun')
    label(light, 'text', 'btn-label', '라이트 모드')
    local back = if data.shortcut then 'Tern으로 돌아가기  ·  ' .. data.shortcut else 'Tern으로 돌아가기'
    button(bar, 'return', 'icon workspace-exit', back, 'terminal', function(ui) requestExit(ui) end, blocked())
end

local function notice(parent, key, message)
    if message then el(parent, key, 'span', {class = 'notice', text = message, role = 'status'}) end
end
local function line(parent, n, uiClick)
    local row = el(parent, n.key, 'button', { class = 'task-row', motion = { flip = 240 }, on = { click = uiClick } })
    icon(row, n.kind)
    label(row, 'title', 'ellipsis row-title', n.title)
    label(row, 'name', 'ellipsis row-name', n.name)
    local badge = results.badge(n)
    if badge then label(row, 'badge', 'small result-tag', badge) end
    status(row, n)
    icon(el(row, 'end', 'span', {class = 'subtle'}), 'chevron', 'glyph tiny')
end
local function empty(parent, message)
    local body = el(parent, 'empty', 'section', { class = 'empty' })
    label(body, 'title', 'empty-title', message)
    if data.root then
        label(body, 'how', 'muted', '설치된 OMP를 시작하지 않고 먼저 메시지를 작성할 수 있어요.')
        button(body, 'new', 'primary', '새 대화 열기', 'plus', newChat)
    else
        label(body, 'how', 'muted', '폴더를 선택하면 이곳에서 대화와 작업을 볼 수 있어요.')
        button(body, 'new', 'primary', '프로젝트 열기', 'folder', function(ui) showPanel(ui, 'projects') end)
    end
end

local function composer(parent, n)
    if not n or n.kind == 'terminal' or n.state == 'exited' then return end
    local owner = agentAt(n.pane)
    if not owner or not owner.chat or owner.stale or owner.delivery or n.stale or data.paused or data.reviewing then return end
    local key = drafts.memoKey(data.session, owner, n)
    if not key then return end
    local dock = el(parent, 'dock', 'footer', { class = 'dock' })
    local draft = drafts.memo(key)
    local form = el(dock, 'form-' .. n.key, 'div', { class = 'composer' })
    el(form, 'memo', 'textarea', {
        class = 'memo', rows = '1', value = draft, placeholder = '방향을 바꿀 메모를 작성하세요…',
        ['aria-label'] = '전송하지 않는 참여 메모',
        on = {
            focus = function() follow = false end,
            keydown = function(ui, ev) if linuxExitKey(ev) then requestExit(ui) end end,
            input = function(ui, ev)
                local old = drafts.memo(key)
                drafts.setMemo(key, ev.value)
                follow = false
                if (old == '') ~= (ev.value == '') or (#old <= MAX_PROMPT) ~= (#ev.value <= MAX_PROMPT) then render(ui) end
            end,
        },
    })
    ring(form)
    local action = if draft == '' then '대화 보기' else '대화에서 메모 이어 쓰기'
    button(form, 'chat', 'icon submit', action, 'chat', function(ui) openChat(ui, 'select', n) end)
    local hint = el(dock, 'hint', 'div', {class = 'row memo-hint'})
    label(hint, 'target', 'small ellipsis', if n == owner then n.title else n.name .. '  ·  담당 ' .. owner.name)
    local how = if #draft > MAX_PROMPT then '4 KiB 이내로 줄여 주세요.'
        elseif draft == '' then '대화에서 이어 쓰기' else '대화에서 확인 후 전송'
    label(hint, 'how', 'small', how)
end

local function welcome(parent, attention)
    local hero = el(parent, 'empty', 'section', {class = 'empty home-hero'})
    local copy = el(hero, 'copy', 'div', {class = 'column home-welcome-copy'})
    label(copy, 'kicker', 'home-kicker', 'Cataly 작업 공간')
    el(copy, 'title', 'h1', {class = 'home-title', text = '무엇을 함께\n해 볼까요?'})
    if data.root then
        label(copy, 'how', 'muted home-intro', 'OMP를 시작하지 않고 초안을 작성할 수 있어요.')
        button(copy, 'new', 'primary', '새 대화 열기', 'plus', newChat, blocked() or data.paused)
    else
        label(copy, 'how', 'muted home-intro', '작업할 폴더를 선택하고 대화를 시작하세요.')
        button(copy, 'new', 'primary', '프로젝트 열기', 'folder',
            function(ui) showPanel(ui, 'projects') end, blocked() or data.paused)
    end
    local art = el(hero, 'art', 'div', {class = 'home-orbit', ['aria-hidden'] = 'true'})
    local accents = math.min(attention, 8)
    if not kit.memo(art, accents) then el(art, 'orbit', 'div', {class = 'orbit', canvas = symbols.orbit(accents)}) end
end

local function home(parent)
    local scroll = el(parent, 'home', 'div', {class = 'scroll'})
    local content = el(scroll, 'content', 'section', {class = 'content home'})
    local attention = data.attentionCount or 0
    local blank = #data.nodes == 0
    if blank then welcome(content, attention) end

    local project = el(content, 'project', 'section', {class = 'project home-project', ['aria-label'] = '현재 프로젝트'})
    local name = el(project, 'name', 'div', {class = 'column grow'})
    label(name, 'heading', 'section-title', '현재 프로젝트')
    label(name, 'root', 'path current-project-path', data.root or '아직 선택한 폴더가 없어요.')
    if data.root or not blank then
        button(project, 'change', 'flat project-switch', '폴더 열기', 'folder', function(ui) showPanel(ui, 'projects') end,
            blocked() or data.paused or data.reviewing)
    end
    if data.brief then
        briefing = briefing or require('briefing_ui')
        briefing.render(content, data, panelControls, blocked() or data.paused or data.reviewing)
    end
    if attention > 0 then
        local title = el(content, 'attention', 'div', {class = 'section-head'})
        local heading = if data.attentionPartial then '확인이 필요한 작업 · 관측된 ' else '확인이 필요한 작업 · '
        label(title, 'title', 'section-title grow', heading .. attention .. '건')
        button(title, 'inbox', 'quiet', '모두 보기', 'bell', function(ui) showPanel(ui, 'inbox') end, blocked())
        local shown = 0
        for _, n in data.nodes do
            if not n.attention then continue end
            local row = el(content, n.key, 'button', {class = 'request', on = {click = function(ui) choose(ui, n) end}})
            icon(row, 'chat', 'request-icon')
            local about = el(row, 'about', 'div', {class = 'column grow'})
            label(about, 'meta', 'small waiting', n.attention .. '  ·  ' .. n.name)
            label(about, 'text', 'request-title ellipsis', n.title)
            label(row, 'action', 'pill', '확인하기')
            shown += 1
            if shown == 2 then break end
        end
    end

    results.recap(content, resultControls)
    if blank then return end
    local titles = el(content, 'section', 'div', { class = 'section-head' })
    label(titles, 'title', 'section-title grow', '최근 작업')
    if data.root then button(titles, 'new', 'flat', '새 대화', 'plus', newChat, blocked() or data.paused) end
    button(titles, 'board', 'quiet', '작업 보드', 'go', function(ui) navigate(ui, 3) end, blocked())
    local shown = 0
    local list = el(content, 'tasks', 'div', { class = 'list' })
    for _, n in data.nodes do
        line(list, n, function(ui) choose(ui, n) end)
        shown += 1
        if shown == 5 then break end
    end
    if data.truncated then label(content, 'more', 'small tail', '관측된 일부 활동만 표시합니다. 전체 내용은 원본에서 확인하세요.') end
end

-- Keep captions in Tern's text layout engine. Canvas drawing runs do not
-- share glyph advances between the Korean and Latin fallback faces.
local function caption(parent, node, inspecting)
    local x, y, zoom = graph.position(node.key)
    local compact = zoom < .57
    local class = if compact then 'caption miniature' else 'caption'
    if node.key == inspecting then class ..= ' selected' end
    local cue = results.cue(node)
    if cue then class ..= ' ' .. cue end
    local card = el(parent, node.key, 'div', {
        class = class,
        ['--x'] = string.format('%.2fpx', x), ['--y'] = string.format('%.2fpx', y),
        ['--zoom'] = string.format('%.4f', zoom),
    })
    local head = el(card, 'head', 'div', { class = 'row' })
    el(head, 'dot', 'span', { class = 'dot ' .. displayState(node) })
    label(head, 'name', 'bold grow ellipsis', node.name)
    status(head, node)
    label(card, 'title', 'caption-title ellipsis', node.title)
    if not compact then
        label(card, 'activity', 'muted ellipsis', map.activity(node))
        if node.tools then label(card, 'tools', 'small caption-count', '도구 요청 ' .. node.tools .. '건') end
    end
end

local function board(parent, mark, inspecting)
    local space = el(parent, 'board', 'div', {class = 'board' .. graph.shape()})
    local function pointer(ui, ev)
        if graph.pointer(ev) then
            follow = false
            render(ui)
        end
    end
    local plane = el(space, 'plane', 'div', {class = 'plane'})
    mapKey = el(plane, 'map', 'div', {
        class = 'map', canvas = graph.drawing(mark, hovered), ['aria-label'] = '작업 관계도',
        on = { pointerdown = pointer, pointermove = pointer, pointerup = pointer,
            pointercancel = pointer, wheel = pointer },
    }).key
    local captions = el(plane, 'captions', 'div', {class = 'captions', ['aria-hidden'] = 'true'})
    for _, n in data.nodes do caption(captions, n, inspecting) end
    local cap = el(space, 'cap', 'div', {class = 'board-cap'})
    local mode = if follow then '활동 따라가는 중' else '활동 따라가기'
    button(cap, 'follow', if follow then 'flat on' else 'flat', mode, 'target', function(ui)
        if follow then follow = false; render(ui) else focusBoard(ui) end
    end)
    button(cap, 'arrange', 'flat', '자동 정렬', 'graph', function(ui) graph.reset(); render(ui) end)
    local tools = el(space, 'toolbar', 'div', {class = 'board-tools'})
    local function scale(ui, factor)
        follow = false
        graph.zoom(factor)
        render(ui)
    end
    button(tools, 'less', 'icon', '축소', 'minus', function(ui) scale(ui, .8) end)
    label(tools, 'scale', 'zoom', graph.percent())
    button(tools, 'more', 'icon', '확대', 'plus', function(ui) scale(ui, 1.25) end)
    button(tools, 'fit', 'icon', '한눈에 보기', 'fit', function(ui) graph.fit(); render(ui) end)
    local track = el(space, 'sheets', 'nav', {class = 'sheets', ['aria-label'] = '작업 페이지'})
    sheetTrack = track
    for _, n in data.nodes do
        local cls = if n.key == inspecting then 'sheet chosen selected' elseif n.key == mark then 'sheet chosen' else 'sheet'
        button(track, n.key, cls, pageName(n), n.kind, function(ui) inspect(ui, n) end)
    end
    if data.truncated then label(space, 'partial', 'small partial', '일부 기록만 표시 중') end
end

-- The board stays mounted while a card is pinned; the inspector is its sibling.
local function whiteboard(parent)
    if #data.nodes == 0 and not pin then empty(parent, '보드에 표시할 작업이 없어요'); return end
    local live = el(parent, 'live', 'div', {class = if pin then 'live-board inspecting' else 'live-board'})
    local current = pin and inspected()
    if #data.nodes == 0 then empty(live, '보드에 표시할 작업이 없어요')
    else board(live, highlight(), current and current.key) end
    if pin then
        inspector = inspector or require('inspector')
        inspector.render(live, current, inspectorControls)
        inspectorKey = kit.key(live, 'inspector')
    end
end

local deliveryHelp =
    '전달 여부가 확정되지 않아 원본으로 바로 이동할 수 없어요. 같은 메시지를 다시 보내지 말고, Tern으로 돌아가 해당 대화를 직접 확인하세요.'

local function sameChat(c)
    local now = data.chat
    return page == 2 and data.localHost and not data.reviewing and now and now.visible
        and c.token == now.token and c.draftKey == now.draftKey and c.pane == now.pane and c.root == now.root
end

local function canSend(c, route)
    if not sameChat(c) or not c.draftKey or blocked() or data.paused or data.error then return false end
    if route == 'steer' or route == 'after' then return c.canDirect and data.chat.canDirect end
    if route == 'switch' and c.canSwitch and data.chat.canSwitch then return true end
    return c.canSend and data.chat.canSend
end

local function scheduled()
    return data.reservation and data.reservation.active
end

local function canAttach(c)
    return sameChat(c) and c.root and c.draftKey and data.chat.phase ~= 'exited' and not blocked()
        and not data.paused and not data.error
end

local commands = {['/agents']='agents', ['/model']='roles', ['/switch']='switch', ['/live']='voice'}
local effortNames = {
    off='끄기', auto='자동', minimal='최소', low='낮음', medium='보통',
    high='높음', xhigh='매우 높음', max='최대', inherit='상속',
}
local function menuCommand(text)
    return commands[text:match('^%s*(/%a+)%s*$')]
end
local function sendProblem(d, text)
    if #d.files > 0 and menuCommand(text) then return '첨부 파일과 함께 메뉴 명령을 실행할 수 없어요.' end
    return drafts.problem(d, text)
end

local function canOpenMenu(c, kind, gesture)
    if kind ~= 'voice' then return not scheduled() and canSend(c, kind) end
    -- Only the mic can also dictate during work or reopen a pending call.
    return canSend(c) or (not gesture and (canSend(c, 'steer') or (data.livePending and canAttach(c))))
end

local function openMenu(ui, c, kind, gesture)
    if dialog or not canOpenMenu(c, kind, gesture) then return end
    if gesture == 'command' then
        local d = drafts.draft(c.draftKey)
        if not d or #d.files > 0 or menuCommand(d.text) ~= kind then return end
        drafts.setText(d, '')
    end
    -- Prevent the underlying field from handling a menu keystroke as an edit.
    if gesture then editorRevision += 1 end
    if kind == 'voice' then voiceRequest = true else pickerRequest = kind end
    ui.focus('app')
    if kind == 'voice' then ui.send(c.token, 'voice-open', '') else ui.send(c.token, 'picker-open', kind) end
    render(ui)
end

local function addSpeech(ui)
    local v, c = data.voice, data.chat
    if not v or v.phase ~= 'review' or v.id == inserted or not c or not sameChat(c) or c.token ~= v.token
        or c.draftKey ~= v.key or c.root ~= v.root or data.paused then return end
    -- The only write. Preserve the current draft and attachment list; the
    -- existing byte limit and @-reference preview still govern actual sends.
    drafts.append(v.key, v.text)
    inserted = v.id
    editorRevision += 1
    ui.send(v.id, 'voice', 'back')
end

local function dispatch(ui, intent)
    local files = intent.draft.files
    if #files > 0 then
        intent.files = {}
        for i, file in files do intent.files[i] = file.id end
    end
    sending, focusEditor = intent, true
    ui.send(intent.token, intent.route, intent.text)
    render(ui)
end

local function submit(ui, c, d, route)
    if dialog or not sameChat(c) or sendProblem(d, d.text) ~= nil then return end
    local kind = menuCommand(d.text)
    if kind then
        if not route then openMenu(ui, c, kind, 'command') end
        return
    end
    if not canSend(c, route) then return end
    local intent = {route = route or 'send', text = drafts.message(d), token = c.token, session = data.session,
        draft = d, edit = d.edit, filesEdit = d.filesEdit}
    if #d.files == 0 and not d.mayReference then dispatch(ui, intent); return end
    local state = {text = if route == 'after' then '=> ' .. intent.text else intent.text, token = c.token, intent = route}
    state.confirm = function(u)
        if dialog ~= state then return end
        if state.session == data.session and state.root == data.root and canSend(c, route)
            and d.edit == intent.edit and d.filesEdit == intent.filesEdit then
            dialog = nil
            dispatch(u, intent)
        else
            uiNotice = '대화나 첨부 파일이 바뀌었어요. 메시지를 다시 확인해 주세요.'
            closePanel(u)
        end
    end
    showPanel(ui, 'preview', state)
end

local liveControls = {
    label = label, button = button, handoff = handoff, submit = submit, join = join, render = panelControls.render,
    blocked = function() return blocked() or data.paused or data.error or dialog ~= nil end,
}

local function chatComposer(parent, c)
    local d = drafts.draft(c.draftKey, true)
    local draft = d.text
    local problem = sendProblem(d, draft)
    local command = menuCommand(draft)
    local mayReference = d.mayReference
    local preview = mayReference or #d.files > 0
    local dock = el(parent, 'dock', 'div', {class = 'column chat-dock'})
    local form = el(dock, 'form-' .. c.draftKey .. '-' .. editorRevision, 'div', {class = 'column chat-form'})
    editor = el(form, 'input', 'textarea', {
        class = 'message', rows = '3', value = draft, ['aria-label'] = '메시지',
        readonly = if sending or data.voice then 'true' else nil,
        placeholder = if c.pane then '이어 할 일을 적어 주세요…' else '무엇을 도와드릴까요?',
        keys = {['ctrl+enter'] = 'send', ['cmd+enter'] = 'send', ['alt+p'] = 'models'},
        on = {
            shortcut = function(ui, ev)
                if ev.value == 'send' then submit(ui, c, d)
                elseif ev.value == 'models' then openMenu(ui, c, 'switch', 'shortcut') end
            end,
            keydown = function(ui, ev)
                if linuxExitKey(ev) then requestExit(ui)
                elseif ev.alt and not ev.shift and not ev.primary and not ev.secondary and ev.value:lower() == 'p' then
                    openMenu(ui, c, 'switch', 'shortcut')
                elseif ev.value == 'Enter' and not ev.shift and menuCommand(d.text) then
                    submit(ui, c, d)
                end
            end,
            input = function(ui, ev)
                if sending or not sameChat(c) or pickerRequest or data.picker or data.voice then return end
                drafts.setText(d, ev.value)
                if sendProblem(d, ev.value) ~= problem or menuCommand(ev.value) ~= command
                    or d.mayReference ~= mayReference then render(ui) end
            end,
        },
    }).key
    if #d.files > 0 then
        local chips = el(form, 'attachments', 'div', {class = 'attachments', role = 'group', ['aria-label'] = '첨부 파일'})
        for _, file in d.files do
            local chip = el(chips, file.id, 'div', {class = 'attach-chip', title = file.path})
            icon(chip, 'file', 'glyph tiny')
            local basename = file.path:match('[^/]+$') or file.path
            label(chip, 'name', 'ellipsis', basename)
            button(chip, 'remove', 'icon attach-remove', basename .. ' 첨부 삭제', 'x', function(ui)
                if sameChat(c) and not dialog and not sending then
                    drafts.remove(d, file.id)
                    ui.focus(editor)
                    render(ui)
                end
            end, sending ~= nil)
        end
    end
    if d.issue then
        el(form, 'issue', 'span', {class = 'small attach-issue', role = 'status', text = d.issue})
    end
    local actions = el(form, 'actions', 'div', {class = 'row chat-actions'})
    local locked = not canSend(c)
    button(actions, 'attach', 'icon attach-open', '파일 첨부', 'paperclip', function(ui) showPanel(ui, 'attach') end, not canAttach(c))
    button(actions, 'voice', 'icon voice-open', '받아쓰기와 Live 음성 대화', 'mic',
        function(ui) openMenu(ui, c, 'voice') end, not canOpenMenu(c, 'voice'))
    el(actions, 'root', 'span', {class = 'small grow ellipsis chat-project-path',
        text = c.root or '작업 폴더 확인 필요', title = c.root})
    button(actions, 'agents', 'flat agent-settings', '에이전트', 'team',
        function(ui) openMenu(ui, c, 'agents') end, locked or scheduled())
    button(actions, 'roles', 'icon role-settings', '모델과 역할 설정  ·  /model', 'adjust',
        function(ui) openMenu(ui, c, 'roles') end, locked or scheduled())
    local model = c.model or 'OMP 기본 설정'
    if c.effort then model ..= '  ·  ' .. (effortNames[c.effort] or c.effort) end
    button(actions, 'model', 'flat model-name', model, 'down',
        function(ui) openMenu(ui, c, 'switch') end, not canOpenMenu(c, 'switch'))
    if c.canInterrupt then
        button(actions, 'stop', 'icon submit stop', '응답 중지', 'stop', function(ui)
            if sameChat(c) and not blocked() and not data.paused then
                ui.focus(editor)
                ui.send(c.token, 'interrupt', '')
            end
        end, data.paused or blocked())
    else
        local name = if command == 'voice' then '음성 열기' elseif command then '설정 열기' elseif preview then '파일 참조가 있는 메시지 미리보기' else '전송'
        button(actions, 'send', 'icon submit send', name, 'up', function(ui) submit(ui, c, d) end, locked or problem ~= nil)
    end
    if c.phase == 'working' and not command then
        controls.actions(dock, c, liveControls, problem)
        return
    end
    local hint = el(dock, 'hint', 'div', {class = 'row send-hint'})
    if problem and problem ~= '' then label(hint, 'limit', 'small waiting', problem)
    elseif command and not canOpenMenu(c, command, 'command') then
        label(hint, 'cmd', 'small', '이 명령은 응답이나 예약이 끝난 뒤 사용할 수 있어요.')
    elseif command == 'voice' then label(hint, 'cmd', 'small working', 'Enter로 음성 열기  ·  통화는 아직 시작하지 않아요.')
    elseif command then label(hint, 'cmd', 'small working', 'Enter로 설정 열기  ·  메시지로 전송하지 않아요.')
    elseif mayReference then label(hint, 'policy', 'small', 'OMP가 본문의 @ 경로에서 파일을 읽을 수 있어요. 보내기 전에 메시지를 확인하세요.')
    elseif #d.files > 0 then label(hint, 'policy', 'small', '첨부 경로와 최종 메시지를 확인한 후에만 전송해요.')
    elseif not c.pane then label(hint, 'policy', 'small', '설정, 음성 입력이나 전송을 선택하면 설치된 OMP를 시작해요.') end
    if data.sendShortcut and not command and not locked then
        label(hint, 'keys', 'small send-keys', data.sendShortcut .. (if preview then '로 미리보기' else '로 전송'))
    end
end

-- Tern snapshots contain fresh tables. Retain one row dependency per
-- unchanged position, only for the lifetime of this transcript node.
local function messageStamp(messages, c)
    local cache = kit.slot(messages)
    local rows = cache.rows
    local changed = not rows or cache.key ~= c.draftKey or cache.pane ~= c.pane
        or cache.root ~= c.root or cache.session ~= data.session
    if changed then
        rows = {}
        cache.rows, cache.key, cache.pane, cache.root, cache.session = rows, c.draftKey, c.pane, c.root, data.session
    elseif cache.snapshot == c.messages then return cache end
    for i, msg in c.messages do
        local old = rows[i]
        if not old or old.id ~= msg.id or old.role ~= msg.role or old.text ~= msg.text or old.cut ~= msg.cut then
            rows[i], changed = msg, true
        end
    end
    for i = #rows, #c.messages + 1, -1 do rows[i], changed = nil, true end
    cache.snapshot = c.messages
    if changed then cache.version = (cache.version or 0) + 1 end
    return cache
end

local function jump(ui, msg)
    local c = data.chat
    if not c or not transcript or not sameChat(c) or c.messages[msg.id - c.first + 1] ~= msg then return end
    local key = kit.key(transcript, msg.id)
    if not view.has(key) then return end
    ui.focus(key)
    ui.scroll_into_view(key, 'center')
end

local function loadOlder(ui, c, scroll)
    if not sameChat(c) or not c.more or (olderRequest and olderRequest.busy) or blocked() or data.paused then return end
    olderRequest = {token = c.token, key = c.draftKey, busy = true,
        first = if #c.messages > 0 then c.messages[1].id else nil}
    ui.focus(scroll)
    ui.send(c.token, 'older', '')
    render(ui)
end

local function chat(parent)
    controls = controls or require('control_ui')
    local c = data.chat
    if opening or not c then
        label(parent, 'opening', 'muted empty', '대화를 준비하고 있어요.')
        return
    end
    local current = byKey[c.origin]
    local blank = (not c.pane and c.phase == 'draft') or (c.prepared and c.phase == 'ready')
    local top = el(parent, 'threads', 'div', {class = 'row threads'})
    local choices = el(top, 'choices', 'nav', {class = 'choices grow', ['aria-label'] = '열린 대화'})
    for _, n in data.nodes do
        if n.chat then
            local title = if n.gap or n.prompt or n.reply then n.title else '새 대화  ·  ' .. (n.model or n.name)
            button(choices, n.key, if current == n then 'flat chosen' else 'flat', title, 'chat',
                function(ui) openChat(ui, 'select', n) end, blocked())
        end
    end
    button(top, 'search', 'icon chat-search', '대화와 작업 검색', 'search', function(ui) showPanel(ui, 'search') end, blocked())
    if c.pane or not blank or c.error then button(top, 'new', 'flat', '새 대화', 'plus', newChat, blocked() or data.paused) end
    local body = el(parent, 'chat', 'section', {class = if blank then 'column chat-page compose' else 'column chat-page'})
    if blank then
        local intro = el(body, 'intro', 'div', {class = 'column chat-intro'})
        ring(intro)
        label(intro, 'title', 'page-title', '무엇을 함께 할까요?')
    else
        local scroll = el(body, 'log-' .. (c.draftKey or 'unavailable'), 'div', {class = 'scroll transcript', follow = true,
            tabindex = '-1', ['aria-label'] = '대화 기록'})
        if c.more then
            local loading = olderRequest and olderRequest.busy
            button(scroll, 'older', 'flat older-messages', if loading then '이전 메시지를 읽는 중' else '이전 메시지 불러오기',
                'up', function(ui) loadOlder(ui, c, scroll.key) end, blocked() or loading or data.paused)
        end
        if c.partial then label(scroll, 'partial', 'small', '대화의 일부만 표시해요. 전체 기록은 원본 OMP에서 확인하세요.') end
        local messages = el(scroll, 'messages', 'div')
        transcript = messages
        local cache = messageStamp(messages, c)
        if not kit.memo(messages, cache.version) then
            local listKey, draftKey, pane, root, session = messages.key, c.draftKey, c.pane, c.root, data.session
            local function copyMessage(parentRow, index, msg)
                button(parentRow, 'copy', 'icon copy-message', '표시된 메시지 복사', 'copy', function(ui)
                    local now = data.chat
                    local visible = now and now.messages[index]
                    if transcript and transcript.key == listKey and now and now.visible and now.draftKey == draftKey
                        and now.pane == pane and now.root == root and data.session == session
                        and visible and visible.id == msg.id and visible.text == msg.text then
                        copy(ui, visible.text)
                    end
                end)
            end
            for i, msg in cache.rows do
                local row = el(messages, msg.id, 'div', {class = if msg.role == 'user' then 'row outgoing' else 'answer',
                    tabindex = '-1'})
                -- A move changes the index captured by copyMessage, so the
                -- stamp above only reuses a dependency at the same index.
                if kit.memo(row, msg) then continue end
                if msg.role == 'user' then
                    local words = el(row, 'body', 'div', {class = 'column question-wrap'})
                    label(words, 'text', 'question', msg.text)
                    if msg.cut then label(words, 'cut', 'small message-cut', '표시 길이 제한 · 일부 메시지') end
                    copyMessage(row, i, msg)
                elseif msg.role == 'assistant' then
                    local name = el(row, 'from', 'div', {class = 'row'})
                    ring(name)
                    label(name, 'name', 'bold grow', 'Cataly')
                    copyMessage(name, i, msg)
                    label(row, 'text', 'prose', msg.text)
                    if msg.cut then label(row, 'cut', 'small message-cut', '표시 길이 제한 · 일부 메시지') end
                end
            end
        end
        if c.pending then
            local row = el(scroll, 'pending', 'div', {class = 'row outgoing unconfirmed'})
            label(row, 'text', 'question question-wrap', c.pending)
        end
        if #c.messages == 0 and not c.pending then label(scroll, 'none', 'muted', '아직 표시할 메시지가 없어요.') end
        controls.history(scroll, c, liveControls)
    end
    controls.phase(body, c, current, sending, liveControls, data.livePending)
    controls.reservation(body, data.reservation, liveControls)
    controls.status(body, c, liveControls)
    if c.error and c.error ~= c.recovery then notice(body, 'error', c.error) end
    if current and current.delivery == 'unconfirmed' and not c.recovery and not c.error then
        notice(body, 'delivery', deliveryHelp)
    end
    if c.draftKey and c.phase ~= 'exited' then chatComposer(body, c) end
end

local function pathInProject(path)
    return (if data.root == '/' then '' else data.root) .. '/' .. path
end

local function reviewIsCurrent(selection)
    local e = data.reviewExcerpt
    local f = data.files
    return page == 4 and data.localHost and data.reviewing and f and f.view and not f.busy and not f.disconnected
        and e and e.id == selection.id and f.view.path == e.path and (f.view.diff == true) == e.diff and f.view.offset == e.offset
        and data.session == selection.session and data.root == selection.root
end

local function reviewFeedback(ui, selection)
    if not reviewIsCurrent(selection) or blocked() or not selection.first or not selection.last then return end
    local e = data.reviewExcerpt
    local base = if e.diff then 0 else e.offset
    local source = if e.diff then '표시된 변경 비교' else '표시된 파일'
    local provenance = ('%s에서 인용 · %s\n바이트 범위: %d–%d (끝 제외%s)'):format(source,
        pathInProject(e.path), base + selection.first, base + selection.last, if e.diff then ', 비교 표시본 기준' else '')
    quoteInChat(ui, 'new', nil, provenance .. '\n\n' .. e.text:sub(selection.first + 1, selection.last))
end

local function reviewExcerpt(parent, selection)
    local e = data.reviewExcerpt
    local body = el(parent, 'excerpt', 'div', {class = 'column review-selection'})
    local function selectText(ui, ev)
        if not reviewIsCurrent(selection) or not ev.anchor or not ev.caret then return end
        local first, last = math.min(ev.anchor, ev.caret), math.max(ev.anchor, ev.caret)
        if first == last or first < 0 or last > #e.text then first, last = nil, nil end
        if selection.first ~= first or selection.last ~= last then
            selection.first, selection.last = first, last
            render(ui)
        end
    end
    label(body, 'instructions', 'small', if e.cut then '표시본 앞부분이에요. 인용할 부분을 선택하세요.'
        else '인용할 부분을 선택하세요. 작성창으로만 옮기고 자동으로 보내지 않아요.')
    local field = el(body, 'text-' .. e.id, 'textarea', {class = 'review-excerpt-text', value = e.text, readonly = 'true',
        ['aria-label'] = '표시된 파일에서 인용할 텍스트', on = {pointerup = selectText, click = selectText, keyup = selectText}})
    if reviewFocus == true then reviewFocus = field.key end
    local foot = el(body, 'actions', 'div', {class = 'row review-actions'})
    label(foot, 'range', 'small grow', if selection.first
        then (selection.last - selection.first) .. '바이트 선택됨' else '선택된 텍스트 없음')
    button(foot, 'cancel', 'quiet', '검토 보기로', 'back', function(ui)
        ui.focus('app')
        reviewSelection = nil
        render(ui)
    end)
    button(foot, 'feedback', 'primary review-feedback', '인용해 피드백 쓰기', 'chat',
        function(ui) reviewFeedback(ui, selection) end, not selection.first or blocked() or data.paused)
end

local function computer(parent)
    local f = data.files
    if not data.reviewing or not f then
        local scroll = el(parent, 'computer', 'div', {class = 'scroll'})
        local content = el(scroll, 'content', 'section', {class = 'content'})
        label(content, 'title', 'page-title', '이 컴퓨터')
        label(content, 'desc', 'muted', '현재 Tern 세션의 폴더를 Cataly 호스트에서 읽고, 한 파일의 변경 전후를 비교합니다.')
        local source = el(content, 'source', 'div', {class = 'project'})
        icon(source, 'folder')
        label(source, 'path', 'grow path', data.root or '로컬 터미널에서 프로젝트 폴더를 열어 주세요.')
        if data.root then
            button(source, 'open', 'primary', if f and f.pin then '검토 계속' else '파일 검토', 'go', function(ui) reading(ui, 'open', data.root) end)
        end
        label(content, 'policy', 'small', '읽기 전용  ·  파일 내용은 모델에 보내지 않아요.')
        return
    end
    local review = el(parent, 'files', 'div', {class = 'review'})
    local bar = el(review, 'header', 'div', {class = 'row file-bar'})
    if not f.busy then button(bar, 'up', 'icon', '검토 폴더 닫기', 'back', function(ui) reading(ui, 'leave') end) end
    label(bar, 'path', 'grow ellipsis', data.root)
    if f.busy then label(bar, 'busy', 'muted', '호스트에서 읽는 중…')
    elseif f.disconnected then button(bar, 'open', 'flat', '다시 연결', 'refresh', function(ui) reading(ui, 'open', data.root) end)
    elseif f.pin then
        label(bar, 'pin', 'pin-path ellipsis', '기준  ·  ' .. f.pin)
        button(bar, 'release', 'flat', '해제', nil, function(ui) reading(ui, 'release') end)
        button(bar, 'compare', 'primary', '비교', nil, function(ui) reading(ui, 'compare') end)
    end
    notice(review, 'warn', f.error)
    local both = el(review, 'both', 'div', {class = 'file-body'})
    local list = el(both, 'listing', 'section', {class = 'file-list'})
    local folder = el(list, 'folder', 'div', {class = 'row folder'})
    local blocked = f.busy or f.disconnected
    if f.dir ~= '' then button(folder, 'parent', 'icon', '상위 폴더', 'up', function(ui) reading(ui, 'up') end, blocked) end
    label(folder, 'label', 'ellipsis grow', if f.dir == '' then '파일' else f.dir)
    button(folder, 'refresh', 'icon', '처음부터 읽기', 'refresh', function(ui) reading(ui, 'reload') end, blocked)
    if f.page and f.page > 1 then label(list, 'page', 'small', '목록 ' .. f.page .. '쪽') end
    for i, entry in f.entries do
        local here = if f.dir == '' then entry.name else f.dir .. '/' .. entry.name
        local cls = if f.view and here == f.view.path then 'file-row chosen' else 'file-row'
        button(list, i, cls, entry.name, if entry.directory then 'folder' else 'file', function(ui) reading(ui, 'pick', here) end, blocked)
    end
    if f.more then button(list, 'more', 'flat', '다음 목록', 'chevron', function(ui) reading(ui, 'more') end, blocked) end
    if f.skipped then label(list, 'skip', 'small tail', '링크 등 일부 항목은 제외됐어요.') end
    if #f.entries == 0 and not f.busy and not f.error then label(list, 'empty', 'muted', '표시할 항목이 없어요.') end
    local doc = el(both, 'document', 'div', {class = 'document'})
    local file = f.view
    if not file then
        label(doc, 'empty', 'muted doc-empty', if f.busy then '내용을 확인하고 있어요.' else '목록에서 검토할 텍스트 파일을 선택하세요.')
        return
    end
    local info = el(doc, 'meta', 'div', {class = 'row file-info'})
    el(info, 'path', 'span', {class = 'ellipsis grow bold', text = (if file.diff then '변경  /  ' else '') .. file.path, title = file.path})
    if not blocked and file.bytes > 0 then
        button(info, 'copy', 'icon review-copy', '파일 검토의 표시본 전체 복사', 'copy', function(ui) reading(ui, 'copy', file.path) end)
        button(info, 'excerpt', 'icon review-excerpt', '표시된 내용에서 인용할 부분 선택', 'chat',
            function(ui) reading(ui, 'excerpt', file.path) end)
    end
    if not blocked and not file.diff then
        if file.offset > 0 then button(info, 'prev', 'icon', '이전 쪽', 'back', function(ui) reading(ui, 'prev') end) end
        if file.offset + file.bytes < file.total then button(info, 'next', 'icon', '다음 쪽', 'chevron', function(ui) reading(ui, 'next') end) end
        if not f.pin then button(info, 'baseline', 'primary', '현재 파일을 기준으로', nil, function(ui) reading(ui, 'pin', file.path) end) end
    end
    if file.bytes == 0 then
        local message = if f.busy then '내용을 확인하고 있어요.'
            elseif f.disconnected or f.error then '표시할 내용을 확인하지 못했어요.'
            elseif not file.diff then '빈 파일이에요.'
            elseif f.pin == file.path and file.offset == 0 and file.total == 0 then '기준과 같은 내용이에요.'
            else '비교 결과를 확인하지 못했어요.'
        label(doc, 'empty', 'muted doc-empty', message)
    elseif reviewSelection and reviewIsCurrent(reviewSelection) then
        reviewExcerpt(doc, reviewSelection)
    else
        fileEmbed = el(doc, 'preview', 'div', { class = 'preview' }).key
    end
end

local function step(ui, delta)
    local pos = 0
    for i, n in data.nodes do if n.key == selected then pos = i end end
    local nextRow = data.nodes[math.clamp(pos + delta, 1, math.max(1, #data.nodes))]
    if not nextRow then return end
    selected, follow = nextRow.key, false
    if pin then
        pin = identify(nextRow)
        graph.reveal(selected)
    else
        graph.aim(selected)
    end
    render(ui)
    if sheetTrack then ui.scroll_into_view(kit.key(sheetTrack, selected), 'nearest') end
end
local function clearDialog(ui)
    if not dialog then return true end
    if dialog.kind == 'projects' and data.projects and data.projects.busy then
        -- Leave the modal trap in place until the window acknowledges cancel.
        if not dialog.cancelling then
            dialog.cancelling = true
            ui.send('projects', 'cancel', '')
        end
        return false
    end
    dialog = nil
    return true
end

closePanel = function(ui)
    clearDialog(ui)
    render(ui)
end

showPanel = function(ui, kind, state)
    if blocked() then return end
    if (kind == 'projects' or kind == 'search') and (not data.localHost or navigationLocked()) then return end
    if (kind == 'attach' or kind == 'preview') and (not data.localHost or data.reviewing or data.paused) then return end
    if kind == 'attach' and (not data.chat or not canAttach(data.chat)) then return end
    if not clearDialog(ui) then render(ui); return end
    state = state or {}
    state.kind, state.first, state.session, state.root = kind, true, data.session, data.root
    if kind == 'attach' then state.token = data.chat.token end
    if kind == 'preview' then uiNotice = nil end
    dialog = state
    if kind == 'settings' then ui.send('workspace', 'preferences', '') end
    if kind == 'search' and data.reviewing then
        reviewSearch += 1
        state.reviewSearch = tostring(reviewSearch)
        ui.send('review', 'search', state.reviewSearch)
    end
    render(ui)
end

local function exitOverlay(ui)
    ui.send('workspace', 'close', '')
end

local function exitConfirmation(leave, clean)
    local state = {kind = 'discard', first = true, clean = clean}
    state.confirm = function(u)
        if dialog ~= state or blocked() then return end
        closePanel(u)
        leave(u)
    end
    return state
end

requestExit = function(ui, action)
    if blocked() or (dialog and dialog.kind == 'discard') then return end
    local leave = action or exitOverlay
    if not drafts.dirty() then
        if clearDialog(ui) then leave(ui) else render(ui) end
        return
    end
    showPanel(ui, 'discard', exitConfirmation(leave, false))
end

switchPicker = function(ui, kind)
    if blocked() or data.reviewing or data.paused then return end
    local c = data.chat
    if c and canOpenMenu(c, kind) then
        closePanel(ui)
        openMenu(ui, c, kind)
    elseif page ~= 2 then
        closePanel(ui)
        openChat(ui, if c and c.root == data.root then 'show' else 'new')
        uiNotice = '대화 작성창에서 선택한 설정을 열 수 있어요.'
    end
end

local function currentNode(prior)
    local n = prior and byKey[prior.key]
    if n and n.pane == prior.pane and n.source == prior.source and n.kind == prior.kind then return n end
end

local function resultFeedback(ui, n, quote)
    if not isCurrent(n) or not n.source or not quote then return end
    local content = ('응답에서 인용 · %s\n작업: %s\n\n%s'):format(n.name, n.title, quote)
    quoteInChat(ui, 'select', n, content)
end

resultControls = {
    label = label, button = button, icon = icon, line = line, status = status, composer = composer,
    choose = choose, agentAt = agentAt, join = join, openChat = openChat, empty = empty,
    render = function(ui) render(ui) end, copy = copy, feedback = resultFeedback,
    embed = function(key) resultEmbed = key end,
}
-- Read-only: target actions exist only for the node the pin still holds.
inspectorControls = {
    label = label, button = button, icon = icon, status = status, badge = results.badge, notice = results.notice,
    close = function(ui)
        if not pin then return end
        release(ui, inspectorKey)
        render(ui)
    end,
    details = function(ui)
        local n = inspected()
        if n then choose(ui, n) end
    end,
    origin = function(parent, n)
        if n and n == inspected() then results.origin(parent, n, resultControls) end
    end,
    current = function(n) return n ~= nil and n == inspected() and results.current(n) end,
}
local dialogControls = {
    label = label, button = button, icon = icon, render = panelControls.render, close = closePanel,
    deskFrame = deskFrame, deskHeading = deskHeading, current = function(state) return dialog == state end,
    choose = choose, openChat = openChat, navigate = navigate, copy = copy, theme = toggleTheme,
    show = showPanel, jump = jump, switchPicker = switchPicker, leaveReview = leaveReview,
    draft = function(ui, c)
        if sameChat(c) and editor then ui.focus(editor)
        elseif data.chat == c and not c.visible and c.root == data.root then openChat(ui, 'show') end
    end,
}

-- Arrow keys step the board only while focus is outside the inspector, so its
-- own scrolling region keeps them.
local function trackFocus(ui, ev)
    local inside = within(ev.target)
    if inside ~= inspectorFocus then
        inspectorFocus = inside
        render(ui)
    end
end

local function shortcut(ui, ev)
    local action = ev.value
    if data.voice then
        if action == 'back' or action == 'exit' then ui.send(data.voice.id, 'voice', 'back') end
        return
    end
    if data.picker then
        if action == 'back' then picker.back(ui, data.picker, panelControls) end
        return
    end
    if dialog then
        if action == 'back' then closePanel(ui)
        elseif action == 'exit' then requestExit(ui) end
        return
    end
    if blocked() then return end
    if action == 'back' then
        if page == 2 then navigate(ui, 1)
        elseif page == 5 then navigate(ui, previous)
        elseif page == 3 and pin then release(ui, ev.target); render(ui)
        elseif reviewSelection then reviewSelection = nil; ui.focus('app'); render(ui)
        elseif data.reviewing then reading(ui, 'leave')
        else requestExit(ui) end
    elseif action == 'exit' then requestExit(ui)
    elseif action == 'search' then showPanel(ui, 'search')
    elseif action == 'next' then step(ui, 1)
    elseif action == 'prev' then step(ui, -1)
    elseif action == 'board' then navigate(ui, 3)
    elseif action == 'side' then sidebar = not sidebar; render(ui)
    elseif action == 'focus' then focusBoard(ui, ev.target)
    elseif action == 'fit' then graph.fit(); render(ui) end
end

local function originalVoice(ui)
    local v = data.voice
    if not v then return end
    local setup = v.phase == 'setup'
    if not setup and v.phase ~= 'live' and v.phase ~= 'unknown' then return end
    local owner = byKey[data.liveOrigin]
    if setup and not owner then return end
    ui.send(v.id, 'voice', 'handoff')
    data.voice = nil
    if owner then join(ui, owner, setup) else requestExit(ui) end
end

render = function(ui)
    local priorFile, priorResult, modalFocus = fileEmbed, resultEmbed, nil
    -- Query edits and voice levels only change the modal. A fresh host
    -- snapshot must still update the transcript and its scroll anchors.
    local underlay = if data.voice or (dialog and dialog.kind == 'search' and (page == 2 or data.reviewing)) then data else nil
    view.render(ui, '', nil, function(root)
        local keys = {escape = 'back', ['ctrl+b'] = 'side', ['cmd+b'] = 'side', ['ctrl+3'] = 'board', ['cmd+3'] = 'board',
            ['ctrl+k'] = 'search', ['cmd+k'] = 'search'}
        if data.shortcut then keys[if data.shortcut == '⌘⌥Y' then 'cmd+alt+y' else 'alt+shift+y'] = 'exit' end
        if page == 3 then
            if not (pin and inspectorFocus) then keys.down = 'next'; keys.up = 'prev' end
            keys.f = 'focus'; keys['0'] = 'fit'
        end
        local app = el(root, 'app', 'div', {class = if sidebar then 'halo' else 'halo collapsed',
            tabindex = '0', keys = keys, on = {shortcut = shortcut, focusin = trackFocus}, ['aria-label'] = 'Cataly'})
        if sidebar then rail(app, underlay) end
        local main = el(app, 'main', 'div', {class = 'main'})
        if not kit.memo(main, underlay) then
            fileEmbed, resultEmbed, editor, transcript = nil, nil, nil, nil
            mapKey, sheetTrack, inspectorKey = nil, nil, nil
            header(main)
            notice(main, 'paused', if data.paused then '업데이트 일시 중단  ·  마지막 확인 ' .. (data.checked or '불가') .. '  ·  이전 상태를 표시합니다.' else nil)
            notice(main, 'notice', data.notice)
            if data.livePending and not data.voice then
                notice(main, 'live', 'Live 종료 미확인 · 마이크와 요금이 계속될 수 있어요. 대화의 마이크 버튼이나 원본 OMP에서 확인하세요.')
            end
            notice(main, 'ui-notice', uiNotice)
            if data.error or not data.localHost then
                notice(main, 'error', data.error or '이 화면은 로컬 Tern 세션에서만 사용할 수 있어요.')
            elseif page == 1 then home(main)
            elseif page == 2 then chat(main)
            elseif page == 3 then whiteboard(main)
            elseif page == 4 then computer(main)
            else
                local node = active()
                local owner = node and agentAt(node.pane)
                if (node and node.delivery) or (owner and owner.delivery) then notice(main, 'delivery', deliveryHelp) end
                results.detail(main, node, resultControls)
                composer(main, node)
            end
        end
        if data.voice then
            voice = voice or require('voice_ui')
            modalFocus = voice.render(app, data.voice, panelControls, addSpeech, originalVoice, data.liveOrigin ~= nil)
        elseif data.picker then
            picker = picker or require('picker_ui')
            modalFocus = picker.render(app, ui, data.picker, panelControls)
        elseif dialog then
            panels = panels or require('panels')
            dialog.blocked = (dialog.cancelling or blocked()) and true or false
            local c = data.chat
            dialog.chatLocked = not data.root or scheduled() or (page == 2 and (not c or not canSend(c)))
                or (page ~= 2 and c and c.root == data.root and not c.canSend)
            modalFocus = panels.render(app, ui, data, dialog, dialogControls)
            dialog.first = false
        end
    end)
    if fileEmbed and fileEmbed ~= priorFile then ui.embed(fileEmbed, 'native', 'preview') end
    if resultEmbed and resultEmbed ~= priorResult then ui.embed(resultEmbed, 'native', 'result') end
    if modalFocus then ui.focus(modalFocus)
    elseif not blocked() and not dialog and page == 2 and focusEditor and editor then
        ui.focus(editor)
        focusEditor = false
    elseif type(reviewFocus) == 'string' then ui.focus(reviewFocus) end
    reviewFocus = nil
end

local function receiveAttachments(c, receipts)
    if attachmentAck and (not c or c.token ~= attachmentAck.token) then attachmentAck = nil end
    if not c or not c.draftKey or not c.visible or data.reviewing or not receipts then return end
    local last = seenAttachment or 0
    for _, receipt in receipts do
        if receipt.token == c.token and receipt.id > last then
            drafts.attachment(drafts.draft(c.draftKey, true), receipt)
            last = receipt.id
        end
    end
    if last > (seenAttachment or 0) then
        seenAttachment = last
        -- Replica permits ui.send only from its event hook. Coalesce until
        -- the next real interaction; never generate an event from a render.
        attachmentAck = {token = c.token, id = last}
    end
end

local function finishOpening(c)
    local op = opening
    if not op then return end
    if not c or op.session ~= data.session or data.error then opening = nil; return end
    if not c.visible or (op.token == c.token and (op.op == 'new' or (op.owner and op.owner.pane ~= c.pane))) then
        if c.error then opening = nil end
        return
    end
    opening = nil
    if not c.draftKey then return end
    local owner, node = currentNode(op.owner), currentNode(op.node)
    local matched = if op.op == 'new' then not c.pane and c.root == op.root
        elseif op.op == 'select' then owner and node and node.source == owner.surface
            and c.origin == owner.key and c.pane == owner.pane
        else true
    if matched then
        if op.memo then
            local text = drafts.memo(op.memo)
            if text ~= '' then
                local d = drafts.draft(c.draftKey)
                if not d or (d.text == '' and #d.files == 0) then
                    drafts.append(c.draftKey, text)
                    drafts.setMemo(op.memo, '')
                else
                    uiNotice = '담당 대화에 기존 초안이 있어 메모는 작업 페이지에 남겨 두었어요.'
                end
            end
        end
        if op.text then
            drafts.append(c.draftKey, op.text)
            if op.neutralized then uiNotice = '@가 파일 참조로 처리되지 않도록 인용문과 출처에서는 ＠로 바꿨어요.' end
        end
    elseif op.text then uiNotice = '대화가 바뀌어 인용을 적어 넣지 않았어요.' end
end

local function update(ui, model)
    local old = data
    if model.voiceDelta then
        if old and old.voice and model.voiceDelta.id == old.voice.id then
            old.voice = model.voiceDelta
            render(ui)
        end
        return
    end
    if old and old.voice and not model.voice then focusEditor = page == 2 end
    voiceRequest = nil
    local oldPicker = old and old.picker
    local activated = old and model.projects and model.projects.changed > (old.projects and old.projects.changed or 0)
    data = model
    table.clear(byKey)
    for _, n in model.nodes do byKey[n.key] = n end
    resultControls.byKey = byKey
    results.sync(model)

    local c = model.chat
    if model.picker then pickerRequest = nil
    elseif oldPicker or (pickerRequest and (not c or c.error or model.notice)) then
        if picker then picker.reset() end
        pickerRequest, focusEditor = nil, page == 2
    end
    if sending then
        if c and model.session == sending.session and (c.accepted == sending.token or c.rejected == sending.token) then
            -- Acceptance is not delivery. Remount the field before allowing
            -- edits again so queued input from the old field cannot apply.
            if c.accepted == sending.token then drafts.accepted(sending) end
            sending, focusEditor = nil, page == 2
            editorRevision += 1
        elseif not c or model.session ~= sending.session or c.token ~= sending.token then
            sending = nil
            editorRevision += 1
            uiNotice = '이전 요청의 접수 여부를 확인할 수 없어요. 같은 메시지를 다시 보내지 말고 원본 대화를 확인하세요.'
        end
    end
    if activated then
        dialog, selected, opening, uiNotice, pin = nil, nil, nil, nil, nil
        page, focusEditor, follow = 2, true, false
    elseif old and old.reviewing and page == 4 and not model.reviewing and model.reviewResult then
        previous, page, selected, follow = 4, 5, model.reviewResult, false
        uiNotice = nil
        ui.focus('app')
    elseif dialog and dialog.cancelling then
        if not model.projects or not model.projects.busy then dialog = nil end
    elseif dialog and dialog.kind ~= 'discard' and (model.picker or not model.localHost
        or dialog.session ~= model.session or dialog.root ~= model.root
        or (dialog.token and (not c or dialog.token ~= c.token))) then
        if dialog.kind == 'preview' and dialog.intent then
            uiNotice = '진행 중인 작업이 바뀌어 지시를 보내지 않았어요. 초안을 다시 확인해 주세요.'
            focusEditor = page == 2
        end
        dialog = nil
    end
    receiveAttachments(c, model.attachments)
    finishOpening(c)
    if old and old.choosing and not model.choosing and old.session == model.session and old.chat
        and c and sameChat(old.chat) and not blocked() then
        focusEditor = true
    end
    if dialog and dialog.kind == 'projects' and old and old.projects and old.projects.busy
        and model.projects and not model.projects.busy then
        dialog.first = true
    end
    if dialog and dialog.kind == 'discard' and dialog.clean and drafts.dirty() then
        -- An in-flight file check can finish after a formerly clean exit was
        -- requested. The confirmation must now disclose the staged draft.
        dialog.clean, dialog.first = false, true
    end
    if page == 2 and c and c.visible then selected = c.origin end

    local e = model.reviewExcerpt
    if e and e.id ~= seenExcerpt then
        seenExcerpt = e.id
        if page == 4 and model.reviewing then
            reviewSelection, reviewFocus = {id = e.id, session = model.session, root = model.root}, true
        end
    elseif reviewSelection and not reviewIsCurrent(reviewSelection) then reviewSelection = nil end

    local anchor = if pin then (inspected() and pin.key) elseif follow then nil else selected
    graph.sync(model.nodes, pin ~= nil, anchor)
    if follow and model.focus ~= selected then
        selected = model.focus
        if page == 3 then graph.aim(selected) end
    end
    if model.closeRequest and model.closeRequest ~= seenClose then
        seenClose = model.closeRequest
        if not blocked() and not dialog then
            dialog = exitConfirmation(exitOverlay, not drafts.dirty())
        elseif not (dialog and dialog.kind == 'discard') then
            uiNotice = '열린 창을 닫거나 확인이 끝난 뒤 다시 시도해 주세요.'
        end
    end

    local older = olderRequest
    local prepended = older and older.first and c and #c.messages > 0 and c.messages[1].id < older.first
    if older then
        older.busy = false
        if not c or c.token ~= older.token or c.draftKey ~= older.key or c.error or not c.more or prepended then
            olderRequest = nil
        end
    end
    results.observe(page == 3)
    render(ui)
    if prepended and transcript and sameChat(c) and c.token == older.token and c.draftKey == older.key then
        local key = kit.key(transcript, older.first)
        if view.has(key) then ui.scroll_into_view(key, 'start') end
    end
end
local function reportDirty(ui)
    -- Feedback can arrive as a draft in the next receipt. Report conservatively
    -- during that gap so a window-level command cannot silently close it.
    local dirty = drafts.dirty() or (opening ~= nil and opening.text ~= nil)
    if dirty ~= reportedDirty then
        reportedDirty = dirty
        ui.send('workspace', 'dirty', if dirty then '1' else '0')
    end
end

return {
    mount = function(ui, model) update(ui, model); ui.focus('app') end,
    update = update,
    event = function(ui, ev)
        if attachmentAck and (ev.ev == 'click' or ev.ev == 'input' or ev.ev == 'shortcut'
            or ev.ev == 'keydown' or ev.ev == 'pointerdown' or ev.ev == 'hit') then
            reportDirty(ui)
            local ack = attachmentAck
            attachmentAck = nil
            ui.send(ack.token, 'attachments-seen', tostring(ack.id))
        end
        if ev.ev == 'hit' and ev.key == mapKey and graph.accept(ev.value) then
            inspect(ui, byKey[ev.value])
        elseif ev.ev == 'hover' then
            if page == 3 and ev.key == mapKey and ev.value ~= hovered then
                hovered = ev.value
                render(ui)
            end
        else view.event(ui, ev) end
        reportDirty(ui)
    end,
}
