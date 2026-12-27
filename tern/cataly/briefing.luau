-- One window, one reviewed snapshot, one explicitly requested utterance.
local publish, current, job
local serial = 0
local NAMED = 4
local labels = {
    {'waiting', '입력 대기'}, {'failed', '오류'}, {'working', '진행 중'}, {'pending', '시작 대기'},
    {'result', '결과'}, {'done', '완료'}, {'idle', '유휴'}, {'exited', '종료'}, {'partial', '일부만 확인'},
}

-- Full paths distinguish projects only in this VM. Never read out control
-- sequences (including embedded speech commands), prompts or tool output.
local function shortName(path, index)
    local name = path:match('([^/]+)/?$')
    if not name or not utf8.len(name) or name:find('[%c%[%]<>\\]') or name:find('\194[\128-\159]')
        or name:find('\226\128[\139-\143\170-\174]') or name:find('\226\129[\166-\169]') then
        return '프로젝트 ' .. index
    end
    name = name:match('^%s*(.-)%s*$')
    if name == '' then return '프로젝트 ' .. index end
    local cut = utf8.offset(name, 19)
    return if cut then name:sub(1, cut - 1) else name
end

local function count(group, n, unresolved)
    local uncertain = n.stale or n.cached or n.unread or n.gap or n.state == 'unknown'
    local partial = uncertain or unresolved or n.partial
    if partial then group.partial = (group.partial or 0) + 1 end
    -- Only the root's agent state comes from the fresh pane list even when
    -- transcript details are missing. Never count cached task results.
    if n.stale or (uncertain and n.kind ~= 'agent') then return end
    local state = if n.dialog and not uncertain then 'waiting' else n.state
    local failed = state == 'failed' or (not uncertain and n.proof and n.proof.status == 'failed')
    if failed then group.failed = (group.failed or 0) + 1 end
    if state == 'working' or state == 'waiting' or state == 'pending' then
        group[state] = (group[state] or 0) + 1
    elseif not partial and n.reply and n.reply ~= '' then
        group.result = (group.result or 0) + 1
    elseif not partial and not failed then
        group[state] = (group[state] or 0) + 1
    end
end

