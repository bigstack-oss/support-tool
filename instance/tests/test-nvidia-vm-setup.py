#!/usr/bin/env python3
"""No GPU needed: system commands are bash functions, files live under ROOT=."""
import os, pathlib, subprocess, tempfile, unittest
SCRIPT = pathlib.Path(__file__).resolve().parents[1] / 'nvidia-vm-setup.sh'
STUBS = r'''
log() { echo "$*" >> "$ROOT/calls"; }
lspci() { [[ -n ${NO_GPU:-} ]] || echo '04:00.0 3D controller [0302]: NVIDIA Corporation Device [10de:3182]'; }
nvidia-smi() { [[ -f $ROOT/driver ]] || return 1; case "$*" in *driver_version*) echo 615.71.09;; -L) printf 'GPU 0\nGPU 1\nGPU 2\nGPU 3\n';; -q) printf '    Fabric\n        State : N/A\n';; esac; }
getent() { [[ -z ${NO_DNS:-} ]]; }
curl() { log curl "$@"; }
gpg() { log gpg "$@"; local o; while (( $# )); do [[ $1 == -o ]] && o=$2; shift; done; echo key > "$o"; }
toolkit_ok() { [[ -f $ROOT/toolkit ]]; }
docker_present() { [[ -n ${DOCKER:-} ]]; }
nvidia-ctk() { [[ $1 == --version ]] && { echo "NVIDIA Container Toolkit CLI version 1.18.0"; return 0; }; log nvidia-ctk "$@"; }   # --version is read-only: not logged
dpkg() { log dpkg "$@"; [[ $1 == -i ]]; }   # -i succeeds; -l finds no nvidia-driver package
apt-get() { log apt-get "$@"; [[ $* == *nvidia-container-toolkit* ]] && touch "$ROOT/toolkit"; return 0; }
nvidia-driver-assistant() { log nda "$@"; touch "$ROOT/driver"; }
update-initramfs() { log update-initramfs "$@"; }
systemctl() { [[ $1 == restart ]] && log systemctl "$@"; [[ $1 == restart ]]; }
mokutil() { return 1; }
reboot() { log reboot; }
uname() { echo 6.8.0-139-generic; }
cuinit() { cat "$ROOT/cuinit" 2>/dev/null || echo none; }
runfile_driver() { [[ -n ${RUNFILE:-} ]]; }
'''
class VmSetupTests(unittest.TestCase):
    def run_it(self, d, args, env=None, setup=None):
        p = pathlib.Path(d)
        (p / 'etc').mkdir(exist_ok=True)
        (p / 'etc/os-release').write_text('ID=ubuntu\nVERSION_ID="24.04"\n')
        if setup: setup(p)
        code = STUBS + f'main {" ".join(args)}; echo RC=$?'
        return subprocess.run(['bash', '-c', f'source "{SCRIPT}"\n' + code], text=True, capture_output=True,
                              env={**os.environ, 'ROOT': d, 'LOG_FILE': f'{d}/setup.log', **(env or {})})
    def calls(self, d):
        f = pathlib.Path(d) / 'calls'; return f.read_text() if f.exists() else ''
    def test_fresh_vm_installs_open_driver_and_disables_nvlink(self):
        with tempfile.TemporaryDirectory() as d:
            r = self.run_it(d, ['--yes', '--no-reboot'])
            c = self.calls(d); out = (pathlib.Path(d) / 'setup.log').read_text()
            self.assertIn('RC=10', r.stdout, out + r.stderr)
            self.assertIn('repos/ubuntu2404/x86_64/cuda-keyring_1.1-1_all.deb', c)
            self.assertIn('apt-get install -y linux-headers-6.8.0-139-generic nvidia-driver-assistant', c)
            self.assertIn('nda --install --module-flavor open', c)
            self.assertEqual((pathlib.Path(d) / 'etc/modprobe.d/nvidia-nvlink.conf').read_text(), 'options nvidia NVreg_NvLinkDisable=1\n')
            self.assertIn('update-initramfs -u', c); self.assertNotIn('reboot', c)
            self.assertIn('apt-get install -y nvidia-container-toolkit', c)
            lst = (pathlib.Path(d) / 'etc/apt/sources.list.d/nvidia-container-toolkit.list').read_text()
            self.assertIn('https://nvidia.github.io/libnvidia-container/stable/deb/$(ARCH) /', lst)
            self.assertTrue((pathlib.Path(d) / 'usr/share/keyrings/nvidia-container-toolkit-keyring.gpg').exists())
    def test_ready_vm_changes_nothing_and_passes(self):
        def ready(p):
            (p / 'driver').touch(); (p / 'cuinit').write_text('0\n'); (p / 'toolkit').touch()
            (p / 'proc/driver/nvidia').mkdir(parents=True)
            (p / 'proc/driver/nvidia/version').write_text('NVRM version: NVIDIA UNIX Open Kernel Module for x86_64  615.71.09\n')
            (p / 'proc/driver/nvidia/params').write_text('NvLinkDisable: 1\n')
            (p / 'etc/modprobe.d').mkdir(parents=True); (p / 'etc/modprobe.d/nvidia-nvlink.conf').write_text('options nvidia NVreg_NvLinkDisable=1\n')
        with tempfile.TemporaryDirectory() as d:
            r = self.run_it(d, ['--yes'], setup=ready)
            self.assertIn('RC=0', r.stdout); self.assertEqual(self.calls(d), '')    # no apt, no initramfs, no reboot
            self.assertIn('[PASS ] VM ready for CUDA', (pathlib.Path(d) / 'setup.log').read_text())
        with tempfile.TemporaryDirectory() as d:
            r = self.run_it(d, ['--check'], setup=ready)
            self.assertIn('RC=0', r.stdout); self.assertIn('cuInit(0) = 0', r.stdout); self.assertIn('nvidia-container-toolkit 1.18.0', r.stdout)
    def test_driver_ok_but_nvlink_on_writes_conf_and_reboots(self):
        def half(p):
            (p / 'driver').touch(); (p / 'cuinit').write_text('802\n')
            (p / 'proc/driver/nvidia').mkdir(parents=True)
            (p / 'proc/driver/nvidia/version').write_text('NVIDIA UNIX Open Kernel Module\n')
        with tempfile.TemporaryDirectory() as d:
            r = self.run_it(d, ['--yes'], setup=half)
            c = self.calls(d)
            self.assertNotIn('nda', c); self.assertIn('update-initramfs -u', c); self.assertIn('reboot', c)
        with tempfile.TemporaryDirectory() as d:
            r = self.run_it(d, ['--check'], setup=half)
            self.assertIn('RC=1', r.stdout); self.assertIn('cuInit(0) = 802', r.stdout)
    def test_no_dns_or_no_gpu_stops_before_changing_anything(self):
        with tempfile.TemporaryDirectory() as d:
            r = self.run_it(d, ['--yes'], env={'NO_DNS': '1'})
            self.assertEqual(r.returncode, 1); self.assertIn('fix DNS first', (pathlib.Path(d) / 'setup.log').read_text())
            self.assertEqual(self.calls(d), ''); self.assertFalse((pathlib.Path(d) / 'etc/modprobe.d').exists())
        with tempfile.TemporaryDirectory() as d:
            r = self.run_it(d, ['--yes'], env={'NO_GPU': '1'})
            self.assertEqual(r.returncode, 1); self.assertIn('no NVIDIA device', (pathlib.Path(d) / 'setup.log').read_text())
    def test_runfile_driver_refused(self):
        with tempfile.TemporaryDirectory() as d:
            r = self.run_it(d, ['--yes'], env={'RUNFILE': '1'})
            self.assertEqual(r.returncode, 1); self.assertIn('.run-file driver', (pathlib.Path(d) / 'setup.log').read_text())
            self.assertNotIn('apt-get', self.calls(d))
    def test_only_toolkit_missing_installs_it_without_reboot(self):
        def ready_no_tk(p):
            (p / 'driver').touch(); (p / 'cuinit').write_text('0\n')
            (p / 'proc/driver/nvidia').mkdir(parents=True)
            (p / 'proc/driver/nvidia/version').write_text('NVIDIA UNIX Open Kernel Module\n')
            (p / 'proc/driver/nvidia/params').write_text('NvLinkDisable: 1\n')
            (p / 'etc/modprobe.d').mkdir(parents=True); (p / 'etc/modprobe.d/nvidia-nvlink.conf').write_text('options nvidia NVreg_NvLinkDisable=1\n')
        with tempfile.TemporaryDirectory() as d:
            r = self.run_it(d, ['--yes'], env={'DOCKER': '1'}, setup=ready_no_tk)
            c = self.calls(d)
            self.assertIn('RC=0', r.stdout, (pathlib.Path(d) / 'setup.log').read_text())
            self.assertIn('apt-get install -y nvidia-container-toolkit', c)
            self.assertIn('nvidia-ctk runtime configure --runtime=docker', c); self.assertIn('systemctl restart docker', c)
            self.assertNotIn('nda', c); self.assertNotIn('update-initramfs', c); self.assertNotIn('reboot', c)
        with tempfile.TemporaryDirectory() as d:
            r = self.run_it(d, ['--yes', '--no-toolkit'], setup=ready_no_tk)
            self.assertIn('RC=0', r.stdout); self.assertEqual(self.calls(d), '')   # nothing to do: check passed, no plan
    def test_default_checks_and_changes_nothing_without_a_yes(self):
        with tempfile.TemporaryDirectory() as d:
            r = self.run_it(d, [])                                   # no option, not a terminal: check + plan only
            out = (pathlib.Path(d) / 'setup.log').read_text()
            self.assertIn('RC=1', r.stdout, out)
            self.assertIn('nvidia-smi not working', out)             # the check ran
            self.assertIn('- install the NVIDIA driver', out); self.assertIn('- disable NVLink', out)
            self.assertIn('- install nvidia-container-toolkit', out)
            self.assertIn('re-run with --yes', out)
            self.assertEqual(self.calls(d), ''); self.assertFalse((pathlib.Path(d) / 'etc/modprobe.d').exists())
if __name__ == '__main__':
    unittest.main()
