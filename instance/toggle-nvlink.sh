#!/usr/bin/env bash
set -euo pipefail

CONF_FILE="/etc/modprobe.d/nvidia-nvlink.conf"
ACTION="check"

usage() {
    cat <<EOF
Usage: $(basename "$0") [--check | --apply]

Options:
  --check    Show current NVLink configuration and runtime status (default)
  --apply    Toggle NVLink state (on <-> off) and update initramfs
  -h, --help Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --check)
            ACTION="check"
            shift
            ;;
        --apply)
            ACTION="apply"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Error: Unknown option '$1'" >&2
            usage
            exit 1
            ;;
    esac
done

get_configured_state() {
    if [[ -f "$CONF_FILE" ]] && grep -qE '^\s*options\s+nvidia\s+.*NVreg_NvLinkDisable=1' "$CONF_FILE"; then
        echo "disabled"
    else
        echo "enabled"
    fi
}

check_status() {
    local cfg_state
    cfg_state=$(get_configured_state)

    echo "=== Configured State ($CONF_FILE) ==="
    if [[ "$cfg_state" == "disabled" ]]; then
        echo "Status: DISABLED (NVreg_NvLinkDisable=1)"
    else
        echo "Status: ENABLED (default / NVreg_NvLinkDisable=0)"
    fi

    echo -e "\n=== Active Kernel Parameter ==="
    if [[ -r /proc/driver/nvidia/params ]]; then
        grep -i nvlink /proc/driver/nvidia/params || echo "NvLink parameter not found in /proc/driver/nvidia/params"
    else
        echo "/proc/driver/nvidia/params not readable (NVIDIA driver may not be loaded)"
    fi

    echo -e "\n=== GPU Fabric Status ==="
    if command -v nvidia-smi &>/dev/null; then
        nvidia-smi -q | grep -i -A4 fabric || echo "No fabric info reported"
    else
        echo "nvidia-smi not found"
    fi
}

apply_toggle() {
    if [[ $EUID -ne 0 ]]; then
        echo "Error: --apply requires root privileges. Run with sudo." >&2
        exit 1
    fi

    local current_cfg
    current_cfg=$(get_configured_state)

    if [[ "$current_cfg" == "disabled" ]]; then
        echo "Switching NVLink ON (enabling)..."
        echo "options nvidia NVreg_NvLinkDisable=0" > "$CONF_FILE"
    else
        echo "Switching NVLink OFF (disabling)..."
        echo "options nvidia NVreg_NvLinkDisable=1" > "$CONF_FILE"
    fi

    echo "Updating initramfs..."
    update-initramfs -u

    echo "Done. Reboot required for changes to take effect."
    read -r -p "Reboot now? [y/N]: " reply
    if [[ "$reply" =~ ^[Yy]$ ]]; then
        reboot
    fi
}

case "$ACTION" in
    check) check_status ;;
    apply) apply_toggle ;;
esac