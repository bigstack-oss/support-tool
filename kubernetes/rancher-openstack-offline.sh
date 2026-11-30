#!/usr/bin/env bash
# Standalone packager: Rancher + RKE2 + OpenStack CCM/Cinder/Manila/NFS.
# Requires Python 3.9+, PyYAML, Helm 3.18+, curl; skopeo for image downloads.
set -Eeuo pipefail
exec "${PYTHON:-python3}" - "$@" <<'PYTHON'
import argparse, base64, hashlib, ipaddress, json, os, pathlib, re, shutil
import subprocess, sys, tarfile, tempfile, urllib.parse
try:
    import yaml
except ImportError:
    sys.exit('PyYAML is required: install python3-pyyaml on the connected packaging host.')

RANCHER='2.15.3'
RKE2='v1.36.5+rke2r1'
KUBE='1.36.5'
CPO='https://kubernetes.github.io/cloud-provider-openstack/'
NFS='https://raw.githubusercontent.com/kubernetes-csi/csi-driver-nfs/master/charts/'
PRIME='https://charts.rancher.com/server-charts/prime/'
CHARTS=[('rancher',RANCHER,PRIME),
        ('openstack-cloud-controller-manager','2.36.5',CPO),
        ('openstack-cinder-csi','2.36.5',CPO),
        ('openstack-manila-csi','2.36.3',CPO),
        ('csi-driver-nfs','4.13.6',NFS)]
SNAPSHOT='v8.4.0'

def fail(message): raise RuntimeError(message)
def run(args, capture=False):
    return subprocess.run([str(x) for x in args],check=True,text=True,
                          stdout=subprocess.PIPE if capture else None).stdout

def sha(path):
    h=hashlib.sha256()
    with open(path,'rb') as f:
        for chunk in iter(lambda:f.read(1024*1024),b''): h.update(chunk)
    return h.hexdigest()

def fetch(url,path,digest=None):
    if not url.startswith('https://'): fail('Only HTTPS sources allowed: '+url)
    path=pathlib.Path(path); path.parent.mkdir(parents=True,exist_ok=True)
    if path.is_file() and digest and sha(path)==digest: return
    part=path.with_name(path.name+'.part')
    run(['curl','-fLsS','--proto','=https','--retry','3','--connect-timeout','30',url,'-o',part])
    if digest and sha(part)!=digest: fail('Publisher checksum mismatch: '+str(path))
    part.replace(path)

def safe_path(root,name):
    p=pathlib.PurePosixPath(name)
    if p.is_absolute() or '..' in p.parts or not name: fail('Unsafe bundle path: '+name)
    target=root/name
    if not target.resolve().is_relative_to(root.resolve()): fail('Path escapes bundle: '+name)
    return target

def normalize(ref, allow_latest=False):
    ref=ref.removeprefix('docker://')
    if not re.fullmatch(r'[A-Za-z0-9._/:@+-]+',ref): fail('Invalid image reference: '+ref)
    parts=ref.split('/',1)
    if len(parts)==1: ref='docker.io/library/'+ref
    elif not ('.' in parts[0] or ':' in parts[0] or parts[0]=='localhost'): ref='docker.io/'+ref
    if ':' not in ref.rsplit('/',1)[-1] and '@sha256:' not in ref:
        fail('Unpinned image (explicit tag/digest required): '+ref)
    if ref.endswith(':latest') and not allow_latest: fail('Mutable latest image is not allowed: '+ref)
    return ref

def images_from_yaml(text):
    refs=set()
    def walk(obj):
        if isinstance(obj,dict):
            for key,value in obj.items():
                if key=='image' and isinstance(value,str): refs.add(normalize(value,allow_latest=True))
                else: walk(value)
        elif isinstance(obj,list):
            for value in obj: walk(value)
    for document in yaml.safe_load_all(text): walk(document)
    return sorted(refs)

