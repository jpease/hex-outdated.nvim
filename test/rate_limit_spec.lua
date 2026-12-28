-- Hex's request budget and re-fetching end to end, with `curl`, the clock and
-- timers simulated.
local actions = require("hex-outdated.actions")
local hex_api = require("hex-outdated.hex_api")
local config = require("hex-outdated.config")
local core = require("hex-outdated.core")
local parser = require("hex-outdated.parser")

local WINDOW = 60
-- Each simulation starts long after the last one's rate window closed.
local epoch = 1798440000

-- Run `fn(sim)` against a server allowing `limit` requests per window, `used` of
-- which another client has already spent in the first one.
local function simulate(limit, used, fn)
	epoch = epoch + 86400
	-- The server publishes `releases`; while `held` is a list, answers
	-- collect there until `sim.release()`.
	local sim = { now = epoch + 15, count = used, sent = 0, refused = 0, releases = { "1.0.0" } }
	local timers = {}
	local system, defer_fn, time = vim.system, vim.defer_fn, os.time

	os.time = function() -- luacheck: ignore 122
		return sim.now
	end
	vim.defer_fn = function(callback, ms)
		timers[#timers + 1] = { at = sim.now + ms / 1000, callback = callback }
	end
	-- Answer the request curl sends now; returns what it writes to the `-o` file
	-- and the status.
	local function respond()
		sim.sent = sim.sent + 1
		sim.count = sim.count + 1
		local allowed = sim.count <= limit
		sim.refused = sim.refused + (allowed and 0 or 1)
		local response = table.concat({
			allowed and "HTTP/2 200 " or "HTTP/2 429 ",
			os.date("!date: %a, %d %b %Y %H:%M:%S GMT", sim.now),
			"x-ratelimit-remaining: " .. math.max(limit - sim.count, 0),
			"x-ratelimit-reset: " .. (math.floor(sim.now / WINDOW) + 1) * WINDOW,
			"",
			allowed
					and '{"releases":[{"version":"' .. table.concat(sim.releases, '"},{"version":"') .. '"}]}'
				or "{}",
		}, "\n")
		return response, allowed and 200 or 429
	end
	-- One curl process: `--parallel-max` transfers run at once, and each that ends
	-- starts the next.
	vim.system = function(cmd, opts, on_exit)
		local paths, width = {}, nil
		for i, arg in ipairs(cmd) do
			if arg == "-o" then
				paths[#paths + 1] = cmd[i + 1]
			elseif arg == "--parallel-max" then
				width = tonumber(cmd[i + 1])
			end
		end
		local started, running, killed = 0, 0, false
		local function start()
			if started == #paths then
				return
			end
			local num = started
			started, running = started + 1, running + 1
			local response, status = respond()
			local function answer()
				if killed then
					return
				end
				vim.fn.writefile(vim.split(response, "\n"), paths[num + 1], "b")
				opts.stderr(nil, ("%d 0 %d\n"):format(num, status))
				running = running - 1
				start()
				if running == 0 then
					on_exit({ code = 0 })
				end
			end
			if sim.held then
				sim.held[#sim.held + 1] = answer
			else
				vim.schedule(answer)
			end
		end
		for _ = 1, width do
			start()
		end
		return {
			kill = function()
				killed = true
				vim.schedule(function()
					on_exit({ code = 0, signal = 15 })
				end)
			end,
		}
	end

	function sim.release()
		local held = sim.held
		sim.held = nil
		for _, answer in ipairs(held) do
			answer()
		end
		sim.settle()
	end

	-- Let everything already scheduled, and what that schedules, run.
	function sim.settle()
		local sent
		repeat
			sent = sim.sent
			vim.wait(20)
		until sent == sim.sent
	end

	function sim.advance(seconds)
		for _ = 1, seconds do
			sim.now = sim.now + 1
			if sim.now % WINDOW == 0 then
				sim.count = 0
			end
			local due = timers
			timers = {}
			for _, timer in ipairs(due) do
				if timer.at <= sim.now then
					timer.callback()
				else
					timers[#timers + 1] = timer
				end
			end
		end
		sim.settle()
	end

	hex_api.clear_cache()
	config.setup({ api = { base_url = "https://sim.test/api" } })
	local ok, err = pcall(fn, sim)
	-- The module tracks its armed timer, so fire it, with nothing left to send.
	hex_api.clear_cache()
	for _, timer in ipairs(timers) do
		timer.callback()
	end
	vim.system, vim.defer_fn, os.time = system, defer_fn, time -- luacheck: ignore 122
	config.setup({})
	if not ok then
		error(err, 0)
	end
end

-- A buffer with `count` deps.
local function mix_buf(count)
	local lines = { "defp deps do", "  [" }
	for i = 1, count do
		lines[#lines + 1] = string.format('    {:dep_%d, "~> 1.0"},', i)
	end
	lines[#lines] = lines[#lines]:gsub(",$", "")
	lines[#lines + 1] = "  ]"
	lines[#lines + 1] = "end"
	local buf = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	eq(count, #parser.parse_buffer(buf), "premise: every dep is parsed")
	return buf
end

-- Inline text -> number of rows showing it.
local function drawn(buf)
	local ns = vim.api.nvim_get_namespaces().hex_outdated_virt
	local counts = {}
	for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
		local text = vim.trim(mark[4].virt_text[1][1])
		counts[text] = (counts[text] or 0) + 1
	end
	return counts
end

describe("re-fetch", function()
	it("keeps an expired result on screen until the new one arrives", function()
		simulate(100, 0, function(sim)
			local buf = mix_buf(3)
			core.analyze(buf)
			sim.settle()

			sim.advance(3601)
			vim.api.nvim_buf_set_lines(buf, 2, 2, false, { '    {:newcomer, "~> 1.0"},' })
			sim.releases, sim.held = { "1.1.0", "1.0.0" }, {}
			core.analyze(buf)
			sim.settle()
			eq(7, sim.sent, "every expired dep and the new one are requested")
			eq({ ["✓ 1.0.0"] = 3, ["…"] = 1 }, drawn(buf))

			sim.release()
			eq({ ["✓ 1.1.0"] = 4 }, drawn(buf))
			vim.api.nvim_buf_delete(buf, { force = true })
		end)
	end)

	it("keeps results on screen during a refresh, which requests every dep", function()
		simulate(100, 0, function(sim)
			local buf = mix_buf(3)
			core.analyze(buf)
			sim.settle()

			sim.releases, sim.held = { "1.1.0", "1.0.0" }, {}
			core.analyze(buf, { force = true })
			sim.settle()
			eq(6, sim.sent)
			eq({ ["✓ 1.0.0"] = 3 }, drawn(buf))

			sim.release()
			eq({ ["✓ 1.1.0"] = 3 }, drawn(buf))
			vim.api.nvim_buf_delete(buf, { force = true })
		end)
	end)

	it("upgrades to the new answer, not the one still on screen", function()
		simulate(100, 0, function(sim)
			local buf = mix_buf(1)
			core.analyze(buf)
			sim.settle()

			sim.advance(3601)
			sim.releases, sim.held = { "2.0.0", "1.0.0" }, {}
			core.analyze(buf)
			actions.upgrade(buf, core.state[buf].deps[1])
			sim.release()
			eq('    {:dep_1, "~> 2.0"}', vim.api.nvim_buf_get_lines(buf, 2, 3, false)[1])
			vim.api.nvim_buf_delete(buf, { force = true })
		end)
	end)

	it("leaves no status behind a failed info on an unsupported requirement", function()
		simulate(0, 0, function(sim)
			local buf = mix_buf(1)
			vim.api.nvim_buf_set_lines(buf, 2, 3, false, { '    {:dep_1, "nonsense"}' })
			vim.api.nvim_set_current_buf(buf)
			core.analyze(buf)
			local dep = core.state[buf].deps[1]
			actions.info(buf, dep)
			sim.settle()
			eq("unknown", dep.status)
			contains(table.concat(actions._info_lines(dep), "\n"), "unavailable (rate limited")
			vim.api.nvim_buf_delete(buf, { force = true })
		end)
	end)
end)

describe("rate limit", function()
	it("classifies every dep of a file larger than one window without an edit", function()
		simulate(100, 0, function(sim)
			local buf = mix_buf(129)
			core.analyze(buf)
			sim.settle()
			eq(100, sim.sent, "the window's budget is spent")
			eq({ ["✓ 1.0.0"] = 100, ["… rate limited"] = 29 }, drawn(buf))

			sim.advance(44)
			eq(100, sim.sent, "nothing is sent before the reset")

			sim.advance(3)
			eq({ ["✓ 1.0.0"] = 129 }, drawn(buf))
			eq(129, sim.sent)
			eq(0, sim.refused, "the budget is never overrun")
			vim.api.nvim_buf_delete(buf, { force = true })
		end)
	end)

	it("retries deps the server refused because another client spent the budget", function()
		simulate(100, 100, function(sim)
			local buf = mix_buf(129)
			core.analyze(buf)
			sim.settle()
			eq(8, sim.sent, "only the first batch goes out before the 429")
			eq(8, sim.refused)
			eq({ ["… rate limited"] = 129 }, drawn(buf))

			sim.advance(47)
			sim.advance(60)
			eq({ ["✓ 1.0.0"] = 129 }, drawn(buf))
			eq(8, sim.refused)
			vim.api.nvim_buf_delete(buf, { force = true })
		end)
	end)

	it("recovers when another client spends the budget during a batch", function()
		simulate(100, 0, function(sim)
			local buf = mix_buf(1)
			core.analyze(buf)
			sim.settle()

			sim.count = 100
			vim.api.nvim_buf_delete(buf, { force = true })
			buf = mix_buf(60)
			core.analyze(buf)
			sim.settle()
			is_true(sim.refused <= 16, "refused " .. sim.refused)
			eq({ ["✓ 1.0.0"] = 1, ["… rate limited"] = 59 }, drawn(buf))

			sim.advance(47)
			eq({ ["✓ 1.0.0"] = 60 }, drawn(buf))
			vim.api.nvim_buf_delete(buf, { force = true })
		end)
	end)

	it("keeps an earlier result on screen while a refresh waits", function()
		simulate(3, 0, function(sim)
			local buf = mix_buf(3)
			core.analyze(buf)
			sim.settle()
			core.analyze(buf, { force = true })
			sim.settle()
			eq({ ["✓ 1.0.0"] = 3 }, drawn(buf))
			contains(core.state[buf].deps[1].error, "rate limited")

			sim.advance(47)
			eq(6, sim.sent, "the refresh is sent once the window resets")
			is_nil(core.state[buf].deps[1].error)
			vim.api.nvim_buf_delete(buf, { force = true })
		end)
	end)

	it("serves a re-analysis during the wait without extra requests", function()
		simulate(8, 0, function(sim)
			local buf = mix_buf(10)
			core.analyze(buf)
			sim.settle()
			core.analyze(buf)
			core.analyze(buf)
			sim.settle()
			eq({ ["✓ 1.0.0"] = 8, ["… rate limited"] = 2 }, drawn(buf))

			sim.advance(47)
			eq({ ["✓ 1.0.0"] = 10 }, drawn(buf))
			eq(10, sim.sent)
			vim.api.nvim_buf_delete(buf, { force = true })
		end)
	end)

	it("sends nothing for a buffer deleted during the wait", function()
		simulate(8, 0, function(sim)
			local buf = mix_buf(10)
			core.analyze(buf)
			sim.settle()
			eq(8, sim.sent)

			core.state[buf] = nil -- what the BufDelete autocmd does
			vim.api.nvim_buf_delete(buf, { force = true })
			sim.advance(120)
			eq(8, sim.sent)
		end)
	end)
end)