local function summary(board, roots, scopeOnly)
    local paths, total, missing = {}, 0, 0
    local groups, unresolved
    if not scopeOnly then groups, unresolved = {}, {} end
    for _, n in board.nodes do
        local path = roots[n.pane]
        if not path or path == '' then missing += 1; continue end
        local index = paths[path]
        if not index then
            total += 1
            -- Only the spoken counts share an overflow group, never identity.
            index = math.min(total, NAMED + 1)
            paths[path] = index
        end
        if scopeOnly then continue end
        local group = groups[index]
        if not group then
            group = if index <= NAMED then {name = shortName(path, index)} else {}
            groups[index] = group
        end
        if n.delivery then unresolved[n.pane] = true end
        count(group, n, unresolved[n.pane])
    end
    if total == 0 then return nil end
    local fresh = {paths = paths, total = total, session = board.session, root = board.root}
    if scopeOnly then return fresh end
    local parts, names = {'프로젝트 ' .. total .. '개'}, {}
    for _, group in groups do
        local name = group.name or ('나머지 ' .. (total - NAMED) .. '개 프로젝트')
        names[name] = (names[name] or 0) + 1
        if names[name] > 1 then name ..= ' ' .. names[name] end
        local line = {name}
        for _, label in labels do
            local amount = group[label[1]]
            if amount then line[#line + 1] = label[2] .. ' ' .. amount .. '건' end
        end
        parts[#parts + 1] = table.concat(line, ', ')
    end
    if missing > 0 then parts[#parts + 1] = '폴더 미확인 ' .. missing .. '건' end
    if board.truncated or board.attentionPartial then parts[#parts + 1] = '확인한 범위만 포함했어요' end
    fresh.text = table.concat(parts, '. ') .. '.'
    return fresh
end

-- spd-say -w can leave the server speaking after its client dies; -C cancels
-- other applications too. Keep the OS binding's connection open until END
-- or stdin EOF. Only this connection can be cancelled. No shell or user code.
local SPEECHD = [[
import os, select, signal, sys
from contextlib import closing
from speechd import client

signal.alarm(95)
text = sys.stdin.buffer.readline().decode('utf-8').rstrip('\n')
runtime = os.environ['XDG_RUNTIME_DIR']
if not os.path.isabs(runtime) or ':' in runtime or not text:
    sys.exit(1)
address = client.CommunicationMethod.UNIX_SOCKET + ':' + os.path.join(runtime, client.SSIPClient.DEFAULT_SOCKET_PATH)
with closing(client.SSIPClient('cataly', address=address)) as speaker:
    speaker.set_language('ko')
    speaker.set_output_module('espeak-ng')
    if speaker.get_output_module() != 'espeak-ng':
        sys.exit(1)
    speaker.set_priority(client.Priority.TEXT)
    if select.select([0], [], [], 0)[0]:
        sys.exit(0)
    read, write = os.pipe()
    events = client.CallbackType
    def finished(event: str, **details: str) -> None:
        os.write(write, b'E' if event == events.END else b'C')
    speaker.speak(text, finished, (events.END, events.CANCEL))
    ready = select.select([0, read], [], [], 90)[0]
    if read in ready:
        sys.exit(0 if os.read(read, 1) == b'E' else 1)
    speaker.cancel(client.Scope.SELF)
    sys.exit(0 if ready else 1)
]]

local function command()
    if tern.runtime.os == 'macos' then return {'/usr/bin/say', '-v', 'Yuna', '-f', '-'} end
    if tern.runtime.os == 'linux' then
        local espeak = '/usr/bin/espeak-ng'
        if tern.fs.exists(espeak) then return {espeak, '-v', 'ko', '--stdin'} end
        return {'/usr/bin/python3', '-I', '-c', SPEECHD}, true
    end
    return nil
end

local FAILED = if tern.runtime.os == 'macos' then '읽지 못했어요. 한국어 음성 Yuna와 소리 출력을 확인하세요.'
    else '읽지 못했어요. 한국어 eSpeak NG 또는 Speech Dispatcher와 Python 음성 모듈을 확인하세요.'
local function setPhase(phase, issue)
    if phase ~= 'speaking' and phase ~= 'stopping' then serial += 1 end
    current.view = {text = current.text, token = 'brief-' .. serial, phase = phase, issue = issue,
        speaking = phase == 'speaking' or phase == 'stopping'}
end

local function stop()
    local child = job.child
    if job.dispatcher then pcall(child.close_stdin, child) else child:kill('kill') end
end

local function hide()
    if job then
        job.deadline:cancel()
        if not job.stopping then stop() end
    end
    current, job = nil, nil
end

local function sameScope(nextSummary)
    if not current or current.session ~= nextSummary.session or current.root ~= nextSummary.root
        or current.total ~= nextSummary.total then return false end
    for path in nextSummary.paths do
        if not current.paths[path] then return false end
    end
    return true
end

local function project(board, roots)
    -- The composer never displays the home summary. Leaving chat publishes
    -- again; a running or stopping job still needs every scope check.
    local fresh = board.localHost and not board.error and not board.reviewing and not board.paused
        and not board.picker and not board.voice and (job or not (board.chat and board.chat.visible))
        and summary(board, roots, job ~= nil)
    if not fresh then hide(); board.brief = nil; return end
    if not sameScope(fresh) then
        hide()
        if not fresh.text then fresh = summary(board, roots) end
    end
    -- Keep the exact preview being read while live counts elsewhere change.
    if not current or (not job and current.text ~= fresh.text) then
        current = fresh
        setPhase('idle')
    end
    board.brief = current.view
end

local function requestStop(run)
    run.deadline:cancel()
    run.stopping = true
    setPhase('stopping')
    stop()
    -- EOF asks the dispatcher to cancel. A stuck connection is not proof
    -- that playback stopped; release the child and report the uncertainty.
    run.deadline = tern.timer(3000, function()
        if job ~= run then return end
        run.child:kill('kill')
        job = nil
        setPhase('error', '읽기가 중지됐는지 확인하지 못했어요. 소리 출력을 확인하세요.')
        publish()
    end)
end

local function start()
    local args, dispatcher = command()
    if not args then setPhase('error', '이 컴퓨터에서는 음성 읽기를 지원하지 않아요.'); return end
    local run = {dispatcher = dispatcher}
    local ok, child = pcall(tern.process.spawn, args, {
        cwd = '/', env = {PATH = '/usr/bin:/bin', SPEECHD_CMD = '/usr/bin/speech-dispatcher'},
        exit = function(result)
            if job ~= run then return end
            run.deadline:cancel()
            job = nil
            if run.timeout then setPhase('error', '읽기 시간이 초과됐어요. 소리 출력을 확인하세요.')
            elseif run.stopping and (not dispatcher or result.status == 0) then setPhase('idle')
            elseif result.status == 0 then setPhase('done')
            else setPhase('error', FAILED) end
            publish()
        end,
    })
    if not ok then setPhase('error', FAILED); return end
    if not pcall(child.write, child, current.text .. '\n')
        or (not dispatcher and not pcall(child.close_stdin, child)) then
        child:kill('kill')
        setPhase('error', FAILED)
        return
    end
    run.child, job = child, run
    setPhase('speaking')
    run.deadline = tern.timer(90000, function()
        if job ~= run then return end
        run.timeout = true
        requestStop(run)
        publish()
    end)
end

-- Start only after projecting a fresh board. A change to any project's
-- identity or to the reviewed summary requires another explicit gesture.
local function handle(board, ev)
    if not current or current.view.token ~= ev.key then
        if ev.ev == 'brief-start' then board.notice = '프로젝트 요약이 바뀌었어요. 새 요약을 확인해 주세요.' end
        return
    end
    if ev.ev == 'brief-stop' then
        if job and not job.stopping then requestStop(job) end
    elseif not job then
        start()
    end
    board.brief = current.view
end

return {bind = function(update) publish = update end, hide = hide, project = project, handle = handle}
