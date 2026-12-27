-- One OMP RPC stream per gesture. No prompt, resume, audio transport
-- or original editor. Only a matching terminal frame can produce a draft.
local chat = require('./chat')
local scope = require('./scope')
local Client = {}
Client.__index = Client
local FAILED = '받아쓰기를 완료하지 못했어요. OMP의 받아쓰기 모델과 마이크 권한을 확인해 주세요.'
local DISCONNECTED = 'OMP 받아쓰기 연결이 끊겼어요. 초안은 바꾸지 않았어요.'
local CHANGED = '대화나 작업 폴더가 바뀌어 받아쓰기를 취소했어요.'
local RPC_TIMEOUT = 600000 -- OMP allows a cold speech model to load for up to ten minutes.

-- Tern puts its managed binary before PATH for panes, not plugin children.
local function executable()
    local profile = tern.getenv('TERN_CONFIG_DIR')
    if chat.command == 'omp' and profile and profile:sub(1, 1) == '/' then
        local managed = profile .. '/omp/bin/omp'
        if tern.fs.exists(managed) then return managed end
    end
    return chat.command
end

function Client:close(ended)
    local child = self.child
    self.child = nil
    if not child then return end
    -- EOF disposes capture without asking for a final cloud transcription.
    -- A suspended or wedged client must not keep its microphone on discard.
    pcall(child.close_stdin, child)
    if not ended then pcall(child.kill, child, 'kill') end
end

-- Never forward provider diagnostics, paths or process output to the UI.
local function problem(reason, fallback)
    local message = if type(reason) == 'string' then reason:lower() else ''
    if message:find('speech-to-text is disabled', 1, true) then
        return 'OMP에서 받아쓰기가 꺼져 있어요. OMP 설정에서 stt.enabled를 켠 뒤 다시 시도해 주세요.'
    elseif message:find('no default model selected', 1, true) then
        return 'OMP의 기본 대화 모델이 없어요. 원본 OMP에서 /model로 모델을 선택한 뒤 다시 시도해 주세요.'
    elseif message:find('offline mode', 1, true) then
        return 'OMP의 오프라인 모드에서 이 받아쓰기 모델을 사용할 수 없어요. OMP의 모델 설정을 확인해 주세요.'
    elseif message:find('download', 1, true) then
        return '음성 모델을 내려받지 못했어요. 네트워크 연결과 남은 저장 공간을 확인해 주세요.'
    elseif message:find('microphone', 1, true) or message:find('audio capture', 1, true) then
        return '마이크를 열지 못했어요. 시스템의 입력 장치와 마이크 권한을 확인해 주세요.'
    end
    return fallback
end

function Client:request(frame)
    self.deadline(RPC_TIMEOUT)
    if not pcall(self.child.write, self.child, tern.json.encode(frame) .. '\n') then return DISCONNECTED end
end

function Client:stop()
    if not self.child or self.view.phase ~= 'recording' then return end
    self.view.phase, self.view.level = 'transcribing', 0
    return self:request({type = 'dictation_stop', id = 'stop'})
end

function Client:receive(line, cx)
    if not self.child then return end
    if #line > 1024 * 1024 then return self.changed(DISCONNECTED) end
    local ok, m = pcall(tern.json.decode, line)
    if not ok or type(m) ~= 'table' then return self.changed(DISCONNECTED) end
    local v = self.view
    if not self.started then
        if m.type ~= 'ready' then return end
        if not self.valid(cx) then return self.changed(CHANGED) end
        if m.protocolVersion ~= 1 then return self.changed(DISCONNECTED) end
        self.started = true
        local err = self:request({type = 'dictation_start', id = 'start', captureId = v.id})
        if err then self.changed(err) end
        return
    end
    if m.type == 'response' then
        if m.success == false and (m.id == 'start' or m.id == 'stop') then self.changed(problem(m.error, FAILED)) end
        return -- stop.data.text duplicates dictation_end and can arrive on either side of it.
    end
    if m.captureId ~= v.id then return end
    if m.type == 'dictation_end' then
        self:close(true)
        if type(m.error) == 'string' or type(m.text) ~= 'string' then return self.changed(problem(m.error, FAILED)) end
        if not m.text:find('%S') then return self.changed('인식된 말이 없어요. 초안은 바꾸지 않았어요.') end
        if #m.text > 65536 then return self.changed('받아쓰기 결과가 너무 길어요. 짧게 나눠 말해 주세요.') end
        if not self.valid(cx) then return self.changed(CHANGED) end
        v.phase, v.text, v.level = 'review', m.text, 0
    elseif m.type == 'dictation_state' and m.state == 'recording' and v.phase == 'starting' then
        v.phase = 'recording'
        self.deadline(RPC_TIMEOUT)
    elseif m.type == 'dictation_state' and m.state == 'transcribing' and v.phase ~= 'transcribing' then
        v.phase, v.level = 'transcribing', 0
        self.deadline(RPC_TIMEOUT)
    elseif m.type == 'dictation_transcript' and type(m.text) == 'string' then
        local preview = scope.prefix(m.text, 4096)
        if preview == v.text then return end
        v.text = preview
    elseif m.type == 'dictation_levels' and v.phase == 'recording' and type(m.level) == 'number' then
        local level = math.ceil(math.clamp(m.level * 8, 0, 4))
        if level == v.level then return end
        v.level = level
    else return end
    self.changed()
end

local function start(view, valid, changed, deadline)
    local self = setmetatable({view = view, valid = valid, changed = changed, deadline = deadline}, Client)
    view.phase = 'starting'
    local argv = {
        executable(), '--mode', 'rpc', '--no-session', '--no-tools', '--no-context-files',
        '--no-skills', '--no-rules', '--no-prewalk', '--no-title',
    }
    local ok, child = pcall(tern.process.spawn, argv, {
        cwd = view.root,
        stdout = function(line, cx) self:receive(line, cx) end,
        exit = function(result)
            if self.child then changed(problem(result.stderr, DISCONNECTED)) end
        end,
    })
    if not ok then return nil, 'OMP를 시작할 수 없어요. 설치와 실행 경로를 확인해 주세요.' end
    self.child = child
    deadline(30000)
    return self
end

return {start = start}
