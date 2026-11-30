#!/usr/bin/env bash
# Independently authored Rancher 2.11 -> 2.12 Helm upgrade utility.
# No SSH or automatic Kubernetes/cert-manager upgrades. Run on a CubeCOS controller.
set -Eeuo pipefail
umask 077
usage() {
cat <<'HELP'
Usage:
  codex-rancher-upgrade.sh prepare --bundle DIR [--images]
  codex-rancher-upgrade.sh publish --bundle DIR --registry HOST[:PORT] [--insecure-registry] --execute
  codex-rancher-upgrade.sh upgrade --mode online|offline [options]

prepare: Resolve latest stable 2.11 and 2.12 charts; save both charts and
         full official image lists. --images saves Linux amd64 OCI archives
         with skopeo (large download). Run on an internet-connected host.
publish: Verify bundle checksums and push all archives to a private registry.
         Repeat for every independent registry behind node-local mirrors.
upgrade: Preview by default; --execute explicitly permits cluster changes.
         Run on a CubeCOS controller with cubectl. Supports one or three
         controllers, discovered using cubectl node list -r control.
         Single-controller rollout briefly interrupts Rancher service.

Upgrade options:
  --mode online|offline     Required; offline never downloads from the internet
  --bundle DIR              Required offline; prepared bundle, including charts
  --stage baseline|target   Default target. baseline upgrades within 2.11 first
  --kubeconfig FILE          Default KUBECONFIG, then local K3s/RKE2 config
  --context NAME            Optional explicit kube context
  --server-image REPO       Explicit server repo, without tag (preserves custom
                            repo by default; execute requires explicit selection
                            when the existing server image is customized)
  --registry HOST[:PORT]    Sets systemDefaultRegistry; all clusters must reach it
  --mirror-ready            Offline: attest ALL nodes/downstream mirrors have
                            the bundle images, CA/auth and endpoint configuration
  --compatibility-reviewed Attest release notes/support matrix reviewed for
                            local/downstream K8s, OS, extensions and custom build
  --backup-reference TEXT  Required for execution: verified recoverable backup
                            location/id (not just the Helm exports)
  --execute                 Apply changes (also required for publish)
  --work-dir DIR            New private output directory (default mktemp)
  --timeout DURATION       Helm/rollout timeout, default 15m
  --insecure-registry       Allow HTTP/untrusted TLS only for skopeo registry ops
  -h, --help

Examples (run previews first):
  ./codex-rancher-upgrade.sh upgrade --mode online --stage baseline
  ./codex-rancher-upgrade.sh prepare --bundle /data/rancher-bundle --images
  ./codex-rancher-upgrade.sh publish --bundle /data/rancher-bundle \
    --registry registry.example:5000 --execute
  ./codex-rancher-upgrade.sh upgrade --mode offline --bundle /data/rancher-bundle \
    --server-image registry.example:5000/rancher/rancher \
    --registry registry.example:5000 --mirror-ready

Run baseline first if requested by preflight, verify the site, take a fresh
backup, then run target. Add --execute --compatibility-reviewed and
--backup-reference 'verified backup ID' to authorize each upgrade.
For CubeCOS localhost:5080 mirrors, publish to every independent backing
registry; use --mirror-ready and omit --registry to preserve mirror semantics.
Do not set systemDefaultRegistry=localhost:5080 for downstream clusters unless
that same endpoint is correctly populated on every downstream node.

The tool preserves user Helm values and explicitly updates rancherImageTag.
It does not build Bigstack images: publish your compatible custom server image
for EACH target tag separately, or explicitly choose the upstream server repo.
Offline bundles cover the official Linux amd64 list, not custom images,
Windows, ARM64, external catalogs, or additional cert-manager/add-on images.
Prestage those separately. No automatic rollback: a Helm rollback alone cannot
reverse Rancher CRD/data migrations. Restore using the verified backup/runbook.
Sources:
 https://ranchermanager.docs.rancher.com/v2.12/getting-started/installation-and-upgrade/install-upgrade-on-a-kubernetes-cluster/upgrades
 https://github.com/rancher/rancher/releases/tag/v2.12.0
HELP
}
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null || die "Required command: $1"; }
trap 'printf "FAILED at line %s; inspect output directory %s. No automatic rollback.\n" "$LINENO" "${work:-not-created}" >&2' ERR
cmd=${1:-help}; [[ $# == 0 ]] || shift
mode= stage=target bundle= registry= server_image= context= work= backup=
kubeconfig=${KUBECONFIG:-}; execute=false; images=false; mirror=false; reviewed=false; tls=true; timeout=15m
while (($#)); do
  case $1 in
    --execute) execute=true; shift;;
    --images) images=true; shift;;
    --mirror-ready) mirror=true; shift;;
    --compatibility-reviewed) reviewed=true; shift;;
    --insecure-registry) tls=false; shift;;
    -h|--help) usage; exit 0;;
    --mode|--stage|--bundle|--registry|--server-image|--context|--work-dir|--backup-reference|--kubeconfig|--timeout)
      [[ $# -ge 2 && -n $2 && $2 != --* ]] || die "Missing value for $1"
      key=${1#--}; key=${key//-/_}; [[ $key != backup_reference ]] || key=backup
      [[ $key != work_dir ]] || key=work
      printf -v "$key" '%s' "$2"; shift 2;;
    *) die "Unknown argument: $1";;
  esac
done
case $cmd in help|-h|--help) usage; exit 0;; prepare|publish|upgrade) ;; *) die 'Unknown command';; esac
[[ $stage == baseline || $stage == target ]] || die 'Invalid stage'
[[ -z $registry || $registry =~ ^[a-zA-Z0-9.-]+(:[0-9]+)?$ ]] || die 'Registry must be host[:port], without scheme/path'
for dep in jq python3; do need "$dep"; done
if [[ -z $work ]]; then work=$(mktemp -d "${TMPDIR:-/tmp}/codex-rancher.XXXXXXXX"); else mkdir -m 700 "$work"; fi
printf 'Private output directory: %s\n' "$work"
# Isolate repository state; do not change the operator's Helm repositories.
export HELM_REPOSITORY_CONFIG="$work/repositories.yaml" HELM_REPOSITORY_CACHE="$work/repository"
repo=https://releases.rancher.com/server-charts/stable
checksum() {
  python3 - "$bundle" "$1" <<'PY'
import pathlib, hashlib, json, sys
p=pathlib.Path(sys.argv[1]); action=sys.argv[2]
def digest(f):
    h=hashlib.sha256()
    with f.open('rb') as s:
        for b in iter(lambda:s.read(8*1024*1024),b''): h.update(b)
    return h.hexdigest()
if action=='write':
    files={str(f.relative_to(p)):digest(f) for f in sorted(p.rglob('*')) if f.is_file() and f.name!='checksums.json'}
    (p/'checksums.json').write_text(json.dumps(files,indent=2)+'\n')
else:
    files=json.loads((p/'checksums.json').read_text())
    if not files: raise SystemExit('Empty checksum manifest')
    for name, expected in files.items():
        f=(p/name).resolve()
        if p.resolve() not in f.parents or not f.is_file() or digest(f)!=expected:
            raise SystemExit('Invalid bundle file: '+name)
    actual={str(f.relative_to(p)) for f in p.rglob('*') if f.is_file() and f.name!='checksums.json'}
    if actual != set(files): raise SystemExit('Bundle file inventory mismatch')
PY
}
fetch() {
  need helm; need curl
  helm repo add codex-rancher "$repo" >/dev/null
  helm repo update >/dev/null
  helm search repo codex-rancher/rancher --versions -o json > "$work/versions.json"
  for minor in 11 12; do
    version=$(jq -er --arg prefix "2.$minor." '[.[] | .version | select(startswith($prefix)) | select(test("^2\\.[0-9]+\\.[0-9]+$"))] | sort_by(split(".") | map(tonumber)) | last // error("No stable version")' "$work/versions.json")
    printf '%s\n' "$version" > "$bundle/version-$minor"
    helm pull codex-rancher/rancher --version "$version" --destination "$bundle" >/dev/null
    curl --fail --location --retry 3 "https://github.com/rancher/rancher/releases/download/v$version/rancher-images.txt" -o "$bundle/images-$minor.txt"
  done
  date -u +%FT%TZ > "$bundle/prepared-at"
}
image_map() {
  python3 - "$bundle" <<'PY'
import pathlib,sys,re
p=pathlib.Path(sys.argv[1]); names=set()
for n in (11,12):
    for line in (p/f'images-{n}.txt').read_text().splitlines():
        s=line.strip()
        if not s or s.startswith('#'): continue
        if not re.fullmatch(r'[A-Za-z0-9_./:@-]+',s) or ':' not in s: raise SystemExit('Invalid image: '+s)
        names.add(s)
seen={}
for i,s in enumerate(sorted(names)):
    parts=s.split('/'); first=parts[0]
    dest='/'.join(parts[1:]) if '.' in first or ':' in first or first=='localhost' else s
    if dest in seen and seen[dest]!=s: raise SystemExit('Registry path collision: '+dest)
    seen[dest]=s
    print(f'{i:05d}\t{s}\t{dest}')
PY
}
if [[ $cmd == prepare ]]; then
  [[ -n $bundle && ! -e $bundle ]] || die '--bundle must name a new directory'
  mkdir -m 700 -p "$bundle"
  fetch
  image_map > "$bundle/image-map.tsv"
  if $images; then
    need skopeo; mkdir "$bundle/images"
    while IFS=$'\t' read -r id src dest; do
      skopeo copy --override-os linux --override-arch amd64 "docker://$src" "oci-archive:$bundle/images/$id.tar"
    done < "$bundle/image-map.tsv"
  fi
  checksum write
  printf 'Bundle complete: %s. Keep checksums with the bundle; they detect transfer damage, not provenance.\n' "$bundle"
  exit 0
