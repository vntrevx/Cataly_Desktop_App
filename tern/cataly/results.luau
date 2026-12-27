-- Result review belongs to this UI instance, not to OMP or the project.
local el = tern.kit.el
local MARK_LIMIT = 32
local settled = { done = true, failed = true, exited = true, idle = true }
local records, marks, cues = {}, {}, {}
local inspector = { records = records }
local deliveryByKey, deliveryByPane = {}, {}
local data, session, root, reading
local tick, version, marked, pending = 0, 0, 0, 0
local markOrder = 0

local function sameNode(a, b)
    return a.id == b.id and a.pane == b.pane and a.kind == b.kind and a.source == b.source
end

local function matches(a, b)
    if a.state ~= b.state or a.reply ~= b.reply or a.prompt ~= b.prompt or a.turn ~= b.turn
        or a.dialog ~= b.dialog or (a.proof and a.proof.status) ~= (b.proof and b.proof.status)
        or #a.events ~= #b.events then return false end
    for i, e in a.events do
        local other = b.events[i]
        if e.tool ~= other.tool or e.check ~= other.check or e.exit ~= other.exit or e.state ~= other.state
            or e.target ~= other.target then return false end
    end
    return true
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
        r.reviewable = current and complete and not n.dialog and n.reply ~= nil and settled[n.state] == true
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
        state = n.state, reply = n.reply, prompt = n.prompt, turn = n.turn,
        proof = n.proof, events = n.events, order = markOrder,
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
    if r.node.dialog or not settled[r.node.state] then return '이 응답이 작업의 마지막 결과인지는 아직 확인되지 않았어요.' end
end

local function currentView(selected, r)
    return reading == selected and records[r.node.key] == r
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
        reading = {
            key = n.key, id = n.id, pane = n.pane, kind = n.kind, source = n.source, mode = 'rich',
            ctx = ctx, records = records, sameNode = sameNode, current = currentView,
            actionable = actionable, markReviewed = markReviewed, settled = settled,
        }
    end
    if reading.version ~= r.version then
        reading.version, reading.open, reading.slices, reading.more = r.version, nil, nil, nil
    end
    local hero = el(content, 'hero', 'header', {class = 'results-hero'})
    local topline = el(hero, 'top', 'div', {class = 'results-topline'})
    ctx.icon(topline, n.kind)
    ctx.label(topline, 'name', 'results-kicker ellipsis', n.name)
    if r.delivery then ctx.label(topline, 'status', 'status waiting', deliveryStatus(r))
    elseif r.current and n.dialog then
        ctx.label(topline, 'status', 'status waiting', if n.dialog == 'approval' then '승인 대기' else '답변 대기')
    elseif r.current then ctx.status(topline, n)
    else ctx.label(topline, 'status', 'status idle', '이전 관측') end
    local mark = badge(n)
    if mark then ctx.label(topline, 'mark', 'results-badge', mark) end
    heading(hero, 'title', 'h1', 'results-title', n.title)
    reading.notice, reading.formatted = unavailable(r), data.resultKey == n.key
    local proof = require('proof_ui')
    proof.response(content, r, reading)
    proof.context(content, r, reading)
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
    if r then
        inspector.ctx = ctx
        require('proof_ui').origin(parent, r, inspector)
    end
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
