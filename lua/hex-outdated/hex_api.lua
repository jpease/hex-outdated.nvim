local config = require("hex-outdated.config")
local util = require("hex-outdated.util")

local M = {}

-- All mutable request state:
--   cache      -- "base_url|name" -> package result (see get_package)
--   pending    -- "base_url|name" -> callbacks waiting on the running request
--   queue      -- FIFO of { name, opts } waiting for a slot
--   active     -- curl processes running now; never exceeds max_concurrent
--   generation -- bumped by clear_cache; completions from an older generation
--                 never touch the state that replaced theirs
local scheduler = {
	cache = {},
	pending = {},
	queue = {},
	active = 0,
	max_concurrent = config.defaults.api.max_concurrent,
	generation = 0,
}

local pump

local function cache_key(name, base_url)
	return base_url .. "|" .. name
end

--- Drop cached results and queued work. The concurrency limit is kept.
function M.clear_cache()
	scheduler.cache = {}
	scheduler.pending = {}
	scheduler.queue = {}
	scheduler.active = 0
	scheduler.generation = scheduler.generation + 1
end

local function fresh(entry, ttl, error_ttl)
	if not entry then
		return false
	end
	local age = os.time() - entry.time
	-- Failures expire sooner so an unreachable host is retried at a bounded rate.
	if entry.error then
		return age < error_ttl
	end
	return age < ttl
end

local function curl_command(name, opts)
	return {
		"curl",
		"-sSL",
		-- Package names are literal; never expand `[a-z]`/`{a,b}` URL globs.
		"--globoff",
		"--max-time",
		string.format("%.15g", opts.timeout_ms / 1000),
		"-w",
		"\n%{http_code}",
		string.format("%s/packages/%s", opts.base_url, name),
	}
end

local function curl_error(code, base_url)
	local host = util.url_host(base_url)
	if code == 6 then
		return "could not resolve " .. host
	elseif code == 7 then
		return "could not connect to " .. host
	elseif code == 28 then
		return "request timed out"
	end
	return "request failed (curl " .. tostring(code) .. ")"
end

