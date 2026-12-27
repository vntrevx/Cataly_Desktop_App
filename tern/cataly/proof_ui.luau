-- Loaded only for an inspector or a full result. Never infer evidence from the
-- agent's answer, even when the text sounds like a command result.
local el = tern.kit.el
local SLICE_LIMIT, SLICE_BYTES = 6, 1200

local function summary(parent, proof, class)
    local status = if proof then proof.status else 'unknown'
    local label = if proof then proof.label else '검사 결과 미확인'
    el(parent, 'proof', 'p', {class = class .. ' proof-state proof-' .. status, role = 'status',
        text = '도구 기록  ·  ' .. label})
end

local function tool(event)
    local name = event.tool
    if event.check then name ..= ' · ' .. event.check end
    if event.exit then name ..= ' · 종료 코드 ' .. event.exit end
    return name
end

local function heading(parent, key, tag, class, text)
    return el(parent, key, tag, {class = class, text = text})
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

local function canGiveFeedback(selected, r)
    if not r.reviewable or r.node.state == 'exited' then return false end
    local owner = selected.ctx.agentAt(r.node.pane)
    local origin = owner and selected.records[owner.key]
    return origin and origin.current and owner.chat and owner.source and owner.source == r.node.source
        and selected.settled[owner.state] and owner.state ~= 'exited' and not owner.dialog
end

