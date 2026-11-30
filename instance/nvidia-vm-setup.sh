#!/usr/bin/env bash
# All-in-one for a GPU passthrough VM on an HGX board: NVIDIA driver (open kernel module), NVLink off,
# nvidia-container-toolkit. See usage().
set -uo pipefail

usage() {
    cat <<'EOF'
Usage: sudo bash nvidia-vm-setup.sh [--check | --yes] [--no-reboot] [--no-toolkit]

  Run INSIDE an Ubuntu 22.04/24.04 VM that has NVIDIA GPUs passed through
  (e.g. B300 on an HGX board: the VM cannot see the NVSwitch).
  No option: check first, list what is missing, ask once [y/N], then do it
  (driver, NVLink off and nvidia-container-toolkit) and ask before rebooting.
    1. Pre-checks: root, Ubuntu, NVIDIA GPU on the PCI bus, apt can reach
       developer.download.nvidia.com (DNS!).
    2. Driver: when nvidia-smi does not work, or the loaded module is not the
       open kernel module (Blackwell needs it): NVIDIA CUDA apt repo
       (cuda-keyring) + linux-headers + nvidia-driver-assistant --install
       --module-flavor open. A working open driver is kept as is.
    3. NVLink off: /etc/modprobe.d/nvidia-nvlink.conf =
       "options nvidia NVreg_NvLinkDisable=1" (same file as toggle-nvlink.sh),
       update-initramfs -u. Without it a passed-through HGX GPU stays at
       "Fabric State: In Progress" and cuInit returns 802.
       nvidia-fabricmanager, if present, is disabled: it cannot work in a VM.
    4. nvidia-container-toolkit (default; --no-toolkit skips): NVIDIA's
       libnvidia-container apt repo + apt install. If Docker is installed:
       nvidia-ctk runtime configure --runtime=docker, restart docker.
       No reboot needed for this step.
    5. Reboot when the driver or NVLink changed (asks; --yes reboots,
       --no-reboot does not).
  After the reboot run --check: NvLinkDisable 1, Fabric N/A, cuInit 0 = PASS.
  Kubernetes GPU node whose GPU Operator installs the toolkit itself
  (toolkit.enabled=true): use --no-toolkit, or deploy the Operator with
  toolkit.enabled=false, so the toolkit is not managed twice.

  --check      Report only, never ask or change anything. Exit 0 when all checks pass.
  --yes        No questions: check, install what is missing, reboot if needed.
  --no-reboot  Never reboot (print the reminder instead).
  --no-toolkit Do not install nvidia-container-toolkit.
Log: /var/log/nvidia-vm-setup.log
Exit: 0 ready / --check passed; 1 error or --check failed; 10 reboot pending.
EOF
}

R=${ROOT:-}                                   # test hook: prefix for file paths
CONF=$R/etc/modprobe.d/nvidia-nvlink.conf
LOG=${LOG_FILE:-/var/log/nvidia-vm-setup.log}
YES=no; REBOOT=ask; CHECK=no; CHANGED=no; TOOLKIT=yes
say() { printf '%s [%-5s] %s\n' "$(date +%H:%M:%S)" "$1" "$2"; }
die() { say ERROR "$*" >&2; exit 1; }

open_module() { grep -q 'Open Kernel Module' "$R/proc/driver/nvidia/version" 2>/dev/null; }
driver_ok() { nvidia-smi >/dev/null 2>&1 && open_module; }
nvlink_conf_off() { grep -qE '^\s*options\s+nvidia\s+.*NVreg_NvLinkDisable=1' "$CONF" 2>/dev/null; }
nvlink_live_off() { grep -qiE '^NvLinkDisable:\s*1' "$R/proc/driver/nvidia/params" 2>/dev/null; }
# A .run-installed driver (nvidia-uninstall present, no nvidia-driver-* package) would fight the apt packages.
runfile_driver() { command -v nvidia-uninstall >/dev/null && ! dpkg -l 'nvidia-driver-*' 2>/dev/null | grep -q '^ii'; }
toolkit_ok() { command -v nvidia-ctk >/dev/null; }
docker_present() { command -v docker >/dev/null; }
docker_nvidia() { grep -q '"nvidia"' "$R/etc/docker/daemon.json" 2>/dev/null; }   # runtime registered by nvidia-ctk
cuinit() { python3 -c "import ctypes; print(ctypes.CDLL('libcuda.so.1').cuInit(0))" 2>/dev/null || echo none; }

