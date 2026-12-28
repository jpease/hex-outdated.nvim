local parser = require("hex-outdated.parser")
local hex_api = require("hex-outdated.hex_api")
local version = require("hex-outdated.version")
local render = require("hex-outdated.render")
local config = require("hex-outdated.config")
local lock = require("hex-outdated.lock")

local M = {}

-- bufnr -> { deps = {...}, enabled = bool, lock_lens = bool, changedtick = the
-- tick `deps` was parsed at }
M.state = {}

--- Return the buffer's state, seeding `enabled`/`lock_lens` from config on first
--- touch (with no deps until analyzed); afterwards the buffer owns them (see
--- toggle/lock).
function M.ensure_state(bufnr)
	local st = M.state[bufnr]
	if not st then
		st = { deps = {}, enabled = config.options.enabled, lock_lens = config.options.lock.lens }
		M.state[bufnr] = st
	end
	return st
end

function M.api_opts()
	local o = config.options
	return {
		base_url = o.api.base_url,
		timeout_ms = o.api.timeout_ms,
		max_concurrent = o.api.max_concurrent,
		ttl_seconds = o.cache.ttl_seconds,
		error_ttl_seconds = o.cache.error_ttl_seconds,
	}
end

--- Fetch `dep`'s Hex package, honouring a `hex:` alias. `request` holds the
--- optional per-request fields of hex_api.get_package's opts.
function M.fetch_package(dep, cb, request)
	local opts = M.api_opts()
	for field, value in pairs(request or {}) do
		opts[field] = value
	end
	hex_api.get_package(dep.package or dep.name, opts, cb)
end

