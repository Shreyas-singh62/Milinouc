#!/usr/bin/env bash
set -Eeuo pipefail

# ==========================================================
# PROXMOX NETWORK RECOVERY WATCHDOG
# Dynamically discovers physical NICs, triggers full
# networking.service restart on genuine hardware/network
# hangs and scheduled intervals, and verifies connectivity
# (gateway ping, ARP table, and optional 60s TCP activity).
# ==========================================================

[[ $EUID -eq 0 ]] || {
    echo "ERROR: Run as root."
    exit 1
}

for cmd in systemctl journalctl ip flock logger date awk ping ss; do
    command -v "$cmd" >/dev/null 2>&1 || {
        echo "ERROR: Missing dependency: $cmd"
        exit 1
    }
done

systemctl cat networking.service >/dev/null 2>&1 || {
    echo "ERROR: networking.service is not available."
    exit 1
}

echo "=========================================================="
echo " PROXMOX NETWORK RECOVERY WATCHDOG"
echo "=========================================================="

read -rp "Enter scheduled network restart interval (minutes): " INTERVAL

[[ "$INTERVAL" =~ ^[0-9]+$ ]] && (( INTERVAL >= 1 )) || {
    echo "ERROR: Enter a positive whole number of minutes."
    exit 1
}

CONFIG="/etc/default/proxmox-network-watchdog"
SCRIPT="/usr/local/sbin/proxmox-network-watchdog.sh"
CRON="/etc/cron.d/proxmox-network-watchdog"
SERVICE="/etc/systemd/system/proxmox-network-watchdog.service"
STATE="/var/lib/proxmox-network-watchdog"
LOG="/var/log/proxmox-network-watchdog.log"

mkdir -p "$STATE"
chmod 700 "$STATE"
touch "$LOG"
chmod 600 "$LOG"

cat > "$CONFIG" <<EOF
INTERVAL_MINUTES=$INTERVAL
COOLDOWN_SECONDS=60

# Configurable post-recovery & health checks (1 = enabled, 0 = disabled)
CHECK_PING_GW=1
PING_COUNT=3
PING_TIMEOUT=2

CHECK_ARP=1

# 60-second TCP activity check:
# Checks active TCP sockets/traffic over 60s; set to 0 on idle hosts
# if zero TCP activity for 60s is normal.
CHECK_TCP_60S=1
TCP_MONITOR_SECONDS=60
EOF

chmod 600 "$CONFIG"

cat > "$SCRIPT" <<'WATCHDOG'
#!/usr/bin/env bash
set -u

CONFIG="/etc/default/proxmox-network-watchdog"
STATE="/var/lib/proxmox-network-watchdog"
LOG="/var/log/proxmox-network-watchdog.log"
LOCK="/run/lock/proxmox-network-watchdog.lock"

if [[ -f "$CONFIG" ]]; then
    # shellcheck disable=SC1090
    source "$CONFIG"
fi

INTERVAL_MINUTES="${INTERVAL_MINUTES:-60}"
COOLDOWN_SECONDS="${COOLDOWN_SECONDS:-60}"
CHECK_PING_GW="${CHECK_PING_GW:-1}"
PING_COUNT="${PING_COUNT:-3}"
PING_TIMEOUT="${PING_TIMEOUT:-2}"
CHECK_ARP="${CHECK_ARP:-1}"
CHECK_TCP_60S="${CHECK_TCP_60S:-1}"
TCP_MONITOR_SECONDS="${TCP_MONITOR_SECONDS:-60}"

[[ "$INTERVAL_MINUTES" =~ ^[0-9]+$ ]] && (( INTERVAL_MINUTES >= 1 )) || INTERVAL_MINUTES=60
[[ "$COOLDOWN_SECONDS" =~ ^[0-9]+$ ]] && (( COOLDOWN_SECONDS >= 0 )) || COOLDOWN_SECONDS=60
[[ "$CHECK_PING_GW" =~ ^[01]$ ]] || CHECK_PING_GW=1
[[ "$PING_COUNT" =~ ^[0-9]+$ ]] && (( PING_COUNT >= 1 )) || PING_COUNT=3
[[ "$PING_TIMEOUT" =~ ^[0-9]+$ ]] && (( PING_TIMEOUT >= 1 )) || PING_TIMEOUT=2
[[ "$CHECK_ARP" =~ ^[01]$ ]] || CHECK_ARP=1
[[ "$CHECK_TCP_60S" =~ ^[01]$ ]] || CHECK_TCP_60S=1
[[ "$TCP_MONITOR_SECONDS" =~ ^[0-9]+$ ]] && (( TCP_MONITOR_SECONDS >= 1 )) || TCP_MONITOR_SECONDS=60

