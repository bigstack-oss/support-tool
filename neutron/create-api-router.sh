#!/usr/bin/env bash
# Run as root on a CubeCOS control node with admin openrc. Interactive (reads /dev/tty).
set -Eeuo pipefail
export LC_ALL=C

usage() {
    cat <<'EOF'
Usage: bash create-api-router.sh [--self-test]

Give a tenant subnet a separate "API" router that only carries traffic to the
CubeCOS API endpoints (the ak-cos API-Network pattern):

  subnet default gw          -> existing router (FIP / external plane, e.g. vlan91)
  host_route <API VIP>/32    -> API router (e.g. .254) -> gateway on the management net (e.g. public)

Only the listed /32s take the API router, so floating IPs on the default-gw
router keep a symmetric return path for every other client.

You pick: project, tenant network + subnet, API router (existing or new),
its external network, its interface IP, and the destinations. The script shows
the plan, asks once, then applies. Host routes are removed only if you say so.

After applying: running VMs pick up host routes on DHCP renew/reboot; Octavia
amphorae only on `openstack loadbalancer failover` (printed, not run).
EOF
}
die() { echo "STOP: $*" >&2; exit 1; }
info() { echo "==> $*"; }
trap 'echo "STOP: command failed at line $LINENO. Changes made so far are kept; see the plan above to undo." >&2' ERR

last_host() { python3 -c 'import ipaddress,sys; n=ipaddress.ip_network(sys.argv[1]); print(n.broadcast_address-1)' "$1"; }

# Plan host routes: IFACE_IP ROUTES_JSON DEST... -> lines "ADD|SKIP|REPLACE|BROAD <dest> <nexthop>"
plan_routes() {
    python3 -c '
import ipaddress, json, sys
ip, routes = sys.argv[1], json.loads(sys.argv[2] or "[]")
net = lambda s: ipaddress.ip_network(s, strict=False)
broad = set()
for d in map(net, sys.argv[3:]):
    same = [r for r in routes if net(r["destination"]) == d]
    if any(r["nexthop"] == ip for r in same):
        print("SKIP", d, ip)
    else:
        for r in same: print("REPLACE", d, r["nexthop"])
        print("ADD", d, ip)
    for r in routes:
        n = net(r["destination"])
        if n != d and n.supernet_of(d): broad.add((str(n), r["nexthop"]))
for n, h in sorted(broad): print("BROAD", n, h)' "$@"
}

self_test() {
    local r='[{"destination":"10.32.0.0/16","nexthop":"192.168.1.254"}]'
    [[ $(last_host 192.168.1.0/24) == 192.168.1.254 ]] || die "last_host"
    [[ $(plan_routes 192.168.1.254 "$r" 10.32.10.140/32) == $'ADD 10.32.10.140/32 192.168.1.254\nBROAD 10.32.0.0/16 192.168.1.254' ]] || die "add+broad"
    [[ $(plan_routes 192.168.1.254 '[{"destination":"10.32.10.140/32","nexthop":"192.168.1.254"}]' 10.32.10.140) == "SKIP 10.32.10.140/32 192.168.1.254" ]] || die "skip"
    [[ $(plan_routes 192.168.1.254 '[{"destination":"10.32.10.140/32","nexthop":"192.168.1.9"}]' 10.32.10.140/32) == $'REPLACE 10.32.10.140/32 192.168.1.9\nADD 10.32.10.140/32 192.168.1.254' ]] || die "replace"
    [[ $(plan_routes 192.168.1.254 "[]" 10.32.10.140/32) == "ADD 10.32.10.140/32 192.168.1.254" ]] || die "empty"
    echo "self-test OK"
}

case "${1:-}" in
    --self-test) self_test; exit 0 ;;
    -h|--help) usage; exit 0 ;;
    "") ;;
    *) usage; die "Unknown argument: $1" ;;
esac

