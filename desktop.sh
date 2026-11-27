#!/usr/bin/env bash
# desktop.sh: user-level desktop setup for Ubuntu GNOME (Wayland).
#
# Companion to baseline.sh. baseline.sh hardens the system; this sets up your
# own desktop: dark mode, auto-hiding dock, tiling + blur extensions, and kitty
# with a Tokyo Night theme. Optionally installs Sway as a second login session.
#
# Idempotent and non-interactive, like baseline.sh. sudo is only used for apt
# and update-alternatives.
#
# Usage:
#   ./desktop.sh              # apply
#   ./desktop.sh --dry-run    # print what would change, change nothing
#   ./desktop.sh --with-sway  # also install Sway (pick it from the login screen)

set -euo pipefail

DRY_RUN=0
WITH_SWAY=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --with-sway) WITH_SWAY=1 ;;
    -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

if [[ $EUID -eq 0 ]]; then
  echo "Run as your normal user: these settings are per-user." >&2
  exit 1
fi

LOG="$HOME/.local/state/workstation-baseline/desktop-$(date +%Y%m%d-%H%M%S).log"
mkdir -p "$(dirname "$LOG")"
exec > >(tee -a "$LOG") 2>&1

CHANGED=()
REMINDERS=()
NEEDS_RELOGIN=0

KITTY_THEME="Tokyo Night"
EXTENSIONS=(tilingshell@ferrarodomenico.com blur-my-shell@aunetx)
# Ubuntu's built-in tiler fights Tiling Shell over Super+arrow keys.
CONFLICTING_EXTENSIONS=(tiling-assistant@ubuntu.com)

c_hdr=$'\e[1;36m'; c_ok=$'\e[32m'; c_chg=$'\e[33m'; c_off=$'\e[0m'
section() { printf '\n%s== %s ==%s\n' "$c_hdr" "$*" "$c_off"; }
ok()      { printf '  %s✓%s %s\n' "$c_ok" "$c_off" "$*"; }
change()  { printf '  %s→%s %s\n' "$c_chg" "$c_off" "$*"; CHANGED+=("$*"); }
suggest() { printf '  ! %s\n' "$1"; REMINDERS+=("$1"); }

# Print and run a command, or just print it in dry-run mode.
run() {
  printf '    $ %s\n' "$*"
  [[ $DRY_RUN -eq 1 ]] || "$@"
}

have_deb() { dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'install ok installed'; }

