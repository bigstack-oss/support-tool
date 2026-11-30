#!/usr/bin/env bash
# Create the Ceph dashboard users that Keycloak SSO users need. Ceph authorizes a SAML login
# by a local dashboard user whose name equals the SAML `username`; without one the login fails.
# Creation leaves existing users unchanged; interactive removal deletes selected Ceph users.
#
# Run as root on any control node. Requires: ceph, openssl, mktemp, kubectl (or k3s) and the
# keycloak pod in namespace keycloak. SSO itself (certificates, entity IDs) is set-domain.sh's job.
set -Eeuo pipefail
export LC_ALL=C

usage() {
    cat <<'EOF'
Usage: bash ceph-sso-users.sh [--check|--apply] [options]

Mode:
  (none, on a terminal) interactive: 1. add (Keycloak users, then role) or
                       2. remove (Ceph dashboard users); confirm before changing
  --check              Read-only: list the missing users (default when not on a terminal).
  --apply              Create every missing user with --role.

Options:
  --role ROLE          Role for new users in --check/--apply (default read-only):
                       read-only | block-manager | rgw-manager | cluster-manager |
                       pool-manager | cephfs-manager | administrator ...
                       The interactive picker asks for the role each time.
  --realm NAME         Keycloak realm whose users are synced (default master).
  --exclude REGEX      Skip usernames matching this extended regex
                       (default '^service-account-').
  --max N              --apply refuses to create more than N users (default 50).

Keycloak login: kcadm inside the keycloak pod. KC_USER/KC_PASS env, else admin + the
password in keycloak-admin-password.tfvars, else asks for username and password on the
terminal. The password never appears in argv.

New Ceph users get a random throwaway password; SSO never uses it.
Interactive remove deletes selected Ceph dashboard users only (never admin); Keycloak users remain.

Exit: 0 = done / nothing missing; 1 = stopped or error; 2 = --check found missing users.
EOF
}
die()  { echo "STOP: $*" >&2; exit 1; }
say()  { printf '\n=== %s ===\n' "$*"; }
ok()   { echo "OK: $*"; }
warn() { echo "WARN: $*"; }
tty_ok() { { : </dev/tty; } 2>/dev/null; }

kc_pod="" kcadm="" kc_cfg=/tmp/kc-ceph-sso-$$.cfg
KUBECTL=(kubectl)
KC_PASS_FILE=/etc/cube/cos/terraform/values/keycloak-admin-password.tfvars
cleanup() {
    # kcadm config holds an admin token: remove it from the pod
    [[ -n $kc_pod ]] && "${KUBECTL[@]}" -n keycloak exec "$kc_pod" -- rm -f "$kc_cfg" >/dev/null 2>&1
    return 0
}
trap cleanup EXIT
trap 'echo "STOP: command failed at line $LINENO. Completed user changes are kept." >&2' ERR

mode="" role=read-only realm=master exclude='^service-account-' max=50
while (( $# )); do
    case $1 in
        --check) mode=check ;;
        --apply) mode=apply ;;
        --role) role=${2:?--role needs a value}; shift ;;
        --realm) realm=${2:?--realm needs a value}; shift ;;
        --exclude) exclude=${2:?--exclude needs a value}; shift ;;
        --max) max=${2:?--max needs a value}; shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage; die "Unknown option: $1" ;;
    esac
    shift
done
[[ $role =~ ^[a-z0-9-]+$ && $realm =~ ^[A-Za-z0-9_-]+$ && $max =~ ^[0-9]+$ ]] || die 'Invalid --role/--realm/--max.'
for tool in ceph openssl mktemp; do
    command -v "$tool" >/dev/null || die "Missing command: $tool"
done
command -v kubectl >/dev/null || KUBECTL=(k3s kubectl)
command -v "${KUBECTL[0]}" >/dev/null || die 'Missing command: kubectl or k3s.'
export KUBECONFIG=${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}
(( EUID == 0 )) || die 'Run as root on a controller.'
timeout 30 ceph -s >/dev/null 2>&1 || die 'ceph is not responding.'

