#!/usr/bin/env bash
# migrate-from.sh <source-host> — PULL variant of migrate-to.sh: run it ON THE NEW MAC to
# copy the source Mac's repos + Claude Code setup over SSH (LAN `.local` or Tailscale name).
# Same exclusions and same-path layout as migrate-to.sh; idempotent (no --delete), so
# re-running only sends what changed.
#
# Two phases, because Claude must not be running while its own config is replaced:
#   migrate-from.sh <host>                 repos + MCP/git configs (safe from inside Claude)
#   migrate-from.sh <host> --claude        ~/.claude, ~/.claude-profiles, ~/.claude.json —
#                                          refuses while any claude process runs on THIS Mac
#                                          (run it from a plain Terminal after /exit)
# Options: --repos FILE  --with-ssh  --no-rebuild  --dry-run  --yes   (as in migrate-to.sh)
set -euo pipefail

# Your settings: migrate.local.sh next to this script (gitignored; see migrate.local.example.sh).
DEFAULT_REPOS=()                       # paths relative to $HOME
EXTRA_CONFIGS=()                       # extra paths relative to $HOME, e.g. .config/mytool
ZSHRC_PATTERN='claude-profiles|agy-profiles|CLAUDE_PROFILE_|AGY_PROFILE'  # ~/.zshrc lines to carry over
CHECK_APPS=()                          # apps to report as MISSING on the target, e.g. (Docker)
ENV_WARNING=""                         # extra warning printed at the end
LOCAL_CONF="$(cd "$(dirname "$0")" && pwd)/migrate.local.sh"
[ -f "$LOCAL_CONF" ] && . "$LOCAL_CONF"

HOST="" REPOS_FILE="" WITH_SSH="" REBUILD=1 YES="" DRY_ONLY="" CLAUDE_PHASE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --repos) REPOS_FILE="$2"; shift 2 ;;
    --with-ssh) WITH_SSH=1; shift ;;
    --no-rebuild) REBUILD=""; shift ;;
    --claude) CLAUDE_PHASE=1; shift ;;
    --yes) YES=1; shift ;;
    --dry-run) DRY_ONLY=1; shift ;;
    -h|--help) sed -n 2,13p "$0"; exit 0 ;;
    -*) echo "unknown option $1"; exit 1 ;;
    *) HOST="$1"; shift ;;
  esac
done
[ -n "$HOST" ] || { sed -n 2,13p "$0"; exit 1; }
SRC="$(whoami)@$HOST"
if [ -n "$REPOS_FILE" ]; then
  REPOS=(); while IFS= read -r l; do l="${l%%#*}"; l="$(echo "$l" | xargs)"; [ -n "$l" ] && REPOS+=("$l"); done < "$REPOS_FILE"
else
  REPOS=(${DEFAULT_REPOS[@]+"${DEFAULT_REPOS[@]}"})
