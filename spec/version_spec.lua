local version = require("hex-outdated.version")

describe("version.parse", function()
	it("parses a full semver", function()
		local v = version.parse("1.7.14")
		assert.are.equal(1, v.major)
		assert.are.equal(7, v.minor)
		assert.are.equal(14, v.patch)
		assert.are.equal(3, v.precision)
		assert.is_nil(v.pre)
	end)

	it("records lower precision and defaults missing parts to 0", function()
		local v = version.parse("1.6")
		assert.are.equal(6, v.minor)
		assert.are.equal(0, v.patch)
		assert.are.equal(2, v.precision)
	end)

	it("captures pre-release and strips build metadata", function()
		local v = version.parse("2.0.0-rc.1+build5")
		assert.are.equal("rc.1", v.pre)
		assert.are.equal(2, v.major)
	end)

	it("returns nil for garbage", function()
		assert.is_nil(version.parse("not-a-version"))
	end)

	it("returns nil for trailing/empty dot groups", function()
		assert.is_nil(version.parse("1.."))
		assert.is_nil(version.parse("1.2."))
	end)

	it("rejects versions with more than three numeric core components", function()
		assert.is_nil(version.parse("1.2.3.4"))
		assert.is_nil(version.parse("1.0.0.0"))
	end)
end)

describe("version.parse numeric identifier digit limit", function()
	-- Elixir 1.20.3 (OTP 29), verified 2026-08-12:
	--   Version.parse("99999999999999.0.0")       -> {:ok, _}  (14 digits, accepted)
	--   Version.parse("100000000000000.0.0")      -> :error    (15 digits, rejected)
	--   Version.parse("1.0.0-99999999999999")     -> {:ok, _}  (14 digits, accepted)
	--   Version.parse("1.0.0-100000000000000")    -> :error    (15 digits, rejected)
	--   Version.parse("1.0.0+100000000000000")    -> {:ok, _}  (build metadata not numeric, unlimited)
	--   Version.parse("1.0.0-abc100000000000000") -> {:ok, _}  (non-numeric prerelease id, unlimited)
	it("accepts a 14-digit core numeric identifier", function()
		assert.is_not_nil(version.parse("99999999999999.0.0"))
	end)

	it("rejects a 15-digit core numeric identifier", function()
		assert.is_nil(version.parse("100000000000000.0.0"))
	end)

	it("accepts a 14-digit numeric prerelease identifier", function()
		assert.is_not_nil(version.parse("1.0.0-99999999999999"))
	end)

	it("rejects a 15-digit numeric prerelease identifier", function()
		assert.is_nil(version.parse("1.0.0-100000000000000"))
	end)

	it("accepts a build metadata identifier longer than 14 digits", function()
		assert.is_not_nil(version.parse("1.0.0+100000000000000"))
	end)

	it("accepts a non-numeric prerelease identifier longer than 14 characters", function()
		assert.is_not_nil(version.parse("1.0.0-abc100000000000000"))
	end)
end)

describe("version.is_stable / tostring", function()
	local p = version.parse
	it("flags pre-releases as unstable", function()
		assert.is_true(version.is_stable(p("1.0.0")))
		assert.is_false(version.is_stable(p("1.0.0-rc.1")))
	end)
	it("round-trips to a string", function()
		assert.are.equal("1.7.14", version.tostring(p("1.7.14")))
		assert.are.equal("2.0.0-rc.1", version.tostring(p("2.0.0-rc.1")))
	end)
end)

describe("version.parse_requirement", function()
	it("defaults a bare version to ==", function()
		assert.are.equal("==", version.parse_requirement("1.2.3").op)
	end)
	it("returns nil for combined clauses and garbage", function()
		assert.is_nil(version.parse_requirement(">= 1.0.0 and < 2.0.0"))
		assert.is_nil(version.parse_requirement("~> nonsense"))
	end)

	it("returns nil for a requirement whose operand exceeds the digit limit", function()
		-- 15-digit core identifier: Elixir rejects the operand, so the whole
		-- requirement is invalid.
		assert.is_nil(version.parse_requirement("~> 100000000000000.0.0"))
		assert.is_nil(version.parse_requirement("== 1.0.0-100000000000000"))
	end)
end)