# ------------------------------------------------------------------ Keycloak
# kcadm inside the pod against its own http listener: no TLS trust needed, works on
# the legacy jboss image (keycloak-0) and Quarkus (keycloak-keycloakx-0).
kc() { "${KUBECTL[@]}" -n keycloak exec "$kc_pod" -- "$kcadm" "$@" --config "$kc_cfg"; }
kc_login() {  # kc_login USER <<<PASSWORD: password goes over stdin, never into host argv
    "${KUBECTL[@]}" -n keycloak exec -i "$kc_pod" -- bash -c \
        'IFS= read -r p; "$0" config credentials --config "$1" --server http://localhost:8080/auth --realm master --user "$2" --password "$p"' \
        "$kcadm" "$kc_cfg" "$1" >/dev/null 2>&1
}
kc_connect() {  # sets kc_pod, kcadm, logs in once
    local user=${KC_USER:-admin} pw=${KC_PASS:-} u=""
    kc_pod=$("${KUBECTL[@]}" -n keycloak get pods -o name 2>/dev/null | grep -m1 -E '^pod/keycloak(-keycloakx)?-0$' | cut -d/ -f2 || true)
    [[ -n $kc_pod ]] || die 'no keycloak-0 / keycloak-keycloakx-0 pod in namespace keycloak.'
    for kcadm in /opt/jboss/keycloak/bin/kcadm.sh /opt/keycloak/bin/kcadm.sh ""; do
        [[ -n $kcadm ]] || die "no kcadm.sh in pod $kc_pod."
        "${KUBECTL[@]}" -n keycloak exec "$kc_pod" -- test -x "$kcadm" 2>/dev/null && break
    done
    if [[ -z $pw && -r $KC_PASS_FILE ]]; then
        pw=$(sed -nE 's/^[[:space:]]*keycloak_admin_password[[:space:]]*=[[:space:]]*"?([^"]*)"?[[:space:]]*$/\1/p' "$KC_PASS_FILE")
    fi
    if [[ -n $pw ]] && kc_login "$user" <<<"$pw"; then ok "Keycloak login as '$user' ($kc_pod)."; return 0; fi
    tty_ok || die 'Keycloak login failed and there is no terminal to ask: set KC_USER and KC_PASS.'
    read -r -p "Keycloak master-realm admin username [$user]: " u </dev/tty || true
    user=${u:-$user}
    read -r -s -p "Password for $user (hidden): " pw </dev/tty || true
    echo >/dev/tty
    kc_login "$user" <<<"$pw" || die "Keycloak login as '$user' failed."
    ok "Keycloak login as '$user' ($kc_pod)."
}

create_users() {  # create_users ROLE USER... ; never touches existing users
    local r=$1 u pw failed=0; shift
    for u in "$@"; do
        pw=$(mktemp); chmod 600 "$pw"; openssl rand -base64 24 >"$pw"
        if timeout 30 ceph dashboard ac-user-create "$u" -i "$pw" "$r" --force-password --enabled >/dev/null 2>&1; then
            echo "created: $u ($r)"
        else
            echo "FAILED:  $u" >&2; failed=$((failed + 1))
        fi
        rm -f "$pw"
    done
    (( failed == 0 )) || die "$failed user(s) could not be created."
}

remove_users() {
    local u failed=0
    for u in "$@"; do
        if timeout 30 ceph dashboard ac-user-delete "$u"; then
            echo "removed: $u"
        else
            echo "FAILED to remove: $u" >&2; failed=$((failed + 1))
        fi
    done
    (( failed == 0 )) || die "$failed user(s) could not be removed."
}

