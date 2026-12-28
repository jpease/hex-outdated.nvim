describe("core", function()
	local old_vim
	local core
	local scheduled
	local delays
	local rendered

	before_each(function()
		old_vim = rawget(_G, "vim")
		scheduled = {}
		delays = {}
		rendered = {}
		package.loaded["hex-outdated.render"] = {
			render = function(_, items)
				rendered[#rendered + 1] = items
			end,
		}
		_G.vim = {
			api = {
				nvim_buf_is_valid = function()
					return true
				end,
			},
			defer_fn = function(fn, ms)
				scheduled[#scheduled + 1] = fn
				delays[#delays + 1] = ms
			end,
		}
		package.loaded["hex-outdated.core"] = nil
		core = require("hex-outdated.core")
	end)

	after_each(function()
		package.loaded["hex-outdated.render"] = nil
		package.loaded["hex-outdated.core"] = nil
		_G.vim = old_vim
	end)

	-- Render `deps` for buffer 1 and return the items handed to render.render.
	local function render_deps(deps)
		core.state[1] = { enabled = true, deps = deps }
		core.refresh_render(1)
		scheduled[#scheduled]()
		return rendered[#rendered]
	end

	describe("refresh_render items", function()
		it("renders every dep except those with unknown requirements", function()
			local items = render_deps({
				{ row = 1, col_start = 12, col_end = 18, name = "phoenix" },
				{ status = "unknown", row = 2, name = "ecto" },
				{
					status = "upgradable",
					row = 4,
					col_start = 10,
					col_end = 16,
					name = "jason",
					latest = "1.4.4",
				},
			})

			assert.are.equal(2, #items)
			assert.are.equal("phoenix", items[1].name)
			assert.are.equal("loading", items[1].status)
			assert.are.equal(12, items[1].col_start)
			assert.are.equal(18, items[1].col_end)
			assert.are.equal("jason", items[2].name)
			assert.are.equal("upgradable", items[2].status)
			assert.are.equal("1.4.4", items[2].latest)
		end)

		it("keeps a locked dep with an unparseable requirement for the lens", function()
			local items = render_deps({
				{ status = "unknown", row = 2, name = "ecto", locked = "3.1.0" },
			})
			assert.are.equal("unknown", items[1].status)
			assert.are.equal("3.1.0", items[1].locked)
		end)

		it("carries lock fields and flags a lock behind latest", function()
			local items = render_deps({
				{
					kind = "hex",
					name = "jason",
					requirement = "~> 1.0",
					status = "upgradable",
					latest = "1.4.5",
					locked = "1.2.0",
					lock_out_of_range = false,
					row = 3,
				},
			})
			assert.are.equal("1.2.0", items[1].locked)
			assert.are.equal("~> 1.0", items[1].requirement)
			assert.is_true(items[1].lock_behind)
			assert.is_falsy(items[1].lock_out_of_range)
		end)

		it("reports an available update only for a lock behind an allowed latest", function()
			local function status(fields)
				fields.row, fields.name = 0, "jason"
				return render_deps({ fields })[1].status
			end
			local dep = { status = "up_to_date", latest = "1.5.0" }
			assert.are.equal("up_to_date", status(dep))
			dep.locked = "1.5.0"
			assert.are.equal("up_to_date", status(dep))
			dep.locked = "1.2.0"
			assert.are.equal("update_available", status(dep))
			dep.status = "upgradable"
			assert.are.equal("upgradable", status(dep))
		end)

		it("does not flag lock_behind while latest is unknown", function()
			local items = render_deps({
				{ kind = "hex", name = "x", status = "loading", locked = "1.1.0", row = 0 },
			})
			assert.are.equal("1.1.0", items[1].locked)
			assert.is_falsy(items[1].lock_behind)
		end)
	end)

	describe("apply_package_result", function()
		it("maps a 404 to invalid and other failures to error, clearing old data", function()
			local dep = { requirement = "~> 1.6", status = "loading", latest = "1.0.0" }
			core.apply_package_result(dep, { error = "package not found", not_found = true })
			assert.are.equal("invalid", dep.status)
			assert.is_true(dep.not_found)
			assert.is_nil(dep.latest)

			core.apply_package_result(dep, { error = "http 500" })
			assert.are.equal("error", dep.status)
			assert.is_nil(dep.not_found)

			core.apply_package_result(dep, { error = "rate limited", rate_limited = true })
			assert.are.equal("rate_limited", dep.status)
		end)

		it("classifies stale results that still carry versions, keeping the error", function()
			local dep = { requirement = "~> 1.6.0" }
			core.apply_package_result(dep, { error = "http 503", versions = { "1.6.0", "1.7.14" } })
			assert.are.equal("upgradable", dep.status)
			assert.are.equal("1.7.14", dep.latest)
			assert.are.equal("http 503", dep.error)
		end)

		it("classifies successful package results", function()
			local dep = { requirement = "~> 1.6.0", error = "http 503" }
			core.apply_package_result(dep, { versions = { "1.6.0", "1.6.16", "1.7.14" } })
			assert.are.equal("upgradable", dep.status)
			assert.are.equal("1.7.14", dep.latest)
			assert.are.equal("~> 1.7.14", dep.suggested)
			assert.are.equal("~>", dep.op)
			assert.is_nil(dep.error)
		end)

		it("reports a requirement only retired releases satisfy as retired", function()
			local dep = { requirement = "~> 2.2.0" }
			core.apply_package_result(dep, { versions = { "2.9.0" }, retired = { "2.2.2" } })
			assert.are.equal("retired", dep.status)
			assert.are.equal("2.9.0", dep.latest)
		end)
	end)

	describe("advisories", function()
		local advisory = { id = "EEF-1", affected = { ">= 1.0.0 and < 1.2.0" } }

		it("keeps only those affecting the locked version", function()
			local function count(locked)
				local dep = { requirement = "~> 1.0", locked = locked }
				core.apply_package_result(
					dep,
					{ versions = { "1.2.0" }, advisories = { advisory } }
				)
				return #dep.advisories
			end
			assert.are.equal(1, count("1.1.0"))
			assert.are.equal(1, count("1.1.0-rc.1"))
			assert.are.equal(0, count("1.2.0"))
			assert.are.equal(0, count(nil))
		end)

		it("withholds them from the render when the diagnostic is off", function()
			local config = require("hex-outdated.config")
			local function rendered_advisories(enabled)
				config.options.lock.advisory_diagnostic = enabled
				local items = render_deps({
					{ row = 0, name = "jason", status = "up_to_date", advisories = { advisory } },
				})
				config.options.lock.advisory_diagnostic = true
				return items[1].advisories
			end
			assert.are.same({ advisory }, rendered_advisories(true))
			assert.is_nil(rendered_advisories(false))
		end)
	end)

	describe("refresh_render coalescing", function()
		it("renders nothing inline and schedules a single render for many calls", function()
			core.state[1] = { enabled = true, deps = {} }
			core.refresh_render(1)
			core.refresh_render(1)
			core.refresh_render(1)

			assert.are.equal(0, #rendered)
			assert.are.equal(1, #scheduled)
			-- A result must appear within 50 ms.
			assert.is_true(delays[1] < 50)

			scheduled[1]()
			assert.are.equal(1, #rendered)
		end)

		it("schedules a fresh render once the previous one has flushed", function()
			core.state[1] = { enabled = true, deps = {} }
			core.refresh_render(1)
			scheduled[1]()
			core.refresh_render(1)

			assert.are.equal(2, #scheduled)
			scheduled[2]()
			assert.are.equal(2, #rendered)
		end)

		it("skips the render if the buffer was disabled before the render ran", function()
			core.state[1] = { enabled = true, deps = {} }
			core.refresh_render(1)
			core.state[1].enabled = false

			scheduled[1]()
			assert.are.equal(0, #rendered)
		end)

		it("does nothing for an unknown or disabled buffer", function()
			core.refresh_render(99)
			core.state[2] = { enabled = false, deps = {} }
			core.refresh_render(2)

			assert.are.equal(0, #scheduled)
		end)
	end)
end)
