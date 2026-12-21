-- One read-only worker per open project view. The root travels over stdin,
-- never argv. Each command gets exactly one JSON state line; never replay.
local MAX_PATH = 4096
local DEADLINE_MS = 5000
local START_FAILED = "파일 도우미를 시작할 수 없습니다"

local CLOSED = "파일 보기가 닫혔습니다"
local DISCONNECTED = "파일 호스트 연결이 끊겼습니다 · 다시 열어 주세요"
local BUSY = "이전 요청을 처리하는 중입니다"
local BAD_REQUEST = "지원하지 않는 요청입니다"
local BAD_PATH = "열 수 없는 경로입니다"

-- Ops without an argument are sent as a bare JSON string.
local BARE = { more = true, next = true, prev = true, compare = true, release = true }
local WITH_PATH = { list = true, preview = true, pin = true }

local Client = {}
Client.__index = Client

local function validPath(value, allowEmpty)
	return type(value) == "string"
		and #value <= MAX_PATH
		and (allowEmpty or value ~= "")
		and utf8.len(value) ~= nil
end

-- The window owns the deadline. A stopped worker cannot process EOF or
-- SIGTERM; killing this private, read-only process never interrupts a write.
function Client:close()
	if self.pending then
		self.pending:cancel()
		self.pending = nil
	end
	local child = self.child
	self.child = nil
	if child then child:kill("kill") end
end

function Client:_lose(reason)
	self:close()
	local snap = self.snap
	snap.busy = false
	snap.disconnected = true
	snap.error = reason
	if snap.view and snap.view.diff then snap.view = nil end
end

function Client:_reply(line)
	if not self.child then return end
	local ok, snap = pcall(tern.json.decode, line)
	if self.pending and ok and type(snap) == "table" then
		self.pending:cancel()
		self.pending = nil
		self.snap = snap
	else
		self:_lose(DISCONNECTED)
	end
	self.changed()
end

function Client:_write(line)
	local child = self.child
	if not pcall(child.write, child, line .. "\n") then
		self:_lose(DISCONNECTED)
		return false, DISCONNECTED
	end
	local timer
	timer = tern.timer(DEADLINE_MS, function()
		if self.pending ~= timer then return end
		self:_lose(DISCONNECTED)
		self.changed()
	end)
	self.pending = timer
	self.snap.busy = true
	return true
end

-- Returns true once sent; operation refusals arrive in the next state.
function Client:request(op, value)
	if not self.child then
		return false, if self.snap.disconnected then DISCONNECTED else CLOSED
	end
	if self.pending then
		return false, BUSY
	end
	if BARE[op] and value == nil then
		return self:_write('"' .. op .. '"')
	elseif WITH_PATH[op] then
		if not validPath(value, op == "list") then
			return false, BAD_PATH
		end
		return self:_write(tern.json.encode({ [op] = value }))
	end
	return false, BAD_REQUEST
end

local function open(root, changed)
	local self = setmetatable({
		changed = changed,
		snap = { dir = "", entries = {}, more = false, page = 0, skipped = false },
	}, Client)
	if not validPath(root, false) or root:sub(1, 1) ~= "/" then
		self.snap.disconnected = true
		self.snap.error = BAD_PATH
		return self
	end
	-- Tern adds to the inherited environment. exec through env -i so the
	-- reader gets neither shell variables nor the window's control key.
	local argv = { "/usr/bin/env", "-i", tern.plugin.dir .. "/bin/cataly-tern", "files" }
	local ok, child = pcall(tern.process.spawn, argv, {
		cwd = "/",
		stdout = function(line) self:_reply(line) end,
		exit = function(result)
			if not self.child then return end
			self.child = nil
			self:_lose(if result.status == 126 or result.status == 127 then START_FAILED else DISCONNECTED)
			self.changed()
		end,
	})
	if not ok then
		self:_lose(START_FAILED)
		return self
	end
	self.child = child
	self:_write(tern.json.encode({ open = root }))
	return self
end

return { open = open }