-- Stamps `dep.advisories`: the package's advisories that affect the locked
-- version. Prereleases count, since the lock says exactly what is installed.
local function apply_advisories(dep)
	dep.advisories = {}
	for _, advisory in ipairs(dep.locked and dep.package_advisories or {}) do
		for _, range in ipairs(advisory.affected) do
			if version.matches(range, dep.locked, true) then
				dep.advisories[#dep.advisories + 1] = advisory
				break
			end
		end
	end
end

--- Classify a hex_api result onto `dep`: status/latest/suggested/op/error,
--- `not_found` when the package itself doesn't exist, and `advisories`. A
--- failure with no usable versions has a status of its own; a stale result is
--- classified from the versions it still carries, keeping `error` as the reason.
function M.apply_package_result(dep, res)
	local versions, retired = res.versions, res.retired
	dep.error = res.error
	dep.not_found = res.not_found
	dep.package_advisories = res.advisories
	apply_advisories(dep)
	if res.error and not ((versions and #versions > 0) or (retired and #retired > 0)) then
		-- An unsupported requirement is never re-fetched, so a passing failure
		-- must not leave a status on it.
		if res.not_found then
			dep.status = "invalid"
		elseif dep.status ~= "unknown" then
			dep.status = res.rate_limited and "rate_limited" or "error"
		end
		dep.latest, dep.suggested, dep.op = nil, nil, nil
		return
	end
	local c = version.classify(dep.requirement, versions, retired)
	dep.status, dep.latest, dep.suggested, dep.op = c.status, c.latest, c.suggested, c.op
end

local function render_items_for_deps(deps)
	local items = {}
	for _, dep in ipairs(deps) do
		-- An unparseable requirement has no status; only its lock can be shown.
		if dep.status ~= "unknown" or dep.locked then
			local lock_behind = dep.locked
				and dep.latest
				and version.is_behind(dep.locked, dep.latest)
			local status = dep.status or "loading"
			if status == "up_to_date" and lock_behind then
				status = "update_available"
			end
			items[#items + 1] = {
				row = dep.row,
				col_start = dep.col_start,
				col_end = dep.col_end,
				name = dep.name,
				requirement = dep.requirement,
				package = dep.package or dep.name,
				status = status,
				not_found = dep.not_found,
				latest = dep.latest,
				locked = dep.locked,
				lock_behind = lock_behind,
				lock_out_of_range = dep.lock_out_of_range,
				advisories = config.options.lock.advisory_diagnostic and dep.advisories or nil,
			}
		end
	end
	return items
end

-- How long a render waits for more results to share it. Below 50 so that a status
-- still appears within 50 ms of its result, timer and drawing included.
local RENDER_WINDOW_MS = 45

-- Buffers with a render waiting out its window.
local render_pending = {}

--- Schedule a render of the buffer's current dep state, RENDER_WINDOW_MS after
--- the first request: later ones join it without postponing it. When the text
--- moved on since the last parse, the buffer is re-analyzed instead: the old rows
--- would draw on the wrong lines.
function M.refresh_render(bufnr)
	local st = M.state[bufnr]
	if not st or not st.enabled then
		return
	end
	if render_pending[bufnr] then
		return
	end
	render_pending[bufnr] = true
	vim.defer_fn(function()
		render_pending[bufnr] = nil
		local cur = M.state[bufnr]
		if not (cur and cur.enabled and vim.api.nvim_buf_is_valid(bufnr)) then
			return
		end
		if cur.changedtick and cur.changedtick ~= vim.api.nvim_buf_get_changedtick(bufnr) then
			M.analyze(bufnr)
			return
		end
		render.render(bufnr, render_items_for_deps(cur.deps), { lens = cur.lock_lens })
	end, RENDER_WINDOW_MS)
end

-- name -> locked version from the mix.lock governing the buffer ({} without one).
local function lock_map(bufnr)
	if not config.options.lock.enabled then
		return {}
	end
	local path = lock.find_lock_path(
		vim.api.nvim_buf_get_name(bufnr),
		vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
	)
	return path and lock.load(path) or {}
end

-- Stamps lock context onto `deps`; true when any dep's locked version changed.
local function apply_lock(bufnr, deps)
	local lockmap = lock_map(bufnr)
	local changed = false
	for _, dep in ipairs(deps) do
		local locked = lockmap[dep.name]
		changed = changed or locked ~= dep.locked
		dep.locked = locked
		dep.lock_out_of_range = config.options.lock.stale_diagnostic
			and locked ~= nil
			and version.out_of_range(dep.requirement, locked)
		apply_advisories(dep)
	end
	return changed
end

--- Re-read mix.lock for an analyzed buffer and re-render when a locked version
--- changed (e.g. after `mix deps.get` ran outside the editor).
function M.refresh_lock(bufnr)
	local st = M.state[bufnr]
	if st and apply_lock(bufnr, st.deps) then
		M.refresh_render(bufnr)
	end
end

--- Parse the buffer, then fetch + classify each dep. Until the answer arrives a
--- dep shows its package's cached result, however old, and "loading" without
--- one; `dep.refreshing` marks it meanwhile. With the display off, only
--- `opts.force` (an explicit refresh) fetches.
function M.analyze(bufnr, opts)
	opts = opts or {}
	local st = M.ensure_state(bufnr)
	local deps = parser.parse_buffer(bufnr)
	st.deps = deps
	st.changedtick = vim.api.nvim_buf_get_changedtick(bufnr)
	for _, dep in ipairs(deps) do
		dep.changedtick = st.changedtick
	end
	apply_lock(bufnr, deps)
	if not st.enabled and not opts.force then
		return
	end
	-- False once the buffer is gone.
	local function is_wanted()
		return M.state[bufnr] == st
	end
	for _, dep in ipairs(deps) do
		-- A requirement that can't be classified needs no fetch.
		if version.parse_range(dep.requirement) then
			local cached = hex_api.cached(dep.package or dep.name, config.options.api.base_url)
			if cached then
				M.apply_package_result(dep, cached)
			else
				dep.status = "loading"
			end
			dep.refreshing = true
			local function update(res)
				-- A later analysis has its own callbacks for its own deps.
				if is_wanted() and st.deps == deps then
					dep.refreshing = nil
					M.apply_package_result(dep, res)
					M.refresh_render(bufnr)
				end
			end
			M.fetch_package(
				dep,
				update,
				{ force = opts.force, on_rate_limited = update, is_wanted = is_wanted }
			)
		else
			dep.status = "unknown"
		end
	end
	-- Fresh results and rate-limit notices are delivered on the next tick, inside
	-- this render's window, so neither flashes "loading".
	M.refresh_render(bufnr)
end

--- The buffer's deps at its current text. Re-analyzes when the changedtick moved
--- since the last parse: an edit still in its debounce window, or a `:write`,
--- which bumps the tick without firing TextChanged.
function M.current_deps(bufnr)
	local st = M.ensure_state(bufnr)
	if st.changedtick ~= vim.api.nvim_buf_get_changedtick(bufnr) then
		M.analyze(bufnr)
	end
	return st.deps
end

return M
