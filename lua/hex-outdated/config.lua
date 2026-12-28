local util = require("hex-outdated.util")

local M = {}

M.defaults = {
	enabled = true,
	auto_update = true,
	debounce_ms = 500,
	api = {
		base_url = "https://hex.pm/api",
		timeout_ms = 5000,
		max_concurrent = 8,
	},
	lock = {
		enabled = true,
		lens = false,
		stale_diagnostic = true,
		advisory_diagnostic = true,
	},
	cache = { ttl_seconds = 3600, error_ttl_seconds = 60 },
	text = {
		up_to_date = "✓ %s",
		update_available = "↻ %s (locked %s)",
		upgradable = "↑ %s",
		outdated = "↓ %s",
		invalid = "✗ no such version",
		not_found = "✗ no such package",
		retired = "⚠ retired release",
		loading = "…",
		rate_limited = "… rate limited",
		error = "fetch error",
		lock_behind = "locked %s · latest %s",
		lock_current = "locked %s · up to date",
	},
	highlight = {
		up_to_date = "HexOutdatedUpToDate",
		update_available = "HexOutdatedUpdateAvailable",
		upgradable = "HexOutdatedUpgradable",
		outdated = "HexOutdatedOutdated",
		invalid = "HexOutdatedInvalid",
		retired = "HexOutdatedRetired",
		loading = "HexOutdatedLoading",
		rate_limited = "HexOutdatedRateLimited",
		error = "HexOutdatedError",
		lock = "HexOutdatedLock",
		lock_behind = "HexOutdatedLockBehind",
	},
	popup = { border = "rounded", max_height = 20, hover_key = "K" },
	-- opt-in buffer-local keymaps, e.g. { upgrade = "<leader>cu", versions = "<leader>cv" }
	keymaps = {},
}

M.options = util.deep_merge(M.defaults, {})

--- `:HexOutdated` subcommands, in completion order: the only names it
--- dispatches and `keymaps` can bind.
M.ACTIONS = { "refresh", "toggle", "upgrade", "versions", "open", "info", "lock" }

-- Top-level sections whose override must be a table; anything else is dropped
-- before the merge so it cannot replace the default section.
local TABLE_SECTIONS = { "api", "lock", "cache", "text", "highlight", "popup", "keymaps" }

-- Numeric fields; an invalid value falls back to its default.
-- `opts` is passed to normalize_number alongside that default.
local NUMERIC_RULES = {
	{
		section = "api",
		field = "max_concurrent",
		kind = "a positive integer",
		opts = { integer = true, min = 1 },
	},
	{
		section = "api",
		field = "timeout_ms",
		kind = "a positive number",
		opts = { min = 0, min_exclusive = true },
	},
	{ field = "debounce_ms", kind = "a non-negative integer", opts = { integer = true, min = 0 } },
	{
		section = "cache",
		field = "ttl_seconds",
		kind = "a non-negative number",
		opts = { min = 0 },
	},
	{
		section = "cache",
		field = "error_ttl_seconds",
		kind = "a non-negative number",
		opts = { min = 0 },
	},
	{
		section = "popup",
		field = "max_height",
		kind = "a positive integer",
		opts = { integer = true, min = 1 },
	},
}

-- Boolean fields; anything else falls back to the default.
local BOOLEAN_RULES = {
	{ field = "enabled" },
	{ field = "auto_update" },
	{ section = "lock", field = "enabled" },
	{ section = "lock", field = "lens" },
	{ section = "lock", field = "stale_diagnostic" },
	{ section = "lock", field = "advisory_diagnostic" },
}

local function non_empty_string(value)
	return type(value) == "string" and value ~= ""
end

local BORDER_STYLES = {
	[""] = true,
	none = true,
	single = true,
	double = true,
	rounded = true,
	solid = true,
	shadow = true,
	bold = true,
}

-- What nvim_open_win() accepts: a style name, or a list whose length divides 8.
local function valid_border(value)
	if type(value) == "table" then
		return #value > 0 and 8 % #value == 0
	end
	return BORDER_STYLES[value] == true
end

-- Fields with their own check; an invalid value falls back to its default so
-- one bad key doesn't discard its siblings.
local VALUE_RULES = {
	{ section = "api", field = "base_url", kind = "a non-empty string", valid = non_empty_string },
	{ section = "popup", field = "border", kind = "a border style or list", valid = valid_border },
	{
		section = "popup",
		field = "hover_key",
		kind = "a non-empty string or false",
		valid = function(value)
			return value == false or non_empty_string(value)
		end,
	},
}

-- Every leaf of these sections must be a string.
local STRING_LEAF_SECTIONS = { "text", "highlight" }

-- `text` entries passed through string.format, with the number of `%s`
-- arguments each receives. The other entries are used verbatim.
local TEMPLATE_ARGS = {
	up_to_date = 1,
	update_available = 2,
	upgradable = 1,
	outdated = 1,
	lock_behind = 2,
	lock_current = 1,
}

-- True when string.format accepts `template` with `max_args` string arguments:
-- its only specifiers are `%s` (at most `max_args`) and `%%`.
local function valid_template(template, max_args)
	local rest = template:gsub("%%%%", "")
	local _, specifiers = rest:gsub("%%", "")
	local _, strings = rest:gsub("%%s", "")
	return specifiers == strings and strings <= max_args
end

