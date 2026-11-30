#!/usr/bin/env bash
# Clone an OpenStack server:
#   instance snapshot -> root/data volumes -> rbd flatten -> [transfer volumes to target project]
#   -> new server (same flavor, AZ, security groups, keypair, networks or chosen ones)
#   -> attach data volumes -> delete snapshot.
# Run on a CubeCOS controller (needs openstack, jq, rbd) after sourcing the admin RC file.
# Usage: clone-server.sh            interactive clone
#        clone-server.sh --self-test check the jq parsers only
set -euo pipefail

LOGFILE=/var/log/support-clone-server.log
WAIT_SECONDS=${WAIT_SECONDS:-3600}

log()  { local now; now=$(date '+%F %T'); printf '\033[32m[INFO]\033[0m  %s %s\n' "$now" "$*"; printf '%s [INFO] %s\n' "$now" "$*" >>"$LOGFILE" 2>/dev/null || true; }
warn() { local now; now=$(date '+%F %T'); printf '\033[33m[WARN]\033[0m  %s %s\n' "$now" "$*" >&2; printf '%s [WARN] %s\n' "$now" "$*" >>"$LOGFILE" 2>/dev/null || true; }
fail() { local now; now=$(date '+%F %T'); printf '\033[31m[ERROR]\033[0m %s %s\n' "$now" "$*" >&2; printf '%s [ERROR] %s\n' "$now" "$*" >>"$LOGFILE" 2>/dev/null || true; exit 1; }

