-- The inbox can refresh observations or show a Cataly result. Only the
-- result's separately guarded handoff can take the user to an original.
local el = tern.kit.el

local function fresh(n)
    return n.source and not (n.stale or n.unread or n.cached)
end

local function progress(n)
    if n.unread then return '읽는 중' end
    if n.state == 'unknown' then return '상태 미확인' end
    if not n.source then return '원본 미확인' end
    if n.deliveryPending then return 'OMP 대기' end
    if n.state == 'pending' then return '시작 대기' end
    return '진행 중'
end

local function render(body, frame, sheet)
    local ctx, data, state = frame.ctx, frame.data, frame.state
    local chat = data.chat
    if not chat or state.recheck ~= chat.draftKey then state.recheck = nil end
    local actions = el(body, 'actions', 'div', {class = 'desk-actions inbox-actions'})
    local checked = if data.checked then '마지막 확인  ' .. data.checked else '상태 확인 중'
    sheet.text(actions, 'time', 'desk-help grow', checked)
    ctx.button(actions, 'refresh', 'flat desk-button inbox-refresh', '새로고침', 'refresh', function(ui)
        if not sheet.canAct(frame) then return end
        if chat and chat.recoveryKind then
            state.recheck = chat.draftKey
            ui.send(chat.token, 'recheck', '')
        else
            ui.send('workspace', 'refresh', '')
        end
    end, not sheet.canAct(frame))

    local list = sheet.section(body, 'requests', '확인 필요')
    if data.attentionRecovery then
        sheet.row(list, 'lost', 'desk-attention-result inbox-recovery', 'chat', '이전 대화',
            chat.recovery, ctx, nil, false, data.attentionRecovery)
    end
    local delivery, waiting, recovered = false, false, false
    local function item(group, n, class, tag)
        local function details(ui)
            if not sheet.canAct(frame) then return end
            sheet.dismiss(ui, frame, ctx)
            ctx.choose(ui, n)
        end
        -- A cached title could identify the previous occupant of this pane.
        local available = fresh(n)
        local title = if available then n.title or n.name elseif n.kind == 'agent' then '에이전트' else '하위 작업'
        sheet.row(group, n.key, class, if n.kind == 'agent' then 'chat' else 'task', title, n.waitReason, ctx,
            if available and not n.delivery then details else nil, not sheet.canAct(frame), tag)
    end
    for _, n in data.nodes do
        if state.recheck and chat and chat.draftKey == state.recheck and chat.origin == n.key
            and not chat.recoveryKind and fresh(n) and n.state ~= 'failed' and n.state ~= 'exited' and n.state ~= 'unknown' then
            recovered = true
        end
        if not n.attention then continue end
        item(list, n, 'desk-attention-result', n.attention)
        if n.delivery then delivery = true
        elseif n.state == 'waiting' or n.dialog then waiting = true end
    end
    if recovered then
        sheet.text(list, 'recovered', 'desk-help inbox-recovered', '현재 대화의 원본을 다시 확인했어요.', 'status')
    end
    if data.attentionHidden then
        sheet.text(list, 'hidden', 'desk-callout', '목록 밖에서 입력을 기다리는 대화가 ' .. data.attentionHidden .. '건 더 있어요.', 'status')
    end
    if data.attentionPartial then
        sheet.text(list, 'partial', 'desk-callout inbox-partial', '일부 작업이나 기록을 확인하지 못했어요. 새로고침하거나 Tern에서 원본을 확인하세요.', 'status')
    elseif data.attentionCount == 0 then
        sheet.text(list, 'empty', 'desk-empty', '지금 확인할 작업이 없어요.', 'status')
    end
    if delivery then
        sheet.text(list, 'delivery', 'desk-help', '전달 여부는 Tern에서 원본 대화로 돌아가 확인하세요. 같은 메시지를 다시 보내지 마세요.')
    end
    if waiting then
        sheet.text(list, 'policy', 'desk-help', '작업을 열어 내용을 확인하세요. 승인과 답변은 원본에서만 할 수 있어요.')
    end
    local running
    for _, n in data.nodes do
        if n.waitReason and not n.attention then
            running = running or sheet.section(body, 'progress', '진행 상황')
            item(running, n, 'inbox-progress', progress(n))
        end
    end
end

return {render = render}
