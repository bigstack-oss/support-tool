#!/usr/bin/env bash
# Standalone k3s upgrade for the local k3s cluster of Rancher / CubeCOS (1cc or 3cc), one minor version at a time.
# download: on any online host (Linux/macOS), fetch k3s binary + airgap images + checksums for each minor.
# upgrade : on a controller as root, step every control-plane node through each minor, one node at a time.
# No other script needed. Not tested on a real CubeCOS cluster.
set -Eeuo pipefail
umask 077
RELEASE=2026.12.16.50041   # YYYY.MM.DD.<seconds since local midnight>; set when released

die() { echo "ERROR: $*" >&2; exit 1; }
dur() { printf '%dm%02ds' $(($1 / 60)) $(($1 % 60)); }   # seconds -> 3m07s
need() { command -v "$1" >/dev/null || die "Required command: $1"; }
LOG_DIR=${LOG_DIR:-/var/log/kubernetes}
# Shared CephFS (glance) when mounted, else ./k3s-images; K3S_LADDER_DIR overrides.
DEFAULT_DIR=${K3S_LADDER_DIR:-$([[ -d /mnt/cephfs/glance ]] && echo /mnt/cephfs/glance/k3s-images || echo ./k3s-images)}
DATA=${K3S_DATA:-/var/lib/rancher/k3s}
export KUBECONFIG=${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}
SSHO=(-o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new)

usage() {
  cat <<'HELP'
Usage:
  k3s-upgrade.sh download [DIR] [all|MINOR...]  online host: latest patch of each minor into DIR (default /mnt/cephfs/glance/k3s-images)
                                             all = every minor from 1.27 to the newest k3s release; MINOR like 1.27, several allowed
                                             (default: 1.27 1.28 1.29 1.30 1.31 1.32); NO_AIRGAP=yes skips the airgap images
  k3s-upgrade.sh upgrade DIR [--to 1.29] [--dry-run] [--yes]
                                             controller, as root: DIR from download, copied to every controller as needed.
                                             Steps every control-plane node through each minor above the lowest running one,
                                             up to --to (default: the highest minor in DIR). One node at a time; the next
                                             minor starts only when every node is Ready on the current one.
  k3s-upgrade.sh preflight [DIR] [--to 1.29]   same as upgrade --dry-run: checks only, nothing changed
  k3s-upgrade.sh                             on a terminal: menu 1 upgrade, 2 download, 3 preflight; asks directory, minors, target
  k3s-upgrade.sh --version | --help
Each node step: verify checksums, stop k3s, keep the old binary as <k3s>.<old version>, install the new one, copy the airgap
images to <data>/agent/images, write <data>/cube-k3s-version, start k3s, wait for Ready + /readyz (K3S_STEP_TIMEOUT=900 s).
At the end (also when there is nothing to upgrade) Rancher's desired k3s version of the local cluster is set to the running one, so
the Rancher UI no longer warns "selected version is lower than the actual version" (RANCHER_SYNC=no skips; never fails the run).
Before the first step: etcd snapshot on this node (SKIP_ETCD_SNAPSHOT=yes skips). Re-running skips nodes already upgraded.
Needs: kubectl, jq, systemctl; ssh as root between controllers (key based) when there is more than one. On a terminal it asks once, then runs detached (setsid nohup; CubeCOS has no tmux) and follows the output; DETACH=no runs in place.
Interruptions: Rancher and other workloads see short outages while a server restarts. k3s cannot be downgraded across minors:
restore the old binary and an etcd snapshot (k3s server --cluster-reset --cluster-reset-restore-path=<file>) if a step fails.
HELP
}

