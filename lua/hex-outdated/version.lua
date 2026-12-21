local M = {}

-- Elixir rejects numeric identifiers longer than 14 digits; counted as digits, not magnitude.
local MAX_NUMERIC_DIGITS = 14

--- Parse a version string into { major, minor, patch, pre, precision } or nil.
function M.parse(str)
	if type(str) ~= "string" then
		return nil
	end
	local s = str:match("^%s*(.-)%s*$")
	-- Split off build metadata (everything after the first "+"). It is ignored for
	-- comparison precedence, but Elixir still validates its syntax: dot-separated,
	-- non-empty identifiers of [A-Za-z0-9-] only. So "1.0.0+" (empty) and
	-- "1.0.0+bad_meta" (underscore) are rejected while "1.0.0+bad.meta" is accepted.
	local plus = s:find("+", 1, true)
	if plus then
		local build = s:sub(plus + 1)
		s = s:sub(1, plus - 1)
		for id in (build .. "."):gmatch("([^%.]*)%.") do
			if not id:match("^[%a%d%-]+$") then
				return nil
			end
		end
	end
	local pre
	local main, prerelease = s:match("^([%d%.]+)%-(.+)$")
	if main then
		s = main
		pre = prerelease
	end
	-- Must be digit-led, digits/dots only, with no empty dot groups ("1..") or
	-- trailing dot ("1.2."). Lua patterns can't quantify groups, so check explicitly.
	if not s:match("^%d[%d%.]*$") or s:find("%.%.") or s:sub(-1) == "." then
		return nil
	end
	local parts = {}
	for n in s:gmatch("(%d+)") do
		-- Reject leading zeros (Elixir/SemVer: "01" is not the same as "1")
		if #n > 1 and n:sub(1, 1) == "0" then
			return nil
		end
		if #n > MAX_NUMERIC_DIGITS then
			return nil
		end
		parts[#parts + 1] = tonumber(n)
	end
	if #parts == 0 or #parts > 3 then
		return nil
	end
	-- Validate prerelease: dot-separated identifiers, each non-empty, only
	-- [A-Za-z0-9-], numeric identifiers must not have leading zeros.
	if pre then
		for id in (pre .. "."):gmatch("([^%.]*)%.") do
			if id == "" then
				return nil
			end
			if id:match("^%d+$") then
				if #id > 1 and id:sub(1, 1) == "0" then
					return nil
				end
				if #id > MAX_NUMERIC_DIGITS then
					return nil
				end
			elseif not id:match("^[%a%d%-]+$") then
				return nil
			end
		end
	end
	return {
		major = parts[1] or 0,
		minor = parts[2] or 0,
		patch = parts[3] or 0,
		pre = pre,
		precision = #parts,
	}
end

-- Compare two pre-release strings per semver §11: split on ".", then compare
-- identifiers left to right. Numeric identifiers compare numerically and rank
-- below alphanumeric ones; alphanumeric identifiers compare lexically (ASCII).
-- When all shared identifiers are equal, the longer list wins (more fields =
-- higher precedence). This avoids the lexical trap where "rc.10" sorts before
-- "rc.2".
local function split_dots(s)
	local parts = {}
	for id in (s .. "."):gmatch("([^%.]*)%.") do
		parts[#parts + 1] = id
	end
	return parts
end

local function compare_prerelease(a, b)
	local ai, bi = split_dots(a), split_dots(b)
	for i = 1, math.max(#ai, #bi) do
		local x, y = ai[i], bi[i]
		if x == nil then
			return -1 -- a ran out of identifiers first: lower precedence
		elseif y == nil then
			return 1
		end
		local xn, yn = tonumber(x:match("^%d+$")), tonumber(y:match("^%d+$"))
		if xn and yn then
			if xn ~= yn then
				return xn < yn and -1 or 1
			end
		elseif xn then
			return -1 -- numeric identifiers rank below alphanumeric
		elseif yn then
			return 1
		elseif x ~= y then
			return x < y and -1 or 1
		end
	end
	return 0
end

--- Compare two parsed versions: -1, 0, or 1.
function M.compare(a, b)
	for _, k in ipairs({ "major", "minor", "patch" }) do
		if a[k] ~= b[k] then
			return a[k] < b[k] and -1 or 1
		end
	end
	if a.pre == b.pre then
		return 0
	end
	if a.pre == nil then
		return 1 -- release > pre-release
	end
	if b.pre == nil then
		return -1
	end
	return compare_prerelease(a.pre, b.pre)
end

function M.is_stable(v)
	return v.pre == nil
end

function M.tostring(v)
	local s = string.format("%d.%d.%d", v.major, v.minor, v.patch)
	if v.pre then
		s = s .. "-" .. v.pre
	end
	return s
end

local OPS = { "~>", ">=", "<=", "==", "!=", ">", "<" }

--- Parse a single-clause Elixir requirement into { op, version }, or nil. A
--- combined `and`/`or` requirement is nil here; use parse_range.
function M.parse_requirement(str)
	if type(str) ~= "string" then
		return nil
	end
	local s = str:match("^%s*(.-)%s*$")
	for _, op in ipairs(OPS) do
		if s:sub(1, #op) == op then
			local ver = M.parse(s:sub(#op + 1))
			if not ver then
				return nil
			end
			-- ~> allows major.minor or major.minor.patch (precision >= 2); Elixir
			-- rejects `~> 1`. All other operators require a full major.minor.patch.
			if op == "~>" then
				if ver.precision < 2 then
					return nil
				end
			elseif ver.precision < 3 then
				return nil
			end
			return { op = op, version = ver }
		end
	end
	-- Bare version string treated as ==; requires full precision.
	local ver = M.parse(s)
	if ver and ver.precision == 3 then
		return { op = "==", version = ver }
	end
	return nil
end

local function split_word(s, word)
	local parts, pos = {}, 1
	while true do
		local first, last = s:find("%s" .. word .. "%s", pos)
		if not first then
			parts[#parts + 1] = s:sub(pos)
			return parts
		end
		parts[#parts + 1] = s:sub(pos, first - 1)
		pos = last + 1
	end
end

--- Parse any Elixir requirement into a list of alternatives (`or`), each a list
--- of single clauses that must all hold (`and`); nil when a clause is invalid.
function M.parse_range(str)
	if type(str) ~= "string" then
		return nil
	end
	local range = {}
	for i, alternative in ipairs(split_word(str, "or")) do
		range[i] = {}
		for j, clause in ipairs(split_word(alternative, "and")) do
			local req = M.parse_requirement(clause)
			if not req then
				return nil
			end
			range[i][j] = req
		end
	end
	return range
end

-- Upper bound (exclusive) for a ~> requirement.
local function tilde_upper(v)
	if v.precision <= 2 then
		return { major = v.major + 1, minor = 0, patch = 0 }
	end
	return { major = v.major, minor = v.minor + 1, patch = 0 }
end

--- Does parsed version `v` satisfy the single-clause requirement `req`?
--- `allow_pre` mirrors the Version.match?/3 option (default false, like Hex).
function M.satisfies(req, v, allow_pre)
	-- Hex matches requirements with allow_pre: false. A prerelease candidate is
	-- therefore eligible only when the requirement operand is itself a prerelease,
	-- except for the upper-bound/inequality operators (<, <=, !=): a prerelease
	-- below a stable bound legitimately satisfies those, so let them fall through
	-- to the normal M.compare-based logic below instead of blocking early.
	if
		v.pre
		and not allow_pre
		and not req.version.pre
		and req.op ~= "<"
		and req.op ~= "<="
		and req.op ~= "!="
	then
		return false
	end
	local c = M.compare(v, req.version)
	local op = req.op
	if op == "==" then
		return c == 0
	elseif op == "!=" then
		return c ~= 0
	elseif op == ">=" then
		return c >= 0
	elseif op == "<=" then
		return c <= 0
	elseif op == ">" then
		return c > 0
	elseif op == "<" then
		return c < 0
	elseif op == "~>" then
		if c < 0 then
			return false
		end
		local upper = tilde_upper(req.version)
		if
			v.pre
			and v.major == upper.major
			and v.minor == upper.minor
			and v.patch == upper.patch
		then
			-- v is a prerelease of the exclusive upper bound itself, not a version
			-- strictly below it (M.compare would otherwise rank it as < upper since a
			-- prerelease always sorts below the release of the same major.minor.patch).
			return false
		end
		return M.compare(v, upper) < 0
	end
	return false
end

--- Does parsed version `v` satisfy a parse_range result?
function M.allows(range, v, allow_pre)
	for _, clauses in ipairs(range) do
		local all = true
		for _, req in ipairs(clauses) do
			all = all and M.satisfies(req, v, allow_pre)
		end
		if all then
			return true
		end
	end
	return false
end

--- String form of `allows`; false when either side is unparseable.
function M.matches(requirement_str, version_str, allow_pre)
	local range, v = M.parse_range(requirement_str), M.parse(version_str)
	return range ~= nil and v ~= nil and M.allows(range, v, allow_pre)
end

--- Suggest a replacement requirement string bumping to `latest`, or nil.
function M.suggested_requirement(req, latest)
	if req.op == "~>" then
		local suffix = latest.pre and ("-" .. latest.pre) or ""
		if req.version.precision <= 2 then
			return string.format("~> %d.%d%s", latest.major, latest.minor, suffix)
		end
		return string.format("~> %d.%d.%d%s", latest.major, latest.minor, latest.patch, suffix)
	elseif req.op == "==" then
		return "== " .. M.tostring(latest)
	end
	return nil
end

local function parse_all(list)
	local parsed = {}
	for _, vs in ipairs(list or {}) do
		parsed[#parsed + 1] = M.parse(vs)
	end
	return parsed
end

-- The highest of `versions` accepted by `accept` (all when nil), or nil.
local function highest(versions, accept)
	local best
	for _, v in ipairs(versions) do
		if (not accept or accept(v)) and (not best or M.compare(v, best) > 0) then
			best = v
		end
	end
	return best
end

-- Memoized classification results, keyed first by the `published` table identity
-- (weak, so an entry is collected once its version list is no longer referenced)
-- then by requirement string. Hot paths re-classify the same cached version list
-- on every edit; without this each call re-parses every published version string.
local classify_memo = setmetatable({}, { __mode = "k" })

-- The newest prerelease named in `range`, or nil.
local function newest_prerelease(range)
	local operands = {}
	for _, clauses in ipairs(range or {}) do
		for _, req in ipairs(clauses) do
			operands[#operands + 1] = req.version.pre and req.version or nil
		end
	end
	return highest(operands)
end

local function compute_classify(req_str, published, retired)
	local range = M.parse_range(req_str)
	-- Set only for a single clause; combined ones have no operator to preserve.
	local req = range and #range == 1 and #range[1] == 1 and range[1][1] or nil
	local parsed = parse_all(published)
	-- Prereleases compete for "latest" only when the requirement names one newer
	-- than every stable release, or when nothing stable is published.
	local latest = highest(parsed, M.is_stable)
	local operand = newest_prerelease(range)
	if not latest or (operand and M.compare(operand, latest) > 0) then
		latest = highest(parsed)
	end
	local result = { latest = latest and M.tostring(latest), op = req and req.op }
	if not range then
		result.status = "unknown"
		return result
	end
	local function satisfying(v)
		return M.allows(range, v)
	end
	if latest and satisfying(latest) then
		result.status = "up_to_date"
		return result
	end
	if highest(parsed, satisfying) then
		-- The requirement resolves, but not to the latest release.
		result.status = (result.op == "==") and "outdated" or "upgradable"
	elseif highest(parse_all(retired), satisfying) then
		-- Hex still resolves retired releases (with a warning).
		result.status = "retired"
	else
		result.status = "invalid"
		return result
	end
	if latest and req and M.compare(latest, req.version) > 0 then
		result.suggested = M.suggested_requirement(req, latest)
	end
	return result
end

local function shallow_copy(t)
	local copy = {}
	for k, v in pairs(t) do
		copy[k] = v
	end
	return copy
end

--- Classify a requirement string against the active `published` version strings
--- and the `retired` ones (optional). Returns { status, latest?, suggested?, op? }
--- where status is one of
--- "up_to_date" | "upgradable" | "outdated" | "retired" | "invalid" | "unknown":
---   up_to_date  the requirement allows the latest release
---   upgradable  it resolves, but excludes the latest release
---   outdated    an exact pin below the latest release
---   retired     only retired releases satisfy it
---   invalid     no release satisfies it
---   unknown     the requirement can't be parsed
--- `latest` is the newest active release whenever one exists.
--- Results are memoized per (published list identity, requirement). Each call
--- returns a fresh copy, so mutating a returned table never affects the cache
--- or any other caller.
function M.classify(req_str, published, retired)
	published = published or {}
	if type(req_str) ~= "string" then
		return compute_classify(req_str, published, retired)
	end
	local memo = classify_memo[published]
	if memo == nil or memo.retired ~= retired then
		memo = { retired = retired, by_req = {} }
		classify_memo[published] = memo
	end
	local cached = memo.by_req[req_str]
	if cached == nil then
		cached = compute_classify(req_str, published, retired)
		memo.by_req[req_str] = cached
	end
	return shallow_copy(cached)
end

--- True when locked < latest. False if either version is unparseable.
function M.is_behind(locked_str, latest_str)
	local l = M.parse(locked_str)
	local r = M.parse(latest_str)
	if not l or not r then
		return false
	end
	return M.compare(l, r) < 0
end

--- True when `locked_str` does not satisfy a parseable requirement.
--- False when either side is unparseable.
function M.out_of_range(requirement_str, locked_str)
	local range = M.parse_range(requirement_str)
	local locked = M.parse(locked_str)
	if not range or not locked then
		return false
	end
	return not M.allows(range, locked)
end

return M
