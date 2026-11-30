#!/usr/bin/env bash
# Run as root on a CubeCOS controller. Does not update CMP.
# --apply-all / --check-all / --report-all target all control nodes with cubectl.
# --report inspects this node; apply modes also print numbered status reports.
# Usage: bash cmp-worker-setup.sh --check | --apply [--reuse-password]
# First controller: --apply generates a password; use --apply --reuse-password on peers.
# ALLOWED_SOURCES='10.32.14.16/32,10.32.14.17/32,10.32.14.18/32'
# Requires Python 3, sudo, OpenSSH, Ceph CLI and an existing CephFS export mount.
set +x
set -euo pipefail
umask 077
# Reports never display passwords or keyring contents.
report_status() {
    python3 - "${ACCOUNT_ACTION:-existing account inspection}" <<'PY_REPORT'
import os, pwd, grp, stat, socket, subprocess, sys
host=socket.gethostname()
number=0
failed=False
def line(status,message):
    global number,failed
    number+=1
    failed |= status=='FAIL'
    print(f'[{host}] {number:02d}. [{status}] {message}',flush=True)
def command(args):
    try:
        r=subprocess.run(args,text=True,stdout=subprocess.PIPE,stderr=subprocess.PIPE,timeout=15)
        return r.returncode,r.stdout.strip()
    except (OSError,subprocess.TimeoutExpired):
        return 1,''
line('INFO','cmp-worker report: '+sys.argv[1])
try:
    account=pwd.getpwnam('cmp-worker')
    line('OK',f'User EXISTS: uid={account.pw_uid}, gid={account.pw_gid}, home={account.pw_dir}, shell={account.pw_shell}; account record: /etc/passwd')
    rc,out=command(['id','cmp-worker'])
    line('INFO',out or 'Cannot inspect group membership')
    rc,out=command(['passwd','-S','cmp-worker'])
    line('OK' if rc==0 else 'FAIL','Password status (/etc/shadow; no hash shown): '+(out or 'unavailable'))
except KeyError:
    line('FAIL','User MISSING: cmp-worker (/etc/passwd)')
paths=[('/var/lib/cmp-worker',0o755),('/etc/cmp-worker',0o700),
       ('/etc/cmp-worker/managed',0o600),
       ('/usr/local/libexec/cmp-worker-gateway',0o755),
       ('/usr/local/sbin/cmp-worker-rbd',0o755),
       ('/etc/sudoers.d/cmp-worker',0o440),
       ('/etc/cmp-worker/ceph.keyring',0o600),('/etc/ssh/sshd_config',None)]
for path,expected in paths:
    try:
        st=os.lstat(path)
        mode=stat.S_IMODE(st.st_mode)
        owner=f'{pwd.getpwuid(st.st_uid).pw_name}:{grp.getgrgid(st.st_gid).gr_name}'
        good=not stat.S_ISLNK(st.st_mode) and st.st_uid==0 and st.st_gid==0 and (mode==expected if expected is not None else not mode & 0o022)
        line('OK' if good else 'FAIL',f'{path} | owner={owner} mode={mode:04o} | expected=root:root '+(f'{expected:04o}' if expected is not None else 'not group/other writable'))
    except FileNotFoundError:
        line('FAIL',path+' | MISSING')
rc,out=command(['visudo','-cf','/etc/sudoers.d/cmp-worker'])
line('OK' if rc==0 else 'FAIL','Sudo syntax: /etc/sudoers.d/cmp-worker')
rc,out=command(['sudo','-l','-U','cmp-worker'])
line('INFO' if rc==0 else 'FAIL','Effective sudo permissions: '+(out.replace('\n',' | ') or 'unavailable'))
rc,out=command(['sshd','-t'])
line('OK' if rc==0 else 'FAIL','SSH syntax: /etc/ssh/sshd_config (including included files)')
rc,out=command(['sshd','-T','-C','user=cmp-worker,addr=10.32.14.16,host=worker,laddr=10.32.10.141,lport=22'])
settings=dict(x.split(' ',1) for x in out.splitlines() if ' ' in x)
for key,wanted in {'forcecommand':'/usr/local/libexec/cmp-worker-gateway','disableforwarding':'yes','permittty':'no','permituserrc':'no','permituserenvironment':'no'}.items():
    actual=settings.get(key,'unavailable')
    line('OK' if rc==0 and actual==wanted else 'FAIL',f'Effective SSH {key}={actual} (sample source 10.32.14.16)')
try:
    text=open('/etc/ssh/sshd_config').read()
    block=text.split('# BEGIN CMP-WORKER MANAGED',1)[1].split('# END CMP-WORKER MANAGED',1)[0]
    for entry in block.splitlines():
        if entry.strip(): line('INFO','/etc/ssh/sshd_config: '+entry.strip())
except (OSError,IndexError):
    line('FAIL','Managed SSH block missing from /etc/ssh/sshd_config')
line('INFO','Report checks configuration; it does not exercise login, export or rollback.')
print(f'[{host}] RESULT: '+('FAIL — inspect entries above' if failed else 'PASS — inspected settings'),flush=True)
sys.exit(1 if failed else 0)
PY_REPORT
}
if [[ ${1:-} == --report ]]; then
    [[ $# == 1 && $EUID == 0 ]] || { echo 'Run --report as root.' >&2; exit 2; }
    report_status
    exit $?
fi
# Cluster mode stages root-only files; the password never appears in remote argv.
if [[ ${1:-} == --apply-all || ${1:-} == --check-all || ${1:-} == --report-all ]]; then
    [[ $# == 1 && $EUID == 0 ]] || { echo 'Run cluster mode as root with one argument.' >&2; exit 2; }
    for tool in cubectl python3; do command -v "$tool" >/dev/null || exit 1; done
    CLUSTER_MODE=$1
    STAGED=$(mktemp /root/.cmp-worker-setup.XXXXXXXX)
    cp -- "${BASH_SOURCE[0]}" "$STAGED"
    chmod 0600 "$STAGED"
    PASSWORD_FILE="$STAGED.password"
    cleanup_cluster() {
        cubectl node -r control exec -p "rm -f -- '$STAGED' '$PASSWORD_FILE'" || true
        rm -f -- "$STAGED" "$PASSWORD_FILE"
    }
    trap cleanup_cluster EXIT
    cubectl node -r control exec -p "pwd"
    cubectl node -r control rsync "$STAGED"
    if [[ $CLUSTER_MODE == --report-all ]]; then
        cubectl node -r control exec -p "bash '$STAGED' --report"
        exit $?
    fi
    printf -v SOURCE_ARG '%q' "${ALLOWED_SOURCES:-10.32.14.16/32,10.32.14.17/32,10.32.14.18/32}"
    cubectl node -r control exec -p "ALLOWED_SOURCES=$SOURCE_ARG bash '$STAGED' --check"
    if [[ $CLUSTER_MODE == --check-all ]]; then exit 0; fi
    python3 - <<'PY_CLUSTER' > "$PASSWORD_FILE"
import secrets, string
classes=(string.ascii_lowercase,string.ascii_uppercase,string.digits,'!@#%_-+=')
while True:
    password=''.join(secrets.choice(''.join(classes)) for _ in range(24))
    if all(any(c in group for c in password) for group in classes):
        print(password)
        break
PY_CLUSTER
    chmod 0600 "$PASSWORD_FILE"
    echo 'Shared cmp-worker password (retain for recovery if a node fails):'
    cat "$PASSWORD_FILE"
    cubectl node -r control rsync "$PASSWORD_FILE"
    APPLY_RC=0
    cubectl node -r control exec -p "ALLOWED_SOURCES=$SOURCE_ARG CMP_WORKER_PASSWORD_FILE='$PASSWORD_FILE' bash '$STAGED' --apply" || APPLY_RC=$?
    cubectl node -r control exec -p "bash '$STAGED' --report" || APPLY_RC=1
    [[ $APPLY_RC == 0 ]] || exit "$APPLY_RC"
    echo 'Review each controller result above; CMP credentials still need updating.'
    exit 0
fi
MODE=${1:---check}
[[ $# -le 2 && ( $MODE == --check || $MODE == --apply ) && ( $# -lt 2 || ( $MODE == --apply && $2 == --reuse-password ) ) ]] || { echo 'Usage: bash cmp-worker-setup.sh [--check|--apply [--reuse-password]]' >&2; exit 2; }
[[ $EUID == 0 ]] || { echo 'Run as root on a CubeCOS controller.' >&2; exit 1; }
for tool in python3 sudo visudo sshd ceph rbd useradd chpasswd systemctl findmnt; do
    command -v "$tool" >/dev/null || { echo "Missing: $tool" >&2; exit 1; }
done
[[ -x /usr/bin/python3 && -x /usr/bin/rbd && -x /usr/bin/sudo ]] || { echo 'Expected /usr/bin/python3, rbd and sudo.' >&2; exit 1; }
SOURCES=${ALLOWED_SOURCES:-10.32.14.16/32,10.32.14.17/32,10.32.14.18/32}
python3 - "$SOURCES" <<'PY'
import ipaddress,sys
for item in sys.argv[1].split(','):
    if str(ipaddress.ip_network(item, strict=True)) != item:
        raise SystemExit('Use canonical source CIDRs')
PY
sshd -t
findmnt -T /mnt/cephfs/nfs/apps/cube-portal/images/exported -n -o FSTYPE | grep -qx ceph || {
    echo 'Export directory must exist on mounted CephFS.' >&2; exit 1;
}
[[ -d /mnt/cephfs/nfs/apps/cube-portal/images/exported ]] || exit 1
if getent passwd cmp-worker >/dev/null; then
    [[ -f /etc/cmp-worker/managed ]] || { echo 'Existing unmanaged cmp-worker account; refusing to alter it.' >&2; exit 1; }
fi
printf 'Controller: %s\nAllowed sources: %s\n' "$(hostname)" "$SOURCES"
echo 'Operations: RBD export and snapshot rollback in cinder-volumes.'
if [[ -r /etc/ceph/ceph.client.admin.keyring ]]; then
    python3 - <<'PY'
import os
if os.stat('/etc/ceph/ceph.client.admin.keyring').st_mode & 4:
    print('NOTICE: Ceph admin key is world-readable. This installer does not change existing service key permissions.')
PY
fi
[[ $MODE == --apply ]] || { echo 'Check complete; no changes made.'; exit 0; }
if [[ -n ${CMP_WORKER_PASSWORD_FILE:-} ]]; then
    PASSWORD=$(python3 - "$CMP_WORKER_PASSWORD_FILE" <<'PY_PASSWORD_FILE'
import os, stat, sys
fd=os.open(sys.argv[1],os.O_RDONLY|os.O_NOFOLLOW)
with os.fdopen(fd) as f:
    st=os.fstat(f.fileno())
    if not stat.S_ISREG(st.st_mode) or st.st_uid!=0 or st.st_mode & 0o077:
        raise SystemExit('Password file must be root-owned and mode 0600')
    value=f.read(1025)
    if len(value)>1024:
        raise SystemExit('Password file too large')
    print(value.rstrip('\n'))
PY_PASSWORD_FILE
)
elif [[ ${2:-} == --reuse-password ]]; then
    read -r -s -p 'Paste the password generated on the first controller: ' PASSWORD </dev/tty
    printf '\n'
else
    PASSWORD=$(python3 - <<'PY_PASSWORD'
import secrets, string
classes = (string.ascii_lowercase, string.ascii_uppercase, string.digits, '!@#%_-+=')
while True:
    password = ''.join(secrets.choice(''.join(classes)) for _ in range(24))
    if all(any(c in group for c in password) for group in classes):
        print(password)
        break
PY_PASSWORD
)
fi
[[ ${#PASSWORD} -ge 18 && $PASSWORD != *:* && $PASSWORD != *$'\n'* && $PASSWORD != *$'\r'* ]] || { echo 'Password must be at least 18 characters, with no colon or line breaks.' >&2; exit 1; }
WORK=$(mktemp -d /var/tmp/cmp-worker-setup.XXXXXX)
trap 'unset PASSWORD; rm -rf "$WORK"' EXIT
cat > "$WORK/gateway" <<'PY'
#!/usr/bin/python3 -I
import json, os, re, subprocess, sys
UUID=r'[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
command=os.environ.get('SSH_ORIGINAL_COMMAND','')
export=re.fullmatch(r'sudo rbd -p cinder-volumes export (volume-'+UUID+r') /mnt/cephfs/nfs/apps/cube-portal/images/exported/(export-[A-Za-z0-9_. -]+-disk[0-9]+\.raw)', command)
rollback=re.fullmatch(r'sudo rbd snap rollback cinder-volumes/(volume-'+UUID+r'@snapshot-'+UUID+r')', command)
if export:
    request=['export',export[1],export[2]]
elif rollback:
    request=['rollback',rollback[1]]
else:
    sys.exit('Denied: only CMP disk export and snapshot rollback are permitted.')
result=subprocess.run(['/usr/bin/sudo','-n','--','/usr/local/sbin/cmp-worker-rbd'],
    input=json.dumps(request).encode(), env={'PATH':'/usr/bin:/bin','LANG':'C'})
sys.exit(result.returncode)
PY
cat > "$WORK/helper" <<'PY'
#!/usr/bin/python3 -I
import json, os, re, subprocess, sys, syslog
UUID=r'[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
BASE='/mnt/cephfs/nfs/apps/cube-portal/images/exported'
PREFIX=['/usr/bin/rbd','--conf','/etc/ceph/ceph.conf','--id','cmp-worker',
        '--keyring','/etc/cmp-worker/ceph.keyring','--pool','cinder-volumes']
ENV={'PATH':'/usr/bin:/bin','LANG':'C','HOME':'/'}
def main():
    if os.geteuid()!=0 or len(sys.argv)!=1:
        raise ValueError('invalid invocation')
    raw=sys.stdin.buffer.read(4097)
    if len(raw)>4096:
        raise ValueError('request too large')
    data=json.loads(raw)
    if not isinstance(data,list) or not all(isinstance(v,str) for v in data):
        raise ValueError('invalid request')
    if len(data)==2 and data[0]=='rollback' and re.fullmatch('volume-'+UUID+'@snapshot-'+UUID,data[1]):
        syslog.syslog(syslog.LOG_NOTICE,'cmp-worker rollback '+data[1])
        return subprocess.run(PREFIX+['snap','rollback',data[1]],env=ENV).returncode
    if len(data)!=3 or data[0]!='export' or not re.fullmatch('volume-'+UUID,data[1]):
        raise ValueError('operation denied')
    name=data[2]
    if len(name)>240 or not re.fullmatch(r'export-[A-Za-z0-9_. -]+-disk[0-9]+\.raw',name):
        raise ValueError('invalid export filename')
    # Resolve every directory without following symlinks. Keep the directory FD open.
    directory=os.open('/',os.O_RDONLY|os.O_DIRECTORY)
    try:
        for component in BASE.strip('/').split('/'):
            nxt=os.open(component,os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW,dir_fd=directory)
            os.close(directory)
            directory=nxt
        # No overwrite, no symlink following, no rbd-controlled output pathname.
        # Mode 0644 lets the existing NFS worker read and convert the raw image.
        fd=os.open(name,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW,0o644,dir_fd=directory)
        with os.fdopen(fd,'wb') as output:
            os.fchmod(output.fileno(),0o644)
            syslog.syslog(syslog.LOG_NOTICE,'cmp-worker export '+data[1]+' '+name)
            result=subprocess.run(PREFIX+['export',data[1],'-'],stdout=output,env=ENV)
        if result.returncode:
            print('Export failed; partial file retained for administrator review.',file=sys.stderr)
        return result.returncode
    finally:
        os.close(directory)
try:
    sys.exit(main())
except Exception as error:
    syslog.syslog(syslog.LOG_WARNING,'cmp-worker denied/failed: '+type(error).__name__)
    sys.exit('Denied or failed: '+type(error).__name__)
PY
cat > "$WORK/sudoers" <<'EOF'
Defaults:cmp-worker env_reset
Defaults:cmp-worker !requiretty
Defaults:cmp-worker secure_path=/usr/sbin:/usr/bin:/sbin:/bin
cmp-worker ALL=(root) NOPASSWD: /usr/local/sbin/cmp-worker-rbd ""
EOF
visudo -cf "$WORK/sudoers"
python3 - "$WORK" <<'PY'
import pathlib,sys
for name in ('gateway','helper'):
    p=pathlib.Path(sys.argv[1])/name
    compile(p.read_text(),str(p),'exec')
PY
# Rebuild only our marked block; retain all other SSH configuration.
python3 - "$SOURCES" "$WORK/sshd_config" <<'PY'
import pathlib,re,sys
p=pathlib.Path('/etc/ssh/sshd_config')
s=p.read_text()
start='# BEGIN CMP-WORKER MANAGED'
end='# END CMP-WORKER MANAGED'
if s.count(start)!=s.count(end) or s.count(start)>1:
    raise SystemExit('Malformed managed SSH block')
s=re.sub(re.escape(start)+r'.*?'+re.escape(end)+r'\n?', '', s, flags=re.S)
denied='*,!'+sys.argv[1].replace(',',',!')
s+='\n'+start+f'''
Match all
Match User cmp-worker
    ForceCommand /usr/local/libexec/cmp-worker-gateway
    AuthenticationMethods password
    PasswordAuthentication yes
    DisableForwarding yes
    PermitTTY no
    PermitTunnel no
    PermitUserRC no
Match User cmp-worker Address {denied}
    DenyUsers cmp-worker
Match all
'''+end+'\n'
pathlib.Path(sys.argv[2]).write_text(s)
PY
sshd -t -f "$WORK/sshd_config"
python3 - "$SOURCES" "$WORK/sshd_config" <<'PY'
import ipaddress, subprocess, sys
networks=[ipaddress.ip_network(v) for v in sys.argv[1].split(',')]
def effective(address):
    result=subprocess.run(['sshd','-T','-f',sys.argv[2],'-C',
        f'user=cmp-worker,addr={address},host=worker,laddr=10.32.10.141,lport=22'],
        check=True,text=True,stdout=subprocess.PIPE)
    return dict(line.split(' ',1) for line in result.stdout.splitlines() if ' ' in line)
expected={'forcecommand':'/usr/local/libexec/cmp-worker-gateway',
          'disableforwarding':'yes','permittty':'no','permittunnel':'no',
          'permituserrc':'no','permituserenvironment':'no',
          'authenticationmethods':'password','passwordauthentication':'yes'}
# PermitUserEnvironment is global-only on the target OpenSSH. Verify its
# effective value without adding an invalid Match directive or changing policy
# for unrelated users.
for network in networks:
    settings=effective(str(network.network_address))
    for key,value in expected.items():
        if settings.get(key)!=value:
            raise SystemExit(f'Existing SSH policy overrides {key}; resolve before installing')
outside=next((a for a in ['203.0.113.254','198.51.100.254','192.0.2.254','1.1.1.1']
              if not any(ipaddress.ip_address(a) in n for n in networks)),None)
if outside is None or 'cmp-worker' not in effective(outside).get('denyusers','').split():
    raise SystemExit('Cannot verify denied-source SSH policy')
PY
# Save the preceding SSH policy; keep recovery information outside the account home.
install -d -o root -g root -m 0700 /etc/cmp-worker
BACKUP=/etc/cmp-worker/sshd_config.before-$(date +%Y%m%d-%H%M%S)
cp -p /etc/ssh/sshd_config "$BACKUP"
# Shared Ceph identity: later nodes retrieve the same identity, with the same caps.
ceph auth get-or-create client.cmp-worker mon 'profile rbd' \
    osd 'profile rbd pool=cinder-volumes' mgr 'profile rbd pool=cinder-volumes' \
    -o "$WORK/ceph.keyring"
install -o root -g root -m 0600 "$WORK/ceph.keyring" /etc/cmp-worker/ceph.keyring
if getent passwd cmp-worker >/dev/null; then
    ACCOUNT_ACTION='EXISTING user retained; configuration reapplied and password reset'
else
    useradd --system --user-group --home-dir /var/lib/cmp-worker --shell /bin/sh cmp-worker
    ACCOUNT_ACTION='CREATED user; configuration installed and password set'
fi
touch /etc/cmp-worker/managed
install -d -o root -g root -m 0755 /var/lib/cmp-worker /usr/local/libexec
install -o root -g root -m 0755 "$WORK/gateway" /usr/local/libexec/cmp-worker-gateway
install -o root -g root -m 0755 "$WORK/helper" /usr/local/sbin/cmp-worker-rbd
install -o root -g root -m 0440 "$WORK/sudoers" /etc/sudoers.d/cmp-worker
# Write through existing inode to preserve SSH config ownership/SELinux attributes.
cat "$WORK/sshd_config" > /etc/ssh/sshd_config
if ! sshd -t || ! systemctl reload sshd; then
    cat "$BACKUP" > /etc/ssh/sshd_config
    systemctl reload sshd || true
    echo "SSH activation failed; previous configuration restored from $BACKUP" >&2
    exit 1
fi
# Enable password login only after restrictive SSH policy is active.
printf 'cmp-worker:%s\n' "$PASSWORD" | chpasswd
printf '\nUsername: cmp-worker\nPassword: %s\n' "$PASSWORD"
echo 'Reuse this password on the other controllers with --apply --reuse-password.'
unset PASSWORD
touch /etc/cmp-worker/managed
printf 'Installed on %s. Previous SSH configuration: %s\n' "$(hostname)" "$BACKUP"
echo 'CMP was NOT changed. Set CUBE_SSH_USER=cmp-worker and reference its password Secret after validating all nodes.'
echo 'Test denied commands first. Validate export/rollback only with disposable test volumes.'
echo 'Export filenames support letters, digits, spaces, underscores, dots and hyphens; other VM-name characters are rejected.'
echo 'Ceph permissions cover the whole cinder-volumes pool; this is not per-tenant authorization.'

report_status
