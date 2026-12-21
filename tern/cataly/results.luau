-- Result review belongs to this UI instance, not to OMP or the project.
local el = tern.kit.el
local MARK_LIMIT, SLICE_LIMIT, SLICE_BYTES = 32, 6, 1200
local settled = { done = true, failed = true, exited = true, idle = true }
local records, marks, cues = {}, {}, {}
local deliveryByKey, deliveryByPane = {}, {}
local data, session, root, reading
local tick, version, marked, pending = 0, 0, 0, 0
local markOrder = 0

local function sameNode(a, b)
    return a.id == b.id and a.pane == b.pane and a.kind == b.kind and a.source == b.source
end

local function matches(a, b)
    return a.state == b.state and a.reply == b.reply
end

local function indicator(r)
    if not r or not r.reviewable then return nil end
    local mark = marks[r.node.key]
    return if not mark then '새 결과' elseif mark.dirty then '다시 확인' else '검토함'
end

local function sync(model)
    if model.localHost == false or (model.session ~= nil and session ~= model.session)
        or (model.root ~= nil and root ~= model.root) then
        table.clear(records)
        table.clear(marks)
        table.clear(cues)
        marked, markOrder, reading = 0, 0, nil
        session, root = model.session, model.root
    end
    data, tick, pending = model, tick + 1, 0
    local gap = not model.localHost or not model.session or not model.root or model.error
        or model.paused or model.reviewing or model.picker
    table.clear(deliveryByKey)
    table.clear(deliveryByPane)
    for _, n in model.nodes do
        if n.delivery then
            deliveryByKey[n.key] = n.delivery
            if n.kind == 'agent' then deliveryByPane[n.pane] = n.delivery end
        end
    end
    for _, n in model.nodes do
        local direct, owner, pane = n.delivery, deliveryByKey[n.owner], deliveryByPane[n.pane]
        local delivery = if direct == 'unconfirmed' or owner == 'unconfirmed' or pane == 'unconfirmed'
            then 'unconfirmed' else direct or owner or pane
        local current = not (gap or delivery or n.stale or n.cached or n.unread)
        local complete = not n.partial
        local r = records[n.key]
        if not r or not sameNode(r.node, n) or not matches(r.node, n)
            or r.current ~= current or r.complete ~= complete or r.delivery ~= delivery then
            version += 1
            r = {version = version, current = current, complete = complete, delivery = delivery}
            records[n.key] = r
        end
        r.node, r.seen = n, tick
        r.reviewable = current and complete and n.reply ~= nil and settled[n.state] == true
        local m = marks[n.key]
        if m and not sameNode(m, n) then
            marks[n.key], marked, m = nil, marked - 1, nil
        end
        -- Once uncertain, don't infer continuity even if identical bytes reappear.
        if m and (not r.reviewable or not matches(m, n)) then m.dirty = true end
        if r.reviewable and (not m or m.dirty) then pending += 1 end
    end
    for key, r in records do
        if r.seen ~= tick then records[key] = nil end
    end
    for key, m in marks do
        if not records[key] then m.dirty = true end
    end
end

local function badge(n)
    local r = records[n.key]
    if not r or r.node ~= n or r.delivery then return nil end
    if n.reply or marks[n.key] then
        if not r.current then return '최신 확인 필요' end
        if not r.complete then return '일부 기록' end
    end
    return indicator(r)
end

-- Board cues mark the last state change the board itself observed for one
-- identity. Only a current, complete reading counts (a rolled-over tool
-- history alone does not make a state partial); any gap, a reused key, a
-- restart from `exited`, or time off the board forgets the baseline, so the
-- next reading is a first paint and never a change. Review is unaffected.
local function observe(onBoard)
    if not onBoard then table.clear(cues); return end
    for _, n in data.nodes do
        local r, c = records[n.key], cues[n.key]
        if c and not sameNode(c, n) then c = nil end
        if not r.current or not (r.complete or n.eventsOnly == true) or n.state == 'unknown' then
            c = nil
        elseif not c then
            c = {id = n.id, pane = n.pane, kind = n.kind, source = n.source, state = n.state}
        elseif c.state ~= n.state then
            if c.state == 'exited' then
                c.phase, c.cue = nil, nil
            else
                c.phase = if c.phase == 'a' then 'b' else 'a'
                c.cue = n.state
            end
            c.state = n.state
        end
        cues[n.key] = c
        if c then c.seen = tick end
    end
    for key, c in cues do
        if c.seen ~= tick then cues[key] = nil end
    end