fi
[ ${#REPOS[@]} -gt 0 ] || echo "note: no repos listed (set DEFAULT_REPOS in migrate.local.sh or pass --repos FILE); copying the Claude setup only"

say() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
rsh() { ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new "$SRC" "$@"; }
claude_running_here() { pgrep -xq claude || ps -axo comm= | grep -qiE '(^|/)claude$'; }

# ---------------------------------------------------------------- preflight
say "Preflight: pulling from $SRC"
rsh true 2>/dev/null || { echo "cannot ssh to $SRC non-interactively (Remote Login on the source + your key in its ~/.ssh/authorized_keys)"; exit 1; }
S_HOME="$(rsh 'echo $HOME')"
[ "$S_HOME" = "$HOME" ] || { echo "source \$HOME is $S_HOME, not $HOME — same-path copy needs the same username"; exit 1; }
if [ -n "$CLAUDE_PHASE" ] && claude_running_here; then
  echo "a claude process is running on THIS Mac — /exit it (and quit the Claude desktop app), then run this from a plain Terminal."
  exit 1
fi
command -v rsync >/dev/null || { echo "rsync missing"; exit 1; }
S_RSYNC="$(rsh '[ -x /opt/homebrew/bin/rsync ] && echo /opt/homebrew/bin/rsync || command -v rsync')"
RSYNC=(rsync -aH --partial --human-readable --rsync-path="$S_RSYNC")
rsync --version 2>/dev/null | grep -q 'version 3' && RSYNC+=(--info=progress2) || RSYNC+=(--progress)

runtime_excludes() {  # anchored at the copied dir's root; never unanchored `cache/` (plugins/cache)
  local p="$1" x
  for x in cache/ debug/ telemetry/ 'daemon*' ide/ jobs/ statsig/ shell-snapshots/ session-env/ backups/; do
    printf -- '--exclude=%s%s\n' "$p" "$x"
  done
  printf -- '--exclude=%s\n' '*.lock' .DS_Store
}
REPO_EXCLUDES=(--exclude=node_modules/ --exclude=.venv/ --exclude=.next/ --exclude=.DS_Store)
for p in '/' '/*/'; do
  REPO_EXCLUDES+=("--exclude=${p}vendor/" "--exclude=${p}storage/logs/" "--exclude=${p}storage/framework/cache/"
    "--exclude=${p}storage/framework/sessions/" "--exclude=${p}storage/framework/views/"
    "--exclude=${p}storage/app/media/" "--exclude=${p}storage/app/published/" "--exclude=${p}.claude/worktrees/")
done

# ---------------------------------------------------------------- jobs
JOBS=() LINKS=()
if [ -n "$CLAUDE_PHASE" ]; then
  JOBS+=("claude|.claude|CLAUDE" "profiles|.claude-profiles|PROFILES" "file|.claude.json|NONE")
else
  for r in "${REPOS[@]}"; do
    info="$(rsh "if [ -L ~/'$r' ]; then echo L \$(readlink ~/'$r') \$(cd ~/'$r' && pwd -P); elif [ -d ~/'$r' ]; then echo D; else echo M; fi")"
    case "$info" in
      M) echo "skip (missing on source): ~/$r" ;;
      D) JOBS+=("repo|$r|REPO") ;;
      L\ *) read -r _ tgt real <<<"$info"
            case "$real" in "$HOME"/*) LINKS+=("$r|$tgt"); JOBS+=("repo|${real#"$HOME"/}|REPO") ;;
              *) echo "skip (symlink outside \$HOME): ~/$r → $real" ;; esac ;;
    esac
  done
  JOBS+=("file|.gitconfig|NONE")
  for d in .config/git .docker/mcp ${EXTRA_CONFIGS[@]+"${EXTRA_CONFIGS[@]}"}; do JOBS+=("config|$d|NONE"); done
  [ -n "$WITH_SSH" ] && JOBS+=("ssh|.ssh|NONE")
fi

run_jobs() {
  local j label rel ex ex_args isdir src dst
  for j in "${JOBS[@]}"; do
    IFS='|' read -r label rel ex <<<"$j"
    ex_args=()
    case "$ex" in
      REPO) ex_args=("${REPO_EXCLUDES[@]}") ;;
      CLAUDE) while IFS= read -r x; do ex_args+=("$x"); done < <(runtime_excludes /) ;;
      PROFILES) while IFS= read -r x; do ex_args+=("$x"); done < <(runtime_excludes '/*/') ;;
    esac
    isdir="$(rsh "[ -d ~/'$rel' ] && echo d || { [ -e ~/'$rel' ] && echo f || echo -; }")"
    [ "$isdir" = - ] && { echo "  skip (missing on source): ~/$rel"; continue; }
    if [ "$isdir" = d ]; then src="$SRC:$HOME/$rel/"; dst="$HOME/$rel/"; else src="$SRC:$HOME/$rel"; dst="$HOME/$rel"; fi
    mkdir -p "$(dirname "$HOME/$rel")"
    if [ "$1" = dry ]; then
      printf '  %-8s %-50s ' "$label" "~/$rel"
      "${RSYNC[@]}" --dry-run --stats ${ex_args[@]+"${ex_args[@]}"} "$src" "$dst" 2>&1 \
        | awk -F': ' '/Total transferred file size/ {print "to fetch: " $2}'
    else
      say "$label ~/$rel"
      "${RSYNC[@]}" ${ex_args[@]+"${ex_args[@]}"} "$src" "$dst"
    fi
  done
}

