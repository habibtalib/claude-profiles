#!/usr/bin/env bash
# migrate-to.sh <target-host> — copy this Mac's Claude Code setup (primary ~/.claude,
# ~/.claude-profiles/*, ~/.claude.json, MCP configs, session history) plus a chosen set
# of repos to another Mac over SSH (LAN `.local` name or Tailscale name).
#
# Same-path copy: the target must use the same username/$HOME, so every absolute path in
# MCP configs, profile symlinks and session transcripts stays valid without rewriting.
# Idempotent — re-run to top up (no --delete; target-only files are left alone).
#
# Usage:
#   migrate-to.sh <host> [--repos FILE] [--with-ssh] [--no-rebuild] [--yes] [--dry-run]
#     --repos FILE   one path per line, relative to $HOME (default: DEFAULT_REPOS in migrate.local.sh)
#     --with-ssh     also copy ~/.ssh (private keys!) — otherwise register the target's own key
#     --no-rebuild   skip composer/npm/uv dependency installs on the target
#     --yes          skip the confirmation after the dry run
#     --dry-run      stop after the dry run
#
# Logins are NOT copied (macOS Keychain). After it finishes: `claude` → /login, then
# `ccp <profile>` → /login per profile, and /mcp → authenticate OAuth servers.
set -euo pipefail

# Your settings: migrate.local.sh next to this script (gitignored; see migrate.local.example.sh).
DEFAULT_REPOS=()                       # paths relative to $HOME
EXTRA_CONFIGS=()                       # extra paths relative to $HOME, e.g. .config/mytool
ZSHRC_PATTERN='claude-profiles|agy-profiles|CLAUDE_PROFILE_|AGY_PROFILE'  # ~/.zshrc lines to carry over
CHECK_APPS=()                          # apps to report as MISSING on the target, e.g. (Docker)
ENV_WARNING=""                         # extra warning printed at the end
LOCAL_CONF="$(cd "$(dirname "$0")" && pwd)/migrate.local.sh"
[ -f "$LOCAL_CONF" ] && . "$LOCAL_CONF"

HOST="" REPOS_FILE="" WITH_SSH="" REBUILD=1 YES="" DRY_ONLY=""
while [ $# -gt 0 ]; do
  case "$1" in
    --repos) REPOS_FILE="$2"; shift 2 ;;
    --with-ssh) WITH_SSH=1; shift ;;
    --no-rebuild) REBUILD=""; shift ;;
    --yes) YES=1; shift ;;
    --dry-run) DRY_ONLY=1; shift ;;
    -h|--help) sed -n 2,19p "$0"; exit 0 ;;
    -*) echo "unknown option $1"; exit 1 ;;
    *) HOST="$1"; shift ;;
  esac
done
[ -n "$HOST" ] || { sed -n 2,19p "$0"; exit 1; }
TARGET="$(whoami)@$HOST"

if [ -n "$REPOS_FILE" ]; then
  REPOS=(); while IFS= read -r l; do l="${l%%#*}"; l="$(echo "$l" | xargs)"; [ -n "$l" ] && REPOS+=("$l"); done < "$REPOS_FILE"
else
  REPOS=(${DEFAULT_REPOS[@]+"${DEFAULT_REPOS[@]}"})
