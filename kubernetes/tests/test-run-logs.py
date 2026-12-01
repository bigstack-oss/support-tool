#!/usr/bin/env python3
"""start_log / mask_secrets in create-k8s.sh and rke2-generator.sh. No cluster needed."""
import os, pathlib, re, subprocess, tempfile, time, unittest
K = pathlib.Path(__file__).resolve().parents[1]
ROW = '| 0  | password      | 3f2a9c8e1b7d4a6f0c5e9b2d8a1f7c3e6b4d0a9f |'

def funcs(script):
    """The LOG_DIR/mask_secrets/start_log block of SCRIPT, without running the script."""
    t = (K / script).read_text()
    return t[t.index('LOG_DIR=${LOG_DIR'):t.index('  echo "log: $K8S_RUN_LOG"\n}\n') + len('  echo "log: $K8S_RUN_LOG"\n}\n')]

class RunLogTests(unittest.TestCase):
    def run_bash(self, body, env):
        return subprocess.run(['bash', '-c', body], capture_output=True, text=True, env={**os.environ, **env})

    def test_scripts_share_the_same_logger(self):
        self.assertEqual(funcs('create-k8s.sh'), funcs('rke2-generator.sh'))

    def test_mask_secrets(self):
        r = subprocess.run(['bash', '-c', funcs('create-k8s.sh') + 'mask_secrets'], input=ROW + '\n| 1  | authUrl       | http://a:5000/v3 |\n',
                           capture_output=True, text=True)
        self.assertEqual(r.stdout.splitlines(), ['| 0  | password      | <masked> |', '| 1  | authUrl       | http://a:5000/v3 |'])

    def test_log_written_masked_owner_only(self):
        with tempfile.TemporaryDirectory() as d:
            env = {'LOG_DIR': d}
            env.pop('K8S_RUN_LOG', None)
            r = self.run_bash(funcs('create-k8s.sh') + f'start_log create-k8s; echo "{ROW}"; echo err >&2; sleep 0.3', env)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn(ROW, r.stdout)                      # the terminal still shows the value
            self.assertIn('err', r.stderr)                    # stderr stays stderr
            time.sleep(0.3)
            logs = list(pathlib.Path(d).glob('create-k8s-*.log'))
            self.assertEqual(len(logs), 1)
            self.assertRegex(logs[0].name, r'^create-k8s-\d{8}-\d{6}\.log$')
            self.assertEqual(oct(logs[0].stat().st_mode & 0o777), '0o600')
            text = logs[0].read_text()
            self.assertIn('| password      | <masked> |', text)
            self.assertNotIn('3f2a9c8e1b7d', text)
            self.assertIn('err', text)

    def test_child_does_not_open_second_log(self):
        with tempfile.TemporaryDirectory() as d:
            r = self.run_bash(funcs('rke2-generator.sh') + 'start_log rke2-generator; echo child', {'LOG_DIR': d, 'K8S_RUN_LOG': '/parent.log'})
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(r.stdout, 'child\n')
            self.assertEqual(list(pathlib.Path(d).iterdir()), [])

    def test_unwritable_dir_warns_and_continues(self):
        r = self.run_bash(funcs('create-k8s.sh') + 'start_log create-k8s; echo go on', {'LOG_DIR': '/proc/no-such-dir'})
        self.assertEqual(r.returncode, 0)
        self.assertIn('not writable', r.stderr)
        self.assertEqual(r.stdout, 'go on\n')

if __name__ == '__main__':
    unittest.main()
