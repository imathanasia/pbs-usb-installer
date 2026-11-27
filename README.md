<div align="center">

![PBS Logo](screenshots/pbs-logo.png)

# PBS USB Auto-Mount Installer

**Automatically detect USB disk reconnects and launch your Proxmox Backup Server container.**

[![License: MIT](https://img.shields.io/badge/License-MIT-orange.svg)](LICENSE)
[![Proxmox VE](https://img.shields.io/badge/Proxmox-VE%207%2F8-E57000)](https://www.proxmox.com)
[![PBS](https://img.shields.io/badge/Proxmox-Backup%20Server-FF6D00)](https://www.proxmox.com/en/proxmox-backup-server)

</div>

---

## The Problem

You have a Proxmox Backup Server (PBS) running in an LXC container on your Proxmox VE host. Your backup datastore lives on an external USB disk. When the disk gets disconnected (power loss, cable bump, maintenance) and reconnected:

- The mount point may be **stale** — still pointing to the old device
- PBS container may **fail to start** because `/mnt/pbs-datastore` is missing or wrong
- Backups silently **write to your root filesystem** instead of the USB disk
- You have to **manually** unmount, remount, and restart the container every time

**This installer fixes that permanently.** It creates a self-healing system that detects USB disk reconnects, remounts the datastore by UUID, and restarts the PBS container automatically.

---

## How It Works

```
┌─────────────────────────────────────────────────────────────────┐
│                    USB Disk Plugged In                          │
│                           │                                     │
│                           ▼                                     │
│              ┌─────────────────────────┐                         │
│              │  Udev Rule Fires        │  (immediate)            │
│              │  (ACTION=="add")        │                         │
│              └────────────┬────────────┘                         │
│                           │                                     │
│                           ▼                                     │
│              ┌─────────────────────────┐                         │
│              │  Systemd Service        │  (oneshot)              │
│              │  usbdisk-pbs-ensure     │                         │
│              └────────────┬────────────┘                         │
│                           │                                     │
│              ┌────────────┴────────────┐                         │
│              │                          │                         │
│              ▼                          ▼                         │
│    ┌─────────────────┐      ┌─────────────────┐                 │
│    │ Disk present?   │      │ Disk absent?    │                 │
│    │ (check UUID)    │      │ (wait & exit)   │                 │
│    └────────┬────────┘      └─────────────────┘                 │
│             │                                                     │
│             ▼                                                     │
│    ┌─────────────────┐                                           │
│    │ Mount correct?  │                                           │
│    │ (compare UUID)  │                                           │
│    └────┬───────┬────┘                                           │
│         │       │                                                │
│    Yes  │       │  No                                           │
│         ▼       ▼                                                │
│    ┌────────┐ ┌──────────────────────┐                           │
│    │ Log OK │ │ Lazy unmount         │                           │
│    │ (skip) │ │ Wait for disappear   │                           │
│    └────────┘ │ Remount by UUID      │                           │
│                │ Start PBS container  │                           │
│                │ (if policy allows)   │                           │
│                └──────────────────────┘                           │
│                                                                   │
│  Timer (every 2 min) ──► Safety net for missed udev events       │
│  flock guard ──► Prevents concurrent execution                    │
└─────────────────────────────────────────────────────────────────┘
```

---

## Scenarios / Use Cases

### Scenario 1: Home lab with USB backup drive
You have a Proxmox host with a PBS container. Your backup datastore is on a USB drive that you occasionally disconnect for offsite rotation. When you plug it back in, everything should just work — no manual intervention.

**Solution:** Install this tool. Plug in the drive. PBS container starts automatically. Backups resume.

### Scenario 2: Power loss recovery
After a power outage, the USB drive may not mount correctly (stale mount point). When power returns, the drive reconnects but the mount is wrong.

**Solution:** The script detects the stale mount, lazy-unmounts it, remounts by UUID, and restarts PBS. The timer (every 2 min) catches it even if udev misses the event.

### Scenario 3: USB cable accidentally unplugged
Someone bumps the USB cable. The drive disconnects. When reconnected, the old mount point is stale.

**Solution:** Udev fires immediately on reconnect. Script remounts and restarts PBS. No data loss — PBS was already offline.

### Scenario 4: Multiple PBS instances
You have PBS on multiple Proxmox hosts, each with its own USB drive.

**Solution:** Run the installer on each host. Each gets its own UUID, container ID, and mount point. Configs are independent.

### Scenario 5: Rotating backup drives (offsite)
You have two USB drives with the same filesystem label but different UUIDs. You swap them weekly.

**Solution:** The script is UUID-specific. For rotation, you'd install two configs or use a label-based approach. (Future enhancement: support multiple UUIDs.)

---

## Installation Guide

### Prerequisites

- Proxmox VE 7.x or 8.x host
- Root access (`sudo`)
- PBS running in an LXC container on the same host
- USB disk formatted with a filesystem (ext4, xfs, etc.) with a UUID
- `pct`, `lsblk`, `findmnt`, `mount`, `umount` (all standard on PVE)

### Quick Install

```bash
# 1. Download the installer
curl -sSL https://raw.githubusercontent.com/imathanasia/pbs-usb-installer/main/pbs-usb-installer.sh -o pbs-usb-installer.sh

# 2. Make it executable
chmod +x pbs-usb-installer.sh

# 3. Preview what it will do (no changes)
sudo bash pbs-usb-installer.sh --dry-run

# 4. Run the installer
sudo bash pbs-usb-installer.sh

# 5. Follow the interactive prompts
```

### What the installer asks you

1. **USB disk UUID** — Shows all detected USB disks with UUIDs. You pick one. If your disk isn't connected, you can type the UUID manually.
2. **PBS container ID** — Auto-detects PBS containers by probing for `proxmox-backup-proxy`. You confirm or enter manually.
3. **Mount point** — Default: `/mnt/pbs-datastore`. Validates it's safe.
4. **Restart policy** — Choose: `if-was-running` (recommended), `always`, or `never`.
5. **fstab entry** — Optionally add a `nofail` fstab entry (prevents boot hanging).

### Step-by-step with screenshots

#### Step 1: Detection

```
═══════════════════════════════════════════════════════════════
  PBS USB Auto-Mount Installer v1.0.0
  Detecting configuration (no changes will be made yet)
═══════════════════════════════════════════════════════════════

ℹ  Step 1: Detect USB disks
ℹ  Scanning for USB block devices with filesystem UUIDs...

DEVICE               TYPE         FS           SIZE       UUID
/dev/sdb1            part         ext4         3.6T       a1b2c3d4-e5f6-7890-abcd-ef1234567890

✓  Selected disk: /dev/sdb1 (UUID: a1b2c3d4-..., FS: ext4)

ℹ  Step 2: Detect PBS container
  PBS candidate: CT<N> (pbs) — status: running
✓  Verified: proxmox-backup-proxy found in CT<N>

ℹ  Step 3: Mount point
✓  Mount point: /mnt/pbs-datastore

ℹ  Step 4: Container restart policy
✓  Policy: if-was-running

═══════════════════════════════════════════════════════════════
  Configuration Summary
═══════════════════════════════════════════════════════════════
  Disk UUID: a1b2c3d4-e5f6-7890-abcd-ef1234567890
  PBS container: CT<N>  |  Policy: if-was-running
═══════════════════════════════════════════════════════════════
  Proceed with installation? (y/N): [DRY-RUN — no changes made]
```

The installer scans for USB disks, detects PBS containers, and shows you everything before making any changes.

#### Step 2: Confirmation

After detection, you see a summary:

```
═══════════════════════════════════════════════════════════════
  Configuration Summary
═══════════════════════════════════════════════════════════════
  Disk UUID:     a1b2c3d4-e5f6-7890-abcd-ef1234567890
  Disk device:   /dev/sdb1
  Filesystem:    ext4
  Mount point:   /mnt/pbs-datastore
  PBS container: CT&lt;N&gt; (pbs) — status: running
  Restart policy: if-was-running
═══════════════════════════════════════════════════════════════
  Proceed with installation? (y/N):
```

#### Step 3: Installation

The installer creates 5 files with correct permissions:

| File | Purpose | Mode |
|------|---------|------|
| `/etc/usbdisk-pbs/config` | Configuration | 640 |
| `/usr/local/sbin/usbdisk-pbs-ensure` | Monitor script | 750 |
| `/etc/systemd/system/usbdisk-pbs-ensure.service` | Systemd service | 644 |
| `/etc/systemd/system/usbdisk-pbs-ensure.timer` | Systemd timer | 644 |
| `/etc/udev/rules.d/99-usbdisk-pbs.rules` | Udev rule | 644 |

#### Step 4: Verification

```
  Timer status:
  ● usbdisk-pbs-ensure.timer - Check PBS USB datastore mount every 2 minutes
     Active: active (waiting)

  Running initial check...
  OK: /mnt/pbs-datastore mounted from /dev/disk/by-uuid/a1b2c3d4-...

  Check logs: journalctl -t usbdisk-pbs -n 20 --no-pager
```

---

## After Installation

### Check status
```bash
sudo systemctl status usbdisk-pbs-ensure.timer
sudo journalctl -t usbdisk-pbs -n 20 --no-pager
```

### Test manually
```bash
sudo /usr/local/sbin/usbdisk-pbs-ensure
```

### Uninstall
```bash
sudo bash pbs-usb-installer.sh --uninstall
# Note: fstab entry must be removed manually if added
```

---

## Safety Guarantees

1. **Never formats, partitions, or deletes data** — only reads disk state and remounts
2. **All values confirmed** — every auto-detected value is shown before writing
3. **UUID duplicate check** — refuses if UUID resolves to multiple devices
4. **Mount point validation** — refuses `/`, `/proc`, `/sys`, `/dev`, symlinks
5. **No dangerous commands** — never runs `wipefs`, `mkfs`, `parted`, or `fsck -y`
6. **flock guard** — prevents concurrent execution from udev + timer
7. **Lazy unmount + wait** — prevents stale mount problem
8. **ConditionPathExists** — clean skip when disk absent (no failure, no log spam)
9. **Config as data file** — script reads config, doesn't interpolate shell variables
10. **`--dry-run` mode** — preview everything without changes

---

## Troubleshooting

| Problem | Solution |
|---------|----------|
| "Required command not found: pct" | Run on a Proxmox VE host, not inside a container |
| "Invalid or duplicate UUID" | Check `lsblk -o UUID` or `ls /dev/disk/by-uuid/` |
| "Mount point exists and is non-empty" | Use a different path or confirm to use existing |
| Timer not triggering | Check `systemctl status usbdisk-pbs-ensure.timer` |
| Udev not firing | Run `udevadm control --reload-rules` and replug USB |
| PBS container not starting | Check `pct status <CT_ID>` and container logs |
| Mount stale after reconnect | Run `sudo /usr/local/sbin/usbdisk-pbs-ensure` manually |

---

## Architecture

### Files created

| File | Purpose | Mode |
|------|---------|------|
| `/etc/usbdisk-pbs/config` | Configuration (UUID, CT ID, mount point, policy) | 640 |
| `/usr/local/sbin/usbdisk-pbs-ensure` | Monitor script | 750 |
| `/etc/systemd/system/usbdisk-pbs-ensure.service` | Systemd oneshot service | 644 |
| `/etc/systemd/system/usbdisk-pbs-ensure.timer` | Systemd timer (every 2 min) | 644 |
| `/etc/udev/rules.d/99-usbdisk-pbs.rules` | Udev rule (immediate on USB plug) | 644 |

### Container restart policies

| Policy | Behavior |
|--------|----------|
| `if-was-running` (default) | Restart CT only if it was running before unmount |
| `always` | Always start CT after remount |
| `never` | Never auto-start CT (manual start required) |

### Design principles

1. **Detect, never infer silently** — every auto-detected value is shown and confirmed
2. **Two-pass structure** — gather everything with zero side effects, then write after final confirmation
3. **flock guard** — prevents concurrent execution from udev + timer
4. **Lazy unmount + wait** — prevents stale mount problem
5. **ConditionPathExists** — clean skip when disk absent (no failure, no log spam)
6. **No dangerous commands** — never runs `wipefs`, `mkfs`, `parted`, or `fsck -y`
7. **Config as data file** — script reads config, doesn't interpolate shell variables

---

## Credits

Based on the PBS-ensure script developed for Proxmox VE 8.4 with PBS in an LXC container.
Consultant advice verified and incorporated per consulting protocol.

## License

MIT License — see [LICENSE](LICENSE) for details.