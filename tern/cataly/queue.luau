-- Read the actual OMP dock. A pill is an observation, not a local job or a
-- handle for cancelling one: queue.edit always acts on OMP's last entry.

local DOCK = { root = "dock", nodes = 240, depth = 16, max_chars = 8192 }
local LAYER = { root = "layer", depth = 1, nodes = 4, max_chars = 16 }
local EMPTY = {}
local OVERLAY = "원본 대화에 다른 창이 열려 있어요. 원본 대화에서 먼저 닫아 주세요."
local REDIRECT = "원본 OMP에서 기본 대화 입력창으로 돌아와 주세요."
local NOT_SENDABLE = "OMP 입력창이 아직 준비되지 않았어요."
local DRAFT = "원본 대화 입력창에 작성 중인 내용이 있어요. 원본 대화에서 먼저 정리해 주세요."
local INCOMPLETE = "원본 OMP의 입력창과 대기 지시를 전부 확인할 수 없어요."
local KINDS = { ["omp.queue.icon.steering"] = "steer", ["omp.queue.icon.follow-up"] = "after" }

local function inline(surface, id)
    return type(surface) == "table" and surface.id == id and surface.mode == "inline" and surface.role == "omp.session"
end

-- Context follows a branch; a shared result lets frequent Live reads use
-- the same visitor without allocating a new closure per sample.
local function walk(node, visit, context, result)
    if type(node) ~= "table" then return end
    local p = if type(node.p) == "table" then node.p else EMPTY
    if p.hidden == true then return end
    context = visit(node, p, context, result) or context
    if type(node.c) == "table" then
        for _, child in ipairs(node.c) do walk(child, visit, context, result) end
    end
end

local function textOf(p)
    if type(p.text) == "string" then return p.text end
    if type(p.spans) ~= "table" then return nil end
    local parts = {}
    for i, span in ipairs(p.spans) do
        if type(span) ~= "table" or type(span.t) ~= "string" then return nil end
        parts[i] = span.t
    end
    return table.concat(parts)
end

-- Read only the message's own text, never the Edit label or a tooltip.
local function pill(row)
    if row.k ~= "row" or type(row.c) ~= "table" then return nil end
    local item = { id = row.id }
    for _, child in ipairs(row.c) do
        local p = child.p or EMPTY
        if p.hidden then return nil end
        if child.k == "icon" and KINDS[p.role] and not item.kind then
            item.kind = KINDS[p.role]
        elseif child.k == "text" and not item.text then
            item.text = textOf(p)
        elseif p.role == "omp.queue.edit" and child.k == "row" and not item.edit then
            if type(p.actions) == "table" and p.actions.click == "queue.edit" and not p.disabled
                and type(child.id) == "string" and child.id ~= "" then
                item.edit = child.id
            end
        else
            return nil
        end
    end
    if item.kind and item.text and item.text ~= "" and type(item.id) == "string" and item.id ~= "" then return item end
    return nil
end

-- One complete, visible queue band. Unknown groups or omitted children
-- cannot establish either an empty queue or the target of queue.edit.
local function band(node)
    if node.k ~= "col" or type(node.c) ~= "table" or #node.c == 0 then return nil end
    local items = {}
    for _, child in ipairs(node.c) do
        local p = child.p or EMPTY
        local item = p.role == "omp.queue.item" and not p.hidden and pill(child)
        if not item then return nil end
        items[#items + 1] = item
    end
    return items
end

local function read(cx, pane, id)
    local ok, tree = pcall(cx.session.surface, cx.session, pane, DOCK)
    if not ok or type(tree) ~= "table" or not inline(tree.surface, id) or type(tree.main) ~= "table" then return nil end
    local c = { switches = 0, items = EMPTY }
    if (tree.more or 0) > 0 then c.issue = INCOMPLETE end
    local rows = 0
    walk(tree.main, function(n, p, parent)
        local role = p.role
        if (n.more or 0) > 0 then c.issue = INCOMPLETE end
        if role == "omp.queue" then
            local items = band(n)
            if not items or c.items ~= EMPTY then c.issue = INCOMPLETE else c.items = items end
        elseif role == "omp.queue.item" then
            rows += 1
        elseif role == "omp.composer.mode" or role == "omp.composer.to" or role == "omp.composer.focus"
            or role == "omp.composer.agent" or (type(role) == "string" and role:sub(1, 11) == "omp.editor.") then
            c.issue = REDIRECT
        elseif role == "omp.dock.dialog" or role == "omp.app.live" or role == "omp.approval" or role == "omp.ask.card"
            or (role == "omp.composer.dictation" and (p.tone == "pending" or p.tone == "error")) then
            -- A temporary cover blocks writes but says nothing about the
            -- fate of a queue row underneath (it may hide the whole dock).
            c.covered, c.issue = true, OVERLAY
            if role == "omp.approval" or role == "omp.ask.card" then c.request = true end
        elseif role == "omp.editor" then
            return "composer"
        elseif role == "omp.composer.line" and parent == "composer" then
            return "line"
        elseif role == "omp.composer.effort" and n.k ~= "effort" then
            return "effort"
        end
        if n.k == "editor" or n.k == "input" then
            if n.k ~= "editor" or parent ~= "line" or c.editor or p.sendable ~= true or p.readonly or p.disabled
                or p.typeahead or p.lang == "python" or p.lang == "bash" or type(p.text) ~= "string"
                or type(n.id) ~= "string" or n.id == "" then
                c.issue = c.issue or NOT_SENDABLE
            else
                c.editor, c.text = n.id, p.text
            end
        elseif role == "omp.composer.model" and type(p.actions) == "table" and p.actions.click == "status.model"
            and type(n.id) == "string" and not p.disabled then
            c.switches += 1
            c.switch = n.id
        elseif n.k == "effort" and (parent == "effort" or role == "omp.composer.model.effort" or role == "omp.composer.effort")
            and type(p.level) == "string" then
            if c.effort or #p.level > 32 or p.level:find("%c") then c.issue = INCOMPLETE else c.effort = p.level end
        end
    end)
    if rows ~= #c.items then c.issue = INCOMPLETE end
    if not c.editor then c.issue = c.issue or NOT_SENDABLE end
    return c
end

-- Use the dock alone for an already open picker (it owns its own layer).
-- Every other write must also see an empty layer on the same inline surface.
local function base(cx, pane, id)
    local c = read(cx, pane, id)
    -- A layer may also disable or temporarily replace the underlying editor.
    if not c or (c.issue and c.issue ~= NOT_SENDABLE) then return c end
    local ok, tree = pcall(cx.session.surface, cx.session, pane, LAYER)
    if not ok or type(tree) ~= "table" or not inline(tree.surface, id) or (tree.more or 0) > 0 then return nil end
    local root = tree.main
    if root ~= nil and (type(root) ~= "table" or (type(root.c) == "table" and #root.c > 0) or (root.more or 0) > 0) then
        c.covered, c.issue = true, OVERLAY
    end
    return c
end

local function issue(c, working)
    if not c then return INCOMPLETE end
    if c.issue then return c.issue end
    if c.text ~= "" then return DRAFT end
    if not working and #c.items > 0 then return "원본 OMP에 대기 중인 지시가 있어요." end
    return nil
end

-- Two equal pills, even in different groups, do not identify a submission.
local function match(c, want)
    local found
    for _, item in ipairs(c.items) do
        if item.text == want then
            if found then return nil, true end
            found = item
        end
    end
    return found, false
end

return { inline = inline, walk = walk, read = read, base = base, issue = issue, match = match }
