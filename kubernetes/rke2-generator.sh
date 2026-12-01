#!/usr/bin/env bash
# Interactive by default. create-k8s.sh runs it without prompts by setting:
#   PROJECT_ID REGION   (required together)
#   MGMT_NET EXT_NET    (ID: floatingipPool / CCM LB floating network; default: first router gateway)
#   IMAGE_NAME SSH_USER (default: newest ubuntu* image / its os_admin_user property)
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)   # charts/ fallback for the offline manifest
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
start_log rke2-generator

source /etc/admin-openrc.sh

# --- Flavor helper -----------------------------------------------------------
ensure_flavor() {
  local name="$1"
  shift
  if openstack flavor show "$name" >/dev/null 2>&1; then
    local vcpus ram
    vcpus=$(openstack flavor show "$name" -c vcpus -f value)
    ram=$(openstack flavor show "$name" -c ram -f value)
    echo "- $name : ${vcpus} vCPUs, ${ram}MB RAM"
  else
    echo "Creating flavor '$name'..."
    openstack flavor create "$name" "$@"
  fi
}

# --- 02 for sites without internet: each Helm repo -> bundled chart (chartContent) ---
# Charts come from CHART_DIR if set; otherwise ./rke2-config/charts, then charts/ next to this script
# (support-tool ships kubernetes/charts). Fetched once on a connected host:
#   helm pull openstack-cloud-controller-manager --repo https://kubernetes.github.io/cloud-provider-openstack --version 2.36.5
#   (likewise openstack-cinder-csi 2.36.5, openstack-manila-csi 2.36.3;
#    csi-driver-nfs --repo https://raw.githubusercontent.com/kubernetes-csi/csi-driver-nfs/master/charts --version 4.13.6)
write_offline_manifest() {
  local out="${dst_dir}/02-additional-manifest-offline.yaml" dirs d
  local name tgz pairs="" missing=""
  if [[ -n ${CHART_DIR:-} ]]; then dirs=("$CHART_DIR"); else dirs=(./rke2-config/charts "$SCRIPT_DIR/charts"); fi
  for name in $(awk '$1=="chart:" {print $2}' "$additional_manifest"); do
    tgz=""
    for d in "${dirs[@]}"; do   # first directory holding the chart wins; newest version in it
      tgz=$(ls "$d/$name"-[v0-9]*.tgz 2>/dev/null | sort -V | tail -1 || true)
      [[ -z $tgz ]] || break
    done
    if [[ -n $tgz ]]; then pairs+="$name $tgz"$'\n'; else missing+=" $name"; fi
  done
  if [[ -n $missing ]]; then
    echo "Offline manifest skipped: chart archive(s) not in ${dirs[*]}:$missing"; return 0
  fi
  awk 'NR==FNR { if ($1 != "") f[$1]=$2; next }
       $1=="chart:" { name=$2 }
       $1=="repo:" && (name in f) { cmd="base64 -w0 " f[name]; cmd | getline b; close(cmd); print "  chartContent: " b; next }
       { print }' <(printf '%s' "$pairs") "$additional_manifest" > "$out"
  echo "- $out (charts:$(printf '%s' "$pairs" | awk '{printf " %s", $2}'))"
  # Images those charts deploy: seed :5080 with rancher-operation.sh --download/--upload.
  if command -v helm >/dev/null; then
    printf '%s' "$pairs" | while read -r name tgz; do helm template "$name" "$tgz" --namespace kube-system 2>/dev/null; done \
      | sed -nE 's/^[[:space:]]*(- )?image:[[:space:]]*"?([^"[:space:]]+)"?.*/\2/p' | sort -u > "${dst_dir}/chart-images.txt"
    echo "- ${dst_dir}/chart-images.txt ($(grep -c . "${dst_dir}/chart-images.txt") images; bash rancher-operation.sh --download chart-images.txt)"
  fi
}

