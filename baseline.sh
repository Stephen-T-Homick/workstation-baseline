#!/usr/bin/env bash
# workstation-baseline: security + performance baseline for an Ubuntu 24.04 laptop.
#
# Idempotent: every step checks current state first and skips what's already done.
# Interactive: anything that removes software or changes exposure asks y/N first.
#
# Usage:
#   ./baseline.sh            # run, prompting for the risky bits
#   ./baseline.sh --dry-run  # print what would change, change nothing
#   ./baseline.sh --yes      # accept defaults for prompts (removals still default to NO)
#
# Run as your normal user (not root). It calls sudo itself, because a few
# settings (power profile, GNOME) are per-user.

set -euo pipefail

DRY_RUN=0
ASSUME_YES=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --yes) ASSUME_YES=1 ;;
    -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

if [[ $EUID -eq 0 ]]; then
  echo "Run as your normal user; the script uses sudo where needed." >&2
  exit 1
fi

LOG="$HOME/.local/state/workstation-baseline/$(date +%Y%m%d-%H%M%S).log"
mkdir -p "$(dirname "$LOG")"
exec > >(tee -a "$LOG") 2>&1

BACKUP_DIR="/var/backups/workstation-baseline/$(date +%Y%m%d-%H%M%S)"
CHANGED=()
REMINDERS=()

c_hdr=$'\e[1;36m'; c_ok=$'\e[32m'; c_chg=$'\e[33m'; c_off=$'\e[0m'
section() { printf '\n%s== %s ==%s\n' "$c_hdr" "$*" "$c_off"; }
ok()      { printf '  %s✓%s %s\n' "$c_ok" "$c_off" "$*"; }
change()  { printf '  %s→%s %s\n' "$c_chg" "$c_off" "$*"; CHANGED+=("$*"); }

# Print and run a command, or just print it in dry-run mode.
run() {
  printf '    $ %s\n' "$*"
  [[ $DRY_RUN -eq 1 ]] || "$@"
}

# ask "question" default(y|n)
ask() {
  local q=$1 def=${2:-n} reply
  if [[ $ASSUME_YES -eq 1 ]]; then [[ $def == y ]]; return; fi
  read -r -p "  ? $q [$( [[ $def == y ]] && echo Y/n || echo y/N )] " reply
  reply=${reply:-$def}
  [[ $reply =~ ^[Yy] ]]
}

# Write content to a root-owned file, backing up the old one if it differs.
write_root_file() {
  local path=$1 content=$2
  if [[ -f $path ]] && [[ "$(sudo cat "$path")" == "$content" ]]; then
    ok "$path already configured"
    return
  fi
  if [[ -f $path ]]; then
    run sudo mkdir -p "$BACKUP_DIR"
    run sudo cp -a "$path" "$BACKUP_DIR/"
  fi
  change "writing $path"
  if [[ $DRY_RUN -eq 1 ]]; then
    sed 's/^/      | /' <<<"$content"
  else
    sudo mkdir -p "$(dirname "$path")"
    printf '%s\n' "$content" | sudo tee "$path" >/dev/null
  fi
}

have_snap() { snap list "$1" >/dev/null 2>&1; }
have_deb()  { dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'install ok installed'; }

echo "workstation-baseline — log: $LOG"
[[ $DRY_RUN -eq 1 ]] && echo "DRY RUN: nothing will be changed."
sudo -v

# ---------------------------------------------------------------------------
section "1. Power profile"
current=$(powerprofilesctl get 2>/dev/null || echo unknown)
if [[ $current == power-saver ]]; then
  change "power profile power-saver → balanced"
  run powerprofilesctl set balanced
else
  ok "power profile is $current"
fi
REMINDERS+=("Switch to 'performance' (powerprofilesctl set performance) for heavy VM/build sessions on AC.")

# ---------------------------------------------------------------------------
section "2. OS, snap, and firmware updates"
if ask "Install all pending apt + snap updates now?" y; then
  run sudo apt-get update
  run sudo apt-get -y full-upgrade
  run sudo apt-get -y autoremove --purge
  run sudo snap refresh
  change "system packages updated"
fi
if command -v fwupdmgr >/dev/null && ask "Check and apply Lenovo firmware updates (may need a reboot)?" y; then
  run sudo fwupdmgr refresh --force
  # get-updates exits 2 when there is nothing to do
  if [[ $DRY_RUN -eq 1 ]] || sudo fwupdmgr get-updates >/dev/null 2>&1; then
    run sudo fwupdmgr update
    change "firmware update run"
  else
    ok "no firmware updates"
  fi
