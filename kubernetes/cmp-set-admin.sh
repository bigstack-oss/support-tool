#!/usr/bin/env bash
# Usage: bash cmp-set-admin.sh KUBECONFIG [--check]
# Fail-safe: if Secret cmp-portal-keycloak-admin already exists, exits without touching
# Keycloak or deployments. Otherwise every explicit KEYCLOAK_ADMIN_USERNAME (any user) is replaced.
# Requires kubectl and Python 3. Updates live deployments, not Helm release values.
# Overrides: CMP_NAMESPACE, KEYCLOAK_NAMESPACE, KEYCLOAK_SERVICE, KEYCLOAK_PATH.
set +x
set -euo pipefail
[[ $# -ge 1 && $# -le 2 && ( $# -eq 1 || $2 == --check ) ]] || {
    echo "Usage: bash $0 KUBECONFIG [--check]" >&2; exit 2;
}
for command in kubectl python3; do command -v "$command" >/dev/null || { echo "Missing $command" >&2; exit 1; }; done
exec python3 - "$@" <<'PY'
import base64
import json
import os
import secrets
import socket
import string
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

NS = os.getenv('CMP_NAMESPACE', 'cube-portal')
KC_NS = os.getenv('KEYCLOAK_NAMESPACE', 'keycloak')
SERVICE = os.getenv('KEYCLOAK_SERVICE', 'keycloak-http')
PATH = os.getenv('KEYCLOAK_PATH', '/auth').rstrip('/')
SECRET = 'cmp-portal-keycloak-admin'
OWNER = {'app.kubernetes.io/managed-by': 'cmp-set-admin'}
USER, PASS = 'KEYCLOAK_ADMIN_USERNAME', 'KEYCLOAK_ADMIN_PASSWORD'
K = ['kubectl', '--kubeconfig', sys.argv[1], '--request-timeout=30s']
CHECK = '--check' in sys.argv[2:]
forward = None

def log(message):
    print(message, flush=True)

def kube(*args, body=None):
    p = subprocess.run(K + list(args), input=json.dumps(body) if body is not None else None,
                       text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if p.returncode:
        # Kubernetes validation errors can echo Secret manifests; never print raw output.
        raise RuntimeError('kubectl failed: ' + ' '.join(args[:3]) + ' (check access/resource availability)')
    return json.loads(p.stdout) if p.stdout.strip() else None

def resource(kind, name):
    return kube('-n', NS, 'get', kind, name, '--ignore-not-found', '-o', 'json')

def value(env, name):
    entries = [e for e in env if e['name'] == name]
    if len(entries) != 1:
        raise RuntimeError('Expected exactly one explicit ' + name + ' environment entry')
    e = entries[0]
    if 'value' in e:
        return e['value']
    ref = e.get('valueFrom', {})
    for field, kind in [('secretKeyRef', 'secret'), ('configMapKeyRef', 'configmap')]:
        if field in ref:
            r = ref[field]
            obj = resource(kind, r['name'])
            data = obj['data'][r['key']]
            return base64.b64decode(data).decode() if kind == 'secret' else data
    raise RuntimeError('Unsupported environment source for ' + name)

# Disable proxies for the loopback Kubernetes tunnel.
http = urllib.request.build_opener(urllib.request.ProxyHandler({}))

def api(method, path, data=None, token=None, form=False):
    headers = {}
    if token:
        headers['Authorization'] = 'Bearer ' + token
    payload = None
    if data is not None:
        payload = (urllib.parse.urlencode(data) if form else json.dumps(data)).encode()
        headers['Content-Type'] = 'application/x-www-form-urlencoded' if form else 'application/json'
    request = urllib.request.Request(base + path, data=payload, headers=headers, method=method)
    try:
        with http.open(request, timeout=20) as response:
            body = response.read()
            return json.loads(body) if body else None
    except urllib.error.HTTPError as e:
        raise RuntimeError(f'Keycloak {method} {path.split("?")[0]} returned HTTP {e.code}') from None

def login(username, password):
    return api('POST', '/realms/master/protocol/openid-connect/token', {
        'client_id': 'admin-cli', 'grant_type': 'password',
        'username': username, 'password': password}, form=True)['access_token']

try:
    # Fail-safe gate: an existing Secret means a previous (possibly partial) run; never redo it.
    existing = resource('secret', SECRET)
    deployments = kube('-n', NS, 'get', 'deployments', '-o', 'json')['items']
    if existing:
        meta = existing['metadata']
        log(f'Secret {NS}/{SECRET} EXISTS (created {meta.get("creationTimestamp")}, managed-by='
            f'{meta.get("labels", {}).get("app.kubernetes.io/managed-by", "<none>")}).')
        saved = {k: base64.b64decode(v).decode() for k, v in (existing.get('data') or {}).items()}
        # Report-only: show what each container uses now; passwords are compared, never printed.
        for dep in deployments:
            for section in ('containers', 'initContainers'):
                for container in dep['spec']['template']['spec'].get(section, []):
                    env = container.get('env', [])
                    if not any(e['name'] == USER for e in env):
                        continue
                    log(f'{dep["metadata"]["name"]}/{container["name"]}:')
                    for name in (USER, PASS):
                        entry = next((e for e in env if e['name'] == name), None)
                        if entry is None:
                            log(f'  {name}=<unset>')
                            continue
                        source = 'literal' if 'value' in entry else ', '.join(
                            f'{k} {r.get("name")}' for k, r in entry.get('valueFrom', {}).items())
                        try:
                            current = value(env, name)
                        except Exception:
                            current = None
                        state = ('unreadable' if current is None else
                                 'matches Secret' if current == saved.get(name) else 'differs from Secret')
                        shown = '<hidden>' if name == PASS else (current if current is not None else '?')
                        log(f'  {name}={shown} ({source}; {state})')
        log('Fail-safe: nothing changed (no Keycloak user created, no deployment patched).')
        sys.exit(0)
    targets, credentials, groups = [], [], set()
    for dep in deployments:
        for section in ('containers', 'initContainers'):
            for index, container in enumerate(dep['spec']['template']['spec'].get(section, [])):
                env = container.get('env', [])
                if not any(e['name'] == USER for e in env):
                    continue
                username = value(env, USER)
                log(f'{dep["metadata"]["name"]}/{container["name"]}: Keycloak user={username}')
                if any(e['name'] == 'KEYCLOAK_ADMIN_REALM' for e in env):
                    if value(env, 'KEYCLOAK_ADMIN_REALM') != 'master':
                        raise RuntimeError('Only the master admin realm is supported')
                credentials.append((username, value(env, PASS)))
                targets.append((dep, section, index))
                for e in env:
                    if e['name'] == 'KEYCLOAK_ROTATION_EXEMPT_GROUP':
                        group = value(env, e['name'])
                        if group:
                            groups.add(group)
    if not targets:
        log('No explicit Keycloak admin username found; nothing to change.')
        sys.exit(0)
    if CHECK:
        log(f'Check only: {len(targets)} container(s) would switch to Secret {NS}/{SECRET}.')
        sys.exit(0)
    # Targets may carry different credentials; one of them must still be a master admin (tried below).
    username = 'cmp-portal-' + secrets.token_hex(6)
    alphabet = string.ascii_letters + string.digits + '!@#%_-='
    while True:
        password = ''.join(secrets.choice(alphabet) for _ in range(18))
        if all(any(c in chars for c in password) for chars in
               (string.ascii_lowercase, string.ascii_uppercase, string.digits, '!@#%_-=')):
            break
    # Reserve an available loopback port. A collision causes a safe failure before writes.
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        port = sock.getsockname()[1]
    forward = subprocess.Popen(K + ['-n', KC_NS, 'port-forward', '--address=127.0.0.1',
                               'service/' + SERVICE, f'{port}:80'],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    base = f'http://127.0.0.1:{port}' + PATH
    for _ in range(100):
        if forward.poll() is not None:
            raise RuntimeError('Keycloak port-forward failed')
        try:
            with socket.create_connection(('127.0.0.1', port), timeout=0.2):
                break
        except OSError:
            time.sleep(0.1)
    else:
        raise RuntimeError('Timed out opening Keycloak port-forward')
    root = '/admin/realms/master'
    role = None
    # Try 'admin' first, then each other distinct credential, until one can read the admin role.
    for cred in sorted(dict.fromkeys(credentials), key=lambda c: c[0] != 'admin'):
        try:
            token = login(*cred)
            role = api('GET', root + '/roles/admin', token=token)
            break
        except RuntimeError:
            continue
    if role is None:
        raise RuntimeError('No configured credential can administer the Keycloak master realm')
    group_ids = []
    for group in groups:
        found = api('GET', root + '/groups?search=' + urllib.parse.quote(group, safe=''), token=token)
        matches = [g for g in found if g['name'] == group]
        if len(matches) != 1:
            raise RuntimeError('Cannot uniquely resolve rotation exemption group ' + group)
        group_ids.append(matches[0]['id'])
    # Persist before Keycloak creation so a failed run never loses the credentials.
    # `create` (not apply) also fails if another run created the Secret since the gate check.
    kube('-n', NS, 'create', '-f', '-', '-o', 'json', body={
        'apiVersion': 'v1', 'kind': 'Secret', 'type': 'Opaque',
        'metadata': {'name': SECRET, 'namespace': NS, 'labels': OWNER},
        'stringData': {USER: username, PASS: password}})
    # Always create: Keycloak returns 409 on a name clash, so an existing account is never granted admin.
    api('POST', root + '/users', {'username': username, 'enabled': True,
        'requiredActions': [], 'credentials': [{'type': 'password', 'value': password,
                                                'temporary': False}]}, token)
    matches = [u for u in api('GET', root + '/users?exact=true&username=' + username,
                              token=token) if u['username'] == username]
    if len(matches) != 1:
        raise RuntimeError('Cannot uniquely identify the new Keycloak user')
    uid = matches[0]['id']
    api('POST', root + f'/users/{uid}/role-mappings/realm', [role], token)
    for gid in group_ids:
        api('PUT', root + f'/users/{uid}/groups/{gid}', token=token)
    new_token = login(username, password)
    api('GET', root + '/users?max=1', token=new_token)
    log(f'Verified Keycloak administrator {username}; credentials saved in {NS}/{SECRET}.')
    patches = {}
    for dep, section, index in targets:
        name = dep['metadata']['name']
        if name not in patches:
            patches[name] = [{'op': 'test', 'path': '/metadata/resourceVersion',
                              'value': dep['metadata']['resourceVersion']}]
        env = dep['spec']['template']['spec'][section][index]['env']
        updated = [({'name': e['name'], 'valueFrom': {'secretKeyRef': {
                        'name': SECRET, 'key': e['name']}}} if e['name'] in (USER, PASS) else e)
                   for e in env]
        patches[name].append({'op': 'replace',
            'path': f'/spec/template/spec/{section}/{index}/env', 'value': updated})
    for name, patch in patches.items():
        kube('-n', NS, 'patch', 'deployment', name, '--type=json', '--patch-file=/dev/stdin',
             '-o', 'json', body=patch)
        log('Updated deployment ' + name)
    for name in patches:
        subprocess.run(K + ['-n', NS, 'rollout', 'status', 'deployment/' + name,
                           '--timeout=180s'], check=True)
    log('Complete. Helm upgrades can overwrite these live overrides; preserve Secret references in chart configuration.')
except (Exception, KeyboardInterrupt) as error:
    # Never dump response bodies, command input, passwords or tokens.
    message = str(error) if isinstance(error, RuntimeError) else type(error).__name__
    print('ERROR: ' + message + f'. Any saved {NS}/{SECRET} and Keycloak account are retained;'
          ' reruns are refused while that Secret exists, so recover by hand.', file=sys.stderr)
    sys.exit(1)
finally:
    if forward is not None:
        forward.terminate()
        try:
            forward.wait(timeout=5)
        except subprocess.TimeoutExpired:
            forward.kill()
            forward.wait()
PY
