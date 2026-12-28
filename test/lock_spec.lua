local lock = require("hex-outdated.lock")
local core = require("hex-outdated.core")
local config = require("hex-outdated.config")
local hex_api = require("hex-outdated.hex_api")

local function write(path, text)
	local fd = assert(io.open(path, "wb"))
	fd:write(text)
	fd:close()
end

describe("lock.load", function()
	it("reads and parses a lock file, and re-reads after it changes", function()
		lock.clear_cache()
		local dir = vim.fn.tempname()
		vim.fn.mkdir(dir, "p")
		local path = dir .. "/mix.lock"

		write(path, '%{\n  "jason": {:hex, :jason, "1.2.0", "x", [:mix], [], "hexpm", "y"},\n}\n')
		eq("1.2.0", lock.load(path).jason, "first load")

		-- Write the updated file, then nudge mtime forward so it differs from the
		-- cached value regardless of sub-second scheduling.
		write(path, '%{\n  "jason": {:hex, :jason, "1.4.5", "x", [:mix], [], "hexpm", "y"},\n}\n')
		vim.uv.fs_utime(path, os.time() + 5, os.time() + 5)
		eq("1.4.5", lock.load(path).jason, "reloaded after change")
	end)

	it("returns an empty table for a missing file", function()
		eq({}, lock.load(vim.fn.tempname() .. "/nope/mix.lock"))
	end)

	it("re-reads a same-second rewrite with the same file size", function()
		lock.clear_cache()
		local path = vim.fn.tempname()
		write(path, '%{\n  "jason": {:hex, :jason, "1.2.0", "x", [:mix], [], "hexpm", "y"},\n}\n')
		eq("1.2.0", lock.load(path).jason, "first load")
		local mtime = vim.uv.fs_stat(path).mtime

		write(path, '%{\n  "jason": {:hex, :jason, "1.4.5", "x", [:mix], [], "hexpm", "y"},\n}\n')
		vim.uv.fs_utime(path, mtime.sec, mtime.sec)

		eq("1.4.5", lock.load(path).jason, "same-second rewrite detected")
	end)
end)

describe("lock.find_lock_path", function()
	local function project(rel_dirs)
		local root = vim.fn.tempname()
		for _, rel in ipairs(rel_dirs) do
			vim.fn.mkdir(root .. rel, "p")
		end
		return vim.fs.normalize(vim.uv.fs_realpath(root))
	end

	it("finds mix.lock next to mix.exs", function()
		local root = project({ "" })
		write(root .. "/mix.lock", "%{}\n")
		eq(root .. "/mix.lock", lock.find_lock_path(root .. "/mix.exs", {}))
	end)

	it("walks up to an umbrella project's lock", function()
		local root = project({ "/apps/web" })
		write(root .. "/mix.lock", "%{}\n")
		write(root .. "/mix.exs", 'def project, do: [apps_path: "apps"]\n')
		eq(root .. "/mix.lock", lock.find_lock_path(root .. "/apps/web/mix.exs", {}))
	end)

	it("ignores the lock of an ancestor that isn't an umbrella", function()
		local root = project({ "/examples/demo" })
		write(root .. "/mix.lock", "%{}\n")
		write(root .. "/mix.exs", "def project, do: [app: :lib] # no apps_path: here\n")
		is_nil(lock.find_lock_path(root .. "/examples/demo/mix.exs", {}))
	end)

	it("follows a literal lockfile: setting, even past a sibling lock", function()
		local root = project({ "/apps/web" })
		write(root .. "/mix.lock", "%{}\n")
		write(root .. "/apps/web/mix.lock", "%{}\n")
		local lines = { '  lockfile: "../../mix.lock",' }
		eq(root .. "/mix.lock", lock.find_lock_path(root .. "/apps/web/mix.exs", lines))
		is_nil(lock.find_lock_path(root .. "/apps/web/mix.exs", { 'lockfile: "none.lock"' }))
		local absolute = { string.format('lockfile: "%s/mix.lock"', root) }
		eq(root .. "/mix.lock", lock.find_lock_path(root .. "/apps/web/mix.exs", absolute))
	end)

	it("prefers the nearest lock over an umbrella's", function()
		local root = project({ "/apps/web" })
		write(root .. "/mix.exs", 'def project, do: [apps_path: "apps"]\n')
		write(root .. "/mix.lock", "%{}\n")
		write(root .. "/apps/web/mix.lock", "%{}\n")
		eq(root .. "/apps/web/mix.lock", lock.find_lock_path(root .. "/apps/web/mix.exs", {}))
	end)

	it("returns nil for an unnamed buffer", function()
		is_nil(lock.find_lock_path("", {}))
	end)
end)