# apt_install pkg... : install only what's missing.
apt_install() {
  local missing=() p
  for p in "$@"; do have_deb "$p" || missing+=("$p"); done
  if [[ ${#missing[@]} -eq 0 ]]; then
    ok "installed: $*"
  else
    change "installing ${missing[*]}"
    run sudo apt-get install -y "${missing[@]}"
  fi
}

# set_gsetting schema key value : value in gsettings syntax, e.g. "'prefer-dark'" or false.
set_gsetting() {
  local schema=$1 key=$2 value=$3 current
  if ! gsettings list-schemas | grep -qx "$schema"; then
    ok "$schema not present, skipping $key"
    return
  fi
  current=$(gsettings get "$schema" "$key")
  if [[ $current == "$value" ]]; then
    ok "$schema $key = $value"
  else
    change "$schema $key: $current → $value"
    run gsettings set "$schema" "$key" "$value"
  fi
}

# Add or remove a UUID in org.gnome.shell enabled-extensions. Editing the
# setting directly works for extensions GNOME hasn't loaded yet (a freshly
# installed one is only loaded after logging back in on Wayland).
# The list is kept in EXT_LIST so a dry run shows each edit building on the last.
EXT_LIST=$(gsettings get org.gnome.shell enabled-extensions 2>/dev/null || echo '@as []')
ext_list_edit() {
  local op=$1 uuid=$2 current=$EXT_LIST new
  new=$(python3 -I -c '
import ast, sys
op, uuid, raw = sys.argv[1], sys.argv[2], sys.argv[3]
raw = raw.removeprefix("@as ")
items = ast.literal_eval(raw)
if op == "add" and uuid not in items:
    items.append(uuid)
elif op == "remove":
    items = [i for i in items if i != uuid]
print(str(items))
' "$op" "$uuid" "$current")
  [[ $new == "$current" ]] && return 1
  EXT_LIST=$new
  run gsettings set org.gnome.shell enabled-extensions "$new"
}

ext_installed() { [[ -d "$HOME/.local/share/gnome-shell/extensions/$1" || -d "/usr/share/gnome-shell/extensions/$1" ]]; }
ext_enabled()   { grep -q "'$1'" <<<"$EXT_LIST"; }

# Download the build of an extension for this GNOME version from
# extensions.gnome.org and install it without the shell's confirmation dialog.
install_extension() {
  local uuid=$1 shell_ver info url tmp
  shell_ver=$(gnome-shell --version | grep -oE '[0-9]+' | head -1)
  if [[ $DRY_RUN -eq 1 ]]; then
    printf '    $ (download %s for GNOME %s from extensions.gnome.org)\n' "$uuid" "$shell_ver"
    printf '    $ gnome-extensions install --force <zip>\n'
    return
  fi
  info=$(curl -fsS "https://extensions.gnome.org/extension-info/?uuid=${uuid}&shell_version=${shell_ver}") || {
    suggest "Couldn't find $uuid for GNOME $shell_ver on extensions.gnome.org; install it with Extension Manager."
    return 1
  }
  url=$(python3 -I -c 'import json,sys; print(json.loads(sys.argv[1])["download_url"])' "$info")
  tmp=$(mktemp -d)
  curl -fsSL "https://extensions.gnome.org${url}" -o "$tmp/ext.zip"
  gnome-extensions install --force "$tmp/ext.zip"
  rm -rf "$tmp"
}

echo "desktop.sh: log $LOG"
[[ $DRY_RUN -eq 1 ]] && echo "DRY RUN: nothing will be changed."

ON_GNOME=0
[[ ${XDG_CURRENT_DESKTOP:-} == *GNOME* ]] && ON_GNOME=1
if [[ $ON_GNOME -eq 0 ]]; then
  echo "  Not in a GNOME session (XDG_CURRENT_DESKTOP=${XDG_CURRENT_DESKTOP:-unset}): GNOME sections will be skipped."
fi
if [[ ${XDG_SESSION_TYPE:-} != wayland ]]; then
  suggest "Session is ${XDG_SESSION_TYPE:-unknown}, not Wayland. Pick 'Ubuntu' (not 'Ubuntu on Xorg') at login for app isolation."
fi

# ---------------------------------------------------------------------------
section "1. Packages"
pkgs=(kitty gnome-shell-extension-manager curl)
[[ $WITH_SWAY -eq 1 ]] && pkgs+=(sway swaybg swayidle swaylock waybar wofi foot)
if [[ $DRY_RUN -eq 0 ]]; then
  for p in "${pkgs[@]}"; do have_deb "$p" || { sudo apt-get update -qq; break; }; done
fi
apt_install "${pkgs[@]}"

# ---------------------------------------------------------------------------
section "2. GNOME look and dock"
if [[ $ON_GNOME -eq 1 ]]; then
  set_gsetting org.gnome.desktop.interface color-scheme "'prefer-dark'"
  set_gsetting org.gnome.shell.extensions.dash-to-dock dock-fixed false
  set_gsetting org.gnome.shell.extensions.dash-to-dock intellihide true
fi

# ---------------------------------------------------------------------------
section "3. GNOME extensions: Tiling Shell, Blur my Shell"
if [[ $ON_GNOME -eq 1 ]]; then
  for uuid in "${EXTENSIONS[@]}"; do
    if ext_installed "$uuid"; then
      ok "$uuid installed"
    else
      change "installing $uuid"
      install_extension "$uuid" && NEEDS_RELOGIN=1
    fi
    if ext_enabled "$uuid"; then
      ok "$uuid enabled"
    else
      change "enabling $uuid"
      ext_list_edit add "$uuid" || true
      NEEDS_RELOGIN=1
    fi
  done
  for uuid in "${CONFLICTING_EXTENSIONS[@]}"; do
    if ext_enabled "$uuid"; then
      change "disabling $uuid (conflicts with Tiling Shell)"
      ext_list_edit remove "$uuid" || true
    else
      ok "$uuid not enabled"
    fi
  done
fi

# ---------------------------------------------------------------------------
section "4. kitty terminal"
theme_file="$HOME/.config/kitty/current-theme.conf"
if [[ -f $theme_file ]] && grep -q "name: $KITTY_THEME" "$theme_file"; then
  ok "kitty theme is $KITTY_THEME"
else
  change "kitty theme → $KITTY_THEME"
  run kitty +kitten themes --reload-in=all "$KITTY_THEME" \
    || suggest "kitty theme didn't apply; run 'kitty +kitten themes' to pick one."
fi

if [[ $(readlink -f /etc/alternatives/x-terminal-emulator 2>/dev/null) == */kitty ]]; then
  ok "kitty is the default terminal (x-terminal-emulator)"
elif [[ $DRY_RUN -eq 1 ]] || update-alternatives --list x-terminal-emulator 2>/dev/null | grep -q '/kitty$'; then
  change "default terminal (x-terminal-emulator) → kitty"
  run sudo update-alternatives --set x-terminal-emulator /usr/bin/kitty
else
  suggest "kitty isn't registered as an x-terminal-emulator alternative; set it in Settings → Apps."
fi

# ---------------------------------------------------------------------------
if [[ $WITH_SWAY -eq 1 ]]; then
  section "5. Sway"
  sway_cfg="$HOME/.config/sway/config"
  if [[ -f $sway_cfg ]]; then
    ok "$sway_cfg exists (left as is)"
  else
    change "creating $sway_cfg from the system default, launcher set to wofi"
    run mkdir -p "$(dirname "$sway_cfg")"
    run cp /etc/sway/config "$sway_cfg"
    # shellcheck disable=SC2016  # $menu is sway syntax, not a shell variable
    run sed -i 's/^set \$menu .*/set $menu wofi --show drun/' "$sway_cfg"
  fi
  REMINDERS+=("Sway: log out, click the gear on the login screen, choose Sway. Super+Enter terminal, Super+D launcher, Super+Shift+E exit.")
fi

# ---------------------------------------------------------------------------
section "Summary"
if [[ ${#CHANGED[@]} -eq 0 ]]; then
  echo "  Nothing changed. Desktop already set up."
else
  printf '  %s\n' "${CHANGED[@]}"
fi
[[ $NEEDS_RELOGIN -eq 1 ]] && REMINDERS+=("Log out and back in to load the new GNOME extensions (Wayland can't restart the shell in place).")
REMINDERS+=("Tune Tiling Shell and Blur my Shell in the Extension Manager app.")
section "Manual follow-ups"
printf '  • %s\n' "${REMINDERS[@]}"
echo
echo "Log saved to $LOG"
