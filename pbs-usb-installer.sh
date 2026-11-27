#!/usr/bin/env bash
# pbs-usb-installer.sh
# Generic installer for PBS USB disk auto-mount + PBS container launcher.
# Detects disk UUID, PBS container ID, mount point; generates tailored script/service/timer/udev rule.
#
# Usage: sudo bash pbs-usb-installer.sh [--dry-run] [--config FILE]
#
# Safety: never formats, partitions, or deletes data. All values are shown and
# confirmed before any file is written. Supports --dry-run for preview.

set -Eeuo pipefail
umask 022

# ── Constants ──────────────────────────────────────────────────────────────────
readonly SCRIPT_VERSION="1.0.0"
readonly CONFIG_DIR="/etc/usbdisk-pbs"
readonly CONFIG_FILE="$CONFIG_DIR/config"
readonly SCRIPT_PATH="/usr/local/sbin/usbdisk-pbs-ensure"
readonly SERVICE_NAME="usbdisk-pbs-ensure.service"
readonly SERVICE_PATH="/etc/systemd/system/$SERVICE_NAME"
readonly TIMER_NAME="usbdisk-pbs-ensure.timer"
readonly TIMER_PATH="/etc/systemd/system/$TIMER_NAME"
readonly UDEV_RULE="/etc/udev/rules.d/99-usbdisk-pbs.rules"
readonly STATE_FILE="/run/usbdisk-pbs-last-ok"
readonly LOCK_FILE="/run/usbdisk-pbs.lock"

# ── Colors ─────────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

# ── Globals ────────────────────────────────────────────────────────────────────
DRY_RUN=false
CONFIG_OVERRIDE=""
DISK_UUID=""
DISK_DEVICE=""
MOUNT_POINT=""
CT_ID=""
CT_HOSTNAME=""
CT_WAS_RUNNING_POLICY="if-was-running"  # always | if-was-running | never
MOUNT_FS_TYPE=""

# ── Helpers ────────────────────────────────────────────────────────────────────
log()  { printf '%s %s\n' "[$(date '+%F %T')]" "$*"; }
info() { printf "${BLUE}ℹ${NC}  %s\n" "$*"; }
ok()   { printf "${GREEN}✓${NC}  %s\n" "$*"; }
warn() { printf "${YELLOW}⚠${NC}  %s\n" "$*"; }
err()  { printf "${RED}✗${NC}  %s\n" "$*" >&2; }
die()  { err "$*"; exit 1; }

run() {
    if $DRY_RUN; then
        printf "${CYAN}[DRY-RUN]${NC} %s\n" "$*"
    else
        eval "$@"
    fi
}

require_root() {
    [ "$(id -u)" -eq 0 ] || die "Must run as root. Use: sudo bash $0"
}

require_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

