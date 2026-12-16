#!/usr/bin/env bash
# create-k8s.sh: create a downstream RKE2 cluster (OpenStack machine driver) in Rancher, end to end.
# Run on a CubeCOS controller. Needs rke2-generator.sh beside it.
#
# Asks only: cluster name, project (existing or new), mgmt + external network, image,
#            pools (AIO or control+workers) with flavor/count, k8s version. CNI is always cilium.
# Then:      hex_cli app project_create (new project only)
#            -> rke2-generator.sh without prompts (role, flavors, manila, 01/02/03 + values.env)
#            -> ./rke2-config/<project>/<cluster>-cluster.yaml -> kubectl apply on the local Rancher
#
#   bash create-k8s.sh             # interactive
#   bash create-k8s.sh --dry-run   # everything except the final apply
#                                  # (project_create and rke2-generator still run: they change OpenStack)
set -euo pipefail

NS=fleet-default
LOG_DIR=${LOG_DIR:-/var/log/kubernetes}   # run logs
# Log lines with the "| <n> | password | <value> |" row of 01-rke2-config masked.
mask_secrets() { sed -u -E 's/^(\|[[:space:]]*[0-9]+[[:space:]]*\|[[:space:]]*password[[:space:]]*\|[[:space:]]*)[^|]*[^|[:space:]]/\1<masked>/'; }
# Copy everything this run prints to $LOG_DIR/<NAME>-<timestamp>.log (owner-only, password masked).
# Skipped when a parent script already logs (K8S_RUN_LOG exported); warn and go on if not writable.
start_log() {
  [[ -z ${K8S_RUN_LOG:-} ]] || return 0
  { mkdir -p "$LOG_DIR" && touch "$LOG_DIR/.w" && rm -f "$LOG_DIR/.w"; } 2>/dev/null \
    || { echo "WARN: $LOG_DIR not writable; no log file" >&2; return 0; }
  K8S_RUN_LOG=$LOG_DIR/$1-$(date +%Y%m%d-%H%M%S).log; export K8S_RUN_LOG
  ( umask 077; : >> "$K8S_RUN_LOG" )
  exec > >(tee >(mask_secrets >> "$K8S_RUN_LOG")) 2> >(tee >(mask_secrets >> "$K8S_RUN_LOG") >&2)   # stderr stays stderr
  echo "log: $K8S_RUN_LOG"
}
k() { ${KUBECTL:-k3s kubectl} "$@"; }   # word splitting intended for "k3s kubectl"
die() { echo "ERROR: $*" >&2; exit 1; }
yq_str() { jq -n --arg v "$1" '$v'; }   # JSON string = valid YAML scalar; escapes quotes/newlines in user input
valid_name() { [[ $1 =~ ^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$ ]]; }   # RFC 1123 label