fi
if [[ $cmd == publish ]]; then
  [[ -d $bundle && -n $registry ]] || die 'publish requires --bundle and --registry'
  checksum verify; image_map > "$work/image-map.tsv"
  cmp "$work/image-map.tsv" "$bundle/image-map.tsv" || die 'Image map mismatch'
  while IFS=$'\t' read -r id src dest; do
    [[ -s $bundle/images/$id.tar ]] || die "Missing archive for $src; prepare --images"
  done < "$bundle/image-map.tsv"
  $execute || { echo 'Preview verified; use --execute to push all bundle images.'; exit 0; }
  need skopeo
  while IFS=$'\t' read -r id src dest; do
    skopeo copy --dest-tls-verify="$tls" "oci-archive:$bundle/images/$id.tar" "docker://$registry/$dest"
  done < "$bundle/image-map.tsv"
  echo 'Images published. Verify reachability/auth/trust on every local and downstream node.'
  exit 0
fi
[[ $mode == online || $mode == offline ]] || die 'upgrade requires --mode online|offline'
for dep in helm kubectl cubectl; do need "$dep"; done
[[ $(helm version --short) == v3.* ]] || die 'Helm 3 required'
if [[ -z $kubeconfig ]]; then
  for file in /etc/rancher/k3s/k3s.yaml /etc/rancher/rke2/rke2.yaml; do
    if [[ -r $file ]]; then kubeconfig=$file; break; fi
  done
