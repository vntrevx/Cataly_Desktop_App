-- The window owns the catalog and operations. This module owns only the
-- in-sheet confirmation, search echo, and focus of the mounted picker.
local kit = tern.kit
local el = kit.el
local orbit = require('symbols').orbit

local modes = {
    switch = {title = '모델 선택', lane = '대화 환경', icon = 'agent'},
    roles = {title = '저장된 모델 역할', lane = '모델 역할', icon = 'task'},
    agents = {title = '에이전트 설정', lane = '작업 위임', icon = 'graph'},
}
local dialogId = 'cataly-picker-title'
local confirmId = 'cataly-picker-confirm-title'
local confirmBodyId = 'cataly-picker-confirm-body'
local modal = {tier = 'modal', trap = 'modal'}
local flip = {flip = 220, bounce = .08}
local rowKeys = {up = 'up', down = 'down', home = 'first', ['end'] = 'last'}
local searchKeys = {up = 'last', down = 'first'}
local escape = {escape = 'back'}

local live, confirmation, focusRequest, rowCursor, queryEdit, sent, closing

local function reset()
    live, confirmation, focusRequest, rowCursor, queryEdit, sent, closing = nil, nil, nil, nil, nil, nil, nil
end

local function cancel(ui, controls)
    focusRequest = confirmation.source
    confirmation = nil
    controls.render(ui)
end

local function back(ui, picker, controls)
    if confirmation then
        cancel(ui, controls)
    elseif live and live.token == picker.token and closing ~= picker.token then
        closing = picker.token
        ui.send(picker.token, 'picker-close', '')
    end
end

local function send(ui, picker, event, value)
    sent = picker.token
    ui.send(picker.token, event, value)
end

local function blocked(picker)
    return sent == picker.token or closing == picker.token or queryEdit ~= nil or picker.view.busy
end

local function activate(ui, picker, controls, entry, source)
    if live.token ~= picker.token or confirmation or blocked(picker)
        or entry.disabled or not entry.id then return end
    if entry.confirm then
        confirmation = {
            token = picker.token, id = entry.id, label = entry.label,
            message = entry.confirm, danger = entry.danger, source = source,
        }
        controls.render(ui)
    else
        send(ui, picker, 'picker-pick', entry.id)
    end
end

-- Limit pasted input before it crosses IPC. The window independently
-- validates the query and is the sole source of the filtered projection.
local function searchQuery(value)
    if not utf8.len(value) then return '' end
    local query = value:gsub('[%z\1-\31\127]', ''):gsub('\194[\128-\159]', '')
    if #query > 120 then query = query:sub(1, utf8.offset(query, 0, 121) - 1) end
    return query
end

local function searchInput(ui, picker, text)
    if live.token ~= picker.token or confirmation or sent == picker.token or closing == picker.token then return end
    local query = searchQuery(text)
    if not queryEdit and query == picker.view.query and query == text then return end
    queryEdit = {value = query, token = picker.token}
    ui.send(picker.token, 'picker-search', query)
end

local function present(parent, key, class, value, label)
    if value and value ~= '' then label(parent, key, class, value) end
end

local function hero(parent, picker, mode, controls)
    local view = picker.view
    local head = el(parent, 'hero', 'header', {class = 'picker-hero'})
    local art = el(head, 'art', 'div', {class = 'picker-art', ['aria-hidden'] = 'true'})
    if not kit.memo(art, mode) then
        el(art, 'orbit', 'div', {class = 'picker-orbit', canvas = orbit(0)})
    end
    local top = el(head, 'top', 'div', {class = 'picker-top'})
    local brand = el(top, 'brand', 'div', {class = 'picker-brand'})
    controls.ring(brand)
    controls.label(brand, 'wordmark', 'picker-wordmark', 'Cataly')
    controls.label(brand, 'lane', 'picker-lane', mode.lane)
    local close = controls.button(top, 'close', 'picker-close', '닫기', nil, function(ui)
        back(ui, picker, controls)
    end)
    el(close, 'key', 'kbd', {class = 'picker-key', text = 'Esc', ['aria-hidden'] = 'true'})
    el(head, 'title', 'h1', {id = dialogId, class = 'picker-title', text = if view then view.title else mode.title})
    if view then present(head, 'subtitle', 'picker-subtitle', view.subtitle, controls.label) end
    return close.key