def checksum_entries(path):
    out={}
    for line in path.read_text().splitlines():
        if not line.strip(): continue
        digest,name=line.split(None,1)
        if not re.fullmatch('[0-9a-fA-F]{64}',digest): fail('Invalid checksum entry')
        out[name.lstrip('*').removeprefix('./')]=digest.lower()
    return out

def verify(root,complete=True):
    sums=root/('SHA256SUMS' if complete else 'PLAN-SHA256SUMS')
    if not sums.is_file(): fail('Missing '+sums.name)
    hashes=checksum_entries(sums)
    if 'manifest.json' not in hashes: fail('Manifest is not covered by checksums')
    for name,digest in hashes.items():
        p=safe_path(root,name)
        if not p.is_file() or sha(p)!=digest: fail('Missing/corrupt file: '+name)
    m=json.loads((root/'manifest.json').read_text())
    paths=['manifest.json']+m['metadata_files']+[x['file'] for x in m['charts']]
    if complete: paths += [x['file'] for x in m['images']]+[x['file'] for x in m['artifacts']]
    for name in paths:
        safe_path(root,name)
        if name not in hashes: fail('Required file absent from checksum manifest: '+name)
    for item in m['images']:
        normalize(item['source'])
        if not re.fullmatch(r'[A-Za-z0-9._/-]+:[A-Za-z0-9._-]+',item['destination']): fail('Invalid image destination')
    for item in m['charts']:
        if not re.fullmatch(r'[a-zA-Z0-9._/-]+',item['namespace']): fail('Invalid chart namespace')
    return m

def sums(root,name,files):
    p=root/(name+'.part')
    p.write_text(''.join(sha(safe_path(root,f))+'  '+f+'\n' for f in sorted(set(files))))
    p.replace(root/name)

def add_image(manifest,ref,origin,prime_paths):
    source=normalize(ref,allow_latest=True)
    path=source.split('/',1)[1]
    # Prime's release list is authoritative for identical Rancher repository/tag
    # aliases referenced by the RKE2 docker.io image list.
    if path in prime_paths and source.startswith('docker.io/rancher/'):
        source='registry.rancher.com/'+path
    if '@sha256:' in path:
        repo,digest=path.split('@sha256:'); destination=repo+':sha256-'+digest
    else: destination=path
    for item in manifest['images']:
        if item['destination']==destination:
            if item['source']!=source: fail('Registry namespace collision: '+destination)
            if origin not in item['origins']: item['origins'].append(origin)
            return
    requested_source=source
    if source.endswith(':latest'):
        digest=run(['skopeo','inspect','--format','{{.Digest}}','docker://'+source],True).strip()
        if not re.fullmatch(r'sha256:[0-9a-f]{64}',digest): fail('Cannot pin mutable image: '+source)
        source=source.rsplit(':',1)[0]+'@'+digest
    manifest['images'].append({'source':source,'requested_source':requested_source,'destination':destination,
      'file':'images/'+hashlib.sha256(source.encode()).hexdigest()+'.tar','origins':[origin]})

def pull_chart(root,name,version,repo,manifest):
    index=root/'metadata'/('index-'+hashlib.sha256(repo.encode()).hexdigest()[:12]+'.yaml')
    if not index.exists(): fetch(urllib.parse.urljoin(repo,'index.yaml'),index)
    rows=yaml.safe_load(index.read_text())['entries'][name]
    entry=next((x for x in rows if str(x['version'])==version),None)
    if not entry: fail('Chart/version unavailable: '+name+' '+version)
    rel='charts/'+name+'-'+version+'.tgz'
    url=urllib.parse.urljoin(repo,entry['urls'][0])
    fetch(url,root/rel,entry['digest'])
    info=yaml.safe_load(run(['helm','show','chart',root/rel],True))
    if info['name']!=name or str(info['version'])!=version: fail('Chart identity mismatch')
    # Published charts must contain dependencies, otherwise refuse an incomplete
    # offline chart rather than downloading unrecorded dependencies at install.
    with tarfile.open(root/rel) as archive:
        members=archive.getnames()
    for dep in info.get('dependencies',[]):
        n=dep['name']
        if not any('/charts/'+n+'-' in x or '/charts/'+n+'/' in x for x in members):
            fail('Unbundled dependency '+n+' in '+name)
    manifest['charts'].append({'name':name,'version':version,'appVersion':str(info.get('appVersion','')),
      'file':rel,'namespace':'helm-charts','source':url})
    return root/rel