choose() {  # choose LABEL... : numbered list + ALL from the terminal; sets picked=(0-based indices)
    local i all sel
    picked=()
    for ((i = 1; i <= $#; i++)); do printf '%3d. %s\n' "$i" "${!i}"; done
    all=$(( $# + 1 ))
    printf '%3d. ALL\n' "$all"
    read -r -p 'Select (numbers separated by space or comma): ' sel </dev/tty
    for i in ${sel//,/ }; do
        [[ $i =~ ^[0-9]+$ ]] && (( i >= 1 && i <= all )) || die "Invalid selection: $i"
        if (( i == all )); then picked=($(seq 0 $(( $# - 1 )))); return 0; fi
        picked+=($((i - 1)))
    done
    (( ${#picked[@]} )) || die 'nothing selected.'
}

remove_flow() {  # interactive: list Ceph dashboard users, select, confirm, delete
    local -a users=() del=()
    local u i a
    while IFS= read -r u; do [[ -n $u ]] && users+=("$u"); done <<<"$ceph_users"
    (( ${#users[@]} )) || { echo 'No Ceph dashboard users.'; return 0; }
    echo; echo 'Ceph dashboard users:'
    choose "${users[@]}"
    for i in $(printf '%s\n' "${picked[@]}" | sort -un); do
        u=${users[i]}
        # the platform's own dashboard login; removing it locks out non-SSO access
        if [[ $u == admin ]]; then echo "skipped: admin (platform account)"; continue; fi
        del+=("$u")
    done
    (( ${#del[@]} )) || { echo 'Nothing to remove.'; return 0; }
    echo; echo "Ceph users to remove: ${#del[@]}"
    printf '  %s\n' "${del[@]}"
    echo 'Keycloak users remain; removed users lose Ceph dashboard access until added again.'
    read -r -p 'Remove these Ceph users now? [y/N]: ' a </dev/tty
    [[ $a == [yY] ]] || { echo 'Aborted; nothing changed.'; return 0; }
    remove_users "${del[@]}"
    echo 'User removal done.'
}

main() {
    local m=$mode o=0 page kc_users="" ceph_users u n r a i
    local -a cands=() skipped=() selected=() missing=() present=() labels=() picked=()
    # interactive picker only when no mode was given and a human is at the terminal
    [[ -z $m ]] && { tty_ok && [[ -t 1 ]] && m=pick || m=check; }

    ceph_users=$(timeout 30 ceph dashboard ac-user-show 2>/dev/null) || die 'cannot list Ceph dashboard users.'
    ceph_users=$(grep -o '"[^"]*"' <<<"$ceph_users" | tr -d '"' | sort -u || true)

    if [[ $m == pick ]]; then
        echo; echo 'Action:'
        echo '  1. add     Keycloak users -> Ceph dashboard users (then choose a role)'
        echo '  2. remove  Ceph dashboard users'
        read -r -p 'Choose action [1]: ' a </dev/tty
        case ${a:-1} in
            1) ;;
            2) say 'Remove Ceph dashboard users'; remove_flow; return 0 ;;
            *) die "Invalid action: $a" ;;
        esac
    fi

    say "Add Ceph SSO users (Keycloak realm $realm)"
    kc_connect
    while :; do
        page=$(kc get users -r "$realm" --offset "$o" --limit 100 --fields username,enabled --format csv --noquotes 2>/dev/null) \
            || die "cannot list users of realm $realm."
        [[ -n $page ]] || break
        kc_users+=$(awk -F, '$2 == "true" {print $1}' <<<"$page")$'\n'
        (( $(wc -l <<<"$page") < 100 )) && break
        o=$((o + 100))
    done
    kc_users=$(sed '/^$/d' <<<"$kc_users" | sort -u)
    [[ -n $kc_users ]] || die "Keycloak realm $realm has no enabled users."

    while IFS= read -r u; do
        if [[ ! $u =~ ^[A-Za-z0-9._@+-]+$ ]] || grep -Eq -- "$exclude" <<<"$u"; then skipped+=("$u")
        else cands+=("$u"); fi
    done <<<"$kc_users"
    echo "Keycloak enabled users: $(wc -l <<<"$kc_users" | tr -d ' ')  Ceph users: $(grep -c . <<<"$ceph_users" || true)"
    echo "Skipped (invalid name or excluded): ${#skipped[@]}${skipped[*]:+ -> ${skipped[*]}}"
    (( ${#cands[@]} )) || { echo 'No candidate users.'; return 0; }

    if [[ $m == pick ]]; then
        for u in "${cands[@]}"; do
            a=""; grep -qxF -- "$u" <<<"$ceph_users" && a='  (already in Ceph)'
            labels+=("$u$a")
        done
        echo; echo 'Enabled Keycloak users:'
        choose "${labels[@]}"
        for i in "${picked[@]}"; do selected+=("${cands[i]}"); done
        echo; echo 'Role:'
        echo '  1. administrator (full access)'; echo '  2. read-only'; echo '  3. other (type a Ceph role name)'
        read -r -p 'Choose role [2]: ' r </dev/tty
        case ${r:-2} in
            1) role=administrator ;;
            2) role=read-only ;;
            3) read -r -p 'Ceph role name: ' role </dev/tty
               [[ $role =~ ^[a-z0-9-]+$ ]] || die "Invalid role: $role" ;;
            *) die "Invalid role choice: $r" ;;
        esac
    else
        selected=("${cands[@]}")
    fi
    timeout 30 ceph dashboard ac-role-show "$role" >/dev/null 2>&1 || die "Ceph role not found: $role"

    for u in $(printf '%s\n' "${selected[@]}" | sort -u); do
        if grep -qxF -- "$u" <<<"$ceph_users"; then present+=("$u"); else missing+=("$u"); fi
    done
    echo
    echo "Already in Ceph (left unchanged): ${#present[@]}${present[*]:+ -> ${present[*]}}"
    echo "Missing in Ceph, to create with role '$role': ${#missing[@]}"
    (( ${#missing[@]} )) || { echo 'Nothing to add.'; return 0; }
    printf '  %s\n' "${missing[@]}"

    case $m in
        check) echo 'Check only. Re-run with --apply (or on a terminal without --check) to create them.'
               exit 2 ;;
        apply) (( ${#missing[@]} <= max )) || die "${#missing[@]} users exceed --max $max; raise --max if intended." ;;
        pick)  read -r -p 'Create these Ceph users now? [y/N]: ' a </dev/tty
               [[ $a == [yY] ]] || { echo 'Aborted; nothing changed.'; return 0; } ;;
    esac
    create_users "$role" "${missing[@]}"
    echo 'Users done. They log in through Keycloak SSO; the random Ceph password is never used.'
}

main