describe("lock paths that are not small regular files", function()
	it("treats a directory or a file above 8 MiB as no lock", function()
		lock.clear_cache()
		local root = vim.fn.tempname()
		vim.fn.mkdir(root .. "/apps/dir/mix.lock", "p")
		vim.fn.mkdir(root .. "/apps/big", "p")
		root = vim.fs.normalize(vim.uv.fs_realpath(root))
		write(root .. "/mix.exs", 'def project, do: [apps_path: "apps"]\n')
		write(root .. "/mix.lock", "%{}\n")
		eq(root .. "/mix.lock", lock.find_lock_path(root .. "/apps/dir/mix.exs", {}))
		is_nil(lock.find_lock_path(root .. "/apps/dir/mix.exs", { 'lockfile: "mix.lock"' }))

		local entry = '"jason": {:hex, :jason, "1.2.0", "x"}\n'
		local cap = 8 * 1024 * 1024
		local big = root .. "/apps/big/mix.lock"
		write(big, entry .. string.rep(" ", cap - #entry))
		eq("1.2.0", lock.load(big).jason, "at the cap")
		write(big, entry .. string.rep(" ", cap - #entry + 1))
		eq({}, lock.load(big), "above the cap")
		is_nil(lock.find_lock_path(root .. "/apps/big/mix.exs", { 'lockfile: "mix.lock"' }))
	end)

	-- A blocking open cannot be interrupted from inside the process, so a child
	-- Neovim opens the projects and is killed if it does not return.
	it("opens a mix.exs beside FIFOs without blocking", function()
		if vim.fn.has("win32") == 1 or vim.fn.executable("mkfifo") == 0 then
			skip("no mkfifo")
		end
		local root = vim.fn.tempname()
		vim.fn.mkdir(root .. "/apps/web", "p")
		vim.fn.mkdir(root .. "/apps/set", "p")
		local function mkfifo(path)
			eq(0, vim.system({ "mkfifo", path }):wait().code, "mkfifo")
		end
		-- The ancestor mix.exs checked for `apps_path:`, and a sibling lock.
		mkfifo(root .. "/mix.exs")
		mkfifo(root .. "/apps/web/mix.lock")
		-- A `lockfile:` target reached through a symlink.
		assert(vim.uv.fs_symlink("../web/mix.lock", root .. "/apps/set/linked.lock"))
		local deps = 'defp deps, do: [{:jason, "~> 1.0"}]\n'
		write(root .. "/apps/web/mix.exs", deps)
		write(root .. "/apps/set/mix.exs", 'lockfile: "linked.lock"\n' .. deps)
		write(
			root .. "/open.lua",
			[[
vim.opt.runtimepath:append(arg[1])
local core = require("hex-outdated.core")
for i = 2, #arg do
	vim.cmd.edit(arg[i])
	local buf = vim.api.nvim_get_current_buf()
	vim.bo[buf].filetype = "elixir"
	core.state[buf] = { enabled = false }
	core.analyze(buf)
	assert(#core.state[buf].deps == 1 and core.state[buf].deps[1].locked == nil)
end
]]
		)

		local result
		local child = vim.system({
			vim.v.progpath,
			"--headless",
			"-u",
			"NONE",
			"-i",
			"NONE",
			"-l",
			root .. "/open.lua",
			vim.fn.getcwd(),
			root .. "/apps/web/mix.exs",
			root .. "/apps/set/mix.exs",
		}, { text = true }, function(obj)
			result = obj
		end)
		local returned = vim.wait(10000, function()
			return result ~= nil
		end)
		if not returned then
			child:kill("sigkill")
		end
		truthy(returned, "child Neovim blocked")
		eq(0, result.code, result.stderr)
	end)
end)

describe("core.analyze Hex aliases", function()
	it("queries the effective Hex package while keeping the application name", function()
		config.setup({ lock = { enabled = false } })
		local buf = vim.api.nvim_create_buf(false, true)
		vim.api.nvim_buf_set_name(buf, vim.fn.tempname() .. "/mix.exs")
		vim.bo[buf].filetype = "elixir"
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
			"defp deps do",
			'  [{:local_app, "~> 2.0", hex: :actual_package}]',
			"end",
		})
		local requested
		local original = hex_api.get_package
		hex_api.get_package = function(name, _, callback)
			requested = name
			callback({ versions = { "2.0.0" } })
		end
		core.state[buf] = { enabled = true }

		core.analyze(buf)

		hex_api.get_package = original
		eq("actual_package", requested)
		eq("local_app", core.state[buf].deps[1].name)
		eq(vim.api.nvim_buf_get_changedtick(buf), core.state[buf].deps[1].changedtick)
		config.setup({})
	end)
end)

describe("core.analyze lock attachment", function()
	it("attaches locked + lock_out_of_range from the sibling mix.lock", function()
		config.setup({})
		lock.clear_cache()
		local dir = vim.fn.tempname()
		vim.fn.mkdir(dir, "p")
		local fd = assert(io.open(dir .. "/mix.lock", "w"))
		fd:write('%{\n  "jason": {:hex, :jason, "1.2.0", "x", [:mix], [], "hexpm", "y"},\n}\n')
		fd:close()

		local buf = vim.api.nvim_create_buf(false, false)
		vim.api.nvim_buf_set_name(buf, dir .. "/mix.exs")
		vim.bo[buf].filetype = "elixir"
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
			"defp deps do",
			'  [{:jason, "~> 2.0"}]', -- requirement the locked 1.2.0 violates
			"end",
		})

		core.state[buf] = { enabled = false } -- disable async fetch on analyze
		core.analyze(buf)

		local jason
		for _, d in ipairs(core.state[buf].deps) do
			if d.name == "jason" then
				jason = d
			end
		end
		truthy(jason, "jason parsed")
		eq("1.2.0", jason.locked)
		is_true(jason.lock_out_of_range, "1.2.0 does not satisfy ~> 2.0")
	end)
end)
