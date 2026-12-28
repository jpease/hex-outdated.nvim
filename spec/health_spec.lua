local config = require("hex-outdated.config")
local fake_vim = require("spec.helpers.fake_vim")
local health = require("hex-outdated.health")

describe("health.check", function()
	local restore_vim
	local reports
	local probe
	local windows
	local curl_exit
	local curl_version

	local function report(level)
		return function(msg)
			reports[#reports + 1] = { level = level, msg = msg }
		end
	end

	local function find(pattern)
		for _, r in ipairs(reports) do
			if r.msg:find(pattern, 1, true) then
				return r
			end
		end
	end

	before_each(function()
		reports = {}
		probe = nil
		windows = false
		curl_exit = 0
		curl_version = "curl 8.7.1 (x86_64-apple-darwin23.0) libcurl/8.7.1"
		restore_vim = select(
			2,
			fake_vim.install({
				fn = {
					has = function(feature)
						if feature == "win32" then
							return windows and 1 or 0
						end
						return 1
					end,
					executable = function()
						return 1
					end,
				},
				version = function()
					return "0.11.0"
				end,
				system = function(cmd)
					if cmd[2] == "--version" then
						return {
							wait = function()
								return { code = 0, stdout = curl_version }
							end,
						}
					end
					probe = cmd
					return {
						wait = function()
							return { code = curl_exit }
						end,
					}
				end,
				health = {
					start = function() end,
					ok = report("ok"),
					warn = report("warn"),
					error = report("error"),
				},
				treesitter = {
					language = {
						add = function()
							return true
						end,
					},
				},
			})
		)
	end)

	after_each(function()
		config.setup({})
		restore_vim()
	end)

	it("requires curl 7.75", function()
		for version, level in pairs({
			["curl 7.74.0 (x86_64-pc-linux-gnu)"] = "error",
			["curl 7.9.8 (i386)"] = "error",
			["curl 7.75.0 (Windows)"] = "ok",
			["curl 8.0.1 (x86_64-pc-linux-gnu)"] = "ok",
			["something else"] = "error",
		}) do
			reports = {}
			curl_version = version
			health.check()
			local r = find("7.75")
			assert.are.equal(level, r and r.level, version)
		end
	end)

	it("probes the configured API with the configured timeout", function()
		config.setup({ api = { base_url = "https://mirror.test/api", timeout_ms = 1999 } })
		health.check()
		assert.are.same(
			{ "curl", "-sS", "-o", "/dev/null", "--max-time", "1.999", "https://mirror.test/api" },
			probe
		)
	end)

	it("discards the probe body to NUL on Windows", function()
		windows = true
		health.check()
		assert.are.equal("NUL", probe[4])
	end)

	it("reports the configured host as reachable when curl succeeds", function()
		config.setup({ api = { base_url = "https://mirror.test/api" } })
		health.check()
		assert.are.equal("ok", find("mirror.test").level)
		assert.is_nil(find("hex.pm"))
	end)

	it("warns with the curl exit code when the probe fails", function()
		curl_exit = 7
		health.check()
		local r = find("hex.pm")
		assert.are.equal("warn", r.level)
		assert.is_truthy(r.msg:find("7", 1, true))
	end)
end)
