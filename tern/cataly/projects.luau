-- Explicit project folders for this window. Only a click opens the OS
-- folder chooser or checks a typed path; a folder becomes active only as a
-- local tab of the current session whose reported working directory is
-- exactly that folder: an existing pane there is focused, else one plain
-- shell tab opens. Nothing runs in it and no agent starts: the chat gets a
-- new, unsent draft for the folder. The recent list is this window's memory
-- for the current session plus the folders of its open local panes; nothing
-- is saved.
local chat = require("./chat")

local mac = tern.runtime.os == "macos"
local MAX_PATH = 4096
local MAX_RECENT = 8
local CHECK_MS = 4000
-- A new tab's shell reports its folder shortly after it starts.
-- Focus moves with the tab at once; allow a few checks before calling it lost.
local SETTLE_MS, SETTLE_TRIES, FOCUS_TRIES = 300, 27, 3

local UNAVAILABLE = "로컬 Tern 세션에서 파일 검토와 설정 창을 닫은 뒤 폴더를 열 수 있어요."
local BUSY = "폴더를 여는 중이에요. 끝나거나 취소한 뒤 다시 시도해 주세요."
local BAD_PATH = "/로 시작하는 전체 폴더 경로를 입력해 주세요. 제어 문자는 사용할 수 없어요."
local NOT_FOLDER = "열 수 있는 폴더가 아니에요. 경로와 권한을 확인해 주세요."
local NO_CHOOSER = "폴더 선택기를 열 수 없어요. 전체 경로를 입력해 주세요."
local SCOPE = "세션이나 화면이 바뀌어 폴더를 열지 않았어요. 다시 선택해 주세요."
local OPEN_FAILED = "폴더 탭을 열지 못했어요."
local GONE = "새로 연 탭을 찾을 수 없어요. 다시 시도해 주세요."
local MISMATCH = "탭의 작업 폴더가 선택한 폴더와 달라요. 탭은 그대로 두었어요."
local UNCONFIRMED = "탭의 작업 폴더를 확인하지 못했어요. 탭은 그대로 두었어요."
local LOCKED = "모델 설정 창을 닫은 뒤 이용할 수 있어요."

-- `job` is the one operation in flight: the chooser (`child`), the folder
-- check, or a tab waiting to report its folder (`pane`, `timer`). `board`
-- and `refresh` are the shown board and the window's refresh; both are
-- cleared on hide, so no late callback touches a hidden workspace.
-- `changed` counts successful activations, never reset.
local P = { session = nil, recent = {}, changed = 0, error = nil, job = nil, board = nil, refresh = nil }

local function str(value)
    return if type(value) == "string" then value else nil
end

-- An absolute folder path the board can show as its root: plain UTF-8
-- without control characters or replacement marks, no trailing slash.
local function normalize(path)
    if type(path) ~= "string" or #path == 0 or #path > MAX_PATH or string.sub(path, 1, 1) ~= "/"
        or utf8.len(path) == nil or string.find(path, "%c") or string.find(path, "\194[\128-\159]")
        or string.find(path, "\239\191\189", 1, true) then
        return nil
    end
    return (string.gsub(path, "(.)/+$", "%1"))
end

local function stop()
    local job = P.job
    P.job = nil
    if not job then return end
    if job.timer then job.timer:cancel() end
    if job.child then pcall(job.child.kill, job.child) end
end

-- The shown board, still the current local session, with no file review,
-- paused updates, settings sheet or chat lock in the way.
local function live(cx, session)
    local b = P.board
    if not b or not b.localHost or b.reviewing or b.paused or b.picker or chat.locked() then return false end
    if session and b.session ~= session then return false end
    local current, host = cx.sessions:current(), cx.hosts:current()
    return host.kind == "local" and current.host == host.id and current.id == b.session
end

