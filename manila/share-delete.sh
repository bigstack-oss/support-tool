#!/bin/bash
# Delete unwanted / unhealthy Manila shares (cascade), then empty / broken share servers.
# Per share: force-delete its snapshots, then force-delete the share (any state;
# driver errors are ignored by Manila in force mode). Afterwards offers to delete
# share servers that have no shares left or are not 'active' (generic driver:
# removes the service VM, its ports and volumes).
#
# Usage:
#   share-delete.sh                 # list shares, pick interactively, then servers
#   share-delete.sh <share_id> ...  # delete given shares, then offer servers
# Options:
#   -y   no confirmation prompts (share servers are still only offered, never auto-picked)
#
# Run on a control node as root.
set -uo pipefail
source /etc/admin-openrc.sh

YES=0
while getopts "y" o; do
    case $o in y) YES=1 ;; *) sed -n 2,14p "$0"; exit 1 ;; esac
done
shift $((OPTIND - 1))

UUID_RE='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
WAIT_SECS=600

confirm() {
    [ $YES -eq 1 ] && return 0
    read -r -p "$1 Type 'yes' to continue: " a
    [ "$a" = yes ]
}

# Prints status, or GONE when the object no longer exists. $1 = share | share server | share snapshot
status_of() {
    local out
    out=$(openstack $1 show "$2" -c status -f value 2>&1)
    if [[ $out == *"with a name or ID of"* ]]; then echo GONE; else echo "$out"; fi
}

# Wait until every id in "${@:3}" is GONE or in error state ($2). $1 = object type.
wait_gone() {
    local type=$1 errstate=$2; shift 2
    local t id s left
    for ((t = 0; t <= WAIT_SECS; t += 10)); do
        left=0
        for id in "$@"; do
            s=$(status_of "$type" "$id")
            [ "$s" = GONE ] || [ "$s" = "$errstate" ] || left=1
        done
        [ $left -eq 0 ] && break
        sleep 10
    done
    for id in "$@"; do echo "  $id  $(status_of "$type" "$id")"; done
}

# --- Precheck: force-delete is executed by manila-share; if it is down, deletes stay in 'deleting'
down=$(openstack share service list -f json | jq -r '.[] | select(.Binary=="manila-share" and (.State!="up" or .Status!="enabled")) | .Host')
if [ -n "$down" ]; then
    echo "WARNING: manila-share not up/enabled on: $down"
    echo "         Shares on those hosts will hang in 'deleting'. Fix: systemctl status openstack-manila-share; tail /var/log/manila/share.log"
    read -r -p "Continue anyway? [y/N] " a
    [[ $a == [yY] ]] || exit 1
fi

