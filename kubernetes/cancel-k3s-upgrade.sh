#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  echo "Usage: bash cancel-k3s-upgrade.sh <ssh-target> [--dry-run|--apply]" >&2
  echo "Default mode is --dry-run. --apply requires SSH access to the K3s server." >&2
  exit 2
}

MODE=dry-run
MODE_SET=0
TARGET=
for arg in "$@"; do
  case "$arg" in
    --dry-run|--apply)
      (( MODE_SET == 0 )) || usage
      MODE=${arg#--}
      MODE_SET=1
      ;;
    -*)
      usage
      ;;
    *)
      [[ -z "$TARGET" ]] || usage
      TARGET=$arg
      ;;
  esac
done
[[ -n "$TARGET" ]] || usage
command -v ssh >/dev/null 2>&1 || { echo "ERROR: ssh is required." >&2; exit 1; }

ssh "$TARGET" "CANCEL_MODE=$MODE bash -s" <<'REMOTE'
set -Eeuo pipefail

die() { echo "ERROR: $*" >&2; exit 1; }
[[ ${CANCEL_MODE:-} == dry-run || ${CANCEL_MODE:-} == apply ]] || die "Invalid mode."
command -v k3s >/dev/null 2>&1 || die "k3s is not installed."
command -v systemctl >/dev/null 2>&1 || die "systemctl is required."
if command -v kubectl >/dev/null 2>&1; then
  K=(kubectl)
else
  K=(k3s kubectl)
fi
k() { "${K[@]}" "$@"; }
systemctl is-active --quiet k3s || die "k3s is not active; refusing to modify upgrade state."

CURRENT_VERSION=$(k3s --version | awk 'NR == 1 {print $3}')
[[ "$CURRENT_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+\+k3s[0-9]+$ ]] \
  || die "Could not safely parse the installed K3s version: ${CURRENT_VERSION:-empty}"

nodes=$(k get nodes -o custom-columns='NAME:.metadata.name,READY:.status.conditions[?(@.type=="Ready")].status,VERSION:.status.nodeInfo.kubeletVersion' --no-headers)
[[ -n "$nodes" ]] || die "No Kubernetes nodes found."
while read -r name ready version; do
  [[ -n "$name" ]] || continue
  [[ "$ready" == True ]] || die "Node $name is not Ready."
  [[ "$version" == "$CURRENT_VERSION" ]] \
    || die "Node $name runs $version, not the local K3s version $CURRENT_VERSION; refusing a possibly partial upgrade."
done <<< "$nodes"

DESIRED_VERSION=$(k get clusters.management.cattle.io local -o jsonpath='{.spec.k3sConfig.kubernetesVersion}')
[[ -n "$DESIRED_VERSION" ]] || die "Rancher local cluster has no configured K3s version."

plan_list() {
  k get plans.upgrade.cattle.io -A -o custom-columns='NAMESPACE:.metadata.namespace,NAME:.metadata.name' --no-headers \
    | awk '$1 == "cattle-system" && ($2 == "k3s-master-plan" || $2 == "k3s-worker-plan") {print $2}'
}
job_list() {
  k get jobs -n cattle-system -o custom-columns='NAME:.metadata.name' --no-headers \
    | grep -E '^apply-k3s-(master|worker)-plan-' || true
}

jobs=$(job_list)
while read -r job; do
  [[ -n "$job" ]] || continue
  pods=$(k get pods -n cattle-system -l "job-name=$job" \
    -o custom-columns='NAME:.metadata.name,PHASE:.status.phase' --no-headers)
  while read -r pod phase; do
    [[ -n "$pod" ]] || continue
    [[ "$phase" == Pending ]] \
      || die "Upgrade job $job has a $phase pod ($pod); inspect it before canceling."
  done <<< "$pods"
done <<< "$jobs"

plans=$(plan_list)
printf 'K3s binary version: %s\n' "$CURRENT_VERSION"
printf 'Rancher desired version: %s\n' "$DESIRED_VERSION"
printf 'Upgrade plans: %s\n' "${plans:-none}"
printf 'Upgrade jobs: %s\n' "${jobs:-none}"

if [[ "$CANCEL_MODE" == dry-run ]]; then
  echo "Dry run only. Re-run with --apply to reset the desired version and remove these plans/jobs."
  exit 0
fi

k patch clusters.management.cattle.io local --type=merge \
  --patch="{\"spec\":{\"k3sConfig\":{\"kubernetesVersion\":\"$CURRENT_VERSION\"}}}"
k delete plans.upgrade.cattle.io -n cattle-system k3s-master-plan k3s-worker-plan \
  --ignore-not-found --wait=true --timeout=30s
while read -r job; do
  [[ -n "$job" ]] || continue
  k delete job -n cattle-system "$job" --ignore-not-found --wait=true --timeout=30s
done <<< "$jobs"

remaining_plans=
remaining_jobs=
for attempt in 1 2 3 4 5 6 7 8 9 10 11 12; do
  remaining_plans=$(plan_list)
  remaining_jobs=$(job_list)
  [[ -z "$remaining_plans" && -z "$remaining_jobs" ]] && break
  sleep 5
done
[[ -z "$remaining_plans" && -z "$remaining_jobs" ]] \
  || die "Rancher recreated upgrade plans/jobs; inspect the source configuration."
systemctl is-active --quiet k3s || die "k3s is not active after cancellation."
[[ "$(k3s --version | awk 'NR == 1 {print $3}')" == "$CURRENT_VERSION" ]] \
  || die "The installed K3s version changed during cancellation."
nodes=$(k get nodes -o custom-columns='NAME:.metadata.name,READY:.status.conditions[?(@.type=="Ready")].status,VERSION:.status.nodeInfo.kubeletVersion' --no-headers)
while read -r name ready version; do
  [[ -n "$name" ]] || continue
  [[ "$ready" == True && "$version" == "$CURRENT_VERSION" ]] \
    || die "Node $name is not Ready on $CURRENT_VERSION after cancellation."
done <<< "$nodes"
echo "Upgrade canceled. k3s remains active on $CURRENT_VERSION; all nodes are Ready."
REMOTE
