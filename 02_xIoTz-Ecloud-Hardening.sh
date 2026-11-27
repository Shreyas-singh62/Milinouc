#!/usr/bin/env bash
set -Eeuo pipefail

# ==========================================================
# PROXMOX AGGREGATE VM RESOURCE GOVERNOR
#
# RESERVATION POLICY:
# CPU  = MIN(20% of online CPU, 2 CPU cores)
# RAM  = MIN(20% of total RAM, 8 GiB)
# DISK = MIN(20% of storage, 50 GiB)
#
# VM BUDGET = TOTAL HOST CAPACITY - RESERVED CAPACITY
#
# CPU/RAM: Enforced on aggregate qemu.slice
# DISK:    Calculated per distinct storage target; not quota-enforced
#
# No swap changes.
# No individual VM configuration changes.
# No guest OS changes.
# No VM restarts.
# ==========================================================

[[ $EUID -eq 0 ]] || {
    echo "ERROR: Run as root."
    exit 1
}

for cmd in qm pvesm systemctl awk nproc; do
    command -v "$cmd" >/dev/null 2>&1 || {
        echo "ERROR: Required command missing: $cmd"
        exit 1
    }
done

SLICE="qemu.slice"
CGROUP="/sys/fs/cgroup"
GIB=$((1024 * 1024 * 1024))

echo "=========================================================="
echo " PROXMOX AGGREGATE VM RESOURCE GOVERNOR"
echo "=========================================================="

# ----------------------------------------------------------
# 1. VERIFY CGROUP V2
# ----------------------------------------------------------

[[ -f "$CGROUP/cgroup.controllers" ]] || {
    echo "ERROR: Cgroup v2 is not active."
    exit 1
}

SLICE_CG=$(systemctl show "$SLICE" -p ControlGroup --value)

[[ -n "$SLICE_CG" ]] || {
    echo "ERROR: Cannot locate qemu.slice cgroup."
    exit 1
}

# ----------------------------------------------------------
# 2. DETECT ONLINE CPU AND CALCULATE RESERVATION
# ----------------------------------------------------------

CPU_TOTAL=$(nproc)

