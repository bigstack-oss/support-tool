#!/bin/bash
# Delete unwanted / unhealthy Octavia load balancers (cascade).
# Stuck LBs (PENDING_* / ERROR) are unlocked in the octavia DB first
# (provisioning_status -> ERROR, the handbook unstick), then deleted with
# `openstack loadbalancer delete --cascade`.
#
# Usage:
#   loadbalancer-delete.sh                  # list LBs, pick interactively
#   loadbalancer-delete.sh <lb_id> [...]    # delete given LBs
# Options:
#   -y   no confirmation prompt
#   -f   also unlock PENDING_* LBs updated < 5 min ago (may still be in flight)
#
# Run on a control node as root. The octavia tables are dumped to
# /root/octavia-lb-delete-<ts>.sql before any change.
set -uo pipefail
source /etc/admin-openrc.sh

YES=0; FORCE=0
while getopts "yf" o; do
    case $o in y) YES=1 ;; f) FORCE=1 ;; *) sed -n 2,14p "$0"; exit 1 ;; esac
done
shift $((OPTIND - 1))

UUID_RE='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
WAIT_SECS=600
MYSQL=$(command -v mariadb || command -v mysql)
MYSQLDUMP=$(command -v mariadb-dump || command -v mysqldump)
db() { "$MYSQL" -N -B octavia -e "$1"; }

# --- Precheck: worker must reach the ZooKeeper jobboard, else every delete re-sticks in PENDING_DELETE
if ! ss -tnp | grep ':2181 ' | grep -q 'octavia-worker' &&
    tail -n 300 /var/log/octavia/worker.log 2>/dev/null | grep -q 'JobboardUnavailable'; then
    echo "WARNING: octavia-worker has no ZooKeeper session and logs 'JobboardUnavailable'."
    echo "         Deletes will hang in PENDING_DELETE until the worker reconnects."
    # e.g. ZK restarted with older data: "Refusing session ... has seen zxid X our last zxid is Y" -> only a fresh client works
    read -r -p "Restart octavia-worker now? [y/N] " a
    [[ $a == [yY] ]] || { echo "Aborted: fix the worker first."; exit 1; }
    systemctl restart octavia-worker && sleep 15 && systemctl is-active octavia-worker || exit 1
fi

