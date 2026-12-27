-- The replica proposes actions. Only the window can establish pane identity,
-- interpret queue observations, or grant a reservation.
local el = tern.kit.el
local drafts = require('composer')
local expanded
local modes = {prompt = '메시지', steer = '지금 전달', after = '다음에 전달'}
local labels = {
    checking = '확인 중', pending = 'OMP 대기', observed = '기록 확인', unknown = '미확인',
    restoring = '회수 확인 중', restored = '원본 초안',
}
local function receipt(parent, record, ctx)
    local state = record.state
    local row = el(parent, record.id, 'div', {class = 'row live-record'})
    ctx.label(row, 'kind', 'live-kind', modes[record.kind])
    el(row, 'excerpt', 'span', {class = 'grow ellipsis', text = record.text, title = record.text})
    local tone = if state == 'unknown' then 'unknown' elseif state == 'observed' or state == 'restored' then 'done' else 'working'
    ctx.label(row, 'state', 'live-status ' .. tone, labels[state])
end

local function history(parent, chat, ctx)
    local list = chat.records
    if not list or #list == 0 then return end
    local box = el(parent, 'receipts', 'section', {class = 'live-receipts', ['aria-label'] = '지시 전달 내역'})
    local show = expanded == chat.draftKey
    if #list > 2 then
        ctx.button(box, 'older', 'quiet live-older', if show then '이전 지시 접기' else '이전 지시 보기',
            if show then 'up' else 'down', function(ui)
                expanded = if show then nil else chat.draftKey
                ctx.render(ui)
            end)
    end
    for index, record in ipairs(list) do
        if show or index > #list - 2 or record.id == chat.dequeue then receipt(box, record, ctx) end
    end
end

local phases = {
    queued = '전달 확인 중 · 이미 실행됐을 수 있으니 다시 보내지 마세요.',
    working = '응답 중', waiting = '원본 입력이 필요해요',
    stopping = '중지 요청 중', unconfirmed = '전달 여부 미확인', unavailable = '연결 확인 필요',
    setup = '원본 OMP에서 초기 설정을 완료해 주세요.', failed = '작업 오류', exited = '대화 종료',
}

local function phase(parent, chat, current, sending, ctx, live)
    local state = chat.phase
    local title = if sending then '요청 확인 중' else phases[state]
    local alert = current and current.attention
    local decision = not sending and not live and (state == 'working' or state == 'waiting' or state == 'ready')
        and (alert == '승인 대기' or alert == '승인 거절' or alert == '거절 보고')
    if decision then
        title = alert .. ' · ' .. current.waitReason
    elseif not sending and not live and current and (state == 'working' or state == 'waiting') then
        title = current.waitReason or current.attention or title
    end
    if not title then return end
    local row = el(parent, 'phase', 'div', {class = 'row chat-state'})
    local tone = if not decision then state elseif alert == '승인 대기' then 'waiting' else 'idle'
    el(row, 'dot', 'span', {class = 'dot ' .. tone})
    ctx.label(row, 'status', 'small grow', title)
    if not current or sending or chat.pending or current.delivery then return end
    if state == 'waiting' or state == 'setup' or (decision and alert == '승인 대기') then
        local setup = state == 'setup'
        ctx.handoff(row, 'original', 'quiet', if setup then 'OMP 설정 열기' else '원본에서 확인',
            '원본에서 확인', function(ui) ctx.join(ui, current, setup) end, ctx.blocked())
    elseif state == 'failed' or state == 'unavailable' then
        ctx.button(row, 'original', 'quiet', '원본 터미널 열기', 'terminal', function(ui) ctx.join(ui, current) end,
            ctx.blocked() or not current.source or current.stale or current.cached or current.unread)
    end
end

local function status(parent, chat, ctx)
    if chat.dequeue then
        local row = el(parent, 'withdraw', 'div', {class = 'row live-strip'})
        ctx.label(row, 'hint', 'grow live-explain', '마지막 대기 지시를 원본 OMP 입력창으로 되돌려요.')
        ctx.button(row, 'restore', 'flat live-withdraw', '대기 취소', nil, function(ui)
            ui.send(chat.token, 'withdraw', chat.dequeue)
        end, ctx.blocked())
    end
    local phase = chat.phase
    if chat.recovery or phase == 'unavailable' or phase == 'failed' or phase == 'exited' or phase == 'unconfirmed' then
        local row = el(parent, 'recover', 'div', {class = 'row live-strip'})
        ctx.label(row, 'reason', 'grow live-explain', chat.recovery or '요청을 다시 보내지 않고 원래 대화의 상태만 확인해요.')
        ctx.button(row, 'read', 'flat chat-recheck', '다시 확인', 'refresh', function(ui)
            ui.send(chat.token, 'recheck', '')
        end, ctx.blocked())
    end
end

local function reservation(parent, pending, ctx)
    if not pending then return end
    local row = el(parent, 'reserved', 'div', {class = 'row live-strip model-reservation', role = 'status'})
    ctx.label(row, 'target', if pending.issue then 'grow unknown' elseif pending.active then 'grow' else 'grow done', pending.label)
    if pending.cancel then
        ctx.button(row, 'cancel', 'flat model-cancel', '예약 취소', nil, function(ui)
            ui.send(pending.token, 'picker-unschedule', '')
        end, ctx.blocked())
    end
end

local function actions(parent, chat, ctx, problem)
    local draft = drafts.draft(chat.draftKey)
    local disabled = not chat.canDirect or ctx.blocked() or problem ~= nil
    local commands = el(parent, 'live', 'div', {class = 'row live-actions', role = 'group', ['aria-label'] = '작업 중 지시'})
    local hint = if not chat.canDirect then '원본 입력창을 확인한 뒤 지시할 수 있어요.'
        elseif problem and problem ~= '' then problem
        elseif draft.mayReference or #draft.files > 0 then '첨부와 파일 참조를 먼저 확인하세요.'
        else '지금 전달은 OMP 설정을 따라요. 다음 지시는 작업 후에 처리해요.'
    ctx.label(commands, 'hint', 'grow live-explain', hint)
    ctx.button(commands, 'after', 'flat live-after', modes.after, nil, function(ui)
        ctx.submit(ui, chat, draft, 'after')
    end, disabled)
    ctx.button(commands, 'steer', 'primary live-steer', modes.steer, nil, function(ui)
        ctx.submit(ui, chat, draft, 'steer')
    end, disabled)
end

return {history = history, phase = phase, status = status, reservation = reservation, actions = actions}