# --- Write the 3 config files from collected values -------------------------
write_files() {
  # --- Step 7: output configuration & save to file (ASCII box, fixed order) ---
  echo
  outfile="${dst_dir}/01-rke2-config.txt"
    
  # Ordered config (parallel arrays)
  keys=(
    "password"
    "activeTimeout"
    "authUrl"
    "endpointType"
    "flavorName"
    "floatingPool"
    "imageName"
    "insecure"
    "ipVersion"
    "netId"
    "secGroup"
    "sshPort"
    "sshUser"
    "tenantId"
    "userId"
  )

  values=(
    "$USER_PASS"
    "3000"
    "${OS_AUTH_URL:-}"
    "publicURL"
    "appfw.medium"
    "$floating_pool_name"
    "$image_name"
    "[v] checked"
    "4"
    "$network_id"
    "default,default-k8s"
    "22"
    "$ssh_user"
    "$project_id"
    "$user_id"
  )

  # Calculate max widths
  max_key=0
  max_val=0
  for i in "${!keys[@]}"; do
    (( ${#keys[$i]} > max_key )) && max_key=${#keys[$i]}
    (( ${#values[$i]} > max_val )) && max_val=${#values[$i]}
  done

  max_no=$(( ${#keys[@]} - 1 )); max_no=${#max_no}
  (( max_no < 2 )) && max_no=2

  border="+-$(printf '%*s' "$max_no" '' | tr ' ' '-')-+-$(printf '%*s' "$max_key" '' | tr ' ' '-')-+-$(printf '%*s' "$max_val" '' | tr ' ' '-')-+"

  {
    echo "$border"
    printf "| %-*s | %-*s | %-*s |\n" $max_no "No" $max_key "Key" $max_val "Value"
    echo "$border"
    for i in "${!keys[@]}"; do
      printf "| %-*s | %-*s | %-*s |\n" $max_no "$i" $max_key "${keys[$i]}" $max_val "${values[$i]}"
    done
    echo "$border"
  } | tee "$outfile"

  # Machine-readable copy for create-k8s.sh (holds the project password, like 01/02).
  ( umask 077
    for v in project_id project_name domain_name region_name user_id USER_PASS network_id \
             image_name ssh_user floating_pool_name external_network_id; do
      printf '%s=%q\n' "$v" "${!v}"
    done
    printf 'auth_url=%q\n' "${OS_AUTH_URL:-}"
  ) > "${dst_dir}/values.env"

  additional_manifest="${dst_dir}/02-additional-manifest.yaml"
  cat > "$additional_manifest" <<CC
apiVersion: helm.cattle.io/v1
kind: HelmChart
metadata:
  name: openstack-cloud-controller-manager
  annotations:
    provisioningcattleiodriver: ""
  finalizers: []
  generatename: ""
  labels: {}
  managedfields: []
  namespace: kube-system
  ownerreferences: []
  resourceversion: ""
spec:
  chart: openstack-cloud-controller-manager
  repo: https://kubernetes.github.io/cloud-provider-openstack
  targetNamespace: kube-system
  bootstrap: true
  valuesContent: |
    nodeSelector:
      node-role.kubernetes.io/control-plane: "true"
    tolerations:
      - key: node-role.kubernetes.io/etcd
        operator: Exists
        effect: NoExecute
      - key: node-role.kubernetes.io/control-plane
        operator: Exists
        effect: NoSchedule
      - key: node.cloudprovider.kubernetes.io/uninitialized
        operator: Exists
        effect: NoSchedule
    secret:
      create: true
      name: cloud-config
    cloudConfig:
      global:
        auth-url: "${OS_AUTH_URL:-}"
        tenant-name: "${project_name}"
        username: "${project_name}"
        password: "${USER_PASS}"
        region: "${region_name}"
        domain-name: "${domain_name}"
        tls-insecure: "true"
      loadBalancer:
        floating-network-id: "${external_network_id}"
        subnet-id: "${network_subnet_id}"
      blockStorage:
        ignore-volume-az: true
---
apiVersion: helm.cattle.io/v1
kind: HelmChart
metadata:
  name: openstack-cinder-csi
  annotations:
    provisioningcattleiodriver: ""
  namespace: kube-system
spec:
  chart: openstack-cinder-csi
  repo: https://kubernetes.github.io/cloud-provider-openstack
  targetNamespace: kube-system
  bootstrap: true
  valuesContent: |
    secret:
      enabled: true
      name: cloud-config
    storageClass:
      enabled: false
      custom: |-
        ---
        apiVersion: storage.k8s.io/v1
        kind: StorageClass
        metadata:
          annotations:
            storageclass.kubernetes.io/is-default-class: "true"
          name: csi-cinder
        provisioner: cinder.csi.openstack.org
        reclaimPolicy: Retain
        allowVolumeExpansion: true
        ---
        apiVersion: snapshot.storage.k8s.io/v1
        kind: VolumeSnapshotClass
        metadata:
          name: csi-cinder-snapclass
        driver: cinder.csi.openstack.org
        deletionPolicy: Delete
---
apiVersion: v1
kind: Secret
metadata:
  name: csi-manila-secrets
  namespace: kube-system
stringData:
  os-authURL: "${OS_AUTH_URL:-}"
  os-region: "${region_name}"
  os-domainName: "${domain_name}"
  os-userName: "${project_name}"
  os-password: "${USER_PASS}"
  os-projectName: "${project_name}"
  os-TLSInsecure: "true"
---
apiVersion: helm.cattle.io/v1
kind: HelmChart
metadata:
  name: csi-driver-nfs
  annotations:
    provisioningcattleiodriver: ""
  namespace: kube-system
spec:
  chart: csi-driver-nfs
  repo: https://raw.githubusercontent.com/kubernetes-csi/csi-driver-nfs/master/charts
  targetNamespace: kube-system
  bootstrap: true
  valuesContent: |
    externalSnapshotter:
      enabled: false
---
apiVersion: helm.cattle.io/v1
kind: HelmChart
metadata:
  name: openstack-manila-csi
  annotations:
    provisioningcattleiodriver: ""
  namespace: kube-system
spec:
  chart: openstack-manila-csi
  repo: https://kubernetes.github.io/cloud-provider-openstack
  targetNamespace: kube-system
  bootstrap: true
  valuesContent: |
    storageClass:
      enabled: false
      custom: |-
---
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: csi-manila-nfs
provisioner: nfs.manila.csi.openstack.org
reclaimPolicy: Retain
allowVolumeExpansion: true
parameters:
  type: tenant_share_type
  shareNetworkID: "${shareNetworkID}"
  csi.storage.k8s.io/provisioner-secret-name: csi-manila-secrets
  csi.storage.k8s.io/provisioner-secret-namespace: kube-system
  csi.storage.k8s.io/controller-expand-secret-name: csi-manila-secrets
  csi.storage.k8s.io/controller-expand-secret-namespace: kube-system
  csi.storage.k8s.io/node-stage-secret-name: csi-manila-secrets
  csi.storage.k8s.io/node-stage-secret-namespace: kube-system
  csi.storage.k8s.io/node-publish-secret-name: csi-manila-secrets
  csi.storage.k8s.io/node-publish-secret-namespace: kube-system
CC

  edit_cluster="${dst_dir}/03-edit-cluster.yaml"
  cat > "$edit_cluster" <<CCEY
    machineSelectorConfig:
      - config: 
          disable-cloud-controller: true
          kubelet-arg:
            - cloud-provider=external
          protect-kernel-defaults: false
CCEY
  # Nodes pull through every controller's :5080 (one registry per controller, all seeded by upload).
  local eps
  eps=$(cubectl node list -r control | awk -F, '$3 ~ /^control/ {printf "%s\"http://%s:5080\"", (n++ ? ", " : ""), $2}' || true)
  if [[ -n $eps ]]; then
    { echo "    registries:"; echo "      mirrors:"
      for r in docker.io registry.k8s.io quay.io registry.rancher.com; do echo "        $r:"; echo "          endpoint: [$eps]"; done
    } >> "$edit_cluster"
  else
    echo "WARNING: controller discovery failed; add rkeConfig.registries to $edit_cluster by hand." >&2
  fi
  write_offline_manifest

  cubectl node -r control rsync rke2-config

  echo
  echo "Config files written:"
  echo "- $outfile"
  echo "- $additional_manifest"
  echo "- $edit_cluster"
  echo "- ${dst_dir}/values.env"
}

# --- Regenerate mode: marker found -> rebuild files from previous output ------
# Skips all OpenStack CLI calls; values come from the existing 01/02 files.
mapfile -t done_projects < <(
  for f in /etc/appliance/state/rke2_*_manila_init_done; do
    p="${f#/etc/appliance/state/rke2_}"; p="${p%_manila_init_done}"
    [[ -f "./rke2-config/$p/01-rke2-config.txt" && -f "./rke2-config/$p/02-additional-manifest.yaml" ]] && echo "$p"
  done
)

if [[ -z ${PROJECT_ID:-} ]] && (( ${#done_projects[@]} > 0 )); then
  echo "Projects already initialized (marker found):"
  for i in "${!done_projects[@]}"; do
    printf "%2d. %s\n" "$((i+1))" "${done_projects[$i]}"
  done
  read -rp "Enter number to regenerate config files, or press Enter for a new project: " regen_idx
  if [[ -n "$regen_idx" ]]; then
    if ! [[ "$regen_idx" =~ ^[0-9]+$ ]] || (( regen_idx < 1 || regen_idx > ${#done_projects[@]} )); then
      echo "Invalid selection."; exit 1
    fi
    project_name="${done_projects[$((regen_idx-1))]}"
    dst_dir="./rke2-config/${project_name}"

    # Value column of 01 table by key (works with or without the No column)
    v01() { awk -F'|' -v k="$1" '{for(i=2;i<NF;i++){f=$i; gsub(/^ +| +$/,"",f); if(f==k){v=$(i+1); gsub(/^ +| +$/,"",v); print v; exit}}}' "$dst_dir/01-rke2-config.txt"; }
    # Quoted value of 'key: "..."' in 02 manifest
    v02() { awk -v k="$1:" '$1==k {v=$0; sub(/^[^"]*"/,"",v); sub(/"$/,"",v); print v; exit}' "$dst_dir/02-additional-manifest.yaml"; }

    USER_PASS=$(v02 password)
    region_name=$(v02 region)
    domain_name=$(v02 domain-name)
    external_network_id=$(v02 floating-network-id)
    network_subnet_id=$(v02 subnet-id)
    shareNetworkID=$(v02 shareNetworkID)
    floating_pool_name=$(v01 floatingPool)
    ssh_user=$(v01 sshUser); ssh_user=${ssh_user:-ubuntu}
    image_name=$(v01 imageName)
    network_id=$(v01 netId)
    project_id=$(v01 tenantId)
    user_id=$(v01 userId)

    for v in USER_PASS region_name domain_name external_network_id network_subnet_id shareNetworkID \
             floating_pool_name image_name network_id project_id; do
      [[ -n "${!v}" ]] || { echo "ERROR: Could not read $v from $dst_dir. Press Enter at the prompt to run full generation."; exit 1; }
    done

    echo "Regenerating config files for project '$project_name' (no OpenStack CLI)."
    write_files
    exit 0
  fi
fi

if [[ -n ${PROJECT_ID:-} ]]; then
  # --- Non-interactive: project/region from caller -----------------------------
  region_name=${REGION:?REGION must be set with PROJECT_ID}
  export OS_REGION_NAME="$region_name"
  pj=$(openstack project show "$PROJECT_ID" -f json)
  project_id=$(jq -r .id <<< "$pj"); project_name=$(jq -r .name <<< "$pj"); domain_id=$(jq -r .domain_id <<< "$pj")
  domain_name=$(openstack domain show "$domain_id" -c name -f value)
  echo "Using region: $region_name, domain: $domain_name, project: $project_name ($project_id)"
else
  # --- Step 0: list regions & select (auto-pick if single) ---------------------
  echo "Select Region:"
  regions_json=$(openstack region list -c Region -f json)

  region_count=$(echo "$regions_json" | jq 'length')
  if (( region_count == 0 )); then
    echo "No regions returned by OpenStack."; exit 1
  fi

  mapfile -t region_names < <(echo "$regions_json" | jq -r '.[].Region')

  if (( region_count == 1 )); then
    region_name="${region_names[0]}"
    echo "Only one region found."
  else
    i=1
    for rn in "${region_names[@]}"; do
      printf "%2d. %s\n" "$i" "$rn"
      ((i++))
    done
    while :; do
      read -rp "Enter region number: " ridx
      if [[ "$ridx" =~ ^[0-9]+$ ]] && (( ridx >= 1 && ridx <= ${#region_names[@]} )); then
        region_name="${region_names[$((ridx-1))]}"
        break
      fi
      echo "Invalid selection."
    done
  fi

  # Export so downstream OpenStack CLIs respect it
  export OS_REGION_NAME="$region_name"
  echo "Using region: $OS_REGION_NAME"

  # --- Step 1: list domains (exclude 'heat') & select (auto-pick if single) ----
  echo
  echo "Select Domain:"
  domains_json=$(openstack domain list -f json | jq '[.[] | select(.Name != "heat")]')

  dom_count=$(echo "$domains_json" | jq 'length')
  if (( dom_count == 0 )); then
    echo "No selectable domains found."; exit 1
  fi

  mapfile -t domain_lines < <(echo "$domains_json" | jq -r '.[] | "\(.ID)|\(.Name)"')

  if (( dom_count == 1 )); then
    IFS='|' read -r domain_id domain_name <<< "${domain_lines[0]}"
    echo "Only one domain found."
  else
    i=1
    for line in "${domain_lines[@]}"; do
      IFS='|' read -r dom_id dom_name <<< "$line"
      printf "%2d. %s (%s)\n" "$i" "$dom_name" "$dom_id"
      ((i++))
    done
    while :; do
      read -rp "Enter domain number: " dom_idx
      if [[ "$dom_idx" =~ ^[0-9]+$ ]] && (( dom_idx >= 1 && dom_idx <= ${#domain_lines[@]} )); then
        IFS='|' read -r domain_id domain_name <<< "${domain_lines[$((dom_idx-1))]}"
        break
      fi
      echo "Invalid selection."
    done
  fi
  echo "Using domain: $domain_name ($domain_id)"

  # --- Step 2: list projects in domain, exclude admin/_diagnostics/service -----
  echo
  echo "Select Project in domain '$domain_name':"
  projects_json=$(openstack project list --domain "$domain_id" -f json)
  projects_json=$(echo "$projects_json" | jq '[.[] | select(.Name != "admin" and .Name != "_diagnostics" and .Name != "service")]')

  if [[ "$(echo "$projects_json" | jq 'length')" -eq 0 ]]; then
    echo "No selectable projects found in domain '$domain_name'."; exit 1
  fi

  i=1
  mapfile -t project_lines < <(echo "$projects_json" | jq -r '.[] | "\(.ID)|\(.Name)"')
  for line in "${project_lines[@]}"; do
    IFS='|' read -r proj_id proj_name <<< "$line"
    printf "%2d. %s (%s)\n" "$i" "$proj_name" "$proj_id"
    ((i++))
  done

  read -rp "Enter project number: " proj_idx
  if ! [[ "$proj_idx" =~ ^[0-9]+$ ]] || (( proj_idx < 1 || proj_idx > ${#project_lines[@]} )); then
    echo "Invalid selection."; exit 1
  fi
  IFS='|' read -r project_id project_name <<< "${project_lines[$((proj_idx-1))]}"
fi

# Assign 'admin' role to user 'admin (IAM)' in the selected project
user_id=$(openstack user list -f json | jq -r '.[] | select(.Name=="admin (IAM)") | .ID')
if [ -z "$user_id" ]; then
    echo "Error: User 'admin (IAM)' not found. Please login to your account admin (IAM) first."
    exit 1
fi
openstack role add --user "$user_id" --project "$project_id" admin
openstack role add --user admin_cli --project "$project_id" admin

# create folder
dst_dir="./rke2-config/${project_name}"
mkdir -p "$dst_dir"

# --- Step 3: select network 'private-k8s' in the project ---------------------
echo
networks_json=$(openstack network list --project "$project_id" -f json)
network_id=$(echo "$networks_json" | jq -r '.[] | select(.Name=="private-k8s") | .ID' | head -n1)
if [[ -z "${network_id:-}" ]]; then
  echo "ERROR: Network named 'private-k8s' not found in project '$project_name'."; exit 1
fi
network_subnet_id=$(openstack network show "$network_id" -f json | jq -r '.subnets[0]')
echo "netId: $network_id"


# Get all router-interface ports on this network
mapfile -t router_ports_ids < <(
  openstack port list --network "$network_id" --long -f json \
    | jq -r '.[] | select(."Device Owner"=="network:router_interface") | .ID'
)

if (( ${#router_ports_ids[@]} == 0 )); then
  echo "ERROR: No router interface ports found on network '$network_id'."
  exit 1
fi

# Collect external networks reachable via routers on this network.
# Use an associative array to dedupe by external network id.
declare -A ext_net_name_by_id=()
declare -a ext_net_ids=()

echo "floatingPool(s) discovered:"
for pid in "${router_ports_ids[@]}"; do
  rid=$(openstack port show "$pid" -f json | jq -r '.device_id // empty')
  [[ -z "$rid" ]] && continue

  ext_id=$(openstack router show "$rid" -f json | jq -r '.external_gateway_info.network_id // empty')
  [[ -z "$ext_id" ]] && continue

  # Deduplicate by external network id; remember first time we see it
  if [[ -z "${ext_net_name_by_id[$ext_id]+x}" ]]; then
    ext_name=$(openstack network show "$ext_id" -c name -f value)
    ext_net_name_by_id["$ext_id"]="$ext_name"
    ext_net_ids+=("$ext_id")
  fi

  # Print each router→external mapping (informational)
  echo "- via router $rid -> ${ext_net_name_by_id[$ext_id]} ($ext_id)"
done

if (( ${#ext_net_ids[@]} == 0 )); then
  echo "ERROR: Routers on this network have no external gateway configured."
  exit 1
fi

# Node FIPs (floatingipPool) come from MGMT_NET, LB FIPs (CCM) from EXT_NET; both need a router
# gateway on private-k8s. Default to the first discovered gateway for both.
floating_pool_id=${MGMT_NET:-${ext_net_ids[0]}}
external_network_id=${EXT_NET:-${ext_net_ids[0]}}
for id in "$floating_pool_id" "$external_network_id"; do
  [[ -n "${ext_net_name_by_id[$id]+x}" ]] || {
    echo "ERROR: no router on private-k8s has a gateway on network $id (found: ${ext_net_ids[*]})."; exit 1; }
done
floating_pool_name="${ext_net_name_by_id[$floating_pool_id]}"
echo "Using floatingPool: $floating_pool_name ($floating_pool_id)"
echo "Using LB floating network: ${ext_net_name_by_id[$external_network_id]} ($external_network_id)"

echo
if [[ -n ${IMAGE_NAME:-} ]]; then
  image_name=$IMAGE_NAME
else
  echo "Available images:"
  openstack image list -f json | jq -r '.[] | select((.Name | ascii_downcase) | startswith("ubuntu")) | "- \(.Name) (\(.ID))"'
  image_name=$(openstack image list -f json | jq -r '[.[] | select(.Name | startswith("ubuntu"))] | sort_by(.Name) | last | .Name // empty')
fi
[[ -n $image_name ]] || { echo "ERROR: no ubuntu image found; set IMAGE_NAME."; exit 1; }
# sshUser = image property os_admin_user (older clients return properties as a "k='v', ..." string)
ssh_user=${SSH_USER:-$(openstack image show "$image_name" -f json | jq -r '.properties
  | if type == "object" then .os_admin_user else (capture("os_admin_user=.(?<u>[^\u0027,]*)").u) end // empty')}
ssh_user=${ssh_user:-ubuntu}
echo "Using image: $image_name (sshUser: $ssh_user)"

# --- Step 4: get user id by project name (best-effort heuristics) ------------
user_id=""
# Try direct: user name equals project name
if openstack user show "$project_name" >/dev/null 2>&1; then
  user_id=$(openstack user show "$project_name" -c id -f value)
else
  # Fallback: list users with role in this project and pick one matching name first, otherwise first enabled
  users_json=$(openstack user list --project "$project_id" -f json || echo '[]')
  user_id=$(echo "$users_json" | jq -r --arg pn "$project_name" '
      ([.[] | select(.Name==$pn) | .ID] // [])[0] // 
      ([.[] | select(.Enabled=="True") | .ID] // [])[0] // empty
  ')
fi

if [[ -z "${user_id:-}" ]]; then
  echo "WARNING: Could not determine a user in project '$project_name'. Leaving user_id empty."
fi

# --- Step 5: generate user password from project name ------------------------
FW_NAME=$(
/usr/sbin/hex_cli -c firmware list | awk '
/\[ACTIVE\]/{
    sub(/^[0-9]+:[ ]*/,"")
    sub(/[ ]*\[ACTIVE\].*/,"")
    print
}'
)

FW_DATE=$(echo "$FW_NAME" | awk -F'_' '{print $3}' | cut -d'-' -f1)

SECRET_SEED=$(awk -F': *' '/secret-seed/ {print $2}' /etc/policies/cubesys/cubesys1_0.yml)

if [[ "$FW_DATE" -ge 20260301 ]]; then
    USER_PASS=$(echo -n "$project_name$SECRET_SEED" | openssl dgst -sha1 | awk '{print $2}')
else
    USER_PASS=$(echo -n "$project_name" | openssl dgst -sha1 -hmac cube2022 | awk '{print $2}')
fi

# --- Step 6: ensure flavors exist -------------------------------------------
echo
echo "Available flavors:"
ensure_flavor appfw.medium --vcpus 8  --ram 8192  --disk 200 --property hw:cpu_cores=8  --public
ensure_flavor appfw.large  --vcpus 12 --ram 12288 --disk 200 --property hw:cpu_cores=12 --public
ensure_flavor appfw.xlarge --vcpus 16 --ram 16384 --disk 200 --property hw:cpu_cores=16 --public

# --- Step 8: ensure Manila share network for 'private-k8s' -------------------
sn_name="${project_name}-private-k8s"

# Try to read existing share network ID (empty if not found)
shareNetworkID="$(openstack share network show "$sn_name" -c id -f value 2>/dev/null || true)"

if [[ -z "${shareNetworkID:-}" ]]; then
  echo "Manila share network '$sn_name' not found. Creating..."

  # Per request: try specific network UUID first
  subnet_id=$(openstack network show $network_id -f json | jq -r '.subnets[0]')

  if [[ -z "${subnet_id:-}" ]]; then
    echo "WARNING: Provided network UUID returned no subnet. Falling back to selected netId: $network_id"
    subnet_id="$( openstack network show "$network_id" -f json 2>/dev/null | jq -r '.subnets[0] // empty' )"
  fi

  if [[ -z "${subnet_id:-}" ]]; then
    echo "ERROR: Could not determine a subnet_id for Manila share network creation."
    exit 1
  fi

  # Use the target project context
  export OS_PROJECT_NAME="$project_name"

  # Create the Manila share network
  openstack share network create --neutron-net-id "$network_id" --neutron-subnet-id "$subnet_id" --name "$sn_name"

  # Read back the ID
  shareNetworkID="$(openstack share network show "$sn_name" -c id -f value)"
else
  echo "Manila share network already exists: $sn_name ($shareNetworkID)"
fi
STATE_FILE="/etc/appliance/state/rke2_${project_name}_manila_init_done"

if [[ ! -f "$STATE_FILE" ]]; then
  IMAGE_NAME="manila-service-image"

  openstack image show "$IMAGE_NAME" >/dev/null 2>&1 || {
    echo "ERROR: Image '$IMAGE_NAME' not found. Please import  manila-service-image_yoga with CLI: image import_fs"
    echo "See https://docs.bigstack.co/docs/cubecos/storage/file/tenant_share."
    exit 1
  }
  echo "Please wait, initiate Manila share ..."
  SHARE_JSON=$(openstack share create \
    --share-network "$sn_name" \
    --share-type tenant_share_type \
    --name initiate \
    NFS 1 \
    --wait \
    -f json)

  SHARE_ID=$(echo "$SHARE_JSON" | jq -r '.id')

  if [[ -z "$SHARE_ID" || "$SHARE_ID" == "null" ]]; then
    echo "ERROR: Failed to create share"
    exit 1
  fi

  openstack share delete "$SHARE_ID"
  cubectl node exec -p "touch ${STATE_FILE}"
  echo "Initiate Manila share is done." 
fi

if [[ -z "${shareNetworkID:-}" ]]; then
  echo "ERROR: Failed to obtain shareNetworkID for '$sn_name'."
  exit 1
fi

write_files