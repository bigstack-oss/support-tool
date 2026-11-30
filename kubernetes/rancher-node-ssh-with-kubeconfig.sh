#!/usr/bin/env bash
# SSH into a node-driver VM of a Rancher downstream cluster from a workstation, using the
# cluster's kubeconfig downloaded from Rancher. Pure bash + kubectl/base64/tar/ssh (macOS bash 3.2 ok).
# Key = secret <machine>-machine-state in Rancher's local cluster (same as UI "Download SSH Key").
set -uo pipefail

usage() {
  cat <<'EOF'
Usage: bash rancher-node-ssh-with-kubeconfig.sh -f KUBECONFIG [-tls 0|1] [MACHINE] [-- COMMAND...]
  -f KUBECONFIG  kubeconfig of the downstream cluster from Rancher (server https://<rancher>/k8s/clusters/<id>)
  -tls 1         verify Rancher's certificate (default); 0 = skip verification
  MACHINE        CAPI machine name; omitted: list the cluster's machines and ask
  COMMAND        run instead of a login shell
Env: NS=fleet-default  SSH_IP=<ip> (connect here instead of the IP Rancher uses, e.g. a floating IP)
EOF
  exit 1
}
die() { echo "ERROR: $*" >&2; exit 1; }

KCFG= TLS=1 MACHINE=
while (( $# )); do
  case $1 in
    -f) (( $# >= 2 )) || usage; KCFG=$2; shift 2 ;;
    -tls) (( $# >= 2 )) || usage; TLS=$2; shift 2 ;;
    -h|--help) usage ;;
    --) shift; break ;;
    -*) usage ;;
    *) [[ -z $MACHINE ]] || usage; MACHINE=$1; shift ;;
  esac
done
[[ -n $KCFG && -r $KCFG ]] || usage
[[ $TLS == 0 || $TLS == 1 ]] || usage
[[ -z $MACHINE || $MACHINE =~ ^[a-z0-9][a-z0-9.-]*$ ]] || die "invalid machine name: $MACHINE"
for c in kubectl base64 tar ssh; do command -v "$c" >/dev/null || die "$c required"; done
NS=${NS:-fleet-default}

SERVER=$(sed -n 's/^[[:space:]]*server:[[:space:]]*"\{0,1\}\([^"]*\/k8s\/clusters\/[^"[:space:]]*\)"\{0,1\}[[:space:]]*$/\1/p' "$KCFG" | head -1)
[[ -n $SERVER ]] || die "no Rancher server (https://<rancher>/k8s/clusters/<id>) in $KCFG"
RANCHER=${SERVER%%/k8s/clusters/*}
CID=${SERVER##*/k8s/clusters/}; CID=${CID%%/*}

TMP=$(mktemp -d) || die "mktemp failed"
chmod 700 "$TMP"
trap 'rm -rf "$TMP"' EXIT

# Machines and their secrets live in Rancher's local cluster: same token, path /k8s/clusters/local.
if (( TLS )); then
  k() { kubectl --kubeconfig "$KCFG" --server "$RANCHER/k8s/clusters/local" "$@"; }
else
  # --insecure-skip-tls-verify conflicts with the kubeconfig's CA data, so write a token-only kubeconfig.
  TOKEN=$(sed -n 's/^[[:space:]]*token:[[:space:]]*"\{0,1\}\([^"[:space:]]*\)"\{0,1\}[[:space:]]*$/\1/p' "$KCFG" | head -1)
  [[ -n $TOKEN ]] || die "no token in $KCFG"
  cat > "$TMP/kubeconfig" <<EOF
apiVersion: v1
kind: Config
clusters:
- name: rancher
  cluster:
    server: "$RANCHER/k8s/clusters/local"
    insecure-skip-tls-verify: true
users:
- name: rancher
  user:
    token: "$TOKEN"
contexts:
- name: rancher
  context: {cluster: rancher, user: rancher}
current-context: rancher
EOF
  unset TOKEN
  k() { kubectl --kubeconfig "$TMP/kubeconfig" "$@"; }
fi

ROWS=$(k -n "$NS" get clusters.provisioning.cattle.io \
  -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.clusterName}{"\n"}{end}') ||
  die "cannot read clusters in Rancher local cluster ($RANCHER, namespace $NS); the kubeconfig's user needs access there"
CLUSTER=$(awk -F'\t' -v id="$CID" '$2 == id {print $1}' <<< "$ROWS")
[[ -n $CLUSTER ]] || die "no cluster in $NS with id $CID"

if [[ -z $MACHINE ]]; then
  rows=()
  while IFS= read -r l; do rows+=("$l"); done < <(k -n "$NS" get machines.cluster.x-k8s.io \
    -l "cluster.x-k8s.io/cluster-name=$CLUSTER" --no-headers \
    -o custom-columns='NAME:.metadata.name,PHASE:.status.phase,NODE:.status.nodeRef.name')
  (( ${#rows[@]} )) || die "no machines in cluster $CLUSTER"
  echo "cluster $CLUSTER ($CID):"
  for i in "${!rows[@]}"; do printf '%3d  %s\n' $((i + 1)) "${rows[i]}"; done
  read -rp "Machine number: " i
  [[ $i =~ ^[0-9]+$ ]] && (( i >= 1 && i <= ${#rows[@]} )) || die "invalid choice: $i"
  MACHINE=${rows[i - 1]%% *}
fi

# extractedConfig = base64 tar.gz of the docker-machine dir: .../machines/<machine>/{id_rsa,config.json}
mkdir -m 700 "$TMP/state"
k -n "$NS" get secret "$MACHINE-machine-state" -o jsonpath='{.data.extractedConfig}' |
  base64 -d 2>/dev/null | tar -xzf - -C "$TMP/state" 2>/dev/null
KEY=$(find "$TMP/state" -type f -path "*/machines/$MACHINE/id_rsa" | head -1)
[[ -n $KEY ]] || die "no SSH key in secret $NS/$MACHINE-machine-state (not a node-driver machine, or not created yet)"
chmod 600 "$KEY"

CFG=${KEY%/id_rsa}/config.json
jval() { sed -n "s/.*\"$1\":[[:space:]]*\"\{0,1\}\([^\",}]*\)\"\{0,1\}.*/\1/p" "$CFG" 2>/dev/null | head -1; }
SSH_USER=$(jval SSHUser); SSH_USER=${SSH_USER:-root}
SSH_PORT=$(jval SSHPort); SSH_PORT=${SSH_PORT:-22}
IP=${SSH_IP:-$(jval IPAddress)}
[[ -n $IP ]] || IP=$(k -n "$NS" get machines.cluster.x-k8s.io "$MACHINE" \
  -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null | awk '{print $1}')
[[ -n $IP ]] || die "no IP for $MACHINE; set SSH_IP"

# These come from cluster objects: never let them turn into ssh options.
[[ $SSH_USER =~ ^[a-z_][a-z0-9_.-]*$ ]] || die "refusing sshUser '$SSH_USER'"
[[ $SSH_PORT =~ ^[0-9]+$ ]] && (( SSH_PORT >= 1 && SSH_PORT <= 65535 )) || die "refusing sshPort '$SSH_PORT'"
[[ $IP =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ || $IP =~ ^[0-9a-fA-F:]+:[0-9a-fA-F:]*$ ]] || die "refusing IP '$IP'"

echo "$CLUSTER/$MACHINE: $SSH_USER@$IP:$SSH_PORT"
# No exec: the trap must delete the key afterwards.
ssh -i "$KEY" -p "$SSH_PORT" -l "$SSH_USER" -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -- "$IP" "$@"