fi
[[ -n $kubeconfig ]] || die 'Specify --kubeconfig (direct management-cluster API)'
export KUBECONFIG="$kubeconfig"
k=(kubectl); h=(helm)
if [[ -n $context ]]; then k+=(--context "$context"); h+=(--kube-context "$context"); fi
"${k[@]}" get --raw=/readyz >/dev/null
"${k[@]}" get nodes -o json > "$work/nodes.json"
cubectl node list -r control > "$work/controllers.csv"
# Match the CubeCOS inventory against this kubeconfig, not against worker count.
python3 - "$work/controllers.csv" "$work/nodes.json" > "$work/controllers.json" <<'PYCONTROLLERS'
import csv, json, sys
with open(sys.argv[1]) as f:
    rows = [[v.strip() for v in r] for r in csv.reader(f) if any(v.strip() for v in r)]
if len(rows) not in (1, 3):
    raise SystemExit('Expected one or three controllers from cubectl node list -r control')
with open(sys.argv[2]) as f:
    nodes = json.load(f)['items']
matched = []
for row in rows:
    if len(row) != 3 or not row[0] or not row[1] or not row[2].startswith('control'):
        raise SystemExit('Unrecognized cubectl controller row: ' + repr(row))
    name, ip, role = row
    found = [n for n in nodes if n['metadata']['name'] == name and
             any(a['type'] == 'InternalIP' and a['address'] == ip
                 for a in n['status'].get('addresses', []))]
    if len(found) != 1:
        raise SystemExit('Controller name/IP does not match Kubernetes inventory: ' + name)
    if name in [n['metadata']['name'] for n in matched]:
        raise SystemExit('Duplicate controller: ' + name)
    matched.append(found[0])
