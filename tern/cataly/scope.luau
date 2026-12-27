-- Where this window works: the current Tern session while it is on this
-- computer, and which of the window's panes belong to it. Every window
-- module asks here. Each call reads Tern now; nothing is kept between calls.

local function isLocal(session, host)
    return host.kind == "local" and session.host == host.id
end

-- The current session and its host, only while that session is on this
-- computer; else nil.
local function current(cx)
    local session, host = cx.sessions:current(), cx.hosts:current()
    if isLocal(session, host) then return session, host end
    return nil
end

-- The current local session's id; nil for a remote session.
local function session(cx)
    local s = current(cx)
    return s and s.id
end

-- Whether pane `id` is on `host` (a remote pane never is on a local host).
local function hosts(host, id)
    return id ~= nil and table.find(host.panes, id) ~= nil
end

-- Whether PaneInfo `p` is in one of session `id`'s tabs. A parked pane
-- never is, whatever tab it still reports.
local function inTab(cx, p, id)
    if p.parked or p.tab == nil then return false end
    for _, t in ipairs(cx.session:tabs()) do
        if t.id == p.tab then return t.session == id end
    end
    return false
end

-- The focused pane as read now, never a parked one; nil when none.
local function focused(cx)
    local id = cx.session:focused()
    local p = id and cx.session:pane(id)
    if not p or p.parked then return nil end
    return p
end

-- Keep the exact path Tern reported for identity comparisons. Typed
-- project paths have additional UTF-8 and length checks before opening.
local function root(path)
    if type(path) == "string" and path:sub(1, 1) == "/" and not path:find("%c")
        and not path:find("\194[\128-\159]") and not path:find("\239\191\189", 1, true) then return path end
end

-- One read of the current session for one board refresh. Always `session`
-- and `localHost`; while local also `current` and `host` (as `current`
-- returns them), `panes` (this computer's panes in the session's tabs or
-- parked, in Tern's order), `tabbed` (those in its tabs, by pane id; never
-- a parked pane, whatever tab it reports), `focused` (the focused pane when
-- tabbed here) and `root` (its folder when an absolute path without
-- control characters).
-- Tern does not say whose deck holds a parked pane: admit one only with the
-- agent list's session. Valid within the handler that read it; never keep it
-- or send it to the UI.
local function view(cx)
    local s, host = cx.sessions:current(), cx.hosts:current()
    local v = { session = s.id, localHost = isLocal(s, host) }
    if not v.localHost then return v end
    local tabs, hosted, tabbed = {}, {}, {}
    for _, tab in ipairs(cx.session:tabs()) do
        if tab.session == s.id then tabs[tab.id] = true end
    end
    for _, id in ipairs(host.panes) do hosted[id] = true end
    -- Tern returns a new array for each call. Keep its order and storage;
    -- the common single-session case needs no writes to the pane list.
    local panes, kept = cx.session:panes(), 0
    for i, p in ipairs(panes) do
        if not hosted[p.pane] or (not p.parked and not tabs[p.tab]) then continue end
        kept += 1
        if kept ~= i then panes[kept] = p end
        if not p.parked then
            tabbed[p.pane] = true
            if p.focused then
                v.focused = p.pane
                v.root = root(p.cwd)
            end
        end
    end
    for i = kept + 1, #panes do panes[i] = nil end
    v.current, v.host, v.panes, v.tabbed = s, host, panes, tabbed
    return v
end

-- The agent block Tern lists for pane `id`, read now; nil when none.
local function agent(cx, id)
    for _, b in ipairs(cx.agents:list()) do
        if b.pane == id then return b end
    end
    return nil
end

-- Pane `id`, read now, while `session` is the current local session and the
-- pane is on this computer in one of that session's tabs. With `parked`, an
-- agent pane parked in that session's deck counts too. Returns its PaneInfo,
-- else nil.
local function member(cx, session, id, parked)
    local s, host = current(cx)
    if not s or s.id ~= session or not hosts(host, id) then return nil end
    local p = cx.session:pane(id)
    if not p then return nil end
    if not p.parked then return if inTab(cx, p, session) then p else nil end
    if not parked then return nil end
    local b = agent(cx, id)
    return if b and b.session == session then p else nil
end

-- The longest prefix of `text` within `limit` bytes that ends on a UTF-8
-- codepoint boundary.
local function prefix(text, limit)
    if #text <= limit then return text end
    local at = limit
    while at > 0 and bit32.band(string.byte(text, at + 1), 0xC0) == 0x80 do at -= 1 end
    return string.sub(text, 1, at)
end

return {
    current = current, session = session, hosts = hosts, inTab = inTab, focused = focused, view = view,
    member = member, agent = agent, root = root, prefix = prefix,
}
