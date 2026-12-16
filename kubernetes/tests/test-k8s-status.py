#!/usr/bin/env python3
"""No VM needed: stub system commands as bash functions and use ROOT= for files."""
import os, pathlib, subprocess, tempfile, unittest
SCRIPT = pathlib.Path(__file__).resolve().parents[1] / 'k8s-status.sh'
STUB = r'''
systemctl() { case "$*" in *"is-active --quiet rancher-system-agent"*) return 0;; *) return 1;; esac; }
journalctl() { printf 'time="2026-11-18T06:35:34Z" level=error msg="failed to pull system-agent-installer-rke2:v1.36.6-rke2r1"\nI1118 06:35:34.8 1555 reflector.go] watch ended with error INTERNAL_ERROR\ntime="x" level=error msg="error syncing: secret received was too old, requeuing"\n'; }
cloud-init() { echo 'status: done'; }
curl() { case "$*" in */ping*) echo pong;; *) return 7;; esac; }
timedatectl() { echo yes; }
getent() { return 0; }
df() { printf 'h\n/dev/vda1 1 1 1 42%% /\n'; }
crictl() { return 1; }
'''
class NodeCheckTests(unittest.TestCase):
    def test_kubectl_tls_verification_bypass_is_opt_in(self):
        for setting, expected in [('no', False), ('yes', True)]:
            with tempfile.TemporaryDirectory() as d:
                p = pathlib.Path(d)
                kubectl = p/'var/lib/rancher/rke2/bin/kubectl'
                kubectl.parent.mkdir(parents=True)
                kubectl.write_text('#!/bin/sh\nprintf "%s\\n" "$*" >> "$KUBECTL_LOG"\n')
                kubectl.chmod(0o755)
                log = p/'kubectl.log'
                env = {
                    **os.environ,
                    'ROOT': d,
                    'KUBECTL_INSECURE_SKIP_TLS_VERIFY': setting,
                    'KUBECTL_LOG': str(log),
                }
                r = subprocess.run(
                    ['bash', '-c', f'source "{SCRIPT}"\nkc get nodes'],
                    text=True, capture_output=True, env=env)
                self.assertEqual(r.returncode, 0, r.stderr)
                args = log.read_text()
                self.assertEqual('--insecure-skip-tls-verify=true' in args, expected)

    def test_reports_and_dedups(self):
        with tempfile.TemporaryDirectory() as d:
            p = pathlib.Path(d)
            (p/'var/lib/rancher/agent').mkdir(parents=True)
            (p/'var/lib/rancher/agent/rancher2_connection_info.json').write_text('{"kubeConfig":"clusters:\\n- cluster:\\n    server: https://10.32.1.210:10443\\n"}')
            (p/'etc/rancher/agent').mkdir(parents=True)
            (p/'etc/rancher/agent/registries.yaml').write_text('mirrors:\n  docker.io:\n    endpoint:\n      - "http://10.32.1.210:5080"\n')
            (p/'var/lib/rancher/rke2/agent/containerd').mkdir(parents=True)
            (p/'var/lib/rancher/rke2/agent/containerd/containerd.log').write_text(
                'time="t1" level=error msg="PullImage \\"registry.k8s.io/a:v1\\" failed" error="rpc error: failed to do request: dial tcp: lookup registry.k8s.io on 127.0.0.53:53: server misbehaving"\n'*2)
            code = STUB + 'WATCH=yes; pass; pass; echo ERRORS=$ERRORS'
            r = subprocess.run(['bash', '-c', f'source "{SCRIPT}"\n' + code], text=True, capture_output=True, env={**os.environ, 'ROOT': d})
            o = r.stdout
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn('[OK   ] cloud-init done', o)
            self.assertIn('agent registered; Rancher https://10.32.1.210:10443 reachable', o)
            self.assertEqual(o.count('failed to pull system-agent-installer-rke2:v1.36.6'), 1, o)   # deduped across passes
            self.assertNotIn('watch ended', o)
            self.assertIn('[ERROR] registry http://10.32.1.210:5080 in /etc/rancher/agent/registries.yaml unreachable', o)
            self.assertIn('rke2 not installed yet', o)
            self.assertEqual(o.count('[ERROR] image pull failed: registry.k8s.io/a:v1 -- server misbehaving'), 1, o)
            self.assertNotIn('too old', o)
            self.assertIn('ERRORS=3', o)   # second pass still counts errors even though lines are not reprinted
    def test_missing_images(self):
        with tempfile.TemporaryDirectory() as d:
            p = pathlib.Path(d); (p/'var/lib/rancher/rke2/agent/containerd').mkdir(parents=True)
            (p/'var/lib/rancher/rke2/agent/containerd/containerd.log').write_text(
                'msg="PullImage \\"registry.k8s.io/a:v1\\" failed" error="x"\n'
                'msg="PullImage \\"rancher/b:v2\\" failed" error="x"\n'
                'msg="PullImage \\"registry.k8s.io/a:v1\\" failed" error="x"\n'
                'msg="PullImage \\"docker.io/c/pulled:v3\\" failed" error="x"\n')
            code = 'crictl() { [[ $* == *pulled* ]]; }; collect_missing "$ROOT/m.txt"'
            r = subprocess.run(['bash', '-c', f'source "{SCRIPT}"\n' + code], text=True, capture_output=True, env={**os.environ, 'ROOT': d})
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual((p/'m.txt').read_text().split(), ['docker.io/rancher/b:v2', 'registry.k8s.io/a:v1'])
            self.assertIn('2 missing image(s)', r.stdout)
    def test_stale_pull_error_hidden_and_retry(self):
        with tempfile.TemporaryDirectory() as d:
            p = pathlib.Path(d); (p/'var/lib/rancher/rke2/agent/containerd').mkdir(parents=True)
            (p/'var/lib/rancher/rke2/agent/containerd/containerd.log').write_text(
                'msg="PullImage \\"registry.k8s.io/now-present:v1\\" failed" error="x: not found"\n'
                'msg="PullImage \\"registry.k8s.io/still-missing:v1\\" failed" error="x: not found"\n')
            (p/'etc/rancher/rke2').mkdir(parents=True); (p/'etc/rancher/rke2/rke2.yaml').write_text('x')
            code = '''crictl() { [[ $* == *now-present* ]]; }
kc() { case "$*" in *"get pods"*) printf 'kube-system csi-a 0/1 ImagePullBackOff 0 1m\\nkube-system ok-b 1/1 Running 0 1m\\n';; *delete*) echo "$*" >> "$ROOT/del";; esac; }
check_images; retry_pulls'''
            r = subprocess.run(['bash', '-c', f'source "{SCRIPT}"\n' + code], text=True, capture_output=True, env={**os.environ, 'ROOT': d})
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertNotIn('now-present', r.stdout); self.assertIn('still-missing:v1 -- not found', r.stdout)
            self.assertEqual((p/'del').read_text().strip(), '-n kube-system delete pod csi-a --wait=false')
            self.assertIn('1 pod(s) restarted', r.stdout)
    def test_used_images(self):
        with tempfile.TemporaryDirectory() as d:
            p = pathlib.Path(d); (p/'etc/rancher/rke2').mkdir(parents=True); (p/'etc/rancher/rke2/rke2.yaml').write_text('x')
            code = '''crictl() { printf 'IMAGE TAG ID SIZE\\ndocker.io/rancher/rke2-runtime v1.36.6-rke2r1 a 1\\nregistry.k8s.io/x <none> b 1\\n'; }
kc() { printf 'rancher/mirrored-cilium-cilium:v1.20.4\\nbusybox:1\\nquay.io/y@sha256:abc\\ndocker.io/rancher/rke2-runtime:v1.36.6-rke2r1\\n'; }
collect_used "$ROOT/u.txt"'''
            r = subprocess.run(['bash', '-c', f'source "{SCRIPT}"\n' + code], text=True, capture_output=True, env={**os.environ, 'ROOT': d})
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual((p/'u.txt').read_text().split(), ['docker.io/library/busybox:1',
                'docker.io/rancher/mirrored-cilium-cilium:v1.20.4', 'docker.io/rancher/rke2-runtime:v1.36.6-rke2r1'])
            self.assertIn('3 image(s) in use', r.stdout)
    def test_retry_on_worker_pulls_images(self):
        with tempfile.TemporaryDirectory() as d:
            p = pathlib.Path(d); (p/'var/lib/rancher/rke2/agent/containerd').mkdir(parents=True)
            (p/'var/lib/rancher/rke2/agent/containerd/containerd.log').write_text(
                'msg="PullImage \\"rancher/mirrored-cilium-cilium:v1.20.4\\" failed" error="x: not found"\n'
                'msg="PullImage \\"registry.k8s.io/gone:v1\\" failed" error="x: not found"\n')
            code = '''crictl() { case "$*" in inspecti*) return 1;; *"pull docker.io/rancher/mirrored-cilium-cilium:v1.20.4"*) echo "$*" >> "$ROOT/pulled";; *) return 1;; esac; }
retry_pulls; echo RC=$?'''
            r = subprocess.run(['bash', '-c', f'source "{SCRIPT}"\n' + code], text=True, capture_output=True, env={**os.environ, 'ROOT': d})
            self.assertIn('pulled docker.io/rancher/mirrored-cilium-cilium:v1.20.4', r.stdout)
            self.assertIn('FAILED registry.k8s.io/gone:v1', r.stdout)
            self.assertIn('worker node: 1 image(s) pulled, 1 failed', r.stdout)
            self.assertIn('RC=1', r.stdout)
            self.assertNotIn('No local kubeconfig', r.stdout + r.stderr)
    def test_retry_hard(self):
        def run(d, stubs, args, stdin=''):
            p = pathlib.Path(d); k = p/'usr/local/bin/rke2-killall.sh'; k.parent.mkdir(parents=True, exist_ok=True)
            k.write_text('#!/bin/sh\necho killall >> "$ROOT/calls"\n'); k.chmod(0o755)
            code = '''systemctl() { case "$*" in *"is-enabled --quiet rke2-server"*) return 0;; is-enabled*) return 1;; *) echo "systemctl $*" >> "$ROOT/calls";; esac; }
''' + stubs + f'\nretry_hard {args}; echo RC=$?'
            r = subprocess.run(['bash', '-c', f'source "{SCRIPT}"\n' + code], input=stdin, text=True, capture_output=True, env={**os.environ, 'ROOT': d})
            calls = p/'calls'
            return r.stdout, calls.read_text().splitlines() if calls.exists() else []
        with tempfile.TemporaryDirectory() as d:   # clean kill: stop, killall, start
            o, calls = run(d, 'pgrep() { return 1; }', '--yes')
            self.assertEqual(calls, ['systemctl stop rke2-server', 'killall', 'systemctl start --no-block rke2-server'])
            self.assertIn('RC=0', o)
        with tempfile.TemporaryDirectory() as d:   # etcd survives: never start on top of it
            o, calls = run(d, 'pgrep() { echo "6998 etcd --config-file=x"; }', '--yes')
            self.assertEqual(calls, ['systemctl stop rke2-server', 'killall'])
            self.assertIn('rke2-server NOT started', o); self.assertIn('6998 etcd', o); self.assertIn('RC=1', o)
        with tempfile.TemporaryDirectory() as d:   # no --yes, no "yes" typed (or no tty): nothing touched
            o, calls = run(d, 'pgrep() { return 1; }', '', stdin='no\n')
            self.assertEqual(calls, []); self.assertIn('aborted', o); self.assertIn('RC=1', o)
    def test_revert_etcd(self):
        def run(d, args, pg='pgrep() { return 1; }', rke2_rc=0, stdin='', snaps=('old', 'new')):
            p = pathlib.Path(d); k = p/'usr/local/bin/rke2-killall.sh'; k.parent.mkdir(parents=True, exist_ok=True)
            k.write_text('#!/bin/sh\necho killall >> "$ROOT/calls"\n'); k.chmod(0o755)
            r2 = p/'var/lib/rancher/rke2/bin/rke2'; r2.parent.mkdir(parents=True, exist_ok=True)
            r2.write_text(f'#!/bin/sh\necho "rke2 $*" >> "$ROOT/calls"\nexit {rke2_rc}\n'); r2.chmod(0o755)
            sd = p/'var/lib/rancher/rke2/server/db/snapshots'; sd.mkdir(parents=True, exist_ok=True)
            for i, n in enumerate(snaps):
                f = sd/n; f.write_text('x'); os.utime(f, (1000 + i, 1000 + i))
            code = '''systemctl() { case "$*" in *"is-enabled --quiet rke2-server"*) return 0;; is-enabled*) return 1;; *) echo "systemctl $*" >> "$ROOT/calls";; esac; }
''' + pg + f'\nrevert_etcd {args}; echo RC=$?'
            r = subprocess.run(['bash', '-c', f'source "{SCRIPT}"\n' + code], input=stdin, text=True, capture_output=True, env={**os.environ, 'ROOT': d})
            calls = p/'calls'
            return r.stdout + r.stderr, calls.read_text().splitlines() if calls.exists() else []
        with tempfile.TemporaryDirectory() as d:   # newest snapshot restored, then start
            o, calls = run(d, '"" --yes')
            self.assertEqual(calls[:3], ['systemctl stop rancher-system-agent', 'systemctl stop rke2-server', 'killall'])
            self.assertTrue(calls[3].startswith('rke2 server --cluster-reset --cluster-reset-restore-path=') and calls[3].endswith('/snapshots/new'), calls)
            self.assertEqual(calls[4:], ['systemctl start --no-block rke2-server', 'systemctl start --no-block rancher-system-agent'])
            self.assertIn('RC=0', o)
        with tempfile.TemporaryDirectory() as d:   # binary only in /usr/local/bin (appfw node)
            p = pathlib.Path(d); b = p/'usr/local/bin/rke2'; b.parent.mkdir(parents=True)
            b.write_text('#!/bin/sh\necho "local-rke2 $*" >> "$ROOT/calls"\n'); b.chmod(0o755)
            o, calls = run(d, '"" --yes')
            self.assertTrue(any(c.startswith('local-rke2 server --cluster-reset') or c.startswith('rke2 server') for c in calls), calls)
        with tempfile.TemporaryDirectory() as d:   # restore fails: stay stopped
            o, calls = run(d, '"" --yes', rke2_rc=1)
            self.assertFalse(any('start' in c for c in calls)); self.assertIn('restore FAILED', o); self.assertIn('RC=1', o)
        with tempfile.TemporaryDirectory() as d:   # etcd survives killall: no restore
            o, calls = run(d, '"" --yes', pg='pgrep() { echo "6998 etcd"; }')
            self.assertFalse(any(c.startswith('rke2') for c in calls)); self.assertIn('restore NOT done', o)
        with tempfile.TemporaryDirectory() as d:   # no confirmation: nothing touched
            o, calls = run(d, '""', stdin='no\n')
            self.assertEqual(calls, []); self.assertIn('aborted', o)
        with tempfile.TemporaryDirectory() as d:   # no snapshot
            o, calls = run(d, '""', snaps=())
            self.assertEqual(calls, []); self.assertIn('no snapshot in', o)
    def test_stale_etcd_stops_watch(self):
        fatal = 'time="t" level=fatal msg="Error: preparing server: failed to bootstrap cluster data: failed to reconcile with local datastore: context deadline exceeded"'
        def run(d, restarts, etcd):
            p = pathlib.Path(d); b = p/'var/lib/rancher/rke2/bin'; b.mkdir(parents=True, exist_ok=True)
            (b/'rke2').write_text('#!/bin/sh\necho "rke2 version v1.33.13+rke2r2"\n'); (b/'rke2').chmod(0o755)
            code = STUB + f'''systemctl() {{ case "$*" in *"is-enabled --quiet rke2-server"*) return 0;; *NRestarts*) echo {restarts};; *) return 1;; esac; }}
journalctl() {{ echo '{fatal}'; }}
pgrep() {{ {'echo 6998' if etcd else 'return 1'}; }}
INTERVAL=0; WATCH=yes; main --watch; echo RC=$?'''
            return subprocess.run(['bash', '-c', f'source "{SCRIPT}"\n' + code], text=True, capture_output=True,
                                  env={**os.environ, 'ROOT': d}, timeout=5).stdout
        with tempfile.TemporaryDirectory() as d:   # stuck: --watch ends after the first pass and names the fix
            o = run(d, 4004, True)
            self.assertIn('waiting will not fix it: sudo bash', o); self.assertIn('watch stopped', o); self.assertIn('RC=1', o)
        for restarts, etcd in [(0, True), (4004, False)]:   # just after --retry-hard (NRestarts=0) / no etcd: keep watching
            with tempfile.TemporaryDirectory() as d:
                with self.assertRaises(subprocess.TimeoutExpired):
                    run(d, restarts, etcd)
    def test_internet_check(self):
        with tempfile.TemporaryDirectory() as d:
            p = pathlib.Path(d); (p/'etc/default').mkdir(parents=True)
            (p/'etc/resolv.conf').write_text('nameserver 8.8.8.8\nnameserver 10.170.51.110\n')
            (p/'etc/default/rke2-agent').write_text('HTTPS_PROXY=http://proxy:3128\n')
            code = '''getent() { case $2 in quay.io) return 2;; *) echo "1.2.3.4 $2";; esac; }
curl() { case "$*" in *registry-1.docker.io*|*registry.k8s.io*) echo "401 0.123456 5.6.7.8";; *) echo "000 5.0"; return 28;; esac; }
ip() { echo "default via 192.168.1.1 dev ens3 proto dhcp"; }
check_internet; check_internet; echo ERRORS=$ERRORS'''
            r = subprocess.run(['bash', '-c', f'source "{SCRIPT}"\n' + code], text=True, capture_output=True, env={**os.environ, 'ROOT': d})
            o = r.stdout
            self.assertIn('default route 192.168.1.1 (ens3), nameservers 8.8.8.8 10.170.51.110, rke2 proxy HTTPS_PROXY=http://proxy:3128', o)
            self.assertIn('[OK   ] internet: registry-1.docker.io reachable (5.6.7.8, HTTP 401, 0.12s)', o)
            self.assertIn('[WARN ] internet: quay.io DNS lookup failed', o)
            self.assertIn('[WARN ] internet: nvcr.io resolves to 1.2.3.4 but HTTPS fails', o)
            self.assertIn('[OK   ] internet: 2/5 registries reachable', o)
            self.assertEqual(o.count('registries reachable'), 1)          # second call is a no-op
            self.assertIn('ERRORS=0', o)                                  # offline is never an ERROR
        with tempfile.TemporaryDirectory() as d:
            code = '''getent() { return 2; }
check_internet'''
            r = subprocess.run(['bash', '-c', f'source "{SCRIPT}"\n' + code], text=True, capture_output=True, env={**os.environ, 'ROOT': d})
            self.assertIn('no registry reachable (5 tried): every image must come from the registry mirror', r.stdout)
if __name__ == '__main__':
    unittest.main()
