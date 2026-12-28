local lexer = require("hex-outdated.parser.lexer")

local M = {}

--- Parse mix.lock contents into { [name] = version_string }. Keeps only :hex
--- entries ("name": {:hex, :atom, "ver", ...}) and skips git/path entries,
--- which carry no semver. Pure; no Neovim APIs.
function M.parse(text)
	local locks = {}
	for name, ver in text:gmatch('"([%w_]+)"%s*:%s*{:hex,%s*:[%w_]+,%s*"([^"]+)"') do
		locks[name] = ver
	end
	return locks
end

local MAX_BYTES = 8 * 1024 * 1024

-- Stat of `path` when it is a regular file (symlinks followed) no larger than
-- MAX_BYTES, else nil. Opening a FIFO blocks and a device may never end, so
-- nothing else is read.
local function file_stat(path)
	local stat = vim.uv.fs_stat(path)
	if stat and stat.type == "file" and stat.size <= MAX_BYTES then
		return stat
	end
	return nil
end

local function read_file(path)
	local fd = file_stat(path) and io.open(path, "r")
	if not fd then
		return nil
	end
	local text = fd:read("*a")
	fd:close()
	return text
end

--- The path a literal `lockfile: "..."` project setting names in mix.exs
--- `lines`, or nil. Pure; no Neovim APIs.
function M.lockfile_setting(lines)
	for _, line in ipairs(lines) do
		local path = lexer.strip_comment(line):match('%f[%w_]lockfile:%s*"([^"]+)"')
		if path then
			return path
		end
	end
	return nil
end

-- True when the mix.exs at `path` is an umbrella project's.
local function is_umbrella(path)
	for line in (read_file(path) or ""):gmatch("[^\n]+") do
		if lexer.strip_comment(line):find("%f[%w_]apps_path:") then
			return true
		end
	end
	return false
end

--- Locate the mix.lock governing the project at `mix_exs_path` with contents
--- `lines`: the one its `lockfile:` names, else the sibling, else that of an
--- enclosing umbrella project (its apps share one lock). Returns a path or nil.
function M.find_lock_path(mix_exs_path, lines)
	if mix_exs_path == "" then
		return nil
	end
	local dir = vim.fs.dirname(mix_exs_path)
	local setting = M.lockfile_setting(lines)
	local own = dir .. "/mix.lock"
	if setting then
		local absolute = setting:find("^[/\\]") or setting:find("^%a:[/\\]")
		own = vim.fs.normalize(absolute and setting or vim.fs.joinpath(dir, setting))
	end
	if file_stat(own) then
		return own
	end
	if setting then
		return nil
	end
	for ancestor in vim.fs.parents(dir) do
		if is_umbrella(ancestor .. "/mix.exs") then
			local shared = ancestor .. "/mix.lock"
			return file_stat(shared) and shared or nil
		end
	end
	return nil
end

-- path -> { identity = metadata signature, map = table }. Keyed by mtime, ctime
-- and size so same-second rewrites are still detected.
local cache = {}

--- Reset the load cache (used by tests).
function M.clear_cache()
	cache = {}
end

local function stat_identity(stat)
	return table.concat({
		stat.mtime.sec,
		stat.mtime.nsec,
		stat.ctime.sec,
		stat.ctime.nsec,
		stat.size,
	}, ":")
end

--- Read + parse the lock file at `path`, memoized by file metadata. Returns the
--- name -> version map, or {} when the file is missing, unreadable, not a
--- regular file, or above MAX_BYTES.
function M.load(path)
	local stat = file_stat(path)
	if not stat then
		return {}
	end
	local identity = stat_identity(stat)
	local entry = cache[path]
	if entry and entry.identity == identity then
		return entry.map
	end
	local text = read_file(path)
	if not text then
		return {}
	end
	local map = M.parse(text)
	cache[path] = { identity = identity, map = map }
	return map
end

return M
