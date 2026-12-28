-- Render layer against real Neovim: extmarks + diagnostics.
local config = require("hex-outdated.config")
local render = require("hex-outdated.render")

local function fresh_buf(lines)
	local buf = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	return buf
end

-- render.lua creates the virtual-text namespace under this exact name.
local virt_ns = vim.api.nvim_create_namespace("hex_outdated_virt")

describe("render", function()
	config.setup({})
	render.setup_highlights()

	it("draws eol virtual text for an upgradable dep", function()
		local buf = fresh_buf({ '{:jason, "~> 1.0"},' })
		render.render(buf, {
			{
				row = 0,
				col_start = 9,
				col_end = 16,
				name = "jason",
				status = "upgradable",
				latest = "1.4.5",
			},
		})
		local marks = vim.api.nvim_buf_get_extmarks(buf, virt_ns, 0, -1, { details = true })
		eq(1, #marks, "one extmark")
		local vt = marks[1][4].virt_text
		truthy(vt, "has virt_text")
		contains(vt[1][1], "1.4.5")
		eq("HexOutdatedUpgradable", vt[1][2], "uses the status highlight")
	end)

	it("emits a diagnostic for an invalid requirement", function()
		local buf = fresh_buf({ '{:nope, "~> 9.9"},' })
		render.render(buf, {
			{
				row = 0,
				col_start = 8,
				col_end = 15,
				name = "nope",
				status = "invalid",
				latest = "1.0.0",
			},
		})
		local diags = vim.diagnostic.get(buf)
		eq(1, #diags, "one diagnostic")
		eq(vim.diagnostic.severity.ERROR, diags[1].severity)
		contains(diags[1].message, "nope")
		eq("hex-outdated", diags[1].source)
	end)

	it("skips items whose row is past the end of the buffer", function()
		local buf = fresh_buf({ '{:jason, "~> 1.0"},' })
		render.render(buf, {
			{
				row = 5,
				col_start = 9,
				col_end = 16,
				name = "jason",
				status = "upgradable",
				latest = "1.4.5",
			},
		})
		eq(
			0,
			#vim.api.nvim_buf_get_extmarks(buf, virt_ns, 0, -1, {}),
			"no extmark for out-of-range row"
		)
	end)

	it("clear removes virtual text and diagnostics", function()
		local buf = fresh_buf({ '{:nope, "~> 9.9"},' })
		render.render(buf, {
			{
				row = 0,
				col_start = 8,
				col_end = 15,
				name = "nope",
				status = "invalid",
				latest = "1.0.0",
			},
		})
		render.clear(buf)
		eq(0, #vim.api.nvim_buf_get_extmarks(buf, virt_ns, 0, -1, {}), "extmarks cleared")
		eq(0, #vim.diagnostic.get(buf), "diagnostics cleared")
	end)
end)

describe("render lock context", function()
	config.setup({})
	render.setup_highlights()

	local lock_ns = vim.api.nvim_create_namespace("hex_outdated_virt")

	local function lock_fresh_buf(lines)
		local buf = vim.api.nvim_create_buf(false, true)
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
		return buf
	end

	it("draws a lens virt_line below a locked dep when lens is on", function()
		local buf = lock_fresh_buf({ '{:jason, "~> 1.0"},' })
		render.render(buf, {
			{
				row = 0,
				col_start = 9,
				col_end = 15,
				name = "jason",
				requirement = "~> 1.0",
				status = "upgradable",
				latest = "1.4.5",
				locked = "1.2.0",
				lock_behind = true,
			},
		}, { lens = true })
		local marks = vim.api.nvim_buf_get_extmarks(buf, lock_ns, 0, -1, { details = true })
		local found
		for _, m in ipairs(marks) do
			if m[4].virt_lines then
				found = m[4].virt_lines[1][1][1]
			end
		end
		truthy(found, "a virt_line was drawn")
		contains(found, "locked 1.2.0")
		contains(found, "1.4.5")
	end)

	it("does not draw a lens line when lens is off", function()
		local buf = lock_fresh_buf({ '{:jason, "~> 1.0"},' })
		render.render(buf, {
			{
				row = 0,
				name = "jason",
				requirement = "~> 1.0",
				status = "upgradable",
				latest = "1.4.5",
				locked = "1.2.0",
				lock_behind = true,
			},
		}, { lens = false })
		local marks = vim.api.nvim_buf_get_extmarks(buf, lock_ns, 0, -1, { details = true })
		for _, m in ipairs(marks) do
			is_nil(m[4].virt_lines, "no virt_lines")
		end
	end)

	it("emits a WARN diagnostic for an out-of-range lock", function()
		local buf = lock_fresh_buf({ '{:jason, "~> 2.0"},' })
		render.render(buf, {
			{
				row = 0,
				col_start = 9,
				col_end = 15,
				name = "jason",
				requirement = "~> 2.0",
				status = "upgradable",
				latest = "2.1.0",
				locked = "1.2.0",
				lock_out_of_range = true,
			},
		}, {})
		local diags = vim.diagnostic.get(buf)
		eq(1, #diags)
		eq(vim.diagnostic.severity.WARN, diags[1].severity)
		contains(diags[1].message, "1.2.0")
		contains(diags[1].message, "mix deps.get")
	end)

	local function lens_text(buf)
		local marks = vim.api.nvim_buf_get_extmarks(
			buf,
			vim.api.nvim_create_namespace("hex_outdated_virt"),
			0,
			-1,
			{ details = true }
		)
		for _, m in ipairs(marks) do
			if m[4].virt_lines then
				return m[4].virt_lines[1][1][1]
			end
		end
	end

	it("shows 'up to date' in the lens when locked equals latest", function()
		local buf = lock_fresh_buf({ '{:jason, "~> 1.4"},' })
		render.render(buf, {
			{
				row = 0,
				name = "jason",
				requirement = "~> 1.4",
				status = "up_to_date",
				latest = "1.4.5",
				locked = "1.4.5",
				lock_behind = false,
			},
		}, { lens = true })
		contains(lens_text(buf), "up to date")
	end)

	it("shows only the locked version in the lens while latest is loading", function()
		local buf = lock_fresh_buf({ '{:jason, "~> 1.0"},' })
		render.render(buf, {
			{
				row = 0,
				name = "jason",
				requirement = "~> 1.0",
				status = "loading",
				locked = "1.2.0",
			},
		}, { lens = true })
		local text = lens_text(buf)
		contains(text, "locked 1.2.0")
		is_nil(text:find("latest", 1, true), "no latest shown while loading")
	end)
end)

describe("redraws", function()
	config.setup({})

	local function invalid_item(latest)
		return {
			row = 0,
			col_start = 9,
			col_end = 16,
			name = "nope",
			status = "invalid",
			latest = latest,
		}
	end

	-- DiagnosticChanged events fired while `fn` runs.
	local function events(fn)
		local count = 0
		local autocmd = vim.api.nvim_create_autocmd("DiagnosticChanged", {
			callback = function()
				count = count + 1
			end,
		})
		local ok, err = pcall(fn)
		vim.api.nvim_del_autocmd(autocmd)
		if not ok then
			error(err, 0)
		end
		return count
	end

	it("fires DiagnosticChanged once when diagnostics change, never otherwise", function()
		local buf = fresh_buf({ '{:nope, "~> 9.9"},' })
		local function renders(items)
			return events(function()
				render.render(buf, items)
			end)
		end
		eq(0, renders({}), "nothing to report")
		eq(1, renders({ invalid_item("1.0.0") }), "added")
		eq(0, renders({ invalid_item("1.0.0") }), "unchanged")
		eq(1, renders({ invalid_item("1.1.0") }), "changed")
		eq(1, renders({}), "removed")
		eq(0, #vim.diagnostic.get(buf))
		vim.api.nvim_buf_delete(buf, { force = true })
	end)

	it("redraws unchanged diagnostics whose marks an edit removed", function()
		local buf = fresh_buf({ '{:nope, "~> 9.9"},' })
		-- Extmarks that draw a diagnostic. Neovim 0.10 keeps them in anonymous
		-- namespaces, and newer releases add position-only marks, so select by
		-- what a mark shows.
		local function marks()
			local virt = vim.api.nvim_create_namespace("hex_outdated_virt")
			local n = 0
			for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })) do
				local d = mark[4]
				if d.ns_id ~= virt and (d.virt_text or d.sign_text or d.hl_group) then
					n = n + 1
				end
			end
			return n
		end
		render.render(buf, { invalid_item("1.0.0") })
		local drawn = marks()
		truthy(drawn > 0, "premise: the diagnostic is drawn with extmarks")
		vim.api.nvim_buf_clear_namespace(buf, -1, 0, -1)
		eq(
			0,
			events(function()
				render.render(buf, { invalid_item("1.0.0") })
			end)
		)
		eq(drawn, marks())
		vim.api.nvim_buf_delete(buf, { force = true })
	end)

	it("shares one render between results that arrive within the window", function()
		local core = require("hex-outdated.core")
		local hex_api = require("hex-outdated.hex_api")
		local buf = fresh_buf({
			"defp deps do",
			'  [{:one, "~> 9.0"},',
			'   {:two, "~> 9.0"},',
			'   {:three, "~> 9.0"}]',
			"end",
		})
		local answers = {}
		local get_package, draw = hex_api.get_package, render.render
		hex_api.get_package = function(_, _, cb)
			answers[#answers + 1] = cb
		end
		local renders = 0
		render.render = function(...)
			renders = renders + 1
			draw(...)
		end
		core.state[buf] = { enabled = true, deps = {} }
		local ok, err = pcall(function()
			core.analyze(buf)
			vim.wait(100)
			eq(1, renders, "loading")
			local fired = events(function()
				for _, answer in ipairs(answers) do
					answer({ versions = { "1.0.0" } })
					vim.wait(10)
				end
				vim.wait(100)
			end)
			eq(2, renders)
			eq(1, fired)
		end)
		hex_api.get_package, render.render = get_package, draw
		core.state[buf] = nil
		vim.api.nvim_buf_delete(buf, { force = true })
		if not ok then
			error(err, 0)
		end
	end)
end)