end

local function cue(n)
    local c = cues[n.key]
    if c and c.cue and sameNode(c, n) then return 'cue-' .. c.phase .. ' cue-' .. c.cue end
end

local function actionable(r)
    local m = marks[r.node.key]
    return r.reviewable and (not m or m.dirty)
end

local function markReviewed(r)
    local n = r.node
    if records[n.key] ~= r or not actionable(r) then return false end
    if not marks[n.key] then
        if marked == MARK_LIMIT then
            local oldestKey, oldest = nil, math.huge
            for k, m in marks do
                if m.order < oldest then oldestKey, oldest = k, m.order end
            end
            local evicted = records[oldestKey]
            if evicted and evicted.reviewable and not marks[oldestKey].dirty then pending += 1 end
            marks[oldestKey] = nil
        else
            marked += 1
        end
    end
    markOrder += 1
    marks[n.key] = {
        id = n.id, pane = n.pane, kind = n.kind, source = n.source,
        state = n.state, reply = n.reply, order = markOrder,
    }
    pending -= 1
    return true
end

local function heading(parent, key, tag, class, text)
    return el(parent, key, tag, {class = class, text = text})
end

local function recap(parent, ctx)
    if pending == 0 then return end
    local card = el(parent, 'recap', 'section', {class = 'results-recap', ['aria-label'] = '이어서 보기'})
    local head = el(card, 'head', 'div', {class = 'results-recap-head'})
    heading(head, 'title', 'h2', 'section-title', '이어서 보기')
    ctx.label(head, 'count', 'results-recap-count', pending .. '건')
    ctx.label(card, 'hint', 'results-note', '검토할 응답만 모았어요. 검토 표시는 이 창에만 남아요.')
    local list = el(card, 'list', 'div', {class = 'results-recap-list', role = 'group',
        ['aria-label'] = '검토할 응답', tabindex = if pending > 4 then '0' else nil})
    for _, n in data.nodes do
        local r = records[n.key]
        if not actionable(r) then continue end
        local row = el(list, n.key .. '-' .. r.version, 'button', {class = 'results-recap-row', motion = {flip = 190},
            on = {click = function(ui)
                if records[n.key] == r and actionable(r) then ctx.choose(ui, r.node) end
            end}})
        ctx.icon(row, n.kind, 'results-recap-icon glyph')
        local name = el(row, 'name', 'span', {class = 'results-recap-name'})
        ctx.label(name, 'title', 'ellipsis', n.title)
        ctx.label(name, 'source', 'small ellipsis', n.name)
        ctx.label(row, 'mark', 'results-badge', indicator(r))
        ctx.icon(el(row, 'end', 'span', {class = 'subtle'}), 'chevron', 'glyph tiny')
    end
end

