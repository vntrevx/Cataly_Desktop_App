-- The restricted client VM owns only display state. All outside effects go
-- through the window entry, including navigation to a real agent pane.
local kit = tern.kit
local el = kit.el
local view = kit.view()
local symbols = require('symbols')
local map = require('canvas')
local panel = require('picker_ui')
local graph = map.new()
local icon = symbols.icon
local pages = { { 'home', '홈' }, { 'chat', '대화' }, { 'graph', '작업' }, { 'machine', '컴퓨터' } }
local data, selected, page, previous = nil, nil, 1, 3
local sidebar, search, filter = true, false, ''
local follow, hovered, drafts = true, nil, {}
local lostDraft = false
local opening, sending, memoKey, focusEditor, editor
local newRoot
local pickerRequest, preparedDraft
local editorRevision = 0
local raw, reveal, embedKey = false, nil, nil
local byKey = {}
local render

local function label(parent, key, class, text)
    return el(parent, key, 'span', { class = class, text = text })
end
local function button(parent, key, class, name, glyph, run, disabled)
    local props = { class = class }
    if disabled then props.disabled = 'true' else props.on = { click = run } end
    local compact = class:sub(1, 4) == 'icon'
    if compact then props.title, props['aria-label'] = name, name end
    local b = el(parent, key, 'button', props)
    if glyph then icon(b, glyph) end
    if not compact then label(b, 'label', 'btn-label', name) end
    return b
end
local function status(parent, n)
    label(parent, 'status', 'status ' .. (if n.stale then 'idle' else n.state), map.state(n))
end
local function ring(parent)
    el(parent, 'ring', 'span', { class = 'halo-ring', ['aria-hidden'] = 'true' })
end
local panelControls = {label=label, button=button, ring=ring, icon=icon, render=function(ui) render(ui) end}
local function active()
    return byKey[selected]
end
local function count(kind, state)
    local total = 0
    for _, node in data.nodes do
        if (not kind or node.kind == kind) and not node.stale and node.state == state then total += 1 end
    end
    return total
end
local function choose(ui, node)
    if not node then return end
    ui.focus('app')
    if page == 2 then ui.send('chat', 'hide', '') end
    if data.reviewing then ui.send('review', 'leave', '') end
    if page ~= 5 then previous = page end
    page, selected, follow, raw, reveal = 5, node.key, false, false, nil
    search, filter = false, ''
    render(ui)
end
local function agentAt(pane)
    if not pane then return end
    for _, n in data.nodes do
        if n.kind == 'agent' and n.pane == pane then return n end
    end
end
local function openChat(ui, op, node)
    local owner = node and agentAt(node.pane)
    if node and not owner then return end
    ui.focus('app')
    if data.reviewing then ui.send('review', 'leave', '') end
    page, follow, search, filter = 2, false, false, ''
    if op ~= 'show' then
        selected, memoKey = owner and owner.key, node and node.key
    end
    -- Never leave the previous thread's send button live during a switch.
    opening, focusEditor = op, true
    ui.send('chat', op, if owner then owner.key else '')
    render(ui)
end
local function newChat(ui)
    openChat(ui, 'new')
end
local function navigate(ui, nextPage)
    if nextPage == 2 then openChat(ui, 'show'); return end
    if page == 2 then ui.send('chat', 'hide', '') end
    local leaving = data.reviewing and nextPage ~= 4
    -- Focus outlives the control that opened the next page. Otherwise Tern
    -- routes the next keystroke to the terminal or dismisses the modal.
    ui.focus('app')
    page, raw, reveal, search, filter, lostDraft = nextPage, false, nil, false, '', false
    if nextPage == 3 and follow then graph.readable(selected) end
    if leaving then ui.send('review', 'leave', '') end
    render(ui)
end
local function join(ui, row)
    if row then ui.send(row.key, 'join', '') end
end
local function refresh(ui)
    lostDraft = false
    ui.send('workspace', 'refresh', '')
end
local function reading(ui, op, value)
    ui.focus('app')
    ui.send('review', op, value or '')
end
local function focusBoard(ui)
    follow = true
    if data.focus then selected = data.focus end
    graph.aim(selected)
    render(ui)
end