def plan(root,args):
    if (root/'manifest.json').exists(): fail('Plan already exists. Reuse it with download, or select a new directory.')
    root.mkdir(parents=True,exist_ok=True)
    os.chmod(root,0o700)
    (root/'metadata').mkdir(exist_ok=True); (root/'charts').mkdir(exist_ok=True)
    m={'format':1,'rancher':RANCHER,'rke2':RKE2,'architecture':'linux/amd64','cni':args.cni,
       'workflow':'existing-rancher-machine-driver','charts':[],'images':[],'artifacts':[],
       'metadata_files':[], 'excluded_charts':[], 'scope':'Rancher release container images plus selected Turtles/OpenStack charts; excludes Alibaba/autoscaler charts, CAPO and OpenStack control-plane installation.'}
    rancher_list=root/'metadata/rancher-images.txt'
    fetch('https://prime.ribs.rancher.io/rancher/v'+RANCHER+'/rancher-images.txt',rancher_list)
    refs=[line.strip() for line in rancher_list.read_text().splitlines() if line.strip() and not line.startswith('#')]
    prime_paths={x for x in refs if '/charts/' not in x}
    for ref in refs:
        if '/charts/' in ref:
            if any(x in ref for x in ['rancher-ali-operator', 'appco-kubernetes-cluster-autoscaler']):
                m['excluded_charts'].append({'reference':ref,'reason':'Optional Alibaba/autoscaler chart outside selected OpenStack deployment workflow'})
                continue
            repo,tag=ref.rsplit(':',1); name=repo.rsplit('/',1)[1]; version=tag.replace('_','+')
            print('Fetching OCI Helm chart:',ref,flush=True)
            run(['helm','pull','oci://registry.rancher.com/'+repo,'--version',version,'--destination',root/'charts'])
            rel='charts/'+name+'-'+version+'.tgz'
            info=yaml.safe_load(run(['helm','show','chart',root/rel],True))
            if info['name']!=name or str(info['version'])!=version: fail('OCI chart identity mismatch: '+ref)
            m['charts'].append({'name':name,'version':version,'file':rel,'namespace':repo.rsplit('/',1)[0],
                                'source':'oci://registry.rancher.com/'+repo})
        else: add_image(m,'registry.rancher.com/'+ref,'rancher-release',prime_paths)
    # RKE2 source checksums bind both the bootstrap files and CNI image archives.
    base='https://github.com/rancher/rke2/releases/download/'+urllib.parse.quote(RKE2,safe='')+'/'
    check=root/'metadata/sha256sum-amd64.txt'; fetch(base+'sha256sum-amd64.txt',check)
    checks=checksum_entries(check)
    runtime_files=['rke2.linux-amd64.tar.gz','rke2-images-core.linux-amd64.tar.zst',
                   'rke2-images-'+args.cni+'.linux-amd64.tar.zst']
    for name in runtime_files:
        if name not in checks: fail('RKE2 release lacks checksum for '+name)
        m['artifacts'].append({'url':base+name,'file':'rke2/'+name,'sha256':checks[name]})
    for group in ['core',args.cni]:
        name='rke2-images-'+group+'.linux-amd64.txt'
        dest=root/'metadata'/name; fetch(base+name,dest,checks.get(name))
        for ref in dest.read_text().splitlines():
            if ref.strip() and not ref.startswith('#'): add_image(m,ref.strip(),'rke2-'+group,prime_paths)
    fetch('https://raw.githubusercontent.com/rancher/rke2/'+urllib.parse.quote(RKE2,safe='')+'/install.sh',root/'metadata/rke2-install.sh')
    for name,version,repo in CHARTS:
        chart=pull_chart(root,name,version,repo,m)
        if name=='rancher': continue
        values={}
        if name=='openstack-cloud-controller-manager': values={'secret':{'create':False,'name':'cloud-config'}}
        if name=='csi-driver-nfs': values={'externalSnapshotter':{'enabled':False}}
        values_path=root/'metadata'/(name+'-values.yaml')
        values_path.write_text(yaml.safe_dump(values))
        render=['helm','template',name,chart,'--namespace','kube-system','--kube-version',KUBE,'--include-crds','-f',values_path]
        if args.values_dir:
            custom=pathlib.Path(args.values_dir)/(name+'.yaml')
            if custom.exists():
                # Package actual values to keep image inventory and install inputs
                # aligned. Never supply credentials in these portable files.
                override=root/'metadata'/(name+'-overrides.yaml')
                shutil.copyfile(custom,override); render += ['-f',override]
        text=run(render,True)
        for ref in images_from_yaml(text): add_image(m,ref,name,prime_paths)
        # Bundled chartContent removes the external Helm repository dependency.
        content={'apiVersion':'helm.cattle.io/v1','kind':'HelmChart','metadata':{'name':name,'namespace':'kube-system'},
                 'spec':{'targetNamespace':'kube-system','bootstrap':name=='openstack-cloud-controller-manager','chartContent':base64.b64encode(chart.read_bytes()).decode(),
                         'valuesContent':values_path.read_text()}}
        # An override becomes a separate HelmChartConfig with higher precedence.
        docs=[content]
        override=root/'metadata'/(name+'-overrides.yaml')
        if override.exists(): docs.append({'apiVersion':'helm.cattle.io/v1','kind':'HelmChartConfig',
          'metadata':{'name':name,'namespace':'kube-system'},'spec':{'valuesContent':override.read_text()}})
        (root/'metadata'/(name+'-helmchart.yaml')).write_text(yaml.safe_dump_all(docs))
    # Snapshot sidecars alone do not provide the cluster snapshot controller/CRDs.
    snapbase='https://raw.githubusercontent.com/kubernetes-csi/external-snapshotter/'+SNAPSHOT+'/'
    files=['client/config/crd/snapshot.storage.k8s.io_'+x+'.yaml' for x in ['volumesnapshotclasses','volumesnapshotcontents','volumesnapshots']]
    files+=['deploy/kubernetes/snapshot-controller/'+x+'.yaml' for x in ['rbac-snapshot-controller','setup-snapshot-controller']]
    for name in files:
        dest=root/'metadata'/pathlib.PurePosixPath(name).name; fetch(snapbase+name,dest)
        for ref in images_from_yaml(dest.read_text()): add_image(m,ref,'snapshot-controller',prime_paths)
    # Freeze provenance; publish uses original repository paths for mirror routing.
    m['metadata_files']=sorted(str(x.relative_to(root)) for x in (root/'metadata').rglob('*') if x.is_file())
    m['images'].sort(key=lambda x:x['source'])
    (root/'manifest.json').write_text(json.dumps(m,indent=2)+'\n')
    files=['manifest.json']+m['metadata_files']+[x['file'] for x in m['charts']]
    sums(root,'PLAN-SHA256SUMS',files)
    print('PLAN READY:',len(m['images']),'images,',len(m['charts']),'charts,',len(m['artifacts']),'RKE2 archives.')
    print('Review manifest.json. Plan downloads metadata/charts only; use download for all image layers.')

