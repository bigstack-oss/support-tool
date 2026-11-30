#!/usr/bin/env python3
"""render_yaml only: fake rke2-generator output in, Rancher objects out. No cluster needed."""
import pathlib, subprocess, tempfile, unittest
try:
    import yaml
except ImportError:
    yaml = None
SCRIPT = pathlib.Path(__file__).resolve().parents[1] / 'create-k8s.sh'
O2 = 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: x\n---\nspec:\n  custom: |-\n---\nkind: StorageClass\n\nparameters:\n  type: t\n'
O3 = '''    machineSelectorConfig:
      - config:
          disable-cloud-controller: true
          kubelet-arg:
            - cloud-provider=external
          protect-kernel-defaults: false
    registries:
      mirrors:
        docker.io:
          endpoint: ["http://10.0.0.1:5080"]
'''
VARS = '''dst_dir="$D" cluster=c1 project_name=p1 cred_secret=cc-gen-p1 cred_new=${CRED_NEW:-1} USER_PASS=pw auth_url=http://a:5000/v3 floating_pool_name=vlan91 image_name=img
network_id=net region_name=RegionOne ssh_user=ubuntu project_id=pid user_id=uid k8s_version=v1.33.13+rke2r2
pool_name=(master worker) pool_flavor=(f1 f2) pool_count=(3 2) pool_etcd=(true false) pool_cp=(true false) pool_worker=(false true)
'''

@unittest.skipUnless(yaml, 'needs PyYAML')
class RenderTests(unittest.TestCase):
    def render(self, d, offline=False, cred_new=1):
        p = pathlib.Path(d)
        (p / '02-additional-manifest.yaml').write_text(O2)
        (p / '03-edit-cluster.yaml').write_text(O3)
        if offline:
            (p / '02-additional-manifest-offline.yaml').write_text(O2.replace('name: x', 'name: offline'))
        r = subprocess.run(['bash', '-c', f'set -euo pipefail; source "{SCRIPT}"; D="{d}" CRED_NEW={cred_new}\n{VARS}render_yaml'],
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        return list(yaml.safe_load_all(r.stdout))

    def test_objects(self):
        with tempfile.TemporaryDirectory() as d:
            sec, m, w, cl = self.render(d)
            self.assertEqual(sec['stringData'], {'openstackcredentialConfig-password': 'pw'})
            self.assertEqual(sec['metadata']['annotations']['provisioning.cattle.io/driver'], 'openstack')
            self.assertEqual((sec['metadata']['name'], sec['metadata']['annotations']['field.cattle.io/name']),
                             ('cc-gen-p1', 'generated_p1'))
            self.assertEqual((m['metadata']['name'], m['flavorName'], m['floatingipPool'], m['sshUser'], m['insecure']),
                             ('nc-c1-master', 'f1', 'vlan91', 'ubuntu', True))
            self.assertEqual(w['flavorName'], 'f2')
            self.assertEqual(m['activeTimeout'], '3000')
            self.assertEqual(cl['spec']['cloudCredentialSecretName'], 'cattle-global-data:cc-gen-p1')
            rk = cl['spec']['rkeConfig']
            self.assertEqual(rk['machineGlobalConfig']['cni'], 'cilium')
            self.assertEqual(rk['chartValues']['rke2-cilium']['cilium']['ipv6']['enabled'], False)
            self.assertEqual([(p['name'], p['quantity'], p['etcdRole'], p['controlPlaneRole'], p['workerRole'],
                               p['machineConfigRef']['name']) for p in rk['machinePools']],
                             [('master', 3, True, True, False, 'nc-c1-master'), ('worker', 2, False, False, True, 'nc-c1-worker')])
            self.assertEqual(rk['additionalManifest'], O2)   # embedded verbatim, blank lines and nested |- included
            self.assertEqual(rk['machineSelectorConfig'][0]['config']['kubelet-arg'], ['cloud-provider=external'])
            self.assertEqual(rk['registries']['mirrors']['docker.io']['endpoint'], ['http://10.0.0.1:5080'])

    def test_existing_credential_reused(self):
        with tempfile.TemporaryDirectory() as d:
            docs = [x for x in self.render(d, cred_new=0) if x]
            self.assertEqual([x['kind'] for x in docs], ['OpenstackConfig', 'OpenstackConfig', 'Cluster'])
            self.assertEqual(docs[-1]['spec']['cloudCredentialSecretName'], 'cattle-global-data:cc-gen-p1')

    def test_offline_manifest_preferred(self):
        with tempfile.TemporaryDirectory() as d:
            cl = self.render(d, offline=True)[-1]
            self.assertIn('name: offline', cl['spec']['rkeConfig']['additionalManifest'])

if __name__ == '__main__':
    unittest.main()
