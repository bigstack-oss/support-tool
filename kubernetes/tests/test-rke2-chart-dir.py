#!/usr/bin/env python3
"""rke2-generator.sh write_offline_manifest: where chart archives are looked up. No cluster needed."""
import os, pathlib, subprocess, tempfile, unittest
SCRIPT = pathlib.Path(__file__).resolve().parents[1] / 'rke2-generator.sh'
MANIFEST = 'apiVersion: helm.cattle.io/v1\nkind: HelmChart\nspec:\n  chart: ccm\n  repo: https://example.invalid/charts\n'

def function():
    t = SCRIPT.read_text()
    i = t.index('write_offline_manifest() {')
    return t[i:t.index('\n}\n', i) + 3]

class ChartDirTests(unittest.TestCase):
    def run_it(self, work, script_dir, chart_dir=None):
        stub = pathlib.Path(work) / 'bin'
        stub.mkdir(exist_ok=True)
        (stub / 'base64').write_text('#!/bin/sh\necho "B64:$2"\n')   # base64 -w0 FILE -> marker with the chosen path
        (stub / 'base64').chmod(0o755)
        dst = pathlib.Path(work) / 'out'
        dst.mkdir(exist_ok=True)
        (dst / '02-additional-manifest.yaml').write_text(MANIFEST)
        env = {**os.environ, 'PATH': f'{stub}:/usr/bin:/bin'}
        env.pop('CHART_DIR', None)
        if chart_dir is not None:
            env['CHART_DIR'] = chart_dir
        body = (f'set -euo pipefail; {function()}\nSCRIPT_DIR="{script_dir}" dst_dir="{dst}" '
                f'additional_manifest="{dst}/02-additional-manifest.yaml"; write_offline_manifest')
        r = subprocess.run(['bash', '-c', body], cwd=work, capture_output=True, text=True, env=env)
        self.assertEqual(r.returncode, 0, r.stderr)
        off = dst / '02-additional-manifest-offline.yaml'
        return r.stdout, (off.read_text() if off.exists() else None)

    def tgz(self, d, name):
        d.mkdir(parents=True, exist_ok=True)
        (d / name).write_bytes(b'x')

    def test_falls_back_to_charts_next_to_script(self):
        with tempfile.TemporaryDirectory() as w, tempfile.TemporaryDirectory() as s:
            self.tgz(pathlib.Path(s) / 'charts', 'ccm-2.36.5.tgz')
            _, off = self.run_it(w, s)
            self.assertIn(f'chartContent: B64:{s}/charts/ccm-2.36.5.tgz', off)
            self.assertNotIn('repo:', off)

    def test_rke2_config_charts_wins_over_script_charts(self):
        with tempfile.TemporaryDirectory() as w, tempfile.TemporaryDirectory() as s:
            self.tgz(pathlib.Path(s) / 'charts', 'ccm-2.36.5.tgz')
            self.tgz(pathlib.Path(w) / 'rke2-config' / 'charts', 'ccm-2.36.4.tgz')
            _, off = self.run_it(w, s)
            self.assertIn('chartContent: B64:./rke2-config/charts/ccm-2.36.4.tgz', off)

    def test_chart_dir_is_the_only_place_when_set(self):
        with tempfile.TemporaryDirectory() as w, tempfile.TemporaryDirectory() as s:
            self.tgz(pathlib.Path(s) / 'charts', 'ccm-2.36.5.tgz')
            out, off = self.run_it(w, s, chart_dir=f'{w}/elsewhere')
            self.assertIsNone(off)
            self.assertIn(f'not in {w}/elsewhere: ccm', out)

    def test_newest_version_in_a_directory(self):
        with tempfile.TemporaryDirectory() as w, tempfile.TemporaryDirectory() as s:
            for v in ('2.9.0', '2.36.5', '2.10.1'):
                self.tgz(pathlib.Path(s) / 'charts', f'ccm-{v}.tgz')
            _, off = self.run_it(w, s)
            self.assertIn('ccm-2.36.5.tgz', off)

    def test_missing_everywhere_skips(self):
        with tempfile.TemporaryDirectory() as w, tempfile.TemporaryDirectory() as s:
            out, off = self.run_it(w, s)
            self.assertIsNone(off)
            self.assertIn(f'not in ./rke2-config/charts {s}/charts: ccm', out)

if __name__ == '__main__':
    unittest.main()
