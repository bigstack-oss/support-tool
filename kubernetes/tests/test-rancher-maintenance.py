#!/usr/bin/env python3
"""No network/cluster access. Tests source the script and stub command boundaries."""
import hashlib, os, pathlib, subprocess, tempfile, unittest
SCRIPT=pathlib.Path(__file__).resolve().parents[1]/'rancher-upgrade.sh'
class MaintenanceTests(unittest.TestCase):
 def run_bash(self, code, **env):
  return subprocess.run(['bash','-c','source "$SCRIPT"\n'+code],text=True,capture_output=True,env={**os.environ,'SCRIPT':str(SCRIPT),'LOG_DIR':tempfile.mkdtemp(),**env})   # run logs out of /var/log/kubernetes
 def test_version_bounds(self):
  for v in ['v2.11.16','2.11.19','2.12.0','2.13.11','2.14.7','v2.15.3']:
   self.assertEqual(self.run_bash('validate_version "$V"',V=v).returncode,0,v)
  for v in ['2.11.15','2.15.4','2.16.0','2.12.0-rc1','2.012.1','garbage','999999999999.1.1']:
   self.assertNotEqual(self.run_bash('validate_version "$V"',V=v).returncode,0,v)
 def test_controllers(self):
  r=self.run_bash("cubectl() { [[ \"$*\" == 'node list -r control' ]] || return 9; printf 'cc141,10.32.10.141,control-converged\\ncc142,10.32.10.142,control-converged\\ncc143,10.32.10.143,control-converged\\n'; }; controllers; [[ ${#NODES[@]} == 3 && ${NODES[2]} == 10.32.10.143 ]]")
  self.assertEqual(r.returncode,0,r.stderr)
  r=self.run_bash("cubectl() { echo 'cc,10.32.10.999,control'; }; controllers")
  self.assertNotEqual(r.returncode,0)
 def test_installed_version_range(self):
  def cur(v): return self.run_bash('h() { echo "[{\\"app_version\\":\\"$V\\"}]"; }; current_release && check_path',V=v,TARGET='2.11.19')
  self.assertEqual(cur('v2.11.6').returncode,0,cur('v2.11.6').stderr)
  self.assertIn('only upgrades from v2.11.0',cur('v2.10.9').stderr)
  self.assertIn('not plain X.Y.Z',cur('v2.11.6-bigstack').stderr)
 def test_upgrade_paths(self):
  self.assertEqual(self.run_bash('CURRENT=2.11.16; TARGET=2.11.19; check_path').returncode,0)
  for target in ['2.11.15','2.13.0','2.15.3']:
   self.assertNotEqual(self.run_bash(f'CURRENT=2.11.16; TARGET={target}; check_path').returncode,0)
  r=self.run_bash('CURRENT=2.12.15; TARGET=2.12.15; check_path')   # same version = re-apply
  self.assertEqual(r.returncode,0,r.stderr); self.assertIn('re-applying',r.stderr)
  r=self.run_bash('CURRENT=2.11.16; TARGET=2.12.15; check_path')
  self.assertEqual(r.returncode,0,r.stderr); self.assertIn('NOTE: minor upgrade',r.stderr)
 def bundle(self,p):
  (p/'images').mkdir()
  refs=['rancher/rancher:v2.11.16','rancher/rancher-agent:v2.11.16']
  (p/'rancher-2.11.16.tgz').write_text('chart')
  (p/'scope.txt').write_text('management\n')
  (p/'selected-images.txt').write_text('\n'.join(refs)+'\n')
  (p/'images.tsv').write_text(''.join(f'{ref}\timages/image{i}.tar\n' for i,ref in enumerate(refs)))
  for i in range(2): (p/f'images/image{i}.tar').write_text('image')
  (p/'SHA256SUMS').write_text(''.join(hashlib.sha256(f.read_bytes()).hexdigest()+'  ./'+str(f.relative_to(p))+'\n' for f in p.rglob('*') if f.is_file()))
 def test_checksum_and_missing(self):
  with tempfile.TemporaryDirectory() as tmp:
   p=pathlib.Path(tmp); self.bundle(p)
   def check(): return self.run_bash('TARGET=2.11.16; package_state',BUNDLE=tmp,VERIFY_FULL='1')
   self.assertEqual(check().returncode,0)
   (p/'images/image0.tar').unlink()
   self.assertEqual(check().returncode,10)
   (p/'images/image1.tar').write_text('corrupt')
   self.assertEqual(check().returncode,11)
   (p/'images.tsv').unlink()
   self.assertEqual(check().returncode,11) # Missing inventory must not hide corruption.
 def test_upgrade_upload_do_not_rehash(self):
  with tempfile.TemporaryDirectory() as tmp:
   p=pathlib.Path(tmp); self.bundle(p)
   (p/'images/image1.tar').write_text('corrupt')   # only a full check can see this
   r=self.run_bash('TARGET=2.11.16; package_state',BUNDLE=tmp)
   self.assertEqual(r.returncode,0,r.stderr); self.assertNotIn('[verify',r.stderr)
   r=self.run_bash('TARGET=2.11.16; verify_package',BUNDLE=tmp)
   self.assertNotEqual(r.returncode,0); self.assertIn('checksum mismatch',r.stderr)
   (p/'images/image0.tar').unlink()                 # missing files are still caught quickly
   self.assertEqual(self.run_bash('TARGET=2.11.16; package_state',BUNDLE=tmp).returncode,10)
 def test_stale_backup_name_without_operator(self):
  r=self.run_bash('k() { [[ "$*" == "get crd backups.resources.cattle.io" ]] && return 1; echo UNEXPECTED; }; BACKUP_NAME=pre; BACKUP_FILE=/nope; readiness')
  self.assertEqual(r.returncode,0,r.stderr); self.assertIn('ignored: rancher-backup operator not installed',r.stderr); self.assertNotIn('UNEXPECTED',r.stdout)
  r=self.run_bash('k() { [[ "$*" == "get crd backups.resources.cattle.io" ]] && return 0; echo "{}"; }; BACKUP_NAME=pre; readiness')
  self.assertNotEqual(r.returncode,0); self.assertIn('is not Ready',r.stderr)
 def test_download_menu_latest_patch_only(self):
  code='available_versions() { printf "2.11.16\\n2.11.19\\n2.12.0\\n2.12.15\\n2.13.11\\n2.13.2\\n"; }; TARGET=2.11.16; choose_version <<< 2; echo "T=$TARGET"'
  r=self.run_bash('ACTION=download; '+code)
  self.assertEqual(r.returncode,0,r.stderr); self.assertIn('T=2.12.15',r.stdout)
  self.assertNotIn('v2.12.0',r.stdout); self.assertNotIn('v2.11.16',r.stdout); self.assertIn('v2.13.11',r.stdout)
  r=self.run_bash('ACTION=offline; '+code)                       # other menus keep every version
  self.assertIn('v2.12.0',r.stdout)
 def test_existing_package_gets_cli(self):
  with tempfile.TemporaryDirectory() as tmp:
   p=pathlib.Path(tmp); self.bundle(p)
   r=self.run_bash('need() { :; }; fetch() { echo cli > "$2"; }; TARGET=2.11.16; SCOPE=openstack; download',BUNDLE=tmp)
   self.assertEqual(r.returncode,0,r.stderr); self.assertIn('CLI v2.11.16 added',r.stdout)
   self.assertEqual((p/'cli-version.txt').read_text(),'2.11.16\n')
   self.assertIn('./cli.tgz',(p/'SHA256SUMS').read_text())
   self.assertEqual(self.run_bash('TARGET=2.11.16; package_state',BUNDLE=tmp,VERIFY_FULL='1').returncode,0)
 def test_fallback(self):
  r=self.run_bash('package_state() { [[ ${fixed:-no} == yes ]] && return 0; return 10; }; download() { fixed=yes; echo DOWNLOADED; }; ensure_package')
  self.assertEqual(r.returncode,0,r.stderr); self.assertIn('DOWNLOADED',r.stdout)
  r=self.run_bash('package_state() { return 11; }; download() { echo SHOULD_NOT_RUN; }; ensure_package')
  self.assertNotEqual(r.returncode,0); self.assertNotIn('SHOULD_NOT_RUN',r.stdout)
 def test_rollout_failure_is_not_swallowed(self):
  r=self.run_bash('WAIT=0; TIMEOUT=1s; k() { return 7; }; progress() { :; }; wait_rollout')
  self.assertEqual(r.returncode,7,r.stderr)
 def test_rollback_blocks_before_mutation(self):
  r=self.run_bash('need() { :; }; controllers() { NODES=(10.32.10.141); }; current_release() { CURRENT=2.12.15; }; h() { echo MUTATION; }; TARGET=2.11.16; rollback')
  self.assertNotEqual(r.returncode,0); self.assertNotIn('MUTATION',r.stdout)
 def test_download_default_and_numeric_option(self):
  r=self.run_bash('download() { echo "TARGET=$TARGET ACTION=$ACTION"; }; main 4')
  self.assertEqual(r.returncode,0); self.assertIn('TARGET=2.11.16 ACTION=download',r.stdout)
 def test_upload_versions_from_local_package(self):
  with tempfile.TemporaryDirectory() as tmp:
   d=pathlib.Path(tmp)/'rancher-offline-v2.15.3'; d.mkdir(); (d/'rancher-2.15.3.tgz').write_text('chart')
   r=subprocess.run(['bash','-c','source "$SCRIPT"; cd "$D"; fetch() { echo NETWORK; return 1; }; ACTION=upload BUNDLE= available_versions'],text=True,capture_output=True,env={**os.environ,'SCRIPT':str(SCRIPT),'D':tmp})
   self.assertEqual(r.returncode,0,r.stderr); self.assertEqual(r.stdout.split(),['2.15.3'])
 def test_download_scope_filter(self):
  lst='rancher/rancher:v2.15.3\nrancher/eks-operator:v1.15.3\nrancher/mirrored-cilium-operator-aws:v1.20.2\nrancher/aks-operator:v1.15.3\nrancher/mirrored-cloud-provider-vsphere:v1.36.0\nrancher/charts/rancher-ali-operator:110.2.0_up1.15.2\nrancher/harvester-csi-driver:v0.2.11\nrancher/fleet:v0.14.0\n'
  for scope,want in [('openstack',['rancher/rancher:v2.15.3','rancher/fleet:v0.14.0']),
                     ('openstack-aws',['rancher/rancher:v2.15.3','rancher/eks-operator:v1.15.3','rancher/mirrored-cilium-operator-aws:v1.20.2','rancher/fleet:v0.14.0'])]:
   with tempfile.TemporaryDirectory() as tmp:
    # skopeo stub fails, so download stops right after image selection.
    code=f'''need() {{ :; }}; chart_version() {{ echo 2.15.3; }}; python3() {{ :; }}; skopeo() {{ return 1; }}
fetch() {{ case "$1" in *rancher-images.txt) printf '%s' "$LST" > "$2";; *) : > "$2";; esac; }}
CHART_REPO=x; ASSET_BASE=x; SOURCE_REGISTRY=x; TARGET=2.15.3; SCOPE={scope}; download'''
    self.run_bash(code+' || true',BUNDLE=tmp,LST=lst)
    self.assertEqual((pathlib.Path(tmp)/'selected-images.txt').read_text().splitlines(),want,scope)
 def test_shared_offline_store_dedups(self):
  code=r'''need() { :; }; chart_version() { echo "$TARGET"; }
fetch() { case "$1" in
  *rancher-images.txt) printf '%s\n' rancher/rancher:v$TARGET rancher/rancher-agent:v$TARGET rancher/fleet:v1 > "$2";;
  *.tgz) echo "chart-$TARGET" > "$2";;
  *index.yaml) printf '  - apiVersion: v2\n    version: %s\n    digest: %s\n' "$TARGET" "$(sha256sum < "$BUNDLE/rancher-$TARGET.tgz" | cut -d' ' -f1)" > "$2";; esac; }
skopeo() { [[ $1 == copy ]] || return 0; local d=${!#}; d=${d#oci-archive:}; echo "COPY ${d#*.part:}" >> "$TRACE"; echo "img ${d#*.part:}" > "${d%%.part:*}.part"; }
CHART_REPO=x; ASSET_BASE=x; SOURCE_REGISTRY=x; SCOPE=full; download'''
  with tempfile.TemporaryDirectory() as tmp:
   root=pathlib.Path(tmp)/'offline'; trace=pathlib.Path(tmp)/'trace'
   for v in ['2.14.7','2.15.3']:
    r=self.run_bash(f'TARGET={v}; '+code,BUNDLE=str(root/f'v{v}'),TRACE=str(trace))
    self.assertEqual(r.returncode,0,r.stderr)
    self.assertTrue((root/f'v{v}'/'images').is_symlink())
   # fleet:v1 is in both versions but downloaded once into the shared store.
   self.assertEqual(trace.read_text().splitlines().count('COPY rancher/fleet:v1'),1)
   self.assertEqual(len(list((root/'images').iterdir())),5)
   for v in ['2.14.7','2.15.3']:
    self.assertEqual(self.run_bash(f'TARGET={v}; package_state',BUNDLE=str(root/f'v{v}')).returncode,0,v)
   (root/'images'/'rancher_fleet_v1.tar').write_text('tampered')
   self.assertEqual(self.run_bash('TARGET=2.14.7; package_state',BUNDLE=str(root/'v2.14.7'),VERIFY_FULL='1').returncode,11)
 def test_parallel_failure_then_resume(self):
  code=r'''need() { :; }; chart_version() { echo "$TARGET"; }
fetch() { case "$1" in
  *rancher-images.txt) printf '%s\n' rancher/rancher:v$TARGET rancher/rancher-agent:v$TARGET rancher/a:v1 rancher/b:v1 rancher/c:v1 > "$2";;
  *.tgz) echo "chart-$TARGET" > "$2";;
  *index.yaml) printf '  - apiVersion: v2\n    version: %s\n    digest: %s\n' "$TARGET" "$(sha256sum < "$BUNDLE/rancher-$TARGET.tgz" | cut -d' ' -f1)" > "$2";; esac; }
skopeo() { [[ $1 == copy ]] || return 0; local d=${!#}; d=${d#oci-archive:}
  [[ ${d#*.part:} == rancher/b:v1 && -n ${FAIL_B:-} ]] && { echo boom; return 1; }
  echo "COPY ${d#*.part:}" >> "$TRACE"; echo "img ${d#*.part:}" > "${d%%.part:*}.part"; }
CHART_REPO=x; ASSET_BASE=x; SOURCE_REGISTRY=x; SCOPE=full; TARGET=2.14.7; PARALLEL=3; download'''
  with tempfile.TemporaryDirectory() as tmp:
   b=str(pathlib.Path(tmp)/'offline'/'v2.14.7'); trace=pathlib.Path(tmp)/'trace'
   r=self.run_bash(code,BUNDLE=b,TRACE=str(trace),FAIL_B='1')
   self.assertNotEqual(r.returncode,0); self.assertIn('1 image(s) failed',r.stderr); self.assertIn('FAILED rancher/b:v1: boom',r.stderr)
   self.assertEqual(len(trace.read_text().splitlines()),4)
   trace.unlink()
   r=self.run_bash(code,BUNDLE=b,TRACE=str(trace))
   self.assertEqual(r.returncode,0,r.stderr)
   self.assertEqual(trace.read_text().splitlines(),['COPY rancher/b:v1']) # only the failed one again
   self.assertEqual(self.run_bash('TARGET=2.14.7; package_state',BUNDLE=b).returncode,0)
 def test_marketplace_images_excluded(self):
  lst='rancher/rancher:v2.15.3\nrancher/appco-grafana:12\nrancher/mirrored-library-nginx:1\nrancher/shell:v1\nrancher/hardened-calico:v3\n'
  src=('rancher/rancher:v2.15.3 rancher\nrancher/appco-grafana:12 rancher-monitoring:110.0.1+up1\n'
       'rancher/mirrored-library-nginx:1 rancher-monitoring-dashboards:1,longhorn:2\n'
       'rancher/shell:v1 rancher-monitoring:110.0.1+up1\nrancher/hardened-calico:v3 rke2All,rancher-istio:1\n')
  for market,want in [('no',['rancher/rancher:v2.15.3','rancher/shell:v1','rancher/hardened-calico:v3']),
                      ('yes',lst.split())]:
   with tempfile.TemporaryDirectory() as tmp:
    code='''need() { :; }; chart_version() { echo 2.15.3; }; python3() { :; }; skopeo() { return 1; }
fetch() { case "$1" in *rancher-images.txt) printf '%s' "$LST" > "$2";; *sources.txt) printf '%s' "$SRC" > "$2";; *) : > "$2";; esac; }
CHART_REPO=x; ASSET_BASE=x; SOURCE_REGISTRY=x; TARGET=2.15.3; SCOPE=openstack; download'''
    self.run_bash(code+' || true',BUNDLE=tmp,LST=lst,SRC=src,MARKETPLACE=market)
    self.assertEqual((pathlib.Path(tmp)/'selected-images.txt').read_text().splitlines(),want,market)
 def test_k8s_min_filter(self):
  lst=('rancher/rancher:v2.15.3\nrancher/rke2-runtime:v1.34.12-rke2r1\nrancher/rke2-runtime:v1.35.9-rke2r1\n'
       'rancher/system-agent-installer-k3s:v1.36.5-k3s1\nrancher/appco-kubernetes-cluster-autoscaler:1.34.0-3.4\n'
       'rancher/mirrored-cilium-cilium-envoy:v1.33.4-1\nrancher/rke2-cloud-provider:v1.34.12-0.2026-build\n')
  with tempfile.TemporaryDirectory() as tmp:
   code='''need() { :; }; chart_version() { echo 2.15.3; }; python3() { :; }; skopeo() { return 1; }
fetch() { case "$1" in *rancher-images.txt) printf '%s' "$LST" > "$2";; *) : > "$2";; esac; }
CHART_REPO=x; ASSET_BASE=x; SOURCE_REGISTRY=x; TARGET=2.15.3; SCOPE=full; K8S_MIN=1.35; download'''
   self.run_bash(code+' || true',BUNDLE=tmp,LST=lst)
   self.assertEqual((pathlib.Path(tmp)/'selected-images.txt').read_text().splitlines(),
    ['rancher/rancher:v2.15.3','rancher/rke2-runtime:v1.35.9-rke2r1','rancher/system-agent-installer-k3s:v1.36.5-k3s1','rancher/mirrored-cilium-cilium-envoy:v1.33.4-1'])
  r=self.run_bash('need() { :; }; fetch() { : > "$2"; }; chart_version() { echo 2.15.3; }; python3() { :; }; CHART_REPO=x ASSET_BASE=x; TARGET=2.15.3; SCOPE=full; K8S_MIN=135; download',BUNDLE=tempfile.mkdtemp())
  self.assertIn('K8S_MIN must look like 1.35',r.stderr)
 def test_upload_pushes_every_host(self):
  with tempfile.TemporaryDirectory() as tmp:
   p=pathlib.Path(tmp); self.bundle(p)
   trace=p/'trace'
   r=self.run_bash('registry_has() { return 1; }; skopeo() { echo "SKOPEO $*" >> "$TRACE"; }; TARGET=2.11.16; PARALLEL=4; upload',BUNDLE=tmp,TRACE=str(trace),REGISTRY_HOSTS='10.0.0.1 10.0.0.2 10.0.0.3')
   self.assertEqual(r.returncode,0,r.stderr)
   for ip in ['10.0.0.1','10.0.0.2','10.0.0.3']:
    self.assertIn(f'docker://{ip}:5080/rancher/rancher-agent:v2.11.16',trace.read_text())
    self.assertIn(f'[{ip} 2/2] uploaded rancher/rancher-agent:v2.11.16',r.stdout)
   # One host down: the others still finish, run fails with a count.
   r=self.run_bash('registry_has() { return 1; }; skopeo() { [[ $1 == copy && ${!#} == *10.0.0.2:* ]] && { echo refused; return 1; }; return 0; }; TARGET=2.11.16; upload',BUNDLE=tmp,REGISTRY_HOSTS='10.0.0.1 10.0.0.2 10.0.0.3')
   self.assertNotEqual(r.returncode,0); self.assertIn('2 upload(s) failed',r.stderr); self.assertIn('[10.0.0.3 2/2] uploaded',r.stdout)
   # Already in the registry: nothing copied.
   r=self.run_bash('registry_has() { return 0; }; skopeo() { [[ $1 == copy ]] && echo COPIED; return 0; }; TARGET=2.11.16; upload',BUNDLE=tmp,REGISTRY_HOSTS='10.0.0.1')
   self.assertEqual(r.returncode,0,r.stderr); self.assertNotIn('COPIED',r.stdout); self.assertIn('present rancher/rancher:v2.11.16',r.stdout)
   (p/'images/image0.tar').unlink()
   r=self.run_bash('skopeo() { echo SHOULD_NOT_RUN; }; TARGET=2.11.16; upload',BUNDLE=tmp,REGISTRY_HOSTS='10.0.0.1')
   self.assertNotEqual(r.returncode,0); self.assertNotIn('SHOULD_NOT_RUN',r.stdout)
 def test_cli_not_required_for_package_or_target(self):
  r=self.run_bash('package_state() { return 0; }; TARGET=2.15.3; validate_version "$TARGET"; ensure_package')
  self.assertEqual(r.returncode,0,r.stderr)
 def test_upgrade_order(self):
  with tempfile.TemporaryDirectory() as tmp:
   p=pathlib.Path(tmp); (p/'backup.tar.gz').write_text('backup')
   code=r'''need() { :; }
controllers() { NODES=(10.32.10.141); }
current_release() { CURRENT=2.11.16; }
ensure_package() { :; }
chart_version() { echo 2.11.19; }
h() { case "$*" in *'-o json'*) [[ $1 == history ]] && echo '[{"revision":3}]' || echo '{"replicas":1}';; get*) echo 'replicas: 1';; upgrade*) echo UPGRADE >> "$TRACE";; esac; }
k() { case "$*" in 'version -o json') echo '{"serverVersion":{"gitVersion":"v1.32.13+k3s1"}}';; *server-version*) echo v2.11.19;; *) echo uid;; esac; }
helm() { echo rendered; }
seed() { echo SEED >> "$TRACE"; }
prime_mirror() { echo MIRROR >> "$TRACE"; }
skopeo() { :; }
strategy() { echo STRATEGY >> "$TRACE"; }
wait_rollout() { echo WAIT >> "$TRACE"; }
cli_install() { :; }
post_check() { echo POST >> "$TRACE"; }
TARGET=2.11.19; ACTION=offline; TIMEOUT=15m
upgrade
'''
   r=self.run_bash(code,BUNDLE=tmp,RECOVERY_ROOT=tmp,TRACE=str(p/'trace'))
   self.assertEqual(r.returncode,0,r.stderr); self.assertIn('without a Rancher backup',r.stderr)
   tv=next(pathlib.Path(tmp).glob('rancher-recovery-*/target-values.json')).read_text()
   self.assertIn('"name": "CATTLE_BASE_REGISTRY"',tv); self.assertIn('"replicas": 1',tv)
   self.assertIn('"systemDefaultRegistry": ""',tv)
   self.assertEqual((p/'trace').read_text().splitlines(),['SEED','MIRROR','UPGRADE','STRATEGY','WAIT','POST'])
 def test_prime_mirror_idempotent_and_counted(self):
  with tempfile.TemporaryDirectory() as tmp:
   p=pathlib.Path(tmp); reg='mirrors:\n  docker.io:\n    endpoint:\n      - "http://localhost:5080"'  # no trailing newline
   for d in ['etc/rancher/k3s','opt/k3s']: (p/d).mkdir(parents=True); (p/d/'registries.yaml').write_text(reg)
   (p/'bin').mkdir(); (p/'bin/k3s').write_text('#!/bin/sh\necho "$@" >> "$KLOG"\n'); (p/'bin/k3s').chmod(0o755)
   (p/'images.tsv').write_text('rancher/rancher:v2.15.3\timages/a.tar\nrancher/cluster-api-controller:v1.13.3\timages/b.tar\n')
   env=dict(MIRROR_ROOT=tmp,BUNDLE=tmp,KLOG=str(p/'klog'),PATH=str(p/'bin')+':'+os.environ['PATH'])
   code='cubectl() { [[ "$1 $2 $3 $4 $5" == "node exec -r control -p" ]] || return 9; sh -c "$6"; }; NODES=(1.1.1.1); prime_mirror; prime_mirror'
   r=self.run_bash(code,**env)
   self.assertEqual(r.returncode,0,r.stderr); self.assertIn('reads mirrors only at start',r.stderr)
   klog=(p/'klog').read_text()
   self.assertIn('ctr -n k8s.io images tag --force localhost:5080/rancher/cluster-api-controller:v1.13.3 registry.rancher.com/rancher/cluster-api-controller:v1.13.3',klog)
   self.assertNotIn('rancher/rancher:',klog)
   y=(p/'etc/rancher/k3s/registries.yaml').read_text()
   self.assertEqual(y.count('registry.rancher.com'),1,y); self.assertIn('"http://localhost:5080"\n  registry.rancher.com:\n',y)
   self.assertEqual((p/'opt/k3s/registries.yaml').read_text(),y)
   self.assertIn('[host."http://localhost:5080/v2"]',(p/'var/lib/rancher/k3s/agent/etc/containerd/certs.d/registry.rancher.com/hosts.toml').read_text())
   r=self.run_bash(code.replace('NODES=(1.1.1.1)','NODES=(1.1.1.1 2.2.2.2)'),**env)
   self.assertNotEqual(r.returncode,0); self.assertIn('1/2 controllers',r.stderr)
 def test_post_check_warns_on_image_pull(self):
  pods='{"items":[{"metadata":{"namespace":"cattle-capi-system","name":"capi-x"},"status":{"containerStatuses":[{"image":"registry.rancher.com/rancher/cluster-api-controller:v1.13.3","state":{"waiting":{"reason":"ImagePullBackOff"}}}]}},{"metadata":{"namespace":"a","name":"ok"},"status":{"containerStatuses":[{"image":"x","state":{"running":{}}}]}}]}'
  code='k() { case "$*" in *"get pods -A -o json"*) echo "$PODS";; *rollout*) return 1;; *) return 0;; esac; }; TARGET=2.15.3; post_check'
  r=self.run_bash(code,PODS=pods,POST_WAIT='0')
  self.assertEqual(r.returncode,0,r.stderr)
  self.assertIn('CAPI provider not Available',r.stderr); self.assertIn('cattle-capi-system/capi-x registry.rancher.com/',r.stderr); self.assertNotIn('a/ok',r.stderr)
 def test_rollback_requires_matching_restore(self):
  with tempfile.TemporaryDirectory() as tmp:
   p=pathlib.Path(tmp)
   (p/'version').write_text('2.11.16')
   (p/'cluster-uid').write_text('uid')
   (p/'backup.json').write_text('{"status":{"filename":"backup.tar.gz"}}')
   (p/'history.json').write_text('[{"revision":3,"app_version":"v2.11.16"}]')
   code=r'''need() { :; }
controllers() { NODES=(10.32.10.141); }
current_release() { CURRENT=2.11.19; }
k() { case "$*" in *namespace*) echo uid;; *restores*) echo "$RESTORE_JSON";; *server-version*) echo v2.11.16;; esac; }
h() { case "$1" in history) cat "$RECOVERY_DIR/history.json";; rollback) echo ROLLED_BACK;; esac; }
strategy() { :; }; wait_rollout() { :; }
TARGET=2.11.16; RESTORE_NAME=restore; ACTION=rollback; TIMEOUT=15m
ROLLBACK_IMAGES_READY=yes; COMPATIBILITY_REVIEWED=yes; APPLY=yes
rollback
'''
   import json
   restore={'metadata':{'generation':1},'spec':{'backupFilename':'backup.tar.gz'},'status':{'restoreCompletionTs':'2026-11-17T00:00:00Z','observedGeneration':1,'conditions':[{'type':'Ready','status':'True'}]}}
   r=self.run_bash(code,RECOVERY_DIR=tmp,RESTORE_JSON=json.dumps(restore))
   self.assertEqual(r.returncode,0,r.stderr); self.assertIn('ROLLED_BACK',r.stdout)
   restore['spec']['backupFilename']='wrong.tar.gz'
   r=self.run_bash(code,RECOVERY_DIR=tmp,RESTORE_JSON=json.dumps(restore))
   self.assertNotEqual(r.returncode,0); self.assertNotIn('ROLLED_BACK',r.stdout)
 def test_numbered_version_selection(self):
  code="available_versions() { printf '2.15.3\\n2.11.16\\n2.11.19\\n2.15.4\\n2.11.15\\n2.11.19\\n'; }; TARGET=2.11.16; choose_version <<< 2; echo TARGET=$TARGET"
  r=self.run_bash(code)
  self.assertEqual(r.returncode,0,r.stderr)
  self.assertIn('v2.11.16 (default)',r.stdout)
  self.assertIn('TARGET=2.11.19',r.stdout)
  self.assertNotIn('v2.15.4',r.stdout)
 def test_default_version_selection(self):
  r=self.run_bash("available_versions() { printf '2.11.16\\n2.15.3\\n'; }; TARGET=2.11.16; choose_version <<< ''; echo TARGET=$TARGET")
  self.assertEqual(r.returncode,0,r.stderr); self.assertIn('TARGET=2.11.16',r.stdout)
 def test_repository_index_versions(self):
  with tempfile.TemporaryDirectory() as tmp:
   p=pathlib.Path(tmp)/'index.yaml'
   p.write_text('entries:\n  rancher:\n  - apiVersion: v2\n    appVersion: v2.11.16\n    version: 2.11.16\n  - apiVersion: v2\n    version: 2.15.3\n')
   r=self.run_bash('fetch() { cp "$INDEX" "$2"; }; ACTION=download; CHART_REPO=https://example.invalid; available_versions',INDEX=str(p))
   self.assertEqual(r.returncode,0,r.stderr); self.assertEqual(r.stdout.splitlines(),['2.11.16','2.15.3'])
if __name__=='__main__': unittest.main()
