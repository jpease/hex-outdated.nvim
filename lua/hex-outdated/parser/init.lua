-- Dependency extraction from a mix.exs buffer: Tree-sitter when the elixir
-- parser is installed and the tree is error-free, else `parser.fallback`.

local M = {}

local version = require("hex-outdated.version")
local new_record = require("hex-outdated.parser.dep").new_record
local fallback = require("hex-outdated.parser.fallback")

-- Dep candidates: `{:name, ...}` elements and `name: value` pairs of a list.
local TS_QUERY = "(list (tuple) @tuple) (list (keywords (pair) @pair))"

local compiled_query

local warned = false
local function warn_once(msg)
	if not warned then
		warned = true
		vim.schedule(function()
			vim.notify("hex-outdated: " .. msg, vim.log.levels.WARN)
		end)
	end
end

local function node_text(node, bufnr)
	return vim.treesitter.get_node_text(node, bufnr)
end

local function child_of_type(node, node_type)
	for i = 0, node:named_child_count() - 1 do
		local child = node:named_child(i)
		if child:type() == node_type then
			return child
		end
	end
end

-- The first two named children that aren't comments.
local function leading_pair(node)
	local first
	for child in node:iter_children() do
		if child:named() and child:type() ~= "comment" then
			if first then
				return first, child
			end
			first = child
		end
	end
	return first
end

-- The value of the `name:` pair in a `keywords` node.
local function keyword_value(keywords, name, bufnr)
	for i = 0, keywords:named_child_count() - 1 do
		local pair = keywords:named_child(i)
		local key, value = pair:named_child(0), pair:named_child(1)
		-- Keyword text includes its ":" and any whitespace up to the value.
		if key and value and node_text(key, bufnr):match("^" .. name .. "%s*:%s*$") then
			return value
		end
	end
end

-- For a call with an identifier target: that name and its arguments node.
local function call_head(node, bufnr)
	if node:type() ~= "call" then
		return nil
	end
	local target = node:field("target")[1]
	if not target or target:type() ~= "identifier" then
		return nil
	end
	return node_text(target, bufnr), child_of_type(node, "arguments")
end

-- For a local call `name(...)`: its name and argument count.
local function local_call(node, bufnr)
	local name, args = call_head(node, bufnr)
	if name then
		return name, args and args:named_child_count() or 0
	end
end

local function operator_is(node, bufnr, text)
	local operator = node:field("operator")[1]
	return operator ~= nil and node_text(operator, bufnr) == text
end

-- The name and arity a `def`/`defp` defines (its `when` guard skipped), else nil.
local function definition_head(node, bufnr)
	local keyword, args = call_head(node, bufnr)
	if (keyword ~= "def" and keyword ~= "defp") or not args then
		return nil
	end
	local head = args:named_child(0)
	if head and head:type() == "binary_operator" and operator_is(head, bufnr, "when") then
		head = head:field("left")[1]
	end
	if head and head:type() == "identifier" then
		return node_text(head, bufnr), 0
	end
	if head then
		return local_call(head, bufnr)
	end
end

-- A definition's `do_block`, or its `, do:` value.
local function definition_body(def, bufnr)
	local block = child_of_type(def, "do_block")
	if block then
		return block
	end
	local keywords = child_of_type(child_of_type(def, "arguments"), "keywords")
	return keywords and keyword_value(keywords, "do", bufnr)
end