def download(root):
    m=verify(root,False)
    if (root/'SHA256SUMS').exists():
        verify(root); print('Complete bundle already verified.'); return
    (root/'images').mkdir(exist_ok=True)
    for i,item in enumerate(m['images'],1):
        dest=safe_path(root,item['file']); receipt=dest.with_suffix('.sha256')
        print(f'[{i}/{len(m["images"])}] {item["source"]}',flush=True)
        if dest.exists() and receipt.exists():
            if sha(dest)!=receipt.read_text().strip(): fail('Corrupt cached archive: '+str(dest))
            continue
        part=dest.with_name(dest.name+'.part')
        run(['skopeo','copy','--retry-times','3','--override-os','linux','--override-arch','amd64',
             'docker://'+item['source'],'oci-archive:'+str(part)])
        run(['skopeo','inspect','oci-archive:'+str(part)],True)
        part.replace(dest); receipt.write_text(sha(dest)+'\n')
    for item in m['artifacts']: fetch(item['url'],safe_path(root,item['file']),item['sha256'])
    files=['manifest.json']+m['metadata_files']+[x['file'] for x in m['charts']+m['images']+m['artifacts']]
    sums(root,'SHA256SUMS',files); verify(root)
    print('COMPLETE: verified image/chart/RKE2 bundle:',root)