# Report; returns 0 when the VM is ready for CUDA.
check() {
  local ok=0 n f c
  n=$(lspci -nn 2>/dev/null | grep -ci 'nvidia')
  say INFO "NVIDIA PCI devices: $n"
  if nvidia-smi >/dev/null 2>&1; then
    say OK "driver $(nvidia-smi --query-gpu=driver_version --format=csv,noheader | head -1), $(nvidia-smi -L | wc -l) GPU(s)"
    if open_module; then say OK "open kernel module loaded"; else say ERROR "proprietary kernel module loaded (Blackwell needs the open one)"; ok=1; fi
  else say ERROR "nvidia-smi not working (driver missing or not loaded)"; ok=1; fi
  if nvlink_conf_off; then say OK "$CONF: NVreg_NvLinkDisable=1"; else say WARN "$CONF does not disable NVLink"; ok=1; fi
  if nvlink_live_off; then say OK "running driver: NvLinkDisable 1"; else say WARN "running driver: NVLink not disabled (reboot pending?)"; ok=1; fi
  f=$(nvidia-smi -q 2>/dev/null | awk '/^ *Fabric$/ {getline; sub(/.*: */, ""); print; exit}')
  [[ -z $f || $f == N/A ]] && say OK "Fabric State ${f:-not reported}" || { say ERROR "Fabric State $f (In Progress = waiting for a Fabric Manager that cannot exist here)"; ok=1; }
  # Toolkit is for containers; CUDA itself works without it, so it does not fail the check.
  if toolkit_ok; then say OK "nvidia-container-toolkit $(nvidia-ctk --version 2>/dev/null | awk '/version/ {print $NF; exit}')"
  else say WARN "nvidia-container-toolkit not installed (containers will not see the GPUs)"; fi
  if docker_present; then
    if docker_nvidia; then say OK "docker: nvidia runtime configured"; else say WARN "docker: nvidia runtime not configured (nvidia-ctk runtime configure --runtime=docker)"; fi
  fi
  c=$(cuinit)
  if [[ $c == 0 ]]; then say OK "cuInit(0) = 0"; else say ERROR "cuInit(0) = $c (802 = fabric not ready: NVLink still on)"; ok=1; fi
  (( ok == 0 )) && say PASS "VM ready for CUDA" || say FAIL "not ready"
  return $ok
}

install_driver() {
  local ver os
  . "$R/etc/os-release" 2>/dev/null; os=${ID:-}; ver=${VERSION_ID:-}
  [[ $os == ubuntu ]] || die "Ubuntu only (found ${os:-unknown})"
  getent hosts developer.download.nvidia.com >/dev/null \
    || die "cannot resolve developer.download.nvidia.com: fix DNS first (e.g. /etc/resolv.conf -> /run/systemd/resolve/stub-resolv.conf)"
  runfile_driver && die "a .run-file driver is installed: remove it with nvidia-uninstall first"
  if command -v mokutil >/dev/null && mokutil --sb-state 2>/dev/null | grep -qi enabled; then
    say WARN "Secure Boot is enabled: the new module may need MOK enrollment at the next boot"
  fi
  say INFO "configuring NVIDIA CUDA repo for ubuntu${ver//./}"
  local tmp deb; tmp=$(mktemp -d) || die "mktemp failed"; deb=$tmp/cuda-keyring.deb   # private dir: no /tmp symlink race
  curl -fsSL -o "$deb" "https://developer.download.nvidia.com/compute/cuda/repos/ubuntu${ver//./}/x86_64/cuda-keyring_1.1-1_all.deb" \
    || die "cannot download cuda-keyring"
  dpkg -i "$deb" >/dev/null || { rm -rf "$tmp"; die "dpkg -i cuda-keyring failed"; }
  rm -rf "$tmp"
  apt-get update -q || die "apt-get update failed"
  DEBIAN_FRONTEND=noninteractive apt-get install -y "linux-headers-$(uname -r)" nvidia-driver-assistant || die "cannot install headers / nvidia-driver-assistant"
  say INFO "installing the recommended driver, open kernel module"
  nvidia-driver-assistant --install --module-flavor open || die "nvidia-driver-assistant failed"
  CHANGED=yes
}

