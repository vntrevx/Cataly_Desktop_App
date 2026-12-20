-- Unsent UI state only. A chat draft belongs to the opaque key supplied by
-- the window; a work-page memo has separate provenance until its owner opens.
local drafts, memos = {}, {}
local dirtyParts = 0
local LIMIT = 4096

-- OMP sees UTF-8 text; recognize word boundaries beyond ASCII spaces, too.
-- A possible reference starts at a word boundary, unlike the @ in an email.
local function whitespace(cp)
    return cp == 0x20 or (cp >= 0x09 and cp <= 0x0D) or cp == 0xA0 or cp == 0x1680
        or (cp >= 0x2000 and cp <= 0x200A) or cp == 0x2028 or cp == 0x2029 or cp == 0x202F
        or cp == 0x205F or cp == 0x3000 or cp == 0xFEFF
end

local function possibleReference(text)
    local at = 0
    while true do
        at = text:find('@', at + 1, true)
        if not at or at == #text then return false end
        if (at == 1 or whitespace(utf8.codepoint(text, utf8.offset(text, 0, at - 1))))
            and not whitespace(utf8.codepoint(text, at + 1)) then return true end
    end
end

local function draft(key, create)
    local d = drafts[key]
    if not d and create then
        d = {text = '', mayReference = false, files = {}, fileBytes = 0, edit = 0, filesEdit = 0}
        drafts[key] = d
    end
    return d
end

local function setText(d, text)
    if d.text ~= text then
        if d.text == '' then dirtyParts += 1
        elseif text == '' then dirtyParts -= 1 end
        d.text, d.edit = text, d.edit + 1
        d.mayReference = #text <= LIMIT and possibleReference(text)
    end
end

local function append(key, text)
    local d = draft(key, true)
    setText(d, if d.text == '' then text else d.text .. '\n\n' .. text)
end

local function problem(d, text)
    if #text + d.fileBytes + (if #d.files > 0 and text ~= '' then 1 else 0) > LIMIT then
        return '첨부 경로를 포함해 4 KiB 이내로 줄여 주세요.'
    end
    if text:find('[%z\1-\8\11-\31\127]') or text:find('\194[\128-\159]') then
        return '제어 문자를 제거해 주세요.'
    end
    if #d.files == 0 and not text:find('%S') then return '' end
end

local function attachment(d, receipt)
    if receipt.issue then d.issue = receipt.issue; return end
    local path = receipt.path
    if not path or path:sub(1, 1) ~= '/' or #path > 4090 or not utf8.len(path)
        or path:find('["\\%c]') or path:find('\194[\128-\159]') then
        d.issue = '이 경로는 메시지에 첨부할 수 없어요.'
        return
    end
    for _, file in d.files do
        if file.path == path then d.issue = '이미 첨부한 파일이에요.'; return end
    end
    d.fileBytes += #path + 3 + (if #d.files > 0 then 1 else 0)
    d.files[#d.files + 1] = {id = receipt.id, path = path}
    d.filesEdit += 1
    dirtyParts += 1
    d.issue = nil
end

local function remove(d, id)
    for i, file in d.files do
        if file.id == id then
            d.fileBytes -= #file.path + 3 + (if #d.files > 1 then 1 else 0)
            table.remove(d.files, i)
            d.filesEdit += 1
            dirtyParts -= 1
            d.issue = nil
            return
        end
    end
end

local function message(d)
    if #d.files == 0 then return d.text end
    local parts = {d.text}
    local start = if d.text ~= '' then 1 else 0
    for i, file in d.files do parts[start + i] = '@"' .. file.path .. '"' end
    return table.concat(parts, '\n')
end

local function accepted(attempt)
    local d = attempt.draft
    if attempt.edit == d.edit then setText(d, '') end
    if attempt.files then
        for _, id in attempt.files do remove(d, id) end
    end
end

local function memoKey(session, owner, node)
    -- Sources are generated window identities. Do not bind by title, tool,
    -- model name, or a task's position in a retrying owner's result list.
    if not session or not owner.source or owner.source ~= node.source then return nil end
    return tostring(session) .. ':' .. owner.source .. ':' .. node.key
end

local function setMemo(key, text)
    if text == '' then
        if memos[key] then dirtyParts -= 1 end
        memos[key] = nil
    else
        if not memos[key] then dirtyParts += 1 end
        memos[key] = text
    end
end

return {
    draft = draft, setText = setText, append = append,
    problem = problem, attachment = attachment, remove = remove, message = message, accepted = accepted,
    memoKey = memoKey, memo = function(key) return memos[key] or '' end, setMemo = setMemo,
    dirty = function() return dirtyParts > 0 end,
}