end

local function choice(parent, picker, controls, entry, class)
    local key = kit.key(parent, entry.id)
    local enabled = not entry.disabled
    local b = el(parent, entry.id, 'button', {
        class = class .. (if entry.on then ' picker-on' else '')
            .. (if entry.primary then ' picker-primary' else '')
            .. (if entry.danger then ' picker-danger' else '')
            .. (if entry.reason and entry.reason ~= '' then ' picker-has-reason' else ''),
        disabled = if enabled then nil else 'true',
        ['aria-disabled'] = if enabled and blocked(picker) then 'true' else nil,
        ['aria-pressed'] = if entry.on ~= nil then tostring(entry.on) else nil,
        title = entry.reason,
        motion = flip,
        on = if enabled then {click = function(ui) activate(ui, picker, controls, entry, key) end} else nil,
    })
    controls.label(b, 'name', 'picker-choice-label', entry.label)
    present(b, 'reason', 'picker-reason', entry.reason, controls.label)
end

local function group(parent, key, entries, name, picker, controls, title)
    local section = el(parent, key, 'section', {class = 'picker-group', ['aria-label'] = name})
    if title then controls.label(section, 'label', 'picker-caption', name) end
    local buttons = el(section, 'choices', 'div', {class = 'picker-choices picker-' .. key .. '-choices'})
    for _, entry in entries do
        choice(buttons, picker, controls, entry, 'picker-choice picker-' .. key .. '-choice')
    end
end

local function options(parent, picker, controls)
    local view = picker.view
    if #view.scopes + #view.tabs + #view.strip + #view.steps == 0 then return end
    local section = el(parent, 'options', 'div', {class = 'picker-options'})
    if #view.scopes > 0 then
        group(section, 'scopes', view.scopes, if picker.kind == 'agents' then '에이전트 출처' else '모델 제공자', picker, controls, true)
    end
    if #view.tabs > 0 then group(section, 'tabs', view.tabs, '보기', picker, controls, false) end
    if #view.strip > 0 then group(section, 'strip', view.strip, view.stripLabel or '설정', picker, controls, true) end
    if #view.steps > 0 then group(section, 'steps', view.steps, view.stepsLabel or '단계', picker, controls, true) end
end

local function move(ui, rows, from, command, resultsKey, searchKey)
    local i, delta
    if command == 'first' then i, delta = 1, 1
    elseif command == 'last' then i, delta = #rows, -1
    elseif command == 'up' then i, delta = from - 1, -1
    else i, delta = from + 1, 1 end
    while i >= 1 and i <= #rows do
        local entry = rows[i]
        if not entry.disabled then
            local key = resultsKey .. '/' .. entry.id
            ui.focus(key)
            ui.scroll_into_view(key, 'nearest')
            return
        end
        i += delta
    end
    if command == 'up' and searchKey then ui.focus(searchKey); ui.scroll_into_view(searchKey, 'nearest') end
end

local function search(parent, picker, controls, resultsKey)
    local view = picker.view
    if view.placeholder == '' then return end
    local well = el(parent, 'well', 'div', {class = 'picker-search-well'})
    controls.icon(well, 'search')
    return el(well, 'search', 'input', {
        class = 'picker-search', type = 'text', autocomplete = 'off',
        ['aria-label'] = view.placeholder, placeholder = view.placeholder,
        value = if queryEdit then queryEdit.value else view.query,
        keys = searchKeys,
        on = {
            input = function(ui, ev) searchInput(ui, picker, ev.value) end,
            shortcut = function(ui, ev) move(ui, view.rows, 0, ev.value, resultsKey) end,
        },
    }).key
