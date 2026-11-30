#!/usr/bin/env bash
# Run as root on a CubeCOS control node (needs admin openrc, appctl, kubectl, jq, curl, python3).
set -Eeuo pipefail
export LC_ALL=C

usage() {
    cat <<'EOF'
Usage: bash fix-appfw-registry-ingress.sh [--check|--repair] [options]

App-Framework create hangs at
  "harbor: waiting for registry ingress https://<fw>.registry.cubecos.com/... to become reachable"
then times out (15 min) and the framework has no harbor/registry-details secret.

Causes checked, per framework (LB kube_service_<fw>_kube-system_ingress-lb):
  1. ingress LB not ACTIVE/ONLINE yet       -> known race, just wait (no repair)
  2. Designate <fw>.registry.cubecos.com != the LB floating IP
  3. asymmetric return path: the FIP lives on router A (e.g. vlan91), but the
     VIP subnet sends replies for this node's IP (host_route, e.g. 10.32.0.0/16
     via .254) through router B (e.g. public). Requests come in through A,
     replies leave through B and are dropped.

  --check            (default) read-only report
  --repair           fix 2 and 3: move the LB FIP to router B's external network
                     (old FIP is detached and kept, tagged RESERVED), patch
                     kube-system/ingress-lb loadBalancerIP + floating-network-id
                     annotation so OCCM keeps it, update the Designate record,
                     then wait for Harbor to answer 200.
Options:
  --framework NAME   only this framework (default: every ingress LB found)
  --fip ADDR         with --repair, address for the NEW FIP; must be free on router B's
                     external network (e.g. public 10.32.x), not the current FIP. Omit = auto.
  --yes              with --repair, do not ask for confirmation
  --self-test        run the routing-decision self-test and exit
  -h, --help         this help

Exit: 0 = healthy / repaired; 1 = stopped on error; 2 = problem found (check) or still unhealthy.
EOF
}
die() { echo "STOP: $*" >&2; exit 1; }
info() { echo "==> $*"; }
ok() { echo "    OK   $*"; }
bad() { echo "    FAIL $*"; }

ZONE=cubecos.com.
KC_SRC=/opt/appfw/kubeconfig

# Next hop the VIP subnet uses to reach SRC: longest matching host_route, else the subnet gateway.
nexthop_for() { # SRC GATEWAY_IP HOST_ROUTES_JSON
    python3 -c '
import ipaddress, json, sys
src = ipaddress.ip_address(sys.argv[1])
best = None
for r in json.loads(sys.argv[3] or "[]"):
    n = ipaddress.ip_network(r["destination"], strict=False)
    if src in n and (best is None or n.prefixlen > best[0].prefixlen):
        best = (n, r["nexthop"])
print(best[1] if best else sys.argv[2])' "$@"
}

self_test() {
    local r='[{"destination":"10.32.0.0/16","nexthop":"192.168.1.254"},{"destination":"10.32.10.0/24","nexthop":"192.168.1.9"}]'
    [[ $(nexthop_for 10.32.10.141 192.168.1.1 "$r") == 192.168.1.9 ]] || die "longest prefix"
    [[ $(nexthop_for 10.32.99.1 192.168.1.1 "$r") == 192.168.1.254 ]] || die "host route"
    [[ $(nexthop_for 10.91.0.5 192.168.1.1 "$r") == 192.168.1.1 ]] || die "default gw"
    [[ $(nexthop_for 10.91.0.5 192.168.1.1 "[]") == 192.168.1.1 ]] || die "no routes"
    echo "self-test OK"
}

mode=check only="" want_fip="" yes=0
while (( $# )); do
    case "$1" in
        --check) mode=check ;;
        --repair) mode=repair ;;
        --framework) shift; only="${1:-}"; [[ -n $only ]] || die "--framework needs a value" ;;
        --fip) shift; want_fip="${1:-}"; [[ -n $want_fip ]] || die "--fip needs a value" ;;
        --yes) yes=1 ;;
        --self-test) self_test; exit 0 ;;
        -h|--help) usage; exit 0 ;;
        *) usage; die "Unknown argument: $1" ;;
    esac
    shift
done

[[ -n ${OS_AUTH_URL:-} ]] || source /etc/admin-openrc.sh
for c in openstack jq curl python3 kubectl appctl; do command -v "$c" >/dev/null || die "missing $c"; done

TMP=$(mktemp -d); chmod 700 "$TMP"; trap 'rm -rf "$TMP"' EXIT
# appctl prints credentials in its spec line; keep only the table rows.
appctl list framework 2>/dev/null | awk '$1 ~ /^c-m-/ {print $1, $2}' >"$TMP/fw" || true
ZID=$(openstack zone list --all-projects -f value -c id -c name | awk -v z="$ZONE" '$2==z {print $1}')

