#!/usr/bin/env bash

set -euo pipefail
umask 077

CONFIG_DIR=/etc/ssh/sshd_config.d
MANAGED_CONFIG="$CONFIG_DIR/00-toggle-ssh-pass.conf"

usage() {
    echo "Usage: sudo $0 [--check|-c|--apply|-a]" >&2
    echo "  --check, -c  Validate and report current settings (default)"
    echo "  --apply, -a  Toggle password SSH access and reload SSH"
}

if [[ $EUID -ne 0 ]]; then
    echo "Run this script as root (for example: sudo $0)." >&2
    exit 1
fi

for tool in sshd systemctl awk; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "Required command not found: $tool" >&2
        exit 1
    fi
done

if [[ ! -d $CONFIG_DIR ]]; then
    echo "OpenSSH drop-in directory not found: $CONFIG_DIR" >&2
    exit 1
fi

MODE=${1:---check}
if [[ $# -gt 1 ]] || [[ $MODE != --check && $MODE != -c && $MODE != --apply && $MODE != -a ]]; then
    usage
    exit 2
fi

if [[ -L $MANAGED_CONFIG ]]; then
    echo "Refusing to replace symlink: $MANAGED_CONFIG" >&2
    exit 1
fi
if [[ -e $MANAGED_CONFIG && ! -f $MANAGED_CONFIG ]]; then
    echo "Managed config exists but is not a regular file: $MANAGED_CONFIG" >&2
    exit 1
fi

if ! sshd -t; then
    echo "SSH configuration validation failed." >&2
    exit 1
fi

if ! current_settings=$(sshd -T); then
    echo "Could not read the effective SSH daemon configuration." >&2
    exit 1
fi

get_setting() {
    local key=$1
    awk -v key="$key" '$1 == key { print $2; found=1; exit } END { if (!found) exit 1 }' <<<"$current_settings"
}

if ! current_password=$(get_setting passwordauthentication) ||
   ! current_interactive=$(get_setting kbdinteractiveauthentication); then
    echo "Could not determine effective password authentication settings." >&2
    exit 1
fi

show_status() {
    printf 'PasswordAuthentication: %s\n' "$current_password"
    printf 'KbdInteractiveAuthentication: %s\n' "$current_interactive"
}

if [[ $MODE == --check || $MODE == -c ]]; then
    echo "SSH configuration is valid."
    show_status
    if [[ $current_password == no && $current_interactive == no ]]; then
        echo "Next apply will enable password access."
    else
        echo "Next apply will disable password access."
    fi
    exit 0
fi

if [[ $current_password == no && $current_interactive == no ]]; then
    desired=yes
else
    desired=no
fi

backup_dir=$(mktemp -d "$CONFIG_DIR/.toggle-ssh-pass.XXXXXX")
new_config=$(mktemp "$CONFIG_DIR/.toggle-ssh-pass.conf.XXXXXX")
had_previous=no
if [[ -e $MANAGED_CONFIG ]]; then
    cp -p "$MANAGED_CONFIG" "$backup_dir/previous.conf"
    had_previous=yes
fi

cleanup() {
    rm -f "$new_config"
    rm -rf "$backup_dir"
}
trap cleanup EXIT

restore_config() {
    if [[ $had_previous == yes ]]; then
        cp -p "$backup_dir/previous.conf" "$MANAGED_CONFIG"
    else
        rm -f "$MANAGED_CONFIG"
    fi
}

rollback() {
    local reason=$1
    echo "$reason; restoring the previous SSH settings." >&2
    if restore_config && sshd -t && systemctl reload ssh; then
        echo "Previous SSH settings restored and reloaded." >&2
    else
        echo "ERROR: Could not fully restore/reload SSH. Check $MANAGED_CONFIG and run 'sshd -t'." >&2
    fi
}

cat >"$new_config" <<EOF
# Managed by toggle-ssh-pass.sh
PasswordAuthentication $desired
KbdInteractiveAuthentication $desired
EOF
chmod 0644 "$new_config"
mv -f "$new_config" "$MANAGED_CONFIG"

if ! sshd -t; then
    rollback "SSH configuration validation failed"
    exit 1
fi

if ! effective_settings=$(sshd -T); then
    rollback "Could not verify the effective SSH settings"
    exit 1
fi
effective_password=$(awk '$1 == "passwordauthentication" { print $2; exit }' <<<"$effective_settings")
effective_interactive=$(awk '$1 == "kbdinteractiveauthentication" { print $2; exit }' <<<"$effective_settings")
if [[ $effective_password != "$desired" || $effective_interactive != "$desired" ]]; then
    rollback "Another SSH configuration overrides the requested settings"
    exit 1
fi

if ! systemctl reload ssh; then
    rollback "Could not reload the SSH service"
    exit 1
fi

current_password=$effective_password
current_interactive=$effective_interactive
printf 'SSH password authentication is now %s.\n' "$([[ $desired == yes ]] && echo enabled || echo disabled)"
show_status
if [[ $desired == no ]]; then
    echo "Confirm SSH key access or another recovery method before closing this session."
fi