-- Appends every `name/arity` definition under `node` to `found` in document
-- order and returns it; with `skip_modules`, nested `defmodule`s are not searched.
local function find_definitions(node, bufnr, name, arity, skip_modules, found)
	local def_name, def_arity = definition_head(node, bufnr)
	if def_name == name and def_arity == arity then
		found[#found + 1] = node
		return found
	end
	for i = 0, node:named_child_count() - 1 do
		local child = node:named_child(i)
		if not (skip_modules and call_head(child, bufnr) == "defmodule") then
			find_definitions(child, bufnr, name, arity, skip_modules, found)
		end
	end
	return found
end

-- For `@name` or `@name value`: the `@` operand, else nil.
local function attribute_operand(node, bufnr)
	if node:type() == "unary_operator" and operator_is(node, bufnr, "@") then
		return node:field("operand")[1]
	end
end

-- The value of the first `@name value` definition under `node`; with
-- `skip_modules`, nested `defmodule`s are not searched.
local function find_attribute(node, bufnr, name, skip_modules)
	local operand = attribute_operand(node, bufnr)
	if operand then
		local attribute, args = call_head(operand, bufnr)
		if attribute == name and args then
			return args:named_child(0)
		end
	end
	for i = 0, node:named_child_count() - 1 do
		local child = node:named_child(i)
		if not (skip_modules and call_head(child, bufnr) == "defmodule") then
			local found = find_attribute(child, bufnr, name, skip_modules)
			if found then
				return found
			end
		end
	end
end

-- The `do_block` of the nearest `defmodule` enclosing `node`.
local function enclosing_module_body(node, bufnr)
	local current = node:parent()
	while current do
		if call_head(current, bufnr) == "defmodule" then
			return child_of_type(current, "do_block")
		end
		current = current:parent()
	end
end

-- The value a body returns: its last expression, with a returned bare variable
-- resolved to the nearest preceding `var = value`.
local function return_expression(body, bufnr)
	if body:type() ~= "do_block" then
		return body
	end
	local count = body:named_child_count()
	if count == 0 then
		return body
	end
	local last = body:named_child(count - 1)
	if last:type() ~= "identifier" then
		return last
	end
	local var = node_text(last, bufnr)
	for i = count - 2, 0, -1 do
		local child = body:named_child(i)
		if child:type() == "binary_operator" then
			local operator = child:field("operator")[1]
			local left = child:field("left")[1]
			if
				operator
				and node_text(operator, bufnr) == "="
				and left
				and node_text(left, bufnr) == var
			then
				return child:field("right")[1] or last
			end
		end
	end
	return last
end

-- The value of the first `deps:` pair under `node`; a keyword list's own pairs
-- are checked before their values.
local function find_deps_value(node, bufnr)
	if node:type() == "keywords" then
		local value = keyword_value(node, "deps", bufnr)
		if value then
			return value
		end
	end
	for i = 0, node:named_child_count() - 1 do
		local found = find_deps_value(node:named_child(i), bufnr)
		if found then
			return found
		end
	end
end

-- The leading operand of a `++` chain (`deps() ++ extra()` -> `deps()`), else
-- `node` itself.
local function leading_operand(node, bufnr)
	while node:type() == "binary_operator" do
		local operator = node:field("operator")[1]
		if not (operator and node_text(operator, bufnr) == "++") then
			break
		end
		node = node:field("left")[1]
	end
	return node
end

-- The nodes holding dep lists, judged from the `deps:` value of project/0's
-- returned keyword list (anywhere in the file when there is no project/0):
--   an inline list           that list
--   `@name`                  the attribute's value in project/0's module
--   `name()`                 the first `name/0` there (`deps/0` without a key)
--   `name(args)`             every `name/N` clause there
-- A `++` chain value resolves through its leading operand.
local function dep_sources(root, bufnr)
	local project = find_definitions(root, bufnr, "project", 0, false, {})[1]
	local scope, scoped = root, false
	local search = root
	if project then
		local module_body = enclosing_module_body(project, bufnr)
		if module_body then
			scope, scoped = module_body, true
		end
		local body = definition_body(project, bufnr)
		search = body and return_expression(body, bufnr)
	end
	local name, arity = "deps", 0
	local value = search and find_deps_value(search, bufnr)
	if value then
		value = leading_operand(value, bufnr)
		if value:type() == "list" then
			return { value }
		end
		local attribute = attribute_operand(value, bufnr)
		if attribute then
			return { find_attribute(scope, bufnr, node_text(attribute, bufnr), scoped) }
		end
		name, arity = local_call(value, bufnr)
		if not name then
			return {}
		end
	end
	local defs = find_definitions(scope, bufnr, name, arity, scoped, {})
	local sources = {}
	for i = 1, arity == 0 and math.min(#defs, 1) or #defs do
		local body = definition_body(defs[i], bufnr)
		sources[#sources + 1] = body and return_expression(body, bufnr)
	end
	return sources
end

-- True when `tuple` sits inside another tuple under `source`: an option value
-- such as `system_env: [{:KEY, "value"}]`, not a dep.
local function nested_in_tuple(tuple, source)
	local node = tuple:parent()
	while node and not node:equal(source) do
		if node:type() == "tuple" then
			return true
		end
		node = node:parent()
	end
	return false
end

-- Appends the record for a `{:name, "requirement", ...}` tuple to `deps`.
local function add_tuple(deps, tuple, source, bufnr)
	local name, req = leading_pair(tuple)
	if
		not req
		or (name:type() ~= "atom" and name:type() ~= "quoted_atom")
		or req:type() ~= "string"
		or nested_in_tuple(tuple, source)
	then
		return
	end
	local row, col_start, _, col_end = req:range()
	deps[#deps + 1] = new_record({
		name = node_text(name, bufnr):gsub("^:[\"']?", ""):gsub("[\"']$", ""),
		tuple_text = node_text(tuple, bufnr),
		requirement = node_text(req, bufnr):sub(2, -2),
		row = row,
		col_start = col_start + 1,
		col_end = col_end - 1,
	})
end

-- True when `pair` sits in an option value: inside a tuple or under another key
-- (`foo: [path: "../foo"]`). A `do:`/`else:` branch is not an option.
local function is_option(pair, source, bufnr)
	local node = pair:parent()
	while node and not node:equal(source) do
		if node:type() == "tuple" then
			return true
		elseif node:type() == "pair" then
			local key = node_text(node:named_child(0), bufnr):match("^%w+")
			if key ~= "do" and key ~= "else" then
				return true
			end
		end
		node = node:parent()
	end
	return false
end

-- Appends the record for a `name: "requirement"` pair to `deps`. Only a value
-- that parses as a requirement counts; `[cd: "assets"]` is not a dep.
local function add_pair(deps, pair, source, bufnr)
	local key, req = leading_pair(pair)
	if not req or key:type() ~= "keyword" or req:type() ~= "string" then
		return
	end
	local requirement = node_text(req, bufnr):sub(2, -2)
	if not version.parse_range(requirement) or is_option(pair, source, bufnr) then
		return
	end
	local row, col_start, _, col_end = req:range()
	deps[#deps + 1] = new_record({
		name = node_text(key, bufnr):gsub("%s*:%s*$", ""),
		tuple_text = "{}",
		requirement = requirement,
		row = row,
		col_start = col_start + 1,
		col_end = col_end - 1,
	})
end

-- nil when the elixir parser is unavailable.
local function parse_treesitter(bufnr)
	local ok, lang_tree = pcall(vim.treesitter.get_parser, bufnr, "elixir")
	if not ok or not lang_tree then
		return nil
	end
	local root = lang_tree:parse()[1]:root()
	-- An ERROR node can swallow dep tuples; the line scanner has no such failure.
	if root:has_error() then
		return fallback.parse_lines(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))
	end
	compiled_query = compiled_query or vim.treesitter.query.parse("elixir", TS_QUERY)
	local deps = {}
	for _, source in ipairs(dep_sources(root, bufnr)) do
		for id, node in compiled_query:iter_captures(source, bufnr, 0, -1) do
			local add = compiled_query.captures[id] == "tuple" and add_tuple or add_pair
			add(deps, node, source, bufnr)
		end
	end
	return deps
end

--- Parse deps from a buffer. Returns dep records with 0-indexed `row`,
--- `col_start`, `col_end`.
function M.parse_buffer(bufnr)
	local deps = parse_treesitter(bufnr)
	if deps == nil then
		warn_once("Treesitter elixir parser unavailable; using pattern fallback")
		return fallback.parse_lines(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))
	end
	return deps
end

return M