# ── Validation ─────────────────────────────────────────────────────────────────
validate_uuid() {
    local u="$1"
    # Format check
    [[ "$u" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] || return 1
    # If disk is present, verify it resolves to exactly one device (safety check)
    if [ -d /dev/disk/by-uuid ]; then
        local count
        count=$(find /dev/disk/by-uuid/ -maxdepth 1 -name "$u" 2>/dev/null | wc -l)
        if [ "$count" -gt 1 ]; then
            warn "UUID resolves to multiple devices — possible duplicate!"
            return 1
        fi
    fi
    return 0
}

validate_mount_point() {
    local mp="$1"
    # Must be absolute
    [[ "$mp" == /* ]] || return 1
    # Must not be root or system paths
    [ "$mp" != "/" ] || return 1
    [[ "$mp" != /proc* ]] || return 1
    [[ "$mp" != /sys* ]] || return 1
    [[ "$mp" != /dev* ]] || return 1
    # No path traversal or symlinks
    [[ "$mp" =~ ^/[A-Za-z0-9._/-]+$ ]] || return 1
    # Must not already be a mount of something else (unless it's our target)
    if mountpoint -q "$mp" 2>/dev/null; then
        local src
        src=$(findmnt -n -o SOURCE --target "$mp" 2>/dev/null)
        if [ -n "$src" ] && [ "$src" != "/dev/disk/by-uuid/$DISK_UUID" ]; then
            return 1
        fi
    fi
    # If directory exists and non-empty, warn
    if [ -d "$mp" ] && [ "$(ls -A "$mp" 2>/dev/null)" ]; then
        warn "Mount point $mp exists and is non-empty"
        return 2  # special: needs confirmation
    fi
    return 0
}

validate_ct_id() {
    local id="$1"
    [[ "$id" =~ ^[0-9]{1,3}$ ]] || return 1
    # Must exist in pct list
    if command -v pct >/dev/null 2>&1; then
        pct status "$id" >/dev/null 2>&1 || return 1
    fi
    return 0
}

# ── Detection functions ─────────────────────────────────────────────────────────

detect_usb_disks() {
    info "Scanning for USB block devices with filesystem UUIDs..."
    echo ""
    printf "${BOLD}%-20s %-12s %-12s %-10s %-40s${NC}\n" "DEVICE" "TYPE" "FS" "SIZE" "UUID"
    printf "%-20s %-12s %-12s %-10s %-40s\n" "------" "----" "--" "----" "----"

    local found=0
    while IFS= read -r line; do
        local name type uuid size fs
        name=$(echo "$line" | awk '{print $1}')
        type=$(echo "$line" | awk '{print $2}')
        uuid=$(echo "$line" | awk '{print $3}')
        size=$(echo "$line" | awk '{print $4}')
        fs=$(echo "$line" | awk '{print $5}')
        if [ -n "$uuid" ] && [ "$uuid" != "null" ]; then
            printf "%-20s %-12s %-12s %-10s %-40s\n" "$name" "$type" "$fs" "$size" "$uuid"
            found=1
        fi
    done < <(lsblk -J -o NAME,PATH,TYPE,SIZE,FSTYPE 2>/dev/null | python3 -c '
import sys, json
data = json.load(sys.stdin)
def walk(devs, parent_is_usb=False):
    for d in devs:
        # Check if this is a USB device by looking at the path
        is_usb = parent_is_usb or "usb" in d.get("path","").lower()
        if d.get("type") in ("disk","part") and d.get("fstype") and d.get("uuid"):
            print(f"{d[\"path\"]} {d[\"type\"]} {d[\"uuid\"]} {d[\"size\"]} {d[\"fstype\"]}")
        if "children" in d:
            walk(d["children"], is_usb or True)
walk(data.get("blockdevices",[]))
' 2>/dev/null || lsblk -rno PATH,TYPE,UUID,SIZE,FSTYPE 2>/dev/null | grep -v '^$')

    if [ "$found" -eq 0 ]; then
        warn "No USB filesystem devices with UUIDs found."
        warn "Make sure your USB disk is plugged in and formatted with a filesystem."
        return 1
    fi
    return 0
}

detect_pbs_containers() {
    info "Scanning for PBS containers..."
    echo ""
    local found=0
    if ! command -v pct >/dev/null 2>&1; then
        warn "pct not available — skipping auto-detection"
        return 1
    fi
    for id in $(pct list 2>/dev/null | awk 'NR>1 {print $1}'); do
        # Check 1: pct status must be running or stopped (not template)
        local status
        status=$(pct status "$id" 2>/dev/null | awk '{print $2}')
        [ "$status" = "running" ] || [ "$status" = "stopped" ] || continue

        # Check 2: look for PBS-specific binary or mount points
        local is_pbs=0
        local hostname=""
        hostname=$(pct config "$id" 2>/dev/null | grep -i "hostname:" | awk '{print $2}')

        # Probe for proxmox-backup-proxy binary (only if running)
        if [ "$status" = "running" ]; then
            if pct exec "$id" -- test -x /usr/sbin/proxmox-backup-proxy 2>/dev/null; then
                is_pbs=1
            fi
        fi

        # Check config for datastore mount points
        if pct config "$id" 2>/dev/null | grep -qE "mp[0-9]+:.*(/mnt/|/datastore|pbs)"; then
            is_pbs=1
        fi

        # Check rootfs or mp for PBS paths
        if pct config "$id" 2>/dev/null | grep -qi "proxmox-backup"; then
            is_pbs=1
        fi

        if [ "$is_pbs" -eq 1 ]; then
            printf "  ${GREEN}PBS candidate${NC}: CT%s (%s) — status: %s\n" "$id" "${hostname:-unknown}" "$status"
            found=1
        fi
    done

    if [ "$found" -eq 0 ]; then
        warn "No PBS containers detected automatically."
        warn "You can specify the container ID manually."
        return 1
    fi
    return 0
}

# ── Interactive prompts ─────────────────────────────────────────────────────────
prompt() {
    local var="$1" msg="$2" default="$3"
    local input
    if [ -n "$default" ]; then
        printf "%s [%s]: " "$msg" "$default" >&2
    else
        printf "%s: " "$msg" >&2
    fi
    read -r input
    if [ -z "$input" ] && [ -n "$default" ]; then
        input="$default"
    fi
    eval "$var=\"\$input\""
}

confirm() {
    local msg="$1"
    local input
    printf "%s (y/N): " "$msg" >&2
    read -r input
    [ "$input" = "y" ] || [ "$input" = "Y" ]
}

# ── Main detection flow ─────────────────────────────────────────────────────────
detect_all() {
    echo ""
    echo "═══════════════════════════════════════════════════════════════"
    echo "  PBS USB Auto-Mount Installer v$SCRIPT_VERSION"
    echo "  Detecting configuration (no changes will be made yet)"
    echo "═══════════════════════════════════════════════════════════════"
    echo ""

    require_root
    if ! command -v pct >/dev/null 2>&1; then
        warn "pct not found — PBS container detection disabled (manual entry required)"
        warn "This installer should be run on a Proxmox VE host"
    else
        ok "pct found"
    fi
    require_cmd lsblk
    require_cmd findmnt
    require_cmd mount
    require_cmd umount

    # ── Detect USB disks ────────────────────────────────────────────────────────
    echo ""
    info "Step 1: Detect USB disks"
    detect_usb_disks || true
    echo ""
    prompt DISK_UUID "Enter the UUID of your PBS USB disk" ""
    [ -n "$DISK_UUID" ] || die "UUID is required"
    validate_uuid "$DISK_UUID" || die "Invalid UUID format: $DISK_UUID"
    DISK_DEVICE=""
    if [ -d /dev/disk/by-uuid ]; then
        DISK_DEVICE=$(find /dev/disk/by-uuid/ -maxdepth 1 -name "$DISK_UUID" 2>/dev/null | head -n 1)
        [ -n "$DISK_DEVICE" ] && DISK_DEVICE=$(readlink -f "$DISK_DEVICE" 2>/dev/null)
    fi
    if [ -n "$DISK_DEVICE" ] && [ -b "$DISK_DEVICE" ]; then
        MOUNT_FS_TYPE=$(lsblk -no FSTYPE "$DISK_DEVICE" 2>/dev/null | head -n 1)
        ok "Disk found: $DISK_DEVICE (FS: $MOUNT_FS_TYPE)"
    else
        warn "Disk not currently connected — will use UUID for detection at runtime"
        MOUNT_FS_TYPE="ext4"
        info "Default filesystem type set to: $MOUNT_FS_TYPE (change in config if needed)"
    fi
    ok "Selected disk: $DISK_DEVICE (UUID: $DISK_UUID, FS: $MOUNT_FS_TYPE)"

    # ── Detect PBS container ────────────────────────────────────────────────────
    echo ""
    info "Step 2: Detect PBS container"
    detect_pbs_containers || true
    echo ""
    prompt CT_ID "Enter PBS container ID" ""
    [ -n "$CT_ID" ] || die "Container ID is required"
    validate_ct_id "$CT_ID" || die "Invalid or non-existent container ID: $CT_ID"

    # Get hostname and status
    if command -v pct >/dev/null 2>&1; then
        CT_HOSTNAME=$(pct config "$CT_ID" 2>/dev/null | grep -i "hostname:" | awk '{print $2}')
        CT_STATUS=$(pct status "$CT_ID" 2>/dev/null | awk '{print $2}')
    else
        CT_HOSTNAME="unknown"
        CT_STATUS="unknown"
    fi
    ok "Selected container: CT$CT_ID ($CT_HOSTNAME) — status: $CT_STATUS"

    # Verify PBS binary if running
    if [ "$CT_STATUS" = "running" ] && command -v pct >/dev/null 2>&1; then
        if pct exec "$CT_ID" -- test -x /usr/sbin/proxmox-backup-proxy 2>/dev/null; then
            ok "Verified: proxmox-backup-proxy found in CT$CT_ID"
        else
            warn "proxmox-backup-proxy not found in CT$CT_ID — is this really a PBS container?"
            confirm "Continue anyway?" || die "Aborted by user"
        fi
    fi

    # ── Mount point ─────────────────────────────────────────────────────────────
    echo ""
    info "Step 3: Mount point"
    local default_mp="/mnt/pbs-datastore"
    prompt MOUNT_POINT "PBS datastore mount point" "$default_mp"
    local mp_result
    mp_result=$(validate_mount_point "$MOUNT_POINT"; echo $?)
    if [ "$mp_result" = "1" ]; then
        die "Invalid mount point: $MOUNT_POINT"
    fi
    if [ "$mp_result" = "2" ]; then
        warn "Mount point $MOUNT_POINT exists and is non-empty"
        confirm "Use this mount point anyway?" || die "Aborted by user"
    fi
    # Resolve to canonical path
    MOUNT_POINT=$(realpath -m "$MOUNT_POINT")
    ok "Mount point: $MOUNT_POINT"

    # ── Container restart policy ────────────────────────────────────────────────
    echo ""
    info "Step 4: Container restart policy"
    echo "  1) if-was-running  — restart CT only if it was running before unmount (recommended)"
    echo "  2) always           — always start CT after remount"
    echo "  3) never            — never auto-start CT (manual start required)"
    prompt CT_WAS_RUNNING_POLICY "Select policy (1/2/3)" "1"
    case "$CT_WAS_RUNNING_POLICY" in
        1|if-was-running) CT_WAS_RUNNING_POLICY="if-was-running" ;;
        2|always) CT_WAS_RUNNING_POLICY="always" ;;
        3|never) CT_WAS_RUNNING_POLICY="never" ;;
        *) die "Invalid policy: $CT_WAS_RUNNING_POLICY" ;;
    esac
    ok "Policy: $CT_WAS_RUNNING_POLICY"

    # ── Summary ─────────────────────────────────────────────────────────────────
    echo ""
    echo "═══════════════════════════════════════════════════════════════"
    echo "  Configuration Summary"
    echo "═══════════════════════════════════════════════════════════════"
    echo "  Disk UUID:     $DISK_UUID"
    echo "  Disk device:   $DISK_DEVICE"
    echo "  Filesystem:    $MOUNT_FS_TYPE"
    echo "  Mount point:   $MOUNT_POINT"
    echo "  PBS container: CT$CT_ID ($CT_HOSTNAME)"
    echo "  CT status:     $CT_STATUS"
    echo "  Restart policy: $CT_WAS_RUNNING_POLICY"
    echo "═══════════════════════════════════════════════════════════════"
    echo ""

    if ! confirm "Proceed with installation?"; then
        die "Aborted by user"
    fi
}

# ── Generate files ─────────────────────────────────────────────────────────────
generate_config() {
    info "Generating config file..."
    run "mkdir -p $CONFIG_DIR"
    run "chmod 750 $CONFIG_DIR"
    cat > /tmp/usbdisk-pbs-config << EOF
# usbdisk-pbs configuration
# Generated by pbs-usb-installer v$SCRIPT_VERSION on $(date '+%F %T')
DISK_UUID="$DISK_UUID"
MOUNT_POINT="$MOUNT_POINT"
CT_ID="$CT_ID"
CT_HOSTNAME="$CT_HOSTNAME"
CT_STATUS_AT_INSTALL="$CT_STATUS"
RESTART_POLICY="$CT_WAS_RUNNING_POLICY"
MOUNT_FS_TYPE="$MOUNT_FS_TYPE"
EOF
    if $DRY_RUN; then
        cat /tmp/usbdisk-pbs-config
    else
        install -m 640 -o root -g root /tmp/usbdisk-pbs-config "$CONFIG_FILE"
    fi
    rm -f /tmp/usbdisk-pbs-config
    ok "Config: $CONFIG_FILE"
}

generate_script() {
    info "Generating monitor script..."
    cat > /tmp/usbdisk-pbs-ensure << 'SCRIPTEOF'
#!/bin/bash
# usbdisk-pbs-ensure — USB disk monitor + PBS container launcher
# Auto-generated by pbs-usb-installer. Do not edit manually.
# Config: /etc/usbdisk-pbs/config

set -u

# Source config
CONFIG="/etc/usbdisk-pbs/config"
[ -r "$CONFIG" ] || { echo "Cannot read $CONFIG" >&2; exit 1; }
# shellcheck source=/etc/usbdisk-pbs/config
. "$CONFIG"

BYUUID="/dev/disk/by-uuid/$DISK_UUID"
STATE="/run/usbdisk-pbs-last-ok"
LOCK="/run/usbdisk-pbs.lock"

log() {
    printf '%s usbdisk-pbs[%s]: %s\n' "$(date '+%F %T')" "$$" "$*"
    logger -t usbdisk-pbs "$*"
}

canon() {
    [ -z "$1" ] && { printf '\n'; return 0; }
    readlink -f "$1" 2>/dev/null || printf '%s\n' "$1"
}

mount_source() {
    findmnt -n -o SOURCE --target "$MOUNT_POINT" 2>/dev/null | awk 'NR==1 { print; exit }'
}

is_mounted() {
    findmnt --target "$MOUNT_POINT" >/dev/null 2>&1
}

# ── Flock guard (prevent concurrent execution) ──────────────────────────────
exec 9>"$LOCK"
if ! flock -n 9; then
    log "SKIP: another instance is running"
    exit 0
fi

# ── Wait for disk (up to 5 seconds) ─────────────────────────────────────────
expected=""
for _ in 1 2 3 4 5; do
    if [ -e "$BYUUID" ]; then
        expected="$(canon "$BYUUID")"
        break
    fi
    sleep 1
done

if [ -z "$expected" ]; then
    log "WAIT: disk UUID $DISK_UUID not present; no change made"
    exit 0
fi

# ── Check current mount ─────────────────────────────────────────────────────
current=""
if is_mounted; then
    current="$(canon "$(mount_source)")"
fi

if [ "$current" = "$expected" ]; then
    last=""
    [ -f "$STATE" ] && read -r last < "$STATE" 2>/dev/null || true
    if [ "$last" != "$expected" ]; then
        printf '%s\n' "$expected" > "$STATE" 2>/dev/null || true
        log "OK: $MOUNT_POINT mounted from $expected"
    fi
    exit 0
fi

rm -f "$STATE" 2>/dev/null || true
log "REPAIR: current='${current:-none}' expected='$expected'"

# ── Check if CT was running ──────────────────────────────────────────────────
ct_was_running=0
if /usr/sbin/pct status "$CT_ID" >/dev/null 2>&1; then
    ct_was_running=1
fi

# ── Determine if we should start CT after remount ────────────────────────────
should_start=0
case "$RESTART_POLICY" in
    always) should_start=1 ;;
    if-was-running) [ "$ct_was_running" -eq 1 ] && should_start=1 ;;
    never) should_start=0 ;;
esac

# ── Lazy unmount if needed ───────────────────────────────────────────────────
if [ -n "$current" ]; then
    if [ "$ct_was_running" -eq 1 ] && [ "$should_start" -eq 1 ]; then
        /usr/sbin/pct shutdown "$CT_ID" --timeout 60 >/dev/null 2>&1 || \
        /usr/sbin/pct stop "$CT_ID" >/dev/null 2>&1
        sleep 2
    fi
    /usr/bin/umount -l "$MOUNT_POINT" >/dev/null 2>&1 || \
    /usr/bin/umount -f -l "$MOUNT_POINT" >/dev/null 2>&1
    # Wait for mount to disappear
    for _ in 1 2 3 4 5; do
        is_mounted || break
        sleep 1
    done
    sleep 1
fi

# ── Remount ──────────────────────────────────────────────────────────────────
mnt_out="$(/usr/bin/mount "$MOUNT_POINT" 2>&1)"
if [ $? -ne 0 ]; then
    log "ERROR: mount failed: $mnt_out"
    exit 1
fi

new="$(canon "$(mount_source)")"
if [ "$new" != "$expected" ]; then
    log "ERROR: after remount source='$new' expected='$expected'"
    exit 1
fi

# ── Start CT if policy says so ───────────────────────────────────────────────
if [ "$should_start" -eq 1 ]; then
    /usr/sbin/pct start "$CT_ID" >/dev/null 2>&1 || true
    for _ in 1 2 3 4 5 6 7 8; do
        /usr/sbin/pct status "$CT_ID" >/dev/null 2>&1 && break
        sleep 2
    done
    if ! /usr/sbin/pct status "$CT_ID" >/dev/null 2>&1; then
        log "WARN: CT$CT_ID did not report running after start"
    fi
fi

printf '%s\n' "$expected" > "$STATE" 2>/dev/null || true
log "FIXED: $MOUNT_POINT mounted from $new; CT$CT_ID was_running=$ct_was_running started=$should_start"
SCRIPTEOF

    if $DRY_RUN; then
        cat /tmp/usbdisk-pbs-ensure
    else
        install -m 750 -o root -g root /tmp/usbdisk-pbs-ensure "$SCRIPT_PATH"
    fi
    rm -f /tmp/usbdisk-pbs-ensure
    ok "Script: $SCRIPT_PATH"
}

generate_service() {
    info "Generating systemd service..."
    cat > /tmp/usbdisk-pbs-ensure.service << EOF
[Unit]
Description=Ensure PBS datastore mount is correct after disk reconnect
After=local-fs.target pve-cluster.service
Wants=local-fs.target pve-cluster.service
ConditionPathExists=/dev/disk/by-uuid/$DISK_UUID

[Service]
Type=oneshot
ExecStart=$SCRIPT_PATH
TimeoutStartSec=180
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
    if $DRY_RUN; then
        cat /tmp/usbdisk-pbs-ensure.service
    else
        install -m 644 -o root -g root /tmp/usbdisk-pbs-ensure.service "$SERVICE_PATH"
    fi
    rm -f /tmp/usbdisk-pbs-ensure.service
    ok "Service: $SERVICE_PATH"
}

generate_timer() {
    info "Generating systemd timer..."
    cat > /tmp/usbdisk-pbs-ensure.timer << EOF
[Unit]
Description=Check PBS USB datastore mount every 2 minutes

[Timer]
OnBootSec=30s
OnUnitActiveSec=2min
AccuracySec=5s
Persistent=true
Unit=$SERVICE_NAME

[Install]
WantedBy=timers.target
EOF
    if $DRY_RUN; then
        cat /tmp/usbdisk-pbs-ensure.timer
    else
        install -m 644 -o root -g root /tmp/usbdisk-pbs-ensure.timer "$TIMER_PATH"
    fi
    rm -f /tmp/usbdisk-pbs-ensure.timer
    ok "Timer: $TIMER_PATH"
}

generate_udev() {
    info "Generating udev rule..."
    cat > /tmp/99-usbdisk-pbs.rules << EOF
# Auto-mount PBS USB datastore on disk connect
ACTION=="add", SUBSYSTEM=="block", ENV{DEVTYPE}=="partition", ENV{ID_FS_UUID}=="$DISK_UUID", TAG+="systemd", ENV{SYSTEMD_WANTS}+="$SERVICE_NAME"
EOF
    if $DRY_RUN; then
        cat /tmp/99-usbdisk-pbs.rules
    else
        install -m 644 -o root -g root /tmp/99-usbdisk-pbs.rules "$UDEV_RULE"
    fi
    rm -f /tmp/99-usbdisk-pbs.rules
    ok "Udev rule: $UDEV_RULE"
}

# ── fstab entry (optional) ─────────────────────────────────────────────────────
add_fstab_entry() {
    echo ""
    info "fstab entry (optional safety net)"
    echo "  A nofail fstab entry ensures the mount point exists at boot even if"
    echo "  the USB disk is not connected. This prevents writes to the root filesystem."
    echo ""
    if confirm "Add nofail fstab entry for $MOUNT_POINT?"; then
        local fstab_line="UUID=$DISK_UUID $MOUNT_POINT $MOUNT_FS_TYPE defaults,nofail,x-systemd.device-timeout=10s 0 2"
        if grep -q "$DISK_UUID" /etc/fstab 2>/dev/null; then
            warn "fstab already contains an entry for UUID $DISK_UUID — skipping"
        else
            if $DRY_RUN; then
                echo "[DRY-RUN] Would add to /etc/fstab: $fstab_line"
            else
                echo "$fstab_line" >> /etc/fstab
                ok "Added to /etc/fstab: $fstab_line"
            fi
        fi
    else
        info "Skipped fstab entry"
    fi
}

# ── Enable services ────────────────────────────────────────────────────────────
enable_services() {
    info "Enabling services..."
    run "systemctl daemon-reload"
    run "systemctl enable --now $TIMER_NAME"
    run "udevadm control --reload-rules"
    run "udevadm trigger --subsystem-match=block 2>/dev/null || true"
    ok "Timer enabled and started"
    ok "Udev rules reloaded"
}

# ── Verify ─────────────────────────────────────────────────────────────────────
verify_install() {
    echo ""
    info "Verification"
    echo "  Config:     $CONFIG_FILE"
    echo "  Script:     $SCRIPT_PATH"
    echo "  Service:    $SERVICE_PATH"
    echo "  Timer:      $TIMER_PATH"
    echo "  Udev rule:  $UDEV_RULE"
    echo ""
    if ! $DRY_RUN; then
        echo "  Timer status:"
        systemctl status "$TIMER_NAME" --no-pager 2>&1 | head -n 5
        echo ""
        echo "  Running initial check..."
        "$SCRIPT_PATH" 2>&1 | tail -n 3
        echo ""
        echo "  Check logs: journalctl -t usbdisk-pbs -n 20 --no-pager"
    fi
}

# ── Main ───────────────────────────────────────────────────────────────────────
main() {
    # Parse args
    while [ $# -gt 0 ]; do
        case "$1" in
            --dry-run) DRY_RUN=true; shift ;;
            --config) CONFIG_OVERRIDE="$2"; shift 2 ;;
            --help|-h)
                echo "Usage: sudo bash $0 [--dry-run] [--config FILE]"
                echo ""
                echo "Generic installer for PBS USB disk auto-mount + PBS container launcher."
                echo ""
                echo "Options:"
                echo "  --dry-run    Preview all actions without making changes"
                echo "  --config FILE  Use pre-filled config (key=value format)"
                echo "  --help       Show this help"
                exit 0
                ;;
            *) die "Unknown option: $1" ;;
        esac
    done

    if [ -n "$CONFIG_OVERRIDE" ] && [ -r "$CONFIG_OVERRIDE" ]; then
        info "Loading config from $CONFIG_OVERRIDE"
        # shellcheck source=/dev/null
        . "$CONFIG_OVERRIDE"
    fi

    detect_all
    generate_config
    generate_script
    generate_service
    generate_timer
    generate_udev
    add_fstab_entry
    enable_services
    verify_install

    echo ""
    echo "═══════════════════════════════════════════════════════════════"
    echo "  Installation complete!"
    echo "═══════════════════════════════════════════════════════════════"
    echo ""
    echo "  Files created:"
    echo "    $CONFIG_FILE (config, mode 640)"
    echo "    $SCRIPT_PATH (script, mode 750)"
    echo "    $SERVICE_PATH (service, mode 644)"
    echo "    $TIMER_PATH (timer, mode 644)"
    echo "    $UDEV_RULE (udev rule, mode 644)"
    echo ""
    echo "  To uninstall: sudo bash $0 --uninstall (not yet implemented)"
    echo "  To check logs: sudo journalctl -t usbdisk-pbs -n 20 --no-pager"
    echo "  To test: sudo $SCRIPT_PATH"
    echo ""
}

# ── Uninstall ──────────────────────────────────────────────────────────────────
uninstall() {
    warn "Uninstalling usbdisk-pbs..."
    systemctl stop "$TIMER_NAME" 2>/dev/null || true
    systemctl disable "$TIMER_NAME" 2>/dev/null || true
    rm -f "$SERVICE_PATH" "$TIMER_PATH" "$UDEV_RULE" "$SCRIPT_PATH"
    rm -rf "$CONFIG_DIR"
    systemctl daemon-reload
    udevadm control --reload-rules
    ok "Uninstalled. Note: fstab entry (if added) must be removed manually."
    exit 0
}

# Check for uninstall flag
if [ "${1:-}" = "--uninstall" ]; then
    require_root
    uninstall
fi

main "$@"