fi
[ ${#REPOS[@]} -gt 0 ] || echo "note: no repos listed (set DEFAULT_REPOS in migrate.local.sh or pass --repos FILE); copying the Claude setup only"

say() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
rsh() { ssh -o BatchMode=yes -o ConnectTimeout=10 "$TARGET" "$@"; }

# ---------------------------------------------------------------- 1. preflight
say "Preflight: $TARGET"
rsh true 2>/dev/null || { echo "cannot ssh to $TARGET non-interactively."; echo "Enable Remote Login on the target (System Settings → General → Sharing) and run: ssh-copy-id $TARGET"; exit 1; }
read -r R_HOME R_ARCH R_CLAUDE_RUNNING R_RSYNC <<<"$(rsh 'echo "$HOME" "$(uname -m)" "$(pgrep -x claude | xargs -n1 ps -o args= -p | grep -vq -- --chrome-native-host && echo yes || echo no)" "$( [ -x /opt/homebrew/bin/rsync ] && echo /opt/homebrew/bin/rsync || command -v rsync)"')"
[ "$R_HOME" = "$HOME" ] || { echo "target \$HOME is $R_HOME, not $HOME — same-path copy needs the same username"; exit 1; }
[ "$R_ARCH" = "$(uname -m)" ] || echo "warning: arch differs ($R_ARCH vs $(uname -m)) — rebuild native deps on target"
[ "$R_CLAUDE_RUNNING" = no ] || { echo "a claude process is running on the target — quit it first"; exit 1; }
echo "home=$R_HOME arch=$R_ARCH remote rsync=$R_RSYNC"
# login shell + ~/.zshrc: Homebrew / ~/.local/bin PATHs live there, not in plain ssh
rsh "CHECK_APPS='${CHECK_APPS[*]-}' zsh -l" <<'EOF' | sed 's/^/  /'
source ~/.zshrc >/dev/null 2>&1
for t in claude node npm php composer uv python3 docker git; do printf "%-9s %s\n" "$t" "$(command -v $t || echo MISSING)"; done
for a in ${=CHECK_APPS}; do printf "%-9s %s\n" "$a.app" "$([ -d "/Applications/$a.app" ] && echo ok || echo MISSING)"; done
EOF
pgrep -x claude | xargs -n1 ps -o args= -p | grep -vq -- --chrome-native-host && echo "note: claude is running HERE — sessions after this copy won't be included; re-run later to top up."

RSYNC=(rsync -aH --partial --info=progress2 --human-readable --rsync-path="$R_RSYNC")
# Patterns are anchored at the copied dir's root (we always sync "src/" → "dst/").
# Never use an unanchored `cache/`: ~/.claude/plugins/cache holds the installed plugins.
runtime_excludes() {  # $1 = anchor prefix: "/" for ~/.claude, "/*/" for each profile dir
  local p="$1" x
  for x in cache/ debug/ telemetry/ 'daemon*' ide/ jobs/ statsig/ shell-snapshots/ session-env/ backups/; do
    printf -- '--exclude=%s%s\n' "$p" "$x"
  done
  printf -- '--exclude=%s\n' '*.lock' .DS_Store
}
# repo root + one nesting level (a folder may hold several repos)
REPO_EXCLUDES=(--exclude=node_modules/ --exclude=.venv/ --exclude=.next/ --exclude=.DS_Store)
for p in '/' '/*/'; do
  REPO_EXCLUDES+=("--exclude=${p}vendor/" "--exclude=${p}storage/logs/" "--exclude=${p}storage/framework/cache/"
    "--exclude=${p}storage/framework/sessions/" "--exclude=${p}storage/framework/views/"
    "--exclude=${p}storage/app/media/" "--exclude=${p}storage/app/published/" "--exclude=${p}.claude/worktrees/")  # uploads + throwaway agent checkouts
done

# job list: "label|path relative to \$HOME|excludes-name"  (dirs sync as src/ → same path/)
JOBS=() LINKS=()
for r in "${REPOS[@]}"; do
  [ -d "$HOME/$r" ] || { echo "skip (missing): ~/$r"; continue; }
  if [ -L "$HOME/$r" ]; then  # copy the real dir, recreate the symlink on the target
    real="$(cd "$HOME/$r" && pwd -P)"
    case "$real" in "$HOME"/*) ;; *) echo "skip (symlink outside \$HOME): ~/$r → $real"; continue ;; esac
    LINKS+=("$r|$(readlink "$HOME/$r")"); r="${real#"$HOME"/}"
  fi
  JOBS+=("repo|$r|REPO")
done
JOBS+=("claude|.claude|CLAUDE" "profiles|.claude-profiles|PROFILES" "file|.claude.json|NONE" "file|.gitconfig|NONE")
for d in .config/git .docker/mcp ${EXTRA_CONFIGS[@]+"${EXTRA_CONFIGS[@]}"}; do
  [ -e "$HOME/$d" ] && JOBS+=("config|$d|NONE")
done
[ -n "$WITH_SSH" ] && JOBS+=("ssh|.ssh|NONE")

run_jobs() {  # $1 = extra rsync flags (e.g. --dry-run --stats)
  local j label rel ex src dst ex_args
  for j in "${JOBS[@]}"; do
    IFS='|' read -r label rel ex <<<"$j"
    ex_args=()
    case "$ex" in
      REPO) ex_args=("${REPO_EXCLUDES[@]}") ;;
      CLAUDE) while IFS= read -r x; do ex_args+=("$x"); done < <(runtime_excludes /) ;;
      PROFILES) while IFS= read -r x; do ex_args+=("$x"); done < <(runtime_excludes '/*/') ;;
    esac
    if [ -d "$HOME/$rel" ]; then src="$HOME/$rel/"; dst="$HOME/$rel/"; else src="$HOME/$rel"; dst="$HOME/$rel"; fi
    rsh "mkdir -p '$(dirname "$HOME/$rel")'"
    if [ "$1" = dry ]; then
      printf '  %-8s %-55s ' "$label" "~/$rel"
      "${RSYNC[@]}" --dry-run --stats ${ex_args[@]+"${ex_args[@]}"} "$src" "$TARGET:$dst" 2>&1 \
        | awk -F': ' '/Total transferred file size/ {print "to send: " $2}'
    else
      say "$label ~/$rel"
      "${RSYNC[@]}" ${ex_args[@]+"${ex_args[@]}"} "$src" "$TARGET:$dst"
    fi
  done
}

# ---------------------------------------------------------------- dry run
say "Dry run (what would be sent)"
run_jobs dry
[ -n "$DRY_ONLY" ] && exit 0
if [ -z "$YES" ]; then read -r -p $'\nProceed with the real copy? [y/N] ' a; [ "$a" = y ] || [ "$a" = Y ] || exit 1; fi

# ---------------------------------------------------------------- 2-4. copy
run_jobs real
for l in ${LINKS[@]+"${LINKS[@]}"}; do
  IFS='|' read -r rel tgt <<<"$l"
  rsh "[ -e ~/'$rel' ] || [ -L ~/'$rel' ] || ln -s '$tgt' ~/'$rel'" && echo "  symlink ~/$rel → $tgt"
done

# ---------------------------------------------------------------- 5. shell
say "Shell config (~/.zshrc on target)"
SNIPPET="$(grep -E "$ZSHRC_PATTERN" "$HOME/.zshrc" || true)"
if [ -n "$SNIPPET" ]; then
  if rsh 'grep -q "claude-profiles.zsh" ~/.zshrc 2>/dev/null'; then
    echo "  target ~/.zshrc already sources claude-profiles.zsh — leaving it alone"
  else
    printf '\n# --- added by claude-profiles/migrate-to.sh %s ---\n%s\n' "$(date +%F)" "$SNIPPET" | rsh 'cat >> ~/.zshrc'
    echo "  appended to target ~/.zshrc:"; echo "$SNIPPET" | sed 's/^/    /'
  fi
fi

# ---------------------------------------------------------------- 6. rebuild deps
if [ -n "$REBUILD" ]; then
  say "Rebuilding dependencies on target (log: ~/migrate-rebuild.log there)"
  REMOTE_DIRS=""; for r in "${REPOS[@]}"; do REMOTE_DIRS+="$HOME/$r "; done
  # Never runs artisan / DB commands — some .env files point at production.
  rsh "zsh -lc 'source ~/.zshrc >/dev/null 2>&1
    for top in $REMOTE_DIRS; do
      [ -d \"\$top\" ] || continue
      for d in \$(find \"\$top\" -maxdepth 3 \\( -name composer.lock -o -name package-lock.json -o -name pyproject.toml \\) -not -path \"*/node_modules/*\" -not -path \"*/vendor/*\" -not -path \"*/.claude/*\" -exec dirname {} \\; | sort -u); do
        echo \"--- \$d\"
        ( cd \"\$d\"
          [ -f composer.lock ] && composer install --no-interaction --no-scripts -q
          [ -f package-lock.json ] && npm ci --no-audit --no-fund --loglevel=error
          [ -f pyproject.toml ] && [ ! -f package.json ] && { command -v uv >/dev/null || { echo \"uv missing: brew install uv\"; exit 1; }; uv venv -q && uv pip install -q -e . ; }
        ) || echo \"!!! failed in \$d\"
      done
    done' > ~/migrate-rebuild.log 2>&1 &
    echo started in background"
fi

# ---------------------------------------------------------------- verify
say "Repo check (HEAD + working-tree status, source vs target)"
printf '  %-48s %s\n' REPO RESULT
for r in "${REPOS[@]}"; do
  [ -e "$HOME/$r" ] || continue
  for g in $(cd "$HOME" && find "$r" -maxdepth 3 -name .git -not -path '*/node_modules/*' 2>/dev/null); do
    d="${g%/.git}"
    l="$(git -C "$HOME/$d" rev-parse HEAD 2>/dev/null) $(git -C "$HOME/$d" status --porcelain --ignored=no 2>/dev/null | shasum | cut -c1-12)"
    t="$(rsh "cd ~/'$d' && echo \$(git rev-parse HEAD 2>/dev/null) \$(git status --porcelain --ignored=no 2>/dev/null | shasum | cut -c1-12)")"
    [ "$l" = "$t" ] && res="✓" || res="✗  (src ${l:0:8}… vs dst ${t:0:8}…)"
    printf '  %-48s %s\n' "~/$d" "$res"
  done
done

say "Done. Remaining manual steps on the target:"
PROFILES="$(ls "$HOME/.claude-profiles" 2>/dev/null | xargs)"
cat <<EOF
  1. New terminal (picks up ~/.zshrc), then:  claude  → /login   (primary account)
  2. Per profile:  ccp <name> → /login   (profiles: ${PROFILES:-none}; claude-profile-ls to list)
  3. In Claude: /mcp → authenticate OAuth servers
  4. Install anything reported MISSING above.
  5. Check dependency rebuild: tail ~/migrate-rebuild.log
  6. Verify: claude mcp list ; cd into a copied repo and run: claude --resume
  ⚠ Copied .env files may point at PRODUCTION — never migrate or seed databases from them locally.
EOF
if [ -n "$ENV_WARNING" ]; then echo "  ⚠ $ENV_WARNING"; fi