describe("version.compare", function()
	local p = version.parse
	it("orders by major/minor/patch", function()
		assert.are.equal(-1, version.compare(p("1.2.3"), p("1.3.0")))
		assert.are.equal(1, version.compare(p("2.0.0"), p("1.9.9")))
		assert.are.equal(0, version.compare(p("1.0.0"), p("1.0.0")))
	end)
	it("treats a pre-release as lower than its release", function()
		assert.are.equal(-1, version.compare(p("1.0.0-rc.1"), p("1.0.0")))
	end)
	it("orders numeric pre-release identifiers numerically, not lexically", function()
		-- The lexical trap: "rc.10" must rank above "rc.2".
		assert.are.equal(1, version.compare(p("1.0.0-rc.10"), p("1.0.0-rc.2")))
		assert.are.equal(-1, version.compare(p("1.0.0-alpha.2"), p("1.0.0-alpha.10")))
	end)
	it("ranks numeric identifiers below alphanumeric ones", function()
		assert.are.equal(-1, version.compare(p("1.0.0-1"), p("1.0.0-alpha")))
	end)
	it("ranks a longer identifier list higher when the prefix is equal", function()
		-- semver §11: 1.0.0-alpha < 1.0.0-alpha.1
		assert.are.equal(-1, version.compare(p("1.0.0-alpha"), p("1.0.0-alpha.1")))
		assert.are.equal(1, version.compare(p("1.0.0-alpha.beta"), p("1.0.0-alpha")))
	end)
	it("follows the semver §11 precedence chain", function()
		local chain = {
			"1.0.0-alpha",
			"1.0.0-alpha.1",
			"1.0.0-alpha.beta",
			"1.0.0-beta",
			"1.0.0-beta.2",
			"1.0.0-beta.11",
			"1.0.0-rc.1",
			"1.0.0",
		}
		for i = 1, #chain - 1 do
			assert.are.equal(
				-1,
				version.compare(p(chain[i]), p(chain[i + 1])),
				chain[i] .. " < " .. chain[i + 1]
			)
		end
	end)
end)

describe("version.satisfies", function()
	local p = version.parse
	local req = version.parse_requirement
	it("handles ~> two-component upper bound", function()
		assert.is_true(version.satisfies(req("~> 1.6"), p("1.7.14"))) -- < 2.0.0
		assert.is_false(version.satisfies(req("~> 1.6"), p("2.0.0")))
		assert.is_false(version.satisfies(req("~> 1.6"), p("1.5.0")))
	end)
	it("handles ~> three-component upper bound", function()
		assert.is_true(version.satisfies(req("~> 1.6.2"), p("1.6.9"))) -- < 1.7.0
		assert.is_false(version.satisfies(req("~> 1.6.2"), p("1.7.0")))
	end)
	it("handles comparison operators and bare exact", function()
		assert.is_true(version.satisfies(req(">= 1.0.0"), p("2.5.0")))
		assert.is_true(version.satisfies(req("== 1.2.3"), p("1.2.3")))
		assert.is_false(version.satisfies(req("1.2.3"), p("1.2.4")))
	end)

	it("allows a prerelease below a stable upper bound with <", function()
		assert.is_true(version.satisfies(req("< 1.2.3"), p("1.2.3-alpha")))
	end)

	it("allows a prerelease below a stable upper bound with <=", function()
		assert.is_true(version.satisfies(req("<= 1.2.3"), p("1.2.3-alpha")))
	end)

	it("allows a prerelease not equal to a stable operand with !=", function()
		assert.is_true(version.satisfies(req("!= 1.2.3"), p("1.2.3-alpha")))
	end)

	it("excludes a prerelease of a stable operand with >=", function()
		assert.is_false(version.satisfies(req(">= 1.2.3"), p("1.2.3-alpha")))
	end)

	it("excludes a prerelease above a stable operand with >", function()
		assert.is_false(version.satisfies(req("> 1.0.0"), p("1.2.3-alpha")))
	end)

	it("excludes a prerelease of a stable operand with ==", function()
		assert.is_false(version.satisfies(req("== 1.2.3"), p("1.2.3-alpha")))
	end)

	it("excludes a prerelease of the ~> exclusive upper bound itself", function()
		-- tilde_upper("2.0-rc") is the plain release 3.0.0; a prerelease *of* that
		-- bound (3.0.0-rc.1) must not satisfy, even though req.version has a pre.
		assert.is_false(version.satisfies(req("~> 2.0-rc"), p("3.0.0-rc.1")))
	end)

	it("allows a prerelease below the ~> upper bound", function()
		assert.is_true(version.satisfies(req("~> 2.0-rc"), p("2.1.0-rc.1")))
	end)

	it("allows a prerelease of the ~> operand's own version", function()
		assert.is_true(version.satisfies(req("~> 2.0-rc"), p("2.0.0-rc.2")))
	end)

	it("allows a prerelease of the next major with >=", function()
		assert.is_true(version.satisfies(req(">= 2.0.0-rc"), p("3.0.0-rc.1")))
	end)

	it("allows a prerelease below a three-component ~> upper bound", function()
		assert.is_true(version.satisfies(req("~> 2.0.0-rc"), p("2.0.1-rc.1")))
	end)
end)

