#!/usr/bin/env bash
# Fix ocf:pacemaker:remote nodes on CubeCOS. Each target is classified:
#   OK        resource Started + RemoteOnline        -> nothing to do
#   DISABLED  resource "Stopped (disabled)"          -> skipped (admin stopped it)
#   STOPPED   resource in CIB, not running           -> start pacemaker_remote, wait TCP/3121, pcs resource cleanup
#   MISSING   resource absent from CIB               -> re-register (hex_sdk pacemaker_remote_add / pcs resource create)
#
# Run as root on a quorate CubeCOS controller, preferably the DC.
# Requires: pcs, cibadmin, crm_mon, crm_node, corosync-quorumtool, ssh, timeout,
#           awk, grep, md5sum. Root SSH trust by hostname to every node.
#           cubectl + jq only for auto-detecting MISSING remotes.
set -Eeuo pipefail
export LC_ALL=C

usage() {
    cat <<'EOF'
Usage: bash fix-pacemaker-remote.sh [--check|--apply] [--sleep SEC] [--since TIME] [--ref NODE] [NODE ...]

  --check        Default. Read-only diagnosis; makes no changes.
  --apply        Fix each target one at a time (see classes in the header).
  --sleep SEC    Pause between fixed hosts (default 30).
  --since TIME   journalctl window for log forensics (default: today),
                 e.g. --since "2026-10-05 16:00".
  --ref NODE     Healthy remote used as the authkey reference
                 (default: first Started remote that is not a target).
  NODE           Remote resource ID == hostname. Default: auto-detect every
                 STOPPED remote resource plus every compute node (cubectl)
                 that has no remote resource in the CIB (MISSING).

Apply requires quorum and no maintenance/stop-all mode, checked before each
host. A target whose authkey differs from --ref is not touched. A failed
host is reported and the run continues with the next host.

Before --apply during an incident, consider pausing HaCluster auto-repair so it
does not stop remotes again while this runs (remove the flag afterwards):
  touch /etc/appliance/state/health_hacluster_check_disabled   # on every control

Exit: 0 = nothing to fix (check) / all targets fixed (apply);
      1 = stopped/error; 2 = check found targets to fix / apply left failures.
EOF
}
die() { echo "STOP: $*" >&2; exit 1; }
trap 'echo "STOP: command failed at line $LINENO. Earlier changes are retained; no rollback attempted." >&2' ERR

mode=check since=today ref="" sleep_s=30 nodes=()
while (( $# )); do
    case $1 in
        --check) mode=check ;;
        --apply) mode=apply ;;
        --sleep) sleep_s=${2:?--sleep needs a value}; shift ;;
        --since) since=${2:?--since needs a value}; shift ;;
        --ref)   ref=${2:?--ref needs a value}; shift ;;
        -h|--help) usage; exit 0 ;;
        -*) usage; die "Unknown option: $1" ;;
        *) nodes+=("$1") ;;
    esac
    shift
done
[[ $sleep_s =~ ^[0-9]+$ ]] || die "Invalid --sleep: $sleep_s"
for tool in pcs cibadmin crm_mon crm_node corosync-quorumtool ssh timeout awk grep md5sum; do
    command -v "$tool" >/dev/null || die "Missing command: $tool"
done
(( EUID == 0 )) || die 'Run as root on a controller.'

say()    { printf '\n=== %s ===\n' "$*"; }
try()    { "$@" 2>&1 || echo "(exit $?)"; }
remote() {
    local host=$1; shift
    timeout 30 ssh -n -o BatchMode=yes -o ConnectTimeout=8 "root@$host" "$@"
}
quorate()  { timeout 15 corosync-quorumtool -s >/dev/null 2>&1; }
maint_on() { timeout 30 pcs property config 2>/dev/null | grep -Eq '(maintenance-mode|stop-all-resources)=(true|yes|1)'; }
port_open(){ timeout 3 bash -c 'exec 3<>"/dev/tcp/$1/3121"' _ "$1" 2>/dev/null; }
in_cib()   { cibadmin --query --xpath "//primitive[@id='$1']" >/dev/null 2>&1; }
mon_xml()  { timeout 30 crm_mon -1 --output-as=xml 2>/dev/null || true; }
remote_online() { grep -Eq "<node name=\"$1\"[^>]*online=\"true\"[^>]*type=\"remote\"" <<<"$2"; }
res_started()   { grep -Eq "<resource id=\"$1\"[^>]*role=\"Started\"" <<<"$2"; }
online_count()  { grep -c '<node name="[^"]*"[^>]*online="true"' <<<"$1" || true; }
svc_state()     { remote "$1" 'systemctl is-active pacemaker_remote' 2>/dev/null || true; }
authkey_sum()   { remote "$1" 'md5sum /etc/pacemaker/authkey' 2>/dev/null | awk '{print $1}' || true; }