def controllers(text):
    ips=[]
    for line in text.splitlines():
        if not line.strip(): continue
        parts=line.strip().split(',')
        if len(parts)!=3 or not parts[0] or not parts[2].startswith('control'): fail('Unexpected cubectl row: '+line)
        ip=str(ipaddress.IPv4Address(parts[1]))
        if ip not in ips: ips.append(ip)
    if not ips: fail('No controllers discovered')
    return ips

def publish(root,args):
    m=verify(root)
    if not args.apply: fail('Publishing writes registries. Add --apply to execute.')
    registries=args.registry or [ip+':5080' for ip in controllers(run(['cubectl','node','list','-r','control'],True))]
    for registry in registries:
        if not re.fullmatch(r'[A-Za-z0-9.-]+:[0-9]+',registry): fail('Use registry hostname:port without scheme/path')
        for item in m['images']:
            run(['skopeo','copy','--retry-times','3','--dest-tls-verify='+str(not args.plain_http).lower(),
                 'oci-archive:'+str(root/item['file']),'docker://'+registry+'/'+item['destination']])
        for item in m['charts']:
            command=['helm','push',root/item['file'],'oci://'+registry+'/'+item['namespace']]
            if args.plain_http: command+=['--plain-http']
            run(command)
    print('Published all images/charts to:',', '.join(registries))
    print('No Kubernetes objects changed. Distribute RKE2 files and registry settings before node bootstrap.')

def main():
    p=argparse.ArgumentParser(description='Offline Rancher 2.15.3 + RKE2 1.36.5 + OpenStack CCM/Cinder/Manila/NFS packager; no cluster install/upgrade.')
    p.add_argument('action',choices=['plan','download','verify','publish'])
    p.add_argument('directory',nargs='?',default='./rancher-2.15.3-openstack-offline')
    p.add_argument('--cni',choices=['canal','calico','cilium','flannel'],default='canal')
    p.add_argument('--values-dir',help='Non-secret chart-name.yaml overrides; copied into bundle and used for image extraction')
    p.add_argument('--registry',action='append',help='Publish to explicit hostname:port; repeatable. Default discovers controller IPs with cubectl.')
    p.add_argument('--plain-http',action='store_true',help='Use HTTP for local registries such as :5080')
    p.add_argument('--apply',action='store_true',help='Authorize registry writes for publish only')
    args=p.parse_args(); root=pathlib.Path(args.directory).resolve()
    if ':' in str(root): fail('Bundle path must not contain a colon (OCI transport delimiter).')
    os.umask(0o077)
    if args.action=='plan': plan(root,args)
    elif args.action=='download': download(root)
    elif args.action=='verify':
        m=verify(root); print('Verified',len(m['images']),'images and',len(m['charts']),'charts.')
    else: publish(root,args)
if __name__=='__main__':
    try: main()
    except (RuntimeError,subprocess.CalledProcessError,OSError,ValueError,KeyError,StopIteration) as e:
        print('ERROR:',e,file=sys.stderr); sys.exit(1)
PYTHON