local function showSlices(parent, r, selected)
    local ctx = selected.ctx
    if not selected.slices then selected.slices, selected.more = sourceSlices(r.node.reply) end
    ctx.label(parent, 'hint', 'results-note', '응답에서 그대로 가져온 발췌예요. 줄 번호는 표시된 응답을 기준으로 해요.')
    local list = el(parent, 'slices-' .. r.version, 'div', {class = 'results-slices'})
    for i, slice in selected.slices do
        local entry = el(list, i, 'section', {class = 'results-slice'})
        local open = selected.open == i
        local row = el(entry, 'row', 'button', {class = 'results-slice-row', ['aria-expanded'] = if open then 'true' else 'false',
            on = {click = function(ui)
                if not selected:current(r) then return end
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
                    if selected:current(r) and selected.mode == 'slices' and selected.open == i then
                        ctx.copy(ui, slice.text)
                    end
                end)
                if canGiveFeedback(selected, r) then
                    ctx.button(actions, 'feedback', 'flat', '인용해 피드백 쓰기', 'chat', function(ui)
                        if selected:current(r) and selected.mode == 'slices' and selected.open == i
                            and canGiveFeedback(selected, r) then ctx.feedback(ui, r.node, slice.text) end
                    end)
                    ctx.label(actions, 'policy', 'results-note', '대화에서 편집할 수 있어요. 자동으로 보내지 않아요.')
                end
            end
        end
    end
    if selected.more then ctx.label(parent, 'more', 'results-note', '첫 6개 구간만 발췌했어요. 나머지는 텍스트 보기에서 확인하세요.') end
end

local function response(content, r, selected)
    local n, ctx = r.node, selected.ctx
    local section = el(content, 'result', 'section', {class = 'results-sheet', ['aria-label'] = '응답 결과'})
    summary(section, r.current and n.proof, 'proof-summary')
    local header = el(section, 'head', 'div', {class = 'results-head'})
    heading(header, 'title', 'h2', 'section-title', if n.reply then '에이전트 응답' else '응답 결과')
    if n.reply then ctx.label(header, 'scope', 'results-note', '읽기 전용 발췌') end
    if selected.notice and (n.reply or not r.current or not r.complete) then
        ctx.label(section, 'confidence', 'results-notice', selected.notice)
    end
    if not n.reply then
        local line = if r.delivery then '이 요청의 응답은 아직 확인되지 않았어요'
            elseif not r.current then '최신 응답을 확인할 수 없어요'
            elseif n.dialog == 'approval' or n.attention == '승인 대기' then '원본에서 도구 승인을 기다리고 있어요'
            elseif n.attention == '승인 거절' or n.attention == '거절 보고' then n.waitReason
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
    local function mode(name, title)
        local pressed = selected.mode == name
        local control = el(modes, name, 'button', {class = if pressed then 'flat chosen' else 'flat',
            ['aria-pressed'] = if pressed then 'true' else 'false', on = {click = function(ui)
                if not selected:current(r) or selected.mode == name then return end
                selected.mode = name
                ctx.render(ui)
            end}})
        ctx.label(control, 'label', 'btn-label', title)
    end
    mode('rich', '서식 보기')
    mode('plain', '텍스트 보기')
    mode('slices', '발췌 보기')
    if r.current then
        ctx.button(tools, 'copy-' .. r.version, 'quiet results-copy', '응답 발췌 전체 복사', 'file', function(ui)
            if selected:current(r) then ctx.copy(ui, r.node.reply) end
        end)
    end
    local body = el(section, 'body', 'div', {class = 'results-body'})
    if selected.mode == 'slices' then
        showSlices(body, r, selected)
    elseif selected.mode == 'rich' and r.current and selected.formatted then
        ctx.embed(el(body, 'native', 'div', {class = 'results-native', ['aria-label'] = '서식 있는 응답'}).key)
    else
        if selected.mode == 'rich' and r.current then
            ctx.label(body, 'fallback', 'results-note', '서식이 준비되기 전에는 텍스트로 표시해요.')
        end
        heading(body, 'plain', 'p', 'results-plain', n.reply)
    end
    if r.reviewable then
        local foot = el(section, 'foot', 'div', {class = 'results-review'})
        ctx.label(foot, 'hint', 'results-note', '검토 표시는 이 창에서만 유지돼요. 원본과 작업 상태는 바꾸지 않아요.')
        local available = selected.actionable(r)
        local mark = el(foot, 'review-' .. r.version, 'button', {class = if available then 'primary results-mark' else 'flat results-mark',
            ['aria-disabled'] = if available then nil else 'true', on = {click = function(ui)
                if selected:current(r) and selected.markReviewed(r) then ctx.render(ui) end
            end}})
        ctx.icon(mark, 'task')
        ctx.label(mark, 'text', 'btn-label', if available then '검토했다고 표시' else '검토함')
    end
end

local function originAction(parent, r, view)
    local n, ctx, records = r.node, view.ctx, view.records
    if not r.current or n.state == 'exited' then return end
    local owner = ctx.agentAt(n.pane)
    local origin = owner and records[owner.key]
    if n.kind ~= 'terminal' and (not n.source or not origin or not origin.current or owner.source ~= n.source
        or owner.state == 'exited') then return end
    local function join(ui)
        if records[n.key] == r and (not owner or records[owner.key] == origin) then ctx.join(ui, r.node) end
    end
    if n.state == 'waiting' or n.attention == '승인 대기'
        or (owner and (owner.state == 'waiting' or owner.dialog or owner.attention == '승인 대기')) then
        -- Opening the approval context requires Space or a deliberate click.
        local original = el(parent, 'original-' .. r.version, 'button', {class = 'flat',
            keys = {enter = 'stay', ['shift+enter'] = 'stay'}, ['aria-keyshortcuts'] = 'Space', on = {click = join}})
        ctx.icon(original, 'terminal')
        ctx.label(original, 'label', 'btn-label', '원본에서 확인')
        ctx.label(parent, 'keyboard', 'results-note', '키보드로는 Space 키를 누르세요.')
    elseif origin and owner.chat then
        ctx.button(parent, 'chat-' .. r.version, 'flat', if n.kind == 'task' then '담당 대화 보기' else '대화 보기', 'chat', function(ui)
            if records[n.key] == r and records[owner.key] == origin and origin.node.chat then
                ctx.openChat(ui, 'select', r.node)
            end
        end)
    else
        ctx.button(parent, 'original-' .. r.version, 'flat', '원본 터미널 열기', 'terminal', join)
    end
end

local function context(content, r, selected)
    local n, ctx = r.node, selected.ctx
    local source = el(content, 'source', 'section', {class = 'results-context', ['aria-label'] = '작업과 원본'})
    local head = el(source, 'head', 'div', {class = 'results-head'})
    heading(head, 'title', 'h2', 'section-title', '작업과 원본')
    local meta = el(source, 'meta', 'div', {class = 'results-actions'})
    originAction(meta, r, selected)
    local owner = n.owner and ctx.byKey[n.owner]
    if owner and not r.delivery then
        ctx.button(meta, 'owner-' .. r.version, 'quiet results-owner', owner.name .. '에서 위임', 'back', function(ui)
            local current = selected.records[owner.key]
            if selected:current(r) and current and not current.delivery and selected.sameNode(current.node, owner) then
                ctx.choose(ui, current.node)
            end
        end)
    end
    if n.model then ctx.label(meta, 'model', 'results-note', n.model) end
    if n.tools then ctx.label(meta, 'tools', 'results-note', '관측된 도구 기록 ' .. n.tools .. '건') end
    if n.prompt then
        local request = el(source, 'request', 'section', {class = 'results-request', ['aria-label'] = '요청 발췌'})
        heading(request, 'title', 'h3', 'results-kicker', '요청 발췌')
        heading(request, 'text', 'p', 'results-plain', n.prompt)
    end
    if r.current and #n.events > 0 then
        local trace = el(content, 'trace', 'section', {class = 'results-context', ['aria-label'] = '최근 도구 활동'})
        heading(trace, 'title', 'h2', 'section-title', '최근 도구 활동')
        local steps = el(trace, 'steps', 'ul', {class = 'results-steps'})
        for i, event in n.events do
            local step = el(steps, i, 'li', {class = 'results-step'})
            ctx.label(step, 'tool', 'results-tool', tool(event))
            if event.target ~= '' then ctx.label(step, 'target', 'results-target', event.target) end
            ctx.status(step, event)
        end
    end
end

return { summary = summary, tool = tool, response = response, context = context, origin = originAction }