# flavor is "name (id)" before microversion 2.47 and an embedded object after it
JQ_FLAVOR='.flavor | if type == "object" then .original_name else ((try capture("\\((?<id>[^()]+)\\)$").id) // .) end'
# volume-backed snapshot image -> "snapshot_id|size|device|boot_index", root first, then by device
JQ_BDM='(.properties.block_device_mapping // .block_device_mapping // "[]")
  | (if type == "string" then fromjson else . end)
  | map(select(.source_type == "snapshot"))
  | sort_by([(if (.boot_index | tostring) == "0" then 0 else 1 end), (.device_name // "")])
  | .[] | "\(.snapshot_id)|\(.volume_size // "")|\(.device_name // "")|\(.boot_index // -1)"'
# root volume size (GiB) for an image-backed snapshot
JQ_IMG_GB='[(.min_disk // 0), (((.size // 0) + 1073741823) / 1073741824 | floor)] | max'
# target projects ($src = source project id, $d = {domain_id: name}): no service, no heat domain, source first
JQ_PROJECTS='map(select(.Name != "service" and $d[."Domain ID"] != "heat"))
  | sort_by(.ID != $src) | .[]
  | "\(.ID)|\(.Name) [\($d[."Domain ID"] // "?")]\(if .ID == $src then " (source)" else "" end)"'

self_test() {
    local out
    out=$(jq -r "$JQ_FLAVOR" <<<'{"flavor":"m1.small (abc-123)"}'); [[ $out == abc-123 ]] || fail "flavor string: $out"
    out=$(jq -r "$JQ_FLAVOR" <<<'{"flavor":{"original_name":"m1.small"}}'); [[ $out == m1.small ]] || fail "flavor object: $out"
    out=$(jq -r "$JQ_FLAVOR" <<<'{"flavor":"m1.small"}'); [[ $out == m1.small ]] || fail "flavor plain: $out"
    out=$(jq -r "$JQ_BDM" <<<'{"properties":{"block_device_mapping":"[{\"source_type\":\"snapshot\",\"snapshot_id\":\"s2\",\"device_name\":\"/dev/vdb\",\"volume_size\":5,\"boot_index\":null},{\"source_type\":\"blank\"},{\"source_type\":\"snapshot\",\"snapshot_id\":\"s1\",\"device_name\":\"/dev/vda\",\"volume_size\":20,\"boot_index\":0}]"}}' | paste -sd' ' -)
    [[ $out == 's1|20|/dev/vda|0 s2|5|/dev/vdb|-1' ]] || fail "bdm: $out"
    out=$(jq "$JQ_IMG_GB" <<<'{"min_disk":20,"size":1073741825}'); [[ $out == 20 ]] || fail "img gb min_disk: $out"
    out=$(jq "$JQ_IMG_GB" <<<'{"min_disk":0,"size":1073741825}'); [[ $out == 2 ]] || fail "img gb size: $out"
    out=$(jq -r --arg src s --argjson d '{"d1":"Default","d2":"heat"}' "$JQ_PROJECTS" \
        <<<'[{"ID":"a","Name":"x","Domain ID":"d1"},{"ID":"b","Name":"service","Domain ID":"d1"},{"ID":"c","Name":"y","Domain ID":"d2"},{"ID":"s","Name":"src","Domain ID":"d1"}]' | paste -sd';' -)
    [[ $out == 's|src [Default] (source);a|x [Default]' ]] || fail "projects: $out"
    echo 'self-test OK'
}
if [[ ${1:-} == --self-test ]]; then self_test; exit 0; fi

# pick <label> <"id|name" lines> [default number] -> sets PICK_ID / PICK_NAME; auto-selects a single option
pick() {
    local label=$1 n i
    local -a lines
    mapfile -t lines < <(grep -v '^$' <<<"$2" || true)
    ((${#lines[@]})) || fail "No $label found."
    if ((${#lines[@]} == 1)); then
        n=1
        log "Only one $label available; selecting it automatically."
    else
        printf 'Available %ss:\n' "$label"
        for i in "${!lines[@]}"; do printf '%2d. %s (%s)\n' "$((i + 1))" "${lines[i]#*|}" "${lines[i]%%|*}"; done
        while :; do
            read -r -p "Select $label number${3:+ [Enter = $3]}: " n || fail 'No input.'
            [[ -z $n && -n ${3:-} ]] && n=$3
            [[ $n =~ ^[0-9]+$ ]] && ((n >= 1 && n <= ${#lines[@]})) && break
            echo 'Invalid selection.'
        done
    fi
    PICK_ID=${lines[n - 1]%%|*}
    PICK_NAME=${lines[n - 1]#*|}
    log "$label → $PICK_NAME ($PICK_ID)"
}

# wait_status "<resource words>" <id> <wanted status>
wait_status() {
    local s i
    for ((i = 0; i < WAIT_SECONDS; i += 5)); do
        s=$(openstack $1 show "$2" -f value -c status) || fail "Cannot read status of $1 $2."
        if [[ ${s,,} == "${3,,}" ]]; then return 0; fi
        if [[ ${s,,} == error* ]]; then fail "$1 $2 went to $s."; fi
        sleep 5
    done
    fail "Timeout waiting for $1 $2 to become $3 (last: $s)."
}

# wait_deleted "<resource words>" <id>; returns 1 (with a warning) if it does not go away
wait_deleted() {
    local s i
    for ((i = 0; i < WAIT_SECONDS; i += 5)); do
        s=$(openstack $1 show "$2" -f value -c status 2>/dev/null) || return 0
        if [[ ${s,,} == error* ]]; then warn "$1 $2 is $s."; return 1; fi
        sleep 5
    done
    warn "Timeout waiting for $1 $2 to be deleted."
    return 1
}

# flatten <volume_id>: detach the new volume from its RBD parent so the snapshot can be deleted
FLATTEN_SKIPPED=0
flatten() {
    local vid=$1 host pool info
    host=$(openstack volume show "$vid" -f value -c os-vol-host-attr:host)
    if [[ $host == cube@ceph#ceph ]]; then pool=cinder-volumes; else pool=${host#*#}; fi
    if ! info=$(rbd info "$pool/volume-$vid" 2>/dev/null); then
        warn "volume-$vid not found in RBD pool '$pool' (host $host); not flattened."
        FLATTEN_SKIPPED=1
        return 0
    fi
    if [[ $info == *'parent:'* ]]; then
        log "Flattening $pool/volume-$vid ..."
        rbd flatten "$pool/volume-$vid" || fail "rbd flatten $pool/volume-$vid failed."
    else
        log "$pool/volume-$vid has no parent; nothing to flatten."
    fi
}

IMAGE_ID='' ROOT_VOL='' NEW_ID=''
SNAP_IDS=() DATA_VOLS=()
trap 'fail "Command failed at line $LINENO. Created so far: image=${IMAGE_ID:-} snapshots=${SNAP_IDS[*]:-} root=${ROOT_VOL:-} data=${DATA_VOLS[*]:-} server=${NEW_ID:-}"' ERR

[[ -z ${OS_AUTH_URL:-} && -f /etc/admin-openrc.sh ]] && . /etc/admin-openrc.sh
[[ -n ${OS_AUTH_URL:-} ]] || fail 'OS_AUTH_URL is unset. Source the OpenStack admin RC file first.'
for c in openstack jq rbd; do command -v "$c" >/dev/null || fail "'$c' not found. Run this on a CubeCOS controller."; done

# --- 1. domain (exclude heat) --------------------------------------------------
DOMAINS_JSON=$(openstack domain list -f json)
pick domain "$(jq -r '.[] | select(.Name != "heat") | "\(.ID)|\(.Name)"' <<<"$DOMAINS_JSON")"
DOMAIN_ID=$PICK_ID

# --- 2. project (exclude service) ----------------------------------------------
pick project "$(openstack project list --domain "$DOMAIN_ID" -f json | jq -r '.[] | select(.Name != "service") | "\(.ID)|\(.Name)"')"
PROJECT_ID=$PICK_ID PROJECT_NAME=$PICK_NAME

# Snapshot and volumes are created inside the source project, so re-scope the token to it.
USER_ID=$(openstack token issue -f value -c user_id)
require_admin() { # <project_id> <project_name>
    local assignments
    assignments=$(openstack role assignment list --effective --user "$USER_ID" --project "$1" --role admin -f value) \
        || fail "Cannot check admin role in project '$2'."
    [[ -z $assignments ]] || return 0
    log "Granting current user $USER_ID the admin role in project '$2' ($1)."
    openstack role add --user "$USER_ID" --project "$1" admin \
        || fail "Cannot grant admin role in project '$2'. Use credentials with permission to assign roles."
    assignments=$(openstack role assignment list --effective --user "$USER_ID" --project "$1" --role admin -f value) \
        || fail "Cannot verify admin role in project '$2' after granting it."
    [[ -n $assignments ]] || fail "Admin role in project '$2' is still missing after granting it."
    log "Verified admin role in project '$2'."
}
require_admin "$PROJECT_ID" "$PROJECT_NAME"
unset OS_PROJECT_NAME OS_TENANT_ID OS_TENANT_NAME
export OS_PROJECT_ID=$PROJECT_ID

# --- 3. server -----------------------------------------------------------------
pick server "$(openstack server list -f json | jq -r '.[] | "\(.ID)|\(.Name) [\(.Status)]"')"
SRC_ID=$PICK_ID

# --- 3a. target project (default = source project) -----------------------------
pick 'target project' "$(openstack project list --long -f json | jq -r --arg src "$PROJECT_ID" \
    --argjson d "$(jq -c 'map({(.ID): .Name}) | add // {}' <<<"$DOMAINS_JSON")" "$JQ_PROJECTS")" 1
TARGET_PROJECT_ID=$PICK_ID TARGET_PROJECT_NAME=${PICK_NAME%% \[*}
[[ $TARGET_PROJECT_ID == "$PROJECT_ID" ]] || require_admin "$TARGET_PROJECT_ID" "$TARGET_PROJECT_NAME"

SRV_JSON=$(openstack server show "$SRC_ID" -f json)
SRC_NAME=$(jq -r .name <<<"$SRV_JSON")
SRC_STATUS=$(jq -r .status <<<"$SRV_JSON")
SRC_USER=$(jq -r .user_id <<<"$SRV_JSON")
FLAVOR=$(jq -r "$JQ_FLAVOR" <<<"$SRV_JSON")
AZ=$(jq -r '.["OS-EXT-AZ:availability_zone"] // empty' <<<"$SRV_JSON")
KEY_NAME=$(jq -r '.key_name // empty' <<<"$SRV_JSON")
ROOT_DEV=$(jq -r '.["OS-EXT-SRV-ATTR:root_device_name"] // "/dev/vda"' <<<"$SRV_JSON")

# attached volumes "volume_id|device", by device
mapfile -t SRC_VOLS < <(openstack server volume list "$SRC_ID" -f json \
    | jq -r 'sort_by(.Device) | .[] | "\(.["Volume ID"] // .ID)|\(.Device)"')
BOOT_FROM_VOLUME=0
for v in "${SRC_VOLS[@]}"; do [[ ${v#*|} == "$ROOT_DEV" ]] && BOOT_FROM_VOLUME=1; done

# networks (NIC order = port creation order) and the union of security groups
DEFAULT_NETS=() SG_IDS=()
while IFS='|' read -r _ net psec sgs; do
    DEFAULT_NETS+=("$net")
    [[ $psec == false ]] && warn "A source port on network $net has port security disabled; the clone's port will get security groups."
    IFS=',' read -ra arr <<<"$sgs"
    for sg in "${arr[@]}"; do [[ -n $sg && " ${SG_IDS[*]} " != *" $sg "* ]] && SG_IDS+=("$sg"); done
done < <(for p in $(openstack port list --server "$SRC_ID" -f value -c ID); do
    openstack port show "$p" -f json | jq -r '"\(.created_at)|\(.network_id)|\(.port_security_enabled)|\((.security_group_ids // []) | if type == "array" then join(",") else . end)"'
done | sort)

# security groups are per project: in another project, use the same-named groups there
if [[ $TARGET_PROJECT_ID != "$PROJECT_ID" ]]; then
    TGT_SGS=$(openstack security group list --project "$TARGET_PROJECT_ID" -f json)
    mapped=()
    for sg in "${SG_IDS[@]}"; do
        name=$(openstack security group show "$sg" -f value -c name)
        id=$(jq -r --arg n "$name" '[.[] | select(.Name == $n)][0].ID // empty' <<<"$TGT_SGS")
        if [[ -n $id ]]; then mapped+=("$id"); else warn "Security group '$name' does not exist in target project; skipped."; fi
    done
    SG_IDS=("${mapped[@]}")
fi

# keypairs belong to a user, not a project: reuse the source user's public key under our user
IMPORT_KEY=0 SRC_PUB=''
if [[ -n $KEY_NAME ]]; then
    SRC_PUB=$(openstack --os-compute-api-version 2.10 keypair show --user "$SRC_USER" --public-key "$KEY_NAME" 2>/dev/null) || SRC_PUB=''
    MY_PUB=$(openstack keypair show --public-key "$KEY_NAME" 2>/dev/null) || MY_PUB=''
    if [[ -z $SRC_PUB ]]; then
        warn "Keypair '$KEY_NAME' of user $SRC_USER not found; clone will have no keypair."; KEY_NAME=''
    elif [[ -z $MY_PUB ]]; then
        IMPORT_KEY=1
    elif [[ $MY_PUB != "$SRC_PUB" ]]; then
        warn "Your keypair '$KEY_NAME' differs from the source user's; clone will have no keypair."; KEY_NAME=''
    fi
fi

# --- 4. network: default = same as source, or user choice ----------------------
NETS_JSON=$(openstack network list --long -f json)
DEF_JSON=$(printf '%s\n' "${DEFAULT_NETS[@]:-}" | jq -R . | jq -sc 'map(select(. != ""))')
mapfile -t NET_LINES < <(jq -r --arg p "$TARGET_PROJECT_ID" --argjson d "$DEF_JSON" '.[]
    | select(.Project == $p or ((.Shared | tostring | ascii_downcase) == "true") or (.ID as $id | $d | index($id)))
    | "\(.ID)|\(.Name)"' <<<"$NETS_JSON")
((${#NET_LINES[@]})) || fail 'No usable network found.'
echo 'Available networks (* = used by source server):'
for i in "${!NET_LINES[@]}"; do
    id=${NET_LINES[i]%%|*}; mark=' '
    [[ " ${DEFAULT_NETS[*]:-} " == *" $id "* ]] && mark='*'
    printf '%2d.%s %s (%s)\n' "$((i + 1))" "$mark" "${NET_LINES[i]#*|}" "$id"
done
NETS=()
while :; do
    read -r -p 'Network numbers, comma-separated, in NIC order [Enter = same as source]: ' ans || fail 'No input.'
    NETS=()
    if [[ -z $ans ]]; then
        NETS=("${DEFAULT_NETS[@]:-}")
    else
        IFS=', ' read -ra picks <<<"$ans"
        for n in "${picks[@]}"; do
            [[ $n =~ ^[0-9]+$ ]] && ((n >= 1 && n <= ${#NET_LINES[@]})) || { NETS=(); break; }
            NETS+=("${NET_LINES[n - 1]%%|*}")
        done
    fi
    [[ -n ${NETS[0]:-} ]] && break
    echo 'Invalid selection.'
done

read -r -p "New server name [${SRC_NAME}-clone]: " NEW_NAME || true
NEW_NAME=${NEW_NAME:-${SRC_NAME}-clone}

cat <<EOF

=== Clone plan ===
Source      : $SRC_NAME ($SRC_ID) [$SRC_STATUS], $([[ $BOOT_FROM_VOLUME == 1 ]] && echo boot-from-volume || echo image-backed root)
Volumes     : ${SRC_VOLS[*]:-none}
New name    : $NEW_NAME
Project     : $PROJECT_NAME -> $TARGET_PROJECT_NAME$([[ $TARGET_PROJECT_ID != "$PROJECT_ID" ]] && echo "  (volumes built in source, then transferred)")
Flavor / AZ : $FLAVOR / ${AZ:-default}
Keypair     : ${KEY_NAME:-none}$([[ $IMPORT_KEY == 1 ]] && echo " (will import source user's public key under your user)")
Sec groups  : ${SG_IDS[*]:-none (project default will apply)}
Networks    : ${NETS[*]}
Fixed IPs are NOT copied. A running source gives a crash-consistent copy unless qemu-guest-agent quiesces it.
The instance snapshot is deleted after the new server is up.
EOF
ok=''
read -r -p 'Proceed? [y/N]: ' ok || true
[[ $ok =~ ^[Yy]$ ]] || fail 'Aborted by user.'

# --- snapshot ------------------------------------------------------------------
STAMP=$(date +%Y%m%d%H%M%S)
IMAGE_ID=$(openstack server image create --name "${SRC_NAME}-clone-${STAMP}" -f value -c id "$SRC_ID")
log "Instance snapshot image: $IMAGE_ID"

if ((BOOT_FROM_VOLUME)); then
    wait_status image "$IMAGE_ID" active
    mapfile -t BDM < <(openstack image show "$IMAGE_ID" -f json | jq -r "$JQ_BDM")
    ((${#BDM[@]})) || fail "Snapshot image $IMAGE_ID has no volume snapshots in block_device_mapping."
    for e in "${BDM[@]}"; do IFS='|' read -r sid _ _ _ <<<"$e"; SNAP_IDS+=("$sid"); done
    log "Volume snapshots: ${SNAP_IDS[*]}"
    # --- volumes from snapshots ---
    for e in "${BDM[@]}"; do
        IFS='|' read -r sid size dev boot <<<"$e"
        wait_status 'volume snapshot' "$sid" available
        vid=$(openstack volume create --snapshot "$sid" ${size:+--size "$size"} -f value -c id "${NEW_NAME}-${dev##*/}")
        if [[ $boot == 0 ]]; then ROOT_VOL=$vid; else DATA_VOLS+=("$vid"); fi
        log "Volume $vid (${dev:-?}) from snapshot $sid"
    done
    [[ -n $ROOT_VOL ]] || fail "No root (boot_index 0) snapshot in image $IMAGE_ID."
else
    # nova only snapshots the root disk; snapshot data volumes ourselves, right after it
    DATA_DEVS=()
    for v in "${SRC_VOLS[@]}"; do
        sid=$(openstack volume snapshot create --force --volume "${v%%|*}" -f value -c id "${SRC_NAME}-clone-${STAMP}-${v##*/}")
        SNAP_IDS+=("$sid"); DATA_DEVS+=("${v##*/}")
        log "Volume snapshot $sid of ${v%%|*}"
    done
    wait_status image "$IMAGE_ID" active
    # --- volumes: root from image, data from snapshots ---
    size=$(openstack image show "$IMAGE_ID" -f json | jq "$JQ_IMG_GB")
    ROOT_VOL=$(openstack volume create --image "$IMAGE_ID" --size "$size" -f value -c id "${NEW_NAME}-root")
    log "Root volume $ROOT_VOL (${size}G) from image $IMAGE_ID"
    for i in "${!SNAP_IDS[@]}"; do
        wait_status 'volume snapshot' "${SNAP_IDS[i]}" available
        vid=$(openstack volume create --snapshot "${SNAP_IDS[i]}" -f value -c id "${NEW_NAME}-${DATA_DEVS[i]}")
        DATA_VOLS+=("$vid")
        log "Data volume $vid from snapshot ${SNAP_IDS[i]}"
    done
fi

for v in "$ROOT_VOL" "${DATA_VOLS[@]}"; do wait_status volume "$v" available; done

# --- flatten -------------------------------------------------------------------
for v in "$ROOT_VOL" "${DATA_VOLS[@]}"; do flatten "$v"; done

# --- move volumes to the target project ----------------------------------------
if [[ $TARGET_PROJECT_ID != "$PROJECT_ID" ]]; then
    for v in "$ROOT_VOL" "${DATA_VOLS[@]}"; do
        tr=$(openstack volume transfer request create -f json "$v")
        OS_PROJECT_ID=$TARGET_PROJECT_ID openstack volume transfer request accept \
            --auth-key "$(jq -r .auth_key <<<"$tr")" "$(jq -r .id <<<"$tr")" >/dev/null
        log "Volume $v transferred to project $TARGET_PROJECT_NAME"
    done
fi
export OS_PROJECT_ID=$TARGET_PROJECT_ID

# --- create server and attach data volumes in device order --------------------
if [[ $IMPORT_KEY == 1 ]]; then
    openstack keypair create --public-key /dev/stdin "$KEY_NAME" <<<"$SRC_PUB" >/dev/null
    log "Imported keypair '$KEY_NAME' under your user."
fi
args=(--flavor "$FLAVOR" --volume "$ROOT_VOL")
[[ -n $AZ ]] && args+=(--availability-zone "$AZ")
[[ -n $KEY_NAME ]] && args+=(--key-name "$KEY_NAME")
for sg in "${SG_IDS[@]}"; do args+=(--security-group "$sg"); done
for net in "${NETS[@]}"; do args+=(--nic "net-id=$net"); done
NEW_ID=$(openstack server create "${args[@]}" -f value -c id "$NEW_NAME")
log "Server $NEW_ID creating ..."
wait_status server "$NEW_ID" ACTIVE
for v in "${DATA_VOLS[@]}"; do
    openstack server add volume "$NEW_ID" "$v"
    wait_status volume "$v" in-use
    log "Attached $v"
done

# --- delete the instance snapshot (image + its volume snapshots) --------------
export OS_PROJECT_ID=$PROJECT_ID  # the snapshot is owned by the source project
if ((FLATTEN_SKIPPED)); then
    warn "Some volumes were not flattened; keeping the snapshot. Delete it by hand once safe:"
    warn "  openstack volume snapshot delete ${SNAP_IDS[*]}; openstack image delete $IMAGE_ID"
else
    CLEAN_OK=1
    for sid in "${SNAP_IDS[@]}"; do
        openstack volume snapshot delete "$sid" || { warn "Cannot delete volume snapshot $sid."; CLEAN_OK=0; }
    done
    for sid in "${SNAP_IDS[@]}"; do wait_deleted 'volume snapshot' "$sid" || CLEAN_OK=0; done
    openstack image delete "$IMAGE_ID" || { warn "Cannot delete image $IMAGE_ID."; CLEAN_OK=0; }
    ((CLEAN_OK)) && log "Instance snapshot $IMAGE_ID and volume snapshots deleted."
fi

log "Done. New server $NEW_NAME ($NEW_ID): root $ROOT_VOL, data ${DATA_VOLS[*]:-none}"