install_toolkit() {
  local key=$R/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg list=$R/etc/apt/sources.list.d/nvidia-container-toolkit.list
  getent hosts nvidia.github.io >/dev/null || die "cannot resolve nvidia.github.io: fix DNS first"
  say INFO "installing nvidia-container-toolkit (NVIDIA libnvidia-container repo)"
  mkdir -p "${key%/*}" "${list%/*}"
  curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey | gpg --dearmor --yes -o "$key" || die "cannot fetch the toolkit repo key"
  echo "deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://nvidia.github.io/libnvidia-container/stable/deb/\$(ARCH) /" > "$list" \
    || die "cannot write $list"
  apt-get update -q || die "apt-get update failed"
  DEBIAN_FRONTEND=noninteractive apt-get install -y nvidia-container-toolkit || die "cannot install nvidia-container-toolkit"
  if docker_present; then
    nvidia-ctk runtime configure --runtime=docker && systemctl restart docker && say INFO "docker: nvidia runtime configured, docker restarted" \
      || say WARN "nvidia-ctk runtime configure --runtime=docker failed"
  fi
}

disable_nvlink() {
  if nvlink_conf_off; then say OK "NVLink already disabled in $CONF"
  else
    mkdir -p "${CONF%/*}"
    echo "options nvidia NVreg_NvLinkDisable=1" > "$CONF" || die "cannot write $CONF"
    say INFO "wrote $CONF"; CHANGED=yes
  fi
  if systemctl list-unit-files nvidia-fabricmanager.service >/dev/null 2>&1 && systemctl is-enabled --quiet nvidia-fabricmanager 2>/dev/null; then
    systemctl disable --now nvidia-fabricmanager && say INFO "nvidia-fabricmanager disabled (no NVSwitch in a VM)"
  fi
  if [[ $CHANGED == yes ]]; then update-initramfs -u >/dev/null || die "update-initramfs failed"; say INFO "initramfs updated"; fi
}

# Ask on the terminal; --yes answers yes, no terminal answers no.
ask() {
  local a
  [[ $YES == yes ]] && return 0
  [[ -t 0 ]] || return 1
  read -rp "$1 [y/N] " a
  [[ $a == [yY]* ]]
}

main() {
  local a plan=() ready=0
  for a; do case $a in
    --check) CHECK=yes ;; --yes|-y) YES=yes ;; --no-reboot) REBOOT=no ;; --no-toolkit) TOOLKIT=no ;;
    -h|--help) usage; return 0 ;; *) usage; return 1 ;;
  esac; done
  [[ $(id -u) == 0 || -n $R ]] || die "run with sudo"
  if [[ $CHECK == yes ]]; then check; return; fi
  exec > >(tee -a "$LOG") 2>&1
  lspci -nn 2>/dev/null | grep -qi nvidia || die "no NVIDIA device on the PCI bus (flavor/passthrough problem, not a driver one)"

  check && ready=1
  driver_ok || plan+=("install the NVIDIA driver (open kernel module) from NVIDIA's apt repo")
  nvlink_conf_off || plan+=("disable NVLink ($CONF) + update-initramfs")
  [[ $TOOLKIT == yes ]] && ! toolkit_ok && plan+=("install nvidia-container-toolkit$(docker_present && echo ' + configure docker')")
  if (( ${#plan[@]} == 0 )); then
    (( ready )) && return 0
    # Everything is configured but not active yet (e.g. NVLink setting waits for a reboot).
    say INFO "nothing to install; the configuration is not active yet"
    nvlink_live_off || { ask "Reboot now to apply it?" && reboot; return 10; }
    return 1
  fi
  echo; say INFO "to do:"; for a in "${plan[@]}"; do say INFO "  - $a"; done
  if ! ask "Proceed?"; then
    [[ -t 0 || $YES == yes ]] || say INFO "not a terminal: re-run with --yes to apply"
    return 1
  fi

  if driver_ok; then say OK "open NVIDIA driver already working: kept"; else install_driver; fi
  disable_nvlink
  if [[ $TOOLKIT == no ]]; then say INFO "nvidia-container-toolkit skipped (--no-toolkit)"
  elif toolkit_ok; then say OK "nvidia-container-toolkit already installed: kept"
  else install_toolkit; fi

  if [[ $CHANGED == no ]]; then check; return; fi
  say INFO "reboot required to load the driver / NVLink setting; afterwards: sudo bash $0 --check"
  if [[ $REBOOT == no ]]; then return 10; fi
  ask "Reboot now?" || return 10
  reboot
}
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
