# Machine-local recipes (not committed); `import?` skips it when absent.
import? 'private.just'

# Run the busted suite (no Neovim required)
test:
    busted

# Run the headless-Neovim integration suite
test-nvim:
    nvim --headless -u NONE -i NONE -l test/run.lua

# Run lint checks
lint:
    luacheck .

# Format the codebase in place
format:
    stylua .

# Check formatting without modifying files
fmt-check:
    stylua --check .

# Fast static checks for the pre-commit hook (no tests)
check-fast: fmt-check lint

# Run by the pre-commit hook in place of `check-fast`, in an export of the staged
# files, so unstaged work neither hides a broken commit nor blocks a good one.
# Anything you add to `check-fast` belongs here too.
check-staged: fmt-check lint

# Record the commit `check` starts from, so its last line credits the pre-push
# stamp only when the run ends on that same commit with a clean tree.
_verify-begin:
    h=.raven/git-hooks/lib/with-verified-cache.sh; [ -f "$h" ] || h="$(git worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')/$h"; [ -f "$h" ] && sh "$h" --begin check "$PPID" || true

# Full local verification (also run by the pre-push hook).
# A successful run credits the pre-push stamp too, so a manual `just check`
# right before pushing skips a redundant rerun in the hook.
check: _verify-begin check-fast test test-nvim
    h=.raven/git-hooks/lib/with-verified-cache.sh; [ -f "$h" ] || h="$(git worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')/$h"; [ -f "$h" ] && sh "$h" --finish check "$PPID" || true

# Report known advisories in dependency manifests -- a no-op for this template.
#
# Raven standardizes `just audit` on osv-scanner, which reads lockfiles for npm,
# PyPI, crates.io, Go, Hex, Maven and others, but has no Lua input at all:
# LuaRocks rockspecs are not one of its scan targets. The recipe still exists so
# `just audit` means the same thing in every Raven template, and so the gap is
# stated out loud rather than reported as a clean scan.
audit:
    @echo "No dependency audit for Lua: osv-scanner reads no LuaRocks manifest."
    @echo "Rock dependencies are NOT covered by 'just audit' -- treat this as a known gap."

# Install pre-commit (fast checks) and pre-push (full check) git hooks
install-hooks:
    #!/usr/bin/env sh
    # Resolve Git's effective hooks dir (honors core.hooksPath and linked
    # worktrees) so hooks land where Git will run them, not a hard-coded
    # .git/hooks that a custom hooksPath would ignore.
    hooks_dir=$(git rev-parse --git-path hooks) || exit 1
    install_hook() {
        name="$1"
        cmd="$2"
        path="$hooks_dir/$name"
        if [ -f "$path" ]; then
            echo "A $name hook already exists at $path."
            echo "To use RAVEN's gate, add this line to it:"
            printf "  %s\n" "$cmd"
        else
            mkdir -p "$hooks_dir"
            printf '#!/bin/sh\n%s\n' "$cmd" > "$path"
            chmod +x "$path"
            echo "Installed $path to run '$cmd'."
        fi
    }
    install_hook pre-commit "just check-fast"
    install_hook pre-push "just check"
