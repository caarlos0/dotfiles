#!/bin/sh
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

pass() {
  printf '  ok  %s\n' "$1"
}

check_shell() {
  if ! command -v shellcheck >/dev/null 2>&1; then
    fail "shellcheck is required"
  fi
  for f in setup macos/*.sh test/*.sh bin/* gh/extensions/*/*; do
    [ -f "$f" ] || continue
    shebang=$(head -n 1 "$f")
    case "$shebang" in
      '#!/bin/sh' | '#!/usr/bin/env sh')
        shellcheck --shell=sh -S warning "$f" || fail "shellcheck (sh): $f"
        ;;
      '#!/bin/bash' | '#!/usr/bin/env bash')
        shellcheck --shell=bash -S warning "$f" || fail "shellcheck (bash): $f"
        ;;
    esac
  done
  pass "shellcheck (sh/bash portability and warnings)"
}

check_fish() {
  if ! command -v fish >/dev/null 2>&1; then
    return 0
  fi
  for f in fish/config.fish fish/functions/*.fish bin/*; do
    [ -f "$f" ] || continue
    case "$f" in
      *.fish)
        fish --no-execute "$f" || fail "fish syntax: $f"
        ;;
      *)
        shebang=$(head -n 1 "$f")
        case "$shebang" in
          *fish*)
            fish --no-execute "$f" || fail "fish syntax: $f"
            ;;
        esac
        ;;
    esac
  done
  pass "fish syntax"
}

check_json() {
  if ! command -v jq >/dev/null 2>&1; then
    fail "jq is required"
  fi
  for f in .luarc.json copilot/*.json copilot/hooks/*.json; do
    [ -f "$f" ] || continue
    jq empty "$f" || fail "invalid JSON: $f"
  done
  pass "JSON configs and hooks"
}

check_copilot_config_ini() {
  lineno=0
  while IFS= read -r line || [ -n "$line" ]; do
    lineno=$((lineno + 1))
    case "$line" in
      "" | \#* | \;*) continue ;;
      *=*) ;;
      *) fail "copilot/config.ini:$lineno: expected key=value" ;;
    esac
    key=$(printf '%s' "${line%%=*}" | sed 's/[[:space:]]*$//')
    val=$(printf '%s' "${line#*=}" | sed 's/^[[:space:]]*//')
    if [ -z "$key" ] || [ -z "$val" ]; then
      fail "copilot/config.ini:$lineno: empty key or value"
    fi
  done < copilot/config.ini
  pass "copilot/config.ini format"
}

