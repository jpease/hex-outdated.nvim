-- actions loads render (via core), which creates namespaces at load.
local old_vim = rawget(_G, "vim")
_G.vim = { api = { nvim_create_namespace = function() end } }
local actions = require("hex-outdated.actions")
_G.vim = old_vim

describe("actions._info_lines", function()
	local function info(dep)
		local lines = actions._info_lines(dep)
		return { name = lines[1], requirement = lines[2], locked = lines[3], latest = lines[4] }
	end

	local base = { name = "jason", requirement = "~> 1.0", status = "upgradable", latest = "1.4.5" }
	local function with(fields)
		local dep = {}
		for k, v in pairs(base) do
			dep[k] = v
		end
		for k, v in pairs(fields) do
			dep[k] = v
		end
		return dep
	end

	it("shows the name, requirement, locked and latest versions", function()
		local lines = info(with({ locked = "1.2.0" }))
		assert.are.equal("jason", lines.name)
		assert.is_truthy(lines.requirement:find("~> 1.0", 1, true))
		assert.is_truthy(lines.locked:find("1.2.0", 1, true))
		assert.is_truthy(lines.latest:find("1.4.5", 1, true))
	end)

	it("distinguishes behind, current, out-of-range and unknown-latest lock notes", function()
		local notes = {
			info(with({ locked = "1.2.0" })).locked,
			info(with({ locked = "1.2.0", latest = "1.2.0" })).locked,
			info(with({ locked = "1.2.0", requirement = "~> 2.0" })).locked,
			info(with({ locked = "1.2.0", latest = false })).locked,
			info(with({})).locked,
		}
		for i = 1, #notes do
			for j = i + 1, #notes do
				assert.are_not.equal(notes[i], notes[j])
			end
		end
	end)

	it("says a package doesn't exist rather than that no version matches", function()
		local dep = { name = "jasom", requirement = "~> 1.0", status = "invalid", not_found = true }
		assert.is_truthy(info(dep).requirement:find("package not found", 1, true))
	end)

	it("lists the advisories affecting the locked version, one line per row", function()
		local lines = actions._info_lines(with({
			advisories = { { id = "EEF-1", rating = "high", summary = "two\nlines" } },
		}))
		assert.is_truthy(lines[5]:find("EEF-1 (high)", 1, true))
		assert.is_truthy(lines[6]:find("two lines", 1, true))
	end)

	it("distinguishes a failed fetch from one still loading", function()
		local loading = info({ name = "phoenix", requirement = "~> 1.7", status = "loading" })
		local failed = info({ name = "phoenix", requirement = "~> 1.7", status = "error" })
		assert.are_not.equal(loading.requirement, failed.requirement)
		assert.are_not.equal(loading.latest, failed.latest)
	end)

	it("names an unsupported requirement instead of showing it as pending", function()
		local loading = info({ name = "jason", requirement = "~> 1.0", status = "loading" })
		local unknown = info({
			name = "jason",
			requirement = "~> 1.0 or ~> 2.0",
			status = "unknown",
			latest = "2.1.0",
		})
		assert.is_truthy(unknown.requirement:find("unsupported requirement", 1, true))
		assert.are_not.equal(loading.latest, unknown.latest)
		assert.is_truthy(unknown.latest:find("2.1.0", 1, true))
	end)

	it("shows why a fetch failed, and marks a retained result as cached", function()
		local failed = info({
			name = "x",
			requirement = "~> 1.0",
			status = "error",
			error = "request timed out",
		})
		assert.is_truthy(failed.latest:find("request timed out", 1, true))

		local stale = info(with({ error = "rate limited by hex.pm (http 429)" }))
		assert.is_truthy(stale.latest:find("1.4.5", 1, true))
		assert.is_truthy(stale.latest:find("cached (rate limited", 1, true))
	end)
end)