local function rail(parent)
    local side = el(parent, 'side', 'aside', { class = 'rail', ['aria-label'] = 'Cataly 메뉴' })
    local brand = el(side, 'brand', 'div', { class = 'brand' })
    ring(brand)
    label(brand, 'name', 'wordmark', 'Cataly')
    button(brand, 'search', 'icon', '작업 검색', 'search', function(ui)
        search, filter = not search, ''
        render(ui)
        if search then ui.focus('app/side/find') end
    end)
    if search then
        el(side, 'find', 'input', {
            class = 'find', value = filter, placeholder = '작업 이름 또는 내용', ['aria-label'] = '작업 검색',
            on = { input = function(ui, ev) filter = ev.value; render(ui) end },
        })
    else
        local nav = el(side, 'nav', 'nav', { class = 'navigation' })
        for i, spec in pages do
            local on = i == page or i == 3 and page == 5
            local row = button(nav, spec[1], if on then 'nav-row chosen' else 'nav-row', spec[2], spec[1],
                function(ui) navigate(ui, i) end)
            if i == 1 and data.waiting > 0 then label(row, 'waiting', 'waiting count', tostring(data.waiting)) end
            if i == 4 and data.files and data.files.pin then el(row, 'pin', 'span', {class = 'dot working count'}) end
        end
    end
    local list = el(side, 'recent', 'section', { class = 'recents' })
    label(list, 'title', 'section-label', if search then '검색 결과' else '작업 페이지')
    local shown = 0
    local query = filter:lower()
    for _, n in data.nodes do
        if query == '' or n.title:lower():find(query, 1, true) or n.name:lower():find(query, 1, true) then
            local class = 'recent' .. (if n.key == selected and page ~= 1 then ' chosen' else '') .. (if n.owner then ' child' else '')
            local row = el(list, n.key, 'button', { class = class, motion = { flip = 210 }, on = { click = function(ui) choose(ui, n) end } })
            el(row, 'dot', 'span', { class = 'dot ' .. (if n.stale then 'idle' else n.state) })
            label(row, 'text', 'ellipsis', if n.kind == 'agent' then n.title else n.name)
            shown += 1
        end
    end
    if shown == 0 then label(list, 'none', 'muted rail-note', if search then '검색 결과가 없어요.' else '아직 열린 작업이 없어요.') end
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
        button(compact, spec[1], 'icon', spec[2], spec[1], function(ui) navigate(ui, i) end)
    end
    el(bar, 'spring', 'div', {class = 'grow'})
    if not data.reviewing then
        label(bar, 'connection', 'connection', if data.paused then '업데이트 일시 중단' elseif data.checked then '확인  ' .. data.checked else '연결 확인 필요')
        button(bar, 'refresh', 'icon', '실제 상태 새로고침', 'refresh', refresh)
    end
    local theme = button(bar, 'theme', 'icon theme-toggle', '다크 모드와 라이트 모드 전환', nil, toggleTheme)
    local dark = el(theme, 'dark', 'span', {class = 'theme-option to-dark'})
    icon(dark, 'moon')
    label(dark, 'text', 'btn-label', '다크 모드')
    local light = el(theme, 'light', 'span', {class = 'theme-option to-light'})
    icon(light, 'sun')
    label(light, 'text', 'btn-label', '라이트 모드')
    local back = if data.shortcut then 'Tern으로 돌아가기  ·  ' .. data.shortcut else 'Tern으로 돌아가기'
    button(bar, 'return', 'icon', back, 'terminal', function(ui) ui.send('workspace', 'close', '') end)
end

local function notice(parent, key, message)
    if message then label(parent, key, 'notice', message) end
end
local function line(parent, n, uiClick)
    local row = el(parent, n.key, 'button', { class = 'task-row', motion = { flip = 240 }, on = { click = uiClick } })
    icon(row, n.kind)
    label(row, 'title', 'ellipsis row-title', n.title)
    label(row, 'name', 'ellipsis row-name', n.name)
    status(row, n)
    icon(el(row, 'end', 'span', {class = 'subtle'}), 'chevron', 'glyph tiny')
end
local function empty(parent, message)
    local body = el(parent, 'empty', 'section', { class = 'empty' })
    label(body, 'title', 'empty-title', message)
    if data.localHost then
        label(body, 'how', 'muted', '이곳에서 대화를 시작하고 진행 상황을 지켜보세요.')
        button(body, 'new', 'primary', '새 대화 열기', 'plus', newChat)
    end
end

