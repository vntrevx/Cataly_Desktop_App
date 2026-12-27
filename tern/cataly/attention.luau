-- Agent events own only the live input count while a file review freezes the
-- board. All other reasons come from the current board, never a second read.
local scope = require('./scope')
local states, session, waiting = {}, nil, 0

local function reset()
    table.clear(states)
    session, waiting = nil, 0
end

local function observeBlocks(board, blocks)
    reset()
    if not board.localHost or not blocks then return end
    session = board.session
    for pane, info in blocks do
        states[pane] = info.state
        if info.state == 'waiting_input' then waiting += 1 end
    end
    -- The node limit may omit agent panes; a live wait still counts, but
    -- without a node there is no address at which to open a result.
    local hidden = waiting
    for _, n in board.nodes do
        if n.kind ~= 'agent' then continue end
        if states[n.pane] == 'waiting_input' then hidden -= 1 end
        local block = blocks[n.pane]
        if block and type(block.delivery_error) == 'string' and block.delivery_error ~= '' then
            n.delivery = 'unconfirmed'
        end
    end
    if hidden > 0 then board.attentionHidden = hidden end
end

local function observe(name, ev, cx)
    if not session or type(ev) ~= 'table' or type(ev.pane) ~= 'number' then return false end
    local pane = ev.pane
    local before = states[pane]
    if name == 'pane_closed' then
        states[pane] = nil
    else
        if before == false then return false end
        if before == nil then
            local ok, member = pcall(scope.member, cx, session, pane, true)
            if not ok then return false end
            if not member then states[pane] = false; return false end
        end
        states[pane] = ev.new
    end
    local now = states[pane] == 'waiting_input'
    if (before == 'waiting_input') == now then return false end
    waiting += if now then 1 else -1
    return true
end

local recoveryLabels = {
    missing = '원본 없음', replaced = '원본 변경', unreadable = '읽기 오류',
}

-- One issue per node. A receipt is never an approval and a tool failure is
-- not necessarily a failed check. Do not infer intent from prompt or reply.
local function describe(n, chat)
    local fresh = n.source and not (n.cached or n.unread or n.stale)
    if n.kind == 'task' and not fresh then return nil, nil end
    if n.delivery == 'queued' then return '전달 확인 중', '원본 대화에 메시지가 도착했는지 확인하고 있어요.' end
    if n.delivery then return '전달 미확인', '메시지가 도착했을 수 있어요. 다시 보내지 마세요.' end
    if n.state == 'failed' then return '작업 오류', '작업 중 오류가 발생했어요. 마지막 기록을 확인하세요.' end
    if n.kind == 'agent' and n.state == 'exited' then
        return '대화 종료', '에이전트가 종료됐어요. 작업 완료 여부는 원본 기록에서 확인하세요.'
    end
    if fresh and n.dialog == 'approval' then return '승인 대기', '원본에서 사용자 승인을 기다리고 있어요.' end
    if fresh and n.dialog == 'question' then return '질문 대기', '원본에서 질문에 대한 답을 기다리고 있어요.' end
    local observed = fresh and n.turn and n.proof and not n.gap
    if observed then
        for _, event in n.events do
            if event.state == 'approval' then return '승인 대기', '원본에서 도구 승인을 기다리고 있어요.' end
        end
    end
    if n.state == 'waiting' then return '확인 필요', '원본에서 사용자 입력을 기다리고 있어요.' end
    if chat and chat.origin == n.key and chat.recoveryKind then
        return recoveryLabels[chat.recoveryKind], chat.recovery
    end
    if n.unread then return nil, '작업 상세를 읽는 중이에요.' end
    if n.state == 'unknown' then return nil, '작업 상태를 확인할 수 없어요.' end
    if not n.source then return nil, '원본 화면을 읽지 못했어요.' end
    if fresh and n.proof and n.proof.status == 'failed' then
        return '검사 실패', '실패한 검사가 있어요. 작업 결과에서 확인하세요.'
    end
    if observed then
        local last = n.events[#n.events]
        local outcome = last and last.state
        if outcome == 'denied' then return '승인 거절', '도구 요청이 거절됐어요. 원본에서 확인하세요.' end
        if outcome == 'reported' then return '거절 보고', '도구 기록에 거절 메시지가 있어요. 원본에서 확인하세요.' end
    end
    if n.deliveryPending then return nil, 'OMP 대기열에서 다음 지시를 기다리고 있어요.' end
    if n.state == 'pending' then return nil, '작업 시작을 기다리고 있어요.' end
    if n.state == 'working' then
        if not fresh or n.gap then return nil, '작업 중이지만 최신 진행 내역은 확인하지 못했어요.' end
        if n.proof and n.proof.status == 'running' then return nil, '검사 결과를 기다리고 있어요.' end
        local last = n.events[#n.events]
        if last and last.state == 'working' then return nil, '도구 실행 결과를 기다리고 있어요.' end
        return nil, '에이전트의 응답을 기다리고 있어요.'
    end
    return nil, nil
end

local function project(board)
    if not session or board.session ~= session or not board.localHost then
        board.attentionCount, board.attentionPartial = nil, true
        return
    end
    if board.reviewing or board.paused then
        board.attentionCount, board.attentionPartial = waiting, true
        return
    end
    local chat = board.chat
    -- A lost chat has no node. Never map it to a replacement by pane id.
    board.attentionRecovery = if chat and not chat.origin then recoveryLabels[chat.recoveryKind] else nil
    local count = board.attentionHidden or 0
    if board.attentionRecovery then count += 1 end
    local partial = board.truncated or board.attentionHidden ~= nil or (chat and chat.recoveryKind ~= nil)
    for _, n in board.nodes do
        if n.kind == 'terminal' then continue end
        n.attention, n.waitReason = describe(n, chat)
        if n.attention then count += 1 end
        if n.state == 'unknown' or n.cached or n.stale or n.unread or n.gap or not n.source then partial = true end
    end
    board.attentionCount = count
    board.attentionPartial = partial or nil
end

return {reset = reset, observeBlocks = observeBlocks, observe = observe, project = project}
