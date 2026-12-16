#!/usr/bin/env python3
"""No network/cluster access. Tests source the script and stub command boundaries."""
import hashlib, os, pty, pathlib, subprocess, tempfile, unittest
SCRIPT=pathlib.Path(__file__).resolve().parents[1]/'rancher-upgrade.sh'
class MaintenanceTests(unittest.TestCase):
 def run_bash(self, code, **env):
  return subprocess.run(['bash','-c','source "$SCRIPT"\n'+code],text=True,capture_output=True,env={**os.environ,'SCRIPT':str(SCRIPT),'LOG_DIR':tempfile.mkdtemp(),'K8S_LATEST':'no','SKIP_ETCD_SNAPSHOT':'yes','DOWNSTREAM_ETCD_SNAPSHOT':'no',**env})   # K8S_LATEST=no: these tests stub python3; the filter has its own test. Run logs out of /var/log/kubernetes
 def test_version_bounds(self):
  for v in ['v2.11.16','2.11.19','2.12.0','2.13.11','2.14.7','v2.15.3','2.15.4','2.16.0','2.20.1']:   # no upper cap
   self.assertEqual(self.run_bash('validate_version "$V"',V=v).returncode,0,v)
  for v in ['2.11.15','2.12.0-rc1','2.012.1','garbage','999999999999.1.1']:
   self.assertNotEqual(self.run_bash('validate_version "$V"',V=v).returncode,0,v)
 def test_newer_than_tested_only_warns(self):
  r=self.run_bash('validate_version 2.16.1'); self.assertEqual(r.returncode,0); self.assertIn('NOTE: v2.16.1 is newer',r.stderr)
  self.assertNotIn('NOTE',self.run_bash('validate_version 2.15.3').stderr)
 def test_latest_version(self):
  r=self.run_bash('available_versions() { printf "2.11.19\\n2.16.2\\n2.16.10\\n2.12.15\\n2.10.9\\n2.17.0-rc1\\n"; }; latest_version')
  self.assertEqual(r.stdout.strip(),'2.16.10')                        # numeric compare, no pre-release, no <2.11.16
  r=self.run_bash('available_versions() { :; }; latest_version'); self.assertEqual(r.stdout.strip(),'')
  r=self.run_bash('latest_version() { echo 2.16.10; }; validate_version() { echo "V=$1"; }; start_log() { :; }; download() { echo "T=$TARGET"; }; main download latest')
  self.assertIn('T=2.16.10',r.stdout)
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
 def test_menu_marks_online_unavailable(self):
  m,sl=pty.openpty(); os.write(m,b'1\n')   # menu needs a TTY on stdin
  r=subprocess.run(['bash',str(SCRIPT)],stdin=sl,text=True,capture_output=True,env={**os.environ,'LOG_DIR':tempfile.mkdtemp(),'CHART_REPO':'http://127.0.0.1:9'})
  self.assertIn('1. Online upgrade (not available)',r.stdout); self.assertNotEqual(r.returncode,0)
  self.assertIn('Online upgrade not available',r.stderr)
  self.assertEqual(self.run_bash('curl() { return 0; }; CHART_REPO=x; online_available').returncode,0)
 def clean_fixture(self,tmp):
  r=pathlib.Path(tmp)/'docker/registry/v2/repositories'
  for repo,tags in {'rancher/k3s-upgrade':['v1.31.7-k3s1','v1.32.13-k3s1','v1.33.13-k3s2'],'rancher/hardened-kubernetes':['v1.32.5-rke2r1-build2025'],'rancher/kubectl':['v1.32.2'],'rancher/rancher':['v2.12.15']}.items():
   for t in tags: (r/repo/'_manifests/tags'/t/'current').mkdir(parents=True)
  return r
 STUBS='k() { case "$*" in "get pods -A"*) echo localhost:5080/rancher/k3s-upgrade:v1.32.13-k3s1;; *) return 1;; esac; }; docker() { echo "docker $*" >> "$DLOG"; case "$1" in ps) echo registry;; inspect) echo registry:2;; esac; }; '
 def test_clean_registry(self):
  with tempfile.TemporaryDirectory() as tmp:
   r=self.clean_fixture(tmp); log=pathlib.Path(tmp)/'dlog'
   env=dict(REGISTRY_DIR=tmp,K8S_KEEP_MIN='1.33',DLOG=str(log))
   out=self.run_bash(self.STUBS+'clean_registry',**env)                  # dry run: nothing removed, nothing stopped
   self.assertEqual(out.returncode,0,out.stderr); self.assertIn('Dry run',out.stdout); self.assertIn('2 tag(s) to remove',out.stdout)
   self.assertIn('in use, kept: rancher/k3s-upgrade',out.stdout); self.assertFalse(log.exists())
   self.assertTrue((r/'rancher/k3s-upgrade/_manifests/tags/v1.31.7-k3s1').exists())
   out=self.run_bash(self.STUBS+'clean_registry',APPLY='yes',**env)
   self.assertEqual(out.returncode,0,out.stderr)
   gone=['rancher/k3s-upgrade/_manifests/tags/v1.31.7-k3s1','rancher/hardened-kubernetes/_manifests/tags/v1.32.5-rke2r1-build2025']
   kept=['rancher/k3s-upgrade/_manifests/tags/v1.32.13-k3s1','rancher/k3s-upgrade/_manifests/tags/v1.33.13-k3s2','rancher/kubectl/_manifests/tags/v1.32.2','rancher/rancher/_manifests/tags/v2.12.15']
   for g in gone: self.assertFalse((r/g).exists(),g)
   for g in kept: self.assertTrue((r/g).exists(),g)
   calls=log.read_text().splitlines()
   self.assertEqual([c.split()[1] for c in calls if c.startswith('docker ')][-3:],['stop','run','start'])
   self.assertIn('garbage-collect --delete-untagged',' '.join(calls))
  self.assertNotEqual(self.run_bash('K8S_KEEP_MIN=abc; REGISTRY_DIR=/nonexistent; clean_registry').returncode,0)
 def test_k8s_latest_only(self):
  imgs=['rancher/rancher:v2.13.11','rancher/kubectl:v1.32.2','rancher/hardened-kubernetes:v1.32.13-rke2r1-build2','rancher/hardened-kubernetes:v1.32.11-rke2r3-build1',
   'rancher/hardened-kubernetes:v1.33.13-rke2r1-build1','rancher/hardened-kubernetes:v1.33.13-rke2r2-build2','rancher/hardened-kubernetes:v1.33.12-rke2r2-build0',
   'rancher/rke2-runtime:v1.33.13-rke2r1','rancher/rke2-runtime:v1.33.12-rke2r2','rancher/k3s-upgrade:v1.33.13-k3s2','rancher/k3s-upgrade:v1.33.7-k3s3','rancher/k3s-upgrade:v1.34.1-k3s1']
  with tempfile.TemporaryDirectory() as tmp:
   f=pathlib.Path(tmp)/'sel'; f.write_text('\n'.join(imgs)+'\n')
   out=self.run_bash('latest_k8s_only "$F"',F=str(f)).stdout.split()
  self.assertEqual(out,['rancher/rancher:v2.13.11','rancher/kubectl:v1.32.2','rancher/hardened-kubernetes:v1.32.13-rke2r1-build2',
   'rancher/hardened-kubernetes:v1.33.13-rke2r2-build2','rancher/rke2-runtime:v1.33.13-rke2r1','rancher/k3s-upgrade:v1.33.13-k3s2','rancher/k3s-upgrade:v1.34.1-k3s1'])
 def test_drop_canal_calico(self):
  out=self.run_bash("printf '%s\\n' rancher/rancher:v2.13.11 rancher/calico-cni:v3.29.3-rancher1 rancher/hardened-calico:v3.29.3-build1 rancher/mirrored-calico-ctl:v3.29.3 rancher/hardened-flannel:v0.26 rancher/mirrored-flannel-flannel:v0.26 rancher/flannel-cni:v1 rancher/mirrored-cilium-cilium:v1.17 rancher/hardened-cilium-cni:v1 | drop_canal_calico").stdout.split()
  self.assertEqual(out,['rancher/rancher:v2.13.11','rancher/mirrored-cilium-cilium:v1.17','rancher/hardened-cilium-cni:v1'])
  self.assertEqual(self.run_bash("printf 'rancher/calico-cni:v1\\n' | drop_canal_calico").returncode,0)   # all-calico input must not fail under set -e
 def test_slim_is_default_and_full_flag(self):
  probe='download() { echo "MODE=$MODE LATEST=${K8S_LATEST:-} CAL=${SKIP_CALICO:-}"; }; main download %s v2.13.0'
  self.assertIn('MODE=slim LATEST=yes CAL=yes',self.run_bash(probe%'',K8S_LATEST='',SKIP_CALICO='').stdout)
  self.assertIn('MODE=full LATEST= CAL=',self.run_bash(probe%'--full',K8S_LATEST='',SKIP_CALICO='').stdout)
  self.assertIn('MODE=slim LATEST=yes CAL=no',self.run_bash(probe%'',K8S_LATEST='',SKIP_CALICO='no').stdout)   # env still overrides its half
  self.assertIn('MODE=full',self.run_bash('download() { echo "MODE=$MODE"; }; main --full download v2.13.0').stdout)   # flag position is free
 def test_bundle_mode_mismatch_refused(self):
  with tempfile.TemporaryDirectory() as tmp:
   p=pathlib.Path(tmp); self.bundle(p)
   code='need() { :; }; fetch() { :; }; ACTION=${ACTION:-download}; TARGET=2.11.16; SCOPE=openstack; download'
   self.assertEqual(self.run_bash(code,BUNDLE=tmp,MODE='full').returncode,0)      # no mode.txt = legacy = full
   (p/'mode.txt').write_text('slim\n')
   r=self.run_bash(code,BUNDLE=tmp,MODE='full'); self.assertNotEqual(r.returncode,0); self.assertIn('is a slim package',r.stderr)
   self.assertEqual(self.run_bash(code,BUNDLE=tmp,MODE='slim').returncode,0)
   self.assertEqual(self.run_bash('ACTION=online; '+code,BUNDLE=tmp,MODE='full').returncode,0)   # online/offline use the bundle as recorded
 def test_wait_jobs_does_not_wait_for_log_tee(self):
  r=subprocess.run(['bash','-c','source "$SCRIPT"; exec > >(tee -a /dev/null); sleep 0.3 & sleep 0.3 & wait_jobs; echo REACHED >&2'],text=True,capture_output=True,timeout=20,env={**os.environ,'SCRIPT':str(SCRIPT)})
  self.assertIn('REACHED',r.stderr)   # with a bare `wait` this hangs on bash 5.1
 def test_etcd_snapshot_before_upgrade(self):
  ok='k3s() { case "$1 $2" in "etcd-snapshot save") echo "$4" > "$NF"; echo "Snapshot $4-cube saved." ;; "etcd-snapshot ls") echo "${SNAPLS:-$(cat "$NF")-cube-1796 file:///x 1 2026}" ;; esac; }; CURRENT=2.12.15; TARGET=2.13.12; '
  r=self.run_bash(ok+'etcd_snapshot; echo "S=$ETCD_SNAPSHOT"',SNAPLS='x',SKIP_ETCD_SNAPSHOT='no',NF=tempfile.mktemp())            # listed name must start with --name
  self.assertNotEqual(r.returncode,0); self.assertIn('not listed after save',r.stderr)
  r=self.run_bash(ok+'etcd_snapshot; echo "S=$ETCD_SNAPSHOT"',SKIP_ETCD_SNAPSHOT='no',NF=tempfile.mktemp())
  self.assertEqual(r.returncode,0,r.stderr); self.assertIn('S=pre-rancher-2.12.15-to-2.13.12-',r.stdout)
  r=self.run_bash('k3s() { return 1; }; CURRENT=2.12.15; TARGET=2.13.12; etcd_snapshot',SKIP_ETCD_SNAPSHOT='no')   # save fails: stop
  self.assertNotEqual(r.returncode,0); self.assertIn('upgrade not started',r.stderr)
  r=self.run_bash('k3s() { echo SHOULD-NOT-RUN; }; SKIP_ETCD_SNAPSHOT=yes; etcd_snapshot')
  self.assertEqual(r.returncode,0); self.assertNotIn('SHOULD-NOT-RUN',r.stdout); self.assertIn('no etcd snapshot taken',r.stderr)
  src=open(SCRIPT).read(); up=src[src.index('\nupgrade() {'):]
  self.assertLess(up.index('etcd_snapshot;'),up.index('h upgrade rancher'))                           # snapshot precedes the Helm change
  self.assertLess(up.index('confirm_apply'),up.index('etcd_snapshot;'))                               # but only after the operator confirmed
 DS_STUB=r"""k() { echo "k $*" >> "$KLOG"
 case "$*" in
  "get clusters.provisioning.cattle.io -n fleet-default -o json") echo '{"items":[{"metadata":{"name":"a"},"status":{"clusterName":"c-a"},"spec":{"rkeConfig":{}}},{"metadata":{"name":"b"},"status":{"clusterName":"c-b"},"spec":{"rkeConfig":{}}},{"metadata":{"name":"ext"},"status":{},"spec":{}}]}' ;;
  "get clusters.management.cattle.io/c-a -o json") echo '{"status":{"conditions":[{"type":"Ready","status":"True"},{"type":"Connected","status":"True"}]}}' ;;
  "get clusters.management.cattle.io/c-b -o json") echo "{\"status\":{\"conditions\":[{\"type\":\"Ready\",\"status\":\"${BREADY:-True}\"},{\"type\":\"Connected\",\"status\":\"True\"}]}}" ;;
  "get clusters.provisioning.cattle.io -n fleet-default "?" -o json") echo '{"spec":{"rkeConfig":{"etcdSnapshotCreate":{"generation":4}}}}' ;;
  patch*) [[ ${REFUSE:-} == 1 ]] && return 1; : ;;
  "get machines.cluster.x-k8s.io"*) python3 -c "import json,os; print(json.dumps({'items':[{}]*int(os.environ.get('NETCD','1'))}))" ;;
  "get etcdsnapshots.rke.cattle.io"*) [[ ${NOSNAP:-} == 1 ]] && return 0; cl=${*: -3:1}; cl=${cl##*=}
     python3 -c "
import json,os,sys
cl=sys.argv[1]; loc=os.environ.get('LOC','file:///var/lib/rancher/rke2/server/db/snapshots/snap-'+cl+'-%d')
n=int(os.environ.get('NSNAP','1'))
print(json.dumps({'items':[{'metadata':{'name':'snap-%s-%d'%(cl,i),'creationTimestamp':'2999-01-01T00:00:00Z','labels':{'rke.cattle.io/node-name':'node-%s-%d'%(cl,i)}},'snapshotFile':{'location':(loc%i if '%d' in loc else loc)}} for i in range(n)]}))" "$cl" ;;
 esac; }
copy_snapshot() { echo "COPY $*" >> "$KLOG"; [[ ${COPYFAIL:-} == 1 ]] && return 1; return 0; }
"""
 def ds(self,env,code='downstream_etcd_snapshot; echo "R=$DOWNSTREAM_SNAPSHOT_REPORT"'):
  with tempfile.TemporaryDirectory() as tmp:
   log=pathlib.Path(tmp)/'klog'
   r=self.run_bash(self.DS_STUB+code,**{**dict(KLOG=str(log),SNAPSHOT_POLL='0',SNAPSHOT_WAIT='1',ETCD_BACKUP_DIR=tmp+'/bk',DOWNSTREAM_ETCD_SNAPSHOT='yes'),**env})
   return r,(log.read_text() if log.exists() else '')
 def test_downstream_snapshot_copies_to_backup_dir(self):
  r,calls=self.ds({})
  self.assertEqual(r.returncode,0,r.stderr); self.assertNotIn('NOTICE',r.stderr)
  self.assertEqual(calls.count('patch'),2); self.assertIn('"generation":5',calls)                 # generation+1 for a and b only, not the non-RKE "ext"
  import re; copies=re.findall(r'COPY a (\S+) (\S+) (\S+)',calls)
  self.assertEqual(copies[0][0],'node-a-0'); self.assertEqual(copies[0][1],'/var/lib/rancher/rke2/server/db/snapshots/snap-a-0')
  self.assertRegex(copies[0][2],r'/bk/a/\d{8}-\d{6}$')                                            # <ETCD_BACKUP_DIR>/<cluster>/<stamp>
  self.assertIn('COPY b ',calls); self.assertIn('a: snap-a-0 (node-a-0)',r.stdout)
  r,calls=self.ds({'LOC':'s3://bucket/x'}); self.assertNotIn('COPY',calls)                          # S3 is already off the node
  r,calls=self.ds({'NSNAP':'2','NETCD':'2'}); self.assertEqual(calls.count('COPY a '),2); self.assertNotIn('only',r.stderr)   # one per etcd node
  src=open(SCRIPT).read(); self.assertIn('ETCD_BACKUP_DIR:-/mnt/cephfs/k8s',src)                    # default location
 def test_downstream_snapshot_never_stops_the_upgrade(self):
  r,calls=self.ds({'BREADY':'False'})                                                              # unhealthy: skipped, rest still done
  self.assertEqual(r.returncode,0,r.stderr); self.assertEqual(calls.count('patch'),1); self.assertNotIn('COPY b',calls)
  self.assertIn('b: not Ready/Connected',r.stderr); self.assertIn('SAVE THE LOGS',r.stderr); self.assertIn('NOTICE',r.stderr)
  r,calls=self.ds({'NOSNAP':'1'})                                                                  # no snapshot appears
  self.assertEqual(r.returncode,0); self.assertIn('no new etcd snapshot within 1s',r.stderr); self.assertIn('SAVE THE LOGS',r.stderr)
  r,calls=self.ds({'REFUSE':'1'})                                                                  # Rancher refuses the patch
  self.assertEqual(r.returncode,0); self.assertIn('refused the snapshot request',r.stderr); self.assertNotIn('COPY',calls)
  r,calls=self.ds({'COPYFAIL':'1'})                                                                # snapshot exists, copy failed
  self.assertEqual(r.returncode,0); self.assertIn('but the copy to',r.stderr); self.assertIn('SAVE THE LOGS',r.stderr)
  r,calls=self.ds({'NSNAP':'1','NETCD':'2'})                                                       # 1 of 2 etcd nodes
  self.assertEqual(r.returncode,0); self.assertIn('only 1 of 2 etcd node',r.stderr)
  r,calls=self.ds({'DOWNSTREAM_ETCD_SNAPSHOT':'no'}); self.assertEqual(r.returncode,0); self.assertEqual(calls,'')
  r,calls=self.ds({'DOWNSTREAM_ETCD_SNAPSHOT':'maybe'}); self.assertNotEqual(r.returncode,0)       # bad value is a usage error
  src=open(SCRIPT).read(); up=src[src.index('\nupgrade() {'):]
  self.assertLess(up.index('etcd_snapshot;'),up.index('downstream_etcd_snapshot;'))                # local first
  self.assertLess(up.index('downstream_etcd_snapshot;'),up.index('h upgrade rancher'))             # both before the Helm change
  self.assertIn('snapshot_reminder',up[up.index('Rancher v$TARGET ready')-200:up.index('Rancher v$TARGET ready')])   # repeated at the end
 def test_copy_snapshot_streams_and_verifies(self):
  with tempfile.TemporaryDirectory() as tmp:
   ro=pathlib.Path(tmp)/'ro.sh'
   ro.write_text("#!/bin/bash\n# fake rancher-operation.sh --connect CLUSTER MACHINE -- sudo (stat -c %s|cat) FILE\n[[ $1 == --connect && -n $NODE_CMD && -n $CONNECT_QUIET ]] || exit 9\nshift 3; [[ $1 == -- ]] && shift; shift\ncase $1 in stat) echo ${FAKE_SIZE:-9};; cat) printf 'snapshot!';; esac\n")
   dest=pathlib.Path(tmp)/'out/c/t'
   run=lambda **e: self.run_bash('copy_snapshot c-1 m-1 /var/lib/rancher/rke2/server/db/snapshots/s1 "$D"',RANCHER_OPERATION=str(ro),D=str(dest),**e)
   self.assertEqual(run().returncode,0)
   self.assertEqual((dest/'s1').read_text(),'snapshot!'); self.assertFalse((dest/'s1.part').exists())
   (dest/'s1').unlink()
   self.assertNotEqual(run(FAKE_SIZE='99').returncode,0)                                           # size on the node differs: not kept
   self.assertFalse((dest/'s1').exists()); self.assertFalse((dest/'s1.part').exists())
   self.assertNotEqual(self.run_bash('copy_snapshot c m "/x; rm -rf /" "$D"',RANCHER_OPERATION=str(ro),D=str(dest)).returncode,0)   # no shell metacharacters from CR fields
   self.assertNotEqual(self.run_bash('copy_snapshot "C X" m /x/y "$D"',RANCHER_OPERATION=str(ro),D=str(dest)).returncode,0)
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
 def test_offline_menu_shows_installed_and_hides_it(self):
  av='available_versions() { printf "2.11.19\\n2.12.16\\n2.13.12\\n2.14.8\\n2.15.4\\n"; }; '
  r=self.run_bash(av+'ACTION=offline; current_release() { CURRENT=2.11.19; }; TARGET=2.11.16; choose_version <<< 1; echo "T=$TARGET"')
  self.assertEqual(r.returncode,0,r.stderr)
  self.assertIn('Installed Rancher: v2.11.19',r.stdout); self.assertIn('Only the next step is listed: a newer v2.11.x or v2.12.x',r.stdout)
  self.assertNotIn('v2.11.19\n',r.stdout.split('Available')[1])                      # installed version not offered
  self.assertIn('v2.12.16',r.stdout)
  for v in ('v2.13.12','v2.14.8','v2.15.4'): self.assertNotIn(v,r.stdout)             # one step at a time: next minor only
  self.assertIn('T=2.12.16',r.stdout)
  r=self.run_bash(av+'ACTION=offline; current_release() { CURRENT=2.13.12; }; TARGET=2.11.16; choose_version <<< 1')
  self.assertNotIn('v2.12.16',r.stdout); self.assertNotIn('v2.13.12\n',r.stdout.split('Available')[1]); self.assertIn('v2.14.8',r.stdout); self.assertNotIn('v2.15.4',r.stdout)   # older hidden, next minor only
  r=self.run_bash(av.replace('2.15.4','2.13.15')+'ACTION=offline; current_release() { CURRENT=2.13.12; }; TARGET=2.11.16; choose_version <<< 1')
  self.assertIn('v2.13.15',r.stdout); self.assertIn('v2.14.8',r.stdout)               # newer patch of this minor is also one step
  r=self.run_bash(av+'ACTION=offline; current_release() { return 1; }; TARGET=2.11.16; choose_version <<< 1')     # cannot read installed: unfiltered
  self.assertNotIn('Installed Rancher',r.stdout); self.assertIn('v2.11.19',r.stdout)
 def test_online_menu_latest_patch_and_reachable_minors(self):
  av='available_versions() { printf "2.11.16\\n2.11.19\\n2.12.1\\n2.12.16\\n2.13.12\\n2.13.2\\n2.14.8\\n2.15.4\\n"; }; '
  r=self.run_bash(av+'ACTION=online; current_release() { CURRENT=2.11.6; }; TARGET=2.11.16; choose_version <<< ""; echo "T=$TARGET"')
  self.assertEqual(r.returncode,0,r.stderr)
  self.assertIn('v2.11.19',r.stdout); self.assertIn('v2.12.16',r.stdout)               # latest 2.11 + next minor
  for gone in ('v2.11.16','v2.12.1 ','v2.13','v2.15.4'): self.assertNotIn(gone,r.stdout,gone)
  self.assertIn('T=2.11.19',r.stdout)                                                   # first entry is the default
  r=self.run_bash(av+'ACTION=online; current_release() { CURRENT=2.11.19; }; TARGET=2.11.16; choose_version <<< ""; echo "T=$TARGET"')
  self.assertIn('T=2.12.16',r.stdout); self.assertNotIn('v2.11',r.stdout.split('Available')[1])   # already latest 2.11: only next minor
  r=self.run_bash(av+'ACTION=online; current_release() { return 1; }; TARGET=2.11.16; choose_version <<< 1')   # cannot read installed: latest per minor
  self.assertIn('v2.15.4',r.stdout); self.assertNotIn('v2.13.2',r.stdout)
  r=self.run_bash(av+'ACTION=online; current_release() { CURRENT=2.15.4; }; TARGET=2.11.16; choose_version <<< ""')
  self.assertNotEqual(r.returncode,0); self.assertIn('No available versions',r.stderr)
 def test_numbered_version_selection(self):
  code="available_versions() { printf '2.15.3\\n2.11.16\\n2.11.19\\n2.15.4\\n2.11.15\\n2.11.19\\n'; }; TARGET=2.11.16; choose_version <<< 2; echo TARGET=$TARGET"
  r=self.run_bash(code)
  self.assertEqual(r.returncode,0,r.stderr)
  self.assertIn('v2.11.16 (default)',r.stdout)
  self.assertIn('TARGET=2.11.19',r.stdout)
  self.assertIn('v2.15.4',r.stdout)          # no upper cap
  self.assertNotIn('v2.11.15',r.stdout)      # below the 2.11.16 floor, still hidden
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
