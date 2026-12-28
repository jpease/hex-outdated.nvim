local config = require("hex-outdated.config")
local util = require("hex-outdated.util")

local M = {}

-- All mutable request state:
--   cache      -- "base_url|name" -> package result (see get_package)
--   pending    -- "base_url|name" -> request, queued or in a batch:
--                 { key, name, opts, waiters, untold }. `untold` is set while a
--                 waiter may not have heard that the request is rate limited
--   queue      -- FIFO of requests waiting for a slot or for the rate window
--   batches    -- set of running curl processes, each with many transfers:
--                 { opts, requests (transfer number -> request, until answered),
--                 left (how many of those), slots (how many run at once), process,
--                 stopped, retired }. `retired` ones predate clear_cache: they
--                 answer their waiters but never touch the state that replaced
--                 theirs, and hold no slot
--   max_concurrent -- limit on the slots of all batches together
--   windows    -- base_url -> the server's rate window: { remaining, reset (its
--                 id: the server's epoch), reset_at (local time, when it is over) }
--   wake_at    -- when the armed timer pumps the queue again, if one is armed
--   pumping    -- whether a pump is due on the next tick
local scheduler = {
	cache = {},
	pending = {},
	queue = {},
	batches = {},
	max_concurrent = config.defaults.api.max_concurrent,
	windows = {},
	wake_at = nil,
	pumping = false,
}

-- Seconds to back off after a 429 that doesn't say when to come back.
local DEFAULT_BACKOFF = 60

-- Transfers per process, which keeps the command line below Windows' 32K limit.
local MAX_BATCH = 100

local pump

-- Pump on the next tick, so that everything requested in this one is batched.
local function schedule_pump()
	if not scheduler.pumping then
		scheduler.pumping = true
		vim.schedule(function()
			scheduler.pumping = false
			pump()
		end)
	end
end

local function cache_key(name, base_url)
	return base_url .. "|" .. name
end

--- Drop cached results and queued work. The concurrency limit is kept, and so are
--- the rate windows: the server still counts what was sent.
function M.clear_cache()
	scheduler.cache = {}
	scheduler.pending = {}
	scheduler.queue = {}
	for batch in pairs(scheduler.batches) do
		batch.retired = true
	end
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

