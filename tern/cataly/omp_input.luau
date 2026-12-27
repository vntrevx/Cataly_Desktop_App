-- Shared by the window and replica. Both limits count bytes.
local maxPath = 4090
local c1 = '\194[\128-\159]'

-- Prompts allow tab and LF; quoted file references allow neither.
local function hasControl(text)
    return text:find('[%z\1-\8\11-\31\127]') ~= nil or text:find(c1) ~= nil
end

local function attachmentIssue(value): string?
    if type(value) ~= 'string' or value:sub(1, 1) ~= '/' then return '/로 시작하는 전체 경로를 입력하세요.' end
    if #value > maxPath then return '경로가 너무 길어요.' end
    if not utf8.len(value) or value:find('[%c"\\]') or value:find(c1) then
        return '따옴표, 역슬래시, 제어 문자를 포함한 경로는 사용할 수 없어요.'
    end
    return nil
end

-- OMP uses JavaScript's word boundaries for commands and file mentions,
-- not just ASCII space.
local function whitespace(cp)
    return cp == 0x20 or (cp >= 0x09 and cp <= 0x0D) or cp == 0xA0 or cp == 0x1680
        or (cp >= 0x2000 and cp <= 0x200A) or cp == 0x2028 or cp == 0x2029 or cp == 0x202F
        or cp == 0x205F or cp == 0x3000 or cp == 0xFEFF
end

-- A possible reference starts at a word boundary, unlike the @ in an email.
local function possibleReference(text)
    local at = 0
    while true do
        at = text:find('@', at + 1, true)
        if not at or at == #text then return false end
        if (at == 1 or whitespace(utf8.codepoint(text, utf8.offset(text, 0, at - 1))))
            and not whitespace(utf8.codepoint(text, at + 1)) then return true end
    end
end

-- OMP optionally accepts a bare command. A leading space explicitly opts
-- out of that shorthand. Slash commands also accept arguments after ':'.
local function liveCommand(text)
    if #text == 4 then return text:lower() == 'live' end
    if not text:find('/', 1, true) then return false end
    for at, cp in utf8.codes(text) do
        if not whitespace(cp) then
            if text:sub(at, at + 4):lower() ~= '/live' then return false end
            local nextByte = at + 5
            return nextByte > #text or text:byte(nextByte) == 58 or whitespace(utf8.codepoint(text, nextByte))
        end
    end
    return false
end

-- Match the edges OMP drops, not internal whitespace: a different message
-- must never confirm delivery. Always submit the unmodified preview text.
local function trim(text)
    local first, last = 1, #text
    while first <= last and whitespace(utf8.codepoint(text, first)) do
        first = utf8.offset(text, 2, first)
    end
    while first <= last do
        local pos = utf8.offset(text, 0, last)
        if not whitespace(utf8.codepoint(text, pos)) then break end
        last = pos - 1
    end
    if first == 1 and last == #text then return text end
    return text:sub(first, last)
end

-- The two busy controls submit instructions only. Do not let a command,
-- shell/code mode or another queue shorthand override the selected route.
local bare = {live=true, quit=true, exit=true, q=true, clear=true, agents=true, model=true, switch=true, queue=true, compact=true}
local function instruction(text)
    local body = trim(text)
    return body ~= '' and not body:find('^[/!$%%>#:|]') and not body:find('^[=-]>')
        and not bare[body:lower()]
end

return {
    maxPrompt = 4096, hasControl = hasControl, maxPath = maxPath, attachmentIssue = attachmentIssue,
    possibleReference = possibleReference, liveCommand = liveCommand, trim = trim, instruction = instruction,
}