# --- Select LBs
if [ $# -eq 0 ]; then
    mapfile -t rows < <(db "SELECT lb.id, lb.provisioning_status, lb.operating_status,
            TIMESTAMPDIFF(MINUTE, COALESCE(lb.updated_at, lb.created_at), UTC_TIMESTAMP()),
            COALESCE(v.ip_address,'-'), lb.project_id, COALESCE(lb.name,'')
        FROM load_balancer lb LEFT JOIN vip v ON v.load_balancer_id = lb.id
        WHERE lb.provisioning_status <> 'DELETED' ORDER BY lb.name")
    [ ${#rows[@]} -eq 0 ] && { echo "No load balancers."; exit 0; }

    unhealthy=()
    printf "%-4s %-2s %-36s %-15s %-9s %-6s %-15s %s\n" No "" ID PROV OPER AGE_M VIP NAME
    for i in "${!rows[@]}"; do
        IFS=$'\t' read -r id prov oper age vip _proj name <<<"${rows[$i]}"
        mark=""
        if [ "$prov" != ACTIVE ] || [[ $oper =~ ^(ERROR|OFFLINE|DEGRADED)$ ]]; then
            mark="*"; unhealthy+=("$id")
        fi
        printf "%-4s %-2s %-36s %-15s %-9s %-6s %-15s %s\n" $((i + 1)) "$mark" "$id" "$prov" "$oper" "$age" "$vip" "$name"
    done
    echo "(* = unhealthy: provisioning != ACTIVE or operating in ERROR/OFFLINE/DEGRADED)"
    read -r -p "Delete which? numbers (e.g. 1 3 5), 'u' = all unhealthy, empty = abort: " sel
    targets=()
    if [ "$sel" = u ]; then
        targets=("${unhealthy[@]}")
    else
        for n in $sel; do
            [[ $n =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le ${#rows[@]} ] || { echo "Invalid selection: $n"; exit 1; }
            targets+=("$(cut -f1 <<<"${rows[$((n - 1))]}")")
        done
    fi
else
    targets=("$@")
fi
[ ${#targets[@]} -eq 0 ] && { echo "Nothing selected."; exit 0; }

# --- Validate (ids go into SQL) and show what will go
for id in "${targets[@]}"; do
    [[ $id =~ $UUID_RE ]] || { echo "Not a UUID: $id"; exit 1; }
    [ -n "$(db "SELECT id FROM load_balancer WHERE id='$id' AND provisioning_status<>'DELETED'")" ] ||
        { echo "LB not found or already DELETED: $id"; exit 1; }
done

echo
echo "Will CASCADE DELETE (listeners, pools, members, health monitors, L7, amphorae, VIP port):"
for id in "${targets[@]}"; do
    db "SELECT CONCAT_WS('  ', id, provisioning_status, name,
            CONCAT('listeners=', (SELECT COUNT(*) FROM listener WHERE load_balancer_id=lb.id)),
            CONCAT('pools=', (SELECT COUNT(*) FROM pool WHERE load_balancer_id=lb.id)),
            CONCAT('amphorae=', (SELECT COUNT(*) FROM amphora WHERE load_balancer_id=lb.id AND status<>'DELETED')))
        FROM load_balancer lb WHERE id='$id'" | sed 's/^/  /'
done
echo "Note: kube_service_* LBs are recreated by the K8s cloud-controller while the Service exists."
if [ $YES -eq 0 ]; then
    read -r -p "Type 'yes' to continue: " a
    [ "$a" = yes ] || { echo "Aborted."; exit 1; }
fi

# --- Backup
backup=/root/octavia-lb-delete-$(date +%Y%m%d-%H%M%S).sql
"$MYSQLDUMP" octavia load_balancer vip listener pool member health_monitor l7policy l7rule \
    amphora amphora_health >"$backup" || { echo "Backup failed, aborting."; exit 1; }
echo "Backup: $backup"

# --- Unlock + delete
started=()
for id in "${targets[@]}"; do
    IFS=$'\t' read -r prov age <<<"$(db "SELECT provisioning_status,
        TIMESTAMPDIFF(MINUTE, COALESCE(updated_at, created_at), UTC_TIMESTAMP())
        FROM load_balancer WHERE id='$id'")"

    if [[ $prov == PENDING_* ]]; then
        if [ "$age" -lt 5 ] && [ $FORCE -eq 0 ]; then
            echo "[$id] $prov updated ${age}m ago, may still be in flight. Skipped (use -f)."
            continue
        fi
    fi

    if [ "$prov" != ACTIVE ] && [ "$prov" != ERROR ]; then
        echo "[$id] $prov -> ERROR (DB override)"
    fi
    # Unlock LB and every child so the API accepts the cascade delete; clear failover lock on its amphorae.
    db "UPDATE load_balancer SET provisioning_status='ERROR' WHERE id='$id' AND provisioning_status NOT IN ('ACTIVE','ERROR');
        UPDATE listener SET provisioning_status='ERROR' WHERE load_balancer_id='$id' AND provisioning_status LIKE 'PENDING%';
        UPDATE pool SET provisioning_status='ERROR' WHERE load_balancer_id='$id' AND provisioning_status LIKE 'PENDING%';
        UPDATE member SET provisioning_status='ERROR' WHERE provisioning_status LIKE 'PENDING%'
            AND pool_id IN (SELECT id FROM pool WHERE load_balancer_id='$id');
        UPDATE health_monitor SET provisioning_status='ERROR' WHERE provisioning_status LIKE 'PENDING%'
            AND pool_id IN (SELECT id FROM pool WHERE load_balancer_id='$id');
        UPDATE l7policy SET provisioning_status='ERROR' WHERE provisioning_status LIKE 'PENDING%'
            AND listener_id IN (SELECT id FROM listener WHERE load_balancer_id='$id');
        UPDATE l7rule SET provisioning_status='ERROR' WHERE provisioning_status LIKE 'PENDING%'
            AND l7policy_id IN (SELECT p.id FROM l7policy p JOIN listener l ON p.listener_id=l.id WHERE l.load_balancer_id='$id');
        UPDATE amphora_health SET busy=0 WHERE amphora_id IN (SELECT id FROM amphora WHERE load_balancer_id='$id');" ||
        { echo "[$id] DB override failed. Skipped."; continue; }

    if openstack loadbalancer delete --cascade "$id"; then
        echo "[$id] cascade delete sent"
        started+=("$id")
    else
        echo "[$id] delete API call FAILED"
    fi
done

# --- Wait for DELETED
[ ${#started[@]} -eq 0 ] && { echo "No deletes sent."; exit 1; }
echo "Waiting up to ${WAIT_SECS}s for ${#started[@]} LB(s)..."
fail=0
for ((t = 0; t <= WAIT_SECS; t += 10)); do
    pending=()
    for id in "${started[@]}"; do
        s=$(db "SELECT provisioning_status FROM load_balancer WHERE id='$id'")
        [ "$s" = DELETED ] || [ -z "$s" ] || pending+=("$id:$s")
    done
    [ ${#pending[@]} -eq 0 ] && break
    # ERROR after delete = the worker ran and failed; stop waiting on those
    if ! printf '%s\n' "${pending[@]}" | grep -qv ':ERROR$'; then break; fi
    sleep 10
done

echo
echo "Result:"
for id in "${started[@]}"; do
    s=$(db "SELECT provisioning_status FROM load_balancer WHERE id='$id'")
    echo "  $id  ${s:-DELETED (purged)}"
    [ "$s" = DELETED ] || [ -z "$s" ] || fail=1
done
if [ $fail -ne 0 ]; then
    echo "Some LBs did not reach DELETED. Check: tail -n 100 /var/log/octavia/worker.log"
    echo "Re-run this script to retry (stuck LBs are unlocked again). Backup: $backup"
    exit 1
fi
exit 0
