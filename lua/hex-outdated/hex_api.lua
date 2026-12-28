local config = require("hex-outdated.config")
local util = require("hex-outdated.util")

local M = {}

-- All mutable request state:
--   cache      -- "base_url|name" -> package result (see get_package)
--   pending    -- "base_url|name" -> request, queued or running:
--                 { key, name, opts, waiters, untold }. `untold` is set while a
--                 waiter may not have heard that the request is rate limited
--   queue      -- FIFO of requests waiting for a slot or for the rate window
--   active     -- curl processes running now; never exceeds max_concurrent
--   windows    -- base_url -> the server's rate window: { remaining, reset (its
--                 id: the server's epoch), reset_at (local time, when it is over) }
--   wake_at    -- when the armed timer pumps the queue again, if one is armed
--   generation -- bumped by clear_cache; completions from an older generation
--                 never touch the state that replaced theirs
local scheduler = {
	cache = {},
	pending = {},
	queue = {},
	active = 0,
	max_concurrent = config.defaults.api.max_concurrent,
	windows = {},
	wake_at = nil,
	generation = 0,
}

-- Seconds to back off after a 429 that doesn't say when to come back.
local DEFAULT_BACKOFF = 60

local pump

local function cache_key(name, base_url)
	return base_url .. "|" .. name
end

--- Drop cached results and queued work. The concurrency limit is kept, and so are
--- the rate windows: the server still counts what was sent.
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
		-- The rate headers; `-w '%header{}'` would need curl 7.84.
		"--include",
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

-- Splits curl's output into the final response's header block (lowercased, ""
-- without one), body and status. Redirects and proxies add blocks before it.
local function split_response(stdout)
	local head_start, body_start = 1, 1
	while true do
		local _, stop = stdout:find("^HTTP/.-\n\r?\n", body_start)
		if not stop then
			break
		end
		head_start, body_start = body_start, stop + 1
	end
	local body, status = stdout:match("^(.*)\n(%d+)%s*$", body_start)
	return stdout:sub(head_start, body_start - 1):lower(), body, tonumber(status)
end

-- What a response says about the rate window: { remaining, reset, wait (seconds
-- until the reset), refused }, or nil when it says nothing.
local function parse_rate(head, status)
	local refused = status == 429
	local remaining = tonumber(head:match("\nx%-ratelimit%-remaining:%s*(%d+)"))
	local reset = tonumber(head:match("\nx%-ratelimit%-reset:%s*(%d+)"))
	local hour, min, sec = head:match("\ndate:[^\n]-(%d%d):(%d%d):(%d%d)")
	if reset and hour and (remaining or refused) then
		-- `reset` is an epoch on the server's clock, so it is measured against the
		-- server's Date. The time of day is enough to tell seconds apart.
		local wait = (reset - (hour * 3600 + min * 60 + sec)) % 86400
		if wait > 43200 then
			wait = 0 -- already past
		end
		remaining = refused and 0 or remaining
		return { remaining = remaining, reset = reset, wait = wait, refused = refused }
	elseif refused then
		local wait = tonumber(head:match("\nretry%-after:%s*(%d+)")) or DEFAULT_BACKOFF
		return { remaining = 0, reset = os.time() + wait, wait = wait, refused = true }
	end
end

local function rate_limited_result(base_url)
	return { error = "rate limited by " .. util.url_host(base_url), rate_limited = true }
end

local function parse_package_response(status, body, base_url)
	if not status then
		return { error = "malformed response (no http_code trailer)" }
	elseif status == 404 then
		return { error = "package not found", not_found = true }
	elseif status == 429 then
		return rate_limited_result(base_url)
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

-- The endpoint's rate window, or nil when none is known to be open.
local function open_window(base_url, now)
	local window = scheduler.windows[base_url]
	return window and now < window.reset_at and window or nil
end

local function record_rate(base_url, rate)
	local now = os.time()
	-- Both clocks count whole seconds, so the reset can be up to one later.
	local reset_at = now + rate.wait + 1
	local window = open_window(base_url, now)
	if not window then
		scheduler.windows[base_url] =
			{ remaining = rate.remaining, reset = rate.reset, reset_at = reset_at }
		return
	end
	if rate.reset < window.reset and not rate.refused then
		return -- a late answer from the window before
	end
	if rate.reset == window.reset or rate.refused then
		-- Answers arrive out of order; the count only falls within a window.
		window.remaining = math.min(window.remaining, rate.remaining)
	else
		window.remaining = rate.remaining
	end
	if rate.reset ~= window.reset then
		window.reset = math.max(window.reset, rate.reset)
		window.reset_at = math.max(window.reset_at, reset_at)
	end
end

-- Callbacks always run on the event loop, never inside the process callback.
local function schedule_delivery(waiters, result)
	vim.schedule(function()
		for _, waiter in ipairs(waiters) do
			waiter.callback(result)
		end
	end)
end

