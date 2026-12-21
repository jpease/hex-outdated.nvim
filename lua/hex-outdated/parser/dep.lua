-- The dependency record both parser backends emit. Pure Lua; no Neovim APIs.

local lexer = require("hex-outdated.parser.lexer")

-- Options that take a dep off public hex.pm: other sources, and private
-- repositories the unauthenticated API cannot see.
local NON_HEX_OPTIONS = { "git", "github", "path", "in_umbrella", "organization", "repo" }

-- Hex package names; anything else never reaches a URL.
local PACKAGE_NAME = "^[a-z][a-z0-9_]*$"

-- `text` with everything but the tuple's own bracket depth blanked (literals
-- and comments masked first), so neither a nested option value nor a sibling
-- tuple that an unfinished tuple runs into mid-edit (`{:a, "~> 1.0",` then
-- `{:b, "~> 2.0", hex: :c}`) is read as one of its options. Options written as
-- an explicit list (`{:a, "~> 1.0", [path: "../a"]}`) count as the tuple's own.
-- Same length as `text`, so an offset into one is an offset into the other.
local function own_level(text)
	local masked = {}
	for line in (text .. "\n"):gmatch("(.-)\n") do
		local code = lexer.mask_literals(lexer.strip_comment(line))
		masked[#masked + 1] = code .. string.rep(" ", #line - #code)
	end
	local depth, previous, in_options = 0, "", false
	local own = table.concat(masked, "\n"):gsub(".", function(c)
		if c:find("[%[{(]") then
			depth = depth + 1
			if depth == 2 then
				in_options = c == "[" and previous == ","
			end
		elseif c:find("[%]})]") then
			depth = depth - 1
		end
		if depth == 1 and c:find("%S") then
			previous = c
		end
		return (depth == 1 or (depth == 2 and in_options)) and c or " "
	end)
	return own
end

-- True when `own` carries the option as `key:` or `:key =>`.
local function has_option(own, key)
	return own:find("%f[%w_:]" .. key .. "%s*:") ~= nil or own:find(":" .. key .. "%s*=>") ~= nil
end

-- The value of the tuple's `hex:` option (`:name`, `:"name"` or `"name"`), nil
-- without one, and false when it isn't a literal.
local function hex_alias(own, text)
	local _, key_end = own:find("%f[%w_:]hex%s*:%s*")
	if not key_end then
		return nil
	end
	local value = text:sub(key_end + 1)
	return value:match('^:?"([^"]*)"') or value:match("^:([%w_]+)") or false
end

-- The record for a dep tuple, or nil when it is not a public Hex package (see
-- NON_HEX_OPTIONS) or its package name is not a literal, valid Hex name.
-- `fields.tuple_text` is the full source text of the dep tuple. Positions are
-- 0-indexed; `col_start`/`col_end` bound the requirement text inside its quotes.
-- `package` is the `hex:` alias the dep is published under, if any.
local function new_record(fields)
	local own = own_level(fields.tuple_text)
	for _, key in ipairs(NON_HEX_OPTIONS) do
		if has_option(own, key) then
			return nil
		end
	end
	local package = hex_alias(own, fields.tuple_text)
	if package == false or not (package or fields.name):match(PACKAGE_NAME) then
		return nil
	end
	return {
		name = fields.name,
		package = package,
		requirement = fields.requirement,
		row = fields.row,
		col_start = fields.col_start,
		col_end = fields.col_end,
	}
end

-- Orders records by position; composed dep lists are read in reference order.
local function sort_records(deps)
	table.sort(deps, function(a, b)
		if a.row ~= b.row then
			return a.row < b.row
		end
		return a.col_start < b.col_start
	end)
	return deps
end

return {
	new_record = new_record,
	sort_records = sort_records,
}