end

local function rows(parent, picker, controls, mode, searchKey)
    local view = picker.view
    local results = el(parent, 'results', 'section', {class = 'picker-results', ['aria-label'] = '항목 목록'})
    if #view.rows == 0 then
        local empty = el(results, 'empty', 'div', {class = 'picker-empty', role = 'status'})
        controls.icon(empty, if view.query ~= '' then 'search' else mode.icon, 'glyph picker-empty-icon')
        controls.label(empty, 'text', 'picker-empty-text', view.empty or (if view.query ~= '' then '검색 결과가 없어요.' else '표시할 항목이 없어요.'))
        return
    end
    local first, cursor, selected
    for _, entry in view.rows do
        if entry.disabled then continue end
        if not first then first = entry end
        if entry.selected or entry.id == view.selected then selected = selected or entry end
        if rowCursor and entry.id == rowCursor.id and entry.label == rowCursor.label then cursor = entry end
    end
    cursor = cursor or selected or first
    for index, entry in view.rows do
        local isSelected = entry.selected or entry.id == view.selected
        local key = kit.key(results, entry.id)
        local enabled = not entry.disabled
        local b = el(results, entry.id, 'button', {
            class = 'picker-row' .. (if isSelected then ' picker-selected' else '') .. (if entry.current then ' picker-current' else ''),
            disabled = if enabled then nil else 'true',
            ['aria-disabled'] = if enabled and blocked(picker) then 'true' else nil,
            ['aria-current'] = if entry.current then 'true' else nil,
            ['aria-pressed'] = tostring(isSelected),
            title = entry.reason,
            tabindex = if entry == cursor then '0' else '-1',
            motion = flip,
            keys = if enabled then rowKeys else nil,
            on = if enabled then {
                click = function(ui) activate(ui, picker, controls, entry, key) end,
                focus = function(ui)
                    if rowCursor and rowCursor.id == entry.id and rowCursor.label == entry.label then return end
                    rowCursor = entry
                    if entry ~= cursor then controls.render(ui) end
                end,
                shortcut = function(ui, ev) move(ui, view.rows, index, ev.value, results.key, searchKey) end,
            } else nil,
        })
        el(b, 'mark', 'span', {class = 'picker-row-mark', ['aria-hidden'] = 'true'})
        local copy = el(b, 'copy', 'span', {class = 'picker-row-copy'})
        controls.label(copy, 'name', 'picker-row-name', entry.label)
        present(copy, 'detail', 'picker-row-detail', entry.detail, controls.label)
        present(copy, 'meta', 'picker-row-meta', entry.meta, controls.label)
        present(copy, 'reason', 'picker-reason', entry.reason, controls.label)
        if isSelected or entry.current or (entry.tag and entry.tag ~= '') then
            local badges = el(b, 'badges', 'span', {class = 'picker-badges'})
            if entry.current then controls.label(badges, 'current', 'picker-badge applied', '현재') end
            if isSelected then controls.label(badges, 'selected', 'picker-badge selected', '선택') end
            present(badges, 'tag', 'picker-badge', entry.tag, controls.label)
        end
        if enabled then controls.icon(b, 'chevron', 'glyph tiny picker-row-next') end
    end
    return if cursor then kit.key(results, cursor.id) else nil
end

local function inspector(parent, view, controls)
    local section = el(parent, 'inspector', 'aside', {class = 'picker-inspector', ['aria-label'] = '선택 정보', ['aria-live'] = 'polite'})
    if #view.details > 0 then
        controls.label(section, 'heading', 'picker-caption', '상세 정보')
        local list = el(section, 'details', 'dl', {class = 'picker-details'})
        for i, detail in view.details do
            local fact = el(list, i, 'div', {class = 'picker-fact'})
            el(fact, 'label', 'dt', {class = 'picker-detail-label', text = detail.label})
            el(fact, 'value', 'dd', {class = 'picker-detail-value', text = detail.text})
        end
    end
    if view.preview then
        local preview = el(section, 'preview', 'section', {class = 'picker-preview', ['aria-label'] = '미리보기'})
        controls.label(preview, 'heading', 'picker-caption', '미리보기')
        controls.label(preview, 'text', 'picker-preview-text', view.preview)
    end
