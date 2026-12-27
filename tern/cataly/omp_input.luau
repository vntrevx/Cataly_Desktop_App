-- Shared by the window and replica. OMP uses JavaScript's word boundaries
-- for commands and file mentions, not just ASCII space.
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

return {possibleReference = possibleReference, liveCommand = liveCommand}