-- Source ranges are offsets into this response only. Blank lines delimit
-- blocks; the view makes no claim about their meaning, relevance or progress.
local function sourceSlices(text)
    local slices, first, firstLine, last = {}, nil, nil, nil
    local cursor, line = 1, 1
    local function push(stopLine)
        if #slices == SLICE_LIMIT then return true end
        local clipped = last - first + 1 > SLICE_BYTES
        local stop = if clipped then utf8.offset(text, 0, first + SLICE_BYTES) - 1 else last
        local piece = text:sub(first, stop)
        if clipped then
            stopLine = firstLine
            for _ in piece:gmatch('\n') do stopLine += 1 end
        end
        local previewEnd = math.min(piece:find('\n', 1, true) or #piece + 1, utf8.offset(piece, 57) or #piece + 1)
        local previewLast = if piece:byte(previewEnd - 1) == 13 then previewEnd - 2 else previewEnd - 1
        slices[#slices + 1] = {
            text = piece, clipped = clipped,
            lines = if firstLine == stopLine then firstLine .. '행' else firstLine .. '–' .. stopLine .. '행',
            preview = piece:sub(1, previewLast) .. (if previewEnd <= #piece then '…' else ''),
        }
        first = nil
        return false
    end
    while cursor <= #text do
        local after = text:find('\n', cursor, true) or #text + 1
        if text:match('^[ \t\r]*()', cursor) >= after then
            if first and push(line - 1) then return slices, true end
        else
            if not first then first, firstLine = cursor, line end
            last = if text:byte(after - 1) == 13 then after - 2 else after - 1
        end
        cursor, line = after + 1, line + 1
    end
    return slices, first ~= nil and push(line - 1)
end

local function canGiveFeedback(ctx, r)
    if not r.reviewable or r.node.state == 'exited' then return false end
    local owner = ctx.agentAt(r.node.pane)
    local origin = owner and records[owner.key]
    return origin and origin.current and owner.chat and owner.source and owner.source == r.node.source
        and settled[owner.state] and owner.state ~= 'exited'
end

local function showSlices(parent, r, ctx)
    local selected = reading
    if not selected.slices then selected.slices, selected.more = sourceSlices(r.node.reply) end
    ctx.label(parent, 'hint', 'results-note', '응답에서 그대로 가져온 발췌예요. 줄 번호는 표시된 응답을 기준으로 해요.')
    local list = el(parent, 'slices-' .. r.version, 'div', {class = 'results-slices'})
    for i, slice in selected.slices do
        local entry = el(list, i, 'section', {class = 'results-slice'})
        local open = selected.open == i
        local row = el(entry, 'row', 'button', {class = 'results-slice-row', ['aria-expanded'] = if open then 'true' else 'false',
            on = {click = function(ui)
                if reading ~= selected or records[r.node.key] ~= r then return end
                selected.open = if open then nil else i
                ctx.render(ui)
            end}})
        ctx.label(row, 'range', 'results-range', slice.lines)
        ctx.label(row, 'preview', 'results-slice-preview ellipsis', slice.preview)
        ctx.icon(row, if open then 'minus' else 'plus', 'glyph tiny')
        if open then
            local body = el(entry, 'body', 'div', {class = 'results-slice-body'})
            if slice.clipped then ctx.label(body, 'hint', 'results-note', '이 구간의 앞부분만 표시해요. 전체는 텍스트 보기에서 확인하세요.') end
            heading(body, 'text', 'p', 'results-plain', slice.text)
            if r.current and not slice.clipped then
                local actions = el(body, 'actions', 'div', {class = 'results-actions'})
                ctx.button(actions, 'copy', 'flat', '이 발췌 복사', 'file', function(ui)
                    if reading == selected and selected.mode == 'slices' and selected.open == i and records[r.node.key] == r then
                        ctx.copy(ui, slice.text)
                    end
                end)
                if canGiveFeedback(ctx, r) then
                    ctx.button(actions, 'feedback', 'flat', '인용해 피드백 쓰기', 'chat', function(ui)
                        if reading == selected and selected.mode == 'slices' and selected.open == i
                            and records[r.node.key] == r and canGiveFeedback(ctx, r) then
                            ctx.feedback(ui, r.node, slice.text)
                        end
                    end)
                    ctx.label(actions, 'policy', 'results-note', '대화에서 편집할 수 있어요. 자동으로 보내지 않아요.')
                end
            end
        end
    end
    if selected.more then ctx.label(parent, 'more', 'results-note', '첫 6개 구간만 발췌했어요. 나머지는 텍스트 보기에서 확인하세요.') end
end

local function viewMode(parent, name, title, r, ctx)
    local selected = reading
    local pressed = selected.mode == name
    local control = el(parent, name, 'button', {class = if pressed then 'flat chosen' else 'flat',
        ['aria-pressed'] = if pressed then 'true' else 'false', on = {click = function(ui)
            if reading ~= selected or records[r.node.key] ~= r or selected.mode == name then return end
            selected.mode = name
            ctx.render(ui)
        end}})
    ctx.label(control, 'label', 'btn-label', title)
end

local function deliveryStatus(r)
    local scope = if r.node.delivery == r.delivery then '' else '담당 대화 '
    return scope .. (if r.delivery == 'queued' then '전달 확인 중' else '전달 미확인')
end

local function unavailable(r)
    if r.delivery == 'queued' then return '요청이 원본에 도착했는지 아직 확인되지 않았어요.' end
    if r.delivery == 'unconfirmed' then return '요청의 전달 여부를 확인하지 못했어요. 같은 요청을 다시 보내지 마세요.' end
    if data.reviewing then return '파일 검토 중에는 작업 내역을 갱신하지 않아요.' end
    if data.paused then return '작업 내역 갱신이 일시 중단됐어요.' end
    if data.picker then return '설정이 열려 있는 동안에는 결과를 확정하지 않아요.' end
    if not data.root then return '작업 폴더가 확인되지 않았어요.' end
    if not r.current then return '최신 관측이 아직 도착하지 않았어요.' end
    if not r.complete then return '일부 기록만 관측됐어요. 전체 내역은 원본에서 확인하세요.' end
    if not settled[r.node.state] then return '이 응답이 작업의 마지막 결과인지는 아직 확인되지 않았어요.' end
end

local function textMap(content, r, ctx)
    local n = r.node
    local section = el(content, 'result', 'section', {class = 'results-sheet', ['aria-label'] = '응답 결과'})
    local header = el(section, 'head', 'div', {class = 'results-head'})
    heading(header, 'title', 'h2', 'section-title', if n.reply then '관측된 응답' else '응답 결과')
    if n.reply then ctx.label(header, 'scope', 'results-note', '이 작업에서 읽은 발췌  ·  읽기 전용') end
    local note = unavailable(r)
    if note and (n.reply or not r.current or not r.complete) then ctx.label(section, 'confidence', 'results-notice', note) end
    if not n.reply then
        local line = if r.delivery then '이 요청의 응답은 아직 확인되지 않았어요'
            elseif not r.current then '최신 응답을 확인할 수 없어요'
            elseif n.state == 'working' then '작업은 진행 중이고, 표시할 응답은 아직 없어요'
            elseif n.state == 'pending' then '작업이 시작을 기다리고 있어요'
            elseif n.state == 'waiting' then '원본에서 추가 입력을 기다리고 있어요'
            elseif n.state == 'failed' then '작업에서 오류가 관측됐어요'
            else '이 작업에서 읽어 온 응답이 없어요'
        local blank = el(section, 'blank', 'div', {class = 'results-blank', role = 'status'})
        ctx.icon(blank, if n.state == 'working' or n.state == 'pending' then 'target' else 'file')
        ctx.label(blank, 'title', 'results-blank-title', line)
        return
    end
    local tools = el(section, 'tools', 'div', {class = 'results-toolbar'})
    local modes = el(tools, 'modes', 'div', {class = 'results-actions', role = 'group', ['aria-label'] = '응답 보기 방식'})
    viewMode(modes, 'rich', '서식 보기', r, ctx)
    viewMode(modes, 'plain', '텍스트 보기', r, ctx)
    viewMode(modes, 'slices', '발췌 보기', r, ctx)
    if r.current then
        ctx.button(tools, 'copy-' .. r.version, 'quiet results-copy', '응답 발췌 전체 복사', 'file', function(ui)
            if records[n.key] == r then ctx.copy(ui, r.node.reply) end
        end)
    end
    local body = el(section, 'body', 'div', {class = 'results-body'})
    if reading.mode == 'slices' then
        showSlices(body, r, ctx)
    elseif reading.mode == 'rich' and r.current and data.resultKey == n.key then
        ctx.embed(el(body, 'native', 'div', {class = 'results-native', ['aria-label'] = '서식 있는 응답'}).key)
    else
        if reading.mode == 'rich' and r.current then
            ctx.label(body, 'fallback', 'results-note', '서식이 준비되기 전에는 텍스트로 표시해요.')
        end
        heading(body, 'plain', 'p', 'results-plain', n.reply)
    end
    if r.reviewable then
        local foot = el(section, 'foot', 'div', {class = 'results-review'})
        ctx.label(foot, 'hint', 'results-note', '검토 표시는 이 창에서만 유지돼요. 원본과 작업 상태는 바꾸지 않아요.')
        local available = actionable(r)
        local mark = el(foot, 'review-' .. r.version, 'button', {class = if available then 'primary results-mark' else 'flat results-mark',
            ['aria-disabled'] = if available then nil else 'true', on = {click = function(ui)
                if markReviewed(r) then ctx.render(ui) end
            end}})
        ctx.icon(mark, 'task')
        ctx.label(mark, 'text', 'btn-label', if available then '검토했다고 표시' else '검토함')
    end
end

local function originAction(parent, r, ctx)
    local n = r.node
    if not r.current or n.state == 'exited' then return end
    local function join(ui)
        if records[n.key] == r then ctx.join(ui, r.node) end
    end
    if n.state == 'waiting' then
        -- Space and pointer clicks are deliberate; Enter must not open the
        -- approval context even if this happens to be the focused control.
        local original = el(parent, 'original-' .. r.version, 'button', {class = 'flat',
            keys = {enter = 'stay', ['shift+enter'] = 'stay'}, ['aria-keyshortcuts'] = 'Space', on = {click = join}})
        ctx.icon(original, 'terminal')
        ctx.label(original, 'label', 'btn-label', '원본에서 확인')
        ctx.label(parent, 'keyboard', 'results-note', '키보드로는 Space 키를 누르세요.')
    else
        local owner = ctx.agentAt(n.pane)
        local origin = owner and records[owner.key]
        if origin and origin.current and owner.chat then
            ctx.button(parent, 'chat-' .. r.version, 'flat', if n.kind == 'task' then '담당 대화 보기' else '대화 보기', 'chat', function(ui)
                if records[n.key] == r and records[owner.key] == origin and origin.node.chat then
                    ctx.openChat(ui, 'select', r.node)
                end
            end)
        else
            ctx.button(parent, 'original-' .. r.version, 'flat', '원본 터미널 열기', 'terminal', join)
        end
    end
end

local function detail(parent, n, ctx)
    local r = n and records[n.key]
    local scroll = el(parent, if r then 'detail-' .. n.key else 'detail-missing', 'div', {class = 'scroll results-scroll',
        tabindex = '0', ['aria-label'] = '작업 결과 페이지'})
    local content = el(scroll, 'content', 'article', {class = 'content results-page'})
    if data.error or not data.localHost or not r then
        reading = nil
        local title = if data.error then '작업 결과를 읽지 못했어요'
            elseif not data.localHost then '로컬 작업에 연결되지 않았어요' else '작업이 현재 목록에 없어요'
        heading(content, 'title', 'h1', 'results-title', title)
        local help = data.error or (if not data.localHost then '이 컴퓨터의 Tern 세션을 열어 주세요.'
            else '작업 목록이나 원본에서 최신 내역을 확인하세요.')
        el(content, 'message', 'p', {class = 'results-notice', role = 'status', text = help})
        return
    end
    if not reading or reading.key ~= n.key or not sameNode(reading, n) then
        reading = {key = n.key, id = n.id, pane = n.pane, kind = n.kind, source = n.source, mode = 'rich'}
    end
    if reading.version ~= r.version then
        reading.version, reading.open, reading.slices, reading.more = r.version, nil, nil, nil
    end
    local hero = el(content, 'hero', 'header', {class = 'results-hero'})
    local topline = el(hero, 'top', 'div', {class = 'results-topline'})
    ctx.icon(topline, n.kind)
    ctx.label(topline, 'name', 'results-kicker ellipsis', n.name)
    if r.delivery then ctx.label(topline, 'status', 'status waiting', deliveryStatus(r))
    elseif r.current then ctx.status(topline, n)
    else ctx.label(topline, 'status', 'status idle', '이전 관측') end
    local mark = badge(n)
    if mark then ctx.label(topline, 'mark', 'results-badge', mark) end
    heading(hero, 'title', 'h1', 'results-title', n.title)
    textMap(content, r, ctx)

    local source = el(content, 'source', 'section', {class = 'results-context', ['aria-label'] = '작업과 원본'})
    local head = el(source, 'head', 'div', {class = 'results-head'})
    heading(head, 'title', 'h2', 'section-title', '작업과 원본')
    local meta = el(source, 'meta', 'div', {class = 'results-actions'})
    originAction(meta, r, ctx)
    local owner = n.owner and ctx.byKey[n.owner]
    if owner and not r.delivery then
        ctx.button(meta, 'owner-' .. r.version, 'quiet results-owner', owner.name .. '에서 위임', 'back', function(ui)
            local current = records[owner.key]
            if records[n.key] == r and current and not current.delivery and sameNode(current.node, owner) then
                ctx.choose(ui, current.node)
            end
        end)
    end
    if n.model then ctx.label(meta, 'model', 'results-note', n.model) end
    if n.tools then ctx.label(meta, 'tools', 'results-note', '관측된 도구 사용 ' .. n.tools .. '회') end
    if n.prompt then
        local request = el(source, 'request', 'section', {class = 'results-request', ['aria-label'] = '요청 발췌'})
        heading(request, 'title', 'h3', 'results-kicker', '요청 발췌')
        heading(request, 'text', 'p', 'results-plain', n.prompt)
    end
    if #n.events > 0 then
        local trace = el(content, 'trace', 'section', {class = 'results-context', ['aria-label'] = '최근 도구 활동'})
        heading(trace, 'title', 'h2', 'section-title', '최근 도구 활동')
        local steps = el(trace, 'steps', 'ul', {class = 'results-steps'})
        for i, event in n.events do
            local step = el(steps, i, 'li', {class = 'results-step'})
            ctx.label(step, 'tool', 'results-tool', event.tool)
            if event.target ~= '' then ctx.label(step, 'target', 'results-target', event.target) end
            ctx.status(step, event)
        end
    end
    local children
    for _, row in data.nodes do
        if row.owner ~= n.key then continue end
        if not children then
            children = el(content, 'children', 'section', {class = 'results-context', ['aria-label'] = '위임한 작업'})
            heading(children, 'title', 'h2', 'section-title', '위임한 작업')
        end
        ctx.line(children, row, function(ui)
            local current = records[row.key]
            if current and sameNode(current.node, row) then ctx.choose(ui, current.node) end
        end)
    end
end

-- The inspector reads only the record of the node it is given, and only while
-- that node is the one the latest snapshot holds.
local function recordOf(n)
    local r = records[n.key]
    if r and r.node == n then return r end
end

local function origin(parent, n, ctx)
    local r = recordOf(n)
    if r then originAction(parent, r, ctx) end
end

local function current(n)
    local r = recordOf(n)
    return r ~= nil and r.current
end

local function notice(n)
    local r = recordOf(n)
    if not r then return '최신 관측이 아직 도착하지 않았어요.' end
    local note = unavailable(r)
    if note and (n.reply or not r.current or not r.complete) then return note end
end

return {
    sync = sync, detail = detail, recap = recap, badge = badge, count = function() return pending end,
    sameNode = sameNode, observe = observe, cue = cue, origin = origin, current = current, notice = notice,
}
