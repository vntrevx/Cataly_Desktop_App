-- Window only. One confirmed session-model choice, not a queue of OMP work.
-- While waiting there is no sheet, lock, timer, or retained catalog. The
-- picker session lends us its bounded reads and sole writer again at idle.
local chat = require("./chat")
local EMPTY = {}
local R
local UNSAFE = "현재 대화의 모델과 추론 강도를 구분할 수 없어요. 원본에서 확인해 주세요."
local STOPPED = "예약 중단 · 원본에서 확인해 주세요"
local UNKNOWN = "적용 미확인 · 다시 시도하지 말고 원본에서 확인해 주세요"

-- The chip reports a name, not a provider ID. Require a reversible match
-- across the whole catalog, including rows hidden by the local search.
local function unique(s, id)
    if type(id) ~= "string" or #id > 128 or not id:match("^[%w_.-]+/[^%s%c]+$") then return end
    local row
    for _, item in ipairs(s.rows) do
        if item.id == id then
            if row then return end
            row = item
        end
    end
    if not row or row.disabled or type(row.label) ~= "string" or row.label == "" or row.label:find("%c") then return end
    for _, item in ipairs(s.node.p.items) do
        if item ~= row and (item.id == id or item.label == row.label) then return end
    end
    return row
end

-- Stock status.model opens the composer-anchored, all-provider list. A
-- quick role, task/agent picker, external filter or partial read is not it.
local function inspect(s, sheet)
    local p = s.node.p
    if s.mode ~= "inline" or p.noun ~= "models" or p.anchor ~= "composer" or s.node.more
        or p.strip or p.confirm or p.tab or p.error or s.subtitle ~= "" or p.state == "error"
        or (p.scope and p.scope ~= "all") or (p.query and p.query ~= "")
        or (p.placeholder and p.placeholder ~= "Search, @ for roles…") then return false end
    for i, a in ipairs(p.actions or EMPTY) do
        if i ~= 1 or a.id ~= "task" or a.on ~= false then return false end
    end
    if s.busy or #s.rows == 0 then return true end
    if not s.selected or not p.current or #p.current ~= 1 or type(p.current[1]) ~= "string" or p.current[1] == ""
        or (sheet.current and sheet.current ~= p.current[1]) or (p.total and p.total > #s.rows) then return false end
    local level = p.level
    if level and level.detail and level.detail ~= p.selected then return false end
    local plan = { current = p.current[1] }
    if level and not level.disabled then
        local steps = {}
        for _, step in ipairs(level.steps) do
            if type(step.id) ~= "string" or step.id == "" or step.id:find("%c") or steps[step.id] then return false end
            steps[step.id] = step
        end
        if not steps[level.value] or steps[level.value].disabled then return false end
        plan.level, plan.steps = level.value, steps
    end
    if not unique(s, p.selected) or s.selectedLabel ~= s.selected.label
        or (p.selected ~= plan.current and s.selectedLabel == sheet.model) then plan.reason = UNSAFE end
    sheet.current, s.plan = plan.current, plan
    return true
end

-- Pending effort is *local*. Closing stock OMP's picker after moving its
-- slider on the current row can itself change the running session's effort.
local function choose(s, event)
    if event.ev == "select" then return unique(s, event.item) ~= nil end
    if event.ev == "action" and event.act == "level" then
        local step = s.plan.steps and s.plan.steps[event.value]
        if step and not step.disabled then s.plan.level = event.value; return true end
    end
    return false
end

local function status(text, issue)
    R.view = { token = R.token, label = text .. " · " .. R.description, cancel = R.stage == "waiting",
        active = R.stage ~= nil, issue = issue }
end

local function stop()
    if not R or not R.stage then return end
    -- OMP may keep a dispatched slider change even without activation.
    local unknown = R.stage == "setting" or R.stage == "verifying"
    R.stage = nil
    status(if unknown then UNKNOWN else STOPPED, true)
end

local function begin(sheet, description)
    local s = sheet.snap
    R = {
        auto = true, opened = true, kind = "switch", stage = "closing", token = sheet.token,
        session = sheet.session, pane = sheet.pane, base = sheet.base, draft = sheet.draft,
        chip = sheet.chip, model = sheet.model, effort = sheet.effort, current = sheet.current,
        picker = s.node.id, item = s.selected.id, name = s.selectedLabel, description = description,
        price = s.price, level = s.plan.level, initial = s.node.p.level and s.node.p.level.value,
    }
    status("예약 확인 중")
    return R
end

local function ready(info)
    if not info or info.pane ~= R.pane or info.surface ~= R.base or info.switch ~= R.chip
        or info.model ~= R.model or info.effort ~= R.effort then return stop() end
    if info.working then return end
    if info.working ~= false then return stop() end
    R.stage = "opening"
    status("예약 적용 중")
    return true
end

-- A new event is returned once, only after observing its prerequisite.
-- 'read' always means observe again, never replay even a selection event.
local function advance(cx, s, err)
    local stage = R.stage
    if err or not stage or (s and s.node.id ~= R.picker) then return stop() end
    local ok, _, working, model, effort, chip = chat.guard(cx, R.base, stage == "closing" or stage == "verifying")
    if not ok or chip ~= R.chip then return stop() end
    if stage == "verifying" then
        if s or model ~= R.name or (R.level and effort ~= R.level) then return "read" end
        R.stage = nil
        status("적용 확인")
        return
    end
    if model ~= R.model or effort ~= R.effort then return stop() end
    if stage == "closing" then
        if s then return "read" end
        R.stage = "waiting"
        status("모델 예약 · 작업 종료 대기")
        return
    end
    if working ~= false then return stop() end
    if not s or not s.plan then
        if stage == "opening" then return "read" end
        return stop()
    end
    if s.selected.id ~= R.item then
        local row = unique(s, R.item)
        if not row or row.label ~= R.name or s.selected.id ~= R.current then return stop() end
        if stage == "selecting" then return "read" end
        if stage ~= "opening" then return stop() end
        R.stage = "selecting"
        return { sf = R.base, id = R.picker, ev = "select", item = R.item }
    end
    if s.plan.reason or s.selectedLabel ~= R.name or s.price ~= R.price then return stop() end
    local level = s.node.p.level
    if stage ~= "setting" and (level and level.value) ~= R.initial then return stop() end
    if R.level then
        local step = s.plan.steps and s.plan.steps[R.level]
        if not step or step.disabled then return stop() end
        if s.plan.level ~= R.level then
            if s.plan.level ~= R.initial then return stop() end
            if stage == "setting" then return "read" end
            R.stage = "setting"
            return { sf = R.base, id = R.picker, ev = "action", act = "level", value = R.level }
        end
    elseif s.plan.level then return stop() end
    R.stage = "verifying"
    status("OMP 반영 확인 중")
    chat.expect(R.name, false)
    return { sf = R.base, id = R.picker, ev = "activate", item = R.item }
end

local function view(c)
    if not R then return end
    -- Chat's thread key binds session, pane, surface and folder. A project
    -- change can publish before the next poll, so invalidate here as well.
    if not c or c.pane ~= R.pane or c.draftKey ~= R.draft then stop(); return nil end
    if chat.pane() ~= R.pane then
        stop()
        if not R.view.issue then return nil end
    end
    return R.view
end

local function cancel(key)
    if R and R.stage == "waiting" and R.token == key then R = nil end
end

local function pending()
    return R ~= nil and R.stage ~= nil
end

local function waiting()
    return R and R.stage == "waiting" and R
end

local function clear()
    if not pending() then R = nil end
end

return {
    inspect = inspect, choose = choose, begin = begin, ready = ready, advance = advance, stop = stop,
    view = view, cancel = cancel, pending = pending, waiting = waiting, clear = clear, unsafe = UNSAFE,
}
