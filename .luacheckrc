-- Luacheck configuration for Neovim plugin development.
-- See https://luacheck.readthedocs.io for all options.
-- Neovim runs LuaJIT; linting against it keeps Lua 5.2+-only syntax out.
std = "luajit"
max_line_length = 100
unused_args = false
globals = { "vim" }
-- Skip the CI-installed Lua and luarocks trees (workspace-local, not our code).
exclude_files = { ".luarocks", ".lua" }

-- The headless test runner (test/run.lua) installs these as globals; specs read them.
local harness = { "describe", "it", "skip", "eq", "is_true", "is_nil", "truthy", "contains" }
files["test/run.lua"] = { globals = harness }
files["test/*_spec.lua"] = { read_globals = harness }
