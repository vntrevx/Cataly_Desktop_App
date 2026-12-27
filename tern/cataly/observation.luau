-- Only the current bounded TSP read owns these nodes. Extract visible text and
-- turn boundaries here, before a tool, child agent or hidden subtree loses its owner.
local EMPTY = {}

local function clip(value, limit)
    -- Only a string longer in bytes can exceed the character budget.
    if #value > limit then
        local after = utf8.offset(value, limit + 1)
        if after and after <= #value then return value:sub(1, after - 1), true end
    end
    return value, false
end

local function appendText(buf, value)
    if type(value) ~= "string" or value == "" then return end
    local text, cut = clip(value, buf.left)
    if cut then buf.cut, buf.left = true, 0 else buf.left -= utf8.len(text) end
    if text ~= "" then buf[#buf + 1] = text end
end

local function append(buf, value)
    if type(value) ~= "table" then
        appendText(buf, value)
        return
    end
    local spans = type(value.spans) == "table" and value.spans or value
    for i = 1, math.min(#spans, 256) do
        local span = spans[i]
        appendText(buf, type(span) == "table" and span.t or span)
        if buf.cut then return end
    end
    if #spans > 256 then buf.cut = true end
end

local function clean(text, singleLine)
    local controls = text:find("%c")
    if controls then text = text:gsub("[%z\1-\8\11\12\14-\31\127]", "") end
    if singleLine and (controls or text:find("  ", 1, true)) then text = text:gsub("%s+", " ") end
    -- Avoid retrying a trailing-whitespace pattern at every byte of an
    -- indented reply. Only tabs, CR, LF and spaces can remain below 33.
    local first = text:find("%S")
    if not first then return nil end
    local last = #text
    while text:byte(last) <= 32 do last -= 1 end
    if first == 1 and last == #text then return text end
    return text:sub(first, last)
end

local function finish(buf, node, singleLine)
    if buf.cut then node.partial = true end
    if #buf == 0 then return nil end
    return clean(if #buf == 1 then buf[1] else table.concat(buf), singleLine)
end

local function excerpt(value, limit, node)
    -- Most agent labels, paths and summaries are one scalar, not spans.
    if type(value) == "string" then
        local text, cut = clip(value, limit)
        if cut then node.partial = true end
        return clean(text, true)
    end
    if type(value) ~= "table" then return nil end
    local buf = { left = limit }
    append(buf, value)
    return finish(buf, node, true)
end

local function private(node, p)
    local role = type(p.role) == "string" and p.role or ""
    return p.hidden == true or node.k == "trace" or p.chatPart == "thought"
        or p.chatPart == "note" or p.chatPart == "notice" or p.chatPart == "welcome"
        or p.chatPart == "system" or role == "omp.system" or role == "system"
        or role:sub(1, 12) == "omp.thinking" or role:sub(1, 13) == "omp.user.tool"
        or role == "omp.user.time" or role:sub(1, 11) == "omp.notice." or role == "omp.agent.out"
end

-- OMP 19.8.15 omits `approved`. Its wrapper error is only a report: even
-- this exact string can be printed by a command. Never search its arguments,
-- surrounding text, other jobs or descendants for a plausible explanation.
local function visible(n, role)
    local p = n.p
    return p and p.role == role and not private(n, p) and not n.more
        and not (p.partial or p.truncated or p.interrupted or p.stream or p.expired or p.note)
        and p.exit == nil
end

local function singleSpan(n, role)
    if n.k ~= "text" or not visible(n, role) or n.c or n.p.text ~= nil then return nil end
    local spans = n.p.spans
    if type(spans) == "table" and #spans == 1 and type(spans[1]) == "table" then return spans[1] end
end

local function reportedDenial(row)
    local p, children = row.p, row.c
    if not children or #children ~= 1 or not visible(row, "omp.tool." .. p.name)
        or p.access or (p.tone and p.tone ~= "error") then return false end
    local body, text = children[1], nil
    if p.name == "bash" then
        -- Exactly the stock run box. A source, nested dispatch, extra output,
        -- exit-code footer or job facts belong to a different kind of result.
        if body.k ~= "col" or not visible(body, "omp.run") or body.p.tone ~= "error"
            or not body.c or #body.c ~= 3 then return false end
        local input, output, foot = body.c[1], body.c[2], body.c[3]
        if (input.k ~= "shell" and input.k ~= "code") or not visible(input, "omp.tool.bash.command") or input.c
            or output.k ~= "ansi" or not visible(output, "omp.tool.bash.output") or output.c or output.p.spans
            or foot.k ~= "row" or not visible(foot, "omp.run.foot") or not foot.c
            or #foot.c < 1 or #foot.c > 2 then return false end
        local state, time = foot.c[1], foot.c[2]
        local span = singleSpan(state, "omp.run.state")
        if not span or span.t ~= "Failed" or state.p.tone ~= "error" then return false end
        if time and (time.k ~= "elapsed" or not visible(time, "omp.run.time") or time.c
            or type(time.p.stopped) ~= "number") then return false end
        text = output.p.text
    else
        local span = singleSpan(body, "omp.tool.error")
        if not span or span.s ~= "error" then return false end
        text = span.t
    end
    return text == "Tool call denied by user: " .. p.name or text == "Tool call denied by extension: " .. p.name
end

local function part(p)
    if p.chatPart ~= nil then return p.chatPart end
    if p.role == "omp.user" then return "prompt" end
    if p.role == "omp.assistant" then return "reply" end
end

-- Presence is measured before trimming: a whitespace reply replaces the
-- previous one, while an empty shell around tools or private text does not.
local function body(root, limit, node)
    local buf, present = { left = limit }, false
    local function visit(n)
        local p = n.p or EMPTY
        if private(n, p) or n.k == "tool" or n.k == "agent"
            or (type(p.role) == "string" and p.role:sub(1, 9) == "omp.tool.") then return end
        if n.more or p.partial or p.truncated or p.interrupted then node.partial = true end
        if n.k == "md" or n.k == "text" or n.k == "message" then
            local text = p.spans or p.text
            if text then
                if text ~= "" then present = true end
                if #buf > 0 then appendText(buf, "\n") end
                if not buf.cut then append(buf, text) end
            end
        end
        for _, child in ipairs(n.c or EMPTY) do
            if buf.cut then break end
            visit(child)
        end
    end
    visit(root)
    return finish(buf, node, false), present
end

local function word(value)
    if type(value) == "string" and #value <= 80 and value:match("^[%w_][%w_.+-]*$") then return value end
end

-- A capped node keeps its first children. Only a cap on the path of last
-- children can hide a later turn. Independent child and tool bodies end it.
local function tailCut(n)
    while n do
        if n.more then return true end
        local c = n.c or EMPTY
        n = c[#c]
        if n then
            local p = n.p or EMPTY
            if private(n, p) or n.k == "agent" or n.k == "tool" or part(p) == "prompt" then return false end
        end
    end
    return false
end

local function turn(root, node, remember)
    -- The prefix cannot identify either the latest prompt or its children.
    if tailCut(root) then
        node.gap, node.partial = true, true
        return {}
    end
    local prompt, replies, tools, incomplete = nil, {}, {}, false
    local function visit(n, inTool)
        local p = n.p or EMPTY
        local assignment = node.kind == "task" and p.role == "omp.task.assignment"
        local starts = not inTool and n.k ~= "agent" and n.k ~= "tool" and (assignment or part(p) == "prompt")
        if starts then
            -- Even an unreadable new prompt invalidates a previous result.
            prompt, incomplete = nil, false
            table.clear(replies)
            table.clear(tools)
        end
        if private(n, p) then return end
        if n.more then node.partial = true end
        if n ~= root and n.k == "agent" then
            if remember then remember(p.name, n, prompt) end
            return
        end
        if p.truncated or p.partial or p.interrupted then
            if n == root then node.incomplete = true else incomplete = true end
        end
        if starts then
            prompt = n
            return
        elseif not inTool then
            if n.k == "tool" then
                if word(p.name) then tools[#tools + 1] = n else node.partial = true end
                inTool = true
            elseif p.role == "omp.agent.ev" then
                if node.kind == "task" then tools[#tools + 1] = n end
                return
            elseif part(p) == "reply" then
                replies[#replies + 1] = n
            end
        end
        for _, child in ipairs(n.c or EMPTY) do visit(child, inTool) end
    end
    if root then visit(root, false) end
    if incomplete then node.incomplete = true end
    if prompt then node.prompt = body(prompt, 1200, node) end
    local reply
    for i = #replies, 1, -1 do
        local text, present = body(replies[i], 3000, node)
        if present then
            node.reply, reply = text, replies[i]
            break
        end
    end
    return tools, prompt, reply
end

local function chrome(root, node, remember)
    if not root then return nil end
    local function visit(n)
        local p = n.p or EMPTY
        if private(n, p) or n.k == "agent" or n.k == "tool" then return end
        if n.more then node.partial = true end
        local role = p.role
        if role == "omp.tray" then
            for _, card in ipairs(n.c or EMPTY) do
                local q = card.p or EMPTY
                if not private(card, q) and q.role == "omp.tray.card" and q.item == "agent" then
                    remember(q.ref, card)
                end
            end
            return
        elseif role == "omp.approval" then
            return "approval"
        elseif role == "omp.ask" or role == "omp.ask.card" or role == "omp.ask.open" then
            return "question"
        end
        local dialog
        for _, child in ipairs(n.c or EMPTY) do dialog = visit(child) or dialog end
        return dialog
    end
    return visit(root)
end

return { excerpt = excerpt, body = body, private = private, word = word, turn = turn, chrome = chrome,
    reportedDenial = reportedDenial }