local function warn(warnings, fmt, ...)
	warnings[#warnings + 1] = string.format(fmt, ...)
end

--- Returns `value` when it is a finite number (floored when `opts.integer`)
--- of at least `opts.min` (above it when `opts.min_exclusive`); otherwise
--- `default`. The second result reports whether `value` was accepted.
local function normalize_number(value, default, opts)
	if type(value) ~= "number" or value ~= value or value == math.huge or value == -math.huge then
		return default, false
	end
	if opts.integer then
		value = math.floor(value)
	end
	if value < opts.min or (opts.min_exclusive and value == opts.min) then
		return default, false
	end
	return value, true
end

-- A shallow copy of `opts` holding only keys `defaults` knows, with table
-- sections that were given a non-table dropped.
local function sanitize_top_level(opts, defaults, warnings)
	if type(opts) ~= "table" then
		if opts ~= nil then
			warn(
				warnings,
				"hex-outdated: setup() options must be a table (got %s); using defaults",
				type(opts)
			)
		end
		return {}
	end
	local sanitized = {}
	for k, v in pairs(opts) do
		if defaults[k] == nil then
			warn(warnings, "hex-outdated: unknown option %s; ignoring it", tostring(k))
		else
			sanitized[k] = v
		end
	end
	for _, section in ipairs(TABLE_SECTIONS) do
		if sanitized[section] ~= nil and type(sanitized[section]) ~= "table" then
			warn(
				warnings,
				"hex-outdated: %s must be a table (got %s); using defaults",
				section,
				type(sanitized[section])
			)
			sanitized[section] = nil
		end
	end
	return sanitized
end

-- Drops keys a section's defaults don't define. `keymaps` has its own rules.
local function drop_unknown_fields(merged, defaults, warnings)
	for _, section in ipairs(TABLE_SECTIONS) do
		if section ~= "keymaps" then
			for field in pairs(merged[section]) do
				if defaults[section][field] == nil then
					warn(
						warnings,
						"hex-outdated: unknown option %s.%s; ignoring it",
						section,
						tostring(field)
					)
					merged[section][field] = nil
				end
			end
		end
	end
end

local function apply_boolean_rules(merged, defaults, warnings)
	for _, rule in ipairs(BOOLEAN_RULES) do
		local container = rule.section and merged[rule.section] or merged
		local value = container[rule.field]
		if type(value) ~= "boolean" then
			warn(
				warnings,
				"hex-outdated: %s must be a boolean (got %s); using default",
				rule.section and (rule.section .. "." .. rule.field) or rule.field,
				type(value)
			)
			container[rule.field] = (rule.section and defaults[rule.section] or defaults)[rule.field]
		end
	end
end

local function apply_numeric_rules(merged, defaults, warnings)
	for _, rule in ipairs(NUMERIC_RULES) do
		local container = rule.section and merged[rule.section] or merged
		local default = (rule.section and defaults[rule.section] or defaults)[rule.field]
		local original = container[rule.field]
		local value, ok = normalize_number(original, default, rule.opts)
		container[rule.field] = value
		if not ok then
			warn(
				warnings,
				"hex-outdated: %s must be %s (got %s); using %s",
				rule.section and (rule.section .. "." .. rule.field) or rule.field,
				rule.kind,
				tostring(original),
				tostring(value)
			)
		end
	end
end

local function apply_string_rules(merged, defaults, warnings)
	for _, rule in ipairs(VALUE_RULES) do
		local value = merged[rule.section][rule.field]
		if not rule.valid(value) then
			warn(
				warnings,
				"hex-outdated: %s.%s must be %s (got %s); using default",
				rule.section,
				rule.field,
				rule.kind,
				type(value) == "string" and string.format("%q", value) or type(value)
			)
			merged[rule.section][rule.field] = defaults[rule.section][rule.field]
		end
	end
	for _, section in ipairs(STRING_LEAF_SECTIONS) do
		for field, default in pairs(defaults[section]) do
			local value = merged[section][field]
			if type(value) ~= "string" then
				warn(
					warnings,
					"hex-outdated: %s.%s must be a string (got %s); using default",
					section,
					field,
					type(value)
				)
				merged[section][field] = default
			end
		end
	end
	for field, max_args in pairs(TEMPLATE_ARGS) do
		if not valid_template(merged.text[field], max_args) then
			warn(
				warnings,
				"hex-outdated: text.%s may only contain up to %d %%s (and %%%%); using default",
				field,
				max_args
			)
			merged.text[field] = defaults.text[field]
		end
	end
end

local function apply_keymap_rules(merged, warnings)
	local known = {}
	for _, action in ipairs(M.ACTIONS) do
		known[action] = true
	end
	for action, lhs in pairs(merged.keymaps) do
		if not known[action] then
			warn(warnings, "hex-outdated: unknown action keymaps.%s; ignoring it", tostring(action))
			merged.keymaps[action] = nil
		elseif not non_empty_string(lhs) then
			warn(
				warnings,
				"hex-outdated: keymaps.%s must be a non-empty string; ignoring it",
				action
			)
			merged.keymaps[action] = nil
		end
	end
end

--- Merge `opts` (any value) over `defaults` and validate the result. Pure: never
--- touches `vim`. Returns the options table and a list of warning strings.
function M.normalize(defaults, opts)
	local warnings = {}
	local merged = util.deep_merge(defaults, sanitize_top_level(opts, defaults, warnings))
	drop_unknown_fields(merged, defaults, warnings)
	apply_boolean_rules(merged, defaults, warnings)
	apply_numeric_rules(merged, defaults, warnings)
	apply_string_rules(merged, defaults, warnings)
	apply_keymap_rules(merged, warnings)
	return merged, warnings
end

function M.setup(opts)
	local normalized, warnings = M.normalize(M.defaults, opts)
	M.options = normalized
	for _, w in ipairs(warnings) do
		vim.notify(w, vim.log.levels.WARN)
	end
end

return M