fi

# ---------------------------------------------------------------------------
section "3. Ubuntu Pro (free for personal use, up to 5 machines)"
# Capture first: with pipefail, grep -q closing the pipe early can fail the test.
pro_status=$(pro status 2>/dev/null || true)
if grep -q "not attached" <<<"$pro_status"; then
  if ask "Attach Ubuntu Pro now? (opens a browser code flow, no token typed here)" y; then
    run sudo pro attach
    run sudo pro enable livepatch
    change "Ubuntu Pro attached, Livepatch enabled"
  else
    REMINDERS+=("Ubuntu Pro not attached: get a free token at ubuntu.com/pro, then 'sudo pro attach'.")
  fi
else
  ok "Ubuntu Pro attached"
fi

# ---------------------------------------------------------------------------
section "4. Automatic security updates"
auto_content='APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";'
write_root_file /etc/apt/apt.conf.d/20auto-upgrades "$auto_content"
if ! systemctl is-enabled --quiet unattended-upgrades 2>/dev/null; then
  change "enabling unattended-upgrades"
  run sudo systemctl enable --now unattended-upgrades
else
  ok "unattended-upgrades enabled"
fi

# ---------------------------------------------------------------------------
section "5. Firewall (ufw)"
ufw_status=$(sudo ufw status verbose 2>/dev/null || true)
if grep -q "Status: active" <<<"$ufw_status" && grep -q "deny (incoming)" <<<"$ufw_status"; then
  ok "ufw active, default deny incoming"
else
  change "ufw: default deny incoming / allow outgoing, enable"
  run sudo ufw default deny incoming
  run sudo ufw default allow outgoing
  run sudo ufw logging low
  run sudo ufw --force enable
fi
if systemctl is-active --quiet avahi-daemon; then
  if ask "Disable Avahi/mDNS? (breaks auto-discovery of printers/Chromecast)" n; then
    change "disabling avahi-daemon"
    run sudo systemctl disable --now avahi-daemon.socket avahi-daemon.service
  else
    ok "leaving avahi-daemon on"
  fi
fi

# ---------------------------------------------------------------------------
section "6. Memory: ClamAV daemon off, zram tuned"
for unit in clamav-daemon.socket clamav-daemon.service clamav-clamonacc.service; do
  if systemctl is-enabled --quiet "$unit" 2>/dev/null || systemctl is-active --quiet "$unit" 2>/dev/null; then
    change "disabling $unit (~1 GB resident; scan on demand with clamscan instead)"
    run sudo systemctl disable --now "$unit"
  fi
done
ok "ClamAV daemon off (clamscan still available)"

zram_content='[zram0]
zram-size = min(ram / 2, 8192)
compression-algorithm = zstd
swap-priority = 100'
before=$(sudo cat /etc/systemd/zram-generator.conf 2>/dev/null || true)
write_root_file /etc/systemd/zram-generator.conf "$zram_content"

# Recommended sysctls when swap is zram (fast, in-RAM): swap eagerly, no readahead.
sysctl_content='# workstation-baseline: tuned for zram swap
vm.swappiness = 180
vm.page-cluster = 0
vm.watermark_boost_factor = 0
vm.watermark_scale_factor = 125'
write_root_file /etc/sysctl.d/99-zram.conf "$sysctl_content"
run sudo sysctl -q --system

if [[ "$before" != "$zram_content" ]]; then
  run sudo systemctl daemon-reload
  # Swapping zram0 off can take a moment if it holds data; that's fine.
  run sudo systemctl restart systemd-zram-setup@zram0.service
fi

# ---------------------------------------------------------------------------
section "7. Boot and background services"
# chkrootkit: run weekly instead of 30 min after every boot.
chk_dropin='[Timer]
OnBootSec=
OnUnitActiveSec=
OnCalendar=
OnCalendar=weekly
RandomizedDelaySec=1h
Persistent=true'
if systemctl list-unit-files chkrootkit.timer >/dev/null 2>&1; then
  write_root_file /etc/systemd/system/chkrootkit.timer.d/weekly.conf "$chk_dropin"
  run sudo systemctl daemon-reload
fi

