# Migration: kioskctl account → kiosk account (v0.6.1+)

KioskCTL v0.6.1+ renames the dedicated system account from `kioskctl` to `kiosk` to reduce repetition with the `kioskctl` binary name. The binary, systemd unit names, config path, and runtime paths are unchanged.

## What changes

| Before | After |
|---|---|
| User | `kioskctl` | `kiosk` |
| Group | `kioskctl` | `kiosk` |
| Home directory | `/var/lib/kioskctl` | `/var/lib/kiosk` |

The following **do not change:**

- Binary name: `kioskctl`
- Systemd units: `kioskctl-agent.service`, `kioskctl-browser.service`
- Config path: `/etc/kioskctl/config.yaml`
- Data path: `/var/lib/kioskctl/`
- Doctor check ID: `kiosk-user`

## Automatic migration (re-run installer)

If the machine has a `kioskctl` account, the installer detects it and migrates in-place:

```bash
sudo ./install.sh
```

The installer will:

1. Stop `kioskctl-agent` and `kioskctl-browser` services.
2. Capture the UID/GID of the `kioskctl` account.
3. Rename the user (`usermod -l kiosk`) and home directory (`usermod -d /var/lib/kiosk -m`).
4. Rename the group (`groupmod -n kiosk`).
5. Fix ownership of `/var/lib/kiosk` (user home).
6. Fix group ownership of `/var/lib/kioskctl/*` (data).
7. Install new files and restart services.

The migration is idempotent: re-running on a machine with the `kiosk` account is a no-op.

## Manual migration

If you prefer to migrate manually (e.g. before upgrading the installer):

```bash
# Stop KioskCTL services
sudo systemctl stop kioskctl-agent.service kioskctl-browser.service

# Capture numeric IDs before renaming
OLD_UID=$(id -u kioskctl)
OLD_GID=$(getent group kioskctl | cut -d: -f3)

# Rename user and move home directory
sudo usermod -l kiosk -d /var/lib/kiosk -m kioskctl

# Rename group
sudo groupmod -n kiosk kioskctl

# Fix home directory ownership
sudo chown -R "${OLD_UID}:${OLD_GID}" /var/lib/kiosk

# Fix group ownership of data directories
sudo chgrp -R kiosk /var/lib/kioskctl

# Update systemd unit Group= / User= fields if not yet updated
sudo sed -i 's/^Group=kioskctl/Group=kiosk/' /etc/systemd/system/kioskctl-agent.service
sudo sed -i 's/^User=kioskctl/User=kiosk/' /etc/systemd/system/kioskctl-browser.service

# Reload systemd and restart
sudo systemctl daemon-reload
sudo systemctl start kioskctl-agent.service kioskctl-browser.service
```

## Conflicts

If **both** `kioskctl` and `kiosk` accounts exist, the installer refuses to proceed:

```
Error: both 'kiosk' and 'kioskctl' system accounts exist.
The installer cannot decide which account to use. Please remove
one of them manually before re-running the installer.
```

## Post-migration verification

```bash
id kiosk
systemctl status kioskctl-agent kioskctl-browser
sudo kioskctl doctor
```

The doctor `kiosk-user` check should pass with the message "dedicated user kiosk".