if [[ -n $only ]]; then fws=("$only")
else mapfile -t fws < <(openstack loadbalancer list -f value -c name | sed -n 's/^kube_service_\(.*\)_kube-system_ingress-lb$/\1/p'); fi
(( ${#fws[@]} )) || die "no kube_service_*_kube-system_ingress-lb load balancer found"

router_at() { # SUBNET IP -> router id owning that IP on the subnet
    local p; p=$(openstack port list --fixed-ip "subnet=$1,ip-address=$2" -f value -c ID | head -1)
    [[ -n $p ]] && openstack port show "$p" -f value -c device_id
}
gw_net() { openstack router show "$1" -f json -c external_gateway_info | jq -r '.external_gateway_info.network_id // empty'; }
name_of() { openstack "$1" show "$2" -f value -c name 2>/dev/null || echo "$2"; }
probe() { curl -sk -m8 -o /dev/null -w '%{http_code}' --resolve "$1:443:$2" "https://$1/api/v2.0/systeminfo" || true; }

# Writes a kubeconfig for framework $1 (same Rancher token, cluster id swapped) and echoes its path.
fw_kubeconfig() {
    local cid kc="$TMP/kc-$1"
    cid=$(awk -v f="$1" '$2==f {print $1}' "$TMP/fw")
    [[ -n $cid && -r $KC_SRC ]] || return 1
    sed -E "s#(/k8s/clusters/)c-[a-z0-9-]+#\1$cid#" "$KC_SRC" >"$kc"
    KUBECONFIG=$kc kubectl get nodes --no-headers 2>/dev/null | grep -q "^$1-" || return 1
    echo "$kc"
}

rc=0
for fw in "${fws[@]}"; do
    host="$fw.registry.cubecos.com"
    info "framework $fw ($host)"
    lb=$(openstack loadbalancer list --name "kube_service_${fw}_kube-system_ingress-lb" -f value -c id | head -1)
    [[ -n $lb ]] || { bad "no ingress LB"; rc=2; continue; }
    openstack loadbalancer show "$lb" -f json >"$TMP/lb"
    read -r prov oper port subnet proj < <(jq -r '[.provisioning_status,.operating_status,.vip_port_id,.vip_subnet_id,.project_id]|@tsv' "$TMP/lb")
    if [[ $prov != ACTIVE || $oper != ONLINE ]]; then
        bad "LB $lb is $prov/$oper - Octavia still provisioning; wait (kb: appfw-registry-harbor-ingress-race)"; rc=2; continue
    fi
    ok "LB $lb ACTIVE/ONLINE, VIP $(jq -r .vip_address "$TMP/lb")"

    openstack floating ip list --port "$port" -f json >"$TMP/fip"
    fip_id=$(jq -r '.[0].ID // empty' "$TMP/fip")
    [[ -n $fip_id ]] || { bad "no floating IP on VIP port $port"; rc=2; continue; }
    fip=$(jq -r '.[0]["Floating IP Address"]' "$TMP/fip")
    read -r fip_net fip_router < <(openstack floating ip show "$fip_id" -f json | jq -r '[.floating_network_id,.router_id]|@tsv')
    ok "FIP $fip on $(name_of network "$fip_net") via router $(name_of router "$fip_router")"

    rec=$(openstack recordset show --all-projects "$ZID" "$host." -f value -c records 2>/dev/null | tr -d '\n' || true)
    dns_ok=1
    if [[ $rec == "$fip" ]]; then ok "Designate $host -> $rec"; else bad "Designate $host -> '${rec:-missing}', expected $fip"; dns_ok=0; fi

    src=$(ip -o route get "$fip" | sed -n 's/.* src \([0-9.]*\).*/\1/p')
    read -r gwip routes < <(openstack subnet show "$subnet" -f json | jq -c -r '[.gateway_ip, (.host_routes // [])]|"\(.[0]) \(.[1]|tojson)"')
    hop=$(nexthop_for "$src" "$gwip" "$routes")
    ret_router=$(router_at "$subnet" "$hop" || true)
    asym=0
    if [[ -z $ret_router ]]; then
        bad "replies to $src go via $hop, which is not a router port - check by hand"
    elif [[ $ret_router != "$fip_router" ]]; then
        target_net=$(gw_net "$ret_router")
        bad "asymmetric: request in via router $(name_of router "$fip_router"), reply to $src out via $hop = router $(name_of router "$ret_router") (gw $(name_of network "$target_net"))"
        asym=1
    else
        ok "reply path to $src uses the FIP router"
    fi

    code=$(probe "$host" "$fip")
    if [[ $code == 200 ]]; then ok "Harbor systeminfo via $fip -> 200"; else bad "Harbor systeminfo via $fip -> $code"; fi

    kc=$(fw_kubeconfig "$fw" || true)
    if [[ -n $kc ]]; then
        if KUBECONFIG=$kc kubectl -n harbor get secret registry-details >/dev/null 2>&1; then ok "harbor/registry-details present"
        else bad "harbor/registry-details missing - registry setup did not run"; fi
    else
        echo "    WARN no kubeconfig for $fw (appctl list / $KC_SRC) - cannot check the cluster side"
    fi

    if [[ $code == 200 && $dns_ok == 1 ]]; then
        [[ -z $kc ]] || KUBECONFIG=$kc kubectl -n harbor get secret registry-details >/dev/null 2>&1 || {
            echo "    NEXT ingress is fine now: re-run the framework create / enterprise install so appctl creates the registry project + registry-details"; rc=2; }
        continue
    fi
    rc=2
    [[ $mode == repair ]] || continue

    # ---------- repair ----------
    if (( asym )); then
        [[ -n $target_net ]] || { bad "router $(name_of router "$ret_router") has no external gateway; cannot repair"; continue; }
        [[ -n $kc ]] || { bad "need the $fw kubeconfig to keep OCCM in sync; not touching neutron"; continue; }
        if [[ -n $want_fip ]]; then  # validate before detaching anything
            cidrs=$(openstack subnet list --network "$target_net" -f value -c Subnet | tr '\n' ' ')
            python3 -c 'import ipaddress,sys; a=ipaddress.ip_address(sys.argv[1]); sys.exit(not any(a in ipaddress.ip_network(c) for c in sys.argv[2:]))' "$want_fip" $cidrs \
                || { bad "--fip $want_fip is not in $(name_of network "$target_net") ($cidrs); omit --fip or pick a free address there"; continue; }
            openstack floating ip show "$want_fip" >/dev/null 2>&1 && { bad "--fip $want_fip already exists as a floating IP"; continue; }
        fi
        echo
        echo "    Plan for $fw:"
        echo "      - detach FIP $fip ($fip_id), tag RESERVED, keep it"
        echo "      - create FIP ${want_fip:-<auto>} on $(name_of network "$target_net") in project $proj, attach to VIP port $port"
        echo "      - kube-system/ingress-lb: loadBalancerIP=<new>, loadbalancer.openstack.org/floating-network-id=$target_net"
        echo "      - Designate $host -> <new>"
        if (( ! yes )); then read -r -p "    Proceed? [y/N] " a; [[ $a == [yY] ]] || { echo "    skipped"; continue; }; fi
        openstack floating ip set --tag RESERVED "$fip_id"  # CMP cleanup job reaps untagged detached FIPs
        openstack floating ip unset --port "$fip_id"
        args=(--project "$proj" --tag RESERVED --port "$port" -f value -c floating_ip_address)
        [[ -z $want_fip ]] || args+=(--floating-ip-address "$want_fip")
        if ! new=$(openstack floating ip create "${args[@]}" "$target_net"); then
            openstack floating ip set --port "$port" "$fip_id"
            die "FIP create failed; old FIP $fip re-attached"
        fi
        info "new FIP $new attached"
        KUBECONFIG=$kc kubectl -n kube-system annotate svc ingress-lb --overwrite "loadbalancer.openstack.org/floating-network-id=$target_net"
        KUBECONFIG=$kc kubectl -n kube-system patch svc ingress-lb --type merge -p "{\"spec\":{\"loadBalancerIP\":\"$new\"}}"
        echo "    rollback: openstack floating ip delete $new; openstack floating ip set --port $port $fip_id;"
        echo "              kubectl -n kube-system patch svc ingress-lb (loadBalancerIP=$fip, floating-network-id=$fip_net); recordset -> $fip"
        fip=$new
    fi
    info "Designate $host -> $fip"
    openstack recordset set --all-projects --record "$fip" "$ZID" "$host." >/dev/null
    for _ in $(seq 24); do
        [[ $(probe "$host" "$fip") == 200 ]] && break
        sleep 5
    done
    if [[ $(probe "$host" "$fip") == 200 ]]; then
        ok "Harbor systeminfo via $fip -> 200"
        echo "    NEXT re-run the framework create / enterprise install so appctl creates the registry project + registry-details"
    else
        bad "Harbor still not answering via $fip after 120s"
    fi
done
exit "$rc"