end

local function pagination(parent, picker, controls)
    local view = picker.view
    if view.pages <= 1 then return end
    local nav = el(parent, 'pager', 'nav', {class = 'picker-pager', ['aria-label'] = '페이지 이동'})
    local function pageButton(key, text, glyph, page)
        local off = page < 1 or page > view.pages
        local b = el(nav, key, 'button', {
            class = 'picker-page-button', ['aria-disabled'] = if off or blocked(picker) then 'true' else nil,
            on = {click = function(ui)
                if off or live.token ~= picker.token or confirmation or blocked(picker) then return end
                send(ui, picker, 'picker-page', tostring(page))
            end},
        })
        controls.icon(b, glyph, 'glyph tiny')
        controls.label(b, 'text', 'picker-choice-label', text)
    end
    pageButton('prev', '이전', 'back', view.page - 1)
    el(nav, 'page', 'span', {class = 'picker-page-number', text = view.page .. ' / ' .. view.pages, role = 'status'})
    pageButton('next', '다음', 'chevron', view.page + 1)
end

local function ready(parent, picker, controls, mode)
    local view = picker.view
    local body = el(parent, 'work', 'div', {class = 'picker-work', ['aria-busy'] = if view.busy then 'true' else nil})
    options(body, picker, controls)
    local hint = picker.message or view.hint
    if view.busy or hint then
        el(body, 'hint', 'p', {
            class = 'picker-hint', role = 'status',
            text = hint or 'OMP의 설정을 확인하고 있어요…',
        })
    end
    local showInspector = #view.details > 0 or (view.preview and view.preview ~= '')
    local area = el(body, 'area', 'div', {class = if showInspector then 'picker-area with-inspector' else 'picker-area'})
    local tools = el(area, 'tools', 'div', {class = 'picker-tools'})
    local searchKey = search(tools, picker, controls, kit.key(area, 'results'))
    local summary = el(tools, 'summary', 'div', {class = 'picker-results-summary'})
    controls.label(summary, 'title', 'picker-caption', if view.query == '' then '목록' else '검색 결과')
    el(summary, 'count', 'span', {class = 'picker-total', role = 'status', text = view.total .. '개'})
    pagination(summary, picker, controls)
    if showInspector then inspector(area, view, controls) end
    local rowKey = rows(area, picker, controls, mode, searchKey)
    if #view.actions > 0 then
        local footer = el(parent, 'actions', 'footer', {class = 'picker-actions', ['aria-label'] = '설정 작업'})
        for _, entry in view.actions do choice(footer, picker, controls, entry, 'picker-action') end
    end
    return searchKey or rowKey
end

local function message(parent, picker, controls)
    local failed = picker.phase == 'error'
    local state = el(parent, 'state', 'section', {class = 'picker-work picker-state', role = if failed then 'alert' else 'status'})
    local card = el(state, 'card', 'div', {class = 'picker-state-card'})
    local emblem = el(card, 'emblem', 'div', {class = if failed then 'picker-emblem failed' else 'picker-emblem'})
    controls.ring(emblem)
    controls.label(card, 'title', 'picker-state-title', if failed then '설정을 불러오지 못했어요' else '설정을 불러오는 중이에요')
    present(card, 'message', 'picker-state-copy', picker.message, controls.label)
    if failed then
        return controls.button(card, 'retry', 'picker-action', '다시 읽기', 'refresh', function(ui)
            if live.token == picker.token and sent ~= picker.token and closing ~= picker.token then
                send(ui, picker, 'picker-retry', '')
            end
        end).key
    end