-- One process for all `requests`, which share `opts`. Request i is transfer i - 1:
-- its response goes to `paths[i]`, and a "number exit-code status" line is written
-- as soon as it ends. Stderr carries those because curl buffers a piped stdout.
local function curl_command(requests, paths, opts, slots)
	local command = {
		"curl",
		"-sL",
		-- The rate headers; `-w '%header{}'` would need curl 7.84.
		"--include",
		-- Package names are literal; never expand `[a-z]`/`{a,b}` URL globs.
		"--globoff",
		"--parallel",
		"--parallel-max",
		tostring(slots),
		-- Applies to each transfer.
		"--max-time",
		string.format("%.15g", opts.timeout_ms / 1000),
		"-w",
		"%{stderr}%{urlnum} %{exitcode} %{http_code}\n",
	}
	if opts.base_url:find("^http://") then
		-- Without TLS to negotiate HTTP/2, curl would hold every transfer back until
		-- the first one's answer shows whether they can share its connection.
		command[#command + 1] = "--parallel-immediate"
	end
	for i, request in ipairs(requests) do
		command[#command + 1] = "-o"
		command[#command + 1] = paths[i]
		command[#command + 1] = string.format("%s/packages/%s", opts.base_url, request.name)
	end
	return command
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

-- Splits a response into its final header block (lowercased, "" without one) and
-- body. Redirects and proxies add blocks before it.
local function split_response(response)
	local head_start, body_start = 1, 1
	while true do
		local _, stop = response:find("^HTTP/.-\n\r?\n", body_start)
		if not stop then
			break
		end
		head_start, body_start = body_start, stop + 1
	end
	return response:sub(head_start, body_start - 1):lower(), response:sub(body_start)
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
	if status == 404 then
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

-- Reads and deletes a response file; "" when curl never created it.
local function take_file(path)
	local file = io.open(path, "rb")
	if not file then
		return ""
	end
	local content = file:read("*a")
	file:close()
	os.remove(path)
	return content or ""
end

-- Kills a batch that still has transfers to start. What it leaves unanswered is
-- queued again when the process exits.
local function stop_batch(batch)
	if not batch.stopped and batch.left > batch.slots then
		batch.stopped = true
		batch.process:kill("sigterm")
	end
end

-- Ends the batch's transfer `num` with `result`, which frees its slot unless
-- another transfer takes it. curl's exit can follow a report; only the first counts.
local function settle(batch, num, result)
	local request = batch.requests[num]
	if not request then
		return
	end
	batch.requests[num] = nil
	batch.left = batch.left - 1
	batch.slots = math.min(batch.slots, batch.left)
	if batch.left == 0 then
		scheduler.batches[batch] = nil
	end
	result.time = os.time()
	if batch.retired then
		schedule_delivery(request.waiters, result)
		return
	end
	if result.rate_limited then
		-- Not an answer: ask again, ahead of the rest, once the window resets.
		table.insert(scheduler.queue, 1, request)
	else
		if result.error and not result.not_found then
			keep_last_good(result, scheduler.cache[request.key])
		end
		scheduler.cache[request.key] = result
		scheduler.pending[request.key] = nil
		schedule_delivery(request.waiters, result)
	end
	schedule_pump()
end

local function any_wanted(batch)
	for _, request in pairs(batch.requests) do
		if is_wanted(request) then
			return true
		end
	end
	return false
end

-- Handles curl's report that the batch's transfer `num` ended.
local function finish_transfer(batch, num, path, code, status)
	local response = take_file(path)
	local base_url = batch.opts.base_url
	if code ~= 0 then
		settle(batch, num, { error = curl_error(code, base_url) })
	else
		local head, body = split_response(response)
		local rate = parse_rate(head, status)
		if rate then
			record_rate(base_url, rate)
		end
		local ok, result = pcall(parse_package_response, status, body, base_url)
		settle(batch, num, ok and result or { error = "invalid response" })
		if rate and rate.refused then
			stop_batch(batch)
		end
	end
	if not any_wanted(batch) then
		stop_batch(batch)
	end
end

local function spawn(requests, opts, slots)
	local count = #requests
	local batch = { opts = opts, requests = {}, left = count, slots = slots }
	local paths = {}
	for i, request in ipairs(requests) do
		batch.requests[i - 1] = request
		paths[i] = vim.fn.tempname()
	end
	scheduler.batches[batch] = true

	-- Ends every transfer without a report. Backwards, as each one queued again
	-- goes to the front.
	local function settle_rest(result)
		for i = count, 1, -1 do
			if batch.requests[i - 1] then
				os.remove(paths[i])
				settle(batch, i - 1, result())
			end
		end
	end

	local partial = ""
	local function on_stderr(_, data)
		partial = partial .. (data or "")
		local stop = 0
		for line, next_line in partial:gmatch("([^\n]*)\n()") do
			stop = next_line - 1
			local num, code, status = line:match("^(%d+) (%d+) (%d+)\r?$")
			num = tonumber(num)
			if num and batch.requests[num] then
				finish_transfer(batch, num, paths[num + 1], tonumber(code), tonumber(status))
			end
		end
		partial = partial:sub(stop + 1)
	end

	-- vim.system raises when curl can't be spawned; that must still settle the batch.
	local command = curl_command(requests, paths, opts, slots)
	local ok, process = pcall(
		vim.system,
		command,
		{ stdout = false, stderr = on_stderr },
		function()
			settle_rest(function()
				if batch.stopped then
					return rate_limited_result(opts.base_url)
				end
				return { error = "curl exited without a result (7.75 or newer is required)" }
			end)
		end
	)
	if ok then
		batch.process = process
	else
		settle_rest(function()
			return { error = "could not run curl: " .. tostring(process) }
		end)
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

-- Transfers the server may still count against the endpoint's window.
local function in_flight(base_url)
	local count = 0
	for batch in pairs(scheduler.batches) do
		if batch.opts.base_url == base_url then
			count = count + batch.left
		end
	end
	return count
end

-- How many of `count` queued requests to one endpoint to send now as one batch.
local function batch_size(count, base_url, now)
	local free, ending = scheduler.max_concurrent, 0
	for batch in pairs(scheduler.batches) do
		if not batch.retired then
			free = free - batch.slots
			-- Without transfers left to start, its slots are about to be free too.
			ending = ending + (batch.left == batch.slots and batch.slots or 0)
		end
	end
	local window = open_window(base_url, now)
	if not window then
		-- The answers will tell how many more the server takes.
		return math.min(count, free), free
	end
	-- The running requests may use up the rest; their answers will tell.
	count = math.min(count, window.remaining - in_flight(base_url), MAX_BATCH)
	-- Every batch opens a connection, so wait for a fair number of slots rather than
	-- start one for each that frees, and leave a share to those that free next.
	if count <= 0 or free < math.min(count, math.ceil(scheduler.max_concurrent / 2)) then
		return 0, free
	end
	local share = math.ceil(count * free / (free + ending))
	return math.min(count, math.max(share, free)), free
end

-- Sends one batch of queued requests that can share a process; false when none
-- can go out now.
local function send_batch(now)
	local groups, order = {}, {}
	for _, request in ipairs(scheduler.queue) do
		local opts = request.opts
		local id = opts.timeout_ms .. "|" .. opts.base_url
		if not groups[id] then
			groups[id] = { opts = opts }
			order[#order + 1] = groups[id]
		end
		table.insert(groups[id], request)
	end
	for _, group in ipairs(order) do
		local size, free = batch_size(#group, group.opts.base_url, now)
		if size > 0 then
			local requests, taken = {}, {}
			for i = 1, size do
				requests[i] = group[i]
				taken[group[i]] = true
			end
			local rest = {}
			for _, request in ipairs(scheduler.queue) do
				rest[#rest + 1] = not taken[request] and request or nil
			end
			scheduler.queue = rest
			spawn(requests, group.opts, math.min(size, free))
			return true
		end
	end
	return false
end

-- Sends every queued request that has a slot and budget. Those on a spent window
-- are told, and stay queued until it resets; those nobody wants are dropped.
function pump()
	local now = os.time()
	local kept = {}
	local next_reset
	for _, request in ipairs(scheduler.queue) do
		local window = open_window(request.opts.base_url, now)
		local spent = window and window.remaining <= 0
		if spent and request.untold then
			announce_wait(request)
		end
		if is_wanted(request) then
			kept[#kept + 1] = request
			if spent then
				next_reset = math.min(next_reset or window.reset_at, window.reset_at)
			end
		else
			scheduler.pending[request.key] = nil
		end
	end
	scheduler.queue = kept
	while send_batch(now) do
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
--- through `callback` at once. Requests made in one tick to one endpoint share a
--- curl process, and so its connection. A queued request is dropped, unanswered, when every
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
		-- Told from here, not from the pump, a caller hears of the wait before
		-- anything it schedules after this call runs.
		local window = open_window(opts.base_url, os.time())
		if window and window.remaining <= 0 then
			announce_wait(request)
		end
	end
	schedule_pump()
end

return M
