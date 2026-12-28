-- Dependency extraction from a mix.exs buffer: Tree-sitter when the elixir
-- parser is installed and the tree is error-free, else `parser.fallback`.

local M = {}

local version = require("hex-outdated.version")
local dep_record = require("hex-outdated.parser.dep")
local new_record = dep_record.new_record
local fallback = require("hex-outdated.parser.fallback")

-- Dep candidates: `{:name, ...}` elements and `name: value` pairs of a list.
local TS_QUERY = "(list (tuple) @tuple) (list (keywords (pair) @pair))"

-- What a source composes its list from: a call that is a list element, and `++`.
local COMPOSE_QUERY = '(list (call) @element) (binary_operator operator: "++") @concat'

local compiled_query, compiled_compose

-- Calls whose value is that of one of their branches.
local BRANCHING = { ["if"] = true, unless = true, case = true, cond = true }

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

-- The named children that aren't comments.
local function code_children(node)
	local children = {}
	for child in node:iter_children() do
		if child:named() and child:type() ~= "comment" then
			children[#children + 1] = child
		end
	end
	return children
end

-- The first two of them: a pair's key and value, a tuple's name and requirement.
local function leading_pair(node)
	local children = code_children(node)
	return children[1], children[2]
end

-- The value of the `name:` pair in a `keywords` node.
local function keyword_value(keywords, name, bufnr)
	for i = 0, keywords:named_child_count() - 1 do
		local pair = keywords:named_child(i)
		local key, value = leading_pair(pair)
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
		return name, args and #code_children(args) or 0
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
			return code_children(args)[1]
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
	local expressions = code_children(body)
	local last = expressions[#expressions]
	if not last then
		return body
	end
	if last:type() ~= "identifier" then
		return last
	end
	local var = node_text(last, bufnr)
	for i = #expressions - 1, 1, -1 do
		local child = expressions[i]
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

-- `node` without the parentheses around it.
local function unwrap_parens(node)
	while node:type() == "block" do
		local children = code_children(node)
		if #children ~= 1 then
			break
		end
		node = children[1]
	end
	return node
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

-- True when `node` sits in an option value: inside a tuple or under another key
-- (`foo: [path: "../foo"]`). A `do:`/`else:` branch is not an option.
local function is_option(node, source, bufnr)
	local parent = node:parent()
	while parent and not parent:equal(source) do
		if parent:type() == "tuple" then
			return true
		elseif parent:type() == "pair" then
			local key = node_text(parent:named_child(0), bufnr):match("^%w+")
			if key ~= "do" and key ~= "else" then
				return true
			end
		end
		parent = parent:parent()
	end
	return false
end

-- True when `node` is assigned, under `source`, to a variable: the value the
-- body returns is already resolved to `source`, so this one is something else.
local function assigned(node, source, bufnr)
	local parent = node:parent()
	while parent and not parent:equal(source) do
		if parent:type() == "binary_operator" and operator_is(parent, bufnr, "=") then
			return true
		end
		parent = parent:parent()
	end
	return false
end

-- The nodes holding dep lists, judged from the `deps:` value of project/0's
-- returned keyword list (anywhere in the file when there is no project/0):
--   an inline list           that list
--   `@name`                  the attribute's value in project/0's module
--   `name()`                 the first `name/0` there (`deps/0` without a key)
--   `name(args)`             every `name/N` clause there, and the arguments
--   `Module.name(args)`      the arguments
--   `a ++ b`                 both operands
--   `a -- b`                 `a`; `b` lists what is taken out
--   `a |> name(args)`        `a`, then `name` called with one more argument
-- The same shapes are followed inside the attributes and functions reached this
-- way; any other expression a body returns is itself a node to search for lists.
-- In those lists, a `name()` element is followed too, and so is a `++` operand.
-- The second result is the tuples such an element's function returns outside
-- any list.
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
	local sources, visited = {}, {}
	local tuples, returning = {}, {}
	local add_value

	-- Follows `name/arity` where the scope defines it.
	local function add_call(name, arity)
		local key = name .. "/" .. arity
		if visited[key] then
			return
		end
		visited[key] = true
		local defs = find_definitions(scope, bufnr, name, arity, scoped, {})
		for i = 1, arity == 0 and math.min(#defs, 1) or #defs do
			local body = definition_body(defs[i], bufnr)
			if body then
				add_value(return_expression(body, bufnr), true)
			end
		end
	end

	local function add_attribute(name)
		if visited["@" .. name] then
			return
		end
		visited["@" .. name] = true
		local value = find_attribute(scope, bufnr, name, scoped)
		if value then
			add_value(value, true)
		end
	end

	-- Adds what the call `node` takes dep lists from; `piped` counts the
	-- argument a pipe passes it.
	local function add_call_value(node, piped, returned, nested)
		local name, arity = local_call(node, bufnr)
		if name then
			add_call(name, arity + piped)
		end
		local args = child_of_type(node, "arguments")
		for _, arg in ipairs(args and code_children(args) or {}) do
			add_value(arg, returned, true, nested)
		end
	end

	-- Adds what the expression `node` takes dep lists from.
	--   returned  a body's value: search it for lists when it has no known shape
	--   wrapped   passed to a call, which may flatten it: read list elements too
	--   nested    inside a list that is already a source: only follow references
	function add_value(node, returned, wrapped, nested)
		node = unwrap_parens(node)
		local node_type = node:type()
		if node_type == "binary_operator" then
			local left, right = node:field("left")[1], node:field("right")[1]
			if operator_is(node, bufnr, "++") then
				add_value(left, returned, wrapped, nested)
				return add_value(right, returned, wrapped, nested)
			elseif operator_is(node, bufnr, "--") then
				return add_value(left, returned, wrapped, nested)
			elseif operator_is(node, bufnr, "|>") then
				add_value(left, returned, true, nested)
				if right:type() == "call" and not child_of_type(right, "do_block") then
					return add_call_value(right, 1, returned, nested)
				end
				node = right
			end
		elseif node_type == "call" and not child_of_type(node, "do_block") then
			return add_call_value(node, 0, returned, nested)
		elseif node_type == "list" then
			if not nested then
				sources[#sources + 1] = node
			end
			for _, element in ipairs(wrapped and code_children(node) or {}) do
				add_value(element, false, true, true)
			end
			return
		end
		local attribute = attribute_operand(node, bufnr)
		if attribute then
			add_attribute(node_text(attribute, bufnr))
		elseif returned and not nested then
			sources[#sources + 1] = node
		end
	end

	local add_returned

	-- Adds the tuples `name/0` returns.
	local function add_returning(name)
		if returning[name] then
			return
		end
		returning[name] = true
		local def = find_definitions(scope, bufnr, name, 0, scoped, {})[1]
		local body = def and definition_body(def, bufnr)
		if body then
			add_returned(return_expression(body, bufnr))
		end
	end

	-- Adds the tuples the expression `node` can evaluate to: itself, the last
	-- expression of each branch, or what a `name()` in that place returns.
	function add_returned(node)
		node = unwrap_parens(node)
		local node_type = node:type()
		if node_type == "tuple" then
			tuples[#tuples + 1] = node
		elseif node_type == "stab_clause" then
			local body = node:field("right")[1]
			if body then
				add_returned(body)
			end
		elseif
			node_type == "do_block"
			or node_type == "else_block"
			or node_type == "body"
			or node_type == "block"
		then
			local last
			for _, child in ipairs(code_children(node)) do
				local child_type = child:type()
				if child_type == "stab_clause" or child_type == "else_block" then
					add_returned(child)
				else
					last = child
				end
			end
			if last then
				add_returned(last)
			end
		elseif node_type == "call" then
			local name, args = call_head(node, bufnr)
			local block = child_of_type(node, "do_block")
			if BRANCHING[name] then
				if block then
					return add_returned(block)
				end
				local keywords = args and child_of_type(args, "keywords")
				for _, key in ipairs(keywords and { "do", "else" } or {}) do
					local value = keyword_value(keywords, key, bufnr)
					if value then
						add_returned(value)
					end
				end
			elseif name and not block and select(2, local_call(node, bufnr)) == 0 then
				add_returning(name)
			end
		end
	end

	local value = search and find_deps_value(search, bufnr)
	if value then
		add_value(value, false)
	else
		add_call("deps", 0)
	end

	compiled_compose = compiled_compose or vim.treesitter.query.parse("elixir", COMPOSE_QUERY)
	-- `sources` grows while it is read.
	for _, source in ipairs(sources) do
		for id, node in compiled_compose:iter_captures(source, bufnr, 0, -1) do
			if not is_option(node, source, bufnr) then
				if compiled_compose.captures[id] == "element" then
					local name, arity = local_call(node, bufnr)
					if name and arity == 0 and not child_of_type(node, "do_block") then
						add_call(name, 0)
						add_returning(name)
					end
				elseif not assigned(node, source, bufnr) then
					for _, side in ipairs({ node:field("left")[1], node:field("right")[1] }) do
						local operand = unwrap_parens(side)
						if local_call(operand, bufnr) or attribute_operand(operand, bufnr) then
							add_value(operand, false)
						end
					end
				end
			end
		end
	end
	return sources, tuples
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
	local sources, tuples = dep_sources(root, bufnr)
	for _, source in ipairs(sources) do
		for id, node in compiled_query:iter_captures(source, bufnr, 0, -1) do
			local add = compiled_query.captures[id] == "tuple" and add_tuple or add_pair
			add(deps, node, source, bufnr)
		end
	end
	for _, tuple in ipairs(tuples) do
		add_tuple(deps, tuple, tuple:parent(), bufnr)
	end
	return dep_record.sort_records(deps)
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