if systemctl is-enabled --quiet NetworkManager-wait-online.service 2>/dev/null; then
  change "disabling NetworkManager-wait-online (pointless on a laptop)"
  run sudo systemctl disable NetworkManager-wait-online.service
else
  ok "NetworkManager-wait-online disabled"
fi

# Docker: two installs (apt docker.io + snap docker) fight over the socket.
if have_snap docker && have_deb docker.io; then
  echo "  ! Docker is installed twice (apt docker.io AND snap docker)."
  echo "    Removing the snap DELETES containers/images stored under the snap."
  if ask "Remove the snap Docker and keep apt docker.io?" n; then
    change "removing snap docker"
    run sudo snap remove --purge docker
  else
    REMINDERS+=("Two Docker installs remain (apt + snap). Pick one: 'sudo snap remove --purge docker'.")
  fi
fi
if have_deb docker.io; then
  if systemctl is-enabled --quiet docker.service 2>/dev/null; then
    change "docker: start on first use (socket) instead of at boot"
    run sudo systemctl disable docker.service
    run sudo systemctl enable docker.socket
  else
    ok "docker socket-activated"
  fi
fi

# ---------------------------------------------------------------------------
section "8. Browsers (pick one main browser)"
browsers=()
have_deb google-chrome-stable && browsers+=("google-chrome (deb)")
have_snap chromium && browsers+=("chromium (snap)")
have_snap firefox && browsers+=("firefox (snap)")
echo "  Installed: ${browsers[*]:-none}"
if [[ ${#browsers[@]} -gt 1 ]]; then
  if have_snap chromium && ask "Remove Chromium snap?" n; then
    change "removing chromium snap"; run sudo snap remove --purge chromium
  fi
  if have_snap firefox && ask "Remove Firefox snap? (Ubuntu's default browser)" n; then
    change "removing firefox snap"; run sudo snap remove --purge firefox
  fi
  if have_deb google-chrome-stable && ask "Remove Google Chrome?" n; then
    change "removing google-chrome-stable"; run sudo apt-get -y purge google-chrome-stable
  fi
fi
REMINDERS+=("Chrome: Settings → Performance → Memory Saver ON.")

# ---------------------------------------------------------------------------
section "9. Snap cleanup"
for s in telegram-desktop spotify odrive-unofficial snap-store; do
  if have_snap "$s" && ask "Remove snap '$s'?" n; then
    change "removing snap $s"
    run sudo snap remove --purge "$s"
  fi
done
# Old disabled snap revisions eat disk; keep only 2 per snap.
current_retain=$(sudo snap get system refresh.retain 2>/dev/null || echo "")
if [[ $current_retain != 2 ]]; then
  change "snap refresh.retain=2"
  run sudo snap set system refresh.retain=2
fi

# ---------------------------------------------------------------------------
section "10. Tooling: sensors, auditd, btop"
pkgs=()
for p in lm-sensors auditd btop; do have_deb "$p" || pkgs+=("$p"); done
if [[ ${#pkgs[@]} -gt 0 ]]; then
  change "installing ${pkgs[*]}"
  run sudo apt-get install -y "${pkgs[@]}"
else
  ok "lm-sensors, auditd, btop installed"
fi
if have_deb auditd || [[ $DRY_RUN -eq 1 ]]; then
  if ! systemctl is-active --quiet auditd 2>/dev/null; then
    change "enabling auditd"
    run sudo systemctl enable --now auditd
  else
    ok "auditd running"
  fi
fi

# ---------------------------------------------------------------------------
section "Summary"
if [[ ${#CHANGED[@]} -eq 0 ]]; then
  echo "  Nothing changed. Already at baseline."
else
  printf '  %s\n' "${CHANGED[@]}"
fi
[[ -d $BACKUP_DIR ]] && echo "  Backups of replaced files: $BACKUP_DIR"

REMINDERS+=(
  "NOT automatable here, do on a planned evening: back up → clean install Ubuntu 26.04 LTS with disk encryption (LUKS) → enable Secure Boot in BIOS."
  "Hardware: clean the fan + repaste (2018 X1, ~\$10) if it throttles under VM load."
)
section "Manual follow-ups"
printf '  • %s\n' "${REMINDERS[@]}"

if [[ -f /var/run/reboot-required ]]; then
  echo
  echo "  Reboot required: $(tr '\n' ' ' < /var/run/reboot-required.pkgs 2>/dev/null)"
fi
echo
echo "Log saved to $LOG"