# pcs status line: "* ak-coscp01p (ocf:pacemaker:remote): Stopped [(disabled)]" / "... Started ak-cosct01p"
remote_lines()   { awk '$3=="(ocf:pacemaker:remote):"' <<<"$1"; }
stopped_remotes(){ remote_lines "$1" | awk '$4=="Stopped" && NF==4 {print $2}'; }
started_remotes(){ remote_lines "$1" | awk '$4=="Started" {print $2}'; }
classify() {   # classify NODE PCS_STATUS -> OK|DISABLED|STOPPED|MISSING
    local line
    in_cib "$1" || { echo MISSING; return; }
    line=$(remote_lines "$2" | awk -v n="$1" '$2==n')
    case $line in
        *"Stopped (disabled)"*) echo DISABLED ;;
        *Started*) remote_online "$1" "$(mon_xml)" && echo OK || echo STOPPED ;;
        *) echo STOPPED ;;
    esac
}

pcs_status=$(timeout 30 pcs status 2>/dev/null || true)
existing=$(cibadmin --query --xpath "//primitive[@class='ocf'][@provider='pacemaker'][@type='remote']" 2>/dev/null \
    | grep -o '<primitive id="[^"]*"' | cut -d'"' -f2 || true)

# Auto-detect targets: STOPPED resources + compute nodes with no remote resource.
if (( ! ${#nodes[@]} )); then
    mapfile -t nodes < <(stopped_remotes "$pcs_status")
    if command -v cubectl >/dev/null && command -v jq >/dev/null; then
        members=$(crm_node -l 2>/dev/null | awk '{print $2}')
        while read -r n; do
            [[ -z $n ]] && continue
            grep -Fxq "$n" <<<"$members" && continue      # corosync member (control), not a remote
            grep -Fxq "$n" <<<"$existing" && continue
            nodes+=("$n")
        done < <(timeout 20 cubectl node list -r compute -j 2>/dev/null | jq -r '.[].hostname' 2>/dev/null || true)
    else
        echo "NOTE: cubectl/jq not found; MISSING remotes not auto-detected (pass NODE names)."
    fi
fi
for n in "${nodes[@]}" ${ref:+"$ref"}; do
    [[ $n =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || die "Invalid node name: $n"
done
target_re=$(IFS='|'; echo "${nodes[*]:-^$}")

if [[ -z $ref ]]; then
    ref=$(started_remotes "$pcs_status" | grep -vxE "$target_re" | head -1 || true)
fi
ref_sum=""; [[ -n $ref ]] && ref_sum=$(authkey_sum "$ref")

declare -A CLASS
for n in "${nodes[@]}"; do CLASS[$n]=$(classify "$n" "$pcs_status"); done

# Does this CubeCOS build ship hex_sdk pacemaker_remote_add?
hex_has_remote_add() {
    local bin pkg found=""
    bin=$(command -v hex_sdk 2>/dev/null) || return 1
    found=$(grep -ls 'pacemaker_remote_add' "$bin" /usr/lib/hex_sdk/modules*/*.sh 2>/dev/null || true)
    if [[ -z $found ]] && pkg=$(rpm -qf "$bin" 2>/dev/null); then
        found=$(rpm -ql "$pkg" 2>/dev/null | xargs -r grep -ls 'pacemaker_remote_add' 2>/dev/null || true)
    fi
    [[ -n $found ]] && { echo "$found" | head -3; return 0; }
    return 1
}

# Parameters of the reference remote, so a pcs fallback matches it exactly.
ref_monitor_args() {
    local cfg interval timeout_
    cfg=$(pcs resource config "$ref" 2>/dev/null || true)
    interval=$(awk '/monitor:/ {m=1; next} m && /interval=/ {for(i=1;i<=NF;i++) if($i~/^interval=/) {sub(/interval=/,"",$i); print $i; exit}}' <<<"$cfg")
    timeout_=$(awk '/monitor:/ {m=1; next} m && /timeout=/ {for(i=1;i<=NF;i++) if($i~/^timeout=/) {sub(/timeout=/,"",$i); print $i; exit}}' <<<"$cfg")
    echo "op monitor interval=${interval:-60s} timeout=${timeout_:-30s}"
}

# ------------------------------------------------------------------ check
check() {
    local result=0 n st tcp sum ctl self c
    self=$(hostname -s)
    echo "Host: $(hostname)  Date: $(date)  Mode: $mode  Ref: ${ref:-<none>}"
    echo "Targets: ${nodes[*]:-<none>}"

    say "1. Cluster summary"
    printf '%s\n' "$pcs_status"
    try timeout 15 corosync-quorumtool -s
    try timeout 30 pcs property config | grep -Ei 'maintenance|stop-all|stonith' || true

    say "2. Target classification"
    if (( ! ${#nodes[@]} )); then echo "No STOPPED or MISSING remotes found. Nothing to fix."; return 0; fi
    for n in "${nodes[@]}"; do
        c=${CLASS[$n]}
        printf '%-20s %s\n' "$n" "$c"
        [[ $c == STOPPED || $c == MISSING ]] && result=2
    done

    say "3. Target readiness (service, TCP/3121, authkey vs ${ref:-<none>}=${ref_sum:-?})"
    for n in "${nodes[@]}"; do
        st=$(svc_state "$n"); [[ -n $st ]] || st=unreachable
        tcp=closed; port_open "$n" && tcp=open
        sum=$(authkey_sum "$n")
        printf '%-20s %-9s pacemaker_remote=%-12s TCP/3121=%-7s authkey=%s\n' "$n" "${CLASS[$n]}" "$st" "$tcp" \
            "$( [[ -z $sum ]] && echo MISSING || { [[ $sum == "$ref_sum" ]] && echo match || echo MISMATCH; } )"
    done

    say "4. Failcounts / leftover references to targets"
    try timeout 30 pcs resource failcount show --full | grep -E "$target_re" || echo "(no failcounts for targets)"
    try timeout 30 pcs constraint --full | grep -E "$target_re" || echo "(no constraints)"

    say "5. Logs on $self since '$since'"
    try grep -E "$target_re" /var/log/pacemaker/pacemaker.log 2>/dev/null \
        | grep -iE 'cib|delete|remove|Diff|--|refused' | tail -40 || true
    try journalctl --since "$since" --no-pager 2>/dev/null \
        | grep -iE 'pacemaker_remote_(add|del|remove)|cluster_map_update|Stopping Pacemaker|Starting Pacemaker' | tail -40 || true

    say "6. Other controllers since '$since' (CIB changes, HaCluster auto-repair)"
    for ctl in $(crm_node -l 2>/dev/null | awk '{print $2}'); do
        [[ $ctl == "$self" || $ctl == "$(hostname)" ]] && continue
        echo "--- $ctl"
        remote "$ctl" "journalctl --since '$since' --no-pager | grep -E 'pcs |crm_|cibadmin|hex_sdk pacemaker|cubectl|Stopping Pacemaker|Starting Pacemaker' | tail -30; \
                       echo '- health_hacluster count:'; cat /tmp/health_hacluster_error.count 2>/dev/null || echo none; \
                       echo '- bash_history:'; grep -E 'pcs |crm |cibadmin|hex_sdk|cubectl' /root/.bash_history | tail -20" \
            2>&1 || echo "(unreachable)"
    done

    say "7. Registration method (MISSING targets)"
    if hex_has_remote_add; then echo "hex_sdk pacemaker_remote_add: available (above)"
    else echo "hex_sdk pacemaker_remote_add: NOT found; apply will use: pcs resource create <n> ocf:pacemaker:remote server=<n> $(ref_monitor_args)"; fi

    say "Result"
    (( result == 0 )) && echo "No STOPPED/MISSING targets." || echo "Targets to fix found; re-run with --apply. result=$result"
    return "$result"
}

# ------------------------------------------------------------------ apply
precheck_key() {
    local n=$1 sum
    [[ -n $ref_sum ]] || die "No reference authkey (ref=${ref:-none}); pass --ref <healthy remote>."
    sum=$(authkey_sum "$n")
    [[ -n $sum ]] || die "$n: /etc/pacemaker/authkey missing; copy it from $ref first."
    [[ $sum == "$ref_sum" ]] || die "$n: authkey differs from $ref; fix before starting."
}
start_and_listen() {
    local n=$1 st
    st=$(svc_state "$n")
    case $st in
        active) ;;
        inactive|failed) echo "Starting pacemaker_remote on $n"; remote "$n" 'systemctl start pacemaker_remote' ;;
        *) die "$n: cannot inspect pacemaker_remote over SSH (state='$st')." ;;
    esac
    # cleanup while 3121 is closed only records another start failure
    for ((i=0; i<10; i++)); do port_open "$n" && break; sleep 2; done
    port_open "$n" || die "$n: TCP/3121 still closed."
    remote "$n" 'systemctl is-active --quiet pacemaker_remote' || die "$n: pacemaker_remote did not stay active."
}
wait_online() {   # wait_online NODE MAX_SEC CLEANUP_AT_SEC
    local n=$1 max=$2 at=$3 waited=0 cleaned=false xml
    while (( waited < max )); do
        xml=$(mon_xml)
        if remote_online "$n" "$xml" && res_started "$n" "$xml"; then
            echo "$n: RemoteOnline and Started after ${waited}s"; return 0
        fi
        if (( waited >= at )) && [[ $cleaned == false ]]; then
            echo "$n not online after ${waited}s; scoped cleanup"; timeout 60 pcs resource cleanup "$n"; cleaned=true
        fi
        sleep 5; waited=$((waited+5))
    done
    die "$n did not come online within ${max}s."
}

fix_stopped() {
    local n=$1
    say "Fixing STOPPED $n"
    precheck_key "$n"
    start_and_listen "$n"
    timeout 60 pcs resource cleanup "$n"
    wait_online "$n" 90 60
}

fix_missing() {
    local n=$1 before_online use_hex=$2
    say "Restoring MISSING $n"
    in_cib "$n" && { echo "$n already in CIB now; skipping."; return 0; }
    precheck_key "$n"
    start_and_listen "$n"
    before_online=$(online_count "$(mon_xml)")
    if [[ $use_hex == true ]]; then
        echo "Running: hex_sdk pacemaker_remote_add $n"
        hex_sdk pacemaker_remote_add "$n"
    else
        echo "Running: pcs resource create $n ocf:pacemaker:remote server=$n $(ref_monitor_args)"
        # shellcheck disable=SC2046  # word-split op args on purpose
        pcs resource create "$n" ocf:pacemaker:remote server="$n" $(ref_monitor_args)
    fi
    sleep 3
    in_cib "$n" || die "$n: resource still not in CIB after add; inspect manually."
    wait_online "$n" 180 120
    (( $(online_count "$(mon_xml)") > before_online )) || die "Online node count did not increase; another node may have dropped."
}

if [[ $mode == check ]]; then
    rc=0; check || rc=$?
    echo; echo "Check complete; no changes made."
    exit "$rc"
fi

quorate || die 'Controller does not have quorum.'
maint_on && die 'Cluster maintenance or stop-all mode is enabled.'
(( ${#nodes[@]} )) || { echo "No STOPPED or MISSING remotes found. Nothing to fix."; exit 0; }
use_hex=false
for n in "${nodes[@]}"; do [[ ${CLASS[$n]} == MISSING ]] && hex_has_remote_add >/dev/null && use_hex=true && break; done
echo "Targets: $(for n in "${nodes[@]}"; do printf '%s=%s ' "$n" "${CLASS[$n]}"; done)"
echo "Reference: ${ref:-<none>}  Sleep between hosts: ${sleep_s}s"

declare -A RESULT
acted=0 fails=0
for n in "${nodes[@]}"; do
    case ${CLASS[$n]} in
        OK)       RESULT[$n]="ok (nothing to do)"; continue ;;
        DISABLED) RESULT[$n]="skipped: disabled"; continue ;;
    esac
    # abort the whole run, not just this host, if the cluster itself is unsafe
    quorate || die "Controller lost quorum before $n."
    maint_on && die "Maintenance or stop-all mode enabled before $n."
    (( acted++ )) && { echo "sleep ${sleep_s}s"; sleep "$sleep_s"; }
    # subshell: a per-host die stops only this host; set -e stays active inside
    set +e
    ( set -e; if [[ ${CLASS[$n]} == STOPPED ]]; then fix_stopped "$n"; else fix_missing "$n" "$use_hex"; fi )
    rc=$?
    set -e
    if (( rc == 0 )); then RESULT[$n]="fixed (${CLASS[$n]})"; else RESULT[$n]="FAILED (${CLASS[$n]})"; fails=$((fails+1)); fi
done

say "Final state"
timeout 30 pcs status || true
timeout 30 pcs resource failcount show --full || true
say "Summary"
xml=$(mon_xml)
printf '%-20s %-22s %s\n' NODE RESULT NOW
for n in "${nodes[@]}"; do
    now=offline; remote_online "$n" "$xml" && res_started "$n" "$xml" && now=online
    printf '%-20s %-22s %s\n' "$n" "${RESULT[$n]}" "$now"
done
echo
echo "Follow-ups, not changed by this script:"
echo " - Remove /etc/appliance/state/health_hacluster_check_disabled on controls if you set it."
echo " - If remotes stop/disappear again, read --check sections 5-6 (HaCluster auto-repair restart waves)."
echo " - Check ovndb_servers is not placed on remotes (pcs constraint --full | grep ovndb)."
(( fails == 0 )) || exit 2
exit 0
