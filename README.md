# workstation-baseline

An idempotent security and performance baseline for an Ubuntu 24.04 laptop, in one Bash script.

Each step checks the current state first and skips what's already done. The script never prompts. It applies only safe, reversible changes. Anything that removes software, changes network exposure, or needs a browser or reboot is printed at the end as a manual follow-up with the exact command to run.

## What it does

1. **Power profile.** Moves off `power-saver` to `balanced`.
2. **Updates.** Installs pending apt and snap updates. Checks for firmware updates through `fwupdmgr` but doesn't install them.
3. **Ubuntu Pro.** Checks whether it's attached. If not, prints the commands to attach it and enable Livepatch.
4. **Automatic security updates.** Turns on `unattended-upgrades`.
5. **Firewall.** Sets `ufw` to deny incoming and allow outgoing. Flags Avahi/mDNS if it's running.
6. **Memory.** Turns off the ClamAV daemon (`clamscan` still works on demand) and tunes zram swap and the sysctls that go with it.
7. **Boot and services.** Moves chkrootkit to a weekly run, disables `NetworkManager-wait-online`, makes Docker start on first use, and flags a duplicate apt+snap Docker install.
8. **Browsers and snaps.** Flags extra browsers and optional snaps, and keeps two revisions per snap.
9. **Tooling.** Installs `lm-sensors`, `auditd` and `btop`.

Replaced config files are backed up under `/var/backups/workstation-baseline/<timestamp>/`. Each run is logged to `~/.local/state/workstation-baseline/`.

## Usage

Run it as your normal user. The script calls `sudo` itself.

```bash
./baseline.sh --dry-run     # show what would change, change nothing
./baseline.sh               # apply the baseline
./baseline.sh --no-updates  # skip apt/snap/firmware updates for a quick run
```

The script asks for your sudo password once at the start, even with `--dry-run`, because it reads root-owned config files to compare them.

## Not automated

Disk encryption (LUKS), Secure Boot and the OS reinstall are listed at the end of each run as manual follow-ups.
