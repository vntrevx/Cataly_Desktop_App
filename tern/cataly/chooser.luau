-- One native chooser per window. Callers own eligibility and path checks;
-- the chooser only carries the result of the selection, never a command.
local osName = tern.runtime.os
local CANCELLED = 'cancelled'
-- GTK startup can also exit 1, the default for Zenity's Cancel and Escape.
local ZENITY_DISMISSED = 10
local prompts = { file = '첨부할 파일 선택', folder = '열 프로젝트 폴더 선택' }
local titles = { file = 'Cataly · 첨부할 파일 선택', folder = 'Cataly · 프로젝트 폴더 선택' }
-- Zenity 3 converts names to UTF-8 and older GLib transcodes g_print even
-- on a pipe. Keep UTF-8 path bytes unchanged in both directions.
local zenityEnv = {
    G_FILENAME_ENCODING = 'UTF-8', CHARSET = 'UTF-8',
    -- Do not let inherited Zenity/DIALOG overrides change the exit protocol.
    ZENITY_OK = '0', ZENITY_ERROR = '255',
    ZENITY_CANCEL = tostring(ZENITY_DISMISSED), ZENITY_ESC = tostring(ZENITY_DISMISSED),
}
local active

local function argsFor(kind)
    if osName == 'macos' then
        -- Catch only User Canceled. Other AppleScript errors also exit with
        -- status 1; a non-path result keeps the two cases distinct.
        return { '/usr/bin/osascript', '-e', 'try\nreturn POSIX path of (choose ' .. kind .. ' with prompt "'
            .. prompts[kind] .. '")\non error number -128\nreturn "' .. CANCELLED .. '"\nend try' }
    elseif osName == 'linux' then
        local args = { '/usr/bin/zenity', '--file-selection', '--title=' .. titles[kind] }
        if kind == 'folder' then args[#args + 1] = '--directory' end
        return args
    end
    return nil
end

local function kill(dialog)
    pcall(dialog.child.kill, dialog.child, 'kill')
end

local function cancel(dialog)
    if active ~= dialog then return end
    active = nil
    kill(dialog)
end

-- The fully decorated window model can invalidate either owner's scope,
-- including a change published without collecting a new snapshot.
local function reconcile(board)
    local dialog = active
    if dialog and not dialog.owns(board) then
        cancel(dialog)
        dialog.finish('scope', nil, nil, board)
    end
end

local function open(kind, maxPath, owns, finish)
    if active then return nil, 'busy' end
    local args = argsFor(kind)
    if not args then return nil end
    local dialog = { owns = owns, finish = finish }
    local chunks, remaining = {}, maxPath + 1 -- one terminating LF
    local ok, child = pcall(tern.process.spawn, args, {
        env = if osName == 'linux' then zenityEnv else nil,
        split = 'chunks',
        stdout = function(bytes)
            if active ~= dialog or remaining < 0 then return end
            remaining -= #bytes
            if remaining < 0 then
                table.clear(chunks)
                kill(dialog)
            else
                chunks[#chunks + 1] = bytes
            end
        end,
        exit = function(result, cx)
            if active ~= dialog then return end
            active = nil
            if remaining < 0 then
                finish('overflow', nil, cx)
            elseif osName == 'linux' and result.status == ZENITY_DISMISSED and #chunks == 0 then
                finish('cancelled', nil, cx)
            elseif result.status == 0 then
                local raw = if #chunks == 1 then chunks[1] else table.concat(chunks)
                if osName == 'macos' and raw == CANCELLED .. '\n' then
                    finish('cancelled', nil, cx)
                elseif #raw > 1 and raw:sub(-1) == '\n' then
                    -- Remove exactly the OS terminator. A preceding CR/LF is
                    -- part of the name and must reach validation unchanged.
                    finish('selected', raw:sub(1, -2), cx)
                else
                    finish('failed', nil, cx)
                end
            else
                finish('failed', nil, cx)
            end
        end,
    })
    if not ok then return nil end
    dialog.child = child
    active = dialog
    return dialog
end

return { open = open, cancel = cancel, reconcile = reconcile }
