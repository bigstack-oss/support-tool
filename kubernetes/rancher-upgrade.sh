#!/usr/bin/env bash
# Standalone Rancher online/offline upgrade, rollback and package download.
# No companion shell scripts required. Sourceable for tests.
set -Eeuo pipefail
umask 077

die() { echo "ERROR: $*" >&2; exit 1; }
LOG_DIR=${LOG_DIR:-/var/log/kubernetes}   # run logs, backups and recovery records
# Copy everything this run prints to $LOG_DIR/<NAME>-<what>-<timestamp>.log; warn and go on if not writable.
start_log() {
  { mkdir -p "$LOG_DIR" && touch "$LOG_DIR/.w" && rm -f "$LOG_DIR/.w"; } 2>/dev/null \
    || { echo "WARN: $LOG_DIR not writable; no log file" >&2; return 0; }
  LOG_FILE=$LOG_DIR/rancher-upgrade-$1-$(date +%Y%m%d-%H%M%S).log
  exec > >(tee -a "$LOG_FILE") 2> >(tee -a "$LOG_FILE" >&2)   # stderr stays stderr
  echo "log: $LOG_FILE"
}
need() { command -v "$1" >/dev/null || die "Required command: $1"; }
number() {
  local v=${1#v} a b c
  [[ "$v" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || return 1
  IFS=. read -r a b c <<< "$v"
  (( a < 100 && b < 1000 && c < 1000 )) || return 1
  echo "$((a * 1000000 + b * 1000 + c))"
}
validate_version() {
  local n
  n=$(number "$1") || die "Invalid version: $1"
  (( n >= 2011016 && n <= 2015003 )) || die 'Version must be between v2.11.16 and v2.15.3.'
}
fetch() { curl -fLsS --proto '=https' --retry 3 --connect-timeout 30 "$1" -o "$2.part" && mv "$2.part" "$2"; }
h() { helm --kubeconfig "$KUBECONFIG" -n cattle-system "$@"; }
k() { kubectl --kubeconfig "$KUBECONFIG" "$@"; }
chart_version() { helm show chart "$1" | awk '/^appVersion:/ {gsub(/["\047]/,"",$2); sub(/^v/,"",$2);print $2}'; }

controllers() {
  local output name ip role extra octet
  output=$(cubectl node list -r control) || die 'Controller discovery failed.'
  NODES=()
  while IFS=, read -r name ip role extra; do
    [[ -z "$name$ip$role$extra" ]] && continue
    ip=${ip//$'\r'/}; role=${role//$'\r'/}
    [[ -n "$name" && "$role" == control* && -z "$extra" && "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Invalid controller row: $name,$ip,$role"
    local -a octets
    IFS=. read -r -a octets <<< "$ip"
    for octet in "${octets[@]}"; do (( 10#$octet <= 255 )) || die "Invalid controller IP: $ip"; done
    [[ " ${NODES[*]:-} " == *" $ip "* ]] || NODES+=("$ip")
  done <<< "$output"
  ((${#NODES[@]} > 0)) || die 'No controllers found.'
  echo "Controllers (${#NODES[@]}): ${NODES[*]}"
}

# Verify exactly the files referenced by the inventory, not merely a subset of
# checksums. A missing file is repairable; corruption is a hard failure.
package_state() {
  python3 - "$BUNDLE" "$TARGET" <<'PY'
import hashlib,os,pathlib,re,sys
from concurrent.futures import ThreadPoolExecutor
p=pathlib.Path(sys.argv[1]); v=sys.argv[2]
def filehash(f):
 h=hashlib.sha256()
 with f.open('rb') as stream:
  for chunk in iter(lambda: stream.read(1024*1024), b''): h.update(chunk)
 return h.hexdigest()
required=[f'rancher-{v}.tgz','images.tsv','selected-images.txt','scope.txt']
if not (p/'SHA256SUMS').is_file(): sys.exit(10)
try:
 sums={}
 for line in (p/'SHA256SUMS').read_text().splitlines():
  digest,name=line.split(None,1); name=name.lstrip('*'); name=name.removeprefix('./')
  if not re.fullmatch('[0-9a-f]{64}',digest) or pathlib.PurePosixPath(name).is_absolute() or '..' in pathlib.PurePosixPath(name).parts: raise ValueError('invalid checksum entry')
  sums[name]=digest
 missing=False; present=[]
 for name,digest in sums.items():
  f=p/name
  if not f.is_file(): missing=True; continue
  if not any(f.resolve().is_relative_to(r) for r in (p.resolve(),(p/'images').resolve())): raise ValueError('file escapes bundle')
  present.append((name,digest))
 # Hash only on download and --verify (VERIFY_FULL=1); upgrade/upload trust that and check presence/inventory.
 quick=not os.environ.get('VERIFY_FULL')
 # hashlib releases the GIL on large reads, so threads use several cores.
 if not quick:
  with ThreadPoolExecutor(8) as pool:
   for i,((name,digest),got) in enumerate(zip(present,pool.map(lambda nd: filehash(p/nd[0]),present)),1):
    print(f'\r[verify {i}/{len(present)}]',end='\n' if i==len(present) else '',file=sys.stderr,flush=True)
    if got!=digest: print(file=sys.stderr); raise ValueError('checksum mismatch: '+name)
 if not (p/'images.tsv').is_file(): sys.exit(10)
 rows=[line.split('\t') for line in (p/'images.tsv').read_text().splitlines()]
 if not rows: raise ValueError('empty image inventory')
 refs=[]
 for ref,file in rows:
  if not re.fullmatch(r'[A-Za-z0-9._/-]+:[A-Za-z0-9._-]+',ref): raise ValueError('invalid image reference')
  if not re.fullmatch(r'images/[A-Za-z0-9._-]+\.tar',file): raise ValueError('invalid archive path')
  refs.append(ref); required.append(file)
 if f'rancher/rancher:v{v}' not in refs or f'rancher/rancher-agent:v{v}' not in refs: raise ValueError('server/agent missing from inventory')
 if (p/'selected-images.txt').is_file() and set(refs)!=set((p/'selected-images.txt').read_text().splitlines()): raise ValueError('image inventory/list mismatch')
 for name in required:
  if name not in sums: raise ValueError('file not covered by checksums: '+name)
  if not (p/name).is_file(): missing=True
 if missing: sys.exit(10)
except (ValueError,OSError) as e:
 print('Package rejected: '+str(e),file=sys.stderr); sys.exit(11)
PY
}
write_sums() {
  (cd "$BUNDLE" || exit 1
   list=$({ find . -path ./images -prune -o -type f ! -name SHA256SUMS ! -name staged.sha256 ! -name .stage-failed ! -name '*.part' -print; cut -f2 images.tsv | sed 's#^#./#'; } | sort -u)
   tr '\n' '\0' <<< "$list" | xargs -0 -n 1 -P "${PARALLEL:-10}" sha256sum \
     | awk -v t="$(grep -c . <<< "$list")" '{print; printf "\r[checksum %d/%d]%s", NR, t, (NR==t ? "\n" : "") > "/dev/stderr"; fflush("/dev/stderr")}' \
     | sort -k2 > SHA256SUMS.part && mv SHA256SUMS.part SHA256SUMS)
}

# Rancher CLI matching the package (CLI_VERSION overrides). Never blocks a server package.
fetch_cli() {
  [[ ${UPDATE_CLI:-yes} == yes ]] || return 0
  local cv=${CLI_VERSION:-$TARGET}; cv=${cv#v}
  number "$cv" >/dev/null || die 'Invalid CLI_VERSION.'
  if fetch "https://releases.rancher.com/cli2/v$cv/rancher-linux-amd64-v$cv.tar.gz" "$BUNDLE/cli.tgz"; then
    printf '%s\n' "$cv" > "$BUNDLE/cli-version.txt"; echo "CLI v$cv added to package."
  else
    echo "WARNING: CLI v$cv unavailable; package has no CLI." >&2; rm -f "$BUNDLE/cli.tgz.part"
  fi
}
download() {
  local ref file rc
  for x in curl helm skopeo python3 sha256sum; do need "$x"; done
  if [[ -f "$BUNDLE/SHA256SUMS" ]]; then
    if package_state; then
      echo "Existing $(cat "$BUNDLE/scope.txt") package: $BUNDLE"
      if [[ ${UPDATE_CLI:-yes} == yes && ! -s "$BUNDLE/cli.tgz" ]]; then   # older packages were built without the CLI
        fetch_cli
        [[ ! -s "$BUNDLE/cli.tgz" ]] || (cd "$BUNDLE" && sha256sum ./cli.tgz ./cli-version.txt >> SHA256SUMS)
      fi
      return
    else rc=$?; fi
    (( rc == 10 )) || die 'Corrupt package; quarantine it and use a new bundle directory.'
    [[ ! -s "$BUNDLE/scope.txt" ]] || SCOPE=$(cat "$BUNDLE/scope.txt")
  fi
  [[ "$SCOPE" =~ ^(full|management|openstack|openstack-aws)$ ]] || die 'SCOPE must be openstack, openstack-aws, full or management.'
  [[ "$SCOPE" != management || "$TARGET" == 2.11.* ]] || die 'SCOPE=management is defined only for 2.11.'
  # New bundles share one image store: offline/vX.Y.Z/images -> ../images (same ref = same file).
  mkdir -p "$BUNDLE"
  if [[ ! -e "$BUNDLE/images" ]]; then mkdir -p "$BUNDLE/../images"; ln -s ../images "$BUNDLE/images"; fi
  # Do not bless unknown leftovers from interrupted/legacy downloads with new hashes.
  # An archive is reused only if its current hash is recorded by this or a sibling version's manifest.
  local verified
  verified=$(cat "$BUNDLE"/SHA256SUMS "$BUNDLE"/staged.sha256 "$BUNDLE"/../*/SHA256SUMS "$BUNDLE"/../*/staged.sha256 2>/dev/null | sed 's#  \./#  #' | sort -u || true)
  fetch "$CHART_REPO/rancher-$TARGET.tgz" "$BUNDLE/rancher-$TARGET.tgz"
  [[ $(chart_version "$BUNDLE/rancher-$TARGET.tgz") == "$TARGET" ]] || die 'Chart version mismatch.'
  fetch "$CHART_REPO/index.yaml" "$BUNDLE/chart-index.yaml"
  python3 - "$BUNDLE" "$TARGET" <<'PY'
import pathlib,re,hashlib,sys
p=pathlib.Path(sys.argv[1]); v=sys.argv[2]
blocks=re.split(r'(?m)^  - apiVersion:',(p/'chart-index.yaml').read_text())
b=next(b for b in blocks if re.search(r'(?m)^    version: '+re.escape(v)+r'\s*$',b))
assert hashlib.sha256((p/f'rancher-{v}.tgz').read_bytes()).hexdigest()==re.search(r'(?m)^    digest: (\S+)',b)[1], 'Chart digest mismatch'
PY
  fetch "$ASSET_BASE/v$TARGET/rancher-images.txt" "$BUNDLE/rancher-images.txt"
  if [[ "$SCOPE" == full ]]; then
    cp "$BUNDLE/rancher-images.txt" "$BUNDLE/selected-images.txt"
  elif [[ "$SCOPE" == openstack* ]]; then
    # Drop other clouds' operators/CAPI/CCM/CSI; openstack-aws keeps the AWS ones.
    local skip='aks-operator|ali-operator|azureserviceoperator|cluster-api-azure|cluster-api-vsphere|gke-operator|harvester-|cilium-operator-azure|cloud-provider-vsphere'
    [[ "$SCOPE" == openstack-aws ]] || skip+='|eks-operator|cluster-api-aws|cilium-operator-aws'
    grep -Ev "^rancher/(charts/|mirrored-)?(rancher-)?($skip)" "$BUNDLE/rancher-images.txt" > "$BUNDLE/selected-images.txt"
    if [[ ${MARKETPLACE:-no} != yes ]]; then
      if fetch "$ASSET_BASE/v$TARGET/rancher-images-sources.txt" "$BUNDLE/rancher-images-sources.txt"; then
        # Drop images whose every source chart is an Apps & Marketplace app (MARKETPLACE=yes keeps them).
        # shell/kuberlr-kubectl stay: Rancher itself runs them for Helm operations.
        local market='^(rancher-monitoring|rancher-monitoring-dashboards|rancher-istio|longhorn|neuvector|neuvector-monitor|rancher-logging|rancher-supportability-review|rancher-compliance|rancher-cis-benchmark|rancher-alerting-drivers|prometheus-federator|elemental|rancher-csp-adapter|rancher-gatekeeper|rancher-sriov|epinio)$'
        awk -v m="$market" 'FILENAME==ARGV[1] { n=split($2,a,","); mk=1; for (i=1;i<=n;i++) { s=a[i]; sub(/:[^:]*$/,"",s); if (s !~ m) mk=0 }
            if (mk && $1 !~ /^rancher\/(shell|kuberlr-kubectl):/) drop[$1]=1; next } !($0 in drop)' \
          "$BUNDLE/rancher-images-sources.txt" "$BUNDLE/selected-images.txt" > "$BUNDLE/selected-images.txt.part"
        mv "$BUNDLE/selected-images.txt.part" "$BUNDLE/selected-images.txt"
      else
        echo 'WARNING: rancher-images-sources.txt unavailable; marketplace images kept.' >&2
      fi
    fi
  else
    grep -E '^rancher/(rancher:|rancher-agent:|rancher-webhook:|remotedialer-proxy:|fleet:|fleet-agent:|shell:|mirrored-cluster-api-controller:|kubectl:|machine:|system-agent:|system-upgrade-controller:|backup-restore-operator:)' "$BUNDLE/rancher-images.txt" > "$BUNDLE/selected-images.txt"
  fi
  if [[ -n ${K8S_MIN:-} ]]; then
    [[ "$K8S_MIN" =~ ^v?1\.([0-9]+)$ ]] || die 'K8S_MIN must look like 1.35.'
    # Drop per-Kubernetes-version downstream images (RKE2/K3s runtime, installers, upgrades) below K8S_MIN.
    awk -v min="${BASH_REMATCH[1]}" '/^rancher\/(hardened-kubernetes|rke2-runtime|rke2-upgrade|rke2-cloud-provider|k3s-upgrade|system-agent-installer-(rke2|k3s)|appco-kubernetes-cluster-autoscaler):v?1\.[0-9]+\./ {
        split(substr($0, index($0, ":") + 1), v, "."); if (v[2] + 0 < min) next } { print }' \
      "$BUNDLE/selected-images.txt" > "$BUNDLE/selected-images.txt.part"
    mv "$BUNDLE/selected-images.txt.part" "$BUNDLE/selected-images.txt"
  fi
  printf '%s\n' "$SCOPE" > "$BUNDLE/scope.txt"
  : > "$BUNDLE/images.tsv"
  local n=0 total jobs=${PARALLEL:-10}
  [[ "$jobs" =~ ^[1-9][0-9]?$ ]] || die 'PARALLEL must be 1-99.'
  total=$(grep -c . "$BUNDLE/selected-images.txt" || true)
  rm -f "$BUNDLE/.stage-failed"
  echo "Staging $total images, $jobs in parallel."
  while IFS= read -r ref; do
    [[ -n "$ref" ]] || continue
    n=$((n+1))
    [[ "$ref" =~ ^[a-zA-Z0-9./_-]+:[a-zA-Z0-9._-]+$ ]] || die "Invalid image: $ref"
    file="images/${ref//\//_}"; file="${file//:/_}.tar"
    stage_image "$n" "$total" "$ref" "$file" &
    while (( $(jobs -rp | wc -l) >= jobs )); do wait -n 2>/dev/null || sleep 0.2; done  # sleep: bash<4.3 has no wait -n
    printf '%s\t%s\n' "$ref" "$file" >> "$BUNDLE/images.tsv"
  done < "$BUNDLE/selected-images.txt"
  wait || true
  [[ ! -s "$BUNDLE/.stage-failed" ]] || die "$(wc -l < "$BUNDLE/.stage-failed") image(s) failed (see above); re-run to resume, finished images are kept."
  fetch_cli
  write_sums
  VERIFY_FULL=1 package_state || die 'Downloaded package failed verification.'
  echo "Verified offline package: $BUNDLE"
}
# One image, run in the background by download(). Failures go to .stage-failed (exit codes of
# reaped jobs are unreliable across bash versions). staged.sha256 lets an interrupted run resume.
stage_image() {
  local n=$1 total=$2 ref=$3 file=$4 out state=reused
  if [[ ! -s "$BUNDLE/$file" ]] || ! grep -qxF "$(sha256sum < "$BUNDLE/$file" | cut -d' ' -f1)  $file" <<< "$verified"; then
    if ! out=$(skopeo copy --quiet --retry-times 3 --override-os linux --override-arch amd64 \
        "docker://$SOURCE_REGISTRY/$ref" "oci-archive:$BUNDLE/$file.part:$ref" 2>&1); then
      echo "[$n/$total] FAILED $ref: $out" >&2; echo "$ref" >> "$BUNDLE/.stage-failed"; return 1
    fi
    mv "$BUNDLE/$file.part" "$BUNDLE/$file"
    printf '%s  %s\n' "$(sha256sum < "$BUNDLE/$file" | cut -d' ' -f1)" "$file" >> "$BUNDLE/staged.sha256"
    state=downloaded
  fi
  # --raw: Helm OCI charts (rancher/charts/*) have no image config to parse.
  if ! skopeo inspect --raw "oci-archive:$BUNDLE/$file" >/dev/null 2>&1; then
    echo "[$n/$total] FAILED $ref: unreadable archive" >&2; echo "$ref" >> "$BUNDLE/.stage-failed"; return 1
  fi
  echo "[$n/$total] $state $ref"
}
verify_package() {
  need python3
  local rc=0
  VERIFY_FULL=1 package_state || rc=$?
  case $rc in
    0) echo "v$TARGET OK: $BUNDLE";;
    10) die "v$TARGET incomplete (files missing): $BUNDLE";;
    *) die "v$TARGET rejected (see above): $BUNDLE";;
  esac
}
ensure_package() {
  local rc
  if package_state; then return; else rc=$?; fi
  (( rc == 10 )) || die 'Package is corrupt; automatic fallback will not overwrite it.'
  echo 'Offline package/files missing; downloading from the internet.'
  download
  package_state || die 'Package still incomplete.'
}
# Push every image to every controller registry, PARALLEL pushes at a time.
seed() {
  local ip ref file n total jobs=${PARALLEL:-10} failed count
  [[ "$jobs" =~ ^[1-9][0-9]?$ ]] || die 'PARALLEL must be 1-99.'
  total=$(wc -l < "$BUNDLE/images.tsv"); total=${total// /}
  failed=$(mktemp)
  echo "Uploading $total images to ${#NODES[@]} registries, $jobs in parallel."
  for ip in "${NODES[@]}"; do
    n=0
    while IFS=$'\t' read -r ref file; do
      n=$((n+1))
      seed_image "$ip" "$n" "$total" "$ref" "$file" "$failed" &
      while (( $(jobs -rp | wc -l) >= jobs )); do wait -n 2>/dev/null || sleep 0.2; done
    done < "$BUNDLE/images.tsv"
  done
  wait || true
  count=$(grep -c . "$failed" || true); rm -f "$failed"
  (( count == 0 )) || die "$count upload(s) failed (see above); re-run upload (registry skips layers it has)."
}
# 0 if the registry already serves this tag (any manifest type).
registry_has() {
  local scheme=http; [[ ${REGISTRY_TLS_VERIFY:-false} == false ]] || scheme=https
  curl -sfI --max-time 20 -o /dev/null \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json' \
    "$scheme://$1:${REGISTRY_PORT:-5080}/v2/${2%:*}/manifests/${2##*:}"
}
seed_image() {
  local ip=$1 n=$2 total=$3 ref=$4 file=$5 failed=$6 out
  if registry_has "$ip" "$ref"; then echo "[$ip $n/$total] present $ref"; return 0; fi
  if out=$(skopeo copy --quiet --retry-times 3 --dest-tls-verify="${REGISTRY_TLS_VERIFY:-false}" \
      "oci-archive:$BUNDLE/$file" "docker://$ip:${REGISTRY_PORT:-5080}/$ref" 2>&1); then
    echo "[$ip $n/$total] uploaded $ref"
  else
    echo "[$ip $n/$total] FAILED $ref: $out" >&2; echo "$ip $ref" >> "$failed"; return 1
  fi
}
upload() {
  for x in skopeo python3; do need "$x"; done
  package_state || die "Package incomplete or corrupt: $BUNDLE (run download first)."
  # Each controller runs its own registry:2 on local disk (not shared): push to every one, not the VIP.
  if [[ -n ${REGISTRY_HOSTS:-} ]]; then read -r -a NODES <<< "$REGISTRY_HOSTS"; else need cubectl; controllers; fi
  seed
  local ip
  for ip in "${NODES[@]}"; do
    skopeo inspect --tls-verify="${REGISTRY_TLS_VERIFY:-false}" "docker://$ip:${REGISTRY_PORT:-5080}/rancher/rancher:v$TARGET" >/dev/null
    echo "$ip:${REGISTRY_PORT:-5080}: $(wc -l < "$BUNDLE/images.tsv") images uploaded."
  done
}
progress() {
  k -n cattle-system get deployment rancher -o wide || true
  k -n cattle-system get pods -l app=rancher -o wide || true
}
wait_rollout() {
  local pid rc=0 log
  log=$(mktemp)
  k -n cattle-system rollout status deployment/rancher --timeout="$TIMEOUT" > "$log" 2>&1 & pid=$!
  while kill -0 "$pid" 2>/dev/null; do progress; sleep "$WAIT"; done
  wait "$pid" || rc=$?
  cat "$log"; rm -f "$log"
  return "$rc"
}
strategy() {
  k -n cattle-system patch deploy rancher --type=merge \
    -p '{"spec":{"strategy":{"type":"RollingUpdate","rollingUpdate":{"maxSurge":0,"maxUnavailable":1}}}}'
}
current_release() {
  local data
  data=$(h list --filter '^rancher$' -o json)
  [[ $(jq length <<< "$data") == 1 ]] || die 'Existing Rancher Helm release not found.'
  CURRENT=$(jq -r '.[0].app_version' <<< "$data"); CURRENT=${CURRENT#v}
  local n
  n=$(number "$CURRENT") || die "Installed Rancher app version '$CURRENT' is not plain X.Y.Z (custom build?); check: helm -n cattle-system list"
  # Any 2.11 patch may start (e.g. CubeCOS custom 2.11.6); targets stay within v2.11.16-v2.15.3.
  (( n >= 2011000 && n <= 2015003 )) || die "Installed Rancher is v$CURRENT; this script only upgrades from v2.11.0-v2.15.3."
}
check_path() {
  local cm tm
  # Same version = re-apply: repairs chart settings (registry env) and installs the matching CLI.
  if (( $(number "$TARGET") == $(number "$CURRENT") )); then echo "NOTE: v$TARGET already installed; re-applying chart settings and CLI." >&2; return 0; fi
  (( $(number "$TARGET") > $(number "$CURRENT") )) || die "Target v$TARGET is older than installed v$CURRENT (use rollback for recovery)."
  cm=${CURRENT%.*}; cm=${cm#*.}; tm=${TARGET%.*}; tm=${tm#*.}
  (( tm == cm || tm == cm + 1 )) || die "Minor versions cannot be skipped (v$CURRENT -> v$TARGET). Next hop: latest v2.$((cm + 1)).x."
  (( tm == cm )) || echo "NOTE: minor upgrade v$CURRENT -> v$TARGET; SUSE recommends the latest patch of each minor." >&2
}
# Backup is optional: checked only when BACKUP_NAME is given. Without it, recovery = helm rollback only.
readiness() {
  if [[ -n ${BACKUP_NAME:-} ]] && ! k get crd backups.resources.cattle.io >/dev/null 2>&1; then
    echo "WARNING: BACKUP_NAME=$BACKUP_NAME ignored: rancher-backup operator not installed." >&2; BACKUP_NAME=; BACKUP_FILE=
  fi
  if [[ -z ${BACKUP_NAME:-} ]]; then
    echo 'WARNING: no BACKUP_NAME; upgrading without a Rancher backup (recovery = helm rollback only).' >&2; return 0
  fi
  k get backups.resources.cattle.io "$BACKUP_NAME" -o json | jq -e 'any(.status.conditions[]?; .type=="Ready" and .status=="True") and (.status.filename|length>0)' >/dev/null || die "Backup $BACKUP_NAME is not Ready."
  [[ -z ${BACKUP_FILE:-} || -s $BACKUP_FILE ]] || die "BACKUP_FILE $BACKUP_FILE is missing or empty."
}
# Explicit CLI runs (offline vX) proceed; the interactive menu asks once (Enter = yes).
confirm_apply() {
  [[ ${APPLY:-no} == yes || ${INTERACTIVE:-no} != yes ]] && return
  local answer
  read -r -p "Proceed: $ACTION Rancher to v$TARGET? [Y/n] " answer
  [[ -z "$answer" || "$answer" == [Yy]* ]] || die 'Cancelled.'
}
cli_install() {
  [[ ${UPDATE_CLI:-yes} == yes ]] || return 0
  if [[ ! -s "$BUNDLE/cli.tgz" ]]; then echo 'CLI not packaged; installed CLI retained.'; return; fi
  local tmp bin cv rc=0
  tmp=$(mktemp -d); cv=$(cat "$BUNDLE/cli-version.txt")
  if ! tar -xzf "$BUNDLE/cli.tgz" -C "$tmp"; then
    echo 'WARNING: invalid optional CLI archive; installed CLI retained.' >&2
    rm -rf "$tmp"; return 0
  fi
  bin=$(find "$tmp" -type f -name rancher -print -quit)
  if [[ -n "$bin" ]] && "$bin" --version | grep -Eq "v${cv//./\.}([^0-9.]|$)"; then
    install -m 0755 "$bin" /usr/local/bin/rancher || rc=$?
    if (( rc == 0 && ${#NODES[@]} > 1 )); then cubectl node rsync -r control /usr/local/bin/rancher || rc=$?; fi
  else echo 'WARNING: CLI validation failed; installed CLI retained.' >&2; fi
  rm -rf "$tmp"
  (( rc == 0 )) || echo 'WARNING: CLI install/sync failed; server upgrade already completed.' >&2
  return 0
}
# Prime system charts (Turtles/CAPI providers, 2.14+) hard-code registry.rancher.com images, but CubeCOS
# registries.yaml mirrors only docker.io/registry.k8s.io/quay.io, so those pulls hang. Mirror it to :5080 on
# every controller: hosts.toml applies on the next pull (no k3s restart); registries.yaml keeps it after restarts.
prime_mirror() {
  local snippet out ok
  snippet=$(cat <<'EOF'
set -e
for f in @ROOT@/etc/rancher/k3s/registries.yaml @ROOT@/opt/k3s/registries.yaml; do
  [ -f "$f" ] || continue
  grep -q 'registry\.rancher\.com' "$f" && continue
  if ! awk '/^[^ #]/{k=$0} END{exit k!="mirrors:"}' "$f"; then echo "WARNING: $f not updated (mirrors is not the last section)"; continue; fi
  [ -z "$(tail -c1 "$f")" ] || echo >> "$f"
  printf '  registry.rancher.com:\n    endpoint:\n      - "http://localhost:5080"\n' >> "$f"
done
d=@ROOT@/var/lib/rancher/k3s/agent/etc/containerd/certs.d/registry.rancher.com
mkdir -p "$d"
printf 'server = "https://registry.rancher.com/v2"\ncapabilities = ["pull", "resolve"]\n\n[host."http://localhost:5080/v2"]\n  capabilities = ["pull", "resolve"]\n' > "$d/hosts.toml"
# Older k3s (CubeCOS 3.1.0: v1.26) renders mirrors into config.toml at start only (no certs.d config_path):
# give the CAPI/Turtles images their registry.rancher.com name locally so they start without a k3s restart.
if ! grep -qs config_path @ROOT@/var/lib/rancher/k3s/agent/etc/containerd/config.toml; then
  echo "WARNING: $(hostname): this k3s reads mirrors only at start; CAPI images pre-tagged; 'systemctl restart k3s' (one controller at a time) makes the mirror permanent"
  for i in @IMAGES@; do
    k3s crictl pull "localhost:5080/$i" >/dev/null && k3s ctr -n k8s.io images tag --force "localhost:5080/$i" "registry.rancher.com/$i" >/dev/null \
      || { echo "pre-tag failed on $(hostname): $i"; exit 1; }
  done
fi
echo PRIME_MIRROR_OK
EOF
)
  snippet=${snippet//@ROOT@/${MIRROR_ROOT:-}}
  # Refs are validated by package_state ([A-Za-z0-9._/-]+:tag), so they are safe in the shell snippet.
  snippet=${snippet//@IMAGES@/$(grep -E '^rancher/(turtles|cluster-api-)' "$BUNDLE/images.tsv" | cut -f1 | tr '\n' ' ' || true)}
  out=$(cubectl node exec -r control -p "$snippet" 2>&1) || true   # exec exits 0 even on node failure; count markers
  grep 'WARNING' <<< "$out" >&2 || true
  ok=$(grep -c '^PRIME_MIRROR_OK' <<< "$out" || true)
  (( ok >= ${#NODES[@]} )) || die "registry.rancher.com mirror set on $ok/${#NODES[@]} controllers:"$'\n'"$out"
  echo "registry.rancher.com -> :5080 mirror on $ok controller(s)."
}
# Warn (never fail: the server is already upgraded) when CAPI (2.14+) or any pod cannot pull its image.
post_check() {
  local i bad
  if (( $(number "$TARGET") >= 2014000 )); then
    for ((i = 0; i < 30; i++)); do k -n cattle-capi-system get deploy capi-controller-manager >/dev/null 2>&1 && break; sleep "${POST_WAIT:-10}"; done
    k -n cattle-capi-system rollout status deploy/capi-controller-manager --timeout=5m \
      || echo 'WARNING: CAPI provider not Available; k3s kubectl -n cattle-capi-system describe pod' >&2
  fi
  bad=$(k get pods -A -o json | jq -r '.items[] | . as $p | .status.containerStatuses[]?
    | select((.state.waiting.reason // "") | test("ErrImagePull|ImagePullBackOff")) | "\($p.metadata.namespace)/\($p.metadata.name) \(.image)"')
  [[ -z "$bad" ]] || echo "WARNING: pods cannot pull images (image missing from :5080 or registry not mirrored):"$'\n'"$bad" >&2
}
upgrade() {
  local saved version kubever
  for x in kubectl helm cubectl jq skopeo python3 sha256sum; do need "$x"; done
  controllers; current_release; check_path
  if (( $(number "$TARGET") >= 2012000 )); then
    local hv
    hv=$(helm version --template '{{.Version}}'); hv=${hv#v}; hv=${hv%%+*}
    [[ "$hv" == 3.* ]] && (( $(number "$hv") >= 3018000 )) || die 'Rancher 2.12+ requires Helm 3.18 or newer Helm 3.'
  fi
  if [[ "$ACTION" == online ]]; then download; else ensure_package; fi
  [[ $(chart_version "$BUNDLE/rancher-$TARGET.tgz") == "$TARGET" ]] || die 'Chart version mismatch.'
  readiness
  k -n cattle-system rollout status deployment/rancher --timeout=60s
  mkdir -p "${RECOVERY_ROOT:-$LOG_DIR}"; saved=$(mktemp -d "${RECOVERY_ROOT:-$LOG_DIR}/rancher-recovery-$CURRENT-XXXXXX")
  h get values rancher -o yaml > "$saved/values.yaml"
  h history rancher -o json > "$saved/history.json"
  k get namespace kube-system -o jsonpath='{.metadata.uid}' > "$saved/cluster-uid"
  [[ -z ${BACKUP_NAME:-} ]] || k get backups.resources.cattle.io "$BACKUP_NAME" -o json > "$saved/backup.json"
  printf '%s\n' "$CURRENT" > "$saved/version"
  [[ -z ${BACKUP_FILE:-} ]] || cp "$BACKUP_FILE" "$saved/"
  # Prime image bakes CATTLE_BASE_REGISTRY=registry.rancher.com (not mirrored offline) and the SUSE brand;
  # blank both, as in the CubeCOS source build, so agents/system charts keep pulling via the docker.io -> :5080 mirror.
  # The Prime chart also defaults systemDefaultRegistry to registry.rancher.com (env + hook images): pin the
  # installed value (empty unless set) so it never changes silently.
  h get values rancher -o json | jq '
    .extraEnv = (((.extraEnv // []) | map(select(.name != "CATTLE_BASE_REGISTRY" and .name != "CATTLE_BASE_UI_BRAND")))
      + [{"name":"CATTLE_BASE_REGISTRY","value":""},{"name":"CATTLE_BASE_UI_BRAND","value":""}])
    | .systemDefaultRegistry = (.systemDefaultRegistry // "")' > "$saved/target-values.json"
  kubever=$(k version -o json | jq -r '.serverVersion.gitVersion')
  local -a args=(-f "$saved/target-values.json" --set-string "rancherImage=${SERVER_IMAGE:-localhost:5080/rancher/rancher}" --set-string "rancherImageTag=v$TARGET" --set useBundledSystemChart=true)
  [[ -z ${SYSTEM_DEFAULT_REGISTRY:-} ]] || args+=(--set-string "systemDefaultRegistry=$SYSTEM_DEFAULT_REGISTRY")
  # Render against the REAL server version, not Helm's compiled-in default.
  helm template rancher "$BUNDLE/rancher-$TARGET.tgz" -n cattle-system --kube-version "$kubever" "${args[@]}" > "$saved/target.yaml"
  confirm_apply
  seed
  prime_mirror
  local ip image_ref
  for ip in "${NODES[@]}"; do
    image_ref=${SERVER_IMAGE:-localhost:5080/rancher/rancher}
    image_ref=${image_ref/#localhost:/$ip:}
    skopeo inspect --tls-verify="${REGISTRY_TLS_VERIFY:-false}" "docker://$image_ref:v$TARGET" >/dev/null
  done
  h upgrade rancher "$BUNDLE/rancher-$TARGET.tgz" "${args[@]}" --timeout "$TIMEOUT"
  strategy; wait_rollout
  version=$(k get settings.management.cattle.io server-version -o jsonpath='{.value}')
  [[ "$version" == "v$TARGET" ]] || die "Observed $version; target has not converged. No automatic rollback attempted."
  [[ -z $(k -n cattle-system exec deploy/rancher -c rancher -- printenv CATTLE_BASE_REGISTRY 2>/dev/null) ]] \
    || echo 'WARNING: CATTLE_BASE_REGISTRY is not empty in the Rancher pod; agents may point at registry.rancher.com.' >&2
  cli_install
  post_check
  echo "Rancher server $(k get settings.management.cattle.io server-version -o jsonpath='{.value}'), CLI: $(rancher -v 2>/dev/null || echo 'not installed')."
  echo "Rancher v$TARGET ready. Recovery record: $saved. Verify CMP, SAML, Fleet and downstream clusters."
}
rollback() {
  local history revision restore expected uid cm tm
  for x in helm kubectl jq cubectl skopeo; do need "$x"; done
  controllers; current_release
  (( $(number "$TARGET") < $(number "$CURRENT") )) || die 'Rollback target must be older than current release.'
  [[ -d ${RECOVERY_DIR:-} && -n ${RESTORE_NAME:-} ]] || die 'Set RECOVERY_DIR and RESTORE_NAME after restoring the matching Rancher backup; see rancher-maintenance.md.'
  [[ $(cat "$RECOVERY_DIR/version") == "$TARGET" ]] || die 'Recovery record version does not match target.'
  uid=$(k get namespace kube-system -o jsonpath='{.metadata.uid}')
  [[ "$uid" == "$(cat "$RECOVERY_DIR/cluster-uid")" ]] || die 'Recovery record belongs to another cluster.'
  expected=$(jq -r '.status.filename' "$RECOVERY_DIR/backup.json")
  restore=$(k get restores.resources.cattle.io "$RESTORE_NAME" -o json)
  jq -e --arg f "$expected" '.spec.backupFilename==$f and (.spec.ignoreErrors != true) and (.status.restoreCompletionTs|length>0) and any(.status.conditions[]?; .type=="Ready" and .status=="True") and (.status.observedGeneration==.metadata.generation)' <<< "$restore" >/dev/null || die 'Matching Restore has not completed successfully.'
  cm=${CURRENT%.*}; tm=${TARGET%.*}
  [[ "$cm" == "$tm" || ${CROSS_MINOR_RECOVERY_REVIEWED:-no} == yes ]] || die 'Cross-minor rollback requires CROSS_MINOR_RECOVERY_REVIEWED=yes after version-specific recovery steps (especially CAPI 2.14 boundary).'
  history=$(h history rancher -o json)
  revision=${ROLLBACK_REVISION:-$(jq -r 'last | .revision // empty' "$RECOVERY_DIR/history.json")}
  [[ "$revision" =~ ^[1-9][0-9]*$ ]] || die 'No matching Helm revision retained.'
  jq -e --arg r "$revision" --arg v "v$TARGET" 'any(.[]; (.revision|tostring)==$r and (.app_version==$v or .app_version==($v|ltrimstr("v"))))' <<< "$history" >/dev/null || die 'Revision does not match target.'
  [[ ${ROLLBACK_IMAGES_READY:-no} == yes ]] || die 'Confirm original server and companion images in all local/downstream registries; set ROLLBACK_IMAGES_READY=yes.'
  [[ ${COMPATIBILITY_REVIEWED:-no} == yes ]] || die 'Review restored-version Kubernetes compatibility/support lifecycle; set COMPATIBILITY_REVIEWED=yes.'
  confirm_apply
  h rollback rancher "$revision" --timeout "$TIMEOUT"
  strategy; wait_rollout
  [[ $(k get settings.management.cattle.io server-version -o jsonpath='{.value}') == "v$TARGET" ]] || die 'Rollback version has not converged.'
  echo "Restored Rancher v$TARGET. Validate companion controllers and downstream connections."
}
usage() {
  cat <<'HELP'
Usage: rancher-upgrade.sh [online|offline|rollback|download|upload|verify|--verify] [vVERSION] [BUNDLE]
  --verify vX.Y.Z  check the offline package checksums only (no cluster, no network).
  Only download and --verify hash the package; upgrade/upload check files are present.
Default BUNDLE: ./offline/vVERSION (OFFLINE_ROOT=dir to change). All versions share
./offline/images via vVERSION/images -> ../images, so each image is stored once.
Carry the whole offline/ folder (rsync -a / tar keep the relative symlinks).
Download and upload run PARALLEL=10 image copies at once (1-99); re-run resumes.
No arguments: menu 1 online, 2 offline, 3 rollback, 4 download, 5 upload.
Default v2.11.16; selectable range v2.11.16–v2.15.3 (not an arbitrary upgrade path).
Offline automatically downloads missing package files; checksum corruption stops.
Default package scope: openstack (SCOPE=openstack-aws adds AWS; SCOPE=full = whole list), linux/amd64, Prime.
SCOPE=management: 2.11 only. Download menu asks openstack / openstack+AWS.
openstack scopes skip Apps & Marketplace images (monitoring, logging, istio, longhorn,
neuvector, ...) using rancher-images-sources.txt; MARKETPLACE=yes keeps them.
K8S_MIN=1.35 drops RKE2/K3s per-Kubernetes-version images older than 1.35 (default: keep all).
upload: push a verified bundle to every controller's :5080 (cubectl discovery,
or REGISTRY_HOSTS='ip1 ip2 ip3'). Never only the VIP: registries are per node.
CLI: matching rancher CLI is in every package (re-running download adds it to older packages)
and is installed on upgrade (UPDATE_CLI=no to skip; CLI_VERSION=x.y.z).
Download menu lists only the latest patch of each minor (2.11.19, 2.12.15, ...).
See rancher-maintenance.md for backup, recovery and registry prerequisites.
HELP
}
available_versions() {
  local tmp
  need python3
  if [[ "$ACTION" == rollback ]]; then
    need helm
    h history rancher -o json | python3 -c 'import json,sys; print("\n".join(str(x.get("app_version", "")).removeprefix("v") for x in json.load(sys.stdin)))'
    return
  fi
  if [[ "$ACTION" == offline || "$ACTION" == upload ]]; then
    # Prefer packages already on disk, so the offline menu needs no internet.
    local cached
    cached=$(python3 - "${BUNDLE:-}" "$PWD" <<'PYVERS'
import pathlib,re,sys
roots=[pathlib.Path(sys.argv[1])] if sys.argv[1] else []
cwd=pathlib.Path(sys.argv[2])
roots += [*cwd.glob('rancher-offline*'), *cwd.glob('offline/v2.*'), *cwd.glob('v2.*')]
for root in roots:
 for chart in root.glob('rancher-*.tgz'):
  m=re.fullmatch(r'rancher-(2\.\d+\.\d+)\.tgz',chart.name)
  if m and (2,11,16)<=tuple(map(int,m[1].split('.')))<=(2,15,3): print(m[1])
PYVERS
)
    if [[ -n "$cached" ]]; then printf '%s\n' "$cached"; return; fi
    echo 'No local package versions found; querying the chart repository.' >&2
  fi
  need curl
  tmp=$(mktemp)
  if ! fetch "$CHART_REPO/index.yaml" "$tmp"; then
    rm -f "$tmp" "$tmp.part"
    die 'Cannot list repository versions. Check connectivity or supply an explicit version argument.'
  fi
  python3 - "$tmp" <<'PYVERS'
import pathlib,re,sys
# Rancher server chart index: chart versions, not dependency/app/CLI versions.
text=pathlib.Path(sys.argv[1]).read_text()
for v in re.findall(r'^    version: ["\']?(2\.\d+\.\d+)["\']?\s*$',text,re.M): print(v)
PYVERS
  rm -f "$tmp"
}
choose_version() {
  local raw versions v choice default= i=0
  local -a choices=()
  raw=$(available_versions) || die 'Unable to discover versions.'
  versions=$(printf '%s\n' "$raw" | LATEST_ONLY=$([[ $ACTION == download ]] && echo 1) python3 -c 'import os,sys,re
vs={v.strip() for v in sys.stdin if re.fullmatch(r"2\.[0-9]+\.[0-9]+",v.strip())}
vs=sorted((v for v in vs if (2,11,16)<=tuple(map(int,v.split(".")))<=(2,15,3)),key=lambda v:tuple(map(int,v.split("."))))
if os.environ.get("LATEST_ONLY"): vs=[v for i,v in enumerate(vs) if i+1==len(vs) or vs[i+1].split(".")[1]!=v.split(".")[1]]  # download: latest patch per minor
print("\n".join(vs))')
  [[ -n "$versions" ]] || die 'No available versions in v2.11.16–v2.15.3.'
  echo 'Available Rancher versions (upgrade/recovery prerequisites still apply):'
  while IFS= read -r v; do
    choices+=("$v"); i=$((i+1))
    if [[ "$v" == "${TARGET#v}" ]]; then
      default=$i; printf '%3d. v%s (default)\n' "$i" "$v"
    else printf '%3d. v%s\n' "$i" "$v"; fi
  done <<< "$versions"
  while :; do
    read -r -p "Choose version number${default:+ [$default]}: " choice || die 'Version selection cancelled.'
    choice=${choice:-$default}
    if [[ "$choice" =~ ^[1-9][0-9]{0,3}$ ]] && (( choice <= ${#choices[@]} )); then
      TARGET=${choices[choice-1]}; echo "Selected Rancher v$TARGET"; return
    fi
    echo "Enter a number from 1 to ${#choices[@]}."
  done
}
main() {
  # Preserve the original version-only online invocation.
  if [[ ${1:-} =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]]; then set -- online "$@"; fi
  ACTION=${1:-}; TARGET=${2:-${TARGET:-2.11.16}}
  local interactive=no; INTERACTIVE=no
  CHART_REPO=${CHART_REPO:-https://charts.rancher.com/server-charts/prime}
  KUBECONFIG=${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}
  if [[ "$ACTION" == --help || "$ACTION" == help ]]; then usage; return; fi
  if [[ -z "$ACTION" ]]; then
    [[ -t 0 ]] || { usage; return 1; }
    printf '1. Online upgrade\n2. Offline upgrade\n3. Rollback (after backup restore)\n4. Download offline package\n5. Upload package to controller registries (:5080)\n'
    read -r -p 'Select [1-5]: ' ACTION
    interactive=yes; INTERACTIVE=yes
  fi
  case "$ACTION" in --verify) ACTION=verify;; esac
  case "$ACTION" in 1) ACTION=online;; 2) ACTION=offline;; 3) ACTION=rollback;; 4) ACTION=download;; 5) ACTION=upload;; esac
  case "$ACTION" in online|offline|rollback|download|upload|verify) ;; *) die 'Unknown action; use --help.';; esac
  [[ "$interactive" != yes ]] || choose_version
  TARGET=${TARGET#v}; validate_version "$TARGET"
  BUNDLE=${3:-${BUNDLE:-${OFFLINE_ROOT:-$PWD/offline}/v$TARGET}}
  KUBECONFIG=${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}
  if [[ "$interactive" == yes && -z ${SCOPE:-} && ( "$ACTION" == download || "$ACTION" == online ) ]]; then
    local c
    printf 'Package images:\n1. OpenStack (default)\n2. OpenStack + AWS\n'
    read -r -p 'Select [1]: ' c
    case "${c:-1}" in 1) SCOPE=openstack;; 2) SCOPE=openstack-aws;; *) die 'Unknown package option.';; esac
  fi
  TIMEOUT=${HELM_TIMEOUT:-15m}; WAIT=${WAIT:-10}; SCOPE=${SCOPE:-openstack}
  [[ "$WAIT" =~ ^[1-9][0-9]*$ ]] || die 'WAIT must be a positive number of seconds.'
  CHART_REPO=${CHART_REPO:-https://charts.rancher.com/server-charts/prime}
  ASSET_BASE=${ASSET_BASE:-https://prime.ribs.rancher.io/rancher}
  SOURCE_REGISTRY=${SOURCE_REGISTRY:-registry.rancher.com}
  start_log "$ACTION-v$TARGET"
  case "$ACTION" in online|offline) upgrade;; rollback) rollback;; download) download;; upload) upload;; verify) verify_package;; esac
}
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