json.dump({'items': matched}, sys.stdout)
PYCONTROLLERS
controllers=$(jq '.items | length' "$work/controllers.json")
jq -e '.items | all(.[]; (.spec.unschedulable != true) and any(.status.conditions[]; .type=="Ready" and .status=="True") and all(.status.conditions[]; (.type!="DiskPressure" and .type!="MemoryPressure" and .type!="PIDPressure") or .status=="False"))' "$work/controllers.json" >/dev/null || die 'All CubeCOS controllers must be healthy and schedulable'
printf 'Detected %s CubeCOS controller(s).\n' "$controllers"
if [[ $controllers == 1 ]]; then
  echo 'Single-controller upgrade: Rancher will be unavailable while its pod is replaced.'
fi
"${k[@]}" -n cattle-system get deployment rancher -o json > "$work/deployment.json"
jq -e --argjson controllers "$controllers" '.spec.replicas==$controllers and .status.readyReplicas==.spec.replicas and .status.updatedReplicas==.spec.replicas and .status.observedGeneration==.metadata.generation' "$work/deployment.json" >/dev/null || die 'Rancher must be fully healthy with one replica per CubeCOS controller'
"${h[@]}" status rancher -n cattle-system -o json > "$work/helm-status.json"
jq -e '.info.status=="deployed"' "$work/helm-status.json" >/dev/null || die 'Helm release is not deployed'
"${h[@]}" get values rancher -n cattle-system -o json > "$work/values.json"
"${h[@]}" get manifest rancher -n cattle-system > "$work/previous-manifest.yaml"
current=$("${k[@]}" get settings.management.cattle.io server-version -o jsonpath='{.value}')
current=${current#v}
[[ $current =~ ^2\.(11|12)\.[0-9]+$ ]] || die "Unsupported source version: $current"
old_image=$(jq -er '.spec.template.spec.containers[] | select(.name=="rancher") | .image' "$work/deployment.json")
[[ $old_image == *":v$current" ]] || die 'Server setting and deployed image disagree'
if [[ $mode == online ]]; then
  bundle="$work/bundle"; mkdir "$bundle"; fetch
else
  [[ -d $bundle ]] || die 'Offline mode requires --bundle'
  checksum verify
fi
baseline=$(cat "$bundle/version-11"); target=$(cat "$bundle/version-12")
[[ $baseline =~ ^2\.11\.[0-9]+$ && $target =~ ^2\.12\.[0-9]+$ ]] || die 'Invalid bundle versions'
[[ $stage != baseline ]] || target=$baseline
printf 'Cluster context: %s\nCurrent: %s (%s)\nBaseline: %s; selected target: %s\nBundle prepared: %s\n' "$("${k[@]}" config current-context)" "$current" "$old_image" "$baseline" "$target" "$(cat "$bundle/prepared-at")"
[[ $current != "$target" ]] || { echo 'Already at selected version; no changes.'; exit 0; }
python3 - "$current" "$target" <<'PY'
import sys
if tuple(map(int,sys.argv[1].split('.'))) >= tuple(map(int,sys.argv[2].split('.'))):
    raise SystemExit('Downgrades are not supported')
PY
if [[ $stage == target && $current == 2.11.* && $current != "$baseline" ]]; then
  die "Upgrade with --stage baseline first ($current -> $baseline); take a fresh backup before 2.12"
fi
"${k[@]}" get clusters.management.cattle.io -o json > "$work/clusters.json"
jq -e 'all(.items[]; .spec.rancherKubernetesEngineConfig == null)' "$work/clusters.json" >/dev/null || die 'RKE1 clusters detected; migrate before 2.12'
"${k[@]}" get nodes.management.cattle.io -o json > "$work/management-nodes.json"
jq -e '.items | length==0' "$work/management-nodes.json" >/dev/null || die 'Legacy management nodes exist; review RKE1 resources'
"${k[@]}" get nodetemplates.management.cattle.io -o json > "$work/node-templates.json"
jq -e '.items | length==0' "$work/node-templates.json" >/dev/null || die 'Legacy node templates exist; review RKE1 resources'
chart="$bundle/rancher-$target.tgz"
[[ -s $chart ]] || die 'Missing target chart'
"${h[@]}" show chart "$chart" > "$work/chart.yaml"
app_version=$(awk '/^appVersion:/ {gsub(/["\047]/,"",$2); print $2}' "$work/chart.yaml")
[[ ${app_version#v} == "$target" ]] || die 'Chart appVersion mismatch'
explicit_image=$server_image
server_image=${server_image:-${old_image%:*}}
[[ $server_image =~ ^[a-zA-Z0-9][a-zA-Z0-9./:_-]+$ && ${server_image##*/} != *:* ]] || die 'Invalid server repository (omit tag)'
jq --arg image "$server_image" --arg tag "v$target" --arg registry "$registry" --arg mode "$mode" '(. // {}) | .rancherImage=$image | .rancherImageTag=$tag | if $registry!="" then .systemDefaultRegistry=$registry else . end | if $mode=="offline" then .useBundledSystemChart=true else . end' "$work/values.json" > "$work/upgrade-values.json"
# kubectl kustomize is local-only here. Store the rollout strategy in Helm's
# rendered manifest so a chart's surge defaults cannot deadlock anti-affinity.
mkdir "$work/render"
cat > "$work/render/kustomization.yaml" <<'YAML'
resources:
- input.yaml
patches:
- target:
    group: apps
    version: v1
    kind: Deployment
    name: rancher
  patch: |-
    - op: add
      path: /spec/strategy
      value:
        type: RollingUpdate
        rollingUpdate:
          maxSurge: 0
          maxUnavailable: 1
YAML
cat > "$work/post-renderer" <<'RENDER'
#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/render"
cat > input.yaml
kubectl kustomize .
RENDER
chmod 700 "$work/post-renderer"
args=(upgrade rancher "$chart" --namespace cattle-system --reset-values -f "$work/upgrade-values.json" --post-renderer "$work/post-renderer" --timeout "$timeout")
"${h[@]}" "${args[@]}" --dry-run > "$work/preview.txt"
printf 'Rendered preview: %s/preview.txt (may contain secrets).\nServer image: %s:v%s\n' "$work" "$server_image" "$target"
if ! $execute; then echo 'Preview only. No cluster or registry changes.'; exit 0; fi
$reviewed || die 'Execution requires --compatibility-reviewed'
[[ -n $backup ]] || die 'Execution requires --backup-reference'
if [[ $old_image != rancher/rancher:* && $old_image != docker.io/rancher/rancher:* && -z $explicit_image ]]; then
  die 'Custom server image detected; explicitly select --server-image after compatibility review'
fi
if [[ $mode == offline ]]; then $mirror || die 'Offline execution requires --mirror-ready'; fi
need skopeo
skopeo inspect --tls-verify="$tls" "docker://$server_image:v$target" > "$work/server-image.json"
printf '%s\n' "$backup" > "$work/backup-reference.txt"
# Serialize on this administration host. Operators must not run concurrent
# upgrades from different hosts; Helm also rejects pending operations.
lock="${TMPDIR:-/tmp}/codex-rancher-upgrade.lock"
mkdir "$lock" || die "Another upgrade or stale lock exists: $lock"
trap 'rmdir "$lock"' EXIT
"${h[@]}" "${args[@]}" --wait --wait-for-jobs > "$work/upgrade-result.txt"
"${k[@]}" -n cattle-system rollout status deployment/rancher --timeout="$timeout"
"${k[@]}" -n cattle-system get deployment rancher -o json > "$work/after.json"
jq -e --arg image "$server_image:v$target" '.status.updatedReplicas==.spec.replicas and .status.availableReplicas==.spec.replicas and any(.spec.template.spec.containers[]; .name=="rancher" and .image==$image)' "$work/after.json" >/dev/null || die 'Deployment verification failed'
for ((attempt=0; attempt<60; attempt++)); do
  actual=$("${k[@]}" get settings.management.cattle.io server-version -o jsonpath='{.value}')
  [[ $actual != "v$target" ]] || break
  sleep 5
done
[[ $actual == "v$target" ]] || die 'Rancher server-version did not converge'
"${k[@]}" get pods -A -o wide > "$work/pods-after.txt"
"${k[@]}" get clusters.management.cattle.io -o json > "$work/clusters-after.json"
echo "Rancher server upgraded to v$target. Verify downstream connectivity, Fleet/webhook, UI login, SSO and provisioning before closing the maintenance window. Evidence: $work"