# --- Select shares
targets=()
if [ $# -eq 0 ]; then
    shares=$(openstack share list --all-projects --long -f json) || { echo "Failed to list shares."; exit 1; }
    mapfile -t rows < <(jq -r 'sort_by(.Name) | .[] | [.ID, .Status, (.Size|tostring), ."Share Protocol", ."Project ID", (.Name // "")] | @tsv' <<<"$shares")
    unhealthy=()
    if [ ${#rows[@]} -eq 0 ]; then
        echo "No shares."
    else
        printf "%-4s %-2s %-36s %-16s %-5s %-6s %-32s %s\n" No "" ID STATUS GB PROTO PROJECT NAME
        for i in "${!rows[@]}"; do
            IFS=$'\t' read -r id st size proto proj name <<<"${rows[$i]}"
            mark=""; [ "$st" != available ] && { mark="*"; unhealthy+=("$id"); }
            printf "%-4s %-2s %-36s %-16s %-5s %-6s %-32s %s\n" $((i + 1)) "$mark" "$id" "$st" "$size" "$proto" "$proj" "$name"
        done
        echo "(* = unhealthy: status != available)"
        read -r -p "Delete which shares? numbers (e.g. 1 3), 'u' = all unhealthy, empty = none (go to share servers): " sel
        if [ "$sel" = u ]; then
            targets=("${unhealthy[@]}")
        else
            for n in $sel; do
                [[ $n =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le ${#rows[@]} ] || { echo "Invalid selection: $n"; exit 1; }
                targets+=("$(cut -f1 <<<"${rows[$((n - 1))]}")")
            done
        fi
    fi
else
    targets=("$@")
fi

# --- Delete shares
if [ ${#targets[@]} -gt 0 ]; then
    declare -A snaps_of group_of
    echo
    echo "Will FORCE DELETE these shares (data is lost) with their snapshots and access rules:"
    for id in "${targets[@]}"; do
        [[ $id =~ $UUID_RE ]] || { echo "Not a UUID: $id"; exit 1; }
        info=$(openstack share show "$id" -f json 2>&1) || { echo "Share not found: $id"; exit 1; }
        if [ "$(jq -r .has_replicas <<<"$info")" = true ]; then
            echo "Share $id has replicas; delete them first (openstack share replica list --share $id)."; exit 1
        fi
        group_of[$id]=$(jq -r '.share_group_id // empty' <<<"$info")
        snaps_of[$id]=$(openstack share snapshot list --all-projects --share "$id" -f value -c ID | tr '\n' ' ')
        jq -r --arg snaps "$(wc -w <<<"${snaps_of[$id]}")" \
            '"  \(.id)  \(.status)  \(.name // "")  project=\(.project_id)  server=\(.share_server_id // "-")  snapshots=\($snaps)"' <<<"$info"
    done
    confirm "" || { echo "Aborted."; exit 1; }

    all_snaps=()
    for id in "${targets[@]}"; do
        for s in ${snaps_of[$id]}; do
            openstack share snapshot delete --force "$s" && all_snaps+=("$s")
        done
    done
    if [ ${#all_snaps[@]} -gt 0 ]; then
        echo "Waiting for ${#all_snaps[@]} snapshot(s)..."
        wait_gone "share snapshot" error_deleting "${all_snaps[@]}"
    fi

    sent=()
    for id in "${targets[@]}"; do
        # A share with snapshots left is refused by the API even with --force
        if openstack share delete --force ${group_of[$id]:+--share-group "${group_of[$id]}"} "$id"; then
            echo "[$id] force delete sent"; sent+=("$id")
        else
            echo "[$id] delete FAILED"
        fi
    done
    if [ ${#sent[@]} -gt 0 ]; then
        echo "Waiting up to ${WAIT_SECS}s for ${#sent[@]} share(s)..."
        wait_gone share error_deleting "${sent[@]}"
    fi
fi

# --- Share servers: empty or not active
servers=$(openstack share server list -f json) || { echo "Failed to list share servers."; exit 1; }
mapfile -t srows < <(jq -r '.[] | [.ID, .Status, .Host, (."Share Network ID" // "-"), ."Project ID"] | @tsv' <<<"$servers")
cand=()
for r in "${srows[@]}"; do
    IFS=$'\t' read -r sid st host net proj <<<"$r"
    n=$(openstack share list --all-projects --share-server "$sid" -f value -c ID | wc -l)
    [ "$n" -eq 0 ] || [ "$st" != active ] && cand+=("$sid	$st	$n	$host	$net	$proj")
done
echo
if [ ${#cand[@]} -eq 0 ]; then
    echo "No empty or unhealthy share servers."
    exit 0
fi
printf "%-4s %-36s %-14s %-6s %-20s %-36s %s\n" No ID STATUS SHARES HOST SHARE_NETWORK PROJECT
for i in "${!cand[@]}"; do
    IFS=$'\t' read -r sid st n host net proj <<<"${cand[$i]}"
    printf "%-4s %-36s %-14s %-6s %-20s %-36s %s\n" $((i + 1)) "$sid" "$st" "$n" "$host" "$net" "$proj"
done
read -r -p "Delete which share servers? numbers, 'a' = all with 0 shares, empty = none: " sel
pick=()
for i in "${!cand[@]}"; do
    IFS=$'\t' read -r sid st n _ <<<"${cand[$i]}"
    if [ "$sel" = a ]; then
        [ "$n" -eq 0 ] && pick+=("$sid|$st")
    elif [[ " $sel " == *" $((i + 1)) "* ]]; then
        [ "$n" -eq 0 ] || { echo "Server $sid still has $n share(s); delete them first."; exit 1; }
        pick+=("$sid|$st")
    fi
done
[ ${#pick[@]} -eq 0 ] && { echo "No share servers selected."; exit 0; }
confirm "Will delete ${#pick[@]} share server(s) (service VM, ports, volumes)." || { echo "Aborted."; exit 1; }

sent=()
for p in "${pick[@]}"; do
    sid=${p%|*}; st=${p#*|}
    # API only deletes servers in active/error/inactive-like states; unstick transitional ones
    if [[ ! $st =~ ^(active|error|inactive)$ ]]; then
        echo "[$sid] $st -> error"
        openstack share server set --status error "$sid" || { echo "[$sid] reset FAILED"; continue; }
    fi
    if openstack share server delete "$sid"; then
        echo "[$sid] delete sent"; sent+=("$sid")
    else
        echo "[$sid] delete FAILED"
    fi
done
if [ ${#sent[@]} -gt 0 ]; then
    echo "Waiting up to ${WAIT_SECS}s for ${#sent[@]} share server(s)..."
    wait_gone "share server" error "${sent[@]}"
fi
echo "Anything not GONE: check /var/log/manila/share.log and re-run."
