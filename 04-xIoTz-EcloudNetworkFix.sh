
#!/usr/bin/env bash
set -Eeuo pipefail

# ==========================================================
# PROXMOX ALL-PHYSICAL-NIC TSO RESTORE & DIAGNOSTICS
#
# Dynamically discovers physical NICs.
# Applies TSO OFF to every supported physical NIC.
# Persists the configuration through systemd.
#
# Does NOT modify GSO, GRO, EEE, VLAN offloads or ring sizes.
# ==========================================================

SERVICE="proxmox-all-nic-tso-off.service"
SERVICE_FILE="/etc/systemd/system/${SERVICE}"
APPLY_SCRIPT="/usr/local/sbin/proxmox-all-nic-tso-off.sh"
REPORT="/root/proxmox-all-nic-settings-$(date +%F-%H%M%S).txt"

if [[ $EUID -ne 0 ]]; then
    echo "ERROR: Run as root."
    exit 1
fi

for cmd in ethtool ip systemctl date; do
    command -v "$cmd" >/dev/null 2>&1 || {
        echo "ERROR: Required command missing: $cmd"
        exit 1
    }
done

# ----------------------------------------------------------
# Create reusable dynamic NIC discovery and TSO application
# script. This is also executed automatically at every boot.
# ----------------------------------------------------------

cat > "$APPLY_SCRIPT" <<'APPLY_EOF'
#!/usr/bin/env bash
set -u

LOG="/var/log/proxmox-all-nic-tso-off.log"
mkdir -p /var/log

log() {
    echo "$(date '+%F %T') $*" | tee -a "$LOG"
}

discover_physical_nics() {
    local path iface type

    for path in /sys/class/net/*; do
        [[ -e "$path" ]] || continue

        iface="${path##*/}"

        [[ "$iface" == "lo" ]] && continue
        [[ -e "$path/device" ]] || continue

        type="$(cat "$path/type" 2>/dev/null || echo "")"

        # ARPHRD_ETHER: Ethernet hardware interface
        [[ "$type" == "1" ]] || continue

        printf '%s\n' "$iface"
    done
}

mapfile -t NICS < <(discover_physical_nics)

if [[ ${#NICS[@]} -eq 0 ]]; then
    log "WARNING: No physical Ethernet NICs discovered."
    exit 0
fi

log "Discovered ${#NICS[@]} physical Ethernet NIC(s)."

for NIC in "${NICS[@]}"; do
    log "--------------------------------------------------"
    log "Interface: $NIC"

    DRIVER="$(ethtool -i "$NIC" 2>/dev/null |
        awk -F': ' '/^driver:/ {print $2}')"

    log "Driver: ${DRIVER:-Unknown}"

    FEATURES="$(ethtool -k "$NIC" 2>/dev/null || true)"

    if ! grep -q '^tcp-segmentation-offload:' <<< "$FEATURES"; then
        log "SKIPPED: TSO feature unavailable or unsupported."
        continue
    fi

    BEFORE="$(grep '^tcp-segmentation-offload:' <<< "$FEATURES" || true)"
    log "Before: $BEFORE"

    if ethtool -K "$NIC" tso off >> "$LOG" 2>&1; then
        AFTER="$(ethtool -k "$NIC" 2>/dev/null |
            grep '^tcp-segmentation-offload:' || true)"

        if grep -q 'tcp-segmentation-offload: off' <<< "$AFTER"; then
            log "SUCCESS: TSO disabled on $NIC."
        else
            log "WARNING: TSO command completed but verification failed: $AFTER"
        fi
    else
        log "ERROR: Unable to disable TSO on $NIC."
    fi
done

log "All discovered physical NICs processed."
APPLY_EOF

chmod 750 "$APPLY_SCRIPT"

# ----------------------------------------------------------
# Capture diagnostics BEFORE applying changes
# ----------------------------------------------------------

{
    echo "=========================================="
    echo "PROXMOX ALL-NIC DIAGNOSTIC SNAPSHOT"
    echo "Date: $(date)"
    echo "=========================================="

    echo
    echo "### SYSTEM"
    uname -a
    pveversion 2>/dev/null || true

    echo
    echo "### ALL NETWORK INTERFACES"
    ip -br link show

    echo
    echo "### PHYSICAL ETHERNET INTERFACES"

    for path in /sys/class/net/*; do
        [[ -e "$path/device" ]] || continue

        NIC="${path##*/}"
        TYPE="$(cat "$path/type" 2>/dev/null || true)"

        [[ "$NIC" == "lo" || "$TYPE" != "1" ]] && continue

        echo
        echo "------------------------------------------"
        echo "INTERFACE: $NIC"

        ethtool -i "$NIC" 2>/dev/null || true

        echo
        echo "OFFLOAD SETTINGS"
        ethtool -k "$NIC" 2>/dev/null || true

        echo
        echo "EEE SETTINGS"
        ethtool --show-eee "$NIC" 2>/dev/null || true

        echo
        echo "RING SETTINGS"
        ethtool -g "$NIC" 2>/dev/null || true

        echo
        echo "LINK SETTINGS"
        ethtool "$NIC" 2>/dev/null || true
    done

    echo
    echo "### NETWORK TOPOLOGY"
    ip -br address
    ip route show

} | tee "$REPORT"

# ----------------------------------------------------------
# Apply TSO OFF immediately to all discovered physical NICs
# ----------------------------------------------------------

echo
echo "Applying TSO OFF to all discovered physical NICs..."
"$APPLY_SCRIPT"

# ----------------------------------------------------------
# Persistent systemd service
# Rediscovers physical NICs on every boot.
# ----------------------------------------------------------

cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Disable TSO on All Physical Ethernet NICs
After=networking.service
Wants=networking.service

[Service]
Type=oneshot
ExecStart=${APPLY_SCRIPT}
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable "$SERVICE"
systemctl restart "$SERVICE"

# ----------------------------------------------------------
# Final verification
# ----------------------------------------------------------

echo
echo "=========================================="
echo "FINAL TSO VERIFICATION"
echo "=========================================="

for path in /sys/class/net/*; do
    [[ -e "$path/device" ]] || continue

    NIC="${path##*/}"
    TYPE="$(cat "$path/type" 2>/dev/null || true)"

    [[ "$NIC" == "lo" || "$TYPE" != "1" ]] && continue

    echo
    echo "INTERFACE: $NIC"

    ethtool -k "$NIC" 2>/dev/null |
        grep -E 'tcp-segmentation-offload|generic-segmentation-offload|generic-receive-offload' ||
        true
done

echo
echo "=========================================="
echo "SYSTEMD SERVICE STATUS"
echo "=========================================="

systemctl status "$SERVICE" --no-pager || true

echo
echo "=========================================="
echo "COMPLETED"
echo "=========================================="
echo "Persistent service: $SERVICE"
echo "Apply script:       $APPLY_SCRIPT"
echo "Application log:    /var/log/proxmox-all-nic-tso-off.log"
echo "Diagnostic report:  $REPORT"
echo
echo "TSO OFF applied to all discovered supported physical NICs."
echo "GSO, GRO, EEE, VLAN offloads and ring buffers untouched."