# pick PROMPT ITEM...: numbered menu on stderr, prints the chosen 0-based index
pick() {
  local prompt=$1 n i=1 x; shift
  (( $# )) || die "nothing to choose: $prompt"
  for x in "$@"; do printf '%3d. %s\n' $((i++)) "$x" >&2; done
  while read -rp "$prompt: " n; do
    [[ $n =~ ^[0-9]+$ ]] && (( n >= 1 && n <= $# )) && { echo $((n-1)); return; }
    echo "Invalid selection." >&2
  done
  die "no input"
}

# ask PROMPT [DEFAULT]: prints the answer (DEFAULT on empty)
ask() {
  local a
  read -rp "$1${2:+ [$2]}: " a || die "no input"
  echo "${a:-${2:-}}"
}

# ask_count PROMPT DEFAULT odd|any
ask_count() {
  local n
  while :; do
    n=$(ask "$1" "$2")
    if [[ $3 == odd ]]; then [[ $n =~ ^[135]$ ]] && break; echo "etcd needs 1, 3 or 5 nodes." >&2
    else [[ $n =~ ^[1-9][0-9]*$ ]] && break; echo "Enter a number >= 1." >&2; fi
  done
  echo "$n"
}

ask_name() {   # ask_name PROMPT DEFAULT
  local n
  while :; do n=$(ask "$1" "${2:-}"); valid_name "$n" && break; echo "Use lowercase letters, digits and '-' (max 63)." >&2; done
  echo "$n"
}

# ask_pool_name PROMPT [DEFAULT]: valid name not used by another pool
ask_pool_name() {
  local pn
  while :; do
    pn=$(ask_name "$1" "${2:-}")
    printf '%s\n' ${pool_name[@]+"${pool_name[@]}"} | grep -qx -- "$pn" && { echo "Pool '$pn' already exists." >&2; continue; }
    echo "$pn"; return
  done
}

pool_name=() pool_flavor=() pool_count=() pool_etcd=() pool_cp=() pool_worker=()
add_pool() {   # add_pool NAME ETCD CP WORKER COUNT_MODE DEFAULT_COUNT
  local i
  echo >&2; echo "Pool '$1' flavor:" >&2
  i=$(pick "Flavor number" "${flavor_label[@]}")
  pool_name+=("$1") pool_flavor+=("${flavor_name[i]}") pool_etcd+=("$2") pool_cp+=("$3") pool_worker+=("$4")
  pool_count+=("$(ask_count "Pool '$1' node count" "$6" "$5")")
}

# RKE2 versions Rancher supports (its KDM data, newest first). Falls back to the tags in :5080.
list_versions() {
  local rv
  rv=$(k get settings.management.cattle.io server-version -o jsonpath='{.value}' 2>/dev/null || true)
  kdm_versions=$(k -n cattle-system exec deploy/rancher -c rancher -- cat /var/lib/rancher-data/driver-metadata/data.json 2>/dev/null \
    | jq -r --arg rv "$rv" 'def v: ltrimstr("v") | split("-")[0] | split(".") | map(tonumber? // 0);
        .rke2.releases[] | select(((.minChannelServerVersion // "v0") | v) <= ($rv | v)
                                  and ($rv | v) <= ((.maxChannelServerVersion // "v999") | v)) | .version' 2>/dev/null \
    | sort -Vr || true)
  reg_versions=$(curl -s --max-time 5 "http://$registry/v2/rancher/rke2-runtime/tags/list" 2>/dev/null \
    | jq -r '.tags[]? | select(test("^v[0-9.]+-rke2r[0-9]+$")) | sub("-rke2"; "+rke2")' 2>/dev/null | sort -Vr || true)
}

# One cloud credential per project, shown in Rancher as generated_<project>: reuse it if present.
# Sets cred_secret (object name) and cred_new (1 = render_yaml creates it).
find_credential() {
  local want="generated_$project_name" found
  found=$(k -n cattle-global-data get secret -o json | jq -r --arg n "$want" '.items[]
    | select(.metadata.annotations["field.cattle.io/name"] == $n
             and .metadata.annotations["provisioning.cattle.io/driver"] == "openstack")
    | "\(.metadata.name) \(.data["openstackcredentialConfig-password"] // "" | @base64d)"' | head -1)
  if [[ -n $found ]]; then
    cred_secret=${found%% *} cred_new=0
    [[ ${found#* } == "$USER_PASS" ]] || echo "WARNING: credential $want ($cred_secret) password differs from the project password; reusing it unchanged."
  else
    cred_secret=cc-gen-$(tr '[:upper:]_' '[:lower:]-' <<< "$project_name" | tr -cd 'a-z0-9-' | cut -c1-56) cred_new=1
  fi
}

# Secret (cloud credential, if new) + one OpenstackConfig per pool + Cluster. Field names copied
# from a working UI/appctl cluster (cube-r730 cmp-test2, Rancher 2.12).
render_yaml() {
  local i manifest=$dst_dir/02-additional-manifest.yaml
  [[ -f $dst_dir/02-additional-manifest-offline.yaml ]] && manifest=$dst_dir/02-additional-manifest-offline.yaml
  if (( cred_new )); then
    cat <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: $cred_secret
  namespace: cattle-global-data
  annotations:
    field.cattle.io/name: generated_$project_name
    provisioning.cattle.io/driver: openstack
  labels:
    cattle.io/creator: norman
type: Opaque
stringData:
  openstackcredentialConfig-password: $(yq_str "$USER_PASS")
EOF
  fi
  for i in "${!pool_name[@]}"; do
    cat <<EOF
---
apiVersion: rke-machine-config.cattle.io/v1
kind: OpenstackConfig
metadata:
  name: nc-$cluster-${pool_name[i]}
  namespace: $NS
activeTimeout: "3000"
authUrl: $(yq_str "$auth_url")
endpointType: publicURL
flavorName: $(yq_str "${pool_flavor[i]}")
floatingipPool: $(yq_str "$floating_pool_name")
imageName: $(yq_str "$image_name")
insecure: true
ipVersion: "4"
netId: "$network_id"
region: $(yq_str "$region_name")
secGroups: default,default-k8s
sshPort: "22"
sshUser: $(yq_str "$ssh_user")
tenantId: "$project_id"
userId: "$user_id"
EOF
  done
  cat <<EOF
---
apiVersion: provisioning.cattle.io/v1
kind: Cluster
metadata:
  name: $cluster
  namespace: $NS
  annotations:
    field.cattle.io/no-creator-rbac: "true"
spec:
  kubernetesVersion: $k8s_version
  cloudCredentialSecretName: cattle-global-data:$cred_secret
  rkeConfig:
    machineGlobalConfig:
      cni: cilium
    chartValues:
      rke2-cilium:
        cilium:
          ipv6:
            enabled: false
    machinePools:
EOF
  for i in "${!pool_name[@]}"; do
    cat <<EOF
      - name: ${pool_name[i]}
        quantity: ${pool_count[i]}
        etcdRole: ${pool_etcd[i]}
        controlPlaneRole: ${pool_cp[i]}
        workerRole: ${pool_worker[i]}
        drainBeforeDelete: true
        machineConfigRef:
          kind: OpenstackConfig
          name: nc-$cluster-${pool_name[i]}
EOF
  done
  echo "    additionalManifest: |"
  sed 's/^/      /' "$manifest"
  cat "$dst_dir/03-edit-cluster.yaml"   # machineSelectorConfig + registries, already indented for rkeConfig
}

main() {
  local dry_run=0 i
  [[ ${1:-} == --dry-run ]] && dry_run=1
  cd "$(dirname "$0")"
  start_log "create-k8s$( (( dry_run )) && echo -dry-run)"
  [[ -f ./rke2-generator.sh ]] || die "rke2-generator.sh not found next to $0"
  source /etc/admin-openrc.sh
  for c in openstack jq curl cubectl; do command -v "$c" >/dev/null || die "$c not found"; done
  k get crd openstackconfigs.rke-machine-config.cattle.io >/dev/null 2>&1 \
    || die "Rancher OpenStack node driver not active (Cluster Management > Drivers > Node Drivers > OpenStack > Activate)"
  registry=$(cubectl node list -r control | awk -F, '$3 ~ /^control/ {print $2 ":5080"; exit}')

  local regions; mapfile -t regions < <(openstack region list -f value -c Region)
  if (( ${#regions[@]} == 1 )); then region_name=${regions[0]}
  else echo "Region:"; region_name=${regions[$(pick "Region number" "${regions[@]}")]}; fi
  export OS_REGION_NAME=$region_name

  # 1. cluster name
  echo
  while :; do
    cluster=$(ask_name "Cluster name")
    [[ $cluster == local ]] && { echo "'local' is reserved." >&2; continue; }
    k -n "$NS" get clusters.provisioning.cattle.io "$cluster" >/dev/null 2>&1 && { echo "Cluster '$cluster' already exists." >&2; continue; }
    break
  done

  # 2. project: existing or new
  echo; echo "Project:"
  local heat pj_ids=() pj_names=() items=()
  heat=$(openstack domain show heat -c id -f value 2>/dev/null || true)
  while IFS='|' read -r id name; do pj_ids+=("$id"); pj_names+=("$name"); items+=("$name ($id)"); done < <(
    openstack project list --long -f json | jq -r --arg heat "$heat" '
      .[] | select(.Name != "admin" and .Name != "service" and .Name != "_diagnostics" and ."Domain ID" != $heat)
      | "\(.ID)|\(.Name)"' | sort -t'|' -k2)
  i=$(pick "Project number" "${items[@]}" "+ create a new project")
  if (( i < ${#pj_ids[@]} )); then
    project_id=${pj_ids[i]} project_name=${pj_names[i]}
  else
    project_id=""
    while :; do
      project_name=$(ask_name "New project name" "$cluster")
      openstack project show "$project_name" >/dev/null 2>&1 && { echo "Project '$project_name' already exists." >&2; continue; }
      break
    done
  fi

  # 3. networks: node FIPs (management) and LoadBalancer FIPs (external)
  local net_ids=() net_names=() gws=""
  if [[ -n $project_id ]]; then   # existing project: only networks its routers have a gateway on
    gws=$(openstack router list --project "$project_id" -f value -c ID | while read -r r; do
      openstack router show "$r" -f json | jq -r '.external_gateway_info.network_id // empty'; done)
    [[ -n $gws ]] || die "no router in project '$project_name' has an external gateway; nodes would get no FIP"
  fi
  while IFS='|' read -r id name; do
    [[ -z $gws ]] || grep -qx "$id" <<< "$gws" || continue
    net_ids+=("$id"); net_names+=("$name")
  done < <(openstack network list --external -f json | jq -r '.[] | "\(.ID)|\(.Name)"')
  echo; echo "Management network (node floating IPs, reach Rancher and :5080):"
  i=$(pick "Network number" "${net_names[@]}"); mgmt_id=${net_ids[i]} mgmt_name=${net_names[i]}
  echo; echo "External network (LoadBalancer floating IPs):"
  i=$(pick "Network number" "${net_names[@]}"); ext_id=${net_ids[i]} ext_name=${net_names[i]}

  # 4. image: os_distro=ubuntu; sshUser from its os_admin_user property
  echo; echo "Image (os_distro=ubuntu):"
  local img_ids=() img_names=()
  while IFS='|' read -r id name; do img_ids+=("$id"); img_names+=("$name"); done < <(
    openstack image list --property os_distro=ubuntu --status active -f json | jq -r '.[] | "\(.ID)|\(.Name)"' | sort -t'|' -k2)
  (( ${#img_ids[@]} )) || die "no active image with property os_distro=ubuntu"
  i=$(pick "Image number" "${img_names[@]}")
  image_name=${img_names[i]}
  (( $(printf '%s\n' "${img_names[@]}" | grep -cx -- "$image_name") == 1 )) \
    || die "more than one image named '$image_name'; the machine driver looks images up by name. Rename one."
  ssh_user=$(openstack image show "${img_ids[i]}" -f json | jq -r '.properties
    | if type == "object" then .os_admin_user else (capture("os_admin_user=.(?<u>[^\u0027,]*)").u) end // empty')
  [[ -n $ssh_user ]] || ssh_user=$(ask "Image has no os_admin_user property. SSH user" ubuntu)
  echo "sshUser: $ssh_user"

  # 5. pools + flavors + counts
  # shortcut: lists existing public flavors only; appfw.* appear after the first rke2-generator run on a site.
  flavor_name=() flavor_label=()
  while IFS='|' read -r name label; do flavor_name+=("$name"); flavor_label+=("$label"); done < <(
    openstack flavor list -f json | jq -r 'map(select(.VCPUs >= 4 and .RAM >= 8192 and .Disk >= 160))   # RKE2 node minimum
      | sort_by(.VCPUs, .RAM)[] | "\(.Name)|\(.Name)  (\(.VCPUs) vCPU, \(.RAM) MB, \(.Disk) GB)"')
  (( ${#flavor_name[@]} )) || die "no flavor with >= 4 vCPU, >= 8 GB RAM and >= 160 GB disk"
  echo; echo "Pool layout:"
  i=$(pick "Layout number" "All-in-one (etcd + control plane + worker in one pool)" "Control plane + workers")
  if (( i == 0 )); then
    add_pool "$(ask_pool_name "Pool name" pool1)" true true true odd 1
  else
    add_pool "$(ask_pool_name "Control plane pool name" master)" true true false odd 3
    add_pool "$(ask_pool_name "Worker pool name" worker)" false false true any 2
    while [[ $(ask "Add another worker pool (e.g. GPU flavor)? y/N" n) == [yY] ]]; do
      add_pool "$(ask_pool_name "Pool name")" false false true any 1
    done
  fi

  # 6. k8s version (CNI is always cilium)
  echo; echo "Kubernetes version"
  list_versions
  local vers=() labels=() v
  # newest patch of each minor only (lists are sorted newest first); older ones via "enter manually"
  mapfile -t vers < <(printf '%s\n' "${kdm_versions:-$reg_versions}" | grep . | awk -F. '!seen[$1"."$2]++')
  for v in "${vers[@]}"; do   # local = images already in :5080, online = pulled from the internet
    if grep -qx -- "$v" <<< "$reg_versions"; then labels+=("$v  (local)"); else labels+=("$v  (online)"); fi
  done
  if (( ${#vers[@]} )); then
    i=$(pick "Version number" "${labels[@]}" "enter manually"); k8s_version=${vers[i]:-}
  fi
  [[ -n ${k8s_version:-} ]] || k8s_version=$(ask "Kubernetes version (e.g. v1.33.13+rke2r2)")
  [[ $k8s_version =~ ^v[0-9]+\.[0-9]+\.[0-9]+\+rke2r[0-9]+$ ]] || die "bad version '$k8s_version'"
  if [[ -n $reg_versions ]] && ! grep -qx -- "$k8s_version" <<< "$reg_versions"; then
    echo "WARNING: rancher/rke2-runtime:${k8s_version/+/-} is not in $registry. An offline site cannot pull it."
    [[ $(ask "Continue anyway? y/N" n) == [yY] ]] || exit 1
  fi

  # 7. summary, confirm, create
  echo
  echo "================ Summary ================"
  echo "Cluster     : $cluster   ($k8s_version, cilium)"
  echo "Project     : $project_name ${project_id:-(new: hex_cli app project_create)}"
  echo "Mgmt net    : $mgmt_name   (node floating IPs)"
  echo "External net: $ext_name   (LoadBalancer floating IPs)"
  echo "Image       : $image_name   (sshUser $ssh_user)"
  for i in "${!pool_name[@]}"; do
    printf 'Pool        : %-10s x%-2s %-20s etcd=%s cp=%s worker=%s\n' "${pool_name[i]}" "${pool_count[i]}" \
      "${pool_flavor[i]}" "${pool_etcd[i]}" "${pool_cp[i]}" "${pool_worker[i]}"
  done
  (( dry_run )) && echo "Mode        : --dry-run (no apply to Rancher)"
  echo "========================================="
  [[ $(ask "Proceed? y/N" n) == [yY] ]] || { echo "Aborted."; exit 1; }

  if [[ -z $project_id ]]; then
    local log; log=$(mktemp)
    echo; echo ">>> hex_cli app project_create $project_name $mgmt_name $ext_name"
    /usr/sbin/hex_cli -c app project_create "$project_name" "$mgmt_name" "$ext_name" 2>&1 | tee "$log" || true
    grep -q 'signal: killed' "$log" && die "appctl was killed (handbook: appctl-terraform-keeps-plaintext-etcd-backend)"
    project_id=$(openstack project show "$project_name" -c id -f value 2>/dev/null) \
      || die "project_create did not create '$project_name' (output: $log)"
  fi

  echo; echo ">>> rke2-generator.sh (project $project_name)"
  PROJECT_ID=$project_id REGION=$region_name MGMT_NET=$mgmt_id EXT_NET=$ext_id \
    IMAGE_NAME=$image_name SSH_USER=$ssh_user bash ./rke2-generator.sh

  dst_dir=./rke2-config/$project_name
  # shellcheck source=/dev/null
  source "$dst_dir/values.env"
  [[ -n $user_id ]] || die "rke2-generator found no user for project '$project_name' (userId empty)"
  find_credential
  if (( cred_new )); then echo "Cloud credential: create generated_$project_name ($cred_secret)"
  else echo "Cloud credential: reuse generated_$project_name ($cred_secret)"; fi

  local out=$dst_dir/$cluster-cluster.yaml
  ( umask 077; render_yaml > "$out" )
  echo; echo "Rancher objects: $out"
  if (( dry_run )); then
    k apply --server-side --dry-run=server -f "$out"
    echo "--dry-run: validated by the API server, nothing created. Apply: k3s kubectl apply --server-side -f $out"
    exit 0
  fi
  k apply --server-side -f "$out"

  echo
  echo "Cluster '$cluster' submitted. Follow: bash rancher-operation.sh --watch $cluster"
  [[ $(ask "Watch now? Y/n" y) == [nN] ]] || exec bash ./rancher-operation.sh --watch "$cluster"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
