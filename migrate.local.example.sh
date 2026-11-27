# Copy to migrate.local.sh (gitignored) and edit. Both migrate scripts read it.

# Repos to copy, relative to $HOME. --repos FILE overrides this list.
DEFAULT_REPOS=(
  Git/my-app
  Git/my-mcp-server
)

# Extra config paths to copy, relative to $HOME (.gitconfig, .config/git and .docker/mcp are always included).
EXTRA_CONFIGS=(.config/mytool)

# ~/.zshrc lines (grep -E) to carry over to the other Mac.
ZSHRC_PATTERN='claude-profiles|agy-profiles|CLAUDE_PROFILE_|AGY_PROFILE'

# Apps under /Applications to report as MISSING on the target (migrate-to.sh).
CHECK_APPS=(Docker)

# Extra warning printed at the end, e.g. which repo's .env points at production.
ENV_WARNING=""