log() {
    local MESSAGE="$*"
    echo "[$(date '+%F %T')] $MESSAGE" >> "$LOG"
    logger -t proxmox-network-watchdog -- "$MESSAGE"
}

list_physical_nics() {
    ip -o link show | awk -F': ' '
    {
        name = $2
        sub(/@.*/, "", name)
        if (name == "lo") next
        if (name ~ /^(vmbr|bond|veth|tap|fwbr|fwpr|fwln|ovs|docker|virbr)/) next
        if ($0 ~ /link\/ether/) print name
    }'
}

extract_iface_from_msg() {
    local MSG="$1"
    local TOKEN CLEAN
    for TOKEN in $MSG; do
        CLEAN="${TOKEN%:}"
        CLEAN="${CLEAN%,}"
        CLEAN="${CLEAN%%:*}"
        if [[ -n "$CLEAN" && "$CLEAN" != "lo" ]] && ip link show dev "$CLEAN" >/dev/null 2>&1; then
            if ! [[ "$CLEAN" =~ ^(vmbr|bond|veth|tap|fwbr|fwpr|fwln|ovs|docker|virbr) ]]; then
                echo "$CLEAN"
                return 0
            fi
        fi
    done
    return 1
}

get_default_gw() {
    ip route show default 2>/dev/null | awk '/default/ {print $3; exit}'
}

# Returns 0 if healthy, 1 if check fails
check_gateway_ping() {
    local GW
    GW=$(get_default_gw || true)
    if [[ -z "$GW" ]]; then
        log "CONNECTIVITY FAIL: No default gateway found for ping check."
        return 1
    fi
    if ping -c "$PING_COUNT" -W "$PING_TIMEOUT" "$GW" >/dev/null 2>&1; then
        log "CONNECTIVITY OK: Default gateway $GW responded to ping."
        return 0
    else
        log "CONNECTIVITY FAIL: Default gateway $GW did not respond to ping."
        return 1
    fi
}

check_arp_table() {
    local NEIGH_COUNT
    NEIGH_COUNT=$(ip neigh show 2>/dev/null | awk '$0 !~ /FAILED/ && NF > 0 {c++} END {print c+0}')
    if (( NEIGH_COUNT > 0 )); then
        log "CONNECTIVITY OK: ARP/neighbor table has $NEIGH_COUNT active/reachable entry(ies)."
        return 0
    else
        log "CONNECTIVITY FAIL: ARP/neighbor table is empty."
        return 1
    fi
}

# Snapshot TCP socket states and byte/segment counters over TCP_MONITOR_SECONDS
tcp_activity_score() {
    local ESTAB_CNT SOCKSTAT_TCP SNMP_INSEGS SNMP_OUTSEGS
    ESTAB_CNT=$(ss -H -t state established 2>/dev/null | awk 'NF > 0 {c++} END {print c+0}')
    SOCKSTAT_TCP=$(awk '/^TCP:/ {print $3; exit}' /proc/net/sockstat 2>/dev/null || echo 0)
    SNMP_INSEGS=$(awk '/^Tcp:/ && NR>1 {for(i=1;i<=NF;i++) if($i=="InSegs") {getline; print $i; exit}}' /proc/net/snmp 2>/dev/null || echo 0)
    SNMP_OUTSEGS=$(awk '/^Tcp:/ && NR>1 {for(i=1;i<=NF;i++) if($i=="OutSegs") {getline; print $i; exit}}' /proc/net/snmp 2>/dev/null || echo 0)
    [[ "$ESTAB_CNT" =~ ^[0-9]+$ ]] || ESTAB_CNT=0
    [[ "$SOCKSTAT_TCP" =~ ^[0-9]+$ ]] || SOCKSTAT_TCP=0
    [[ "$SNMP_INSEGS" =~ ^[0-9]+$ ]] || SNMP_INSEGS=0
    [[ "$SNMP_OUTSEGS" =~ ^[0-9]+$ ]] || SNMP_OUTSEGS=0
    echo "$ESTAB_CNT $SOCKSTAT_TCP $SNMP_INSEGS $SNMP_OUTSEGS"
}