-- Local, tabbed panes of the current session, by pane id.
local function localPanes(cx)
    local current, host = cx.sessions:current(), cx.hosts:current()
    local here, tabs, out = {}, {}, {}
    for _, id in ipairs(host.panes) do here[id] = true end
    for _, tab in ipairs(cx.session:tabs()) do
        if tab.session == current.id then tabs[tab.id] = true end
    end
    for _, p in ipairs(cx.session:panes()) do
        if here[p.pane] and p.tab and tabs[p.tab] and not p.parked then out[#out + 1] = p end
    end
    return out
end

local function remember(path)
    for i, known in P.recent do
        if known == path then table.remove(P.recent, i); break end
    end
    table.insert(P.recent, 1, path)
    if #P.recent > MAX_RECENT then table.remove(P.recent) end
end

local function view(items)
    return { items = items, busy = P.job ~= nil, error = P.error, changed = P.changed }
end

-- Rebuild the shown board after an asynchronous step, only while shown.
local function again(cx)
    if P.board and P.refresh and cx then P.refresh(cx) end
end

-- The activation's end: the focused pane `pane` reports one of the wanted
-- folders. The chat gets a new draft for exactly that folder.
local function activated(pane, cwd, session)
    if not chat.project(cwd, pane, session) then P.error = LOCKED; return end
    P.changed += 1
    P.error = nil
    remember(cwd)
end

-- Whether the open job's pane reports its folder: true when settled
-- (activated or failed), false to keep waiting.
local function settle(cx)
    local job = P.job
    if not live(cx, job.session) then
        stop()
        P.error = SCOPE
        return true
    end
    local found
    for _, p in localPanes(cx) do
        if p.pane == job.pane then found = p; break end
    end
    if not found then
        stop()
        P.error = GONE
        return true
    end
    if cx.session:focused() ~= job.pane then
        if job.tries < FOCUS_TRIES then return false end
        stop()
        P.error = SCOPE
        return true
    end
    local cwd = str(found.cwd) or ""
    if cwd == "" then
        if job.tries < SETTLE_TRIES then return false end
        stop()
        P.error = UNCONFIRMED
        return true
    end
    stop()
    if job.want[cwd] then activated(job.pane, cwd, job.session) else P.error = MISMATCH end
    return true
end

local function arm(job)
    job.timer = tern.timer(SETTLE_MS, function(cx)
        if P.job ~= job then return end
        job.timer = nil
        job.tries += 1
        if not cx then return end
        if settle(cx) then again(cx) else arm(job) end
    end)
end

-- Focus a local pane already in one of the wanted folders (the focused one
-- first), else open one plain shell tab in the checked folder.
local function activate(cx, path, typed, session)
    if not live(cx, session) then P.error = SCOPE; return end
    local want = { [path] = true, [typed] = true }
    local focused, match = cx.session:focused(), nil
    for _, p in localPanes(cx) do
        if (p.kind == "terminal" or p.kind == "agent") and want[str(p.cwd) or ""] then
            if p.pane == focused then match = p; break end
            match = match or p
        end
    end
    local pane
    if match then
        pane = match.pane
        if pane ~= focused and not pcall(cx.layout.focus, cx.layout, pane) then P.error = OPEN_FAILED; return end
    else
        local ok, opened = pcall(cx.layout.new_tab, cx.layout, { cwd = path })
        if not ok or type(opened) ~= "number" then P.error = OPEN_FAILED; return end
        pane = opened
    end
    local job = { kind = "open", session = session, pane = pane, want = want, tries = 0 }
    P.job = job
    if not settle(cx) then arm(job) end
end

-- Resolve the folder on disk (symbolic links included) before any tab
-- opens: it must exist and be enterable and readable by this user.
local function check(cx, value, session)
    local typed = normalize(value)
    if not typed then P.error = BAD_PATH; return end
    if not live(cx, session) then P.error = SCOPE; return end
    local job = { kind = "check", session = session }
    P.job = job
    local ok = pcall(tern.process.run,
        { "/bin/sh", "-c", 'cd -P "$1" 2>/dev/null && test -r . && pwd -P', "cataly", typed },
        { timeout_ms = CHECK_MS }, function(result, cx2)
            if P.job ~= job then return end
            P.job = nil
            if not cx2 then return end
            local path = result.status == 0 and normalize((string.gsub(result.stdout, "\n$", "")))
            if not path then P.error = NOT_FOLDER
            else activate(cx2, path, typed, session) end
            again(cx2)
        end)
    if not ok then
        P.job = nil
        P.error = NOT_FOLDER
    end
end

-- The OS folder chooser: zenity on Linux, AppleScript on macOS. Cancelling
-- it is not an error; only a chosen folder goes on to the same check.
local function browse(session)
    local args = if mac
        then { "/usr/bin/osascript", "-e", 'POSIX path of (choose folder with prompt "열 프로젝트 폴더 선택")' }
        else { "/usr/bin/zenity", "--file-selection", "--directory", "--title=Cataly · 프로젝트 폴더 선택" }
    local job = { kind = "browse", session = session, out = {}, size = 0 }
    P.job = job
    local ok, child = pcall(tern.process.spawn, args, {
        split = "chunks",
        stdout = function(data)
            if P.job ~= job then return end
            job.size += #data
            if job.size <= MAX_PATH + 2 then job.out[#job.out + 1] = data end
        end,
        exit = function(result, cx)
            if P.job ~= job then return end
            P.job = nil
            if not cx then return end
            if result.status == 0 and job.size <= MAX_PATH + 2 then
                check(cx, (string.gsub(table.concat(job.out), "\r?\n$", "")), session)
            elseif result.status ~= 1 then
                P.error = NO_CHOOSER
            end
            again(cx)
        end,
    })
    if not ok then
        P.job = nil
        P.error = NO_CHOOSER
        return
    end
    job.child = child
end

-- On every fresh snapshot, before the chat's update: a tab waiting for its
-- folder may settle here, and the recent list is rebuilt from memory and
-- the open local panes, most recent first.
local function update(cx, board)
    P.board = board
    if not board.localHost then
        if P.job then stop(); P.error = SCOPE end
        board.projects = view({})
        return
    end
    if P.session ~= board.session then
        stop()
        P.session, P.recent, P.error = board.session, {}, nil
    end
    if P.job and P.job.kind == "open" then settle(cx) end
    local items, seen = {}, {}
    local function add(path)
        if path and not seen[path] and #items < MAX_RECENT then
            seen[path] = true
            items[#items + 1] = path
        end
    end
    for _, path in P.recent do add(path) end
    local focused = cx.session:focused()
    local panes = localPanes(cx)
    for _, p in panes do
        if p.pane == focused then add(normalize(p.cwd)) end
    end
    for _, p in panes do add(normalize(p.cwd)) end
    board.projects = view(items)
end

-- Returns true for a projects event; the caller publishes afterwards.
local function handle(cx, board, key, ev, value, refresh)
    if key ~= "projects" then return false end
    P.board, P.refresh = board, refresh
    if ev == "cancel" then
        stop()
        P.error = nil
    elseif ev == "browse" or ev == "open" then
        if P.job then
            P.error = BUSY
        elseif not live(cx) then
            P.error = UNAVAILABLE
        else
            P.error = nil
            if ev == "browse" then browse(board.session) else check(cx, value, board.session) end
        end
    end
    board.projects = view(if board.projects then board.projects.items else {})
    return true
end

-- Hidden with the workspace: the chooser closes and no tab is awaited.
local function hide()
    stop()
    P.board, P.refresh, P.error = nil, nil, nil
end

return { update = update, handle = handle, hide = hide }