describe("version.parse validation", function()
	it("rejects leading zeros in core version components", function()
		assert.is_nil(version.parse("01.2.3"))
		assert.is_nil(version.parse("1.02.3"))
		assert.is_nil(version.parse("1.2.03"))
		assert.is_not_nil(version.parse("1.0.0"))
		assert.is_not_nil(version.parse("10.2.3"))
	end)

	it("rejects invalid prerelease identifiers", function()
		assert.is_nil(version.parse("1.0.0-rc..1"))
		assert.is_nil(version.parse("1.0.0-01"))
		assert.is_nil(version.parse("1.0.0-alpha_beta"))
		assert.is_not_nil(version.parse("1.0.0-rc.1"))
		assert.is_not_nil(version.parse("1.0.0-alpha"))
		assert.is_not_nil(version.parse("1.0.0-10"))
	end)

	it("validates build metadata syntax", function()
		assert.is_nil(version.parse("1.0.0+"))
		assert.is_nil(version.parse("1.0.0+bad_meta"))
		assert.is_nil(version.parse("1.0.0-alpha+bad_meta"))
		assert.is_nil(version.parse("1.0.0+a..b"))
		assert.is_not_nil(version.parse("1.0.0+bad"))
		assert.is_not_nil(version.parse("1.0.0+bad.meta"))
		assert.is_not_nil(version.parse("1.0.0-alpha+001"))
	end)

	it("ignores build metadata for comparison precedence", function()
		local p = version.parse
		assert.are.equal(0, version.compare(p("1.0.0+build"), p("1.0.0")))
		assert.are.equal(0, version.compare(p("1.0.0+a"), p("1.0.0+b")))
	end)
end)

describe("version.parse_requirement precision and syntax", function()
	local req = version.parse_requirement

	it("validates build metadata in the operand", function()
		assert.is_nil(req("== 1.0.0+bad_meta"))
		assert.is_not_nil(req("== 1.0.0+bad.meta"))
	end)

	it("requires three components for bare versions and non-~> operators", function()
		assert.is_nil(req("1.2"))
		assert.is_not_nil(req("1.2.3"))
		assert.is_nil(req("== 1.2"))
		assert.is_not_nil(req("== 1.2.3"))
		assert.is_nil(req(">= 1.2"))
		assert.is_not_nil(req(">= 1.2.3"))
	end)

	it("accepts ~> with two or three components but not one", function()
		assert.is_not_nil(req("~> 1.2"))
		assert.is_not_nil(req("~> 1.2.3"))
		assert.is_nil(req("~> 1"))
		assert.are.equal("unknown", version.classify("~> 1", { "1.2.3" }).status)
	end)

	it("classifies an invalid operand as unknown", function()
		assert.are.equal("unknown", version.classify("== 01.2.3", { "1.2.3" }).status)
	end)
end)

describe("version.is_behind", function()
	it("is true when locked < latest", function()
		assert.is_true(version.is_behind("1.2.0", "1.4.5"))
	end)
	it("is false when locked == latest or ahead", function()
		assert.is_false(version.is_behind("1.4.5", "1.4.5"))
		assert.is_false(version.is_behind("1.5.0", "1.4.5"))
	end)
	it("is false when either version is unparseable", function()
		assert.is_false(version.is_behind("garbage", "1.4.5"))
		assert.is_false(version.is_behind("1.2.0", nil))
	end)
end)

describe("version.matches", function()
	-- Expected values from Elixir 1.20.5: Version.match?(v, req, allow_pre: ...).
	it("binds `and` tighter than `or`", function()
		local req = "== 1.0.0 or >= 2.0.0 and < 3.0.0"
		assert.is_true(version.matches(req, "1.0.0"))
		assert.is_true(version.matches(req, "2.5.0"))
		assert.is_false(version.matches(req, "3.0.0"))
	end)
	it("admits prereleases against stable operands only with allow_pre", function()
		assert.is_false(version.matches(">= 1.0.0 and < 2.0.0", "1.5.0-rc.1"))
		assert.is_true(version.matches(">= 1.0.0 and < 2.0.0", "1.5.0-rc.1", true))
	end)
	it("is false for unparseable input", function()
		assert.is_false(version.matches("nope", "1.0.0"))
		assert.is_false(version.matches(">= 1.0.0", "nope"))
	end)
end)

describe("version.out_of_range", function()
	it("is true when locked does not satisfy the requirement", function()
		assert.is_true(version.out_of_range("~> 2.0", "1.2.0"))
		assert.is_true(version.out_of_range("== 3.0.0", "3.1.0"))
	end)
	it("is false when locked satisfies the requirement", function()
		assert.is_false(version.out_of_range("~> 1.0", "1.2.0"))
	end)
	it("is false for an unparseable requirement", function()
		assert.is_false(version.out_of_range(">= 1.0 and < 2.0.0", "0.9.0"))
	end)
	it("evaluates combined requirements", function()
		assert.is_true(version.out_of_range(">= 1.0.0 and < 2.0.0", "2.0.0"))
		assert.is_false(version.out_of_range(">= 1.0.0 and < 2.0.0", "1.5.0"))
	end)
	it("is false when a prerelease locked version satisfies a stable < bound", function()
		assert.is_false(version.out_of_range("< 1.2.3", "1.2.3-alpha"))
	end)
end)
