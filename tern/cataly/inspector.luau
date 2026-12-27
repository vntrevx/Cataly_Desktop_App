local el = tern.kit.el
local proof = require('proof_ui')
local REPLY_BYTES, REPLY_LINES = 600, 8
local kinds = { agent = '에이전트', task = '하위 작업', terminal = '터미널' }

local function excerpt(text)
    local stop = math.min(#text + 1, REPLY_BYTES + 1)
    local cursor = 1
    for i = 1, REPLY_LINES do
        local newline = text:find('\n', cursor, true)
        if not newline or newline >= stop then break end
        if i == REPLY_LINES then stop = newline; break end
        cursor = newline + 1
    end
    if stop > #text then return text, false end
    return text:sub(1, utf8.offset(text, 0, stop) - 1), true
end

local function section(parent, key, title)
    local block = el(parent, key, 'section', {class = 'inspector-section', ['aria-label'] = title})
    local head = el(block, 'head', 'header', {class = 'inspector-section-head'})
    el(head, 'title', 'h3', {class = 'inspector-section-title', text = title})
    return block, head
end

local function activity(parent, node, ctx)
    local block, head = section(parent, 'activity', '최근 도구 활동')
    local count = #node.events
    if count == 0 then
        ctx.label(block, 'empty', 'inspector-empty', '관측된 도구 활동이 없어요.')
        return
    end
    ctx.label(head, 'count', 'inspector-count', if node.tools and node.tools > count
        then '최근 ' .. count .. '건만' else count .. '건 관측')
    local rail = el(block, 'events', 'ul', {class = 'inspector-events', ['aria-label'] = '관측된 활동, 최신순'})
    for i = count, 1, -1 do
        local event = node.events[i]
        local step = el(rail, i, 'li', {class = 'inspector-event ' .. event.state})
        el(step, 'dot', 'span', {class = 'inspector-dot', ['aria-hidden'] = 'true'})
        local name = proof.tool(event)
        el(step, 'tool', 'span', {class = 'inspector-tool', text = name, title = name})
        ctx.status(step, event)
        -- Only the snapshot's already-projected target; never inspect raw tool input or output.
        if event.target ~= '' then
            el(step, 'target', 'span', {class = 'inspector-target', text = event.target, title = event.target})
        end
    end
end

local function response(parent, node, ctx)
    local block, head = section(parent, 'response', '에이전트 응답 발췌')
    if not node.reply then
        ctx.label(block, 'empty', 'inspector-empty', '관측된 응답이 없어요.')
        return
    end
    local text, clipped = excerpt(node.reply)
    if clipped then ctx.label(head, 'limit', 'inspector-count', '앞부분만 표시') end
    el(block, 'excerpt', 'p', {class = 'inspector-reply', text = text})
end

local function render(parent, node, ctx)
    local panel = el(parent, 'inspector', 'aside', {class = 'live-inspector', ['aria-label'] = '고정한 작업'})
    -- The host's opaque key changes with the task identity; scroll and controls
    -- survive live updates, not selection of a different task.
    local inner = el(panel, if node then node.key else 'missing', 'div', {class = 'inspector-inner'})
    local header = el(inner, 'header', 'header', {class = 'inspector-header'})
    local identity = el(header, 'identity', 'div', {class = 'inspector-identity'})
    local kicker = el(identity, 'kicker', 'div', {class = 'inspector-kicker'})
    ctx.icon(kicker, if node then node.kind else 'target', 'glyph tiny')
    ctx.label(kicker, 'label', 'inspector-kind', if node then kinds[node.kind] .. ' · 읽기 전용' else '고정한 작업')
    local title = if node then node.title else '작업을 확인할 수 없어요'
    el(identity, 'title', 'h2', {class = 'inspector-title', text = title, title = title})
    ctx.button(header, 'close', 'icon inspector-close', '작업 패널 닫기', 'x', ctx.close)

    if not node then
        el(inner, 'notice', 'p', {class = 'inspector-missing', role = 'status',
            text = '같은 작업을 현재 목록에서 확인할 수 없어요. 보드에서 다른 작업을 선택할 수 있어요.'})
        return
    end

    local current = ctx.current(node)
    local meta = el(identity, 'meta', 'div', {class = 'inspector-meta'})
    ctx.label(meta, 'name', 'inspector-name ellipsis', node.name)
    if node.delivery then
        ctx.status(meta, node)
    elseif not current then
        ctx.label(meta, 'status', 'status idle', '최신 상태 미확인')
    elseif node.dialog then
        ctx.label(meta, 'status', 'status waiting', if node.dialog == 'approval' then '승인 대기' else '답변 대기')
    elseif node.partial and (node.state == 'done' or node.state == 'failed' or node.state == 'exited') then
        ctx.label(meta, 'status', 'status unknown', '일부 기록')
    else
        ctx.status(meta, node)
    end
    if current and not node.partial then
        local badge = ctx.badge(node)
        if badge then ctx.label(meta, 'badge', 'inspector-badge', badge) end
    end

    local scroll = el(inner, 'scroll', 'div', {class = 'inspector-scroll', tabindex = '0',
        role = 'region', ['aria-label'] = '도구 활동과 응답 발췌'})
    local content = el(scroll, 'content', 'div', {class = 'inspector-content'})
    -- The excerpt heading already describes an in-flight response. Keep the
    -- extra notice for actual confidence gaps, including delivery uncertainty.
    local notice = (not current or node.partial) and ctx.notice(node)
    if notice then
        el(content, 'notice', 'p', {class = 'inspector-observation', role = 'status', text = notice})
    end
    proof.summary(content, current and node.proof, 'inspector-proof')
    local sections = el(content, 'sections', 'div', {class = 'inspector-sections'})
    if current then activity(sections, node, ctx) end
    response(sections, node, ctx)

    local actions = el(inner, 'actions', 'footer', {class = 'inspector-actions', ['aria-label'] = '작업 보기 옵션'})
    ctx.button(actions, 'details', 'inspector-details', '작업 상세 보기', 'go', ctx.details)
    if current then ctx.origin(actions, node) end
end

return { render = render }