say "Dry run (what would be fetched)"
run_jobs dry
[ -n "$DRY_ONLY" ] && exit 0
if [ -z "$YES" ]; then read -r -p $'\nProceed? [y/N] ' a; [ "$a" = y ] || [ "$a" = Y ] || exit 1; fi
run_jobs real

for l in ${LINKS[@]+"${LINKS[@]}"}; do
  IFS='|' read -r rel tgt <<<"$l"
  { [ -e "$HOME/$rel" ] || [ -L "$HOME/$rel" ]; } || { ln -s "$tgt" "$HOME/$rel" && echo "  symlink ~/$rel → $tgt"; }
done

if [ -z "$CLAUDE_PHASE" ]; then
  say "Shell config (~/.zshrc)"
  if grep -q "claude-profiles.zsh" ~/.zshrc 2>/dev/null; then
    echo "  ~/.zshrc already sources claude-profiles.zsh"
  else
    SNIPPET="$(rsh "grep -E '$ZSHRC_PATTERN' ~/.zshrc" || true)"
    [ -n "$SNIPPET" ] && printf '\n# --- added by claude-profiles/migrate-from.sh %s ---\n%s\n' "$(date +%F)" "$SNIPPET" >> ~/.zshrc \
      && echo "  appended:" && echo "$SNIPPET" | sed 's/^/    /'
  fi

  if [ -n "$REBUILD" ]; then
    say "Rebuilding dependencies in background → ~/migrate-rebuild.log"
    # Never runs artisan / DB commands — some .env files point at production.
    ( source ~/.zshrc >/dev/null 2>&1 || true
      for r in "${REPOS[@]}"; do
        top="$HOME/$r"; [ -d "$top" ] || continue
        find "$top" -maxdepth 3 \( -name composer.lock -o -name package-lock.json -o -name pyproject.toml \) \
          -not -path '*/node_modules/*' -not -path '*/vendor/*' -not -path '*/.claude/*' -exec dirname {} \; | sort -u |
        while IFS= read -r d; do
          echo "--- $d"
          ( cd "$d"
            [ -f composer.lock ] && composer install --no-interaction --no-scripts -q
            [ -f package-lock.json ] && npm ci --no-audit --no-fund --loglevel=error
            if [ -f pyproject.toml ] && [ ! -f package.json ]; then
              command -v uv >/dev/null || { echo "uv missing: brew install uv"; exit 1; }
              uv venv -q && uv pip install -q -e .
            fi
          ) || echo "!!! failed in $d"
        done
      done ) > ~/migrate-rebuild.log 2>&1 &
  fi
fi

say "Repo check (HEAD + working-tree status, source vs here)"
if [ -z "$CLAUDE_PHASE" ]; then
  for j in "${JOBS[@]}"; do
    IFS='|' read -r label rel _ <<<"$j"; [ "$label" = repo ] || continue
    for g in $(cd "$HOME" && find "$rel" -maxdepth 3 -name .git -not -path '*/node_modules/*' -not -path '*/.claude/*' 2>/dev/null); do
      d="${g%/.git}"
      l="$(git -C "$HOME/$d" rev-parse HEAD 2>/dev/null) $(git -C "$HOME/$d" status --porcelain 2>/dev/null | shasum | cut -c1-12)"
      s="$(rsh "cd ~/'$d' && echo \$(git rev-parse HEAD 2>/dev/null) \$(git status --porcelain 2>/dev/null | shasum | cut -c1-12)")"
      [ "$l" = "$s" ] && res="✓" || res="✗"
      printf '  %-48s %s\n' "~/$d" "$res"
    done
  done
  cat <<EOF

Next: /exit Claude here (and quit the desktop app), then from a plain Terminal:
  $0 $HOST --claude
EOF
else
  cat <<EOF
Done. New terminal, then: claude → /login ; ccp <name> → /login for each profile ($(ls "$HOME/.claude-profiles" 2>/dev/null | xargs)) ; /mcp to re-auth OAuth servers.
⚠ Copied .env files may point at PRODUCTION — never migrate or seed databases from them locally.
EOF
  if [ -n "$ENV_WARNING" ]; then echo "⚠ $ENV_WARNING"; fi
fi
