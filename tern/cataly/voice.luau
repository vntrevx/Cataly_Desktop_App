-- Window-side voice sheet. Dictation belongs to one draft. A Live call
-- belongs to the original OMP pane, even if Cataly's overlay goes away.
local chat = require('./chat')
local scope = require('./scope')
local queue = require('./queue')
local dictation = require('./dictation')
local sheet, call, timer, changed
local serial = 0
local UNKNOWN = 'Live 상태를 확인할 수 없어요. 마이크와 요금이 계속될 수 있어요. 원본 OMP에서 확인해 주세요.'
local CHANGED = '대화나 작업 폴더가 바뀌었어요. 초안은 그대로예요.'
local TIMEOUT = 8000
local KNOWN = {listening = true, working = true, connecting = true, speaking = true, muted = true}

local function cancelTimer()
    if timer then timer:cancel(); timer = nil end
end

local function release()
    cancelTimer()
    if sheet and sheet.capture then
        sheet.capture:close()
        sheet.capture = nil
    end
end

local function hide()
    release()
    sheet = nil
end

local function fail(message)
    release()
    local v = sheet.view
    v.phase, v.notice, v.level, v.text = if call then 'unknown' else 'failed', message, 0, nil
end

local function valid(cx)
    return cx and scope.session(cx) == sheet.session and chat.owns(sheet.view.token)
end

local function captureValid(cx)
    return valid(cx) and chat.canCapture(cx, sheet.session)
end

local function text(p)
    if type(p.text) == 'string' then return p.text end
    local spans = p.spans or p.label
    if type(spans) == 'table' and type(spans[1]) == 'table' then return spans[1].t end
end

-- Read only the visible Live card in the dock. In Tern the original editor
-- stays mounted under the card, so the editor alone is not evidence of exit.
local function scan(n, p, region, snap)
    if (n.more or 0) > 0 then snap.incomplete = true end
    local role = p.role
    if role == 'omp.dock.dialog' then snap.dialog = true end
    if n.k == 'editor' and p.sendable == true then snap.editor = true end
    if n.k == 'card' and role == 'omp.app.live' then
        if snap.card then snap.incomplete = true end
        snap.card = n.id
        return 'call'
    elseif region then
        if role == 'omp.app.live.wave' and type(p.value) == 'number' then
            snap.level = math.ceil(math.clamp(p.value * 4, 0, 4))
        elseif role == 'omp.app.live.transcript' then snap.text = text(p)
        elseif role == 'omp.app.qbtn' and type(p.actions) == 'table' and p.actions.click == 'model' then
            snap.model = text(p)
            return 'model'
        elseif region == 'model' and n.k == 'text' and not snap.model then snap.model = text(p)
        elseif role == 'omp.app.live.phase' then return 'phase'
        elseif region == 'phase' and n.k == 'text' and role ~= 'omp.app.live.dot' then snap.status = text(p)
        elseif n.k == 'spinner' and text(p) == 'working' then snap.status = 'working'
        elseif role == 'omp.btn' and type(p.actions) == 'table' and not p.disabled then
            local action = p.actions.click
            if action == 'mute' or action == 'end' then
                if snap[action] then snap.incomplete = true end
                snap[action] = n.id
            end
        end
    end
end

local function readCall(cx)
    local ok, root = pcall(chat.liveDock, cx, call)
    if not ok or not root then return end
    local snap = {level = 0}
    queue.walk(root, scan, nil, snap)
    if snap.incomplete then return end
    if not snap.card then return if snap.editor and not snap.dialog then snap else nil end
    if not snap['end'] or (call.card and snap.card ~= call.card) then return end
    return snap
end

local function arm(ms, callback)
    cancelTimer()
    local handle
    handle = tern.timer(ms, function(cx)
        if timer ~= handle then return end
        timer = nil
        callback(cx)
    end)
    timer = handle
end

-- Dictation and Live are mutually exclusive. Only the current sheet's
-- timer can fire, even when a cancelled callback was already queued.
local function captureChanged(err)
    if err then fail(err)
    elseif sheet.view.phase == 'review' then cancelTimer() end
    changed(sheet.view)
end

local function captureExpired()
    captureChanged('받아쓰기 제한 시간이 지나 마이크 연결을 닫았어요.')
end

local function captureDeadline(ms)
    arm(ms, captureExpired)
end

-- A successful event write proves neither execution nor connection. Poll
-- only the bound dock while the sheet is visible. Never replay a toggle.
local function sample(cx, action)
    local v = sheet.view
    local before, status, level, transcript, canMute, model = v.phase, v.status, v.level, v.text, v.canMute, v.model
    -- liveDock checks the current local session, pane and surface together.
    local s = if cx and sheet.session == call.session and chat.owns(v.token) then readCall(cx) else nil
    local now = tern.now()
    -- Check expiry even when the very first observed card is present. An
    -- unrelated call can appear between the launch deadline and this tick.
    if not s or (not call.card and now >= call.deadline and action ~= 'check') then
        fail(UNKNOWN)
    elseif not s.card then
        if call.card then
            chat.afterLive(cx, call)
            call = nil
            cancelTimer()
            v.phase, v.level, v.text, v.notice = 'finished', 0, nil, nil
        elseif now >= call.deadline then fail(UNKNOWN) end
    else
        call.card = s.card
        local known = KNOWN[s.status] == true
        local isMuted = s.status == 'muted'
        if known and call.muting ~= nil and call.muting == isMuted then call.muting = nil end
        -- Closing before the first card is a stop request for this sheet
        -- only. Once dispatched, ending stays latched across handoffs.
        if before == 'closing' and not call.ending then
            call.ending, call.deadline = true, now + TIMEOUT
            if not chat.dispatch(cx, call, {ev = 'action', id = s['end'], act = 'end'}) then fail(UNKNOWN) end
        elseif (action == 'mute' or action == 'unmute') and not call.ending and call.muting == nil
            and known and canMute and s.mute and s.mute == sheet.mute
            and isMuted == (status == 'muted') and isMuted == (action == 'unmute') then
            call.muting, call.deadline = not isMuted, now + TIMEOUT
            if not chat.dispatch(cx, call, {ev = 'action', id = s.mute, act = 'mute'}) then fail(UNKNOWN) end
        end
        if (call.ending or call.muting ~= nil) and now >= call.deadline then fail(UNKNOWN) end
        if v.phase ~= 'unknown' then
            sheet.mute = s.mute
            v.phase, v.status, v.level, v.text = if call.ending then 'closing' else 'live', s.status, s.level, s.text
            v.canMute = s.mute ~= nil and known and call.muting == nil
            v.model = s.model
        end
    end
    if call and v.phase ~= 'unknown' then arm(240, sample) end
    -- A gesture's caller publishes the complete sheet. Only timer samples
    -- need to send a separate meter update.
    if not action and (before ~= v.phase or status ~= v.status or level ~= v.level or transcript ~= v.text
        or canMute ~= v.canMute or model ~= v.model) then changed(v) end