CPU_RESERVE=$(awk -v n="$CPU_TOTAL" '
BEGIN {
    p = n * 0.20
    r = (p < 2 ? p : 2)
    printf "%.4f", r
}')

CPU_BUDGET=$(awk -v n="$CPU_TOTAL" -v r="$CPU_RESERVE" '
BEGIN {
    printf "%.4f", n - r
}')

CPU_QUOTA=$(awk -v n="$CPU_BUDGET" '
BEGIN {
    printf "%.2f", n * 100
}')

# ----------------------------------------------------------
# 3. DETECT RAM AND CALCULATE RESERVATION
# ----------------------------------------------------------

RAM_TOTAL=$(awk '/MemTotal/ {printf "%.0f", $2 * 1024}' /proc/meminfo)
RAM_FIXED_RESERVE=$((8 * GIB))

RAM_RESERVE=$(awk -v t="$RAM_TOTAL" -v f="$RAM_FIXED_RESERVE" '
BEGIN {
    p = t * 0.20
    r = (p < f ? p : f)
    printf "%.0f", r
}')

RAM_BUDGET=$((RAM_TOTAL - RAM_RESERVE))

(( RAM_BUDGET > 0 )) || {
    echo "ERROR: Calculated RAM budget is invalid."
    exit 1
}

# ----------------------------------------------------------
# 4. VERIFY ALL RUNNING VM CGROUP LOCATIONS
# ----------------------------------------------------------

RUNNING_VMS=$(qm list | awk '
NR > 1 && $3 == "running" {print $1}
')

for VMID in $RUNNING_VMS; do

    VM_CG=$(systemctl show "${VMID}.scope" \
        -p ControlGroup --value 2>/dev/null || true)

    if [[ -z "$VM_CG" || "$VM_CG" != "$SLICE_CG/"* ]]; then
        echo
        echo "ERROR: VM $VMID is not located under qemu.slice."
        echo "Expected parent: $SLICE_CG"
        echo "Actual location: ${VM_CG:-NOT FOUND}"
        echo "No resource limits have been applied."
        exit 1
    fi

done

# ----------------------------------------------------------
# 5. READ EXISTING SETTINGS
# ----------------------------------------------------------

echo
echo "Existing qemu.slice settings:"
systemctl show "$SLICE" \
    -p CPUQuotaPerSecUSec \
    -p MemoryMax \
    -p MemorySwapMax

# ----------------------------------------------------------
# 6. APPLY AGGREGATE CPU AND RAM LIMITS
# ----------------------------------------------------------

echo
echo "Applying aggregate CPU and RAM limits..."

systemctl set-property "$SLICE" \
    CPUAccounting=yes \
    "CPUQuota=${CPU_QUOTA}%" \
    MemoryAccounting=yes \
    "MemoryMax=${RAM_BUDGET}"

# Deliberately do not configure MemorySwapMax.

# ----------------------------------------------------------
# 7. DETECT PROXMOX STORAGE AND CALCULATE DISK RESERVATION
# ----------------------------------------------------------

echo
echo "Reading Proxmox storage capacity..."

DISK_DATA=$(pvesm status)

echo
echo "=========================================================="
echo " RESOURCE RESERVATION SUMMARY"
echo "=========================================================="

echo
echo "CPU"
echo "------------------------------------------"
printf "Online CPU cores:     %s\n" "$CPU_TOTAL"
printf "Reserved CPU cores:   %s\n" "$CPU_RESERVE"
printf "VM CPU budget:        %s\n" "$CPU_BUDGET"
printf "Applied CPU quota:    %s%%\n" "$CPU_QUOTA"

echo
echo "RAM"
echo "------------------------------------------"

awk -v t="$RAM_TOTAL" \
    -v r="$RAM_RESERVE" \
    -v b="$RAM_BUDGET" '
BEGIN {
    printf "Host RAM:             %.2f GiB\n", t / 1073741824
    printf "Reserved RAM:         %.2f GiB\n", r / 1073741824
    printf "VM RAM budget:        %.2f GiB\n", b / 1073741824
}'

printf "Applied MemoryMax:    %s bytes\n" "$RAM_BUDGET"

echo
echo "DISK"
echo "------------------------------------------"
echo "Policy: MIN(20% of storage, 50 GiB)"
echo "Disk quota enforcement: NOT CONFIGURED"
echo "Note: Shared backing targets with identical (type, total, avail) are deduplicated."

declare -A SEEN_TARGETS=()

while read -r NAME TYPE _STATUS TOTAL USED AVAIL _PCT; do
    [[ -n "${NAME:-}" && "$NAME" != "Name" ]] || continue
    [[ "${TOTAL:-0}" =~ ^[0-9]+([.][0-9]+)?$ ]] || continue

    TOTAL_INT=$(awk -v t="$TOTAL" 'BEGIN {printf "%.0f", t * 1024}')
    USED_INT=$(awk -v u="${USED:-0}" 'BEGIN {printf "%.0f", u * 1024}')
    AVAIL_INT=$(awk -v a="${AVAIL:-0}" 'BEGIN {printf "%.0f", a * 1024}')

    (( TOTAL_INT > 0 )) || continue

    TARGET_KEY="${TYPE}:${TOTAL_INT}:${AVAIL_INT}"
    if [[ -n "${SEEN_TARGETS[$TARGET_KEY]:-}" ]]; then
        echo
        echo "Storage: $NAME ($TYPE) -> skipped (shares backing capacity with ${SEEN_TARGETS[$TARGET_KEY]})"
        continue
    fi
    SEEN_TARGETS["$TARGET_KEY"]="$NAME"

    DISK_RESERVE_INT=$(awk -v t="$TOTAL_INT" -v f="$((50 * GIB))" '
    BEGIN {
        p = t * 0.20
        r = (p < f ? p : f)
        printf "%.0f", r
    }')

    DISK_BUDGET_INT=$((TOTAL_INT - DISK_RESERVE_INT))
    DISK_REMAINING_INT=$((DISK_BUDGET_INT - USED_INT))

    (( DISK_REMAINING_INT < 0 )) && DISK_REMAINING_INT=0

    echo
    echo "Storage: $NAME ($TYPE)"

    awk -v t="$TOTAL_INT" \
        -v u="$USED_INT" \
        -v r="$DISK_RESERVE_INT" \
        -v b="$DISK_BUDGET_INT" \
        -v a="$DISK_REMAINING_INT" '
    BEGIN {
        printf "Total capacity:       %.2f GiB\n", t / 1073741824
        printf "Currently used:       %.2f GiB\n", u / 1073741824
        printf "Reserved capacity:    %.2f GiB\n", r / 1073741824
        printf "VM capacity budget:   %.2f GiB\n", b / 1073741824
        printf "Additional capacity:  %.2f GiB\n", a / 1073741824
    }'

done <<< "$DISK_DATA"

# ----------------------------------------------------------
# 8. VERIFY APPLIED SETTINGS
# ----------------------------------------------------------

RUNNING_COUNT=$(printf '%s\n' "$RUNNING_VMS" | awk 'NF {c++} END {print c+0}')

echo
echo "=========================================================="
echo " VERIFICATION"
echo "=========================================================="

systemctl show "$SLICE" \
    -p ControlGroup \
    -p CPUAccounting \
    -p CPUQuotaPerSecUSec \
    -p MemoryAccounting \
    -p MemoryMax

echo
echo "Running VMs: $RUNNING_COUNT"
echo "Swap: NOT MODIFIED"
echo "Individual VM configurations: NOT MODIFIED"
echo "Guest operating systems: NOT MODIFIED"
echo "VM restart: NOT REQUIRED"
echo "To clear limits: systemctl set-property $SLICE CPUQuota= MemoryMax="

echo
echo "CPU and RAM aggregate limits have been applied."
echo "Disk reservation figures have been calculated only."
echo "=========================================================="
