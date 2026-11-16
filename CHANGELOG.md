# Changelog

All notable user-visible changes to hex-outdated.nvim are recorded here.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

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
- Requirements the plugin can't analyze (`and`/`or` clauses) are no longer
  fetched; the detail float labels them as unsupported.

### Fixed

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
