-- Line-scanning backend used when the Tree-sitter elixir parser is missing or
-- the tree has errors. Pure Lua; no Neovim APIs.

local version = require("hex-outdated.version")
local lexer = require("hex-outdated.parser.lexer")
local dep_record = require("hex-outdated.parser.dep")
local new_record = dep_record.new_record

-- `{:name, "` (or a quoted `:"name"`): a name atom immediately followed by a string.
local DEP_PATTERN = '{%s*:(["\']?)([%w_]+)%1%s*,%s*"'

-- `name: "`: an element of a keyword list.
local KEYWORD_PATTERN = '%f[%w_]([%l_][%w_]*):%s+"'

-- `name()`: a zero-arity call, followed when it is a list element.
local CALL_PATTERN = "%f[%w_]([%l_][%w_]*[!?]?)%(%s*%)"

-- Calls whose value is that of one of their branches.
local BRANCHING = { ["if"] = true, unless = true, case = true, cond = true }

-- A tuple must open on the scanned line but may wrap onto this many more.
local TUPLE_LOOKAHEAD = 2

-- Index-aligned views of the source: `code` has heredoc bodies blanked and
-- comments stripped, `masked` is `code` with literals masked, `net` is each
-- line's block depth change.
local function prepare(lines)
	local src = { code = {}, masked = {}, net = {} }
	for i, line in ipairs(lexer.mask_heredocs(lines)) do
		local code = lexer.strip_comment(line)
		local masked = lexer.mask_literals(code)
		src.code[i], src.masked[i], src.net[i] = code, masked, lexer.block_delta(masked)
	end
	return src
end

-- Converts an offset into the "\n"-join of `src.code` starting at line `i`
-- into a line number and column.
local function locate(src, i, pos)
	while pos > #src.code[i] + 1 do
		pos = pos - #src.code[i] - 1
		i = i + 1
	end
	return i, pos
end

-- Line and column of the bracket closing the one opened at line `i`, column
-- `s` (or of the first unmatched closer); the end of the source if none.
local function bracket_close(src, i, s)
	local depth = 0
	for j = i, #src.masked do
		local masked = src.masked[j]
		local k = j == i and s or 1
		while true do
			k = masked:find("[%[%]{}()]", k)
			if not k then
				break
			end
			depth = depth + (masked:sub(k, k):match("[%[{(]") and 1 or -1)
			if depth <= 0 then
				return j, k
			end
			k = k + 1
		end
	end
	return #src.masked, #src.masked[#src.masked]
end

