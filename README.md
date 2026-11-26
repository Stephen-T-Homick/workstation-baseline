# workstation-baseline

An idempotent security and performance baseline for an Ubuntu 24.04 laptop, in one Bash script.

Each step checks the current state first and skips what's already done. Anything that removes software or changes network exposure asks before acting, and the default answer is no.

## What it does

1. **Power profile.** Moves off `power-saver` to `balanced`.
2. **Updates.** Installs pending apt and snap updates, then firmware updates through `fwupdmgr`.
3. **Ubuntu Pro.** Attaches it (free for personal use) and enables Livepatch.
4. **Automatic security updates.** Turns on `unattended-upgrades`.
5. **Firewall.** Sets `ufw` to deny incoming and allow outgoing. Optionally disables Avahi/mDNS.
6. **Memory.** Turns off the ClamAV daemon (`clamscan` still works on demand) and tunes zram swap and the sysctls that go with it.
7. **Boot and services.** Moves chkrootkit to a weekly run, disables `NetworkManager-wait-online`, makes Docker start on first use, and flags a duplicate apt+snap Docker install.
8. **Browsers and snaps.** Offers to remove extra browsers and unused snaps, and keeps two revisions per snap.
9. **Tooling.** Installs `lm-sensors`, `auditd` and `btop`.

Replaced config files are backed up under `/var/backups/workstation-baseline/<timestamp>/`. Each run is logged to `~/.local/state/workstation-baseline/`.

## Usage

Run it as your normal user. The script calls `sudo` itself.

```bash
./baseline.sh --dry-run   # show what would change, change nothing
./baseline.sh             # apply, prompting for the risky steps
./baseline.sh --yes       # accept the defaults (removals still default to no)
```

## Not automated

Disk encryption (LUKS), Secure Boot and the OS reinstall are listed at the end of each run as manual follow-ups.