sha() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
# Check the files of one version directory against its sha256sum-amd64.txt.
verify_dir() {
  local d=$1 f want
  [[ -f $d/sha256sum-amd64.txt && -f $d/k3s ]] || { echo "missing k3s or sha256sum-amd64.txt in $d" >&2; return 1; }
  for f in k3s k3s-airgap-images-amd64.tar.zst; do
    [[ -f $d/$f ]] || continue
    want=$(awk -v f="$f" '$2 == f || $2 == "*" f {print $1}' "$d/sha256sum-amd64.txt")
    [[ -n $want && $(sha "$d/$f") == "$want" ]] || { echo "checksum mismatch: $d/$f" >&2; return 1; }
  done
}

# Every minor from 1.27 up to the newest k3s channel, one per line (channels JSON on stdin).
all_minors() {
  python3 -c 'import sys,json
m=sorted({int(c["id"][3:]) for c in json.load(sys.stdin)["data"] if c["id"].startswith("v1.") and c["id"][3:].isdigit() and int(c["id"][3:])>=27})
print("\n".join("1.%d"%x for x in m))'
}
download() {
  local dir=$DEFAULT_DIR a m latest v tag f ch url all=no
  local -a minors=()
  for a in "$@"; do if [[ $a == all ]]; then all=yes; elif [[ $a =~ ^1\.[0-9]+$ ]]; then minors+=("$a"); else dir=$a; fi; done
  need curl; need python3
  ch=$(curl -fsS --max-time 30 https://update.k3s.io/v1-release/channels) || die 'Cannot reach update.k3s.io (this step needs internet).'
  if [[ $all == yes ]]; then
    minors=(); while read -r m; do minors+=("$m"); done < <(all_minors <<< "$ch")
    ((${#minors[@]})) || die 'No k3s minors found in the channel list.'
    echo "all: ${minors[*]}"
  fi
  ((${#minors[@]})) || minors=(1.27 1.28 1.29 1.30 1.31 1.32)
  for m in "${minors[@]}"; do
    latest=$(python3 -c 'import sys,json; print(next(c["latest"] for c in json.load(sys.stdin)["data"] if c["id"]==sys.argv[1]))' "v$m" <<< "$ch") || die "No k3s channel v$m."
    v=${latest%%+*}; tag=${latest//+/%2B}
    mkdir -p "$dir/$v"; echo "$latest" > "$dir/$v/version.txt"
    for f in sha256sum-amd64.txt k3s k3s-airgap-images-amd64.tar.zst; do
      [[ $f != k3s-airgap-images-amd64.tar.zst || ${NO_AIRGAP:-no} != yes ]] || continue
      [[ ! -s $dir/$v/$f || $f == sha256sum-amd64.txt ]] || { verify_dir "$dir/$v" 2>/dev/null && continue; }
      url=https://github.com/k3s-io/k3s/releases/download/$tag/$f
      echo "[$latest] $f"
      curl -fL --retry 3 --connect-timeout 20 -sS -o "$dir/$v/$f.part" "$url" && mv "$dir/$v/$f.part" "$dir/$v/$f" || die "download failed: $url"
    done
    verify_dir "$dir/$v" || die "$latest failed verification."
    chmod +x "$dir/$v/k3s"
  done
  echo "Done: $dir (k3s version dirs: $(cd "$dir" && ls -d v1.* | tr '\n' ' '))"
}

# ---------------------------------------------------------------- upgrade
minor_of() { local v=${1#v}; v=${v#1.}; echo "${v%%.*}"; }
node_version() { kubectl get node "$1" -o jsonpath='{.status.nodeInfo.kubeletVersion}'; }
node_ready() { [[ $(kubectl get node "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null) == True ]]; }
is_local() { [[ $1 == "$(hostname -s)" || $1 == "$(hostname)" ]]; }
# Version directories in $1, ascending, highest patch of each minor.
ladder() {
  local d
  for d in "$1"/v1.*; do if [[ -f $d/k3s ]]; then basename "$d"; fi; done | sort -t. -k2,2n -k3,3n \
    | awk -F. '{ m = $2; last[m] = $0; if (!(m in seen)) { seen[m] = 1; order[++n] = m } } END { for (i = 1; i <= n; i++) print last[order[i]] }'
}
pf() { printf '  %-5s %-18s %s\n' "$1" "$2" "$3"; [[ $1 == OK ]] || PF_FAIL=$((PF_FAIL + 1)); }

# Run by bash on each node: args = version dir, directory holding the version dirs, k3s data dir.
STEP=$(cat <<'EOS'
set -euo pipefail
v=$1; d=$2/$1; data=$3
bin=$(readlink -f "$(command -v k3s)")
(cd "$d" && grep -E ' \*?(k3s|k3s-airgap-images-amd64\.tar\.zst)$' sha256sum-amd64.txt | sha256sum -c --ignore-missing -) >/dev/null
chmod +x "$d/k3s"
new=$("$d/k3s" --version | awk 'NR==1 {print $3}')
[[ $new == "$v"+* || $new == "$v" ]] || { echo "$d/k3s is $new, expected $v" >&2; exit 1; }
old=$(k3s --version | awk 'NR==1 {print $3}')
systemctl stop k3s
cp -a "$bin" "$bin.$old"
install -m 0755 "$d/k3s" "$bin"
if [ -f "$d/k3s-airgap-images-amd64.tar.zst" ]; then mkdir -p "$data/agent/images"; cp "$d/k3s-airgap-images-amd64.tar.zst" "$data/agent/images/"; fi
mkdir -p "$data"; echo "$new" > "$data/cube-k3s-version"
systemctl start k3s
echo "$(hostname): k3s $old -> $new (old binary kept as $bin.$old)"
EOS
)

step_node() {
  local name=$1 ip=$2 v=$3 t=$SECONDS
  if is_local "$name"; then bash -s -- "$v" "$DIR" "$DATA" <<< "$STEP"
  else
    ssh "${SSHO[@]}" "root@$ip" "mkdir -p '$DIR/$v'" && scp -q "${SSHO[@]}" "$DIR/$v"/* "root@$ip:$DIR/$v/" \
      && ssh "${SSHO[@]}" "root@$ip" "bash -s -- '$v' '$DIR' '$DATA'" <<< "$STEP" \
      || die "step on $name ($ip) failed; if k3s is stopped there: restore <k3s>.<old version> and start it, or restore the etcd snapshot."
  fi
  wait_node "$name" "$v"
  echo "  $name $v took $(dur $((SECONDS - t)))"
}
wait_node() {
  local name=$1 v=$2 until cur
  until=$(( $(date +%s) + ${K3S_STEP_TIMEOUT:-900} ))
  while (( $(date +%s) < until )); do
    cur=$(node_version "$name" 2>/dev/null || true)
    if [[ $cur == "$v"* ]] && node_ready "$name" && kubectl get --raw=/readyz >/dev/null 2>&1; then echo "  $name Ready on $cur"; return 0; fi
    sleep "${K3S_POLL:-5}"
  done
  die "$name is not Ready on $v after ${K3S_STEP_TIMEOUT:-900}s; check journalctl -u k3s there, fix it and re-run (finished nodes are skipped)."
}

# Rancher keeps its own "desired" k3s version (spec.k3sConfig.kubernetesVersion, written at install). After a manual upgrade it is
# stale and the UI (Edit Config) warns "selected version is lower than the actual version"; saving that dialog could start a
# system-upgrade-controller plan. Make it equal to the running version. Never fails the upgrade. RANCHER_SYNC=no skips.
sync_rancher() {
  local want have
  [[ ${RANCHER_SYNC:-yes} == yes ]] || return 0
  want=$(node_version "${NAMES[0]}"); have=$(kubectl get clusters.management.cattle.io local -o jsonpath='{.spec.k3sConfig.kubernetesVersion}' 2>/dev/null || true)
  [[ -n $have && $have != "$want" ]] || return 0   # no Rancher local cluster, or already in step
  if kubectl patch clusters.management.cattle.io local --type merge -p "{\"spec\":{\"k3sConfig\":{\"kubernetesVersion\":\"$want\"}}}" >/dev/null 2>&1
  then echo "Rancher local cluster desired k3s version: $have -> $want."
  else echo "WARNING: could not set Rancher's desired k3s version ($have). Do not Save the local cluster's Edit Config dialog. Manual: kubectl patch clusters.management.cattle.io local --type merge -p '{\"spec\":{\"k3sConfig\":{\"kubernetesVersion\":\"$want\"}}}'" >&2; fi
}

# On a terminal (not tmux/screen): after the confirmation re-run this upgrade detached (setsid nohup) and follow its output.
# Ctrl-C or a dropped SSH session stops only the view; k3s is never left mid-step by it. DETACH=no runs in place.
detach_run() {
  [[ ${DETACH:-yes} == yes && -z ${K3S_DETACHED:-}${TMUX:-}${STY:-} && -t 0 ]] || return 0
  local dir=$LOG_DIR out self pid tailpid rc
  { mkdir -p "$dir" && [[ -w $dir ]]; } 2>/dev/null || dir=/tmp
  out=$dir/k3s-upgrade-$(date +%Y%m%d-%H%M%S).out
  self=${K3S_SELF:-$(cd "$(dirname "$0")" && pwd)/$(basename "$0")}
  ( umask 077; : > "$out" )
  K3S_DETACHED=1 $(command -v setsid || true) nohup bash "$self" upgrade "$@" --yes > "$out" 2>&1 < /dev/null &
  pid=$!
  echo "Upgrade running detached (pid $pid). Output: $out"
  echo "Ctrl-C or a dropped SSH session stops only this view. Follow again: tail -f $out"
  tail -n +1 -f "$out" & tailpid=$!
  trap 'kill $tailpid 2>/dev/null; echo; echo "Left the view. The upgrade (pid '"$pid"') keeps running: tail -f '"$out"'"; exit 130' INT TERM HUP
  wait "$pid"; rc=$?
  sleep 1; kill $tailpid 2>/dev/null
  trap - INT TERM HUP
  exit "$rc"
}

upgrade() {
  local to= dry=no yes=${APPLY:-no} a i v cur lo hi name ip minors_have
  local -a orig=("$@")
  local -a steps=() NAMES=() IPS=()
  DIR=$DEFAULT_DIR
  while (( $# )); do
    case $1 in
      --to) to=${2:-}; shift 2;;
      --dry-run) dry=yes; shift;;
      --yes) yes=yes; shift;;
      -*) die "Unknown option: $1";;
      *) DIR=$1; shift;;
    esac
  done
  [[ -d $DIR ]] || die "No ladder directory $DIR; run download first or give it: k3s-upgrade.sh upgrade DIR"
  DIR=$(cd "$DIR" && pwd)
  [[ $DIR =~ ^/[A-Za-z0-9._/-]+$ ]] || die "Unsafe characters in $DIR"
  [[ -z $to || $to =~ ^1\.[0-9]+$ ]] || die '--to must look like 1.29'
  PF_FAIL=0
  echo "Preflight, k3s ladder from $DIR:"
  for a in kubectl jq; do command -v "$a" >/dev/null || pf FAIL "command $a" 'missing'; done
  [[ $dry == yes ]] || command -v systemctl >/dev/null || pf FAIL 'command systemctl' 'missing'
  [[ $dry == yes || $(id -u) == 0 || ${K3S_UPGRADE_TEST:-no} == yes ]] || pf FAIL root 'run as root'
  (( PF_FAIL == 0 )) || die 'Preflight failed.'
  kubectl get nodes >/dev/null 2>&1 || die "kubectl cannot reach the cluster (KUBECONFIG=$KUBECONFIG); run on a k3s controller."
  while IFS=$'\t' read -r name ip; do
    [[ -n $name ]] || continue; NAMES+=("$name"); IPS+=("$ip")
  done < <(kubectl get nodes -l node-role.kubernetes.io/control-plane -o json \
    | jq -r '.items[] | [.metadata.name, ([.status.addresses[] | select(.type=="InternalIP") | .address] | first)] | @tsv')
  ((${#NAMES[@]})) || die 'No control-plane nodes found.'
  lo=999; hi=0
  for i in "${!NAMES[@]}"; do
    name=${NAMES[$i]}; ip=${IPS[$i]}; cur=$(node_version "$name")
    (( $(minor_of "$cur") >= lo )) || lo=$(minor_of "$cur")
    (( $(minor_of "$cur") <= hi )) || hi=$(minor_of "$cur")
    if node_ready "$name"; then pf OK "node $name" "$cur Ready"; else pf FAIL "node $name" "$cur NOT Ready: fix it first"; fi
    if is_local "$name"; then command -v k3s >/dev/null || pf FAIL "k3s $name" 'k3s not found'
    elif ssh "${SSHO[@]}" "root@$ip" 'command -v k3s >/dev/null && command -v systemctl >/dev/null' 2>/dev/null; then pf OK "ssh $name" "root@$ip"
    else pf FAIL "ssh $name" "cannot ssh root@$ip with a key, or k3s missing there"; fi
  done
  (( hi - lo <= 1 )) || pf FAIL skew "servers are $((hi - lo)) minors apart; bring them within one minor first"
  minors_have=$(ladder "$DIR" | tr '\n' ' ')
  [[ -n $to ]] || to=1.$(ladder "$DIR" | tail -1 | awk -F. '{print $2}')
  for ((i = lo + 1; i <= ${to#1.}; i++)); do
    v=$(ladder "$DIR" | awk -F. -v m="$i" '$2 == m')
    if [[ -z $v ]]; then pf FAIL "v1.$i" "not in $DIR (have: $minors_have); run download on an online host"
    elif verify_dir "$DIR/$v" 2>/dev/null; then pf OK "$v" "checksums match"; steps+=("$v")
    else pf FAIL "$v" "checksum or files wrong in $DIR/$v"; fi
  done
  (( PF_FAIL == 0 )) || die 'Preflight has FAIL items (above); fix them and run again.'
  ((${#steps[@]})) || { echo "Nothing to do: lowest node is on v1.$lo, target v$to."; [[ $dry == yes ]] || sync_rancher; return 0; }
  echo "Plan: ${steps[*]}  x ${#NAMES[@]} node(s): ${NAMES[*]}, one node at a time."
  [[ $dry == no ]] || { echo 'Dry run: nothing changed.'; return 0; }
  if [[ $yes != yes ]]; then read -r -p 'Proceed? [y/N] ' a; [[ $a == [Yy]* ]] || die 'Cancelled.'; fi
  detach_run "${orig[@]}"
  trap '' HUP
  UP_START=$SECONDS; UP_START_TS=$(date '+%F %T %Z')   # after the confirmation: waiting for the prompt is not upgrade time
  trap 'rc=$?; echo "Upgrade $( ((rc == 0)) && echo finished || echo "STOPPED (exit $rc)" ): total $(dur $((SECONDS - UP_START))) ($UP_START_TS -> $(date "+%F %T %Z"))"' EXIT
  if [[ ${SKIP_ETCD_SNAPSHOT:-no} == yes ]]; then echo 'WARNING: SKIP_ETCD_SNAPSHOT=yes; no etcd snapshot.' >&2
  else k3s etcd-snapshot save --name "pre-k3s-ladder-$(date +%Y%m%d-%H%M%S)" >/dev/null || die 'etcd snapshot failed (sqlite? SKIP_ETCD_SNAPSHOT=yes); nothing changed.'; echo 'etcd snapshot taken (k3s etcd-snapshot ls).'; fi
  for v in "${steps[@]}"; do
    echo "== $v"
    for i in "${!NAMES[@]}"; do
      cur=$(node_version "${NAMES[$i]}")
      if (( $(minor_of "$cur") >= $(minor_of "$v") )); then echo "  ${NAMES[$i]} already on $cur"; continue; fi
      step_node "${NAMES[$i]}" "${IPS[$i]}" "$v"
    done
  done
  echo "All control-plane nodes: $(kubectl get nodes -l node-role.kubernetes.io/control-plane -o jsonpath='{.items[*].status.nodeInfo.kubeletVersion}')"
  sync_rancher
}

# No arguments on a terminal: ask what to do, like rancher-upgrade.sh. Sets M_ACTION and M_ARGS for main.
menu() {
  local c d t m i
  local -a have=()
  M_ARGS=()
  printf '1. Upgrade k3s (one minor at a time)\n2. Download k3s packages (online host)\n3. Preflight check (read-only, upgrade --dry-run)\n'
  read -r -p 'Select [1-3]: ' c || die 'Cancelled.'
  case $c in
    1|3)
      M_ACTION=upgrade
      read -r -p "Package directory [$DEFAULT_DIR]: " d; d=${d:-$DEFAULT_DIR}
      [[ -d $d ]] || die "No package directory $d; use 2 (download) first, or give the right path."
      while IFS= read -r m; do have+=("$m"); done < <(ladder "$d")
      ((${#have[@]})) || die "No k3s versions in $d (use 2 to download)."
      printf 'Packages in %s:\n' "$d"
      for i in "${!have[@]}"; do printf '%3d. %s\n' $((i + 1)) "${have[$i]}"; done
      while :; do
        read -r -p "Upgrade up to number [${#have[@]}, the highest]: " t; t=${t:-${#have[@]}}
        [[ $t =~ ^[1-9][0-9]{0,2}$ ]] && (( t <= ${#have[@]} )) && break
        echo "Enter a number from 1 to ${#have[@]}."
      done
      m=${have[t-1]#v}; m=${m%.*}
      M_ARGS=("$d" --to "$m")
      if [[ $c == 3 ]]; then M_ARGS+=(--dry-run); fi;;
    2)
      M_ACTION=download
      read -r -p "Download directory [$DEFAULT_DIR]: " d; d=${d:-$DEFAULT_DIR}
      printf 'Minors:\n1. 1.27 - 1.32 (default)\n2. All, up to the newest k3s release\n3. Choose (e.g. 1.31 1.32)\n'
      read -r -p 'Select [1]: ' t
      case ${t:-1} in
        1) M_ARGS=("$d");;
        2) M_ARGS=("$d" all);;
        3) read -r -p 'Minors: ' t; [[ -n $t ]] || die 'No minor given.'
           for m in $t; do [[ $m =~ ^1\.[0-9]+$ ]] || die "Bad minor: $m (like 1.31)"; done
           # shellcheck disable=SC2206
           M_ARGS=("$d" $t);;
        *) die 'Unknown option.';;
      esac;;
    *) die 'Unknown option.';;
  esac
}

main() {
  local action=${1:-}; shift || true
  if [[ -z $action ]]; then
    [[ -t 0 ]] || { usage; return 1; }
    menu; action=$M_ACTION; set -- "${M_ARGS[@]}"
  fi
  case $action in
    --version|version) echo "k3s-upgrade.sh release $RELEASE"; return;;
    -h|--help|help) usage; return;;
    preflight) action=upgrade; set -- "$@" --dry-run;;
  esac
  case $action in
    download) download "$@";;
    upgrade)
      if [[ $(id -u) == 0 ]] && mkdir -p "$LOG_DIR" 2>/dev/null; then
        exec > >(tee -a "$LOG_DIR/k3s-upgrade-$(date +%Y%m%d-%H%M%S).log") 2>&1
        echo "k3s-upgrade.sh release $RELEASE"
      fi
      [[ ${DETACH:-yes} == yes || -n ${TMUX:-}${STY:-} || ! -t 0 ]] || echo 'WARNING: DETACH=no outside tmux/screen: a dropped SSH session can leave k3s stopped mid-step.' >&2
      upgrade "$@";;
    *) die 'Unknown action; use --help.';;
  esac
}
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