local function composer(parent, n)
    if not n or n.kind == 'terminal' or n.state == 'exited' then return end
    local owner = agentAt(n.pane)
    if not owner or not owner.chat then return end
    local dock = el(parent, 'dock', 'footer', { class = 'dock' })
    local key = n.key
    local draft = drafts[key] or ''
    local form = el(dock, 'form' .. key, 'div', { class = 'composer' })
    el(form, 'memo', 'textarea', {
        class = 'memo', rows = '1', value = draft, placeholder = '방향을 바꿀 메모를 작성하세요…',
        ['aria-label'] = '전송하지 않는 참여 메모',
        on = { focus = function() follow = false end, input = function(ui, ev)
            local old = drafts[key] or ''
            drafts[key] = if ev.value == '' then nil else ev.value
            follow = false
            if (old == '') ~= (ev.value == '') or (#old <= 4096) ~= (#ev.value <= 4096) then render(ui) end
        end },
    })
    ring(form)
    local action = if draft == '' then '대화 보기' else '대화에서 메모 이어 쓰기'
    button(form, 'chat', 'icon submit', action, 'chat', function(ui) openChat(ui, 'select', n) end)
    local hint = el(dock, 'hint', 'div', {class = 'row memo-hint'})
    label(hint, 'target', 'small ellipsis', n.name .. '  ·  ' .. n.title)
    local how = if #draft > 4096 then '4 KiB 이내로 줄여 주세요.'
        elseif draft == '' then '대화에서 이어 쓰기' else '대화에서 확인 후 전송'
    label(hint, 'how', 'small', how)
end

local function home(parent)
    local scroll = el(parent, 'home', 'div', {class = 'scroll'})
    local content = el(scroll, 'content', 'section', {class = 'content home'})
    local hero = el(content, 'hero', 'div', { class = 'hero' })
    local waiting = data.waiting
    local running = count(nil, 'working')
    local total = if waiting > 0 then waiting else running
    if total > 0 then
        label(hero, 'count', if total > 9 then 'hero-number double' else 'hero-number', tostring(total))
    end
    local copy = el(hero, 'copy', 'div', { class = if total == 0 then 'hero-copy welcome' else 'hero-copy' })
    label(copy, 'line1', '', if waiting > 0 then '건이 답변을' elseif running > 0 then '건의 작업이' else '무엇을 함께')
    label(copy, 'line2', if waiting > 0 then 'waiting' else '', if waiting > 0 then '기다려요' elseif running > 0 then '진행 중이에요' else '해 볼까요?')
    local art = el(hero, 'art', 'div', { class = 'orbit-frame', ['aria-hidden'] = 'true' })
    if not kit.memo(art, waiting) then el(art, 'orbit', 'div', { class = 'orbit', canvas = symbols.orbit(waiting) }) end
    if waiting > 0 then
        for _, n in data.nodes do
            if n.kind ~= 'agent' or n.state ~= 'waiting' then continue end
            local row = el(content, n.key, 'button', {class = 'request', on = {click = function(ui) choose(ui, n) end}})
            icon(row, 'chat', 'request-icon')
            local about = el(row, 'about', 'div', {class = 'column grow'})
            label(about, 'meta', 'small waiting', '입력 대기  ·  ' .. n.name)
            label(about, 'text', 'request-title ellipsis', n.title)
            label(row, 'action', 'pill', '확인하기')
        end
    end
    local titles = el(content, 'section', 'div', { class = 'section-head' })
    label(titles, 'title', 'section-title grow', if running > 0 then '진행 중' else '현재 작업')
    if #data.nodes > 0 then button(titles, 'new', 'flat', '새 대화', 'plus', newChat) end
    button(titles, 'board', 'quiet', '작업 보드', 'go', function(ui) navigate(ui, 3) end)
    local shown = 0
    local list = el(content, 'tasks', 'div', { class = 'list' })
    for _, n in data.nodes do
        if (n.kind ~= 'agent' or n.state ~= 'waiting') and (running == 0 or n.state == 'working' and not n.stale) then
            line(list, n, function(ui) choose(ui, n) end)
            shown += 1
            if shown == 5 then break end
        end
    end
    if #data.nodes == 0 then empty(content, '아직 열린 작업이 없어요')
    elseif shown == 0 then label(content, 'none', 'muted', '입력을 기다리는 작업만 있어요.') end
    if data.truncated then label(content, 'more', 'small tail', '관측된 일부 활동만 표시합니다. 전체 내용은 원본에서 확인하세요.') end
    composer(parent, active())
end

-- Keep captions in Tern's text layout engine. Canvas drawing runs do not
-- share glyph advances between the Korean and Latin fallback faces.
local function caption(parent, node)
    local x, y, zoom = graph.position(node.key)
    local compact = zoom < .57
    local card = el(parent, node.key, 'div', {
        class = if compact then 'caption miniature' else 'caption',
        ['--x'] = string.format('%.2fpx', x), ['--y'] = string.format('%.2fpx', y),
        ['--zoom'] = string.format('%.4f', zoom),
    })
    local head = el(card, 'head', 'div', { class = 'row' })
    el(head, 'dot', 'span', { class = 'dot ' .. (if node.stale then 'idle' else node.state) })
    label(head, 'name', 'bold grow ellipsis', node.name)
    status(head, node)
    label(card, 'title', 'caption-title ellipsis', node.title)
    if not compact then
        label(card, 'activity', 'muted ellipsis', map.activity(node))
        if node.tools then label(card, 'tools', 'small caption-count', '도구 ' .. node.tools .. '회') end
    end
end

local function whiteboard(parent)
    if #data.nodes == 0 then empty(parent, '보드에 표시할 작업이 없어요'); return end
    local space = el(parent, 'board', 'div', {class = 'board'})
    local function pointer(ui, ev)
        if graph.pointer(ev) then
            follow = false
            render(ui)
        end
    end
    local plane = el(space, 'plane', 'div', {class = 'plane'})
    el(plane, 'map', 'div', {
        class = 'map', canvas = graph.drawing(selected, hovered), ['aria-label'] = '작업 관계도',
        on = { pointerdown = pointer, pointermove = pointer, pointerup = pointer,
            pointercancel = pointer, wheel = pointer },
    })
    local captions = el(plane, 'captions', 'div', {class = 'captions', ['aria-hidden'] = 'true'})
    for _, n in data.nodes do caption(captions, n) end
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
    for _, n in data.nodes do
        local cls = if selected == n.key then 'sheet chosen' else 'sheet'
        button(track, n.key, cls, n.name, n.kind, function(ui) choose(ui, n) end)
    end
    if data.truncated then label(space, 'partial', 'small partial', '일부 기록만 표시 중') end
end

local function textMap(parent, n)
    local text = n.reply or n.prompt
    if not text then return end
    local section = el(parent, 'result', 'section', {class = 'result'})
    local top = el(section, 'top', 'div', {class = 'section-head'})
    label(top, 'title', 'section-title', if n.reply then '최근 응답' else '요청 내용')
    button(top, 'switch', 'quiet', if raw then '구조 보기' else '텍스트 보기', if raw then 'graph' else 'file', function(ui)
        raw = not raw; render(ui)
    end)
    if raw then label(section, 'text', 'prose', text); return end
    -- Paragraph boundaries are evidence, not a model-generated summary. The
    -- amount of filled ink is the relative text length, never job progress.
    local blocks, longest = {}, 1
    for piece in text:gmatch('[^\n]+') do
        if piece:find('%S') then
            table.insert(blocks, piece)
            longest = math.max(longest, utf8.len(piece))
            if #blocks == 8 then break end
        end
    end
    local rows = el(section, 'structure', 'div', {class = 'structure'})
    for i, piece in blocks do
        local row = el(rows, i, 'button', { class = 'paragraph', on = {click = function(ui)
            reveal = if reveal == i then nil else i; render(ui)
        end}})
        label(row, 'index', 'small', string.format('%02d', i))
        local ink = el(row, 'ink', 'div', {class = 'ink'})
        el(ink, 'size', 'div', {class = 'bar-ink', ['--length'] = tostring(math.max(4, 100 * utf8.len(piece) / longest)) .. '%'})
        label(row, 'text', if reveal == i then 'grow detail-text' else 'grow ellipsis', piece)
    end
    if #blocks == 8 then label(section, 'hint', 'small', '첫 8줄  ·  전체 발췌는 텍스트 보기에서 확인하세요.') end
end

local function detail(parent, n)
    if not n then empty(parent, '이 작업은 더 이상 보이지 않아요'); return end
    local scroll = el(parent, 'detail' .. n.key, 'div', {class = 'scroll'})
    local content = el(scroll, 'content', 'article', {class = 'content detail'})
    local headerRow = el(content, 'meta', 'div', {class = 'row meta'})
    status(headerRow, n)
    if n.model then label(headerRow, 'model', 'muted ellipsis', n.model) end
    if n.tools then label(headerRow, 'tools', 'muted', '도구 ' .. n.tools .. '회') end
    el(headerRow, 'sp', 'div', {class = 'grow'})
    if n.state ~= 'exited' then
        local owner = agentAt(n.pane)
        if not owner or not owner.chat then
            button(headerRow, 'join', 'primary', '원본 터미널 열기', 'terminal', function(ui) join(ui, n) end)
        else
            button(headerRow, 'chat', 'primary', if n.kind == 'task' then '담당 대화로' else '대화 보기', 'chat',
                function(ui) openChat(ui, 'select', n) end)
        end
    end
    label(content, 'title', 'page-title', n.title)
    if n.owner and byKey[n.owner] then
        button(content, 'owner', 'quiet', byKey[n.owner].name .. '에서 위임', 'back', function(ui) choose(ui, byKey[n.owner]) end)
    end
    if n.prompt and n.reply and n.prompt ~= n.title then label(content, 'request', 'prose', n.prompt) end
    if #n.events > 0 then
        local steps = el(content, 'trace', 'div', { class = 'trace' })
        label(steps, 'title', 'section-title', '최근 활동')
        for i, event in n.events do
            local step = el(steps, i, 'div', {class = 'step', motion = { flip = 180 }})
            el(step, 'dot', 'span', {class = 'dot ' .. event.state})
            label(step, 'tool', 'tool ellipsis', event.tool)
            label(step, 'target', 'step-target', event.target)
            status(step, event)
        end
    end
    local children
    for _, row in data.nodes do
        if row.owner == n.key then
            if not children then
                children = el(content, 'children', 'div', {class = 'list sub-list'})
                label(children, 'title', 'section-title', '위임한 작업')
            end
            line(children, row, function(ui) choose(ui, row) end)
        end
    end
    textMap(content, n)
    if n.partial then label(content, 'partial', 'small tail', if n.stale then '이전 관측이에요. 원본에서 최신 내역을 확인하세요.'
        else '일부 기록이에요. 원본에서 최신 대화와 도구 사용 내역을 확인하세요.') end
    composer(parent, n)
end

local phases = {
    queued = '전달 확인 중', working = '응답 중', waiting = '입력 또는 승인 필요',
    stopping = '중지 요청 중', unconfirmed = '전달 여부 미확인', unavailable = '연결 확인 필요',
    failed = '전송 실패', exited = '대화 종료',
}
local function draftState(text)
    if #text > 4096 then return '4 KiB 이내로 줄여 주세요.' end
    if text:find('[%z\1-\8\11-\31\127]') or text:find('\194[\128-\159]') then return '제어 문자를 제거해 주세요.' end
    if not text:find('%S') then return '' end
end

local commands = {['/agents']='agents', ['/model']='roles', ['/switch']='switch'}
local effortNames = {
    off='끄기', auto='자동', minimal='최소', low='낮음', medium='보통',
    high='높음', xhigh='매우 높음', max='최대', inherit='상속',
}
local function menuCommand(text)
    return commands[text:match('^%s*(/%a+)%s*$')]
end
local function openPicker(ui, c, kind, key)
    if pickerRequest or data.picker or opening or sending or data.paused or not c.canSend then return end
    if key and menuCommand(drafts[key] or '') == kind then drafts[key] = nil end
    -- The native textarea also processes Enter and Alt+P as edits. Replace
    -- its field on a menu gesture so the command never leaks into a draft.
    editorRevision += 1
    preparedDraft = if not c.pane then c.root else nil
    pickerRequest = kind
    ui.focus('app')
    ui.send(c.token, 'picker-open', kind)
    render(ui)
end

local function chatComposer(parent, c, key)
    local draft = drafts[key] or ''
    local problem = draftState(draft)
    local function submit(ui)
        local text = drafts[key] or ''
        if sending or opening or pickerRequest or data.picker or data.paused or not c.canSend or draftState(text) ~= nil then return end
        local kind = menuCommand(text)
        if kind then openPicker(ui, c, kind, key); return end
        sending = {token = c.token, key = key, text = text}
        ui.focus('app')
        ui.send(c.token, 'send', text)
        render(ui)
    end
    local dock = el(parent, 'dock', 'div', {class = 'column chat-dock'})
    local form = el(dock, 'form-' .. c.token .. '-' .. editorRevision, 'div', {class = 'column chat-form'})
    editor = el(form, 'input', 'textarea', {
        class = 'message', rows = '3', value = draft, ['aria-label'] = '메시지',
        placeholder = if c.pane then '이어 할 일을 적어 주세요…' else '무엇을 도와드릴까요?',
        keys = {['ctrl+enter'] = 'send', ['cmd+enter'] = 'send', ['alt+p'] = 'models'},
        on = {
            shortcut = function(ui, ev)
                if ev.value == 'send' then submit(ui)
                elseif ev.value == 'models' then openPicker(ui, c, 'switch', key) end
            end,
            keydown = function(ui, ev)
                if ev.alt and not ev.primary and not ev.secondary and ev.value:lower() == 'p' then
                    openPicker(ui, c, 'switch', key)
                elseif ev.value == 'Enter' and not ev.shift and menuCommand(drafts[key] or '') then
                    submit(ui)
                end
            end,
            input = function(ui, ev)
                if pickerRequest or data.picker then return end
                drafts[key] = if ev.value == '' then nil else ev.value
                if key == 'new' then newRoot = c.root end
                if draftState(ev.value) ~= problem or menuCommand(draft) ~= menuCommand(ev.value) then render(ui) end
            end,
        },
    }).key
    local actions = el(form, 'actions', 'div', {class = 'row chat-actions'})
    icon(actions, 'folder')
    el(actions, 'root', 'span', {class = 'small grow ellipsis', text = c.root or '작업 폴더 확인 필요', title = c.root})
    local locked = not c.canSend or data.paused or sending or pickerRequest or data.picker
    button(actions, 'agents', 'flat agent-settings', '에이전트', 'team',
        function(ui) openPicker(ui, c, 'agents', key) end, locked)
    button(actions, 'roles', 'icon role-settings', '모델과 역할 설정  ·  /model', 'adjust',
        function(ui) openPicker(ui, c, 'roles', key) end, locked)
    local model = c.model or 'OMP 기본 설정'
    if c.effort then model ..= '  ·  ' .. (effortNames[c.effort] or c.effort) end
    button(actions, 'model', 'flat model-name', model, 'down',
        function(ui) openPicker(ui, c, 'switch', key) end, locked)
    if c.canInterrupt then
        button(actions, 'stop', 'icon submit stop', '응답 중지', 'stop', function(ui)
            ui.focus(editor)
            ui.send(c.token, 'interrupt', '')
        end, data.paused)
    else
        button(actions, 'send', 'icon submit send', if menuCommand(draft) then '설정 열기' else '전송', 'up', submit,
            locked or problem ~= nil)
    end
    local hint = el(dock, 'hint', 'div', {class = 'row send-hint'})
    if menuCommand(draft) then label(hint, 'cmd', 'small working', 'Enter로 설정 열기  ·  메시지로 전송하지 않아요.')
    elseif problem and problem ~= '' then label(hint, 'limit', 'small waiting', problem)
    elseif not c.pane then label(hint, 'policy', 'small', '설정이나 전송을 누르면 이 폴더에서 설치된 OMP를 시작합니다.')
    elseif key ~= selected and byKey[key] then label(hint, 'task', 'small ellipsis', byKey[key].name .. '  ·  담당 대화로 전송') end
    if data.sendShortcut and not menuCommand(draft) then label(hint, 'keys', 'small send-keys', data.sendShortcut .. '로 전송') end
end

local function chat(parent)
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
            local title = if not n.prompt and not n.reply then '새 대화  ·  ' .. (n.model or n.name) else n.title
            button(choices, n.key, if current == n then 'flat chosen' else 'flat', title, 'chat',
                function(ui) openChat(ui, 'select', n) end)
        end
    end
    if c.pane or not blank or c.error then button(top, 'new', 'flat', '새 대화', 'plus', newChat) end
    local body = el(parent, 'chat', 'section', {class = if blank then 'column chat-page compose' else 'column chat-page'})
    if blank then
        local intro = el(body, 'intro', 'div', {class = 'column chat-intro'})
        ring(intro)
        label(intro, 'title', 'page-title', '무엇을 함께 할까요?')
    else
        local scroll = el(body, 'log-' .. tostring(c.pane), 'div', {class = 'scroll transcript', follow = true})
        if c.partial then label(scroll, 'partial', 'small', '최근 대화 일부만 표시합니다.') end
        local function outgoing(id, text, pending)
            local row = el(scroll, id, 'div', {class = if pending then 'row outgoing unconfirmed' else 'row outgoing'})
            label(row, 'body', 'question', text)
        end
        for i, msg in c.messages do
            if msg.role == 'user' then outgoing(i, msg.text)
            elseif msg.role == 'assistant' then
                local answer = el(scroll, i, 'div', {class = 'answer'})
                local name = el(answer, 'from', 'div', {class = 'row'})
                ring(name)
                label(name, 'name', 'bold', 'Cataly')
                label(answer, 'text', 'prose', msg.text)
            end
        end
        if c.pending then outgoing('pending', c.pending, true) end
        if #c.messages == 0 and not c.pending then label(scroll, 'none', 'muted', '아직 표시할 메시지가 없어요.') end
    end
    if c.pane and not current and c.phase == 'queued' then
        focusEditor = true
    end
    if phases[c.phase] or sending then
        local state = el(body, 'phase', 'div', {class = 'row chat-state'})
        el(state, 'dot', 'span', {class = 'dot ' .. c.phase})
        label(state, 'status', 'small grow', if sending then '요청 확인 중' else phases[c.phase])
        if current and (c.phase == 'waiting' or c.phase == 'unconfirmed' or c.phase == 'unavailable' or c.phase == 'failed') then
            button(state, 'original', 'quiet', if c.phase == 'waiting' then '원본에서 확인' else '원본 터미널 열기',
                'terminal', function(ui) join(ui, current) end)
        end
    end
    notice(body, 'error', c.error)
    local key = if current then memoKey or current.key elseif blank then 'new' else nil
    if key and c.phase ~= 'exited' then chatComposer(body, c, key) end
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
    label(info, 'path', 'ellipsis grow bold', (if file.diff then '변경  /  ' else '') .. file.path)
    if not blocked and not file.diff then
        if file.offset > 0 then button(info, 'prev', 'icon', '이전 쪽', 'back', function(ui) reading(ui, 'prev') end) end
        if file.offset + file.bytes < file.total then button(info, 'next', 'icon', '다음 쪽', 'chevron', function(ui) reading(ui, 'next') end) end
        if not f.pin then button(info, 'baseline', 'primary', '현재 파일을 기준으로', nil, function(ui) reading(ui, 'pin', file.path) end) end
    end
    if file.bytes == 0 then
        label(doc, 'empty', 'muted doc-empty', if file.diff then '기준과 같은 내용이에요.' else '빈 파일이에요.')
    else
        embedKey = el(doc, 'preview', 'div', { class = 'preview' }).key
    end
end

local function step(ui, delta)
    local pos = 0
    for i, n in data.nodes do if n.key == selected then pos = i end end
    local nextRow = data.nodes[math.clamp(pos + delta, 1, math.max(1, #data.nodes))]
    if not nextRow then return end
    selected, follow = nextRow.key, false
    graph.aim(selected)
    render(ui)
    ui.scroll_into_view('app/main/board/sheets/' .. selected, 'nearest')
end
local function shortcut(ui, ev)
    if data.picker then
        if ev.value == 'back' then panel.back(ui, data.picker, panelControls) end
        return
    end
    if pickerRequest then return end
    if ev.value == 'back' then
        if search then ui.focus('app'); search, filter = false, ''; render(ui)
        elseif page == 2 then navigate(ui, 1)
        elseif page == 5 then navigate(ui, previous)
        elseif data.reviewing then reading(ui, 'leave')
        else ui.send('workspace', 'close', '') end
    elseif ev.value == 'next' then step(ui, 1)
    elseif ev.value == 'prev' then step(ui, -1)
    elseif ev.value == 'board' then navigate(ui, 3)
    elseif ev.value == 'side' then sidebar = not sidebar; render(ui)
    elseif ev.value == 'focus' then focusBoard(ui)
    elseif ev.value == 'fit' then graph.fit(); render(ui) end
end

render = function(ui)
    local priorEmbed, pickerFocus = embedKey, nil
    embedKey, editor = nil, nil
    view.render(ui, '', nil, function(root)
        local keys = { escape = 'back', ['ctrl+b'] = 'side', ['cmd+b'] = 'side', ['ctrl+3'] = 'board', ['cmd+3'] = 'board' }
        if page == 3 then keys.down = 'next'; keys.up = 'prev'; keys.f = 'focus'; keys['0'] = 'fit' end
        local app = el(root, 'app', 'div', { class = if sidebar then 'halo' else 'halo collapsed',
            tabindex = '0', keys = keys, on = { shortcut = shortcut }, ['aria-label'] = 'Cataly' })
        if sidebar then rail(app) end
        local main = el(app, 'main', 'div', {class = 'main'})
        header(main)
        notice(main, 'paused', if data.paused then '업데이트 일시 중단  ·  마지막 확인 ' .. (data.checked or '불가') .. '  ·  이전 상태를 표시합니다.' else nil)
        notice(main, 'notice', data.notice)
        notice(main, 'draft', if lostDraft then '작업이나 폴더가 바뀌어 해당 초안을 지웠어요. 다른 대화에 전달하지 않았습니다.' else nil)
        if data.error or not data.localHost then
            notice(main, 'error', data.error or '이 화면은 로컬 Tern 세션에서만 사용할 수 있어요.')
        elseif page == 1 then home(main)
        elseif page == 2 then chat(main)
        elseif page == 3 then whiteboard(main)
        elseif page == 4 then computer(main)
        else detail(main, active()) end
        if data.picker then pickerFocus = panel.render(app, ui, data.picker, panelControls) end
    end)
    if embedKey and embedKey ~= priorEmbed then ui.embed(embedKey, 'native', 'preview') end
    if pickerFocus then ui.focus(pickerFocus)
    elseif not data.picker and not pickerRequest and page == 2 and focusEditor and editor then
        ui.focus(editor)
        focusEditor = false
    end
end

local function update(ui, model)
    local oldSession, oldPicker = data and data.session, data and data.picker
    data, byKey = model, {}
    for _, n in model.nodes do byKey[n.key] = n end
    local c = model.chat
    if model.picker then pickerRequest = nil
    elseif oldPicker or (pickerRequest and (not c or c.error or model.notice)) then
        panel.reset()
        pickerRequest, focusEditor = nil, true
    end
    if preparedDraft and c and c.prepared and c.origin and byKey[c.origin] and byKey[c.origin].source then
        -- A deliberate settings click prepares the first pane, not a turn.
        -- Transfer only the blank draft that requested this exact root.
        if oldSession == model.session and c.root == preparedDraft and not drafts[c.origin] then
            drafts[c.origin], drafts.new = drafts.new, nil
        end
        preparedDraft = nil
    elseif not model.picker and not pickerRequest then preparedDraft = nil end
    if c and sending then
        -- A previous error can still be in flight. Only the receipt for
        -- this attempt can clear its draft; acceptance isn't delivery.
        if c.accepted == sending.token or c.rejected == sending.token then
            if c.accepted == sending.token and drafts[sending.key] == sending.text then drafts[sending.key] = nil end
            sending, focusEditor = nil, page == 2
        elseif not c.visible or opening then
            -- A navigation acknowledgement also releases a lost UI event.
            sending = nil
        end
    end
    if oldSession ~= model.session then newRoot, memoKey, sending = nil, nil, nil end
    if page == 2 and c and c.visible then
        opening = nil
        selected = c.origin
        if not byKey[memoKey] or byKey[memoKey].pane ~= c.pane then memoKey = nil end
    end
    for key in drafts do
        if key == 'new' then
            if not newRoot or (c and c.phase == 'draft' and c.root ~= newRoot) then drafts[key], lostDraft = nil, true end
        elseif not byKey[key] then drafts[key], lostDraft = nil, true end
    end
    data.waiting = count('agent', 'waiting')
    graph.sync(model.nodes)
    if follow and model.focus ~= selected then
        selected = model.focus
        if page == 3 then graph.aim(selected) end
    end
    render(ui)
end
return {
    mount = function(ui, model) update(ui, model); ui.focus('app') end,
    update = update,
    event = function(ui, ev)
        if ev.ev == 'hit' and ev.key == 'app/main/board/plane/map' and graph.accept(ev.value) then
            choose(ui, byKey[ev.value])
        elseif ev.ev == 'hover' then
            if page == 3 and ev.key == 'app/main/board/plane/map' and ev.value ~= hovered then
                hovered = ev.value
                render(ui)
            end
        else view.event(ui, ev) end
    end,
}