end

local function boot(cx, gesture)
    local v = sheet.view
    if not gesture and not valid(cx) then fail(CHANGED)
    elseif tern.now() >= sheet.deadline then fail('OMP 입력창이 준비되지 않아 Live를 시작하지 않았어요.')
    else
        local info, err, waiting = chat.openBase(cx, sheet)
        if waiting then
            sheet.setup = chat.setup(cx)
            if not sheet.setup then arm(180, boot); return end
            -- A wizard ends this start gesture. Finishing setup can never
            -- turn a newly sendable editor into a delayed /live toggle.
            cancelTimer()
            v.phase = 'setup'
        elseif not info then fail(err)
        else
            -- Keep the binding even on an ambiguous dispatch. /live is a
            -- toggle, not a safe way to stop or probe the call.
            call = {session = sheet.session, pane = info.pane, surface = info.surface, deadline = tern.now() + TIMEOUT}
            v.phase = 'opening'
            if chat.dispatch(cx, call, {ev = 'send', id = info.editor, text = '/live'}) then arm(100, sample)
            else fail(UNKNOWN) end
        end
    end
    if not gesture then changed(v, cx) end
end

local function dismiss(cx)
    if not sheet then return end
    local phase = sheet.view.phase
    if call and phase ~= 'unknown' then
        sheet.view.phase = 'closing'
        sample(cx, 'end')
    else hide() end
end

local function handle(cx, board, ev)
    local c = board.chat
    if ev.ev == 'voice-open' and not sheet then
        if not c or not c.visible or not c.draftKey or not c.root or not chat.owns(ev.key)
            or not board.localHost or board.reviewing or board.paused or board.picker or board.choosing
            or not (c.canSend or c.canDirect or call) then return true end
        serial += 1
        chat.notice(nil)
        local v = {id = 'voice-' .. serial, phase = 'choose', level = 0, root = c.root, token = c.token, key = c.draftKey}
        v.dictationOnly = not c.canSend and not call
        sheet = {session = board.session, view = v}
        if call then
            v.phase = 'opening'
            sample(cx, 'open')
        end
        return true
    end
    if ev.ev ~= 'voice' then return false end
    if not sheet or ev.key ~= sheet.view.id then return true end
    local v, action = sheet.view, ev.value
    if action == 'back' or (action == 'end' and v.phase == 'live') then dismiss(cx)
    elseif action == 'handoff' and (call or sheet.setup) then hide()
    elseif v.phase == 'unknown' then
        if action == 'check' then
            v.phase, v.notice = 'opening', nil
            sample(cx, 'check')
        elseif action == 'verified' then
            -- Only the user can resolve a dropped launch or an inaccessible
            -- original. A still-visible call is never released this way.
            local s = readCall(cx)
            if s and s.card then v.notice = '원본 OMP에 Live가 아직 열려 있어요.'
            else call = nil; hide() end
        end
    elseif action == 'stop' and v.phase == 'recording' then
        local err = sheet.capture:stop()
        if err then fail(err) end
    elseif v.phase == 'live' and (action == 'mute' or action == 'unmute') then sample(cx, action)
    elseif v.phase == 'choose' and not call and not board.paused and valid(cx) then
        if action == 'dictate' then
            local ok, why = chat.canCapture(cx, sheet.session)
            if not ok then fail(why)
            else
                sheet.capture, why = dictation.start(v, captureValid, captureChanged, captureDeadline)
                if not sheet.capture then fail(why) end
            end
        elseif action == 'live' and not v.dictationOnly then
            v.phase, v.mode, sheet.deadline = 'preparing', 'live', tern.now() + 30000
            boot(cx, true)
        end
    end
    return true
end

local function check(cx, paused)
    if not sheet then return end
    if paused then
        fail(if call then UNKNOWN else '업데이트가 중단되어 음성 입력을 취소했어요.')
    elseif sheet.capture and not captureValid(cx) then
        captureChanged(CHANGED)
    end
end

return {
    bind = function(fn) changed = fn end,
    model = function() return sheet and sheet.view end,
    pending = function() return call ~= nil end,
    observedCall = function()
        if sheet and call and call.card and (sheet.view.phase == 'live' or sheet.view.phase == 'closing') then return call end
    end,
    origin = function(board)
        local target = call or (sheet and sheet.setup)
        return target and target.surface and chat.originKey(board, target)
    end,
    handle = handle, hide = hide, dismiss = dismiss, check = check,
}