end

local function confirm(parent, picker, controls)
    local pending = confirmation
    local screen = el(parent, 'confirm', 'section', {
        class = 'picker-confirm', role = 'alertdialog', ['aria-modal'] = 'true',
        ['aria-labelledby'] = confirmId, ['aria-describedby'] = confirmBodyId,
    })
    local card = el(screen, 'card', 'div', {class = 'picker-confirm-card'})
    local badge = el(card, 'badge', 'div', {class = 'picker-confirm-badge'})
    controls.ring(badge)
    controls.label(badge, 'text', 'picker-caption', if picker.view.reserving then '예약 확인' else '변경 확인')
    el(card, 'title', 'h2', {id = confirmId, class = 'picker-confirm-title', text = pending.label})
    el(card, 'message', 'p', {id = confirmBodyId, class = 'picker-confirm-copy', text = pending.message})
    local buttons = el(card, 'actions', 'div', {class = 'picker-confirm-actions'})
    local cancelButton = controls.button(buttons, 'cancel', 'picker-action', '취소', nil, function(ui)
        if confirmation == pending then cancel(ui, controls) end
    end)
    controls.button(buttons, 'apply', 'picker-action picker-apply picker-primary' .. (if pending.danger then ' picker-danger' else ''),
        if picker.view.reserving then '예약' else '적용', nil, function(ui)
            if confirmation ~= pending or live.token ~= pending.token or blocked(picker) then return end
            confirmation, focusRequest = nil, pending.source
            send(ui, picker, 'picker-apply', pending.id)
            controls.render(ui)
        end)
    return cancelButton.key
end

local function render(parent, _ui, picker, controls)
    local previous = live
    live = picker
    local view, priorView = picker.view, previous and previous.view
    local stageChanged = not previous or picker.kind ~= previous.kind or picker.phase ~= previous.phase
        or (view and priorView and (view.title ~= priorView.title or view.placeholder ~= priorView.placeholder))
    local fresh = not previous or picker.token ~= previous.token
    if stageChanged then rowCursor, queryEdit = nil, nil end
    if queryEdit and view and picker.token ~= queryEdit.token and view.query == queryEdit.value then queryEdit = nil end
    if confirmation and (stageChanged or fresh or (view and view.busy)) then
        if not stageChanged then focusRequest = confirmation.source end
        confirmation = nil
    end
    if closing and fresh then closing = nil end

    -- Keep the same mounted nodes through token rotations. The native modal
    -- trap makes everything behind the full-viewport layer non-interactive.
    local layer = el(parent, 'picker', 'div', {
        class = 'picker-layer', layer = modal, keys = escape,
        on = {shortcut = function(u) back(u, picker, controls) end, dismiss = function(u) back(u, picker, controls) end},
    })
    local sheet = el(layer, 'sheet', 'div', {
        class = 'picker-sheet', role = 'dialog', ['aria-modal'] = 'true',
        ['aria-labelledby'] = if confirmation then confirmId else dialogId,
    })
    local normal = el(sheet, 'layout', 'div', {
        class = if confirmation then 'picker-layout picker-behind-confirm' else 'picker-layout',
        inert = if confirmation then 'true' else nil,
        ['aria-hidden'] = if confirmation then 'true' else nil,
    })
    local mode = modes[picker.kind]
    local closeKey = hero(normal, picker, mode, controls)
    local preferred = if picker.phase == 'ready' then ready(normal, picker, controls, mode) else message(normal, picker, controls)
    if confirmation then
        local key = confirm(sheet, picker, controls)
        if confirmation.focused then return nil end
        confirmation.focused = true
        return key
    end
    local requested = focusRequest
    focusRequest = nil
    if stageChanged then return preferred or closeKey end
    return requested
end

return {render = render, reset = reset, back = back}