-- The package's current advisories as { id, summary?, url?, rating?, affected }
-- with `affected` a list of requirement strings. One advisory can be listed
-- under several ids (EEF, GHSA, CVE); entries sharing one are merged. Anything
-- malformed is skipped: advisories must not cost the version status.
local function parse_advisories(list)
	local advisories, by_id = {}, {}
	for _, raw in ipairs(type(list) == "table" and list or {}) do
		local withdrawn = type(raw) == "table" and type(raw.withdrawn_at) == "string"
		if type(raw) == "table" and type(raw.id) == "string" and not withdrawn then
			local ids = { raw.id }
			for _, alias in ipairs(type(raw.aliases) == "table" and raw.aliases or {}) do
				ids[#ids + 1] = type(alias) == "string" and alias or nil
			end
			local advisory
			for _, id in ipairs(ids) do
				advisory = advisory or by_id[id]
			end
			if not advisory then
				local function text(value)
					return type(value) == "string" and value or nil
				end
				advisory = {
					id = raw.id,
					summary = text(raw.summary),
					url = text(raw.html_url),
					rating = text(raw.cvss_rating),
					affected = {},
				}
				advisories[#advisories + 1] = advisory
			end
			for _, id in ipairs(ids) do
				by_id[id] = advisory
			end
			for _, range in ipairs(type(raw.affected) == "table" and raw.affected or {}) do
				advisory.affected[#advisory.affected + 1] = type(range) == "string" and range or nil
			end
		end
	end
	return advisories
end

local function parse_package_response(obj, base_url)
	if obj.code ~= 0 then
		return { error = curl_error(obj.code, base_url) }
	end
	local body, status = (obj.stdout or ""):match("^(.*)\n(%d+)%s*$")
	status = tonumber(status)
	if not status then
		return { error = "malformed response (no http_code trailer)" }
	elseif status == 404 then
		return { error = "package not found", not_found = true }
	elseif status == 429 then
		return { error = "rate limited by " .. util.url_host(base_url) .. " (http 429)" }
	elseif status ~= 200 then
		return { error = "http " .. tostring(status) }
	end

	local ok, data = pcall(vim.json.decode, body)
	if not ok or type(data) ~= "table" then
		return { error = "invalid response" }
	end
	if data.releases ~= nil and type(data.releases) ~= "table" then
		return { error = "invalid response" }
	end
	local retirements = type(data.retirements) == "table" and data.retirements or {}
	-- Retired releases stay resolvable by Hex, so they are reported separately
	-- rather than dropped.
	local versions, retired = {}, {}
	for _, rel in ipairs(data.releases or {}) do
		if type(rel) ~= "table" then
			return { error = "invalid response" }
		end
		if rel.version ~= nil and type(rel.version) ~= "string" then
			return { error = "invalid response" }
		end
		if rel.version then
			local list = retirements[rel.version] == nil and versions or retired
			list[#list + 1] = rel.version
		end
	end
	return {
		versions = versions,
		retired = retired,
		advisories = parse_advisories(data.security_advisories),
	}
end

-- Callbacks always run on the event loop, never inside the process callback.
local function schedule_delivery(waiters, result)
	vim.schedule(function()
		for _, cb in ipairs(waiters) do
			cb(result)
		end
	end)
end

local function spawn(name, opts)
	local key = cache_key(name, opts.base_url)
	-- Captured at spawn time: late waiters append to this same list, and a
	-- clear_cache in between must not hand deliver a different (or nil) list.
	local waiters = scheduler.pending[key]
	local generation = scheduler.generation
	local settled = false
	scheduler.active = scheduler.active + 1

	local function deliver(result)
		-- A process can report completion twice; one request releases one slot.
		if settled then
			return
		end
		settled = true
		result.time = os.time()
		if generation ~= scheduler.generation then
			-- Retired by clear_cache: answer the original waiters, touch no state.
			schedule_delivery(waiters, result)
			return
		end
		if result.error and not result.not_found then
			-- A transient failure keeps the last good versions; a 404 never does.
			local prev = scheduler.cache[key]
			if prev and prev.versions and (#prev.versions > 0 or #(prev.retired or {}) > 0) then
				result.versions = prev.versions
				result.retired = prev.retired
				result.advisories = prev.advisories
			end
		end
		scheduler.cache[key] = result
		if scheduler.pending[key] == waiters then
			scheduler.pending[key] = nil
		end
		scheduler.active = scheduler.active - 1
		pump()
		schedule_delivery(waiters, result)
	end

	-- vim.system raises when curl can't be spawned; that must still settle the request.
	local ok, err = pcall(vim.system, curl_command(name, opts), { text = true }, function(obj)
		local parse_ok, result = pcall(parse_package_response, obj, opts.base_url)
		deliver(parse_ok and result or { error = "invalid response" })
	end)
	if not ok then
		deliver({ error = "could not run curl: " .. tostring(err) })
	end
end

function pump()
	while scheduler.active < scheduler.max_concurrent and #scheduler.queue > 0 do
		local item = table.remove(scheduler.queue, 1)
		spawn(item.name, item.opts)
	end
end

--- Fetch package release info.
--- opts: core.api_opts() plus optional `force`. `max_concurrent` sets the shared
--- scheduler limit for every request from here on, queued ones included.
--- callback receives { versions, retired, advisories, time } on success
--- (`versions` are the active releases, `retired` the retired ones, both newest
--- first; see parse_advisories), or { error, not_found?, time } on failure; a
--- transient failure also carries the last good result's lists. The callback
--- always runs on a later event-loop tick, cached or not.
function M.get_package(name, opts, callback)
	local key = cache_key(name, opts.base_url)
	scheduler.max_concurrent = opts.max_concurrent
	pump()
	local cached = scheduler.cache[key]
	if not opts.force and fresh(cached, opts.ttl_seconds, opts.error_ttl_seconds) then
		schedule_delivery({ callback }, cached)
		return
	end
	local waiters = scheduler.pending[key]
	if waiters then
		waiters[#waiters + 1] = callback
		return
	end
	scheduler.pending[key] = { callback }
	if scheduler.active < scheduler.max_concurrent then
		spawn(name, opts)
	else
		scheduler.queue[#scheduler.queue + 1] = { name = name, opts = opts }
	end
end

return M
