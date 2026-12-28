# Changelog

All notable user-visible changes to hex-outdated.nvim are recorded here.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- `text.rate_limited` and `highlight.rate_limited` (`HexOutdatedRateLimited`):
  what a dependency without an earlier result shows while it waits for hex.pm's
  request limit to reset.

### Fixed

- Projects with more dependencies than hex.pm's request limit (100 a minute) no
  longer end on "fetch error". Once the limit is spent, no request is sent until
  it resets; the remaining dependencies are then fetched without an edit or a
  refresh.
- Statuses no longer blank to `…` while a package is re-fetched, after
  `cache.ttl_seconds` expires or on `:HexOutdated refresh`. The last result
  stays until the new one arrives; `upgrade` still waits for the new one.
- `:HexOutdated info` on an unsupported requirement no longer leaves a
  `fetch error` or `rate limited` status on the line when the request fails.
- `DiagnosticChanged` no longer fires twice for every fetched dependency.
  Results arriving within 45 ms share one redraw, which fires it once, and only
  when the diagnostics differ.
- A `mix.lock` (or an enclosing project's `mix.exs`) that is a FIFO, a device or
  another non-regular file no longer hangs Neovim; it, and any such file above
  8 MiB, is ignored.
- Dependencies are found when `deps:` wraps its list in a call or a pipe, such as
  `with_lock(deps())`, `deps() |> Enum.reject(&skip?/1)` or `deps() -- [...]`.
- A dependency supplied by a local call inside the list, such as
  `[phoenix_dep(), ...]`, is found, also when the function returns its tuple from
  an `if` branch.
- `upgrade`, and selecting a version with <CR> in the `versions` list, warn and
  leave the buffer unchanged when the buffer is not modifiable, instead of
  raising a Lua error.
- `open` warns with the reason and the hex.pm URL when no browser opener is
  available, instead of failing silently.

## [0.2.1] - 2026-12-21

### Fixed

- `popup.border = "bold"` works on Neovim 0.10, where opening a popup failed.

## [0.2.0] - 2026-12-21

### Added

- `update_available` status: a dependency whose requirement allows the latest
  release but whose `mix.lock` entry is older shows `↻ 1.5.0 (locked 1.2.0)`
  instead of a check mark. New options `text.update_available` and
  `highlight.update_available` (`HexOutdatedUpdateAvailable`).
- A warning for each security advisory that affects the locked version, also
  listed in the detail float. `lock.advisory_diagnostic = false` turns the
  warnings off.
- Combined `and`/`or` requirements get a status and stale-lock warnings.
- Every list, call and attribute in a `++` chain of dep lists is read, and so
  are keyword-list deps such as `[jason: "~> 1.0"]`.
- A package that doesn't exist is reported as such (`text.not_found`) rather
  than as a version that doesn't match.
- `retired` status: a requirement that only retired releases satisfy shows
  `⚠ retired release` and a warning diagnostic instead of "no such version".
  New options `text.retired` and `highlight.retired` (`HexOutdatedRetired`).
- The dep list is read from `deps: deps(Mix.env())` (every clause of that
  arity) and from a module attribute such as `deps: @deps`.
- `mix.lock` is re-read on focus, buffer enter, and after `:!` commands, so
  the lock lens and stale-lock warning follow `mix deps.get` run elsewhere.
- The detail float names the reason a fetch failed (timeout, rate limit,
  ...) and marks cached results kept after a failure.
- `popup.border` accepts a border character list.
- CI runs the headless suite on Neovim 0.10.4, the oldest supported release.

### Changed

- `up_to_date` now means the requirement allows the latest release, for every
  operator: `~> 1.2` with 1.5.0 published is ✓ rather than ↑. `upgradable`
  means the requirement excludes the latest release.
- `upgrade` keeps the requirement's operator, precision, and spacing (a bare
  `"1.2.3"` stays bare) and re-analyzes the buffer right away, as does
  selecting a release from `versions`.
- Deps with `git:`, `github:`, `path:`, `in_umbrella:`, `organization:`, or
  `repo:` are no longer annotated, even when they carry a requirement.
- `:HexOutdated` subcommands and the matching Lua functions act on `mix.exs`
  buffers only.
- Unknown options and non-boolean flags passed to `setup()` are reported and
  ignored; `text` templates that `string.format` would reject fall back to
  their defaults.
- Requirements that can't be parsed are no longer fetched; the detail float
  labels them as unsupported.
- For a prerelease requirement, "latest" is the newest stable release unless
  the requirement's prerelease is newer than every stable one.
- An ancestor directory's `mix.lock` is used only when that project is an
  umbrella (`apps_path:`); a literal `lockfile:` setting is honored.
- Unknown `keymaps` actions, an empty `popup.hover_key` and an unknown
  `popup.border` are reported by `setup()`.

### Fixed

- Every cursor action refused to run after `mix.exs` was edited and saved.
- Picking a version for a `<`, `>` or `!=` requirement wrote a requirement that
  excluded it, and an `and`/`or` requirement became an exact pin.
- `hex: "name"` string aliases were ignored, so the wrong package was queried.
- `upgrade` and `refresh` did nothing while the display was off.
- Options written as an explicit list (`{:a, "~> 1.0", [path: "../a"]}`) were
  ignored.
- With Treesitter, a comment inside a dep tuple hid the dep.
- A fetch result that arrived after an edit was drawn on the wrong line.
- Actions refused the first use after opening a file ("dependency changed
  since it was analyzed").
- Repeated actions were refused after an `upgrade` until a manual refresh.
- Tuples nested in a dep's options (`system_env: [{:KEY, "value"}]`) were
  read as deps.
- Quoted-atom names such as `:"../x"` reached the hex.pm URL; package names
  are now validated and curl runs with `--globoff`.
- Keymaps on special keys (`<C-k>`, `<F5>`) survived a `setup()` that removed
  them.
- Repeated `K` stacked info floats and leaked close autocmds.
- `:checkhealth` reported the elixir parser missing on Neovim 0.10.

[Unreleased]: https://github.com/jpease/hex-outdated.nvim/compare/v0.2.1...HEAD
[0.2.1]: https://github.com/jpease/hex-outdated.nvim/compare/v0.2.0...v0.2.1
[0.2.0]: https://github.com/jpease/hex-outdated.nvim/compare/v0.1.0...v0.2.0