check_tcp_over_window() {
    local S1 S2 E1 T1 IN1 OUT1 E2 T2 IN2 OUT2
    S1=$(tcp_activity_score)
    sleep "$TCP_MONITOR_SECONDS"
    S2=$(tcp_activity_score)

    read -r E1 T1 IN1 OUT1 <<< "$S1"
    read -r E2 T2 IN2 OUT2 <<< "$S2"

    local DELTA_IN=$((IN2 - IN1))
    local DELTA_OUT=$((OUT2 - OUT1))
    (( DELTA_IN < 0 )) && DELTA_IN=0
    (( DELTA_OUT < 0 )) && DELTA_OUT=0

    if (( E2 > 0 || T2 > 0 || DELTA_IN > 0 || DELTA_OUT > 0 )); then
        log "CONNECTIVITY OK: TCP active over ${TCP_MONITOR_SECONDS}s (estab=$E2, alloc=$T2, +InSegs=$DELTA_IN, +OutSegs=$DELTA_OUT)."
        return 0
    else
        log "CONNECTIVITY FAIL: No TCP sockets or segment activity detected over ${TCP_MONITOR_SECONDS}s."
        return 1
    fi
}

verify_connectivity() {
    local FAILURES=0

    if (( CHECK_PING_GW == 1 )); then
        check_gateway_ping || FAILURES=$((FAILURES + 1))
    fi

    if (( CHECK_ARP == 1 )); then
        check_arp_table || FAILURES=$((FAILURES + 1))
    fi

    if (( CHECK_TCP_60S == 1 )); then
        check_tcp_over_window || FAILURES=$((FAILURES + 1))
    fi

    if (( CHECK_PING_GW == 0 && CHECK_ARP == 0 && CHECK_TCP_60S == 0 )); then
        log "Connectivity checks disabled in config; relying on service status."
        return 0
    fi

    if (( FAILURES == 0 )); then
        return 0
    else
        return 1
    fi
}

network_recovery() {
    local REASON="$1"
    local NOW LAST STATUS NICS

    exec 9>"$LOCK"
    if ! flock -n 9; then
        log "Recovery skipped: another recovery is running."
        return 0
    fi

    NOW=$(date +%s)
    LAST=0
    if [[ -f "$STATE/last-reset" ]]; then
        LAST=$(cat "$STATE/last-reset" 2>/dev/null || echo 0)
        [[ "$LAST" =~ ^[0-9]+$ ]] || LAST=0
    fi

    if (( NOW - LAST < COOLDOWN_SECONDS )); then
        log "Recovery suppressed by cooldown (${COOLDOWN_SECONDS}s). Reason: $REASON"
        return 0
    fi

    echo "$NOW" > "$STATE/last-reset"

    NICS=$(list_physical_nics | tr '\n' ' ' || true)

    log "================================================"
    log "NETWORK RECOVERY TRIGGERED"
    log "Reason: $REASON"
    log "Detected physical NICs: ${NICS:-none}"
    log "Restarting complete networking.service"
    log "================================================"

    if systemctl restart networking.service; then
        log "Networking service restart command completed."
    else
        log "WARNING: Networking service restart returned an error."
    fi

    sleep 10

    if ! systemctl is-active --quiet networking.service; then
        log "ERROR: networking.service is not active after restart."
        log "================================================"
        return 1
    fi

    STATUS=$(ip -o link show 2>&1 || true)
    log "Current interface status:"
    while IFS= read -r LINE; do
        log "$LINE"
    done <<< "$STATUS"

    STATUS=$(ip route show default 2>&1 || true)
    if [[ -n "$STATUS" ]]; then
        log "Default route after recovery: $STATUS"
    else
        log "WARNING: No default route currently detected."
    fi

    if verify_connectivity; then
        log "SUCCESS: networking.service active and connectivity checks passed."
    else
        log "WARNING: networking.service is active, but one or more connectivity checks failed."
    fi

    log "Network recovery attempt completed."
    log "================================================"
}