-- Source text of the tuple whose `{` is at line `i`, column `s`.
local function tuple_text(src, i, s)
	local j, k = bracket_close(src, i, s)
	local text = table.concat(src.code, "\n", i, j)
	return text:sub(s, #text - #src.code[j] + k)
end

-- Last line of a `, do:` body starting on line `i`: where its brackets balance
-- and no `do:` or `++` is left waiting for its operand.
local function keyword_body_end(src, i)
	local depth, waiting = 0, false
	for j = i, #src.masked do
		local masked = src.masked[j]
		local _, opens = masked:gsub("[%[{(]", "")
		local _, closes = masked:gsub("[%]})]", "")
		depth = depth + opens - closes
		if masked:find("%S") then
			waiting = masked:find("%+%+%s*$") ~= nil or masked:find("%f[%w_]do%s*:%s*$") ~= nil
		end
		if depth <= 0 and not waiting then
			return j
		end
	end
	return #src.masked
end

-- Line ranges ({ first, last }) of every `defmodule` block, inner modules
-- before their parents. Unbalanced blocks are not recorded.
local function module_ranges(src)
	local stack = {}
	local ranges = {}
	for i, net in ipairs(src.net) do
		if net > 0 then
			-- A `defmodule` line's first opener is the module's own `do`.
			local is_module = src.masked[i]:match("^%s*defmodule%f[%W]") ~= nil
			for k = 1, net do
				stack[#stack + 1] = { first = i, module = is_module and k == 1 }
			end
		else
			for _ = 1, -net do
				local top = table.remove(stack)
				if not top then
					break
				end
				if top.module then
					ranges[#ranges + 1] = { first = top.first, last = i }
				end
			end
		end
	end
	return ranges
end

-- Set of lines in the innermost module containing line `head`, minus modules
-- nested in it; nil when no module encloses it.
local function module_scope(src, head)
	local ranges = module_ranges(src)
	local owner
	for _, range in ipairs(ranges) do
		if range.first <= head and head <= range.last then
			owner = range
			break
		end
	end
	if not owner then
		return nil
	end
	local scope = {}
	for i = owner.first, owner.last do
		scope[i] = true
	end
	for _, range in ipairs(ranges) do
		if range ~= owner and owner.first < range.first and range.last <= owner.last then
			for i = range.first, range.last do
				scope[i] = nil
			end
		end
	end
	return scope
end

-- Number of parameters or arguments in masked text: its top-level commas plus one,
-- 0 when blank.
local function arity_of(text)
	if not text:match("%S") then
		return 0
	end
	local depth, count = 0, 1
	for c in text:gmatch("[%[%]{}(),]") do
		if c == "," then
			if depth == 0 then
				count = count + 1
			end
		elseif c:match("[%[{(]") then
			depth = depth + 1
		else
			depth = depth - 1
		end
	end
	return count
end

-- Matcher fed consecutive masked lines; returns "block" or "keyword" on the
-- line that completes a `def`/`defp name` head of `arity`, else nil.
local function head_matcher(name, arity)
	local params -- parameter text of a head still awaiting its ")"
	local awaiting_do = false -- head ended in ","; its `do:` must open the next line

	local function classify(tail)
		-- A `when` guard may sit between the head and its body.
		local guarded = tail:find("^%s*when%f[^%w_]") ~= nil
		if tail:find(guarded and ",%s*do%s*:" or "^%s*,%s*do%s*:") then
			return "keyword"
		elseif tail:match(guarded and ",%s*$" or "^%s*,%s*$") then
			awaiting_do = true
			return nil
		end
		return "block"
	end

	return function(line)
		if awaiting_do then
			awaiting_do = false
			return line:match("^%s*do%s*:") and "keyword" or nil
		end
		local before, tail
		if params then
			before, tail = line:match("^(.-)%)(.*)$")
			if not before then
				params[#params + 1] = line
				return nil
			end
			params[#params + 1] = before
			before, params = table.concat(params), nil
		else
			local declared, after = line:match("^%s*defp?%s+([%w_!?]+)(.*)")
			if declared ~= name then
				return nil
			end
			local inner = after:match("^%s*%((.*)$")
			if not inner then
				return arity == 0 and classify(after) or nil
			end
			before, tail = inner:match("^(.-)%)(.*)$")
			if not before then
				params = { inner }
				return nil
			end
		end
		if arity_of(before) ~= arity then
			return nil
		end
		return classify(tail)
	end
end

-- The first `name/arity` definition at or after line `from` whose head is in
-- `scope` (nil: whole file): its head line, the last line of its body, and
-- its form.
local function find_definition(src, name, arity, scope, from)
	local match_head = head_matcher(name, arity)
	for i = from or 1, #src.masked do
		if scope == nil or scope[i] then
			local kind = match_head(src.masked[i])
			if kind == "keyword" then
				return i, keyword_body_end(src, i), kind
			elseif kind == "block" then
				local depth = src.net[i] - 1
				if depth < 0 then
					return i, i, kind
				end
				for j = i + 1, #src.net do
					depth = depth + src.net[j]
					if depth < 0 then
						return i, j - 1, kind
					end
				end
				return i, #src.net, kind
			end
		end
	end
	return nil
end

-- Operators that bind looser than `++`, `--` and `|>`: an expression with one of
-- them at its own level is none of the shapes `value_sources` reads.
local LOOSE = {}
for operator in ("|| && = == != === !== =~ < > <= >= | <- => & and or in when"):gmatch("%S+") do
	LOOSE[operator] = true
end

local CHAIN = { ["++"] = true, ["--"] = true, ["|>"] = true }

-- Word operators, which continue an expression across a line break.
local WORD_OPERATORS = { ["and"] = true, ["or"] = true, ["in"] = true, ["when"] = true }

-- Position after the `end` of the `do` or `fn` whose body starts at `pos`; the
-- end of `text` if none.
local function block_end(text, pos)
	local depth = 1
	while true do
		local first, last, word = text:find("%f[%w_]([%w_]+)", pos)
		if not first then
			return #text + 1
		end
		if text:sub(first - 1, first - 1) ~= ":" and text:sub(last + 1, last + 1) ~= ":" then
			if word == "do" or word == "fn" then
				depth = depth + 1
			elseif word == "end" then
				depth = depth - 1
				if depth == 0 then
					return last + 1
				end
			end
		end
		pos = last + 1
	end
end

-- The next token of masked `text` from `pos`: its start, the position after it,
-- and its text. A bracketed group is one token, given as its opening bracket,
-- and so is a `do` or `fn` block; either runs to the end when left open. nil at
-- the end of `text`.
local function next_token(text, pos)
	local first = text:find("[^ \t\r]", pos)
	if not first then
		return nil
	end
	local c = text:sub(first, first)
	if c == "(" or c == "[" or c == "{" then
		local pair = c == "(" and "^%b()()" or c == "[" and "^%b[]()" or "^%b{}()"
		return first, text:match(pair, first) or #text + 1, c
	end
	local word, rest = text:match("^([%w_]+[!?]?)()", first)
	if word then
		if text:sub(first - 1, first - 1):find("[:.]") or text:find("^:[^:]", rest) then
			return first, rest, "" -- an atom, a remote name or a key
		elseif word == "do" or word == "fn" then
			return first, block_end(text, rest), word
		end
		return first, rest, word
	end
	local operator, after = text:match("^([%+%-|&=<>~*/^!.]+)()", first)
	return first, after or first + 1, operator or c
end

-- True when the line break at `pos` falls inside an expression whose last token
-- before it is `previous`.
local function continues(text, pos, previous)
	if WORD_OPERATORS[previous] or previous:find("[%+%-|&=<>~*/^.,:]$") then
		return true
	end
	local following = text:find("%S", pos)
	if not following then
		return false
	end
	local _, _, token = next_token(text, following)
	return WORD_OPERATORS[token]
		or CHAIN[token]
		or token:find("^[|=>*/.]") ~= nil
		or token:find("^<[^<]") ~= nil
		or token:find("^&&") ~= nil
		or token:find("^!=") ~= nil
end

-- Position of what ends the expression at `pos` (a closing bracket, `end`, `;`,
-- a line break, a comma unless `statement`, or the end of `text`), and the set
-- of tokens at its own level; `loose` is set when one of them is in LOOSE.
local function expression_end(text, pos, statement)
	local seen, previous = {}, nil
	while true do
		local first, rest, token = next_token(text, pos)
		if not first then
			return #text + 1, seen
		elseif token == "\n" then
			if previous and not continues(text, first, previous) then
				return first, seen
			end
		elseif
			token:find("^[%]});]")
			or token == "end"
			or token == "else"
			or (token == "," and not statement)
		then
			return first, seen
		else
			seen[token] = true
			seen.loose = seen.loose or LOOSE[token]
			previous = token
		end
		pos = rest
	end
end

-- What the expression at `start` of `text`, the masked source from line `first`,
-- takes dep lists from: `{ name, arity }` for a local call, `{ attribute }` for
-- `@attribute`, `{ line, col }` of a `[`. The arguments of any call, both sides
-- of `++` and `|>` and the left side of `--` are read; anything else is not.
-- Also returns the `{ from, to }` ranges of `text` that `--` takes out.
local function value_sources(src, first, text, start)
	local sources, dropped = {}, {}
	local read_expression

	-- Reads comma-separated expressions from `pos`; returns their count, trailing
	-- `key: value` arguments being one.
	local function read_list(pos, nested)
		local count = 0
		while true do
			pos = text:find("%S", pos)
			if not pos or text:find("^[%]})]", pos) then
				return count
			end
			count = count + 1
			if text:find('^[%w_"?!]+:%s', pos) then
				return count
			end
			pos = read_expression(pos, true, nested)
			if text:sub(pos, pos) ~= "," then
				return count
			end
			pos = pos + 1
		end
	end

	-- Reads the call at `pos`, `piped` counting the argument a pipe passes it.
	-- Returns the position after it, nil when it is not a call. `stop` and `seen`
	-- describe the expression it is in.
	local function read_call(pos, piped, nested, stop, seen)
		local module, name, open = text:match("^([%w_.:]-)([%l_][%w_]*[!?]?)()%(", pos)
		local rest
		if name then
			rest = text:match("^%b()()", open) or stop
			open = open + 1
		elseif text:find("^[%w_.]+%.%(", pos) then
			open = text:find("(", pos, true)
			rest = text:match("^%b()()", open) or stop
			open = open + 1
		else
			-- `name arg, arg`: the arguments take the rest of the expression.
			module, name, open =
				text:match('^([%w_.:]-)([%l_][%w_]*[!?]?)[ \t]+()[%w_@:%[("&{~%%]', pos)
			if not name or name == "fn" or name == "not" or seen["do"] then
				return nil
			end
			rest = stop
		end
		local count = read_list(open, nested)
		if name and module == "" then
			sources[#sources + 1] = { name = name, arity = count + piped }
		end
		return rest
	end

	-- Reads one operand of a chain; returns the position after it, nil when it
	-- is none of the known shapes.
	local function read_operand(pos, piped, wrapped, nested, stop, seen)
		if piped then
			return read_call(pos, 1, nested, stop, seen)
		end
		local c = text:sub(pos, pos)
		if c == "(" then
			read_expression(pos + 1, wrapped, nested)
			return text:match("^%b()()", pos) or stop
		elseif c == "[" then
			if not nested then
				local line, col = locate(src, first, pos)
				sources[#sources + 1] = { line = line, col = col }
			end
			if wrapped then
				read_list(pos + 1, true)
			end
			return text:match("^%b[]()", pos) or stop
		elseif c == "@" then
			local attribute, rest = text:match("^@([%l_][%w_]*)()", pos)
			sources[#sources + 1] = attribute and { attribute = attribute }
			return rest
		end
		return read_call(pos, 0, nested, stop, seen)
	end

	-- Reads the expression at `pos` and returns the position of what ends it.
	--   wrapped  passed to a call, which may flatten it: read list elements too
	--   nested   inside a list that is already a source: only add references
	function read_expression(pos, wrapped, nested)
		local stop, seen = expression_end(text, pos)
		if seen.loose then
			return stop
		end
		wrapped = wrapped or seen["|>"]
		local operator
		while pos < stop do
			pos = text:find("%S", pos)
			if not pos or pos >= stop then
				break
			end
			local from, known = pos, #sources
			local rest
			if operator ~= "--" then
				rest = read_operand(pos, operator == "|>", wrapped, nested, stop, seen)
			end
			-- On to the next operator of the chain. Anything before it makes the
			-- operand a larger one, such as `name().field`, that is not read.
			local token_start, after, token = next_token(text, rest or pos)
			while token_start and token_start < stop do
				-- What `--` takes out runs through any `++` or `--` after it.
				if operator == "--" and token == "|>" or operator ~= "--" and CHAIN[token] then
					break
				elseif token ~= "\n" then
					rest = nil
				end
				token_start, after, token = next_token(text, after)
			end
			if not rest then
				for i = #sources, known + 1, -1 do
					sources[i] = nil
				end
			end
			if operator == "--" and not nested then
				dropped[#dropped + 1] = { from, math.min(token_start or stop, stop) - 1 }
			end
			operator, pos = token, after or stop
		end
		return stop
	end

	read_expression(start, false, false)
	return sources, dropped
end

-- The sources of the first `deps:` key in lines first..last, or the `deps/0`
-- function when there is no key.
local function deps_sources(src, first, last)
	local text = table.concat(src.masked, "\n", first, last)
	local _, key_end = text:find("%f[%w_]deps%s*:")
	if not key_end then
		return { { name = "deps", arity = 0 } }
	end
	return (value_sources(src, first, text, key_end + 1))
end

-- The sources in the value of the first `@name value` definition in `scope`
-- (nil: whole file).
local function attribute_sources(src, name, scope)
	for i, masked in ipairs(src.masked) do
		local _, head_end = masked:find("^%s*@" .. name .. "%f[^%w_]")
		if head_end and (scope == nil or scope[i]) then
			return (value_sources(src, i, table.concat(src.masked, "\n", i), head_end + 1))
		end
	end
	return {}
end

-- The variable a block body returns when its last expression is a bare name.
local function returned_variable(src, head, last)
	for j = last, head + 1, -1 do
		if src.code[j]:match("%S") then
			return src.code[j]:match("^%s*([%a_][%w_]*)%s*$")
		end
	end
	return nil
end

-- Position in `text`, the masked source of a definition, of the value it
-- returns: a block's last expression, with a returned bare variable resolved to
-- the nearest preceding `var = value`. nil for an empty body.
local function returned_value(text, kind)
	if kind == "keyword" then
		return text:match("%f[%w_]do%s*:%s*()")
	end
	local starts = {}
	local pos = text:match("%f[%w_]do%f[^%w_]()")
	while pos do
		pos = text:find("[^%s;%]})]", pos)
		if not pos then
			break
		end
		local stop = expression_end(text, pos, true)
		if stop == pos then
			break -- the body's own `end`
		end
		starts[#starts + 1] = pos
		pos = stop
	end
	local last = starts[#starts]
	local variable = last and text:match("^([%a_][%w_]*)%s*$", last)
	for i = variable and #starts - 1 or 0, 1, -1 do
		local value = text:match("^" .. variable .. "%s*=()[^=~>]", starts[i])
		if value then
			return value
		end
	end
	return last
end

-- Blanks the range from offset `from` to `to` of the "\n"-join of `src.masked`
-- starting at line `first`, so nothing in it is read as a dep.
local function blank(src, first, from, to)
	local line, col = locate(src, first, from)
	local last, last_col = locate(src, first, to)
	for i = line, last do
		local s = i == line and col or 1
		local e = i == last and last_col or #src.masked[i]
		for _, view in ipairs({ src.code, src.masked }) do
			view[i] = view[i]:sub(1, s - 1) .. (" "):rep(e - s + 1) .. view[i]:sub(e + 1)
		end
	end
end

-- The calls and attributes a body on lines head..last composes its list from:
-- those of the value it returns, and operands of `++` elsewhere, such as in an
-- `if` branch. Assignments to anything but the returned variable don't count.
-- Lists in the body are left to `scan`; those `--` takes out are blanked.
local function body_references(src, head, last, kind, returned)
	local text = table.concat(src.masked, "\n", head, last)
	local references = {}
	local value = returned_value(text, kind)
	if value then
		local sources, dropped = value_sources(src, head, text, value)
		for _, source in ipairs(sources) do
			if not source.line then
				references[#references + 1] = source
			end
		end
		for _, range in ipairs(dropped) do
			blank(src, head, range[1], range[2])
		end
		if #dropped > 0 then
			text = table.concat(src.masked, "\n", head, last)
		end
	end

	local function composes(first, rest)
		local before = text:sub(1, first - 1)
		if before:find("[%w_.]$") then
			return false -- `Module.fn()`, or the tail of a longer name
		end
		local assigned = before:match("([^\n]*)$"):match("^%s*([%a_][%w_]*)%s*=")
		if assigned and assigned ~= returned then
			return false
		end
		return before:find("%+%+%s*$") ~= nil or text:find("^%s*%+%+", rest) ~= nil
	end

	for first, name, args, rest in text:gmatch("()([%l_][%w_!?]*)(%b())()") do
		if composes(first, rest) then
			references[#references + 1] = { name = name, arity = arity_of(args:sub(2, -2)) }
		end
	end
	for first, attribute, rest in text:gmatch("()@([%l_][%w_]*)()") do
		if composes(first, rest) then
			references[#references + 1] = { attribute = attribute }
		end
	end
	return references
end

-- Position of the value after a `->` at the top level of `text` between `pos`
-- and `stop`: the statement starting at `pos` opens a clause.
local function after_arrow(text, pos, stop)
	while true do
		local first, rest, token = next_token(text, pos)
		if not first or first >= stop then
			return nil
		elseif token == "->" then
			return text:find("%S", rest)
		end
		pos = rest
	end
end

-- Calls `found` with the position of each tuple the expression at `pos` of
-- `text` can evaluate to (itself, or the last expression of each branch of an
-- `if`, `unless`, `case` or `cond`), and `call` with the name of each `name()`
-- in such a place.
local function returned_tuples(text, pos, found, call)
	local read_block

	local function read(at)
		at = text:find("%S", at)
		if not at then
			return
		end
		local word, after = text:match("^([%l_][%w_]*[!?]?)()", at)
		if BRANCHING[word] then
			-- The commas of the `do:` form are part of the expression.
			local stop = expression_end(text, at, true)
			local from = after
			while true do
				local first, rest, token = next_token(text, from)
				if not first or first >= stop then
					return
				elseif token == "do" then
					return read_block(first + 2)
				end
				local value = text:match("^do%s*:%s*()", first)
					or text:match("^else%s*:%s*()", first)
				if value then
					read(value)
				end
				from = rest
			end
		end
		local c = text:sub(at, at)
		if c == "(" then
			return read_block(at + 1)
		end
		local rest = c == "{" and text:match("^%b{}()", at)
			or word and text:match("^%(%s*%)()", after)
		if not rest then
			return
		end
		local following = next_token(text, rest)
		if following and following < expression_end(text, at) then
			return -- the tuple or call is part of a larger expression
		elseif c == "{" then
			found(at)
		else
			call(word)
		end
	end

	-- Reads the last expression of each branch in the statements from `at` to
	-- the `end` or `)` closing them.
	function read_block(at)
		local last
		while true do
			at = text:find("[^%s;]", at)
			if not at then
				break
			end
			if text:find("^else%f[^%w_]", at) then
				if last then
					read(last)
				end
				last, at = nil, at + 4
			else
				local stop, seen = expression_end(text, at, true)
				if stop == at then
					break
				end
				local value = seen["->"] and after_arrow(text, at, stop)
				if value and last then
					read(last)
				end
				last, at = value or at, stop
			end
		end
		if last then
			read(last)
		end
	end

	read(pos)
end

-- Bracket/assignment tracker. A tuple counts only inside a list that is not
-- an assignment RHS (`statuses = [...]`), except a list assigned to the
-- variable the body returns. `stack` holds the kind of every open `[`: "assign",
-- "option" (the value of a key other than `do`/`else`) or "list"; `assign` and
-- `option` count theirs. `braces` counts open `{`; `brackets` holds every open
-- bracket, innermost last. `assign_scope` is the indent
-- of a line ending in a bare `=`: more-indented lines are its RHS and excluded.
local function new_state(returned_var)
	return {
		stack = {},
		assign = 0,
		option = 0,
		braces = 0,
		brackets = {},
		last_sig = "",
		prev_sig = "",
		last_ident = "",
		cur_ident = "",
		returned_var = returned_var,
		assign_scope = nil,
		col = 1,
	}
end

-- Feeds masked columns `state.col` .. `to - 1` to the tracker.
local function advance_brackets(state, masked, to)
	for k = state.col, to - 1 do
		local ch = masked:sub(k, k)
		if ch:match("[%w_]") then
			state.cur_ident = state.cur_ident .. ch
			state.prev_sig, state.last_sig = state.last_sig, ch
		else
			if state.cur_ident ~= "" then
				state.last_ident, state.cur_ident = state.cur_ident, ""
			end
			if ch == "[" then
				-- A lone `=` (not `==`, `>=`, `<=`, `!=`, `~=`) marks an assignment.
				local p = state.prev_sig
				local is_assign = state.last_sig == "="
					and p ~= ">"
					and p ~= "<"
					and p ~= "!"
					and p ~= "~"
					and p ~= "="
					and state.last_ident ~= state.returned_var
				local is_option = state.last_sig == ":"
					and state.last_ident ~= "do"
					and state.last_ident ~= "else"
				local kind = is_assign and "assign" or is_option and "option" or "list"
				state.stack[#state.stack + 1] = kind
				if kind ~= "list" then
					state[kind] = state[kind] + 1
				end
			elseif ch == "]" then
				local popped = table.remove(state.stack)
				if popped and popped ~= "list" then
					state[popped] = state[popped] - 1
				end
			elseif ch == "{" then
				state.braces = state.braces + 1
			elseif ch == "}" then
				state.braces = math.max(state.braces - 1, 0)
			end
			if ch:match("[%[{(]") then
				state.brackets[#state.brackets + 1] = ch
			elseif ch:match("[%]})]") then
				state.brackets[#state.brackets] = nil
			end
			if not ch:match("%s") then
				state.prev_sig, state.last_sig = state.last_sig, ch
			end
		end
	end
	state.col = math.max(state.col, to)
end

-- The next candidate in `window` from `pos`: its start, the index of the
-- requirement's opening quote (of a call, its last character), its name, and
-- its kind: "tuple", "keyword" or "call".
local function next_candidate(window, pos)
	local s, quote, _, name = window:find(DEP_PATTERN, pos)
	local kind = "tuple"
	local key, key_quote, key_name = window:find(KEYWORD_PATTERN, pos)
	if key and (not s or key < s) then
		s, quote, name, kind = key, key_quote, key_name, "keyword"
	end
	local call, call_end, call_name = window:find(CALL_PATTERN, pos)
	if call and (not s or call < s) then
		return call, call_end, call_name, "call"
	end
	return s, quote, name, kind
end

-- Appends the record for the dep whose tuple or keyword starts at line `i`,
-- column `s`, its requirement quoted at offset `quote` from there. A keyword's
-- value must parse as a requirement.
local function add_record(src, i, s, quote, name, is_tuple, deps)
	local row, at = locate(src, i, quote)
	local requirement = src.code[row]:match('^([^"]*)"', at + 1)
	if requirement and (is_tuple or version.parse_range(requirement)) then
		deps[#deps + 1] = new_record({
			name = name,
			tuple_text = is_tuple and tuple_text(src, i, s) or "{}",
			requirement = requirement,
			row = row - 1,
			col_start = at,
			col_end = at + #requirement,
		})
	end
end

-- True when the call ending at offset `close` from line `i` is followed by what
-- ends a list element.
local function ends_element(src, i, close)
	local row, at = locate(src, i, close)
	local after = src.masked[row]:match("^%s*(%S)", at + 1)
	while not after and row < #src.masked do
		row = row + 1
		after = src.masked[row]:match("^%s*(%S)")
	end
	return after == "," or after == "]"
end

-- Emits every dep opening from line `first`, column `col` to `last`, `last_col`
-- that sits directly in a dep list, and appends to `elements` the name of every
-- `name()` that is a direct element of one. A tuple opened inside another tuple
-- on its own line (`system_env: [{:KEY, "value"}]`) is an option value. A
-- keyword element counts only outside every tuple and option value.
local function scan(src, first, col, last, last_col, state, deps, elements)
	for i = first, last do
		local code, masked = src.code[i], src.masked[i]
		local indent = #code:match("^%s*")
		if state.assign_scope and code:match("%S") and indent <= state.assign_scope then
			state.assign_scope = nil
		end
		local excluded = state.assign_scope ~= nil
		state.col = i == first and col or 1
		local window = table.concat(src.code, "\n", i, math.min(i + TUPLE_LOOKAHEAD, #src.code))
		local pos = state.col
		while true do
			local s, quote, name, kind = next_candidate(window, pos)
			if not s or s > (i == last and last_col or #code) then
				break
			end
			advance_brackets(state, masked, s)
			local placed
			if kind == "tuple" then
				local _, opens = masked:sub(1, s - 1):gsub("{", "")
				local _, closes = masked:sub(1, s - 1):gsub("}", "")
				placed = masked:sub(s, s) == "{" and opens <= closes
			else
				placed = masked:sub(s, s) ~= '"'
					and state.last_sig:find("^[%[,]$")
					and state.braces == 0
					and state.option == 0
				if kind == "call" then
					placed = placed
						and state.brackets[#state.brackets] == "["
						and ends_element(src, i, quote)
				end
			end
			if placed and not excluded and #state.stack > 0 and state.assign == 0 then
				if kind == "call" then
					elements[#elements + 1] = name
				else
					add_record(src, i, s, quote, name, kind == "tuple", deps)
				end
			end
			pos = s + 1
		end
		advance_brackets(state, masked, #masked + 1)
		if not excluded and state.assign_scope == nil then
			local target = code:match("([%a_][%w_!?]*)%s*=%s*$")
			if target and target ~= state.returned_var then
				state.assign_scope = indent
			end
		end
	end
end

--- Parse dependency tuples out of mix.exs lines. Returns dep records with
--- 0-indexed `row`, `col_start`, `col_end`.
local function parse_lines(lines)
	local deps = {}
	if #lines == 0 then
		return deps
	end
	local src = prepare(lines)
	-- project/0 names the dep list and its module bounds where the dep
	-- function may live; without it, the whole file is searched.
	local project, project_last = find_definition(src, "project", 0)
	local scope = project and module_scope(src, project)
	local visited, returning, elements = {}, {}, {}

	local function visit(sources)
		for _, source in ipairs(sources) do
			local key = source.attribute and "@" .. source.attribute
				or source.name and source.name .. "/" .. source.arity
			if source.line then
				local last, last_col = bracket_close(src, source.line, source.col)
				local state = new_state(nil)
				scan(src, source.line, source.col, last, last_col, state, deps, elements)
			elseif not visited[key] then
				visited[key] = true
				if source.attribute then
					visit(attribute_sources(src, source.attribute, scope))
				else
					-- name/0 has one definition; every clause of a name/N contributes.
					local from = 1
					repeat
						local head, last, kind =
							find_definition(src, source.name, source.arity, scope, from)
						if not head then
							break
						end
						local returned = kind == "block" and returned_variable(src, head, last)
							or nil
						local references = body_references(src, head, last, kind, returned)
						local state = new_state(returned)
						scan(src, head, 1, last, #src.code[last], state, deps, elements)
						visit(references)
						from = last + 1
					until source.arity == 0
				end
			end
		end
	end

	-- Adds the deps of the tuples `name/0` returns outside any list.
	local function add_returning(name)
		if returning[name] then
			return
		end
		returning[name] = true
		local head, last, kind = find_definition(src, name, 0, scope)
		if not head then
			return
		end
		local text = table.concat(src.masked, "\n", head, last)
		local value = returned_value(text, kind)
		if not value then
			return
		end
		returned_tuples(text, value, function(pos)
			local i, s = locate(src, head, pos)
			local window = table.concat(src.code, "\n", i, math.min(i + TUPLE_LOOKAHEAD, #src.code))
			local first, quote, _, dep_name = window:find(DEP_PATTERN, s)
			if first == s then
				add_record(src, i, s, quote, dep_name, true, deps)
			end
		end, add_returning)
	end

	visit(deps_sources(src, project or 1, project_last or #src.masked))
	-- `elements` grows while it is read.
	for _, name in ipairs(elements) do
		visit({ { name = name, arity = 0 } })
		add_returning(name)
	end
	return dep_record.sort_records(deps)
end

return {
	parse_lines = parse_lines,
}
