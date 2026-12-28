local config = require("hex-outdated.config")
local fake_vim = require("spec.helpers.fake_vim")
local api = require("hex-outdated.hex_api")

local OK_DATA = { releases = { { version = "1.0.0" } }, latest_stable_version = "1.0.0" }

-- `spawns` records every transfer curl is asked for, `processes` every curl
-- process; `fail_for[name]` makes the spawn of a process with that package raise.
-- `decode` is what `vim.json.decode` does with a 200 body.
local fake, restore_vim
local spawns, processes
local fail_for
local decode
-- `now` is what `os.time` returns; `timers` records every `vim.defer_fn`. Rate
-- windows outlive clear_cache, so each test starts a day after the last.
local real_time = os.time
local now = 1798440000
local timers
-- What `vim.schedule` holds back after defer_schedule(); it runs at once otherwise.
local scheduled

local function defer_schedule()
	fake.schedule = function(fn)
		scheduled[#scheduled + 1] = fn
	end
end

local function next_tick()
	while #scheduled > 0 do
		table.remove(scheduled, 1)()
	end
end

before_each(function()
	now = now + 86400
	timers, scheduled = {}, {}
	os.time = function() -- luacheck: ignore 122
		return now
	end
	spawns, processes = {}, {}
	fail_for = {}
	decode = function()
		return OK_DATA
	end
	fake, restore_vim = fake_vim.install({
		fn = { tempname = os.tmpname },
		system = function(cmd, o, on_exit)
			local process = { cmd = cmd, running = 0, stderr = o.stderr, on_exit = on_exit }
			processes[#processes + 1] = process
			local failed = false
			for i, arg in ipairs(cmd) do
				local name = arg:match("/packages/(.+)$")
				if name then
					spawns[#spawns + 1] = {
						cmd = cmd,
						name = name,
						num = process.running,
						path = cmd[i - 1],
						process = process,
					}
					process.running = process.running + 1
					failed = failed or fail_for[name]
				end
			end
			if failed then
				error("ENOENT: curl not found")
			end
			return {
				kill = function()
					process.killed = true
				end,
			}
		end,
		json = {
			decode = function(body)
				return decode(body)
			end,
		},
		defer_fn = function(callback, ms)
			timers[#timers + 1] = { at = now + ms / 1000, callback = callback }
		end,
	})
	api.clear_cache()
end)

after_each(function()
	-- The module tracks running processes, its due pump and its armed timer, so end
	-- them all, with nothing left to send.
	api.clear_cache()
	for _, process in ipairs(processes) do
		process.on_exit({ code = 0 })
	end
	next_tick()
	for _, timer in ipairs(timers) do
		timer.callback()
	end
	next_tick()
	for _, spawn in ipairs(spawns) do
		os.remove(spawn.path)
	end
	os.time = real_time -- luacheck: ignore 122
	restore_vim()
end)

local function opts(extra)
	local d = config.defaults
	local o = {
		base_url = d.api.base_url,
		timeout_ms = d.api.timeout_ms,
		max_concurrent = d.api.max_concurrent,
		ttl_seconds = d.cache.ttl_seconds,
		error_ttl_seconds = d.cache.error_ttl_seconds,
	}
	for k, v in pairs(extra or {}) do
		o[k] = v
	end
	return o
end

-- Finish transfer `i` as curl does: the response goes to its file, then a report
-- to stderr; the process exits after its last one. `obj` holds the transfer's exit
-- `code` and, as `stdout`, the response followed by a line with its status.
local function complete(i, obj)
	obj = obj or { code = 0, stdout = "body\n200" }
	local spawn = spawns[i]
	local process = spawn.process
	local response, status = (obj.stdout or ""):match("^(.*)\n(%d+)$")
	local file = assert(io.open(spawn.path, "wb"))
	file:write(response or obj.stdout or "")
	file:close()
	process.stderr(nil, ("%d %d %s\n"):format(spawn.num, obj.code, status or "000"))
	process.running = process.running - 1
	if process.running <= 0 then
		process.on_exit({ code = obj.code })
	end
end

local function complete_last(obj)
	complete(#spawns, obj)
end

-- Fetch one package and complete its request with `obj`; returns the result.
local function fetch(obj, extra)
	local result
	api.get_package("pkg", opts(extra), function(r)
		result = r
	end)
	complete_last(obj)
	return result
end

describe("hex_api request", function()
	it("runs curl against the configured endpoint and timeout", function()
		fetch(nil, { base_url = "https://example.test/api", timeout_ms = 5200 })
		assert.are.same({
			"curl",
			"-sL",
			"--include",
			"--globoff",
			"--parallel",
			"--parallel-max",
			"1",
			"--max-time",
			"5.2",
			"-w",
			"%{stderr}%{urlnum} %{exitcode} %{http_code}\n",
			"-o",
			spawns[1].path,
			"https://example.test/api/packages/pkg",
		}, spawns[1].cmd)
	end)

	it("delivers callbacks through vim.schedule, not inside the process callback", function()
		defer_schedule()
		local result
		api.get_package("pkg", opts(), function(r)
			result = r
		end)
		next_tick()
		complete_last()
		assert.is_nil(result)
		next_tick()
		assert.are.same({ "1.0.0" }, result.versions)
	end)
end)

describe("hex_api response handling", function()
	it("returns the versions of well-formed releases, newest first", function()
		decode = function(body)
			assert.are.equal('{"ok":true}', body)
			return {
				releases = { { version = "1.7.14" }, { other = "ignored" }, { version = "1.6.16" } },
			}
		end
		local result = fetch({ code = 0, stdout = '{"ok":true}\n200' })
		assert.are.same({ "1.7.14", "1.6.16" }, result.versions)
		assert.are.same({}, result.retired)
		assert.is_nil(result.error)
	end)

	it("merges advisories listed under several ids and skips unusable ones", function()
		decode = function()
			return {
				releases = { { version = "1.0.0" } },
				security_advisories = {
					{
						id = "EEF-1",
						aliases = { "CVE-1", "GHSA-1" },
						summary = "DoS",
						html_url = "https://osv.dev/EEF-1",
						cvss_rating = "medium",
						affected = { "< 1.1.0" },
					},
					{ id = "GHSA-1", aliases = { "CVE-1" }, affected = { "== 1.2.0" } },
					{
						id = "EEF-2",
						withdrawn_at = "2026-01-01T00:00:00Z",
						affected = { "< 9.0.0" },
					},
					{ id = "EEF-3", aliases = false, summary = 5, affected = { 1, "< 0.5.0" } },
					{ affected = { "< 9.0.0" } },
					"junk",
				},
			}
		end
		local result = fetch()
		assert.are.same({ "1.0.0" }, result.versions)
		assert.are.same({
			{
				id = "EEF-1",
				summary = "DoS",
				url = "https://osv.dev/EEF-1",
				rating = "medium",
				affected = { "< 1.1.0", "== 1.2.0" },
			},
			{ id = "EEF-3", affected = { "< 0.5.0" } },
		}, result.advisories)
	end)

	it("treats a non-list security_advisories as none", function()
		decode = function()
			return { releases = { { version = "1.0.0" } }, security_advisories = "none" }
		end
		assert.are.same({}, fetch().advisories)
	end)

	it("reports retired releases separately from active ones", function()
		decode = function()
			return {
				releases = { { version = "2.0.0" }, { version = "1.9.0" }, { version = "1.8.0" } },
				retirements = { ["2.0.0"] = { reason = "invalid" } },
			}
		end
		local result = fetch()
		assert.are.same({ "1.9.0", "1.8.0" }, result.versions)
		assert.are.same({ "2.0.0" }, result.retired)
	end)

	it("reads the body after the headers of every response in a redirect chain", function()
		local bodies = {}
		decode = function(body)
			bodies[#bodies + 1] = body
			return OK_DATA
		end
		fetch({
			code = 0,
			stdout = "HTTP/1.1 301 Moved\nlocation: /x\n\nHTTP/2 200 \ndate: x\n\n{\n\n}\n200",
		})
		api.clear_cache()
		fetch({ code = 0, stdout = "HTTP/2 200 \r\ndate: x\r\n\r\n{}\n200" })
		assert.are.same({ "{\n\n}", "{}" }, bodies)
	end)

	it("names the configured host when it cannot be resolved or reached", function()
		for _, code in ipairs({ 6, 7 }) do
			api.clear_cache()
			local result = fetch(
				{ code = code },
				{ base_url = "https://mirror.test/api", force = true }
			)
			assert.is_truthy(result.error:find("mirror.test", 1, true))
			assert.is_nil(result.error:find("hex.pm", 1, true))
		end
	end)

	it("keeps an unmapped curl exit code in the error", function()
		assert.is_truthy(fetch({ code = 35 }).error:find("35", 1, true))
	end)

	it("marks a 404 as not found and other failures as plain errors", function()
		local missing = fetch({ code = 0, stdout = "{}\n404" })
		assert.is_truthy(missing.error)
		assert.is_true(missing.not_found)

		for _, stdout in ipairs({ "{}\n503", "{}" }) do
			api.clear_cache()
			local failed = fetch({ code = 0, stdout = stdout })
			assert.is_truthy(failed.error)
			assert.is_nil(failed.not_found)
			assert.is_nil(failed.versions)
		end
	end)

	local malformed = {
		["undecodable JSON"] = function()
			error("bad json")
		end,
		["a non-table body"] = function()
			return "not a table"
		end,
		["a non-table releases field"] = function()
			return { releases = "not a table" }
		end,
		["a non-table release entry"] = function()
			return { releases = { 1 } }
		end,
		["a non-string release version"] = function()
			return { releases = { { version = 42 } } }
		end,
	}
	for label, decoder in pairs(malformed) do
		it("reports an error for " .. label, function()
			decode = decoder
			local result = fetch()
			assert.is_truthy(result.error)
			assert.is_nil(result.versions)
		end)
	end
end)

describe("hex_api in-flight coalescing", function()
	it("spawns one process for concurrent fetches of the same package", function()
		local results = {}
		local function collect(r)
			results[#results + 1] = r
		end
		api.get_package("jason", opts(), collect)
		api.get_package("jason", opts(), collect)

		assert.are.equal(1, #spawns)
		assert.are.equal(0, #results)

		complete_last()

		assert.are.equal(2, #results)
		assert.are.equal(results[1], results[2])
		assert.are.same({ "1.0.0" }, results[1].versions)
	end)

	it("serves a later fetch from cache without spawning again", function()
		api.get_package("jason", opts(), function() end)
		complete_last()

		local cached
		api.get_package("jason", opts(), function(r)
			cached = r
		end)

		assert.are.equal(1, #spawns)
		assert.are.same({ "1.0.0" }, cached.versions)
	end)

	it("spawns again for a forced fetch once the previous request finished", function()
		api.get_package("jason", opts(), function() end)
		complete_last()
		api.get_package("jason", opts({ force = true }), function() end)
		assert.are.equal(2, #spawns)
	end)

	it("makes separate requests for the same package on different endpoints", function()
		local results = {}
		for _, base_url in ipairs({ "https://one.test/api", "https://two.test/api" }) do
			api.get_package("demo", opts({ base_url = base_url }), function(r)
				results[#results + 1] = r
			end)
			complete_last()
		end

		assert.are.equal(2, #spawns)
		assert.are.equal(2, #results)
	end)

	it("keeps last-known-good versions when a refetch fails transiently", function()
		api.get_package("jason", opts(), function() end)
		complete_last()

		local res
		api.get_package("jason", opts({ force = true }), function(r)
			res = r
		end)
		complete_last({ code = 0, stdout = "{}\n503" })

		assert.is_truthy(res.error)
		assert.are.same({ "1.0.0" }, res.versions)
		assert.are.same({}, res.retired)
	end)

	it("does not keep old versions for a definitive 404", function()
		api.get_package("jason", opts(), function() end)
		complete_last()

		local res
		api.get_package("jason", opts({ force = true }), function(r)
			res = r
		end)
		complete_last({ code = 0, stdout = "{}\n404" })

		assert.is_true(res.not_found)
		assert.is_nil(res.versions)
	end)
end)

describe("hex_api concurrency cap", function()
	local capped = { max_concurrent = 1 }

	it("queues fetches beyond the cap and drains them on completion", function()
		api.get_package("a", opts(capped), function() end)
		api.get_package("b", opts(capped), function() end)
		assert.are.equal(1, #spawns)

		complete(1)
		assert.are.equal(2, #spawns)
	end)

	it("drains the queue after a malformed response ahead of it", function()
		decode = function()
			return { releases = { 1 } }
		end
		local result_a
		api.get_package("a", opts(capped), function(r)
			result_a = r
		end)
		api.get_package("b", opts(capped), function() end)

		complete(1)

		assert.are.equal(2, #spawns)
		assert.is_truthy(result_a.error)
	end)

	it("keeps draining when a queued spawn fails", function()
		fail_for = { b = true }
		local results = {}
		for _, name in ipairs({ "a", "b", "c" }) do
			api.get_package(name, opts(capped), function(r)
				results[name] = r
			end)
		end
		assert.are.equal(1, #spawns)

		complete(1)

		assert.are.equal(3, #spawns)
		assert.are.equal("b", spawns[2].name)
		assert.are.equal("c", spawns[3].name)
		assert.is_truthy(results.b.error)
		assert.is_nil(results.c)

		complete(3)
		assert.is_truthy(results.c)

		api.get_package("d", opts(capped), function() end)
		assert.are.equal(4, #spawns)
	end)

	it("releases one slot for a duplicate completion", function()
		api.get_package("a", opts(capped), function() end)
		complete(1)
		complete(1)

		api.get_package("b", opts(capped), function() end)
		api.get_package("c", opts(capped), function() end)

		assert.are.equal(2, #spawns)
	end)

	it("drains queued work when the limit is raised", function()
		api.get_package("a", opts(capped), function() end)
		api.get_package("b", opts(capped), function() end)
		assert.are.equal(1, #spawns)

		api.get_package("c", opts({ max_concurrent = 3 }), function() end)

		assert.are.equal(3, #spawns)
		assert.are.equal("b", spawns[2].name)
		assert.are.equal("c", spawns[3].name)
	end)
end)

describe("hex_api batching", function()
	local results

	before_each(function()
		results = {}
		defer_schedule()
	end)

	-- Request packages `first` to `last`, all in one tick.
	local function request(first, last, extra)
		for i = first, last do
			api.get_package("p" .. i, opts(extra), function(r)
				results[i] = r
			end)
		end
		next_tick()
	end

	-- A 200 (or `status`) leaving `remaining` requests in the window.
	local function answer(i, remaining, status)
		complete(i, {
			code = 0,
			stdout = table.concat({
				"HTTP/2 " .. (status or 200),
				os.date("!date: %a, %d %b %Y %H:%M:%S GMT", now),
				"x-ratelimit-remaining: " .. remaining,
				"x-ratelimit-reset: " .. now + 30,
				"",
				"{}",
				tostring(status or 200),
			}, "\n"),
		})
		next_tick()
	end

	local function width(process)
		return table.concat(process.cmd, " "):match("%-%-parallel%-max (%d+)")
	end

	it("fetches the packages of one tick with one process", function()
		request(1, 8)
		assert.are.equal(1, #processes)
		assert.are.equal(8, #spawns)
		assert.are.equal("8", width(processes[1]))
	end)

	it("sends requests that can't share options with separate processes", function()
		api.get_package("a", opts(), function() end)
		api.get_package("b", opts({ base_url = "https://mirror.test/api" }), function() end)
		api.get_package("c", opts(), function() end)
		next_tick()
		assert.are.equal(2, #processes)
		assert.are.equal(processes[1], spawns[2].process)
		assert.are.equal("c", spawns[2].name)
	end)

	it("does not hold transfers to a plain http host for the first answer", function()
		request(1, 2, { base_url = "http://mirror.test/api" })
		request(3, 4)
		local function immediate(process)
			return table.concat(process.cmd, " "):find("--parallel-immediate", 1, true) ~= nil
		end
		assert.is_true(immediate(processes[1]))
		assert.is_false(immediate(processes[2]))
	end)

	it("delivers each answer while other transfers are still running", function()
		request(1, 3)
		complete(2)
		next_tick()
		assert.are.same({ "1.0.0" }, results[2].versions)
		assert.is_nil(results[1])
		assert.is_nil(results[3])
	end)

	it("reads reports however they are split into chunks", function()
		request(1, 2)
		local stderr = processes[1].stderr
		for _, chunk in ipairs({ "1", " 6 0", "00\r\n0 ", "28 000\n" }) do
			stderr(nil, chunk)
		end
		stderr(nil, nil)
		next_tick()
		assert.are.equal("request timed out", results[1].error)
		assert.are.equal("could not resolve hex.pm", results[2].error)
	end)

	it("keeps one transfer's failure from the others", function()
		request(1, 3)
		complete(1, { code = 28 })
		complete(2, { code = 0, stdout = "{}\n404" })
		complete(3)
		next_tick()
		assert.are.equal("request timed out", results[1].error)
		assert.is_true(results[2].not_found)
		assert.are.same({ "1.0.0" }, results[3].versions)
	end)

	it("fails the transfers curl exits without reporting, naming the version", function()
		request(1, 2)
		processes[1].on_exit({ code = 2 })
		next_tick()
		assert.is_truthy(results[1].error:find("7.75", 1, true))
		assert.is_truthy(results[2].error)

		request(1, 2, { force = true })
		assert.are.equal(2, #processes)
	end)

	it("deletes every response file", function()
		request(1, 2)
		complete(1)
		processes[1].on_exit({ code = 2 })
		for _, spawn in ipairs(spawns) do
			assert.is_nil(io.open(spawn.path))
		end
	end)

	it("learns the budget from a first batch, then batches the rest", function()
		request(1, 60)
		assert.are.equal(8, #spawns)
		for i = 1, 8 do
			answer(i, 100 - i)
		end
		for i = 9, 60 do
			assert.is_truthy(spawns[i], i .. " was not sent")
			answer(i, 100 - i)
		end
		assert.are.equal(60, #spawns)
		assert.are.equal(3, #processes)
	end)

	it("does not wait for a slow package to fetch the rest", function()
		request(1, 60)
		for i = 2, 8 do
			answer(i, 100 - i)
		end
		local i = 9
		while spawns[i] do
			answer(i, 100 - i)
			i = i + 1
		end
		assert.are.equal(60, #spawns)
		assert.is_nil(results[1])
	end)

	it("never runs more transfers at once than max_concurrent", function()
		request(1, 60)
		for i = 1, 60 do
			local running = 0
			for _, process in ipairs(processes) do
				running = running + math.min(process.running, tonumber(width(process)))
			end
			assert.is_true(running <= 8, running .. " running")
			answer(i, 100 - i)
		end
	end)

	it("counts transfers curl has not started against what remains", function()
		request(1, 1)
		answer(1, 20)
		request(2, 60)
		assert.are.equal(21, #spawns)
		request(61, 70)
		assert.are.equal(21, #spawns)
	end)

	it("counts transfers from before clear_cache against what remains", function()
		request(1, 1)
		answer(1, 20)
		request(2, 16)
		api.clear_cache()
		request(20, 40)
		assert.are.equal(21, #spawns)
	end)

	it("stops a batch the server refuses and asks again after the reset", function()
		request(1, 1)
		answer(1, 50)
		request(2, 21)
		assert.are.equal(2, #processes)
		answer(2, 0, 429)
		assert.is_true(processes[2].killed)
		processes[2].on_exit({ code = 0, signal = 15 })
		next_tick()
		assert.is_true(results[3].rate_limited)
		assert.are.equal(21, #spawns)

		-- Callers that don't wait got their answer; one that does is asked for again.
		request(30, 30)
		assert.are.equal(21, #spawns)
	end)

	it("re-sends what a stopped batch left, in order", function()
		request(1, 1)
		answer(1, 50)
		request(2, 21, { on_rate_limited = function() end })
		answer(2, 0, 429)
		processes[2].on_exit({ code = 0, signal = 15 })
		now = now + 60
		timers[1].callback()
		next_tick()
		assert.are.equal(29, #spawns)
		assert.are.equal("p3", spawns[22].name)
		assert.are.equal("p4", spawns[23].name)
		complete(22)
		next_tick()
		assert.are.same({ "1.0.0" }, results[3].versions)
	end)

	it("stops a batch once nobody wants what is left of it", function()
		request(1, 1)
		answer(1, 50)
		local wanted = true
		request(2, 21, {
			is_wanted = function()
				return wanted
			end,
		})
		answer(2, 49)
		assert.is_nil(processes[2].killed)
		wanted = false
		answer(3, 48)
		assert.is_true(processes[2].killed)
		processes[2].on_exit({ code = 0, signal = 15 })
		next_tick()
		assert.are.equal(21, #spawns)
		assert.is_nil(results[10])
	end)
end)

describe("hex_api negative caching", function()
	local function fail(extra)
		api.get_package("jason", opts(extra), function() end)
		complete_last({ code = 0, stdout = "{}\n503" })
	end

	it("serves a recent failure from cache instead of re-spawning", function()
		fail({ error_ttl_seconds = 60 })
		local res
		api.get_package("jason", opts({ error_ttl_seconds = 60 }), function(r)
			res = r
		end)

		assert.are.equal(1, #spawns)
		assert.is_truthy(res.error)
	end)

	it("re-spawns when negative caching is disabled", function()
		fail({ error_ttl_seconds = 0 })
		fail({ error_ttl_seconds = 0 })

		assert.are.equal(2, #spawns)
	end)
end)

describe("hex_api spawn failure", function()
	before_each(function()
		fail_for = { jason = true }
	end)

	it("delivers an error to the callback instead of raising", function()
		local result
		api.get_package("jason", opts(), function(r)
			result = r
		end)
		assert.is_truthy(result.error)
	end)

	it("clears the in-flight entry so a forced retry spawns again", function()
		api.get_package("jason", opts(), function() end)
		local retried
		api.get_package("jason", opts({ force = true }), function(r)
			retried = r
		end)

		assert.are.equal(2, #spawns)
		assert.is_truthy(retried.error)
	end)
end)

describe("hex_api clear_cache while requests are running", function()
	it("does not raise when a request completes after the reset", function()
		api.get_package("a", opts(), function() end)
		api.clear_cache()
		assert.has_no.errors(function()
			complete(1)
		end)
	end)

	it("ignores a malformed late completion", function()
		decode = function()
			return { releases = { 1 } }
		end
		api.get_package("a", opts({ max_concurrent = 1 }), function() end)
		api.clear_cache()
		assert.has_no.errors(function()
			complete(1)
		end)
	end)

	it("keeps the concurrency cap intact after a late completion", function()
		api.get_package("a", opts({ max_concurrent = 1 }), function() end)
		api.clear_cache()
		complete(1)

		api.get_package("b", opts({ max_concurrent = 1 }), function() end)
		api.get_package("c", opts({ max_concurrent = 1 }), function() end)

		assert.are.equal(2, #spawns)
	end)

	it("does not repopulate the cleared cache from a late completion", function()
		api.get_package("a", opts(), function() end)
		api.clear_cache()
		complete(1)

		api.get_package("a", opts(), function() end)

		assert.are.equal(2, #spawns)
	end)

	it("delivers results to callbacks registered before the reset", function()
		local result
		api.get_package("a", opts(), function(r)
			result = r
		end)
		api.clear_cache()
		complete(1)

		assert.are.same({ "1.0.0" }, result.versions)
	end)

	it("discards queued work without stalling later requests", function()
		api.get_package("a", opts({ max_concurrent = 1 }), function() end)
		api.get_package("b", opts({ max_concurrent = 1 }), function() end)
		assert.are.equal(1, #spawns)

		api.clear_cache()

		api.get_package("c", opts({ max_concurrent = 1 }), function() end)
		assert.are.equal(2, #spawns)

		complete(1)
		assert.are.equal(2, #spawns)
	end)
end)

describe("hex_api rate limit", function()
	-- A response sent now, `wait` seconds before the server's window resets. The
	-- server's clock is `skew` seconds ahead of the local one.
	local function response(status, remaining, wait, skew)
		local server = now + (skew or 0)
		return {
			code = 0,
			stdout = table.concat({
				"HTTP/2 " .. status .. " ",
				os.date("!Date: %a, %d %b %Y %H:%M:%S GMT", server),
				"X-RateLimit-Remaining: " .. remaining,
				"X-RateLimit-Reset: " .. server + wait,
				"",
				"{}",
				tostring(status),
			}, "\n"),
		}
	end

	-- Request `name` as a caller that waits the window out; returns the notices
	-- and results it received.
	local function request(name, extra)
		local seen = { waits = {}, results = {} }
		local o = opts(extra)
		o.on_rate_limited = function(r)
			seen.waits[#seen.waits + 1] = r
		end
		api.get_package(name, o, function(r)
			seen.results[#seen.results + 1] = r
		end)
		return seen
	end

	local function advance(seconds)
		now = now + seconds
		local due = timers
		timers = {}
		for _, timer in ipairs(due) do
			if timer.at <= now then
				timer.callback()
			else
				timers[#timers + 1] = timer
			end
		end
	end

	it("sends nothing once the budget is spent, until the window resets", function()
		request("a")
		complete(1, response(200, 0, 30))
		local b = request("b")
		assert.are.equal(1, #spawns)
		assert.are.equal("rate limited by hex.pm", b.waits[1].error)
		assert.is_true(b.waits[1].rate_limited)

		advance(29)
		request("c")
		assert.are.equal(1, #spawns)

		advance(2)
		assert.are.equal(3, #spawns)
		complete(2, response(200, 98, 59))
		assert.are.same({ "1.0.0" }, b.results[1].versions)
		assert.are.equal(1, #b.waits)
	end)

	it("measures the wait on the server's clock", function()
		for _, skew in ipairs({ -7200, 7200 }) do
			local before = #spawns
			request("a", { force = true })
			complete_last(response(200, 0, 30, skew))
			request("b", { force = true })
			advance(29)
			assert.are.equal(before + 1, #spawns)
			advance(2)
			assert.are.equal(before + 2, #spawns)
			complete_last(response(200, 98, 59, skew))
			now = now + 3600
		end
	end)

	it("counts running requests against what remains", function()
		request("a")
		complete(1, response(200, 2, 30))
		for _, name in ipairs({ "b", "c", "d" }) do
			request(name)
		end
		assert.are.equal(3, #spawns)
		-- Out of order: the higher count is the older one.
		complete(3, response(200, 0, 30))
		complete(2, response(200, 1, 30))
		assert.are.equal(3, #spawns)
		advance(31)
		assert.are.equal(4, #spawns)
	end)

	it("retries a refused request instead of reporting or caching the 429", function()
		local a = request("a")
		complete(1, response(429, 0, 30))
		assert.are.equal(1, #a.waits)
		assert.are.equal(0, #a.results)

		advance(31)
		assert.are.equal(2, #spawns)
		complete(2, response(200, 99, 59))
		assert.are.same({ "1.0.0" }, a.results[1].versions)
		assert.is_nil(a.results[1].error)
	end)

	it("waits Retry-After, else a minute, after a 429 without rate headers", function()
		for headers, wait in pairs({ [""] = 60, ["HTTP/1.1 429 X\nRetry-After: 5\n\n"] = 5 }) do
			local before = #spawns
			request("a", { force = true })
			complete_last({ code = 0, stdout = headers .. "{}\n429" })
			advance(wait - 1)
			assert.are.equal(before + 1, #spawns)
			advance(2)
			assert.are.equal(before + 2, #spawns)
			complete_last()
		end
	end)

	it("hands the last good versions to a caller that starts waiting", function()
		request("a")
		complete(1, response(200, 0, 30))
		local waiting = request("a", { force = true }).waits[1]
		assert.are.same({ "1.0.0" }, waiting.versions)
		assert.is_truthy(waiting.error)
	end)

	it("keeps a 404 for a caller that starts waiting", function()
		request("a")
		complete(1, response(404, 0, 30))
		assert.is_true(request("a", { force = true }).waits[1].not_found)
	end)

	it("answers a caller that does not wait at once and sends nothing for it", function()
		request("a")
		complete(1, response(200, 0, 30))
		local result
		api.get_package("b", opts(), function(r)
			result = r
		end)
		assert.is_true(result.rate_limited)
		advance(31)
		assert.are.equal(1, #spawns)
	end)

	it("drops a queued request nobody wants any more", function()
		request("a")
		complete(1, response(200, 0, 30))
		local wanted = true
		local b = request("b", {
			is_wanted = function()
				return wanted
			end,
		})
		wanted = false
		advance(31)
		assert.are.equal(1, #spawns)
		assert.are.equal(0, #b.results)

		request("b")
		assert.are.equal(2, #spawns)
	end)

	it("does not hold back another endpoint", function()
		request("a")
		complete(1, response(200, 0, 30))
		request("b")
		request("b", { base_url = "https://mirror.test/api" })
		assert.are.equal(2, #spawns)
		assert.is_truthy(spawns[2].cmd[#spawns[2].cmd]:find("mirror.test", 1, true))
	end)

	it("keeps the spent budget but not the queue across clear_cache", function()
		request("a")
		complete(1, response(200, 0, 30))
		request("b")
		api.clear_cache()
		request("c")
		assert.are.equal(1, #spawns)
		advance(31)
		assert.are.equal(2, #spawns)
		assert.are.equal("c", spawns[2].name)
	end)

	it("answers a refused request from before clear_cache without retrying it", function()
		local a = request("a")
		api.clear_cache()
		complete(1, response(429, 0, 30))
		assert.is_truthy(a.results[1].error)
		advance(31)
		assert.are.equal(1, #spawns)
	end)
end)