if [[ "${1:-}" == "--schedule-check" ]]; then
    NOW=$(date +%s)
    INTERVAL_SECONDS=$((INTERVAL_MINUTES * 60))
    SCHEDULE_STATE="$STATE/last-scheduled-reset"

    if [[ ! -f "$SCHEDULE_STATE" ]]; then
        echo "$NOW" > "$SCHEDULE_STATE"
        exit 0
    fi

    LAST=$(cat "$SCHEDULE_STATE" 2>/dev/null || echo 0)
    [[ "$LAST" =~ ^[0-9]+$ ]] || LAST=0

    if (( NOW - LAST >= INTERVAL_SECONDS )); then
        echo "$NOW" > "$SCHEDULE_STATE"
        network_recovery "Scheduled ${INTERVAL_MINUTES}-minute network restart"
    fi
    exit 0
fi

if [[ "${1:-}" == "--watch" ]]; then
    log "Network hardware hang monitor started."

    shopt -s nocasematch

    while IFS= read -r LINE; do
        if [[ "$LINE" =~ Detected[[:space:]]Hardware[[:space:]]Unit[[:space:]]Hang ]] ||
           [[ "$LINE" =~ NETDEV[[:space:]]WATCHDOG ]] ||
           [[ "$LINE" =~ transmit[[:space:]].*timed[[:space:]]out ]] ||
           [[ "$LINE" =~ tx[[:space:]].*timeout ]] ||
           [[ "$LINE" =~ watchdog.*(transmit|tx) ]]; then

            DETECTED_NIC=$(extract_iface_from_msg "$LINE" || true)
            if [[ -n "$DETECTED_NIC" ]]; then
                log "NETWORK HANG DETECTED on interface $DETECTED_NIC: $LINE"
                network_recovery "Kernel network hang (${DETECTED_NIC}): $LINE"
            else
                log "NETWORK HANG DETECTED (interface unresolved in log): $LINE"
                network_recovery "Kernel network hang: $LINE"
            fi
        fi
    done < <(journalctl -k -f -n 0 -o cat)

    shopt -u nocasematch

    log "Kernel monitoring stream ended. Watchdog will be restarted."
    exit 1
fi

echo "Usage: $0 --schedule-check | --watch"
exit 2
WATCHDOG

chmod 750 "$SCRIPT"
date +%s > "$STATE/last-scheduled-reset"

cat > "$CRON" <<EOF
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
* * * * * root $SCRIPT --schedule-check
EOF

chmod 644 "$CRON"

cat > "$SERVICE" <<EOF
[Unit]
Description=Proxmox Generic Network Hang Recovery Watchdog
After=systemd-journald.service
Wants=systemd-journald.service

[Service]
Type=simple
ExecStart=$SCRIPT --watch
Restart=always
RestartSec=5
StartLimitIntervalSec=0

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now cron
systemctl enable --now proxmox-network-watchdog.service

echo
echo "=========================================================="
echo " NETWORK WATCHDOG INSTALLED"
echo "=========================================================="
echo "Scheduled restart interval: $INTERVAL minutes"
echo "Hardware hang detection: ENABLED (excludes ordinary link-down)"
echo "Recovery target: Complete networking.service"
echo "Interface discovery: DYNAMIC (any physical NIC)"
echo "Connectivity checks: Gateway ping / ARP / 60s TCP (configurable)"
echo "Cooldown: 60 seconds"
echo
echo "Monitor service:"
echo "  proxmox-network-watchdog.service"
echo
echo "Recovery log:"
echo "  $LOG"
echo
echo "Configuration:"
echo "  $CONFIG"
echo
echo "To stop/remove:"
echo "  systemctl disable --now proxmox-network-watchdog.service && rm -f $CRON $SERVICE $SCRIPT $CONFIG"
echo "=========================================================="



#---------------------------------------For Changing the timings ---------------##########

# Update the scheduled restart interval (in minutes) in the watchdog config
## NEW_INTERVAL=30
## sed -i "s/^INTERVAL_MINUTES=.*/INTERVAL_MINUTES=${NEW_INTERVAL}/" /etc/default/proxmox-network-watchdog
# Reset the last-scheduled timestamp so the new interval starts immediately
## date +%s > /var/lib/proxmox-network-watchdog/last-scheduled-reset
