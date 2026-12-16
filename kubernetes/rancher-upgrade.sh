#!/usr/bin/env bash
# Standalone Rancher online/offline upgrade, rollback and package download.
# No companion shell scripts required. Sourceable for tests.
set -Eeuo pipefail
umask 077
RELEASE=2026.12.16.50682   # YYYY.MM.DD.<seconds since local midnight>; set when released

die() { echo "ERROR: $*" >&2; exit 1; }
# Shared CephFS (glance) when mounted, else ./rancher-images; OFFLINE_ROOT overrides.
DEFAULT_OFFLINE_ROOT=$([[ -d /mnt/cephfs/glance ]] && echo /mnt/cephfs/glance/rancher-images || echo "$PWD/rancher-images")
LOG_DIR=${LOG_DIR:-/var/log/kubernetes}   # run logs, backups and recovery records
# Copy everything this run prints to $LOG_DIR/<NAME>-<what>-<timestamp>.log; warn and go on if not writable.
start_log() {
  { mkdir -p "$LOG_DIR" && touch "$LOG_DIR/.w" && rm -f "$LOG_DIR/.w"; } 2>/dev/null \
    || { echo "WARN: $LOG_DIR not writable; no log file" >&2; return 0; }
  LOG_FILE=$LOG_DIR/rancher-upgrade-$1-$(date +%Y%m%d-%H%M%S).log
  exec > >(tee -a "$LOG_FILE") 2> >(tee -a "$LOG_FILE" >&2)   # stderr stays stderr
  echo "rancher-upgrade.sh release $RELEASE"
  echo "log: $LOG_FILE"
}
# Plain `wait` also waits for the tee behind start_log's `exec > >(tee)` (bash 5.1: it never exits, so the script hangs after the
# last job). Wait only for the jobs we started; failures are collected in files, so exit codes are not needed.
wait_jobs() { local p; for p in $(jobs -p); do wait "$p" || true; done; }
need() { command -v "$1" >/dev/null || die "Required command: $1"; }
TESTED_MAX=2015003   # informational only, not a limit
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
  (( n >= 2011016 )) || die 'Version must be v2.11.16 or newer.'
  # No upper cap: a newer release is allowed. Only warn once, so the operator reads its release notes.
  (( n <= TESTED_MAX )) || echo "NOTE: v${1#v} is newer than v2.15.3, the last release this script was tested with; read its release notes (CAPI/Turtles, Kubernetes support, image list) first." >&2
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
# Menu "all": download each listed version in its own subshell (own BUNDLE), keep going after a failure, report at the end.
download_all() {
  local v n=0 rc total failed=
  total=$(wc -w <<< "$ALL_TARGETS"); total=${total// /}
  for v in $ALL_TARGETS; do
    n=$((n + 1)); echo "=== [$n/$total] Rancher v$v"
    TARGET=$v; validate_version "$v"; BUNDLE=${OFFLINE_ROOT:-$DEFAULT_OFFLINE_ROOT}/v$v
    set +e; (set -e; download); rc=$?; set -e
    (( rc == 0 )) || { failed="$failed v$v"; echo "v$v FAILED (exit $rc); continuing. Re-run to resume." >&2; }
  done
  [[ -z $failed ]] || die "Download failed for:$failed"
  echo "All $total packages OK under ${OFFLINE_ROOT:-$DEFAULT_OFFLINE_ROOT}"
}
download() {
  local ref file rc
  for x in curl helm skopeo python3 sha256sum; do need "$x"; done
  if [[ -f "$BUNDLE/SHA256SUMS" ]]; then
    if package_state; then
      # Explicit download: a slim bundle must not pass as full (images missing) or the reverse; no mode.txt = predates slim = full.
      # online/offline just use the bundle as recorded.
      [[ -z ${MODE:-} || ${ACTION:-download} != download || $MODE == "$(cat "$BUNDLE/mode.txt" 2>/dev/null || echo full)" ]] \
        || die "$BUNDLE is a $(cat "$BUNDLE/mode.txt" 2>/dev/null || echo full) package but $MODE was requested; use another bundle directory (OFFLINE_ROOT=...)."
      echo "Existing $(cat "$BUNDLE/scope.txt") $(cat "$BUNDLE/mode.txt" 2>/dev/null || echo full) package: $BUNDLE"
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
  # New bundles share one image store: rancher-images/vX.Y.Z/images -> ../images (same ref = same file).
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
  if [[ ${K8S_LATEST:-no} == yes ]]; then
    latest_k8s_only "$BUNDLE/selected-images.txt" > "$BUNDLE/selected-images.txt.part"
    echo "K8S_LATEST: $(grep -c . "$BUNDLE/selected-images.txt") -> $(grep -c . "$BUNDLE/selected-images.txt.part") images (newest patch of each Kubernetes minor; K8S_LATEST=no keeps all)."
    mv "$BUNDLE/selected-images.txt.part" "$BUNDLE/selected-images.txt"
  fi
  if [[ -n ${K8S_PATCHES:-} ]]; then
    k8s_patches_only "$BUNDLE/selected-images.txt" "$K8S_PATCHES" > "$BUNDLE/selected-images.txt.part"
    echo "K8S_PATCHES: $(grep -c . "$BUNDLE/selected-images.txt") -> $(grep -c . "$BUNDLE/selected-images.txt.part") images (only Kubernetes $K8S_PATCHES)."
    mv "$BUNDLE/selected-images.txt.part" "$BUNDLE/selected-images.txt"
  fi
  if [[ ${CILIUM_ONLY:-no} == yes ]]; then
    drop_non_cilium_cni < "$BUNDLE/selected-images.txt" > "$BUNDLE/selected-images.txt.part"
    echo "CILIUM_ONLY: $(grep -c . "$BUNDLE/selected-images.txt") -> $(grep -c . "$BUNDLE/selected-images.txt.part") images (Calico/Canal/Flannel/Multus/Whereabouts/cni-plugins removed; every cluster must use cilium)."
    mv "$BUNDLE/selected-images.txt.part" "$BUNDLE/selected-images.txt"
  fi
  printf '%s\n' "$SCOPE" > "$BUNDLE/scope.txt"; printf '%s\n' "${MODE:-full}" > "$BUNDLE/mode.txt"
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
  wait_jobs
  [[ ! -s "$BUNDLE/.stage-failed" ]] || die "$(wc -l < "$BUNDLE/.stage-failed") image(s) failed (see above); re-run to resume, finished images are kept."
  fetch_cli
  write_sums
  VERIFY_FULL=1 package_state || die 'Downloaded package failed verification.'
  echo "Verified offline package: $BUNDLE"
}
# Keep only the newest patch+revision of each Kubernetes minor, per distro (k3s / rke2): v1.33.13-rke2r2 beats v1.33.13-rke2r1
# and v1.33.12-*. If a repo lacks the global newest tag, that repo keeps its own newest, so no repo ends up empty.
latest_k8s_only() {
  python3 - "$1" <<'PYLAT'
import re,sys
fam=re.compile(r'^rancher/(hardened-kubernetes|rke2-runtime|rke2-upgrade|rke2-cloud-provider|k3s-upgrade|system-agent-installer-(?:rke2|k3s)):v?1\.(\d+)\.(\d+)-(k3s|rke2r)(\d+)(?:-.*)?$')
lines=[l.rstrip('\n') for l in open(sys.argv[1])]
ent=[(l,m[1],m[4],int(m[2]),(int(m[3]),int(m[5]))) for l in lines for m in [fam.match(l)] if m]
best,own={},{}
for l,r,d,mi,k in ent:
 best[(d,mi)]=max(best.get((d,mi),k),k); own[(r,d,mi)]=max(own.get((r,d,mi),k),k)
have={(r,d,mi) for l,r,d,mi,k in ent if k==best[(d,mi)]}
drop={l for l,r,d,mi,k in ent if k!=(best[(d,mi)] if (r,d,mi) in have else own[(r,d,mi)])}
print('\n'.join(l for l in lines if l not in drop))
PYLAT
}
# Slim: keep cilium as the only CNI. Drops Calico/Canal/Flannel (calico-cni, hardened-calico, mirrored-calico-*, hardened-flannel,
# mirrored-flannel-flannel, flannel-cni) and the secondary-network add-ons (multus, whereabouts, cni-plugins, which only canal/multus use).
# RKE2's default CNI is canal: every cluster must be created with cni=cilium (k3s embeds flannel, no image).
drop_non_cilium_cni() { grep -Ev '^rancher/((hardened-|mirrored-)?(calico|flannel)|flannel-cni|calico-cni|hardened-(multus|whereabouts|cni-plugins))' || true; }
# Keep only the listed Kubernetes patches ("1.30.12 1.30.13 ...", every revision/build of each) for the images tied to one RKE2/K3s patch.
# rke2-cloud-provider and the autoscaler carry their own version, so they are kept per listed minor only.
k8s_patches_only() {
  python3 - "$1" "$2" <<'PYK'
import re,sys
keep=set(sys.argv[2].split()); minors={v.rsplit('.',1)[0] for v in keep}
pin=re.compile(r'^rancher/(hardened-kubernetes|rke2-runtime|rke2-upgrade|k3s-upgrade|system-agent-installer-(?:rke2|k3s)):v?(1\.\d+\.\d+)[-.]')
loose=re.compile(r'^rancher/(rke2-cloud-provider|appco-kubernetes-cluster-autoscaler):v?(1\.\d+)\.')
for l in open(sys.argv[1]):
 l=l.rstrip('\n'); m=pin.match(l); n=loose.match(l)
 if (m and m[2] not in keep) or (n and n[2] not in minors): continue
 print(l)
PYK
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
  [[ $rc != 0 || -s $BUNDLE/cli.tgz ]] || echo "WARNING: v$TARGET package has no rancher CLI (cli.tgz); the CLI will not be updated." >&2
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
  wait_jobs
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
  # Any 2.11 patch or newer may start (e.g. CubeCOS custom 2.11.6); the one-minor-at-a-time rule is check_path's job.
  (( n >= 2011000 )) || die "Installed Rancher is v$CURRENT; this script only upgrades from v2.11.0 or newer."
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
# On every controller: keep the old CLI as /usr/local/bin/rancher-<its version> (no "v") before the new one is copied over it.
# Same version = nothing to keep. Never fails the upgrade; a node that did not answer is warned about.
cli_rename_old() {
  local out ok
  out=$(cubectl node exec -r control -p "b=/usr/local/bin/rancher
if [ -x \$b ]; then
  o=\$(\$b --version 2>/dev/null | grep -Eo 'v[0-9]+\\.[0-9]+\\.[0-9]+' | head -1); o=\${o#v}
  if [ -n \"\$o\" ] && [ \"\$o\" != '$1' ]; then mv -f \$b /usr/local/bin/rancher-\$o && echo \"CLI_KEPT \$(hostname) rancher-\$o\"; fi
fi
echo CLI_PREP_OK" 2>&1) || true
  grep '^CLI_KEPT' <<< "$out" | sed 's/^CLI_KEPT/old CLI kept on/' || true
  ok=$(grep -c '^CLI_PREP_OK' <<< "$out" || true)
  (( ok >= ${#NODES[@]} )) || echo "WARNING: old CLI not renamed on $ok/${#NODES[@]} controllers; the sync below overwrites /usr/local/bin/rancher there." >&2
}
cli_install() {
  [[ ${UPDATE_CLI:-yes} == yes ]] || return 0
  if [[ ! -s "$BUNDLE/cli.tgz" ]]; then
    echo "WARNING: package has no CLI (built by an older script, or pruned); installed CLI stays $(rancher -v 2>/dev/null || echo 'absent'). Add it on an online host: rancher-upgrade.sh download v$TARGET, then copy cli.tgz, cli-version.txt and SHA256SUMS." >&2
    return
  fi
  local tmp bin cv rc=0
  tmp=$(mktemp -d); cv=$(cat "$BUNDLE/cli-version.txt")
  if ! tar -xzf "$BUNDLE/cli.tgz" -C "$tmp"; then
    echo 'WARNING: invalid optional CLI archive; installed CLI retained.' >&2
    rm -rf "$tmp"; return 0
  fi
  bin=$(find "$tmp" -type f -name rancher -print -quit)
  if [[ -n "$bin" ]] && "$bin" --version | grep -Eq "v${cv//./\.}([^0-9.]|$)"; then
    cli_rename_old "$cv"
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
# name<TAB>Ready<TAB>Connected for every management cluster.
cluster_states() {
  k get clusters.management.cattle.io -o json | jq -r '.items[] | [(.spec.displayName // .metadata.name), ((.status.conditions // [])[] | select(.type=="Ready") | .status) // "?", ((.status.conditions // [])[] | select(.type=="Connected") | .status) // "-"] | @tsv' 2>/dev/null || true
}
# Settings holding script-like HTML (stored XSS, CVE-2026-88804: ui-pl on the login page). Never fails; prints evidence to keep.
scan_settings() {
  local hits
  hits=$(k get settings.management.cattle.io -o json 2>/dev/null | jq -r '.items[] | select(((.value // "") + " " + (.default // "")) | test("<script|<img|<svg|<iframe|onerror *=|onload *=|javascript:"; "i")) | "\(.metadata.name)\t\(.value // "")\t created \(.metadata.creationTimestamp)"' 2>/dev/null || true)
  [[ -z $hits ]] || { echo "WARNING: $1: setting(s) with script-like content (stored XSS evidence, record who/when before it is cleared):" >&2; printf '%s\n' "$hits" | sed 's/^/  /' >&2; }
  [[ -z $hits || -z ${2:-} ]] || printf '%s\n' "$hits" > "$2"
}
# Warn (never fail: the server is already upgraded) when CAPI (2.14+) or any pod cannot pull its image.
post_check() {
  local i bad
  if (( $(number "$TARGET") >= 2014000 )); then
    for ((i = 0; i < 30; i++)); do k -n cattle-capi-system get deploy capi-controller-manager >/dev/null 2>&1 && break; sleep "${POST_WAIT:-10}"; done
    k -n cattle-capi-system rollout status deploy/capi-controller-manager --timeout=5m \
      || echo 'WARNING: CAPI provider not Available; k3s kubectl -n cattle-capi-system describe pod' >&2
  fi
  if [[ -s ${CLUSTERS_BEFORE:-/nonexistent} ]]; then
    cluster_states | awk -F'\t' 'NR==FNR {was[$1]=$2 FS $3; next} !($2=="True" && ($3=="True" || $3=="-")) {printf "  %s Ready=%s Connected=%s (before: %s)\n", $1, $2, $3, ($1 in was ? was[$1] : "new")}' "$CLUSTERS_BEFORE" - > "$CLUSTERS_BEFORE.bad"
    [[ ! -s $CLUSTERS_BEFORE.bad ]] || { echo 'WARNING: clusters not Ready/Connected after the upgrade (compare with the "before" value):' >&2; cat "$CLUSTERS_BEFORE.bad" >&2; }
  fi
  scan_settings after
  bad=$(k get pods -A -o json | jq -r '.items[] | . as $p | .status.containerStatuses[]?
    | select((.state.waiting.reason // "") | test("ErrImagePull|ImagePullBackOff")) | "\($p.metadata.namespace)/\($p.metadata.name) \(.image)"')
  [[ -z "$bad" ]] || echo "WARNING: pods cannot pull images (image missing from :5080 or registry not mirrored):"$'\n'"$bad" >&2
}
# Every upgrade (online/offline) takes a k3s etcd snapshot of THIS controller right before Helm changes anything.
# It is the only whole-cluster recovery point (Rancher backup operator is optional). Failure stops the upgrade;
# SKIP_ETCD_SNAPSHOT=yes skips it (not recommended). Prints the snapshot name.
etcd_snapshot() {
  local name out snap
  if [[ ${SKIP_ETCD_SNAPSHOT:-no} == yes ]]; then echo 'WARNING: SKIP_ETCD_SNAPSHOT=yes; no etcd snapshot taken.' >&2; return 0; fi
  command -v k3s >/dev/null || die 'k3s not found: run on a k3s controller, or SKIP_ETCD_SNAPSHOT=yes to continue without a snapshot.'
  name="pre-rancher-$CURRENT-to-$TARGET-$(date +%Y%m%d-%H%M%S)"
  out=$(k3s etcd-snapshot save --name "$name" 2>&1) || die "etcd snapshot failed; upgrade not started: $out"
  snap=$(k3s etcd-snapshot ls 2>/dev/null | awk -v n="$name" 'index($1,n)==1 {print $1; exit}')
  [[ -n $snap ]] || die "etcd snapshot $name not listed after save; upgrade not started."
  echo "etcd snapshot: $snap (k3s etcd-snapshot ls; restore: k3s server --cluster-reset --cluster-reset-restore-path=<file>)"
  ETCD_SNAPSHOT=$snap
}
# Copy one node-local snapshot to <dest dir> over the node's own SSH (rancher-operation.sh --connect, key from the machine's
# secret). Streams `sudo cat`, then checks the byte count against `stat` on the node. Returns 1 on any problem.
copy_snapshot() {
  local c=$1 m=$2 f=$3 d=$4 ro size got
  ro=${RANCHER_OPERATION:-$(dirname "${BASH_SOURCE[0]}")/rancher-operation.sh}
  [[ -r $ro ]] || ro=$(command -v ext-rancher-operation 2>/dev/null || true)
  [[ -n $ro ]] || { echo 'rancher-operation.sh not found (set RANCHER_OPERATION)' >&2; return 1; }
  [[ $c =~ ^[a-z0-9][a-z0-9.-]*$ && $m =~ ^[a-z0-9][a-z0-9.-]*$ && $f =~ ^/[A-Za-z0-9._/-]+$ ]] || { echo "refusing odd names: $c $m $f" >&2; return 1; }
  size=$(NODE_CMD=1 CONNECT_QUIET=1 KUBECONFIG="${KUBECONFIG:-}" bash "$ro" --connect "$c" "$m" -- sudo stat -c %s "$f" < /dev/null 2>/dev/null) || return 1
  [[ $size =~ ^[0-9]+$ ]] && (( size > 0 )) || return 1
  mkdir -p "$d" 2>/dev/null || return 1
  NODE_CMD=1 CONNECT_QUIET=1 KUBECONFIG="${KUBECONFIG:-}" bash "$ro" --connect "$c" "$m" -- sudo cat "$f" < /dev/null > "$d/${f##*/}.part" 2>/dev/null || { rm -f "$d/${f##*/}.part"; return 1; }
  got=$(wc -c < "$d/${f##*/}.part")
  [[ ${got// /} == "$size" ]] || { rm -f "$d/${f##*/}.part"; return 1; }
  mv -f "$d/${f##*/}.part" "$d/${f##*/}"
}
# Before Helm changes anything, ask Rancher for a fresh etcd snapshot of every Rancher-provisioned downstream cluster (same as
# the UI "Take Snapshot": spec.rkeConfig.etcdSnapshotCreate.generation + 1) and copy node-local snapshots to
# ETCD_BACKUP_DIR (default /mnt/cephfs/k8s)/<cluster>/<time>/. A Rancher upgrade re-applies plans and restarts RKE2 on every
# node, which is when a stressed node loses data. This step never stops the upgrade: a cluster that is not Ready/Connected,
# refuses the request, yields no snapshot in time, or whose copy fails is skipped with a warning, listed in
# DOWNSTREAM_SNAPSHOT_ISSUES and in a "save the logs" reminder. DOWNSTREAM_ETCD_SNAPSHOT=no skips the whole step.
downstream_etcd_snapshot() {
  local mode=${DOWNSTREAM_ETCD_SNAPSHOT:-yes} c gen mc ok start deadline want rows have name node loc dir stamp copied
  local backup=${ETCD_BACKUP_DIR:-/mnt/cephfs/k8s}
  DOWNSTREAM_SNAPSHOT_REPORT=; DOWNSTREAM_SNAPSHOT_ISSUES=
  [[ $mode =~ ^(yes|skip-unhealthy|no)$ ]] || die 'DOWNSTREAM_ETCD_SNAPSHOT must be yes or no.'
  if [[ $mode == no ]]; then echo 'WARNING: DOWNSTREAM_ETCD_SNAPSHOT=no; downstream clusters not snapshotted.' >&2; return 0; fi
  local -a todo=() sent=()
  while IFS=$'\t' read -r c mc; do
    [[ -n $c ]] || continue
    ok=$(k get "clusters.management.cattle.io/$mc" -o json 2>/dev/null | jq -r '[.status.conditions[]? | select(.type=="Ready" or .type=="Connected") | .status] | (length==2 and all(.=="True"))' 2>/dev/null || echo false)
    if [[ $ok == true ]]; then todo+=("$c"); else snapshot_issue "$c" 'not Ready/Connected, no snapshot taken'; fi
  done < <(k get clusters.provisioning.cattle.io -n fleet-default -o json | jq -r '.items[] | select(.spec.rkeConfig != null) | [.metadata.name, (.status.clusterName // "")] | @tsv')
  if ((${#todo[@]})); then
    start=$(date -u +%Y-%m-%dT%H:%M:%SZ); stamp=$(date +%Y%m%d-%H%M%S)
    for c in "${todo[@]}"; do
      gen=$(k get clusters.provisioning.cattle.io -n fleet-default "$c" -o json | jq -r '(.spec.rkeConfig.etcdSnapshotCreate.generation // 0) + 1')
      k patch clusters.provisioning.cattle.io -n fleet-default "$c" --type merge -p "{\"spec\":{\"rkeConfig\":{\"etcdSnapshotCreate\":{\"generation\":$gen}}}}" >/dev/null 2>&1 \
        && sent+=("$c") || snapshot_issue "$c" 'Rancher refused the snapshot request'
    done
    deadline=$(( $(date +%s) + ${SNAPSHOT_WAIT:-600} ))   # one budget for all clusters, not per cluster
    for c in ${sent[@]+"${sent[@]}"}; do
      want=$(k get machines.cluster.x-k8s.io -n fleet-default -l "cluster.x-k8s.io/cluster-name=$c,rke.cattle.io/etcd-role=true" -o json 2>/dev/null | jq -r '.items | length' 2>/dev/null); [[ $want =~ ^[1-9][0-9]*$ ]] || want=1
      while :; do
        rows=$(k get etcdsnapshots.rke.cattle.io -n fleet-default -l "rke.cattle.io/cluster-name=$c" -o json 2>/dev/null \
          | jq -r --arg s "$start" '.items[] | select(.metadata.creationTimestamp >= $s) | [.metadata.name, (.metadata.labels["rke.cattle.io/node-name"] // ""), (.snapshotFile.location // "")] | @tsv' 2>/dev/null)
        have=$(grep -c . <<< "$rows" || true)
        (( have >= want )) && break
        (( $(date +%s) < deadline )) || break
        sleep "${SNAPSHOT_POLL:-5}"
      done
      if (( have == 0 )); then
        # Request never executed (e.g. cluster-fizkyg 2026-12-14): fall back to the newest scheduled snapshot if recent enough.
        rows=$(k get etcdsnapshots.rke.cattle.io -n fleet-default -l "rke.cattle.io/cluster-name=$c" -o json 2>/dev/null \
          | jq -r --arg s "$(date -u -d "-${SNAPSHOT_MAX_AGE:-21600} seconds" +%Y-%m-%dT%H:%M:%SZ)" '[.items[] | select(.metadata.creationTimestamp >= $s)] | sort_by(.metadata.creationTimestamp) | last // empty
            | [.metadata.name, (.metadata.labels["rke.cattle.io/node-name"] // ""), (.snapshotFile.location // "")] | @tsv' 2>/dev/null)
        have=$(grep -c . <<< "$rows" || true)
        if (( have == 0 )); then snapshot_issue "$c" "no new etcd snapshot within ${SNAPSHOT_WAIT:-600}s and none newer than ${SNAPSHOT_MAX_AGE:-21600}s"; continue; fi
        snapshot_issue "$c" "on-demand snapshot not executed; using the newest scheduled one (not taken at upgrade time)"
        want=$have
      fi
      (( have >= want )) || snapshot_issue "$c" "only $have of $want etcd node(s) produced a snapshot"
      copied=0
      while IFS=$'\t' read -r name node loc; do
        [[ -n $name ]] || continue
        DOWNSTREAM_SNAPSHOT_REPORT+="$c: $name ($node) $loc"$'\n'
        echo "downstream etcd snapshot: $c $node -> $name"
        if [[ $loc == s3://* || $loc == s3:* ]]; then copied=$((copied + 1)); continue; fi   # already off the node
        dir=$backup/$c/$stamp
        if copy_snapshot "$c" "$node" "${loc#file://}" "$dir"; then echo "  copied to $dir/${loc##*/}"; copied=$((copied + 1))
        else snapshot_issue "$c" "snapshot $name exists on node $node (${loc#file://}) but the copy to $dir failed"; fi
      done <<< "$rows"
    done
  fi
  if [[ -n $DOWNSTREAM_SNAPSHOT_ISSUES ]]; then snapshot_reminder; fi
  return 0
}
# One skipped/failed item: remember it and warn now.
snapshot_issue() { DOWNSTREAM_SNAPSHOT_ISSUES+="$1: $2"$'\n'; echo "WARNING: downstream etcd snapshot, $1: $2." >&2; }
snapshot_reminder() {
  {
    echo '================================================================================'
    echo 'NOTICE: some downstream clusters have NO usable pre-upgrade etcd snapshot copy:'
    printf '%s\n' "${DOWNSTREAM_SNAPSHOT_ISSUES%$'\n'}" | sed 's/^/  - /'
    echo "SAVE THE LOGS before anything else: ${LOG_FILE:-$LOG_DIR} (and the recovery record in ${RECOVERY_ROOT:-$LOG_DIR})."
    echo 'They show what each cluster looked like before the upgrade and which snapshots exist on the nodes.'
    echo '================================================================================'
  } >&2
}

# Preflight: run EVERY check, print one table (OK / WARN / FAIL) and what to do about each problem; never stops at the first one.
# FAIL = the upgrade would stop or break; WARN = it goes on but something is degraded. Read-only. Used by upgrade (PREFLIGHT=warn lets
# FAIL items through, PREFLIGHT=skip does not run it) and as `rancher-upgrade.sh preflight vX.Y.Z` (checks like offline).
PF_OK=0; PF_WARN=0; PF_FAIL=0; PF_FIX=
pf() {   # level item detail [what to do]
  case $1 in OK) PF_OK=$((PF_OK + 1));; WARN) PF_WARN=$((PF_WARN + 1));; *) PF_FAIL=$((PF_FAIL + 1));; esac
  printf '  %-5s %-20s %s\n' "$1" "$2" "$3"
  [[ $1 == OK || -z ${4:-} ]] || PF_FIX+="  - $2: $4"$'\n'
}
# Run a function that may die in a subshell; PF_MSG = its last "ERROR:" line.
pf_try() {
  local out
  out=$( ("$@") 2>&1 ) && return 0
  PF_MSG=$(grep '^ERROR:' <<< "$out" | tail -1 | sed 's/^ERROR: //' || true); PF_MSG=${PF_MSG:-$out}
  return 1
}
preflight() {
  PF_OK=0; PF_WARN=0; PF_FAIL=0; PF_FIX=
  local x ip n out rc miss need av h scheme port can=yes
  local -a gone=()
  echo "Preflight, Rancher v$TARGET ($ACTION), package $BUNDLE:"
  for x in kubectl helm cubectl jq skopeo python3 sha256sum; do command -v "$x" >/dev/null || gone+=("$x"); done
  if ((${#gone[@]})); then
    pf FAIL commands "missing: ${gone[*]}" "install them, or run on a CubeCOS controller"
    [[ " ${gone[*]} " != *" kubectl "* && " ${gone[*]} " != *" helm "* && " ${gone[*]} " != *" cubectl "* && " ${gone[*]} " != *" jq "* ]] || can=no
  else pf OK commands 'all present'; fi
  NODES=()
  if [[ $can == yes ]]; then
    if pf_try controllers; then controllers >/dev/null; pf OK controllers "${#NODES[@]}: ${NODES[*]}"
    else pf FAIL controllers "$PF_MSG" 'cubectl node list -r control must list every controller as name,ip,control'; fi
    if ! k get nodes >/dev/null 2>&1; then
      pf FAIL 'kubernetes API' "kubectl cannot reach the cluster (KUBECONFIG=$KUBECONFIG)" 'run on a k3s controller, or export KUBECONFIG=<file>'
      can=no
    else
      out=$(k get nodes -o json | jq -r '.items[] | select(([.status.conditions[]? | select(.type=="Ready") | .status] | first) != "True") | .metadata.name' 2>/dev/null | tr '\n' ' ' || true)
      if [[ -n $out ]]; then pf WARN 'k3s nodes' "not Ready: $out" 'on that node: systemctl status k3s; journalctl -u k3s -n 50'
      else pf OK 'k3s nodes' "all $(k get nodes --no-headers | grep -c .) Ready"; fi
    fi
  fi
  if [[ $can == yes ]]; then
    if pf_try current_release; then
      current_release
      if pf_try check_path; then pf OK 'version path' "v$CURRENT -> v$TARGET"
      else pf FAIL 'version path' "$PF_MSG" 'upgrade one minor at a time: pick the next minor (or a newer patch of this one)'; fi
    else pf FAIL 'rancher release' "$PF_MSG" 'helm --kubeconfig <file> -n cattle-system list'; fi
    if k -n cattle-system rollout status deployment/rancher --timeout=5s >/dev/null 2>&1; then pf OK 'rancher pods' 'deployment/rancher is rolled out'
    else pf FAIL 'rancher pods' 'deployment/rancher is not healthy' 'k -n cattle-system get pods -l app=rancher; describe the failing pod, fix it first'; fi
  fi
  if (( $(number "$TARGET") >= 2012000 )) && command -v helm >/dev/null; then
    x=$(helm version --template '{{.Version}}' 2>/dev/null || true); x=${x#v}; x=${x%%+*}
    n=$(number "$x" 2>/dev/null || echo 0)
    if [[ $x == 3.* ]] && (( n >= 3018000 )); then pf OK helm "v$x"
    else pf FAIL helm "v${x:-?}; Rancher v$TARGET needs Helm 3.18 or newer 3.x" 'install Helm 3.18+ (not 4.x)'; fi
  fi
  # Package
  if [[ $ACTION == online ]]; then pf OK package 'downloaded during the upgrade'
  elif [[ ! -s $BUNDLE/SHA256SUMS ]]; then
    pf FAIL package "no package at $BUNDLE" "copy the whole rancher-images/ folder (rsync -a keeps the image links), or on an online host: rancher-upgrade.sh download v$TARGET"
  elif ! command -v python3 >/dev/null; then pf FAIL package 'python3 missing, cannot check' 'install python3'
  else
    rc=0; out=$(package_state 2>&1) || rc=$?
    case $rc in
      0) pf OK package "$(grep -c . "$BUNDLE/images.tsv") images + chart present (hashes are checked only by --verify)"
         [[ -s $BUNDLE/cli.tgz ]] || pf WARN 'rancher CLI' 'package has no cli.tgz; the installed CLI stays' "add it on an online host: rancher-upgrade.sh download v$TARGET, then copy cli.tgz, cli-version.txt, SHA256SUMS";;
      10) miss=$(cd "$BUNDLE" && { awk '{print $2}' SHA256SUMS | sed 's#^\*##; s#^\./##' | while read -r x; do [[ -f $x ]] || echo "$x"; done; } | grep -c . || true)
          if online_available; then pf WARN package "$miss file(s) missing; offline upgrade will download them" 'or copy the missing files from the machine that built the package'
          else pf FAIL package "$miss file(s) missing and this host has no internet" "copy the missing files, or the whole rancher-images/ folder again; check: rancher-upgrade.sh --verify v$TARGET"; fi;;
      *) pf FAIL package "rejected: ${out##*Package rejected: }" "do not use it: copy the package again, or download to a new directory (OFFLINE_ROOT=<dir>); check: rancher-upgrade.sh --verify v$TARGET";;
    esac
  fi
  # Registries of every controller (each controller has its own registry:2; the upload step needs all of them)
  scheme=http; [[ ${REGISTRY_TLS_VERIFY:-false} == false ]] || scheme=https; port=${REGISTRY_PORT:-5080}
  for ip in ${NODES[@]+"${NODES[@]}"}; do
    if curl -sk --max-time 8 -o /dev/null "$scheme://$ip:$port/v2/"; then pf OK "registry $ip" ":$port answers"
    else pf FAIL "registry $ip" ":$port does not answer; image upload would stop" "on $ip: docker ps -a | grep ${REGISTRY_CONTAINER:-registry}; docker start ${REGISTRY_CONTAINER:-registry}"; fi
  done
  if [[ -s $BUNDLE/images.tsv && ${#NODES[@]} -gt 0 && $ACTION != online ]]; then
    need=$(du -skL "$BUNDLE/images" 2>/dev/null | cut -f1 || true); need=${need:-0}
    x=$(cat <<'EOF'
echo "PFDF $(hostname) $(df -Pk @D@ | awk 'NR==2 {print $4}')"
EOF
)
    out=$(cubectl node exec -r control -p "${x//@D@/${REGISTRY_DIR:-/opt/docker/registry}}" 2>&1 || true)
    n=0; miss=
    while read -r x h av; do
      [[ $x == PFDF && $av =~ ^[0-9]+$ ]] || continue
      n=$((n + 1)); (( av >= need )) || miss+="$h: $((av / 1048576)) GB free "
    done <<< "$out"
    if [[ -n $miss ]]; then pf WARN 'registry disk' "less than the package size ($((need / 1048576)) GB, upper bound: images already there are skipped): $miss" 'free space under /opt/docker/registry (rancher-upgrade.sh clean)'
    elif (( n > 0 )); then pf OK 'registry disk' "$n controller(s) have $((need / 1048576)) GB or more free"; fi
  fi
  # Downstream clusters and recovery points
  if [[ $can == yes ]]; then
    out=$(cluster_states | awk -F'\t' '!($2=="True" && ($3=="True" || $3=="-")) {printf "%s(Ready=%s Connected=%s) ", $1, $2, $3}')
    if [[ -n $out ]]; then pf WARN 'downstream clusters' "not Ready/Connected: $out" 'they are skipped for the etcd snapshot and the upgrade goes on; check cattle-cluster-agent there afterwards'
    else pf OK 'downstream clusters' "$(cluster_states | grep -c .) Ready/Connected"; fi
    out=$(k get clusters.provisioning.cattle.io -n fleet-default -o json 2>/dev/null | jq -r '.items[] | select(.spec.rkeConfig != null) | . as $c | (.status.conditions[]? | select(.type=="Updated" and .status!="True")) | "\($c.metadata.name): \(.message // .status) | "' 2>/dev/null | tr -d '\n' || true)
    if [[ -n $out ]]; then pf WARN 'unfinished changes' "$out" "the snapshot step may wait SNAPSHOT_WAIT on them; check rancher-system-agent on that cluster's node (journalctl -u rancher-system-agent), or DOWNSTREAM_ETCD_SNAPSHOT=no"; fi
  fi
  if [[ ${SKIP_ETCD_SNAPSHOT:-no} == yes ]]; then pf WARN 'etcd snapshot' 'SKIP_ETCD_SNAPSHOT=yes: no k3s snapshot before the upgrade' 'unset it'
  elif command -v k3s >/dev/null; then pf OK 'etcd snapshot' 'k3s found'
  else pf FAIL 'etcd snapshot' 'k3s not found on this host' 'run on a k3s controller, or SKIP_ETCD_SNAPSHOT=yes'; fi
  if [[ ${DOWNSTREAM_ETCD_SNAPSHOT:-yes} != no ]]; then
    x=${ETCD_BACKUP_DIR:-/mnt/cephfs/k8s}
    if [[ -d $x && -w $x ]]; then pf OK 'snapshot copies' "$x writable"
    else pf WARN 'snapshot copies' "$x missing or not writable: downstream snapshots stay on their nodes" 'mount it, or ETCD_BACKUP_DIR=<dir>'; fi
  fi
  [[ -n ${BACKUP_NAME:-} ]] && pf OK 'rancher backup' "$BACKUP_NAME" || pf WARN 'rancher backup' 'no BACKUP_NAME: recovery = helm rollback + etcd snapshot only' 'create a Backup (rancher-backup operator) and set BACKUP_NAME=<name>'
  echo "Preflight: $PF_OK OK, $PF_WARN WARN, $PF_FAIL FAIL."
  [[ -z $PF_FIX ]] || { echo 'What to do:'; printf '%s' "$PF_FIX"; }
  (( PF_FAIL == 0 ))
}
preflight_gate() {
  [[ ${PREFLIGHT:-yes} != skip ]] || return 0
  preflight && return 0
  [[ ${PREFLIGHT:-yes} != warn ]] || { echo 'WARNING: PREFLIGHT=warn: continuing although FAIL items remain.' >&2; return 0; }
  die 'Preflight has FAIL items (table above): fix them, or PREFLIGHT=warn to continue at your own risk.'
}

upgrade() {
  local saved version kubever
  preflight_gate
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
  trap '' HUP   # fallback when run in place (DETACH=no, tmux/screen, or no terminal)
  k -n cattle-system rollout status deployment/rancher --timeout=60s
  mkdir -p "${RECOVERY_ROOT:-$LOG_DIR}"; saved=$(mktemp -d "${RECOVERY_ROOT:-$LOG_DIR}/rancher-recovery-$CURRENT-XXXXXX")
  h get values rancher -o yaml > "$saved/values.yaml"
  h history rancher -o json > "$saved/history.json"
  k get namespace kube-system -o jsonpath='{.metadata.uid}' > "$saved/cluster-uid"
  [[ -z ${BACKUP_NAME:-} ]] || k get backups.resources.cattle.io "$BACKUP_NAME" -o json > "$saved/backup.json"
  printf '%s\n' "$CURRENT" > "$saved/version"
  CLUSTERS_BEFORE=$saved/clusters-before.tsv; cluster_states > "$CLUSTERS_BEFORE"
  scan_settings before "$saved/suspicious-settings.txt"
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
  etcd_snapshot; [[ -z ${ETCD_SNAPSHOT:-} ]] || printf '%s\n' "$ETCD_SNAPSHOT" > "$saved/etcd-snapshot"
  downstream_etcd_snapshot; [[ -z ${DOWNSTREAM_SNAPSHOT_REPORT:-} ]] || printf '%s' "$DOWNSTREAM_SNAPSHOT_REPORT" > "$saved/downstream-etcd-snapshots.txt"
  h upgrade rancher "$BUNDLE/rancher-$TARGET.tgz" "${args[@]}" --timeout "$TIMEOUT"
  strategy; wait_rollout
  version=$(k get settings.management.cattle.io server-version -o jsonpath='{.value}')
  [[ "$version" == "v$TARGET" ]] || die "Observed $version; target has not converged. No automatic rollback attempted."
  [[ -z $(k -n cattle-system exec deploy/rancher -c rancher -- printenv CATTLE_BASE_REGISTRY 2>/dev/null) ]] \
    || echo 'WARNING: CATTLE_BASE_REGISTRY is not empty in the Rancher pod; agents may point at registry.rancher.com.' >&2
  cli_install
  post_check
  echo "Rancher server $(k get settings.management.cattle.io server-version -o jsonpath='{.value}'), CLI: $(rancher -v 2>/dev/null || echo 'not installed')."
  [[ -z ${DOWNSTREAM_SNAPSHOT_ISSUES:-} ]] || snapshot_reminder
  echo "Rancher v$TARGET ready. Recovery record: $saved${ETCD_SNAPSHOT:+, etcd snapshot: $ETCD_SNAPSHOT}. Verify CMP, SAML, Fleet and downstream clusters."
}
rollback() {
  local history revision restore expected uid cm tm
  for x in helm kubectl jq cubectl skopeo; do need "$x"; done
  controllers; current_release
  (( $(number "$TARGET") < $(number "$CURRENT") )) || die 'Rollback target must be older than current release.'
  [[ -d ${RECOVERY_DIR:-} && -n ${RESTORE_NAME:-} ]] || die 'Set RECOVERY_DIR and RESTORE_NAME after restoring the matching Rancher backup; see rancher-upgrade.md.'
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
# Lowest Kubernetes minor still running: local nodes plus every Rancher-managed cluster (downstream included).
min_k8s_minor() {
  { k get nodes -o json; k get clusters.management.cattle.io -o json; } | python3 -c '
import sys,json,re
dec=json.JSONDecoder(); s=sys.stdin.read(); i=0; vs=[]
while True:
 while i<len(s) and s[i].isspace(): i+=1
 if i>=len(s): break
 o,i=dec.raw_decode(s,i)
 for it in o.get("items",[]):
  st=it.get("status",{}); v=st.get("nodeInfo",{}).get("kubeletVersion") or st.get("version",{}).get("gitVersion")
  m=re.match(r"v1\.(\d+)\.",v or "")
  if m: vs.append(int(m[1]))
if not vs: sys.exit(1)
print(min(vs))'
}
# Remove k3s/RKE2 version-tagged images older than the lowest Kubernetes minor in use from THIS controller's registry.
# Dry run unless APPLY=yes (or confirmed in the menu). Run on every controller: registries are per node.
clean_registry() {
  for x in python3 docker; do need "$x"; done
  local root=${REGISTRY_DIR:-/opt/docker/registry} name=${REGISTRY_CONTAINER:-registry} keep=${K8S_KEEP_MIN:-}
  local repos=$root/docker/registry/v2/repositories used list n
  [[ -d $repos ]] || die "Registry storage not found: $repos (run on a controller, or set REGISTRY_DIR)."
  keep=${keep#1.}
  [[ -n $keep ]] || keep=$(min_k8s_minor) || die 'Cannot detect the lowest Kubernetes minor in use; set K8S_KEEP_MIN=1.<minor>.'
  [[ $keep =~ ^[0-9]+$ ]] || die "Invalid K8S_KEEP_MIN: $keep (use 1.<minor>, e.g. 1.33)."
  used=$(mktemp); list=$(mktemp)
  k get pods -A -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.image}{"\n"}{end}{range .spec.initContainers[*]}{.image}{"\n"}{end}{end}' > "$used"
  python3 - "$repos" "$keep" "$used" > "$list" <<'PYCLEAN'
import os,re,sys
repos,keep,used=sys.argv[1],int(sys.argv[2]),sys.argv[3]
inuse=set()
for img in open(used).read().split():
 img=re.sub(r'^[^/]*[.:][^/]*/','',img)               # strip registry host
 inuse.add(img.replace('docker.io/','',1))
pat=re.compile(r'^v1\.(\d+)\.\d+-(k3s|rke2r)\d+')       # k3s/RKE2 tags only; kubectl v1.x.y etc. never match
for d,dirs,_ in os.walk(repos):
 if os.path.basename(d)!='tags' or os.path.basename(os.path.dirname(d))!='_manifests': continue
 repo=os.path.relpath(os.path.dirname(os.path.dirname(d)),repos)
 for t in sorted(os.listdir(d)):
  m=pat.match(t)
  if m and int(m[1])<keep:
   print(('KEEP-IN-USE' if f'{repo}:{t}' in inuse else 'REMOVE')+f'\t{repo}\t{t}')
 dirs[:]=[]
PYCLEAN
  rm -f "$used"
  n=$(grep -c '^REMOVE' "$list" || true)
  echo "Registry: $root  (keeping Kubernetes v1.$keep and newer)"
  awk -F'\t' '{c[$1" "$2]++} END{for(x in c) print "  " x ": " c[x] " tag(s)"}' "$list" | sort
  grep -h '^KEEP-IN-USE' "$list" | cut -f2- | sed 's/^/  in use, kept: /' || true
  echo "$n tag(s) to remove. Disk before: $(du -sh "$root" | cut -f1)"
  if (( n == 0 )); then rm -f "$list"; echo 'Nothing to clean.'; return 0; fi
  if [[ ${APPLY:-no} != yes ]]; then
    if [[ ${INTERACTIVE:-no} == yes ]]; then
      local a; read -r -p "Remove $n tags and garbage-collect (registry stops for a few minutes)? [y/N] " a
      [[ $a == [Yy]* ]] || { rm -f "$list"; die 'Cancelled.'; }
    else rm -f "$list"; echo 'Dry run. Re-run with APPLY=yes to remove.'; return 0; fi
  fi
  docker ps -a --format '{{.Names}}' | grep -qx "$name" || die "Registry container '$name' not found (set REGISTRY_CONTAINER)."
  local image; image=$(docker inspect "$name" --format '{{.Config.Image}}')
  docker stop "$name" >/dev/null
  # Tag links go first; --delete-untagged then drops the orphaned manifests and unshared blobs. Always restart the registry.
  local rc=0 kind repo tag
  while IFS=$'\t' read -r kind repo tag; do
    [[ $kind == REMOVE ]] && rm -rf "${repos:?}/$repo/_manifests/tags/$tag"
  done < "$list"
  docker run --rm -v "$root:/var/lib/registry" "$image" garbage-collect --delete-untagged /etc/docker/registry/config.yml >/dev/null || rc=$?
  docker start "$name" >/dev/null
  rm -f "$list"
  echo "Disk after: $(du -sh "$root" | cut -f1)"
  (( rc == 0 )) || die "garbage-collect failed (rc=$rc); registry restarted, tags already removed."
}
usage() {
  cat <<'HELP'
Usage: rancher-upgrade.sh [online|offline|rollback|download|upload|clean|verify|--verify|preflight] [vVERSION] [BUNDLE]
  --version        print the script release (YYYY.MM.DD.<seconds since midnight>); every run's log starts with it.
  --verify vX.Y.Z  check the offline package checksums only (no cluster, no network).
  Only download and --verify hash the package; upgrade/upload check files are present.
Default BUNDLE: /mnt/cephfs/glance/rancher-images/vVERSION when /mnt/cephfs/glance exists, else ./rancher-images/vVERSION
(OFFLINE_ROOT=dir to change). All versions share
<OFFLINE_ROOT>/images via vVERSION/images -> ../images, so each image is stored once.
Carry the whole rancher-images/ folder (rsync -a / tar keep the relative symlinks).
Download and upload run PARALLEL=10 image copies at once (1-99); re-run resumes.
No arguments: menu 1 online, 2 offline, 3 rollback, 4 download, 5 upload, 6 clean registry, 7 preflight.
preflight: read-only; runs every check (commands, controllers, k3s nodes, Rancher pods, version path, Helm, package files,
  every controller's :5080 registry and disk, downstream clusters, etcd snapshot prerequisites) and prints one OK/WARN/FAIL
  table with what to do for each problem. online/offline run it first and stop on FAIL (PREFLIGHT=warn continues anyway,
  PREFLIGHT=skip does not run it).
clean: on a controller, remove k3s/RKE2 images older than the lowest Kubernetes minor in use (local
  + downstream; K8S_KEEP_MIN=1.33 overrides) from that controller's :5080 registry. Dry run unless
  APPLY=yes. Stops the registry briefly for garbage-collect. Run on every controller.
Default v2.11.16; any version from v2.11.16 up (no upper cap; newer than v2.15.3 prints a NOTE). Minor versions
cannot be skipped. `latest` in place of a version picks the newest one in the chart repository (or in the local
packages for offline/upload): `rancher-upgrade.sh download latest`.
Offline automatically downloads missing package files; checksum corruption stops.
Default package scope: openstack (SCOPE=openstack-aws adds AWS; SCOPE=full = whole list), linux/amd64, Prime.
SCOPE=management: 2.11 only. Download menu asks openstack / openstack+AWS.
openstack scopes skip Apps & Marketplace images (monitoring, logging, istio, longhorn,
neuvector, ...) using rancher-images-sources.txt; MARKETPLACE=yes keeps them.
K8S_MIN=1.35 drops RKE2/K3s per-Kubernetes-version images older than 1.35 (default: keep all minors).
Package size: SLIM is the default for download/offline/online; --full (anywhere in the arguments) turns slim off.
  slim: K8S_PATCHES keeps only those RKE2/K3s patches (default "1.30.12 1.30.13 1.30.14 1.31.12 1.31.13 1.31.14
        1.32.11 1.32.12 1.32.13"; K8S_PATCHES= empty keeps all), and CILIUM_ONLY=yes drops Calico, Canal, Flannel,
        Multus, Whereabouts and cni-plugins images. Clusters must use cilium (canal is the RKE2 default CNI).
        K8S_LATEST=yes (newest patch per minor) is still available on its own.
  full: every Kubernetes patch and CNI. --full is independent of SCOPE.
  The size is recorded in mode.txt; an existing slim bundle is not reused for --full (or the reverse).
upload: push a verified bundle to every controller's :5080 (cubectl discovery,
or REGISTRY_HOSTS='ip1 ip2 ip3'). Never only the VIP: registries are per node.
CLI: matching rancher CLI is in every package (re-running download adds it to older packages)
and is installed on every controller on upgrade (UPDATE_CLI=no to skip; CLI_VERSION=x.y.z); the old one stays as
/usr/local/bin/rancher-<old version> (e.g. rancher-2.11.2).
Download menu lists only the latest patch of each minor (2.11.19, 2.12.15, ...).
online/offline upgrade first takes a k3s etcd snapshot (pre-rancher-<from>-to-<to>-<time>) and stops if it fails;
SKIP_ETCD_SNAPSHOT=yes skips it. It then asks Rancher for an etcd snapshot of every Rancher-provisioned downstream
cluster and copies node-local snapshots to ETCD_BACKUP_DIR (default /mnt/cephfs/k8s)/<cluster>/<time>/ over the nodes'
SSH. A cluster that cannot be snapshotted or copied is skipped with a warning and a "save the logs" notice; the upgrade
goes on. DOWNSTREAM_ETCD_SNAPSHOT=no skips the step; SNAPSHOT_WAIT=600 seconds per cluster.
See rancher-upgrade.md for backup, recovery and registry prerequisites.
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
  if [[ "$ACTION" == offline || "$ACTION" == upload || "$ACTION" == preflight ]]; then
    # Prefer packages already on disk, so the offline menu needs no internet.
    local cached
    cached=$(python3 - "${BUNDLE:-}" "$PWD" <<'PYVERS'
import pathlib,re,sys
roots=[pathlib.Path(sys.argv[1])] if sys.argv[1] else []
cwd=pathlib.Path(sys.argv[2])
roots += [*cwd.glob('rancher-offline*'), *cwd.glob('rancher-images/v2.*'), *cwd.glob('offline/v2.*'), *cwd.glob('v2.*')]
for root in roots:
 for chart in root.glob('rancher-*.tgz'):
  m=re.fullmatch(r'rancher-(2\.\d+\.\d+)\.tgz',chart.name)
  if m and (2,11,16)<=tuple(map(int,m[1].split('.'))): print(m[1])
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
# Menu probe: online mode needs the chart repository, so mark it when this host cannot reach it.
online_available() { command -v curl >/dev/null && curl -fsL --connect-timeout 5 --max-time 10 -r 0-0 -o /dev/null "$CHART_REPO/index.yaml" 2>/dev/null; }
# Newest plain X.Y.Z that available_versions offers (chart repository, or local packages for offline/upload).
latest_version() {
  available_versions | python3 -c 'import re,sys
vs=[v.strip() for v in sys.stdin if re.fullmatch(r"2\.[0-9]+\.[0-9]+",v.strip())]
vs=[v for v in vs if tuple(map(int,v.split(".")))>=(2,11,16)]
print(max(vs,key=lambda v:tuple(map(int,v.split(".")))) if vs else "")'
}
choose_version() {
  local raw versions v choice default= i=0 cur=
  local -a choices=()
  raw=$(available_versions) || die 'Unable to discover versions.'
  # online/offline: show the installed version (when this host can read it) and hide that version and older ones;
  # both limit the list to what check_path allows (newer patch of this minor, or the next minor).
  [[ ${ACTION:-} != online && ${ACTION:-} != offline ]] || cur=$( (current_release >/dev/null 2>&1; echo "${CURRENT:-}") 2>/dev/null | tail -1 || true)
  versions=$(printf '%s\n' "$raw" | LATEST_ONLY=$([[ ${ACTION:-} == download || ${ACTION:-} == online ]] && echo 1) CUR=$cur ACT=${ACTION:-} python3 -c 'import os,sys,re
key=lambda v:tuple(map(int,v.split(".")))
vs={v.strip() for v in sys.stdin if re.fullmatch(r"2\.[0-9]+\.[0-9]+",v.strip())}
vs=sorted((v for v in vs if (2,11,16)<=key(v)),key=key)
if os.environ.get("LATEST_ONLY"): vs=[v for i,v in enumerate(vs) if i+1==len(vs) or vs[i+1].split(".")[1]!=v.split(".")[1]]  # latest patch per minor
cur=os.environ.get("CUR","")
if re.fullmatch(r"2\.[0-9]+\.[0-9]+",cur):   # one step at a time: newer patch of this minor, or the next minor
 cm=int(cur.split(".")[1]); vs=[v for v in vs if (int(v.split(".")[1])==cm and key(v)>key(cur)) or int(v.split(".")[1])==cm+1]
print("\n".join(vs))')
  [[ -n "$versions" ]] || die "No available versions${cur:+ newer than the installed v$cur}; need v2.11.16 or newer."
  if [[ -n $cur ]]; then
    local cm=${cur#2.}; cm=${cm%%.*}
    echo "Installed Rancher: v$cur. Only the next step is listed: a newer v2.${cm}.x or v2.$((cm + 1)).x (minor versions cannot be skipped)."
  fi
  echo 'Available Rancher versions (upgrade/recovery prerequisites still apply):'
  while IFS= read -r v; do
    choices+=("$v"); i=$((i+1))
    if [[ "$v" == "${TARGET#v}" ]]; then
      default=$i; printf '%3d. v%s (default)\n' "$i" "$v"
    else printf '%3d. v%s\n' "$i" "$v"; fi
  done <<< "$versions"
  [[ -n $default ]] || default=1   # list can omit TARGET (latest-only / installed-version filter): first entry
  local all_hint=
  if [[ ${ACTION:-} == download ]]; then printf '%3s. all of the above (%d packages, one after the other)\n' a "${#choices[@]}"; all_hint=' or a for all'; fi
  while :; do
    read -r -p "Choose version number${all_hint}${default:+ [$default]}: " choice || die 'Version selection cancelled.'
    choice=${choice:-$default}
    if [[ -n $all_hint && $choice =~ ^([Aa]|[Aa][Ll][Ll])$ ]]; then
      ALL_TARGETS="${choices[*]}"; TARGET=${choices[${#choices[@]}-1]}; echo "Selected all: ${choices[*]}"; return
    fi
    if [[ "$choice" =~ ^[1-9][0-9]{0,3}$ ]] && (( choice <= ${#choices[@]} )); then
      TARGET=${choices[choice-1]}; echo "Selected Rancher v$TARGET"; return
    fi
    echo "Enter a number from 1 to ${#choices[@]}."
  done
}
# Default for online/offline on a terminal: preflight and the Proceed question run in the foreground, then the upgrade
# re-runs itself detached (setsid nohup: CubeCOS has no tmux) and this session follows its output. Ctrl-C or a dropped SSH
# session stops only the view; the upgrade goes on (follow again: tail -f <out file>). DETACH=no runs in this session.
# Already inside tmux/screen, or no terminal (stdin not a tty): runs in place. The child gets the exported environment.
detach_run() {
  [[ $ACTION =~ ^(online|offline)$ && ${DETACH:-yes} == yes && -z ${RU_DETACHED:-}${TMUX:-}${STY:-} && -t 0 ]] || return 0
  preflight_gate; confirm_apply
  local dir=$LOG_DIR out self pid tailpid rc
  { mkdir -p "$dir" && [[ -w $dir ]]; } 2>/dev/null || dir=/tmp
  out=$dir/rancher-upgrade-$ACTION-v$TARGET-$(date +%Y%m%d-%H%M%S).out
  self=${RU_SELF:-$(cd "$(dirname "$0")" && pwd)/$(basename "$0")}
  ( umask 077; : > "$out" )
  RU_DETACHED=1 RU_INTERACTIVE=no APPLY=yes PREFLIGHT=skip $(command -v setsid || true) nohup bash "$self" "$ACTION" "v$TARGET" "$BUNDLE" $([[ $MODE == full ]] && echo --full) > "$out" 2>&1 < /dev/null &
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
main() {
  # Preserve the original version-only online invocation.
  if [[ ${1:-} =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]]; then set -- online "$@"; fi
  local -a args=(); local a; MODE=slim
  for a in "$@"; do if [[ $a == --full ]]; then MODE=full; else args+=("$a"); fi; done
  set -- "${args[@]+"${args[@]}"}"
  ACTION=${1:-}; TARGET=${2:-${TARGET:-2.11.16}}
  local interactive=no online_tag=; INTERACTIVE=no
  CHART_REPO=${CHART_REPO:-https://charts.rancher.com/server-charts/prime}
  KUBECONFIG=${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}
  if [[ "$ACTION" == --version || "$ACTION" == version ]]; then echo "rancher-upgrade.sh release $RELEASE"; return; fi
  if [[ "$ACTION" == --help || "$ACTION" == help ]]; then usage; return; fi
  if [[ -z "$ACTION" ]]; then
    [[ -t 0 ]] || { usage; return 1; }
    online_available || online_tag=' (not available)'
    printf '1. Online upgrade%s\n2. Offline upgrade\n3. Rollback (after backup restore)\n4. Download offline package\n5. Upload package to controller registries (:5080)\n6. Clean registry (remove old Kubernetes images)\n7. Preflight check (read-only)\n' "$online_tag"
    read -r -p 'Select [1-7]: ' ACTION
    interactive=yes; INTERACTIVE=yes
  fi
  case "$ACTION" in --verify) ACTION=verify;; esac
  case "$ACTION" in 1) ACTION=online;; 2) ACTION=offline;; 3) ACTION=rollback;; 4) ACTION=download;; 5) ACTION=upload;; 6) ACTION=clean;; 7) ACTION=preflight;; esac
  case "$ACTION" in online|offline|rollback|download|upload|clean|verify|preflight) ;; *) die 'Unknown action; use --help.';; esac
  [[ -z $online_tag || $ACTION != online ]] || die "Online upgrade not available: cannot reach $CHART_REPO. Use 2 (offline) with a downloaded package."
  [[ "$interactive" != yes || $ACTION == clean ]] || choose_version
  TARGET=${TARGET#v}
  if [[ $TARGET == latest ]]; then
    TARGET=$(latest_version) && [[ -n $TARGET ]] || die 'Cannot determine the latest version (check connectivity, or give an explicit version).'
    echo "Latest available Rancher: v$TARGET"
  fi
  validate_version "$TARGET"
  BUNDLE=${3:-${BUNDLE:-${OFFLINE_ROOT:-$DEFAULT_OFFLINE_ROOT}/v$TARGET}}
  KUBECONFIG=${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}
  if [[ "$interactive" == yes && ( "$ACTION" == download || "$ACTION" == online ) && $MODE == slim ]]; then
    local m
    printf 'Package size:\n1. Slim (default): Kubernetes 1.30.12-14, 1.31.12-14, 1.32.11-13 only; cilium is the only CNI\n2. Full: every Kubernetes patch, every CNI\n'
    read -r -p 'Select [1]: ' m
    case "${m:-1}" in 1) ;; 2) MODE=full;; *) die 'Unknown package size.';; esac
  fi
  if [[ $MODE == slim ]]; then
    K8S_PATCHES=${K8S_PATCHES-1.30.12 1.30.13 1.30.14 1.31.12 1.31.13 1.31.14 1.32.11 1.32.12 1.32.13}; CILIUM_ONLY=${CILIUM_ONLY:-yes}
  fi
  if [[ "$interactive" == yes && -z ${SCOPE:-} && ( "$ACTION" == download || "$ACTION" == online ) ]]; then
    local c
    printf 'Package images:\n1. OpenStack (default)\n2. OpenStack + AWS\n'
    read -r -p 'Select [1]: ' c
    case "${c:-1}" in 1) SCOPE=openstack;; 2) SCOPE=openstack-aws;; *) die 'Unknown package option.';; esac
  fi
  TIMEOUT=${HELM_TIMEOUT:-15m}; WAIT=${WAIT:-10}; SCOPE=${SCOPE:-openstack}; export SCOPE
  [[ "$WAIT" =~ ^[1-9][0-9]*$ ]] || die 'WAIT must be a positive number of seconds.'
  CHART_REPO=${CHART_REPO:-https://charts.rancher.com/server-charts/prime}
  ASSET_BASE=${ASSET_BASE:-https://prime.ribs.rancher.io/rancher}
  SOURCE_REGISTRY=${SOURCE_REGISTRY:-registry.rancher.com}
  [[ -z ${RU_INTERACTIVE:-} ]] || INTERACTIVE=$RU_INTERACTIVE
  detach_run
  start_log "$ACTION-v$TARGET"
  RUN_START=$SECONDS; RUN_START_TS=$(date '+%F %T %Z')
  # Total wall time of this run (prompts included), printed on success and on failure.
  trap 'rc=$?; s=$((SECONDS - RUN_START)); printf "%s v%s %s: total %dm%02ds (%s -> %s)\n" "$ACTION" "$TARGET" "$( ((rc == 0)) && echo finished || echo "STOPPED (exit $rc)" )" $((s / 60)) $((s % 60)) "$RUN_START_TS" "$(date "+%F %T %Z")"' EXIT
  if [[ $ACTION == download && -n ${ALL_TARGETS:-} ]]; then download_all; return; fi
  case "$ACTION" in online|offline) upgrade;; rollback) rollback;; download) download;; upload) upload;; clean) clean_registry;; verify) verify_package;; preflight) preflight;; esac
}
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
