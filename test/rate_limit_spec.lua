-- Hex's request budget end to end: a buffer larger than one rate window, with
-- `curl`, the clock and timers simulated.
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
	local sim = { now = epoch + 15, count = used, sent = 0, refused = 0 }
	local timers = {}
	local system, defer_fn, time = vim.system, vim.defer_fn, os.time

	os.time = function() -- luacheck: ignore 122
		return sim.now
	end
	vim.defer_fn = function(callback, ms)
		timers[#timers + 1] = { at = sim.now + ms / 1000, callback = callback }
	end
	vim.system = function(_, _, on_exit)
		sim.sent = sim.sent + 1
		sim.count = sim.count + 1
		local allowed = sim.count <= limit
		sim.refused = sim.refused + (allowed and 0 or 1)
		local stdout = table.concat({
			allowed and "HTTP/2 200 " or "HTTP/2 429 ",
			os.date("!date: %a, %d %b %Y %H:%M:%S GMT", sim.now),
			"x-ratelimit-remaining: " .. math.max(limit - sim.count, 0),
			"x-ratelimit-reset: " .. (math.floor(sim.now / WINDOW) + 1) * WINDOW,
			"",
			allowed and '{"releases":[{"version":"1.0.0"}]}' or "{}",
			allowed and "200" or "429",
		}, "\n")
		vim.schedule(function()
			on_exit({ code = 0, stdout = stdout })
		end)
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
