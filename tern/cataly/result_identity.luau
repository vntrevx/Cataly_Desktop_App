-- The owner and its observed result are distinct: a new turn or changed
-- tool evidence invalidates a review even when the pane key is unchanged.
local function sameNode(a, b)
    return a.id == b.id and a.pane == b.pane and a.kind == b.kind and a.source == b.source
end

local function matches(a, b)
    if a.state ~= b.state or a.reply ~= b.reply or a.prompt ~= b.prompt or a.turn ~= b.turn
        or a.dialog ~= b.dialog or (a.proof and a.proof.status) ~= (b.proof and b.proof.status)
        or #a.events ~= #b.events then return false end
    for i, e in a.events do
        local other = b.events[i]
        if e.tool ~= other.tool or e.check ~= other.check or e.exit ~= other.exit or e.state ~= other.state
            or e.target ~= other.target then return false end
    end
    return true
end

return {sameNode = sameNode, matches = matches}
