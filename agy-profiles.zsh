# agy-profiles.zsh — run several Antigravity CLI (agy) accounts from zsh, like claude-profiles does for Claude.
#
# agy keeps its login and history in ~/.gemini and has no config-dir setting, so each profile is a
# small stand-in HOME: every item of your real HOME is symlinked in (git config, SSH, shell rc, ~/Git…)
# except .gemini, which is the profile's own. Inside it, the shared setup (agy settings, skills, agents,
# plugins, MCP servers, GEMINI.md) is symlinked back to ~/.gemini; the login, conversations and
# history stay per profile.
#
# Install: source this from ~/.zshrc:
#     source "/path/to/agy-profiles.zsh"
#
# Commands:
#     agy-profile-add <name>     scaffold a profile (then sign in once: agy-profile <name>)
#     agy-profile <name> [args]  run agy as that account   (alias: agp)
#     agy-profile-ls             list profiles and whether each has signed in
#     agy-profile-rm <name>      delete a profile (its login and history)
#
# Config (optional, set before sourcing):
#     AGY_PROFILES_DIR   where profiles live    (default ~/.agy-profiles)
#     AGY_PRIMARY_DIR    your main agy config   (default ~/.gemini)

export AGY_PROFILES_DIR="${AGY_PROFILES_DIR:-$HOME/.agy-profiles}"
export AGY_PRIMARY_DIR="${AGY_PRIMARY_DIR:-$HOME/.gemini}"

# Paths under ~/.gemini shared into every profile (setup only, no credentials or history).
_AGY_SHARED=(GEMINI.md antigravity-cli/settings.json config/config.json config/mcp_config.json
             config/skills config/agents config/sidecars skills)

# Symlink every top-level item of the real HOME into the profile's HOME, except .gemini.
# Re-run on each launch so items added to HOME later show up; existing entries are left alone.
_agy_profile_link_home() {
  local home="$1" real="${_AGY_REAL_HOME:-$HOME}" item name
  for item in "$real"/*(DN); do
    name="${item:t}"
    [[ "$name" == .gemini ]] && continue
    [[ "$item" == "$AGY_PROFILES_DIR" ]] && continue
    { [ -e "$home/$name" ] || [ -L "$home/$name" ]; } && continue
    ln -s "$item" "$home/$name"
  done
}

_agy_profile_link_shared() {
  local gem="$1" item src dst
  for item in "${_AGY_SHARED[@]}"; do
    src="$AGY_PRIMARY_DIR/$item"; dst="$gem/$item"
    { [ -e "$src" ] || [ -L "$src" ]; } || continue
    [ -L "$dst" ] && continue
    mkdir -p "${dst:h}"
    [ -e "$dst" ] && mv "$dst" "$dst.preshare.bak"
    ln -s "$src" "$dst"
  done
}

agy-profile-add() {
  local name="$1"
  if [[ -z "$name" || "$name" == */* || "$name" == .* ]]; then
    echo "usage: agy-profile-add <name>"; return 1
  fi
  local home="$AGY_PROFILES_DIR/$name"
  if [ -d "$home" ]; then echo "profile '$name' already exists: $home"; return 1; fi
  mkdir -p "$home/.gemini" || return 1
  _agy_profile_link_home "$home"
  _agy_profile_link_shared "$home/.gemini"
  echo "created $home"
  echo "sign in once:  agy-profile $name   (agy opens the Google sign-in for this profile)"
}

agy-profile() {
  local name="$1"
  if [ -z "$name" ]; then
    echo "usage: agy-profile <name> [agy-args...]"
    agy-profile-ls
    return 1
  fi
  shift
  local home="$AGY_PROFILES_DIR/$name"
  if [ ! -d "$home/.gemini" ]; then
    echo "no profile '$name'. create it:  agy-profile-add $name"
    return 1
  fi
  _agy_profile_link_home "$home"
  _agy_profile_link_shared "$home/.gemini"
  printf '\033]0;agy:%s\007' "$name"
  HOME="$home" AGY_PROFILE="$name" command agy "$@"
  local rc=$?
  printf '\033]0;%s\007' "${SHELL:t}"
  return $rc
}
alias agp=agy-profile

agy-profile-ls() {
  local home name state
  echo "primary   $AGY_PRIMARY_DIR"
  for home in "$AGY_PROFILES_DIR"/*(/N); do
    name="${home:t}"
    # A signed-in profile has agy's own state next to the shared links.
    if [ -n "$(print -l "$home"/.gemini/antigravity-cli/*(N) | grep -v '/settings.json$')" ]; then
      state="used"
    else
      state="not signed in yet"
    fi
    printf '%-9s %s  (%s)\n' "$name" "$home" "$state"
  done
}

agy-profile-rm() {
  local name="$1" home="$AGY_PROFILES_DIR/$1"
  if [[ -z "$name" || "$name" == */* || "$name" == .* || ! -d "$home/.gemini" ]]; then
    echo "usage: agy-profile-rm <name>   (no such profile: '$name')"; return 1
  fi
  printf "delete profile '%s' (its agy login and history)? [y/N] " "$name"
  local answer; read -r answer
  [[ "$answer" == [yY]* ]] || { echo "kept"; return 1; }
  # Remove the links first so nothing is followed into the real HOME, then the profile's own files.
  find "$home" -maxdepth 1 -type l -delete
  rm -rf "$home"
  echo "deleted $home"
}
