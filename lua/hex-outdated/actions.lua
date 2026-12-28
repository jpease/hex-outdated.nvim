local config = require("hex-outdated.config")
local core = require("hex-outdated.core")
local version = require("hex-outdated.version")

local M = {}

local function context_is_current(win, bufnr, cursor)
	if
		not (
			vim.api.nvim_win_is_valid(win)
			and vim.api.nvim_buf_is_valid(bufnr)
			and vim.api.nvim_get_current_win() == win
			and vim.api.nvim_get_current_buf() == bufnr
		)
	then
		return false
	end
	local current = vim.api.nvim_win_get_cursor(win)
	return not cursor or (current[1] == cursor[1] and current[2] == cursor[2])
end

--- True when `bufnr` is valid and `dep` was analyzed at its current changedtick
--- (a dep without a changedtick counts as fresh). Warns unless `silent`.
local function is_fresh(bufnr, dep, silent)
	if not vim.api.nvim_buf_is_valid(bufnr) then
		return false
	end
	if dep.changedtick and vim.api.nvim_buf_get_changedtick(bufnr) ~= dep.changedtick then
		if not silent then
			vim.notify(
				"hex-outdated: dependency changed since it was analyzed; refresh and try again",
				vim.log.levels.WARN
			)
		end
		return false
	end
	return true
end

local function replace_requirement(bufnr, dep, replacement)
	if not is_fresh(bufnr, dep) then
		return false
	end
	if not vim.bo[bufnr].modifiable then
		vim.notify("hex-outdated: buffer is not modifiable", vim.log.levels.WARN)
		return false
	end
	local ok, current =
		pcall(vim.api.nvim_buf_get_text, bufnr, dep.row, dep.col_start, dep.row, dep.col_end, {})
	if not ok or (dep.requirement and current[1] ~= dep.requirement) then
		vim.notify(
			"hex-outdated: dependency position is stale; refresh and try again",
			vim.log.levels.WARN
		)
		return false
	end
	vim.api.nvim_buf_set_text(bufnr, dep.row, dep.col_start, dep.row, dep.col_end, { replacement })
	-- Re-analyze now rather than on the debounce, so the next action sees fresh
	-- deps even with auto_update off.
	core.analyze(bufnr)
	return true
end

-- The operator to preserve when inserting a version: the classified `dep.op`,
-- else parsed from the requirement (deps whose fetch failed are unclassified).
local function dep_op(dep)
	if dep.op then
		return dep.op
	end
	local req = dep.requirement and version.parse_requirement(dep.requirement)
	return req and req.op
end

-- Note describing where the requirement sits relative to the latest release.
local function requirement_note(status)
	if status == "up_to_date" then
		return "allows latest"
	elseif status == "upgradable" or status == "outdated" then
		return "excludes latest"
	elseif status == "retired" then
		return "only retired releases match"
	elseif status == "invalid" then
		return "no published match"
	elseif status == "error" then
		return "fetch failed"
	elseif status == "rate_limited" then
		return "waiting for the rate limit"
	elseif status == "unknown" then
		return "not analyzed (unsupported requirement)"
	end
	return "checking…"
end

