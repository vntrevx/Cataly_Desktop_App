-- The sheet gets text and quantized levels only. No device handles or pane
-- selectors cross into the restricted replica.
local el = tern.kit.el
local phases = {
    starting = '마이크 준비 중', recording = '듣고 있어요', transcribing = '글로 바꾸는 중',
    review = '받아쓴 내용 확인', failed = '음성 입력 중단', preparing = '대화 준비 중',
    opening = 'Live 시작 확인 중', closing = '종료 확인 중', finished = 'Live 화면이 닫혔어요',
    unknown = '원본 확인 필요', setup = 'OMP 초기 설정이 필요해요',
}
local statuses = {
    connecting = '연결 중', listening = '듣고 있어요', working = '작업 중',
    speaking = '말하고 있어요', muted = '마이크 꺼짐', error = '연결 오류',
}
local last, previous

local function render(app, v, ctx, add, original, hasOwner)
    local phase = v.phase
    local function send(ui, action) ui.send(v.id, 'voice', action) end
    local function back(ui) send(ui, 'back') end
    local layer = el(app, 'voice', 'div', {
        class = 'desk-layer', layer = {tier = 'modal', trap = 'modal'}, on = {dismiss = back},
    })
    local dialog = el(layer, 'sheet', 'section', {
        class = 'desk-dialog voice-sheet', role = 'dialog', ['aria-modal'] = 'true', ['aria-label'] = '음성',
    })
    local head = el(dialog, 'head', 'header', {class = 'desk-head'})
    local row = el(head, 'row', 'div', {class = 'desk-head-row'})
    ctx.icon(el(row, 'mark', 'span', {class = 'desk-emblem'}), 'mic')
    local live = phase == 'opening' or phase == 'live' or phase == 'closing'
    local title = if phase == 'choose' then '음성' elseif live or v.mode == 'live' or phase == 'finished'
        or phase == 'unknown' then 'Live 음성 대화' else '받아쓰기'
    ctx.label(row, 'title', 'desk-title', title)
    local close = ctx.button(row, 'close', 'icon desk-close', if live then '통화 종료 (Esc)' else '닫기 (Esc)',
        'x', back, phase == 'closing')
    local detail = if live and v.model then v.model .. '  ·  ' .. v.root else v.root
    el(head, 'path', 'p', {class = 'desk-description ellipsis', title = detail, text = detail})
    local body = el(dialog, 'body', 'div', {class = 'desk-body'})
    local function hint(key, message) ctx.label(body, key, 'desk-help', message) end
    if phase == 'choose' then
        local function option(key, name, detail)
            local group = el(body, key, 'section', {class = 'desk-group voice-option'})
            ctx.label(group, 'title', 'voice-option-title', name)
            ctx.label(group, 'detail', 'desk-help', detail)
            return el(group, 'actions', 'div', {class = 'desk-actions'})
        end
        local speech = option('dictate', '받아쓰기', 'OMP 설정에 따라 음성이 외부로 전송되거나 비용이 발생할 수 있어요. 확인한 내용만 초안 뒤에 추가하고 자동으로 보내지 않아요.')
        ctx.button(speech, 'start', 'flat desk-button voice-dictate', '받아쓰기 시작', nil,
            function(ui) send(ui, 'dictate') end)
        if v.dictationOnly then
            hint('busy', '작업 중에는 받아쓰기만 사용할 수 있어요. Live는 응답이 끝난 뒤 시작하세요.')
        else
            local call = option('live', 'Live 음성 대화', '현재 대화의 최근 내용과 마이크 음성을 OMP의 음성 제공자와 공유할 수 있어요. 대화가 OMP에 기록되고 작업이 실행되거나 비용이 발생할 수 있어요. 초안과 첨부는 보내지 않아요.')
            ctx.button(call, 'start', 'flat desk-button voice-live', 'Live 시작', nil, function(ui) send(ui, 'live') end)
        end
        if last ~= v.id then
            last, previous = v.id, phase
            return close.key
        end
        return
    end
    if live or phase == 'recording' or phase == 'starting' or phase == 'transcribing' then
        local orbit = el(body, 'orbit', 'div', {class = 'voice-orbit', ['aria-hidden'] = 'true'})
        local quiet = phase == 'live' and v.muted
        local orb = el(orbit, 'orb', 'div', {class = 'voice-orb ' .. (if quiet then 'muted' else 'level-' .. v.level)})
        ctx.ring(orb)
    end
    local status = if phase == 'live' then statuses[v.status] or 'Live 상태 확인 중'
        elseif phase == 'setup' and not hasOwner then 'OMP 설정 화면이 바뀌었어요'
        else phases[phase]
    el(body, 'status', 'div', {class = 'voice-status', role = 'status', text = status})
    if v.text and v.text ~= '' then
        el(body, 'text', 'pre', {class = 'preview-text voice-text', tabindex = '0', text = v.text})
    end
    if v.notice then ctx.label(body, 'notice', 'desk-callout desk-error', v.notice) end
    if phase == 'setup' then
        hint('setup', if hasOwner then '원본에서 설정을 마친 뒤 Cataly로 돌아와 Live 시작을 다시 눌러 주세요. 설정을 완료해도 통화는 자동으로 시작되지 않아요.'
            else '통화를 시작하지 않았어요. 닫은 뒤 대화를 다시 확인해 주세요.')
    elseif phase == 'review' then hint('review', '기존 초안 뒤에 추가해요. 작성창에서 고친 뒤 직접 보내세요.')
    elseif live then hint('live', 'Esc로 통화 종료를 요청해요. 창을 숨기는 것만으로는 통화가 끝나지 않아요.')
    elseif phase == 'starting' then hint('start', '첫 실행은 모델 다운로드로 시간이 걸릴 수 있어요. ‘듣고 있어요’가 표시되면 말해 주세요.')
    elseif phase == 'recording' then hint('mic', '말을 마치면 아래 버튼을 눌러 내용을 확인하세요.')
    elseif phase == 'finished' then hint('end', '대화 기록과 연결 오류는 원본 OMP에서 확인할 수 있어요.') end
    local footer = el(dialog, 'actions', 'footer', {class = 'desk-actions desk-footer'})
    local function action(key, name, style, disabled)
        ctx.button(footer, key, style .. ' desk-button voice-' .. key, name, nil,
            function(ui) send(ui, key) end, disabled)
    end
    if phase == 'live' or phase == 'unknown' then
        ctx.button(footer, 'original', 'flat desk-button voice-original', '원본에서 확인', 'terminal', original)
    end
    if phase == 'live' then
        action(if v.muted then 'unmute' else 'mute', if v.muted then '마이크 켜기' else '음소거', 'flat', not v.canMute)
        action('end', '통화 종료', 'flat desk-danger')
    elseif phase == 'unknown' then
        action('check', '상태 확인', 'flat')
        action('verified', '원본에서 종료 확인함', 'flat desk-danger')
    elseif phase == 'opening' or phase == 'closing' then
        action('back', '통화 종료 요청', 'flat desk-danger', phase == 'closing')
    else
        local done = phase == 'failed' or phase == 'finished' or phase == 'setup'
        action('back', if done then '닫기' else '취소', 'flat')
        if phase == 'setup' and hasOwner then
            local button = el(footer, 'setup', 'button', {class = 'primary desk-button voice-setup',
                keys = {enter = 'stay', ['shift+enter'] = 'stay'}, ['aria-keyshortcuts'] = 'Space',
                title = 'Space 키로 OMP 설정 열기', on = {click = original, shortcut = function() end}})
            ctx.icon(button, 'terminal')
            ctx.label(button, 'label', 'btn-label', 'OMP 설정 열기')
        elseif phase == 'recording' then action('stop', '받아쓰기 마치기', 'primary')
        elseif phase == 'review' then
            ctx.button(footer, 'add', 'primary desk-button voice-add', '초안에 추가', nil, add)
        end
    end
    local focus = last ~= v.id or previous ~= phase
    last, previous = v.id, phase
    if focus and phase ~= 'closing' then return close.key end
end

return {render = render}
