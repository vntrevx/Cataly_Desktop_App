-- Read-only Files client for one window overlay. All file access goes through the
-- packaged <plugin>/bin/cataly-tern helper, which talks to its sibling
-- cataly-host (HostLaunch::Files). The project root travels over stdin, never argv.
-- One request at a time; each answer is one native-decoded JSON state line.

local MAX_PATH = 4096

local CLOSED = "파일 보기가 닫혔습니다"
local DISCONNECTED = "파일 호스트 연결이 끊겼습니다 · 다시 열어 주세요"
local BUSY = "이전 요청을 처리하는 중입니다"
local BAD_REQUEST = "지원하지 않는 요청입니다"
local BAD_PATH = "열 수 없는 경로입니다"
local NO_MORE = "더 볼 항목이 없습니다"
local NO_PAGE = "넘길 페이지가 없습니다"
local PINNED = "이미 고정한 파일이 있습니다 · 먼저 해제해 주세요"
local NO_PIN = "고정한 파일이 없습니다"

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

-- A lost helper never leaves a comparison next to the error.
function Client:_lose()
	local snap = self.snap
	self.busy = false
	snap.disconnected = true
	snap.error = DISCONNECTED
	if snap.view and snap.view.diff then
		snap.view = nil
	end
	local child = self.child
	self.child = nil
	if child then
		child:kill()
	end
end

function Client:_reply(line)
	if self.closed then
		return
	end
	local ok, snap = pcall(tern.json.decode, line)
	if self.busy and ok and type(snap) == "table" then
		self.snap = snap
		self.busy = false
	else
		self:_lose()
	end
	self.changed()
end

function Client:_exit()
	if self.closed or not self.child then
		return
	end
	-- The helper ends itself after reporting a lost host; anything else is a loss.
	if self.busy or not self.snap.disconnected then
		self:_lose()
		self.changed()
	end
	self.child = nil
end

-- Refusal for a request the current state cannot take, or nil.
function Client:_refusal(op)
	local snap = self.snap
	local view = snap.view
	if op == "more" then
		return not snap.more and NO_MORE or nil
	elseif op == "next" then
		local turnable = view and not view.diff and view.offset + #view.text < view.total
		return not turnable and NO_PAGE or nil
	elseif op == "prev" then
		local turnable = view and not view.diff and view.offset > 0
		return not turnable and NO_PAGE or nil
	elseif op == "pin" then
		return snap.pin ~= nil and PINNED or nil
	elseif op == "compare" or op == "release" then
		return snap.pin == nil and NO_PIN or nil
	end
	return nil
end

-- Returns true once sent, or false and a Korean reason without changing state.
function Client:request(op, value)
	if self.closed then
		return false, CLOSED
	end
	if self.snap.disconnected or not self.child then
		return false, DISCONNECTED
	end
	if self.busy then
		return false, BUSY
	end
	local line
	if BARE[op] and value == nil then
		line = '"' .. op .. '"\n'
	elseif WITH_PATH[op] then
		if not validPath(value, op == "list") then
			return false, BAD_PATH
		end
		line = tern.json.encode({ [op] = value }) .. "\n"
	else
		return false, BAD_REQUEST
	end
	local refusal = self:_refusal(op)
	if refusal then
		return false, refusal
	end
	if not pcall(self.child.write, self.child, line) then
		self:_lose()
		return false, DISCONNECTED
	end
	self.busy = true
	return true
end

function Client:state()
	local snap = self.snap
	return {
		busy = self.busy,
		error = snap.error,
		disconnected = snap.disconnected,
		dir = snap.dir,
		entries = snap.entries,
		more = snap.more,
		page = snap.page,
		skipped = snap.skipped,
		pin = snap.pin,
		view = snap.view,
	}
end

-- Closing stdin ends the helper, which shuts its host down before exiting.
function Client:close()
	if self.closed then
		return
	end
	self.closed = true
	local child = self.child
	self.child = nil
	if child then
		pcall(child.close_stdin, child)
	end
end

local function open(root, changed)
	local self = setmetatable({
		changed = changed,
		busy = false,
		closed = false,
		snap = { dir = "", entries = {}, more = false, page = 0, skipped = false },
	}, Client)
	if not validPath(root, false) or root:sub(1, 1) ~= "/" then
		self.snap.disconnected = true
		self.snap.error = BAD_PATH
		return self
	end
	local ok, child = pcall(tern.process.spawn, { tern.plugin.dir .. "/bin/cataly-tern", "files" }, {
		cwd = "/",
		stdout = function(line)
			self:_reply(line)
		end,
		exit = function()
			self:_exit()
		end,
	})
	if not ok then
		self.snap.disconnected = true
		self.snap.error = "파일 도우미를 시작할 수 없습니다"
		return self
	end
	self.child = child
	if not pcall(child.write, child, tern.json.encode({ open = root }) .. "\n") then
		self:_lose()
		return self
	end
	self.busy = true
	return self
end

return { open = open }