check_invariants() {
  # setup must not run manual macOS scripts or Neovim plugin/parser updates
  if grep -E '(set-defaults\.sh|vim\.pack\.update|TSInstallConfigured|TSUpdate|nvim-treesitter)' setup >/dev/null; then
    fail "setup must not invoke manual macOS preference scripts or Neovim updates"
  fi

  # Neovim must not install Tree-sitter parsers on startup
  if grep -E '^[[:space:]]*install_parsers\(\)' nvim/lua/plugins/syntax.lua >/dev/null; then
    fail "nvim/lua/plugins/syntax.lua must not call install_parsers() on startup"
  fi

  # Copilot agents/skills live in caarlos0/copilot, not this repo
  [ ! -d agents ] || fail "retired agents/ directory must not exist in dotfiles"
  [ ! -d skills ] || fail "retired skills/ directory must not exist in dotfiles"

  # Every bin/ script must be executable and have a shebang
  for f in bin/*; do
    [ -f "$f" ] || continue
    [ -x "$f" ] || fail "$f must be executable"
    case "$(head -n 1 "$f")" in
      '#!'*) ;;
      *) fail "$f missing shebang" ;;
    esac
  done

  # Launchers in bin/ must use qualified plugin:agent names
  for f in bin/*; do
    [ -f "$f" ] || continue
    agents=$(grep -oE -- '--agent[= ]+[^[:space:]"'"'"']+' "$f" | sed -E 's/^--agent[= ]+//' || true)
    for agent in $agents; do
      case "$agent" in
        *:*) ;;
        *) fail "$f: --agent '$agent' must use qualified <plugin>:<agent> name" ;;
      esac
    done
  done

  # gh extensions must have an executable matching their directory name
  for dir in gh/extensions/*; do
    [ -d "$dir" ] || continue
    name=$(basename "$dir")
    case "$name" in
      gh-*) ;;
      *) fail "$dir: gh extension directory must start with gh-" ;;
    esac
    [ -x "$dir/$name" ] || fail "$dir/$name must exist and be executable"
  done

  # Rex is the only macOS terminal in Dock lists and Hammerspoon
  for f in macos/dock.*.txt; do
    [ -f "$f" ] || continue
    grep -q '/Applications/Rex\.app' "$f" || fail "$f: missing /Applications/Rex.app"
    if grep -iE '/(Ghostty|Rio|iTerm|Alacritty|WezTerm|Kitty)\.app' "$f" >/dev/null; then
      fail "$f: retired terminal app referenced"
    fi
  done
  grep -q 'launchOrFocus("Rex")' hammerspoon/init.lua || fail "hammerspoon/init.lua: missing Rex binding"

  pass "repo structural invariants"
}

test_bazel_cleanup() {
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-test.XXXXXX")
  trap 'rm -rf "$tmp"' EXIT

  if command -v md5sum >/dev/null 2>&1; then
    hash_path() { printf '%s' "$1" | md5sum | cut -d ' ' -f 1; }
  else
    hash_path() { printf '%s' "$1" | md5 -q; }
  fi

  root="$tmp/bazel-root"
  mkdir -p "$root"

  # 1. Stale cache (workspace missing, no server pid) -> should be removed
  stale_ws="$tmp/missing-ws"
  stale_hash=$(hash_path "$stale_ws")
  mkdir -p "$root/$stale_hash/execroot"
  printf '%s\n' "$stale_ws" > "$root/$stale_hash/execroot/DO_NOT_BUILD_HERE"

  # 2. Active cache (workspace exists) -> must be kept
  active_ws="$tmp/active-ws"
  mkdir -p "$active_ws"
  active_hash=$(hash_path "$active_ws")
  mkdir -p "$root/$active_hash/execroot"
  printf '%s\n' "$active_ws" > "$root/$active_hash/execroot/DO_NOT_BUILD_HERE"

  # 3. Running server cache (workspace missing, server.pid.txt present) -> must be kept
  running_ws="$tmp/running-ws"
  running_hash=$(hash_path "$running_ws")
  mkdir -p "$root/$running_hash/execroot" "$root/$running_hash/server"
  printf '%s\n' "$running_ws" > "$root/$running_hash/execroot/DO_NOT_BUILD_HERE"
  printf '12345\n' > "$root/$running_hash/server/server.pid.txt"

  # Dry run keeps everything and selects 1 cache
  out=$(./bin/bazel-cleanup --dry-run --output-user-root "$root")
  printf '%s' "$out" | grep -q '1 cache(s) selected.' || fail "bazel-cleanup --dry-run wrong count: $out"
  [ -d "$root/$stale_hash" ] || fail "bazel-cleanup --dry-run deleted stale cache"

  # Real run removes only stale cache
  ./bin/bazel-cleanup --yes --output-user-root "$root" >/dev/null
  [ ! -d "$root/$stale_hash" ] || fail "bazel-cleanup --yes did not remove stale cache"
  [ -d "$root/$active_hash" ] || fail "bazel-cleanup --yes removed active cache"
  [ -d "$root/$running_hash" ] || fail "bazel-cleanup --yes removed running server cache"

  rm -rf "$tmp"
  trap - EXIT
  pass "bin/bazel-cleanup behavioral test"
}

test_review_and_wt_cli() {
  if ! command -v fish >/dev/null 2>&1; then
    return 0
  fi
  ./bin/review --help >/dev/null || fail "bin/review --help failed"
  if ./bin/review --tab --split >/dev/null 2>&1; then
    fail "bin/review --tab --split should fail"
  fi
  if ./bin/review 1 2 >/dev/null 2>&1; then
    fail "bin/review with multiple PRs and no --tab/--split should fail"
  fi
  ./bin/wt --help >/dev/null || fail "bin/wt --help failed"
  pass "bin/review and bin/wt CLI tests"
}

test_factory() {
  tmp=$(mktemp -d "$TMPDIR/dotfiles-factory.XXXXXX")
  trap 'rm -rf "$tmp"' EXIT

  cat > "$tmp/copilot" <<'EOF'
#!/bin/sh
if [ "$1" = sessions ]; then
  [ "$*" = "sessions list --json --cwd $PWD --limit 100" ] || exit 2
  printf '%s\n' "$FACTORY_SESSIONS"
  exit "${FACTORY_LIST_STATUS:-0}"
fi
printf '%s\n' "$@"
EOF
  chmod +x "$tmp/copilot"

  expected=$(printf '%s\n' --agent factory:general --name factory --no-sandbox --model gemini-4-neon --yolo)
  out=$(PATH="$tmp:$PATH" FACTORY_SESSIONS='{"sessions":[]}' ./bin/factory)
  [ "$out" = "$expected" ] || fail "factory empty session list: $out"
  out=$(PATH="$tmp:$PATH" FACTORY_SESSIONS='{"sessions":[{"name":"other","resumeId":"other-id"}]}' ./bin/factory)
  [ "$out" = "$expected" ] || fail "factory new session: $out"

  expected=$(printf '%s\n' --agent factory:general --resume newest-id --no-sandbox --model gemini-4-neon --yolo)
  out=$(PATH="$tmp:$PATH" FACTORY_SESSIONS='{"sessions":[{"name":"other","resumeId":"other-id"},{"name":"factory","resumeId":"newest-id"},{"name":"factory","resumeId":"older-id"}]}' ./bin/factory)
  [ "$out" = "$expected" ] || fail "factory resume session: $out"

  if PATH="$tmp:$PATH" FACTORY_SESSIONS='{"sessions":[]}' FACTORY_LIST_STATUS=1 ./bin/factory > "$tmp/out" 2> "$tmp/err"; then
    fail "factory should fail when session listing fails"
  fi
  [ ! -s "$tmp/out" ] || fail "factory launched after session listing failed"

  rm -rf "$tmp"
  trap - EXIT
  pass "bin/factory session selection"
}

check_shell
check_fish
check_json
check_copilot_config_ini
check_invariants
test_bazel_cleanup
test_review_and_wt_cli
test_factory