ask() { local a; read -r -p "$1 [$2]: " a </dev/tty; echo "${a:-$2}"; }
confirm() { local a; read -r -p "$1 [y/N] " a </dev/tty; [[ $a == [yY] ]]; }
# stdin: lines "ID label..."; prints menu to stderr, echoes the chosen ID.
pick() {
    local lines i
    mapfile -t lines
    (( ${#lines[@]} )) || die "nothing to choose for: $1"
    echo "$1" >&2
    for i in "${!lines[@]}"; do printf '  %2d) %s\n' $((i + 1)) "${lines[i]#* }" >&2; done
    while read -r -p "  choice [1-${#lines[@]}]: " i </dev/tty; do
        [[ $i =~ ^[0-9]+$ ]] && (( i >= 1 && i <= ${#lines[@]} )) && { echo "${lines[i-1]%% *}"; return; }
    done
    die "no choice"
}
rname_of() { openstack router show "$1" -f value -c name; }
nname_of() { openstack network show "$1" -f value -c name; }
gw_net() { openstack router show "$1" -f json -c external_gateway_info | jq -r '.external_gateway_info.network_id // empty'; }
owner_router() { # SUBNET IP -> router id owning that IP, or empty
    local p; p=$(openstack port list --fixed-ip "subnet=$1,ip-address=$2" -f value -c ID | head -1)
    [[ -z $p ]] || openstack port show "$p" -f json -c device_id -c device_owner | jq -r 'select(.device_owner|test("router_interface")) .device_id'
}

[[ -n ${OS_AUTH_URL:-} ]] || source /etc/admin-openrc.sh
for c in openstack jq python3; do command -v "$c" >/dev/null || die "missing $c"; done

# ---- 1. project
f=$(ask "Project name filter (blank = all)" "")
proj=$(openstack project list -f value -c ID -c Name | sort -k2 | { grep -i -- "$f" || true; } | pick "Project:")
pname=$(openstack project show "$proj" -f value -c name)

# ---- 2. tenant network + subnet
net=$(openstack network list --project "$proj" --internal -f value -c ID -c Name | sort -k2 | pick "Tenant network to get the API route:")
subnet=$(openstack subnet list --network "$net" --ip-version 4 -f value -c ID -c Name -c Subnet | pick "Subnet:")
sn=$(openstack subnet show "$subnet" -f json)
cidr=$(jq -r .cidr <<<"$sn"); sgw=$(jq -r '.gateway_ip // empty' <<<"$sn"); routes=$(jq -c '.host_routes // []' <<<"$sn")
gw_rtr=$([[ -z $sgw ]] || owner_router "$subnet" "$sgw")
info "subnet $(jq -r .name <<<"$sn") $cidr, default gw $sgw$([[ -z $gw_rtr ]] || echo " = router $(rname_of "$gw_rtr") (ext $(nname_of "$(gw_net "$gw_rtr")" 2>/dev/null || echo none))")"
info "current host_routes: $(jq -r 'map("\(.destination) via \(.nexthop)")|join(", ")|if .=="" then "none" else . end' <<<"$routes")"

# ---- 3. API router
choice=$({ openstack router list --project "$proj" -f value -c ID -c Name | sort -k2; echo "NEW <create a new router>"; } | pick "API router:")
rtr="" rgw="" rname=""
if [[ $choice == NEW ]]; then
    rname=$(ask "New router name" "API-Network")
else
    rtr=$choice; rname=$(rname_of "$rtr"); rgw=$(gw_net "$rtr")
    [[ $rtr != "$gw_rtr" ]] || die "router $rname is the subnet's default gateway; the API router must be a different one"
fi

# ---- 4. external (management) network for the API router
if [[ -n $rgw ]]; then
    ext=$rgw; info "router $rname already has gateway on $(nname_of "$ext")"
else
    ext=$(openstack network list --external -f value -c ID -c Name | sort -k2 | pick "External (management) network for the API router gateway:")
fi
[[ -z $gw_rtr || $ext != "$(gw_net "$gw_rtr")" ]] || echo "WARN: same external network as the default gateway router; the API router changes nothing"

# ---- 5. interface IP on the subnet
iface_ip=""
[[ -z $rtr ]] || iface_ip=$(openstack port list --router "$rtr" --fixed-ip "subnet=$subnet" -f json | jq -r '.[0]["Fixed IP Addresses"][0].ip_address // empty' 2>/dev/null || true)
if [[ -n $iface_ip ]]; then
    info "router $rname already on the subnet at $iface_ip"; need_port=0
else
    iface_ip=$(ask "API router interface IP in $cidr" "$(last_host "$cidr")"); need_port=1
    python3 -c 'import ipaddress,sys; sys.exit(ipaddress.ip_address(sys.argv[1]) not in ipaddress.ip_network(sys.argv[2]))' "$iface_ip" "$cidr" || die "$iface_ip not in $cidr"
    [[ $iface_ip != "$sgw" ]] || die "$iface_ip is the subnet gateway"
    [[ -z $(openstack port list --fixed-ip "subnet=$subnet,ip-address=$iface_ip" -f value -c ID) ]] || die "$iface_ip already in use on the subnet"
fi

# ---- 6. destinations
vip=$(python3 -c 'import sys,urllib.parse; print(urllib.parse.urlparse(sys.argv[1]).hostname)' "$OS_AUTH_URL")
vip=$(getent ahostsv4 "$vip" | awk 'NR==1{print $1}')
read -r -a dests <<<"$(ask "Destinations via the API router (space-separated)" "${vip:+$vip/32}")"
(( ${#dests[@]} )) || die "no destinations"
python3 -c 'import ipaddress,sys; [ipaddress.ip_network(d, strict=False) for d in sys.argv[1:]]' "${dests[@]}" || die "bad destination"
mapfile -t plan < <(plan_routes "$iface_ip" "$routes" "${dests[@]}")

remove=()
for l in "${plan[@]}"; do
    read -r kind d h <<<"$l"
    case $kind in
        REPLACE) remove+=("$d $h") ;;
        BROAD)
            echo "WARN: host route $d via $h covers your destination. Replies to every address in $d leave via $h,"
            echo "      so floating IPs on the default-gw router stay unreachable from $d while it exists."
            confirm "      Remove host route $d via $h? (other VMs on this subnet may rely on it)" && remove+=("$d $h") ;;
    esac
done

# ---- plan + apply
echo
echo "Plan (project $pname):"
[[ -n $rtr ]] || echo "  - create router $rname"
[[ -n $rgw ]] || echo "  - set $rname external gateway: $(nname_of "$ext")"
(( ! need_port )) || echo "  - port $iface_ip on subnet $cidr, add to $rname"
for r in "${remove[@]}"; do echo "  - remove host route ${r% *} via ${r#* }"; done
for l in "${plan[@]}"; do read -r kind d h <<<"$l"; [[ $kind == ADD ]] && echo "  - add host route $d via $h"; [[ $kind == SKIP ]] && echo "  - (exists) $d via $h"; done
confirm "Apply?" || { echo "nothing changed"; exit 0; }

if [[ -z $rtr ]]; then rtr=$(openstack router create --project "$proj" -f value -c id "$rname"); info "router $rname $rtr"; fi
[[ -n $rgw ]] || openstack router set --external-gateway "$ext" "$rtr"
if (( need_port )); then
    port=$(openstack port create --project "$proj" --network "$net" --fixed-ip "subnet=$subnet,ip-address=$iface_ip" -f value -c id "$rname-$iface_ip")
    openstack router add port "$rtr" "$port"
    info "interface $iface_ip ($port) added"
fi
for r in "${remove[@]}"; do openstack subnet unset --host-route "destination=${r% *},gateway=${r#* }" "$subnet"; done
add=()
for l in "${plan[@]}"; do read -r kind d h <<<"$l"; [[ $kind == ADD ]] && add+=(--host-route "destination=$d,gateway=$h"); done
(( ${#add[@]} == 0 )) || openstack subnet set "${add[@]}" "$subnet"  # `subnet set` appends to existing routes

info "host_routes now: $(openstack subnet show "$subnet" -f json | jq -r '.host_routes|map("\(.destination) via \(.nexthop)")|join(", ")')"
echo
echo "Next:"
echo "  - VMs on $cidr get the new routes on DHCP renew or reboot (e.g. 'networkctl renew <if>' / 'dhclient -r; dhclient')."
for lb in $(openstack loadbalancer list --project "$proj" -f value -c id); do
    [[ $(openstack loadbalancer show "$lb" -f value -c vip_subnet_id) == "$subnet" ]] || continue
    echo "  - amphora keeps old routes until: openstack loadbalancer failover $lb   # $(openstack loadbalancer show "$lb" -f value -c name)"
done
echo "  - floating IPs for this subnet belong on $(if [[ -n $gw_rtr ]]; then nname_of "$(gw_net "$gw_rtr")"; else echo "the default-gw router's network"; fi)."