-- A failure that isn't definitive keeps the last good versions.
local function keep_last_good(result, prev)
	if prev and prev.versions and (#prev.versions > 0 or #(prev.retired or {}) > 0) then
		result.versions = prev.versions
		result.retired = prev.retired
		result.advisories = prev.advisories
	end
	return result
end

-- Tells each waiter, once, that `request` waits for the rate window. Waiters that
-- didn't ask to wait are answered with that and leave.
local function announce_wait(request)
	local prev = scheduler.cache[request.key]
	local result = prev and prev.not_found and prev
		or keep_last_good(rate_limited_result(request.opts.base_url), prev)
	local staying = {}
	for _, waiter in ipairs(request.waiters) do
		if waiter.on_rate_limited then
			staying[#staying + 1] = waiter
		end
		if not waiter.told then
			waiter.told = true
			local notify = waiter.on_rate_limited or waiter.callback
			vim.schedule(function()
				notify(result)
			end)
		end
	end
	request.waiters = staying
	request.untold = false
end

local function is_wanted(request)
	for _, waiter in ipairs(request.waiters) do
		if not waiter.is_wanted or waiter.is_wanted() then
			return true
		end
	end
	return false
end

local function spawn(request)
	local key, opts = request.key, request.opts
	local generation = scheduler.generation
	local settled = false
	scheduler.active = scheduler.active + 1

	local function deliver(result, rate)
		-- A process can report completion twice; one request releases one slot.
		if settled then
			return
		end
		settled = true
		if rate then
			record_rate(opts.base_url, rate)
		end
		result.time = os.time()
		if generation ~= scheduler.generation then
			-- Retired by clear_cache: answer the original waiters, touch no other state.
			schedule_delivery(request.waiters, result)
			return
		end
		scheduler.active = scheduler.active - 1
		if result.rate_limited then
			-- Not an answer: ask again, ahead of the rest, once the window resets.
			table.insert(scheduler.queue, 1, request)
			pump()
			return
		end
		if result.error and not result.not_found then
			keep_last_good(result, scheduler.cache[key])
		end
		scheduler.cache[key] = result
		scheduler.pending[key] = nil
		pump()
		schedule_delivery(request.waiters, result)
	end

	-- vim.system raises when curl can't be spawned; that must still settle the request.
	local command = curl_command(request.name, opts)
	local ok, err = pcall(vim.system, command, { text = true }, function(obj)
		if obj.code ~= 0 then
			deliver({ error = curl_error(obj.code, opts.base_url) })
			return
		end
		local head, body, status = split_response(obj.stdout or "")
		local parse_ok, result = pcall(parse_package_response, status, body, opts.base_url)
		deliver(parse_ok and result or { error = "invalid response" }, parse_rate(head, status))
	end)
	if not ok then
		deliver({ error = "could not run curl: " .. tostring(err) })
	end
end

-- Pump again at `at`, unless a timer already does so by then.
local function wake(at, now)
	if scheduler.wake_at and scheduler.wake_at <= at then
		return
	end
	scheduler.wake_at = at
	vim.defer_fn(function()
		if scheduler.wake_at == at then
			scheduler.wake_at = nil
		end
		pump()
	end, (at - now) * 1000)
end

-- Starts every queued request that has a slot and budget. Those on a spent window
-- are told, and stay queued until it resets; those nobody wants are dropped.
function pump()
	local now = os.time()
	local queue = scheduler.queue
	local next_reset
	local i = 1
	-- A spawn that fails pumps again before it returns, so `queue` may have shrunk.
	while i <= #queue do
		local request = queue[i]
		local window = open_window(request.opts.base_url, now)
		local spent = window and window.remaining <= 0
		if not spent and scheduler.active >= scheduler.max_concurrent then
			break
		end
		if spent and request.untold then
			announce_wait(request)
		end
		if not is_wanted(request) then
			table.remove(queue, i)
			scheduler.pending[request.key] = nil
		elseif spent then
			next_reset = math.min(next_reset or window.reset_at, window.reset_at)
			i = i + 1
		elseif window and window.remaining <= scheduler.active then
			-- The running requests may use up the rest; their answers will tell.
			i = i + 1
		else
			table.remove(queue, i)
			spawn(request)
		end
	end
	if next_reset then
		wake(next_reset, now)
	end
end

--- The package's last result, expired or not, else nil. Sends nothing.
function M.cached(name, base_url)
	return scheduler.cache[cache_key(name, base_url)]
end

--- Fetch package release info.
--- opts: core.api_opts() plus optional `force`, `on_rate_limited` and `is_wanted`.
--- `max_concurrent` sets the shared scheduler limit for every request from here
--- on, queued ones included.
--- callback receives { versions, retired, advisories, time } on success
--- (`versions` are the active releases, `retired` the retired ones, both newest
--- first; see parse_advisories), or { error, not_found?, time } on failure; a
--- transient failure also carries the last good result's lists. The callback
--- always runs on a later event-loop tick, cached or not.
---
--- Once the server's rate window is spent, nothing is sent until it resets. A
--- caller with `on_rate_limited` waits: that is called once, with the last good
--- result's lists plus `error` and `rate_limited`, or with an earlier 404, and
--- `callback` follows after the reset. Any other caller gets that same result
--- through `callback` at once. A queued request is dropped, unanswered, when every
--- caller's `is_wanted` returns false; it can run in a fast event context.
function M.get_package(name, opts, callback)
	local key = cache_key(name, opts.base_url)
	local waiter = {
		callback = callback,
		on_rate_limited = opts.on_rate_limited,
		is_wanted = opts.is_wanted,
	}
	scheduler.max_concurrent = opts.max_concurrent
	local cached = scheduler.cache[key]
	if not opts.force and fresh(cached, opts.ttl_seconds, opts.error_ttl_seconds) then
		schedule_delivery({ waiter }, cached)
	else
		local request = scheduler.pending[key]
		if not request then
			request = { key = key, name = name, opts = opts, waiters = {} }
			scheduler.pending[key] = request
			scheduler.queue[#scheduler.queue + 1] = request
		end
		request.waiters[#request.waiters + 1] = waiter
		request.untold = true
	end
	pump()
end

return M
