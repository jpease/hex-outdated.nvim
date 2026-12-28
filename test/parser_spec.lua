-- Tree-sitter backend and its parity with the line scanner, in real Neovim.
-- With HEX_OUTDATED_REQUIRE_TS=1 a missing elixir parser fails instead of skipping.
local parser = require("hex-outdated.parser")
local fallback = require("hex-outdated.parser.fallback")

-- True when the elixir parser is installed; otherwise registers a test that
-- skips, or fails when HEX_OUTDATED_REQUIRE_TS=1.
local function elixir_parser_available()
	-- `language.inspect` loads the parser and raises when it is missing, on
	-- every supported Neovim.
	if pcall(vim.treesitter.language.inspect, "elixir") then
		return true
	end
	it("has the elixir Treesitter parser", function()
		if vim.env.HEX_OUTDATED_REQUIRE_TS == "1" then
			error("elixir parser not installed but HEX_OUTDATED_REQUIRE_TS=1")
		end
		skip("elixir parser not installed")
	end)
	return false
end

local function parse_buffer(lines)
	local b = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_buf_set_lines(b, 0, -1, false, lines)
	vim.bo[b].filetype = "elixir"
	return parser.parse_buffer(b)
end

local MIX = {
	"defmodule App.MixProject do",
	"  def project do",
	'    [deps: project_deps(), example: {:not_a_dep, "1.0.0"}]',
	"  end",
	"  defp project_deps do",
	"    [",
	'      {:jason, "~> 1.0"},',
	'      {:phoenix, "~> 1.8", only: :prod},',
	'      {:local_app, "~> 2.0", hex: :actual_package},',
	'      {:local_dep, path: "../local_dep"},',
	'      {:from_git, github: "owner/repo"},',
	"    ]",
	"  end",
	"end",
}