--- Build the detail-float rows for a dep (pure; no Neovim APIs).
function M._info_lines(dep)
	local lines = { dep.name or "?" }
	local req_note = dep.not_found and "package not found" or requirement_note(dep.status)
	lines[#lines + 1] = string.format("requirement  %s   %s", dep.requirement or "?", req_note)
	if dep.locked then
		local note
		if dep.requirement and version.out_of_range(dep.requirement, dep.locked) then
			note = "not satisfied by requirement"
		elseif dep.latest and version.is_behind(dep.locked, dep.latest) then
			note = "behind latest"
		elseif dep.latest then
			note = "up to date"
		else
			note = ""
		end
		lines[#lines + 1] = string.format("locked       %s   %s", dep.locked, note)
	else
		lines[#lines + 1] = "locked       (not in mix.lock)"
	end
	local latest_str
	if dep.latest then
		-- An error alongside a version means the result is the retained stale one.
		latest_str = dep.error and string.format("%s   cached (%s)", dep.latest, dep.error)
			or dep.latest
	elseif dep.status == "error" or dep.status == "rate_limited" then
		latest_str = string.format("unavailable (%s)", dep.error or "fetch failed")
	elseif dep.error and not dep.not_found then
		latest_str = string.format("unavailable (%s)", dep.error)
	elseif dep.status == nil or dep.status == "loading" then
		latest_str = "loading"
	else
		latest_str = "none"
	end
	lines[#lines + 1] = string.format("latest       %s", latest_str)
	for _, advisory in ipairs(dep.advisories or {}) do
		local rating = advisory.rating and " (" .. advisory.rating .. ")" or ""
		lines[#lines + 1] = string.format("advisory     %s%s", advisory.id, rating)
		if advisory.summary then
			lines[#lines + 1] = "             " .. advisory.summary:gsub("%s+", " ")
		end
	end
	return lines
end

--- Return the dep at zero-based `row`/`col`, preferring the exact span match,
--- then the nearest dep with span metadata, then the first span-less dep on the
--- row; nil when none match (pure; no Neovim APIs).
function M.dep_at_position(deps, row, col)
	local nearest
	local nearest_distance
	for _, dep in ipairs(deps or {}) do
		if dep.row == row then
			if dep.col_start and dep.col_end then
				if col >= dep.col_start and col < dep.col_end then
					return dep
				end
				local distance
				if col < dep.col_start then
					distance = dep.col_start - col
				else
					distance = col - dep.col_end
				end
				if nearest_distance == nil or distance < nearest_distance then
					nearest = dep
					nearest_distance = distance
				end
			elseif not nearest then
				nearest = dep
			end
		end
	end
	return nearest
end

--- Return the dep whose row matches the cursor, or nil.
function M.dep_at_cursor(deps)
	local cursor = vim.api.nvim_win_get_cursor(0)
	return M.dep_at_position(deps, cursor[1] - 1, cursor[2])
end

--- Open the package's hex.pm page in a browser.
function M.open(bufnr, dep)
	if not dep then
		vim.notify("hex-outdated: no dependency on this line", vim.log.levels.INFO)
		return
	end
	if not is_fresh(bufnr, dep) then
		return
	end
	local url = "https://hex.pm/packages/" .. (dep.package or dep.name)
	local opened, err = vim.ui.open(url)
	if not opened then
		vim.notify(
			"hex-outdated: could not open " .. url .. (err and (": " .. err) or ""),
			vim.log.levels.WARN
		)
	end
end

-- Build a requirement string for an inserted version, preserving the operator style.
-- Prerelease versions always keep the full version string under ~> so the operand
-- actually selects the chosen release (a stable ~> x.y operand would not match it).
local function format_operator(dep, op, operand)
	local raw = dep.requirement or ""
	local leading, _, spacing = raw:match("^(%s*)([~><=!]+)(%s*)")
	local trailing = raw:match("(%s*)$")
	if not leading then
		leading, spacing = "", " "
	end
	return leading .. op .. spacing .. operand .. trailing
end

local function requirement_for(dep, version_str)
	local op = dep_op(dep)
	-- Without a single operator to keep, or with one that would exclude the
	-- chosen version (`<`, `>`, `!=`), fall back to a pessimistic one.
	if not op or not version.matches(op .. " " .. version_str, version_str) then
		op = "~>"
	end
	if op == "~>" then
		if version_str:find("-", 1, true) then
			return format_operator(dep, op, version_str)
		end
		local req = dep.requirement and version.parse_requirement(dep.requirement)
		if req and req.op == "~>" and req.version.precision >= 3 then
			local major, minor, patch = version_str:match("^(%d+)%.(%d+)%.(%d+)")
			if major then
				return format_operator(dep, op, string.format("%s.%s.%s", major, minor, patch))
			end
		end
		local major, minor = version_str:match("^(%d+)%.(%d+)")
		if major then
			return format_operator(dep, op, string.format("%s.%s", major, minor))
		end
	end
	if op == "==" and dep.requirement and dep.requirement:match("^%s*%d") then
		local leading = dep.requirement:match("^(%s*)")
		local trailing = dep.requirement:match("(%s*)$")
		return leading .. version_str .. trailing
	end
	return format_operator(dep, op, version_str)
end

local function rewrite_to_latest(bufnr, dep)
	if not dep.suggested then
		local rewritable = { upgradable = true, outdated = true, retired = true }
		if rewritable[dep.status] then
			vim.notify(
				string.format(
					"hex-outdated: no automatic rewrite for '%s' requirements; "
						.. "use :HexOutdated versions to choose one",
					dep_op(dep) or dep.requirement or "?"
				),
				vim.log.levels.INFO
			)
			return
		end
		vim.notify("hex-outdated: nothing to upgrade on this line", vim.log.levels.INFO)
		return
	end
	replace_requirement(bufnr, dep, requirement_for(dep, dep.latest))
end

-- Statuses that say nothing about the dep's versions (yet).
local UNCLASSIFIED = { loading = true, rate_limited = true, error = true }

--- Replace the requirement under the cursor with one targeting the latest
--- release, keeping its operator, precision and spacing. A dep without a current
--- status (display off, fetch pending or failed) is fetched and classified first.
function M.upgrade(bufnr, dep)
	if not dep then
		vim.notify("hex-outdated: no dependency on this line", vim.log.levels.INFO)
		return
	end
	if dep.status and not dep.refreshing and not UNCLASSIFIED[dep.status] then
		rewrite_to_latest(bufnr, dep)
		return
	end
	core.fetch_package(dep, function(res)
		if not is_fresh(bufnr, dep) then
			return
		end
		core.apply_package_result(dep, res)
		if UNCLASSIFIED[dep.status] then
			vim.notify("hex-outdated: " .. dep.error, vim.log.levels.WARN)
			return
		end
		rewrite_to_latest(bufnr, dep)
	end)
end

-- Neovim 0.10 has no "bold" style name, but takes its characters as a list.
local BOLD_BORDER = { "┏", "━", "┓", "┃", "┛", "━", "┗", "┃" }

-- Open a non-modifiable scratch float at the cursor showing `lines`, wiped when
-- hidden. Width fits the content (>= opts.min_width) up to the screen; height
-- fits the wrapped text, capped at opts.max_height when given. Returns win, buf,
-- or nil when buffer creation fails. opts: { filetype, enter, min_width, max_height? }.
local function open_cursor_float(lines, opts)
	local buf = vim.api.nvim_create_buf(false, true)
	if buf == 0 then
		return nil
	end
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].modifiable = false
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].filetype = opts.filetype
	local width = opts.min_width
	for _, l in ipairs(lines) do
		width = math.max(width, vim.fn.strdisplaywidth(l) + 2)
	end
	width = math.min(width, math.max(vim.o.columns - 2, 1))
	local border = config.options.popup.border
	local win = vim.api.nvim_open_win(buf, opts.enter, {
		relative = "cursor",
		row = 1,
		col = 0,
		width = width,
		height = 1,
		border = border == "bold" and BOLD_BORDER or border,
		style = "minimal",
	})
	vim.wo[win].wrap = true
	vim.wo[win].linebreak = true
	local height = vim.api.nvim_win_text_height(win, {}).all
	vim.api.nvim_win_set_height(win, math.min(height, opts.max_height or height))
	return win, buf
end

-- Non-selectable first line shown when the list is a transient error's retained
-- versions; it never parses as a version.
local STALE_HEADER = "-- cached (offline) --"

--- Open a floating window listing published versions for the dep; selecting one
--- (Enter) inserts it into the requirement; `q`/<Esc> closes.
function M.versions(bufnr, dep)
	if not dep then
		vim.notify("hex-outdated: no dependency on this line", vim.log.levels.INFO)
		return
	end
	if not is_fresh(bufnr, dep) then
		return
	end
	local origin_win = vim.api.nvim_get_current_win()
	local origin_cursor = vim.api.nvim_win_get_cursor(origin_win)
	core.fetch_package(dep, function(res)
		local versions = res.versions
		-- A transient error that still carries versions is browsable; anything
		-- else without versions (hard error, 404, all retired) is not.
		if not (versions and #versions > 0) then
			local all_retired = res.retired and #res.retired > 0
			local msg = res.error
				or (all_retired and "no active versions found (all releases are retired)")
				or "no versions found"
			vim.notify("hex-outdated: " .. msg, vim.log.levels.WARN)
			return
		end
		if not context_is_current(origin_win, bufnr, origin_cursor) then
			return
		end
		-- An edit to the dep's own line keeps window/buffer/cursor identity.
		if not is_fresh(bufnr, dep, true) then
			return
		end
		-- An error alongside versions means they are the retained stale list.
		local stale = res.error ~= nil
		local lines = versions -- newest-first per hex.pm ordering
		if stale then
			lines = { STALE_HEADER }
			for _, v in ipairs(versions) do
				lines[#lines + 1] = v
			end
		end
		local win, buf = open_cursor_float(lines, {
			filetype = "hex-outdated-versions",
			enter = true,
			min_width = 20,
			max_height = config.options.popup.max_height,
		})
		if not win then
			return
		end
		vim.wo[win].cursorline = true
		local first_version_row = stale and 2 or 1
		if stale then
			vim.api.nvim_win_set_cursor(win, { first_version_row, 0 })
		end
		local function close()
			if vim.api.nvim_win_is_valid(win) then
				vim.api.nvim_win_close(win, true)
			end
		end
		vim.keymap.set("n", "q", close, { buffer = buf, nowait = true })
		vim.keymap.set("n", "<esc>", close, { buffer = buf, nowait = true })
		vim.keymap.set("n", "<cr>", function()
			if stale and vim.api.nvim_win_get_cursor(win)[1] < first_version_row then
				return
			end
			local selected = vim.api.nvim_get_current_line()
			close()
			replace_requirement(bufnr, dep, requirement_for(dep, selected))
		end, { buffer = buf, nowait = true })
	end)
end

-- The open info float, if any: one at a time, so a repeated request replaces it.
local info_win
local INFO_GROUP = "HexOutdatedInfo"

local function close_info()
	pcall(vim.api.nvim_del_augroup_by_name, INFO_GROUP)
	if info_win and vim.api.nvim_win_is_valid(info_win) then
		vim.api.nvim_win_close(info_win, true)
	end
	info_win = nil
end

--- Open a read-only detail float for `dep` (requirement / locked / latest),
--- fetching and classifying the package first when `latest` is not yet known.
function M.info(bufnr, dep)
	if not dep then
		vim.notify("hex-outdated: no dependency on this line", vim.log.levels.INFO)
		return
	end
	if not is_fresh(bufnr, dep) then
		return
	end
	local origin_win = vim.api.nvim_get_current_win()
	local origin_cursor = vim.api.nvim_win_get_cursor(origin_win)

	local function open()
		if not context_is_current(origin_win, bufnr, origin_cursor) then
			return
		end
		-- An edit to the dep's own line keeps window/buffer/cursor identity.
		if not is_fresh(bufnr, dep, true) then
			return
		end
		close_info()
		info_win = open_cursor_float(M._info_lines(dep), {
			filetype = "hex-outdated-info",
			enter = false,
			min_width = 24,
		})
		if not info_win then
			return
		end
		vim.api.nvim_create_autocmd({ "CursorMoved", "BufLeave", "InsertEnter" }, {
			group = vim.api.nvim_create_augroup(INFO_GROUP, { clear = true }),
			buffer = bufnr,
			callback = close_info,
		})
	end

	if dep.latest or dep.status == "invalid" then
		open()
	else
		core.fetch_package(dep, function(res)
			-- The buffer may have been edited or closed while the fetch was in flight.
			if not is_fresh(bufnr, dep, true) then
				return
			end
			core.apply_package_result(dep, res)
			open()
		end)
	end
end

return M
