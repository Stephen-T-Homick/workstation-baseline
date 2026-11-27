#!/usr/bin/env bash
# workstation-baseline: security + performance baseline for an Ubuntu 24.04 laptop.
#
# Idempotent: every step checks current state first and skips what's already done.
# Non-interactive: it applies only safe, reversible changes. Anything that removes
# software, changes exposure, or needs a browser/reboot is printed as a manual
# follow-up with the exact command, never done automatically.
#
# Usage:
#   ./baseline.sh               # apply the baseline
#   ./baseline.sh --dry-run     # print what would change, change nothing
#   ./baseline.sh --no-updates  # skip apt/snap/firmware updates (fast run)
#
# Run as your normal user (not root). It calls sudo itself, because a few
# settings (power profile, GNOME) are per-user.

set -euo pipefail

DRY_RUN=0
DO_UPDATES=1
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --no-updates) DO_UPDATES=0 ;;
    -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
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

# Record something the user should decide on, with the command to do it.
suggest() {
  printf '  ! %s\n' "$1"
  REMINDERS+=("$1")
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
if [[ $DO_UPDATES -eq 0 ]]; then
  ok "skipped (--no-updates)"
else
  run sudo apt-get update
  run sudo DEBIAN_FRONTEND=noninteractive apt-get -y full-upgrade
  run sudo DEBIAN_FRONTEND=noninteractive apt-get -y autoremove --purge
  run sudo snap refresh
  change "system packages updated"

  # Firmware is only checked, not flashed: flashing can need a reboot and
  # should be done on AC power at a time you choose.
  if command -v fwupdmgr >/dev/null; then
    run sudo fwupdmgr refresh --force || true
    # get-updates exits 2 when there is nothing to do
    if [[ $DRY_RUN -eq 0 ]] && sudo fwupdmgr get-updates >/dev/null 2>&1; then
      suggest "Firmware updates available: on AC power, run 'sudo fwupdmgr update' (may reboot)."
    else
      ok "no firmware updates pending"
    fi
  fi
fi

# ---------------------------------------------------------------------------
section "3. Ubuntu Pro (free for personal use, up to 5 machines)"
# Capture first: with pipefail, grep -q closing the pipe early can fail the test.
pro_status=$(pro status 2>/dev/null || true)
if grep -q "not attached" <<<"$pro_status"; then
  suggest "Ubuntu Pro not attached: run 'sudo pro attach' (browser code flow), then 'sudo pro enable livepatch'."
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
  suggest "Avahi/mDNS is on. If you don't need printer/Chromecast discovery: 'sudo systemctl disable --now avahi-daemon.socket avahi-daemon.service'."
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
  suggest "Docker is installed twice (apt + snap). To keep apt: 'sudo snap remove --purge docker' (DELETES the snap's containers/images)."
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
  suggest "${#browsers[@]} browsers installed. Remove the ones you don't use: 'sudo snap remove --purge chromium|firefox' or 'sudo apt-get purge google-chrome-stable'."
fi
REMINDERS+=("Chrome: Settings → Performance → Memory Saver ON.")

# ---------------------------------------------------------------------------
section "9. Snap cleanup"
unused=()
for s in telegram-desktop spotify odrive-unofficial snap-store; do
  have_snap "$s" && unused+=("$s")
done
if [[ ${#unused[@]} -gt 0 ]]; then
  suggest "Optional snaps installed (${unused[*]}). Remove any you don't use: 'sudo snap remove --purge <name>'."
fi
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