describe("parser (treesitter)", function()
	if not elixir_parser_available() then
		return
	end

	local by_name = {}
	for _, d in ipairs(parse_buffer(MIX)) do
		by_name[d.name] = d
	end

	it("finds hex deps with string requirements", function()
		truthy(by_name.jason, "jason found")
		truthy(by_name.phoenix, "phoenix found")
		eq("~> 1.0", by_name.jason.requirement)
		eq("~> 1.8", by_name.phoenix.requirement)
	end)

	it("skips unrelated, path, and git tuples", function()
		is_nil(by_name.not_a_dep, "tuple outside the configured deps function skipped")
		is_nil(by_name.local_dep, "path dep skipped")
		is_nil(by_name.from_git, "github dep skipped")
	end)

	it("records the effective Hex package for aliased dependencies", function()
		truthy(by_name.local_app, "aliased dependency found")
		eq("actual_package", by_name.local_app.package)
	end)

	it("reports the requirement span inside the quotes", function()
		local d = by_name.jason
		eq(6, d.row, "0-indexed row of the jason line")
		local line = MIX[d.row + 1]
		eq("~> 1.0", line:sub(d.col_start + 1, d.col_end))
	end)

	it("pairs a name only with the string directly after it", function()
		local result = parse_buffer({
			"defmodule App.MixProject do",
			'  defp deps, do: [{:a, :b, "x"}, {:jason, "~> 1.4", "extra"}]',
			"end",
		})
		eq(1, #result)
		eq("jason", result[1].name)
		eq("~> 1.4", result[1].requirement)
	end)

	it("keeps a later sibling's hex alias out of an unfinished tuple mid-edit", function()
		local lines = {
			"defmodule A.MixProject do",
			"  defp deps do",
			"    [",
			'      {:a, "~> 1.0",',
			'      {:b, "~> 2.0", hex: :c}',
			"    ]",
			"  end",
			"end",
		}
		local b = vim.api.nvim_create_buf(false, true)
		vim.api.nvim_buf_set_lines(b, 0, -1, false, lines)
		vim.bo[b].filetype = "elixir"
		is_true(
			vim.treesitter.get_parser(b, "elixir"):parse()[1]:root():has_error(),
			"input is a syntax-error tree"
		)
		local deps = parser.parse_buffer(b)
		vim.api.nvim_buf_delete(b, { force = true })

		eq({ "a", "b" }, { deps[1].name, deps[2].name })
		eq(2, #deps)
		is_nil(deps[1].package, "unfinished a is not aliased by b's option")
		eq("c", deps[2].package)
		for i, req in ipairs({ "~> 1.0", "~> 2.0" }) do
			eq(req, lines[deps[i].row + 1]:sub(deps[i].col_start + 1, deps[i].col_end))
		end
	end)
end)

-- Both backends must agree on well-formed mix.exs input.
describe("parser parity: treesitter vs fallback", function()
	if not elixir_parser_available() then
		return
	end

	-- `expect` is the exact dep name list both backends must return.
	local CASES = {
		{
			desc = "hex deps with scm tuples skipped",
			expect = { "phoenix", "jason" },
			lines = {
				"defmodule App.MixProject do",
				"  defp deps do",
				"    [",
				'      {:phoenix, "~> 1.6"},',
				'      {:jason, "~> 1.4", only: :test},',
				'      {:my_dep, github: "owner/repo"},',
				"    ]",
				"  end",
				"end",
			},
		},
		{
			desc = "aliased package via custom deps function",
			expect = { "local_app" },
			lines = {
				"defmodule App.MixProject do",
				"  def project do",
				"    [deps: project_deps()]",
				"  end",
				"  defp project_deps do",
				'    [{:local_app, "~> 2.0", hex: :actual_package}]',
				"  end",
				"end",
			},
		},
		{
			desc = "assignment-RHS tuple excluded",
			expect = { "jason" },
			lines = {
				"defmodule App.MixProject do",
				"  defp deps do",
				'    metadata = {:ok, "not-a-dep"}',
				'    [{:jason, "~> 1.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "assignment-RHS list excluded",
			expect = { "jason" },
			lines = {
				"defmodule App.MixProject do",
				"  defp deps do",
				'    statuses = [{:ok, "not-a-dep"}]',
				'    [{:jason, "~> 1.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "deps/0 selected over deps/1",
			expect = { "correct" },
			lines = {
				"defmodule App.MixProject do",
				"  defp deps(env) do",
				'    [{:wrong, "~> 1.0"}]',
				"  end",
				"  defp deps do",
				'    [{:correct, "~> 2.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "dep list assigned to a returned variable",
			expect = { "jason" },
			lines = {
				"defmodule App.MixProject do",
				"  defp deps do",
				"    deps = [",
				'      {:jason, "~> 1.0"}',
				"    ]",
				"    deps",
				"  end",
				"end",
			},
		},
		{
			desc = "assignment list excluded while returned variable kept",
			expect = { "jason" },
			lines = {
				"defmodule App.MixProject do",
				"  defp deps do",
				'    statuses = [{:ok, "not-a-dep"}]',
				'    deps = [{:jason, "~> 1.0"}]',
				"    deps",
				"  end",
				"end",
			},
		},
		{
			desc = "nested list inside a multi-line assignment excluded",
			expect = { "jason" },
			lines = {
				"defmodule App.MixProject do",
				"  defp deps do",
				"    metadata =",
				"      if true do",
				'        [{:ok, "not-a-dep"}]',
				"      end",
				"",
				'    [{:jason, "~> 1.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "dep requirement string wrapped to the next line",
			expect = { "short_dep", "a_very_long_package_name_here" },
			lines = {
				"defmodule App.MixProject do",
				"  defp deps do",
				"    [",
				'      {:short_dep, "~> 1.0"},',
				"      {:a_very_long_package_name_here,",
				'       "~> 2.3", only: [:dev, :test], runtime: false}',
				"    ]",
				"  end",
				"end",
			},
		},
		{
			desc = "dep list found after a flush-left nested block end",
			expect = { "jason" },
			lines = {
				"defmodule App.MixProject do",
				"  defp deps do",
				"    if true do",
				"      ignored = :ok",
				"    end",
				'    [{:jason, "~> 1.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "deps/0 selected over a multi-line deps/1",
			expect = { "correct" },
			lines = {
				"defmodule App.MixProject do",
				"  defp deps(",
				"    env",
				"  ) do",
				'    [{:wrong, "~> 1.0"}]',
				"  end",
				"  defp deps do",
				'    [{:correct, "~> 2.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "multi-line empty deps() head treated as arity 0",
			expect = { "only_dep" },
			lines = {
				"defmodule App.MixProject do",
				"  defp deps(",
				"  ) do",
				'    [{:only_dep, "~> 1.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "deps inlined directly in project() with no deps/0 function",
			expect = { "jason", "plug" },
			lines = {
				"defmodule Demo.MixProject do",
				"  use Mix.Project",
				"  def project do",
				"    [",
				"      app: :demo,",
				'      version: "0.1.0",',
				'      deps: [{:jason, "~> 1.4"}, {:plug, "~> 1.15"}]',
				"    ]",
				"  end",
				"end",
			},
		},
		{
			desc = "custom dependency function call wraps onto the next line",
			expect = { "jason" },
			lines = {
				"defmodule App.MixProject do",
				"  def project do",
				"    [deps:",
				"      project_deps()]",
				"  end",
				"  defp project_deps do",
				'    [{:jason, "~> 1.4"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "'do' inside a string requirement not treated as a block opener",
			expect = { "real" },
			lines = {
				"defmodule App.MixProject do",
				"  defp deps do",
				'    [{:real, "== 1.0.0-do"}]',
				"  end",
				"  defp unrelated do",
				'    [{:wrong, "~> 2.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "'fn' inside a string requirement not treated as a block opener",
			expect = { "real" },
			lines = {
				"defmodule App.MixProject do",
				"  defp deps do",
				'    [{:real, "== 1.0.0-fn"}]',
				"  end",
				"  defp unrelated do",
				'    [{:wrong, "~> 2.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "':do' option atom not treated as a block opener",
			expect = { "real" },
			lines = {
				"defmodule App.MixProject do",
				"  defp deps do",
				'    [{:real, "~> 1.0", only: :do}]',
				"  end",
				"  defp unrelated do",
				'    [{:wrong, "~> 2.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "':fn' option atom not treated as a block opener",
			expect = { "real" },
			lines = {
				"defmodule App.MixProject do",
				"  defp deps do",
				'    [{:real, "~> 1.0", only: :fn}]',
				"  end",
				"  defp unrelated do",
				'    [{:wrong, "~> 2.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "colliding deps/0 in an earlier module ignored",
			expect = { "real" },
			lines = {
				"defmodule Helper do",
				'  def deps, do: [{:wrong, "~> 1.0"}]',
				"end",
				"",
				"defmodule Demo.MixProject do",
				"  def project, do: [deps: deps()]",
				'  defp deps, do: [{:real, "~> 2.0"}]',
				"end",
			},
		},
		{
			desc = "colliding deps/0 in a later module ignored",
			expect = { "real" },
			lines = {
				"defmodule Demo.MixProject do",
				"  def project do",
				"    [deps: deps()]",
				"  end",
				"  defp deps do",
				'    [{:real, "~> 2.0"}]',
				"  end",
				"end",
				"",
				"defmodule Helper do",
				"  def deps do",
				'    [{:wrong, "~> 1.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "colliding deps/0 in a nested module ignored",
			expect = { "real" },
			lines = {
				"defmodule Demo.MixProject do",
				"  defmodule Inner do",
				'    def deps, do: [{:wrong, "~> 1.0"}]',
				"  end",
				"  def project do",
				"    [deps: deps()]",
				"  end",
				"  defp deps do",
				'    [{:real, "~> 2.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "'deps: name()' text inside a string literal ignored",
			expect = { "real" },
			lines = {
				"defmodule Demo.MixProject do",
				'  @doc "example deps: fake()"',
				"  def project, do: [deps: deps()]",
				'  defp deps, do: [{:real, "~> 2.0"}]',
				"end",
			},
		},
		{
			desc = "one-line project/0 with an inline deps list",
			expect = { "real" },
			lines = {
				"defmodule Demo.MixProject do",
				'  def project, do: [deps: [{:real, "~> 1.0"}]]',
				"end",
			},
		},
		{
			desc = "one-line project/0 delegating to a custom dep function",
			expect = { "real" },
			lines = {
				"defmodule Demo.MixProject do",
				"  def project, do: [deps: custom_deps()]",
				'  defp custom_deps, do: [{:real, "~> 2.0"}]',
				"end",
			},
		},
		{
			desc = "inline deps list in another module ignored",
			expect = { "real" },
			lines = {
				"defmodule Helper do",
				'  def config, do: [deps: [{:wrong, "~> 1.0"}]]',
				"end",
				"",
				"defmodule Demo.MixProject do",
				'  def project, do: [deps: [{:real, "~> 2.0"}]]',
				"end",
			},
		},
		{
			desc = "dep function found with no project/0 in the file",
			expect = { "jason" },
			lines = {
				"defmodule App.MixProject do",
				"  def config do",
				"    [deps: project_deps()]",
				"  end",
				"  defp project_deps do",
				'    [{:jason, "~> 1.4"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "sibling function's 'deps:' fragment does not redirect the default",
			expect = { "real" },
			lines = {
				"defmodule Demo.MixProject do",
				"  def project do",
				"    [app: :demo]",
				"  end",
				"",
				"  defp other, do: [deps: other_deps()]",
				"",
				"  defp deps do",
				'    [{:real, "~> 1.0"}]',
				"  end",
				"",
				"  defp other_deps do",
				'    [{:wrong, "~> 2.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "'deps:' fragment in a @doc string does not redirect the default",
			expect = { "real" },
			lines = {
				"defmodule Demo.MixProject do",
				"  def project do",
				"    [app: :demo]",
				"  end",
				"",
				'  @doc "deps: fake()"',
				"  defp other, do: :ok",
				"",
				"  defp deps do",
				'    [{:real, "~> 1.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "'deps:' fragment in a module attribute does not redirect the default",
			expect = { "real" },
			lines = {
				"defmodule Demo.MixProject do",
				'  @source_url "deps: fake()"',
				"",
				"  def project do",
				"    [app: :demo]",
				"  end",
				"",
				"  defp deps do",
				'    [{:real, "~> 1.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "atom value ending in '_fn' not treated as a block opener",
			expect = { "real" },
			lines = {
				"defmodule A.MixProject do",
				"  defp deps do",
				'    [{:real, "~> 1.0", only: :my_fn}]',
				"  end",
				"",
				"  defp unrelated do",
				'    [{:wrong, "~> 2.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "bare identifier ending in '_do' not treated as a block opener",
			expect = { "real" },
			lines = {
				"defmodule A.MixProject do",
				"  defp deps do",
				"    x = fetch_do",
				'    [{:real, "~> 1.0"}]',
				"  end",
				"",
				"  defp unrelated do",
				'    [{:wrong, "~> 2.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "identifier starting with 'do_' not treated as a block opener",
			expect = { "real" },
			lines = {
				"defmodule A.MixProject do",
				"  defp deps do",
				"    x = do_thing(1)",
				'    [{:real, "~> 1.0"}]',
				"  end",
				"",
				"  defp unrelated do",
				'    [{:wrong, "~> 2.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "identifier containing 'end_' not treated as a block closer",
			expect = { "real" },
			lines = {
				"defmodule A.MixProject do",
				"  def project do",
				"    x = end_of_list",
				"    [deps: deps()]",
				"  end",
				"",
				"  defp deps do",
				'    [{:real, "~> 1.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "genuine if/case/cond/with/receive/try/for/fn block openers still counted",
			expect = { "real" },
			lines = {
				"defmodule A.MixProject do",
				"  defp deps do",
				"    if Mix.env() == :test do",
				"      :ok",
				"    end",
				"",
				"    case Mix.env() do",
				"      :test -> :ok",
				"      _ -> :ok",
				"    end",
				"",
				"    cond do",
				"      true -> :ok",
				"    end",
				"",
				"    with {:ok, _} <- {:ok, 1} do",
				"      :ok",
				"    end",
				"",
				"    receive do",
				"      _ -> :ok",
				"    after",
				"      0 -> :ok",
				"    end",
				"",
				"    try do",
				"      :ok",
				"    rescue",
				"      _ -> :ok",
				"    end",
				"",
				"    for _ <- [1, 2] do",
				"      :ok",
				"    end",
				"",
				"    fn ->",
				"      :ok",
				"    end",
				"",
				'    [{:real, "~> 1.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "nested 'fn ... end)' inside the dep function body balances",
			expect = { "real" },
			lines = {
				"defmodule Demo.MixProject do",
				"  defp deps do",
				"    _ = Enum.map([], fn x ->",
				"      x",
				"    end)",
				"",
				'    [{:real, "~> 1.0"}]',
				"  end",
				"",
				"  defp unrelated do",
				'    [{:wrong, "~> 2.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "closer followed by a delimiter ('end,') balances",
			expect = { "real" },
			lines = {
				"defmodule Demo.MixProject do",
				"  defp deps do",
				"    _ = [",
				"      if Mix.env() == :test do",
				"        :ok",
				"      end,",
				"      :ready",
				"    ]",
				"",
				'    [{:real, "~> 1.0"}]',
				"  end",
				"",
				"  defp unrelated do",
				'    [{:wrong, "~> 2.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "same-line 'fn x -> x end' inside a call is net-neutral",
			expect = { "real" },
			lines = {
				"defmodule Demo.MixProject do",
				"  defp deps do",
				"    _ = Enum.map([], fn x -> x end)",
				"",
				'    [{:real, "~> 1.0"}]',
				"  end",
				"",
				"  defp unrelated do",
				'    [{:wrong, "~> 2.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "keyword list with inline 'fn -> ... end' is net-neutral",
			expect = { "real" },
			lines = {
				"defmodule Demo.MixProject do",
				"  defp deps do",
				"    opts = [callback: fn -> :ok end, timeout: 5]",
				"    _ = opts",
				"",
				'    [{:real, "~> 1.0"}]',
				"  end",
				"",
				"  defp unrelated do",
				'    [{:wrong, "~> 2.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "multiple closers on one line are all counted",
			expect = { "real" },
			lines = {
				"defmodule Demo.MixProject do",
				"  defp deps do",
				"    _ = Enum.map([[1]], fn a -> Enum.map(a, fn b -> b end) end)",
				"",
				'    [{:real, "~> 1.0"}]',
				"  end",
				"",
				"  defp unrelated do",
				'    [{:wrong, "~> 2.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "block keyword inside a heredoc body is inert",
			expect = { "real" },
			lines = {
				"defmodule A.MixProject do",
				"  defp deps do",
				'    _doc = """',
				"    case x do",
				'    """',
				'    [{:real, "~> 1.0"}]',
				"  end",
				"",
				"  defp unrelated do",
				'    [{:wrong, "~> 2.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "'deps:' fragment inside a module-level heredoc ignored",
			expect = { "real" },
			lines = {
				"defmodule Demo.MixProject do",
				'  @moduledoc """',
				"  example deps: fake()",
				'  """',
				"  def project, do: [deps: deps()]",
				'  defp deps, do: [{:real, "~> 2.0"}]',
				"end",
			},
		},
		{
			desc = "'end' inside a heredoc body is inert",
			expect = { "real" },
			lines = {
				"defmodule A.MixProject do",
				"  defp deps do",
				'    _doc = """',
				"    end",
				'    """',
				'    [{:real, "~> 1.0"}]',
				"  end",
				"",
				"  defp unrelated do",
				'    [{:wrong, "~> 2.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "'#' inside a heredoc body is inert",
			expect = { "real" },
			lines = {
				"defmodule A.MixProject do",
				"  defp deps do",
				'    _doc = """',
				"    # not a comment",
				'    """',
				'    [{:real, "~> 1.0"}]',
				"  end",
				"",
				"  defp unrelated do",
				'    [{:wrong, "~> 2.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "unmatched '\"' inside a heredoc body is inert",
			expect = { "real" },
			lines = {
				"defmodule A.MixProject do",
				"  defp deps do",
				'    _doc = """',
				'    say " here',
				'    """',
				'    [{:real, "~> 1.0"}]',
				"  end",
				"",
				"  defp unrelated do",
				'    [{:wrong, "~> 2.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "'[' inside a heredoc body is inert",
			expect = { "real" },
			lines = {
				"defmodule A.MixProject do",
				"  defp deps do",
				'    _doc = """',
				"    x = [",
				'    """',
				'    [{:real, "~> 1.0"}]',
				"  end",
				"",
				"  defp unrelated do",
				'    [{:wrong, "~> 2.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "heredoc inside project/0's own body does not defeat dep-function scoping",
			expect = { "real" },
			lines = {
				"defmodule Demo.MixProject do",
				"  def project do",
				'    _doc = """',
				"    example deps: fake()",
				'    """',
				"    [deps: deps()]",
				"  end",
				'  defp deps, do: [{:real, "~> 2.0"}]',
				"end",
			},
		},
		{
			desc = "heredoc inside project/0's body does not hijack the default deps/0",
			expect = { "real" },
			lines = {
				"defmodule Demo.MixProject do",
				"  def project do",
				'    _doc = """',
				"    example deps: fake()",
				'    """',
				"    [app: :demo]",
				"  end",
				'  defp deps, do: [{:real, "~> 2.0"}]',
				"end",
			},
		},
		{
			desc = "wrapped 'do:' after a zero-arity head does not leak into the next function",
			expect = { "jason" },
			lines = {
				"defmodule Demo.MixProject do",
				"  def project, do: [deps: deps()]",
				"",
				"  defp deps(),",
				'    do: [{:jason, "~> 1.4"}]',
				"",
				"  defp unrelated,",
				'    do: [{:poison, "~> 5.0"}]',
				"end",
			},
		},
		{
			desc = "charlist contents do not affect block depth",
			expect = { "jason" },
			lines = {
				"defmodule Demo.MixProject do",
				"  def project, do: [deps: deps()]",
				"",
				"  defp deps do",
				"    marker = ['do']",
				'    [{:jason, "~> 1.4"}]',
				"  end",
				"",
				"  defp unrelated do",
				'    [{:poison, "~> 5.0"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "inline sigil contents do not affect block depth",
			expect = { "jason" },
			lines = {
				"defmodule Demo.MixProject do",
				"  def project, do: [deps: deps()]",
				"",
				"  defp deps do",
				"    marker = ~w(do)a",
				'    [{:jason, "~> 1.4"}]',
				"  end",
				"",
				"  defp unrelated do",
				'    [{:poison, "~> 5.0"}]',
				"  end",
				"end",
			},
		},
		{
			-- The grammar yields an ERROR node here, so parse_buffer defers to the line scanner.
			desc = "nested paired sigil delimiter does not drop the sibling dep",
			expect = { "jason" },
			lines = {
				"defmodule Demo.MixProject do",
				"  def project, do: [deps: deps()]",
				"",
				"  defp deps do",
				"    x = ~s(a (b) do c)",
				'    [{:jason, "~> 1.4"}]',
				"  end",
				"end",
			},
		},
		{
			desc = "empty-parens zero-arity keyword-form head",
			expect = { "jason" },
			lines = {
				"defmodule App.MixProject do",
				'  defp deps(), do: [{:jason, "~> 1.0"}]',
				"end",
			},
		},
		{
			desc = "inline deps list wrapped onto the line after 'deps:'",
			expect = { "jason" },
			lines = {
				"defmodule Demo.MixProject do",
				"  def project do",
				"    [",
				"      deps:",
				'      [{:jason, "~> 1.4"}]',
				"    ]",
				"  end",
				"end",
			},
		},
		{
			desc = "keyword-form body whose list spans lines",
			expect = { "jason", "plug" },
			lines = {
				"defmodule Demo.MixProject do",
				"  def project, do: [deps: deps()]",
				"  defp deps, do: [",
				'    {:jason, "~> 1.4"},',
				'    {:plug, "~> 1.15"}',
				"  ]",
				'  defp other, do: [{:wrong, "~> 1.0"}]',
				"end",
			},
		},
		{
			desc = "wrapped keyword-form body whose list spans lines",
			expect = { "jason", "plug" },
			lines = {
				"defmodule Demo.MixProject do",
				"  defp deps,",
				"    do: [",
				'      {:jason, "~> 1.4"},',
				'      {:plug, "~> 1.15"}',
				"    ]",
				"end",
			},
		},
		{
			desc = "hex alias on a wrapped tuple line",
			expect = { "my_plug", "jason" },
			lines = {
				"defmodule Demo.MixProject do",
				"  defp deps do",
				"    [",
				'      {:my_plug, "~> 1.0",',
				"       hex: :plug},",
				'      {:jason, "~> 1.4", no_hex: :x}',
				"    ]",
				"  end",
				"end",
			},
		},
		{
			desc = "tuple whose name atom starts on the line after '{'",
			expect = { "jason" },
			lines = {
				"defmodule Demo.MixProject do",
				"  defp deps do",
				"    [",
				"      {",
				'        :jason, "~> 1.4"}',
				"    ]",
				"  end",
				"end",
			},
		},
		{
			desc = "quoted atom name",
			expect = { "jason" },
			lines = {
				"defmodule Demo.MixProject do",
				'  defp deps, do: [{:"jason", "~> 1.4"}]',
				"end",
			},
		},
		{
			desc = "name paired only with the string directly after it",
			expect = { "jason" },
			lines = {
				"defmodule Demo.MixProject do",
				'  defp deps, do: [{:a, :b, "x"}, {:jason, "~> 1.4", "extra"}]',
				"end",
			},
		},
		{
			desc = "deps: key inside a Keyword.merge call",
			expect = { "jason" },
			lines = {
				"defmodule Demo.MixProject do",
				"  def project do",
				"    Keyword.merge(base(), deps: project_deps())",
				"  end",
				"  defp base, do: [app: :demo]",
				'  defp project_deps, do: [{:jason, "~> 1.4"}]',
				"end",
			},
		},
		{
			desc = "key merely ending in 'deps' is not the deps: key",
			expect = { "real" },
			lines = {
				"defmodule Demo.MixProject do",
				"  def project do",
				"    [my_deps: other(), app: :demo]",
				"  end",
				'  defp other, do: [{:wrong, "~> 1.0"}]',
				'  defp deps, do: [{:real, "~> 1.0"}]',
				"end",
			},
		},
		{
			desc = "deps/0 composed with ++ in project/0",
			expect = { "jason" },
			lines = {
				"defmodule A.MixProject do",
				"  def project do",
				"    [app: :a, deps: deps() ++ extra()]",
				"  end",
				"  defp deps do",
				'    [{:jason, "~> 1.0"}]',
				"  end",
				"  defp extra, do: []",
				"end",
			},
		},
		{
			desc = "composed custom source scoped to the project module",
			expect = { "real" },
			lines = {
				"defmodule Other do",
				'  defp project_deps, do: [{:earlier, "~> 1.0"}]',
				"end",
				"defmodule Demo.MixProject do",
				"  def project do",
				"    [app: :demo, deps: project_deps() ++ extra() ++ more()]",
				"  end",
				"  defmodule Nested do",
				'    defp project_deps, do: [{:nested, "~> 1.0"}]',
				"  end",
				'  defp deps, do: [{:default, "~> 1.0"}]',
				'  defp project_deps, do: [{:real, "~> 1.0"}]',
				"  defp extra, do: []",
				"  defp more, do: []",
				"end",
			},
		},
		{
			desc = "inline list leading a ++ chain",
			expect = { "inline", "extra" },
			lines = {
				"defmodule Demo.MixProject do",
				"  def project do",
				'    [app: :demo, deps: [{:inline, "~> 1.0"}] ++ extra()]',
				"  end",
				'  defp extra, do: [{:extra, "~> 1.0"}]',
				"end",
			},
		},
		{
			desc = "a piped custom source, without falling back to deps/0",
			expect = { "custom_dep" },
			lines = {
				"defmodule Demo.MixProject do",
				"  def project do",
				"    [app: :demo, deps: custom() |> Enum.reject(&skip?/1)]",
				"  end",
				'  defp custom, do: [{:custom_dep, "~> 1.0"}]',
				'  defp deps, do: [{:unrelated, "~> 1.0"}]',
				"end",
			},
		},
		{
			desc = "hex: inside a nested option value is not the tuple's alias",
			expect = { "a", "b" },
			lines = {
				"defmodule Demo.MixProject do",
				"  defp deps do",
				"    [",
				'      {:a, "~> 1.0", opts: [hex: :x], hex: :real},',
				'      {:b, "~> 1.0", opts: %{hex: :y}}',
				"    ]",
				"  end",
				"end",
			},
		},
	}

	-- Project a dep list to the fields both parsers populate, so a deep-compare is
	-- not tripped by incidental field differences.
	local function shape(deps)
		local out = {}
		for i, d in ipairs(deps) do
			out[i] = {
				name = d.name,
				requirement = d.requirement,
				package = d.package,
				row = d.row,
				col_start = d.col_start,
				col_end = d.col_end,
			}
		end
		return out
	end

	local function names(shaped)
		local out = {}
		for i, d in ipairs(shaped) do
			out[i] = d.name
		end
		return out
	end

	for _, case in ipairs(CASES) do
		it("agrees on " .. case.desc, function()
			local ts = shape(parse_buffer(case.lines))
			local scanned = shape(fallback.parse_lines(case.lines))
			eq(ts, scanned, "treesitter vs fallback for: " .. case.desc)
			eq(case.expect, names(ts), "dep names for: " .. case.desc)
		end)
	end
end)

-- Shapes where the dep list is not `name/0`'s literal, in both backends.
describe("parser parity: dep list sources and non-Hex deps", function()
	if not elixir_parser_available() then
		return
	end

	local function module(...)
		local lines = { "defmodule App.MixProject do" }
		vim.list_extend(lines, { ... })
		lines[#lines + 1] = "end"
		return lines
	end

	local CASES = {
		{
			desc = "every clause of a deps/1 the project calls with an argument",
			expect = { "mox", "jason" },
			lines = module(
				"  def project, do: [app: :app, deps: deps(Mix.env())]",
				'  defp deps(:test), do: [{:mox, "~> 1.0"}]',
				"  defp deps(env) when env in [:dev, :prod] do",
				'    [{:jason, "~> 1.4"}]',
				"  end",
				'  defp deps, do: [{:zero_arity, "~> 9.0"}]'
			),
		},
		{
			desc = "a module attribute named by deps:",
			expect = { "jason", "plug" },
			lines = module(
				'  @other [{:not_this, "~> 9.0"}]',
				"  @deps [",
				'    {:jason, "~> 1.4"},',
				'    {:plug, "~> 1.15"}',
				"  ]",
				"  def project, do: [app: :app, deps: @deps]"
			),
		},
		{
			desc = "deps that are not public Hex packages, left out",
			expect = { "kept" },
			lines = module(
				"  defp deps do",
				"    [",
				'      {:a, "~> 1.0", github: "x/a"},',
				'      {:b, "~> 1.0", path: "../b"},',
				'      {:c, "~> 1.0", organization: "acme"},',
				'      {:d, "~> 1.0", repo: "acme"},',
				'      {:e, "~> 1.0", git: "https://x/e.git", tag: "v1"},',
				'      {:f, ">= 0.0.0", in_umbrella: true},',
				'      {:kept, "~> 1.0", only: [:dev, :test]}',
				"    ]",
				"  end"
			),
		},
		{
			desc = "string and atom hex: aliases, dropping one that isn't a literal",
			expect = { "a", "b", "c", "d" },
			packages = { "jason", "plug", "ecto", "mox" },
			lines = module(
				"  defp deps do",
				"    [",
				'      {:a, "~> 1.0", hex: "jason"},',
				'      {:b, "~> 1.0", hex: :plug},',
				'      {:c, "~> 1.0", hex: :"ecto"},',
				'      {:d, "~> 1.0", # note',
				'       only: :test, hex: "mox"},',
				'      {:e, "~> 1.0", hex: @package}',
				"    ]",
				"  end"
			),
		},
		{
			desc = "a comment between a tuple's elements",
			expect = { "a", "b" },
			lines = module(
				"  defp deps do",
				"    [",
				"      {:a, # why",
				'       "~> 1.0"},',
				"      {",
				"        # first",
				'        :b, "~> 1.0"}',
				"    ]",
				"  end"
			),
		},
		{
			desc = "keyword-list deps, leaving option values out",
			expect = { "jason", "plug", "mox", "ecto" },
			lines = module(
				"  defp deps do",
				"    [",
				'      {:jason, "~> 1.0",',
				'       only: :test, manager: "1.0.0"},',
				'      plug: "~> 1.15",',
				'      local: [path: "../local", tag: "1.0.0"],',
				'      mox: ">= 1.0.0 and < 2.0.0", ecto: "~> 3.0",',
				'      not_a_version: "assets"',
				"    ]",
				"  end"
			),
		},
		{
			desc = "an inline keyword list named by deps:",
			expect = { "jason" },
			lines = module(
				'  def project, do: [app: :app, version: "0.1.0", deps: [jason: "~> 1.0"]]'
			),
		},
		{
			desc = "options written as an explicit list",
			expect = { "kept", "aliased" },
			packages = { nil, "jason" },
			lines = module(
				"  defp deps do",
				"    [",
				'      {:a, "~> 1.0", [path: "../a"]},',
				'      {:b, "~> 1.0", [only: :dev, git: "https://x/b.git"]},',
				'      {:kept, "~> 1.0", [only: [:dev, :test], opts: [path: "x"]]},',
				'      {:aliased, "~> 1.0", [hex: "jason"]}',
				"    ]",
				"  end"
			),
		},
		{
			desc = "every operand of a ++ chain in project/0",
			expect = { "attr", "a", "inline", "b" },
			lines = module(
				'  @base [{:attr, "~> 1.0"}]',
				'  defp first, do: [{:a, "~> 1.0"}]',
				'  def project, do: [app: :app, deps: first() ++ @base ++ [{:inline, "~> 1.0"}] ++ last(:x)]',
				'  defp last(_env), do: [{:b, "~> 1.0"}]',
				'  defp deps, do: [{:unrelated, "~> 9.0"}]'
			),
		},
		{
			desc = "calls and attributes a deps function composes",
			expect = { "attr", "a", "dev", "test", "nested" },
			lines = module(
				"  def project, do: [app: :app, deps: deps()]",
				'  @base [{:attr, "~> 1.0"}]',
				"  defp deps do",
				'    unused = [{:unused, "~> 1.0"}] ++ ignored()',
				'    [{:a, "~> 1.0"}] ++',
				"      @base ++ dev_deps() ++ test_deps()",
				"  end",
				'  defp ignored, do: [{:ignored, "~> 1.0"}]',
				'  defp dev_deps, do: [{:dev, "~> 1.0"}]',
				'  defp test_deps, do: [{:test, "~> 1.0"}] ++ nested()',
				"  defp nested do",
				'    [{:nested, "~> 1.0"}] ++ deps()',
				"  end"
			),
		},
		{
			desc = "a deps function that only delegates",
			expect = { "a" },
			lines = module(
				"  def project, do: [app: :app, deps: deps()]",
				"  defp deps, do: all_deps()",
				"  defp all_deps do",
				"    Mix.env()",
				"    listed(:prod)",
				"  end",
				'  defp listed(_), do: [{:a, "~> 1.0"}]'
			),
		},
		{
			desc = "comments after the returned expression and before a value",
			expect = { "a", "b", "c" },
			lines = module(
				"  def project do",
				"    [",
				"      app: :app,",
				"      deps: # see below",
				"        deps()",
				"    ]",
				"    # trailing",
				"  end",
				"  defp deps do",
				"    list = a() ++ b()",
				"    # between",
				"    list",
				"    # trailing",
				"  end",
				'  defp a, do: [{:a, "~> 1.0"}]',
				"  defp b do",
				'    [{:b, "~> 1.0"}] ++ c()',
				"    # trailing",
				"  end",
				'  defp c, do: [{:c, "~> 1.0"}]'
			),
		},
		{
			desc = "a parenthesized ++ chain",
			expect = { "a", "b", "c" },
			lines = module(
				"  defp deps do",
				'    ([{:a, "~> 1.0"}] ++ more()) ++ last()',
				"  end",
				'  defp more, do: [{:b, "~> 1.0"}]',
				'  defp last, do: [{:c, "~> 1.0"}]'
			),
		},
		{
			desc = "a do: body starting on the next line",
			expect = { "a", "b" },
			lines = module(
				"  defp deps, do:",
				"    base() ++",
				"      [",
				'        {:a, "~> 1.0"}',
				"      ]",
				"  defp base, do:",
				"",
				'    [{:b, "~> 1.0"}]'
			),
		},
		{
			desc = "a list passed through a local helper",
			expect = { "a" },
			lines = module(
				"  def project, do: [app: :app, deps: deps()]",
				'  defp deps, do: enabled([{:a, "~> 1.0"}])',
				"  defp enabled(deps), do: Enum.filter(deps, & &1)"
			),
		},
		{
			desc = "a tuple nested in a dep's options, not read as a dep",
			expect = { "a", "b" },
			lines = module(
				"  defp deps do",
				"    [",
				'      {:a, "~> 1.0", system_env: [{:foo, "bar"}]},',
				'      {:b, "~> 2.0"}',
				"    ]",
				"  end"
			),
		},
		{
			desc = "names that are not valid Hex package names, dropped",
			expect = { "ok_name" },
			lines = module(
				"  defp deps do",
				'    [{:"../users/x", "~> 1.0"}, {:"a&b", "~> 1.0"}, {:ok_name, "~> 1.0"}]',
				"  end"
			),
		},
	}

	-- Every wrapper around the dep list, with `deps/0` returning jason and plug.
	for value, expect in pairs({
		["deps()"] = { "jason", "plug" },
		["with_lock(deps())"] = { "jason", "plug" },
		["with_lock(extra() ++ deps())"] = { "jason", "plug", "extra" },
		["Enum.reject(deps(), &is_nil/1)"] = { "jason", "plug" },
		["deps() |> Enum.reject(&is_nil/1)"] = { "jason", "plug" },
		["Enum.concat(deps(), extra())"] = { "jason", "plug", "extra" },
		["List.flatten([deps(), extra()])"] = { "jason", "plug", "extra" },
		['deps() -- [{:plug, "~> 1.14"}]'] = { "jason", "plug" },
		['deps() -- [{:plug, "~> 1.14"}] ++ extra()'] = { "jason", "plug" },
		['deps() -- [{:plug, "~> 1.14"}] |> Enum.concat(extra())'] = { "jason", "plug", "extra" },
		["(deps() -- []) ++ extra()"] = { "jason", "plug", "extra" },
		["[deps(), [extra()]] |> List.flatten()"] = { "jason", "plug", "extra" },
		["deps() |> with_test() |> Enum.uniq()"] = { "jason", "plug", "mox" },
		["Enum.reject(deps(), fn a, b -> extra() end)"] = { "jason", "plug" },
		["filter(deps(), fn _a, _b -> true end, only: :dev, env: :test)"] = {
			"jason",
			"plug",
			"filtered",
		},
		["with_lock(deps(), except: extra())"] = { "jason", "plug" },
		["with_lock deps() ++ extra()"] = { "jason", "plug", "extra" },
		["deps() ++ Other.extra() ++ extra()"] = { "jason", "plug", "extra" },
		["deps() || extra()"] = {},
		["Enum.concat(@base, Enum.uniq(deps()))"] = { "attr", "jason", "plug" },
	}) do
		local shared = {
			'  @base [{:attr, "~> 1.0"}]',
			"  defp deps do",
			'    [{:jason, "~> 1.4"}, {:plug, "~> 1.14"}]',
			"  end",
			'  defp extra, do: [{:extra, "~> 1.0"}]',
			'  defp with_test(deps), do: deps ++ [{:mox, "~> 1.0"}]',
			'  defp filter(_, _, _), do: [{:filtered, "~> 1.0"}]',
			"  defp with_lock(deps) do",
			"    for dep <- deps do",
			"      put_elem(dep, 1, @lock[elem(dep, 0)])",
			"    end",
			"  end",
		}
		CASES[#CASES + 1] = {
			desc = "deps: " .. value,
			expect = expect,
			lines = module("  def project, do: [app: :app, deps: " .. value .. "]", unpack(shared)),
		}
		CASES[#CASES + 1] = {
			desc = "a function returning " .. value,
			expect = expect,
			lines = module(
				"  def project, do: [app: :app, deps: all()]",
				"  defp all do",
				"    Mix.env()",
				"    " .. value,
				"  end",
				unpack(shared)
			),
		}
	end

	vim.list_extend(CASES, {
		{
			desc = "wrapped lists sharing a line, each read once",
			expect = { "a", "b" },
			lines = module(
				'  def project, do: [deps: Enum.concat([{:a, "~> 1.0"}], [{:b, "~> 1.0"}]), x: [{:c, "1.0"}]]'
			),
		},
		{
			desc = "a pipe over several lines, in project/0 and in a function",
			expect = { "a", "b", "c" },
			lines = module(
				"  def project do",
				"    [",
				"      deps:",
				"        deps()",
				"        |> Enum.concat(more())",
				"        |> Enum.uniq(),",
				"      app: :app",
				"    ]",
				"  end",
				"  defp deps do",
				"    all =",
				"      base()",
				"      # keep these",
				"      |> Enum.reject(&is_nil/1)",
				"",
				"    all",
				"  end",
				'  defp base, do: [{:a, "~> 1.0"}]',
				"  defp more do",
				"    List.flatten([",
				'      {:b, "~> 1.0"},',
				"      last()",
				"    ])",
				"  end",
				'  defp last, do: [{:c, "~> 1.0"}]'
			),
		},
		{
			desc = "a wrapped module attribute",
			expect = { "a", "b" },
			lines = module(
				'  @base [{:a, "~> 1.0"}]',
				"  @deps Enum.concat(@base, more())",
				"",
				"  def project, do: [deps: @deps |> Enum.uniq()]",
				'  defp more, do: [{:b, "~> 1.0"}]',
				'  defp other, do: [{:c, "~> 1.0"}]'
			),
		},
		{
			desc = "a wrapped ++ of a clause with a github dep and deps/0",
			expect = { "phoenix" },
			lines = module(
				"  def project do",
				"    [",
				"      app: :livebook,",
				"      deps: with_lock(target_deps(Mix.target()) ++ deps()),",
				"      docs: &docs/0",
				"    ]",
				"  end",
				"  defp deps do",
				'    [{:phoenix, "~> 1.8"}]',
				"  end",
				'  defp target_deps(:app), do: [{:elixirkit, github: "livebook-dev/elixirkit"}]',
				"  defp target_deps(_), do: []",
				"  defp with_lock(deps) do",
				"    for dep <- deps do",
				"      dep",
				"    end",
				"  end"
			),
		},
	})

	vim.list_extend(CASES, {
		{
			desc = "a list element call returning a tuple from either branch of an if",
			expect = { "phoenix_ecto", "phoenix" },
			lines = module(
				"  def project, do: [app: :app, deps: deps()]",
				"  defp deps do",
				'    [phoenix_dep(), {:phoenix_ecto, "~> 4.7.0"}]',
				"  end",
				"  defp phoenix_dep do",
				'    if path = System.get_env("PHOENIX_PATH") do',
				"      {:phoenix, path: path, override: true}",
				"    else",
				'      {:phoenix, "~> 1.8"}',
				"    end",
				"  end"
			),
		},
		{
			desc = "list element calls in an inline list, through branches and other functions",
			expect = { "a", "b", "c", "d", "e", "f", "h", "i", "g" },
			lines = module(
				"  def project, do: [deps: [one(), two(), three(), four(), five(), six()]]",
				'  defp one, do: {:a, "~> 1.0"}',
				"  defp two do",
				'    if Mix.env() == :test, do: {:b, "~> 1.0"}, else: {:c, "~> 1.0"}',
				"  end",
				"  defp three do",
				'    case System.get_env("D") do',
				"      nil ->",
				'        {:d, "~> 1.0"}',
				"",
				"      path ->",
				"        Mix.shell().info(path)",
				'        {:e, "~> 1.0"}',
				"    end",
				"  end",
				"  defp four do",
				'    unless Mix.env() == :test do {:f, "~> 1.0"} else seven() end',
				"  end",
				"  defp five do",
				"    dep = {",
				"      :h,",
				'      "~> 1.0"',
				"    }",
				"",
				"    dep",
				"  end",
				"  defp six do",
				"    cond do",
				'      true -> {:i, "~> 1.0"}',
				"    end",
				"  end",
				"  defp seven, do: eight()",
				'  defp eight, do: ({:g, "~> 1.0"})',
				'  defp five_b, do: {:unused, "~> 1.0"}',
				"  defp deps, do: []"
			),
		},
		{
			desc = "option values, patterns, arguments and uncalled functions stay excluded",
			expect = { "a", "b" },
			lines = module(
				"  def project, do: [app: :app, deps: with_lock(deps(), opts())]",
				"  defp deps do",
				"    [",
				'      {:a, "~> 1.0", only: envs(), system_env: [opts()]},',
				"      Other.opts(),",
				"      named(:x),",
				"      pick()",
				"    ]",
				"  end",
				"  defp pick do",
				'    case File.read("x") do',
				'      {:ok, "1.0.0"} -> {:b, "~> 2.0"}',
				'      _ -> send(self(), {:sent, "1.0"})',
				"    end",
				"  end",
				'  defp opts, do: {:env, "prod"}',
				"  defp envs, do: [:dev]",
				'  defp named(_), do: {:named, "1.0"}',
				'  defp uncalled, do: {:uncalled, "1.0"}',
				"  defp with_lock(deps, _), do: deps"
			),
		},
		{
			desc = "a ++ inside if branches of the deps function",
			expect = { "a", "b" },
			lines = module(
				"  def project, do: [app: :app, deps: deps()]",
				"  defp deps do",
				"    if Mix.env() == :test do",
				"      base() ++ extra()",
				"    else",
				"      base()",
				"    end",
				"  end",
				'  defp base, do: [{:a, "~> 1.0"}]',
				'  defp extra, do: [{:b, "~> 1.0"}]'
			),
		},
	})

	local function names(deps)
		return vim.tbl_map(function(d)
			return d.name
		end, deps)
	end

	for _, case in ipairs(CASES) do
		it("agrees on " .. case.desc, function()
			for backend, deps in pairs({
				treesitter = parse_buffer(case.lines),
				fallback = fallback.parse_lines(case.lines),
			}) do
				eq(case.expect, names(deps), backend)
				for i, package in pairs(case.packages or {}) do
					eq(package, deps[i].package, backend)
				end
				for _, d in ipairs(deps) do
					local span = case.lines[d.row + 1]:sub(d.col_start, d.col_end + 1)
					eq('"' .. d.requirement .. '"', span, backend .. " span of " .. d.name)
				end
			end
		end)
	end
end)
