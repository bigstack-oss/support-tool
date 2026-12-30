#!/usr/bin/env bash
# CubeCOS rolling upgrade helper, 3.1.0 (with fixpack 003) -> 3.1.10 -> 3.1.20 -> 3.2.0, for HA clusters.
# One action per section of the upgrade SOP, so nothing has to be pasted into a console.
# Keep it on CephFS (/mnt/cephfs/cos-upgrade/cos-upgrade.sh): every node sees it and it survives the firmware switch.
# Output is plain ASCII because BMC consoles cannot show Chinese.
set -uo pipefail
RELEASE=2026.12.30.40382   # YYYY.MM.DD.<seconds since local midnight>; set when released

CEPHFS=${CEPHFS:-/mnt/cephfs}
HOLD=${HOLD:-$CEPHFS/pkg-hold}          # downloaded packages
UPDATE=${UPDATE:-$CEPHFS/update}        # what the installer reads; /var/update on every node
IMGDIR=${IMGDIR:-$CEPHFS/img}           # downloaded .img files
GLANCE=${GLANCE:-$CEPHFS/glance}        # amphora / manila images
STATE=${STATE:-$CEPHFS/cos-upgrade}     # VM list, collected logs
JOB=${JOB:-$CEPHFS/rolling/job.json}
OPENRC=${OPENRC:-/etc/admin-openrc.sh}
MNT=${MNT:-/mnt/cos-upgrade}            # temporary mount point
POLL=${POLL:-10}
FIXDIR=${FIXDIR:-/var/fixpack}           # where hex_cli looks for fixpacks
KFIX=kernel-7.3.10-1                    # kernel security fixpack, CVE-2026-145930
VMLIST=$STATE/vm-stopped.txt
YES=no
FAILS=0

usage() {
  cat <<'HELP'
Usage: cos-upgrade.sh --ACTION [ARG] [--yes]        VER is 3.1.10, 3.1.20 or 3.2.0

SOP   Action                    Changes?  What it does
2.2   --nodes                   no        list the nodes found and which control holds the VIP
2.3   --precheck                no        3.1.0 + fixpack 003, kernel, modules, nova limit, time sync
2.4   --extract-qcow2 FILE      files     copy CUBE_*.img / CUBE_*.pkg out of a qcow2 disk image
2.4   --check-md5               no        compare the downloaded .pkg / .img with their .md5 files
2.4   --extract-img VER|all     files     copy the split .pkg files out of the .img
2.4   --check-pkg               no        test every archive inside the packages
2.5   --health                  no        cluster check, Ceph, Pacemaker, nova, CephFS
3.1   --stage VER               files     put the package of VER into /var/update
3.2   --set-virtqemud           YES       raise the virtqemud limits, one node at a time
3.3   --dryrun                  no        show the upgrade plan
3.4   --start VER               YES       check that everything is ready, then start the rolling upgrade
3.4   --ready VER               no        only the checks of --start
3.5   --status | --watch        no        progress, once or until Ctrl-C (Ctrl-C does not stop the upgrade)
3.6   --continue                YES       resume a paused upgrade; refuses while an OSD is down
3.7   --abort                   YES       cancel; only before the first node has rebooted
3.8   --verify VER              no        check the cluster after VER (also covers SOP 5.2 and 6.2)
4.2   --mariadb-check           no        which control nodes still need mariadb-upgrade
4.2   --mariadb-finalize        YES       backup, then mariadb-upgrade one control at a time (3.1.10, 3.1.20)
4.3   --fix-placement           YES       placement buffer-size + nova-compute restart (3.1.10 only)
6.2   --fix-pool                YES       default.rgw.buckets.non-ec to 3 replicas
6.3   --import-images           YES       archive the old amphora / manila images, import the epoxy ones
6.5   --lb-list                 no        list the load balancers
6.5   --lb-failover ID|all      YES       rebuild the amphora with the new image, one LB at a time
6.6   --kernel-install          YES       install the kernel security fixpack on the nodes that lack it (3.2.0 only)
6.6   --kernel-reboot           YES       rolling restart of the nodes that do not run the new kernel yet
6.6   --kernel-verify           no        every node runs the new kernel, then the checks of --health
7.2   --restart-nova NODE       YES       restart nova-compute on one node
7.2   --vm-reset-stop ID        YES       VM stuck in powering-off: reset the state and stop it again
7.2   --enable-cinder           YES       re-enable a "Stopped (disabled)" cinder-volume
7.3   --collect                 files     save status output for Bigstack support
8.1   --check-keycloak          no        running Keycloak version against the shipped one
8.2   --check-csi               no        Ceph storage of the platform K3s
App.  --vm-stop                 YES       save the list of running VMs and stop them (not amphora / manila service VMs)
App.  --vm-start                YES       start the VMs that --vm-stop stopped, K8s masters first
      --version | --help

Order for each hop:  --health  --stage VER  --set-virtqemud  --dryrun  --start VER  --watch
After 3.1.10:        --mariadb-finalize  --fix-placement  --verify 3.1.10
After 3.1.20:        --mariadb-finalize  --verify 3.1.20
After 3.2.0:         --verify 3.2.0  --import-images  --vm-start  --lb-failover all
                     --kernel-install  --set-virtqemud  --kernel-reboot  --watch  --kernel-verify
                     --check-keycloak  --check-csi

Run as root on a control node. Actions marked YES ask first; --yes skips the question.
Exit code 0 = every check passed, 1 = at least one BAD line or an error.
Settings (environment): NODES_CTRL, NODES_COMPUTE, NODES_ALL replace the detected node lists;
BACKUP_DIR (default /store, else /root) receives the MariaDB backup;
MASTER_RE (default "master") is the name pattern of VMs that stop last and start first.
HELP
}

die() { echo "ERROR: $*" >&2; exit 1; }
ok() { echo "  OK    $*"; }
warn() { echo "  WARN  $*"; }
bad() { echo "  BAD   $*"; FAILS=$((FAILS + 1)); }
title() { echo; echo "== $*"; }
# check TEXT GOT WANT
check() { if [[ $2 == "$3" ]]; then ok "$1: $2"; else bad "$1: '$2' (expected '$3')"; fi; }
confirm() {
  local a
  [[ $YES == yes ]] && return 0
  printf '%s\nType yes to continue: ' "$*"
  read -r a || a=
  [[ $a == yes ]] || die 'Cancelled, nothing was changed.'
}
on() { local n=$1; shift; ssh -n -o BatchMode=yes -o ConnectTimeout=10 "$n" "$@"; }
rc_env() { [[ -r $OPENRC ]] || die "$OPENRC not found: run this on a control node."; set +u; . "$OPENRC"; set -u; }

load_nodes() {
  CTRL=${NODES_CTRL:-$(cubectl node list -r control -j 2>/dev/null | jq -r '.[].hostname' | xargs)}
  COMPUTE=${NODES_COMPUTE:-$(cubectl node list -r compute -j 2>/dev/null | jq -r '.[].hostname' | xargs)}
  ALL=${NODES_ALL:-$(cubectl node list -j 2>/dev/null | jq -r '.[].hostname' | xargs)}
  [[ -n $CTRL && -n $COMPUTE && -n $ALL ]] || die 'Could not list the nodes with cubectl. Set NODES_CTRL, NODES_COMPUTE and NODES_ALL.'
}
valid_ver() { case "${1:-}" in 3.1.10 | 3.1.20 | 3.2.0) ;; *) die "Version must be 3.1.10, 3.1.20 or 3.2.0, not '${1:-}'." ;; esac; }
previous() { case "$1" in 3.1.10) echo 3.1.0 ;; 3.1.20) echo 3.1.10 ;; 3.2.0) echo 3.1.20 ;; esac; }
job_state() { if [[ -s $JOB ]]; then jq -r '.state // "unknown"' "$JOB" 2>/dev/null || echo unreadable; else echo none; fi; }
no_running_roll() { local s; s=$(job_state); [[ $s != running ]] || die 'An upgrade is running. Wait until it is done or paused.'; }
node_version() { on "$1" 'grep sys.product.version /etc/settings.sys' 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1; }
is_split() { [[ $1 =~ _[0-9]{1,2}\.pkg$ ]]; }
# Newest commit on / that names version $2; the k3s upgrade and fixpacks add their own commits on top of it.
git_record() { on "$1" 'git -C / log -20 --format=%s' 2>/dev/null | grep -m1 -F "$2"; }
# Release name without suffix: CUBE_3.1.10_<date>_<commit>
base_of() { basename "$1" | sed -E 's/\.(pkg|img)$//; s/_[0-9]{1,2}$//'; }
parts_expected() {
  case "$1" in
    CUBE_3.1.10_20261021-1028_556e5c33 | CUBE_3.1.20_20261014-0841_7462e394) echo 10 ;;
    CUBE_3.2.0_20261124-1641_56587769) echo 11 ;;
  esac
}
count_parts() { local f n=0; for f in "$1/$2"_*.pkg; do [[ -s $f ]] && is_split "$f" && n=$((n + 1)); done; echo "$n"; }
# One release name for version $1 among the .$3 files of directory $2.
find_base() {
  local f list
  list=$(for f in "$2/CUBE_$1"_*."$3"; do [[ -e $f && $f != *_pxeserver.img ]] && base_of "$f"; done | sort -u)
  [[ -n $list ]] || die "No CUBE_$1_*.$3 in $2."
  [[ $(wc -l <<< "$list") -eq 1 ]] || die "More than one $1 build in $2, keep only one: $(xargs <<< "$list")"
  echo "$list"
}
# All parts there? Known builds are checked by count, others by gaps in the numbering.
parts_complete() {
  local dir=$1 b=$2 n want i
  n=$(count_parts "$dir" "$b"); want=$(parts_expected "$b")
  ((n > 0)) || return 1
  [[ -z $want || $n -eq $want ]] || { echo "$b: $n split files in $dir, expected $want" >&2; return 1; }
  for ((i = 0; i < n; i++)); do [[ -s $dir/${b}_$i.pkg ]] || { echo "missing $dir/${b}_$i.pkg" >&2; return 1; }; done
}

# ---------------------------------------------------------------- 2. preparation
do_nodes() {
  load_nodes
  echo "control : $CTRL"; echo "compute : $COMPUTE"; echo "all     : $ALL"
  echo 'VIP     :'; pcs status 2>/dev/null | grep -iE '[^a-z]vip[^a-z]' || echo '  not found in pcs status'
}

do_precheck() {
  local n out k mods first='' v
  load_nodes
  for n in $ALL; do
    title "$n"
    on "$n" true || { bad 'cannot log in with ssh'; continue; }
    check 'CubeCOS version' "$(node_version "$n")" 3.1.0
    out=$(on "$n" 'hex_cli -c cluster -c rolling_update status' 2>&1)
    if [[ $out == *'Unknown command'* ]]; then bad 'fixpack 003: rolling_update is missing. Do not start the upgrade.'; else ok 'fixpack 003: rolling_update is available'; fi
    on "$n" 'hex_cli -c fixpack -c history' 2>/dev/null | grep -q 'v3.1.0-003' || warn 'v3.1.0-003 is not in the fixpack history of this node'
    k=$(on "$n" 'uname -r'); mods=$(on "$n" 'find /lib/modules/$(uname -r) -name "*.ko*" | wc -l' | xargs)
    [[ -n $first ]] || first="$k / $mods modules"
    check 'kernel' "$k / $mods modules" "$first"
    v=$(on "$n" 'chronyc tracking' 2>/dev/null)
    if grep -q 'Leap status.*Normal' <<< "$v"; then ok 'time is synchronised'; else bad 'time is not synchronised'; fi
    grep -q 7F7F0101 <<< "$v" && warn 'uses its own clock as the time source'
  done
  title 'nova live migration limit'
  for n in $COMPUTE; do
    check "$n max_concurrent_live_migrations" "$(on "$n" 'grep -E "^max_concurrent_live_migrations" /etc/nova/nova.conf' | cut -d= -f2 | xargs)" 3
  done
}

NBD=
cleanup_mount() {
  if mountpoint -q "$MNT" 2>/dev/null; then umount "$MNT"; fi
  if [[ -n $NBD ]]; then qemu-nbd --disconnect "$NBD" >/dev/null; NBD=; fi
}
# Copy $1 into directory $2 and compare; an identical file is left alone.
copy_file() {
  local dst=$2/$(basename "$1")
  if [[ -e $dst ]] && cmp -s "$1" "$dst"; then ok "already there: $dst"; return 0; fi
  cp "$1" "$dst.part" && cmp -s "$1" "$dst.part" && mv "$dst.part" "$dst" && ok "copied: $dst" || { rm -f "$dst.part"; bad "copy failed: $dst"; return 1; }
}

do_extract_qcow2() {
  local file=${1:-} d p f found=0
  [[ -f $file ]] || die "File not found: '$file'"
  mkdir -p "$HOLD" "$IMGDIR" "$MNT" || die 'Cannot create the target directories.'
  modprobe nbd max_part=8 || die 'Cannot load the nbd module.'
  for d in /sys/block/nbd*; do if [[ $(cat "$d/size") == 0 && ! -e $d/pid ]]; then NBD=/dev/$(basename "$d"); break; fi; done
  [[ -n $NBD ]] || die 'No free /dev/nbd device.'
  trap cleanup_mount EXIT
  qemu-nbd --read-only --connect="$NBD" "$file" || { NBD=; die "Cannot connect $file."; }
  sleep 3
  for p in "$NBD"p* "$NBD"; do
    [[ -b $p ]] && mount -o ro "$p" "$MNT" 2>/dev/null || continue
    while read -r f; do
      found=$((found + 1))
      case "$f" in *.img | *.img.md5) copy_file "$f" "$IMGDIR" ;; *) copy_file "$f" "$HOLD" ;; esac
    done < <(find "$MNT" -type f \( -name 'CUBE_*.img' -o -name 'CUBE_*.img.md5' -o -name 'CUBE_*.pkg' -o -name 'CUBE_*.pkg.md5' \))
    umount "$MNT"
  done
  sync
  ((found)) || die "No CUBE_*.img or CUBE_*.pkg in $file."
}

do_check_md5() {
  local f d want got seen=0
  for d in "$HOLD" "$IMGDIR"; do
    for f in "$d"/CUBE_*.pkg "$d"/CUBE_*.img; do
      [[ -s $f ]] || continue
      seen=1
      if [[ ! -f $f.md5 ]]; then is_split "$f" || warn "no .md5 file for $f"; continue; fi
      want=$(cut -d' ' -f1 "$f.md5" | head -1); got=$(md5sum < "$f" | cut -d' ' -f1)
      check "$(basename "$f")" "$got" "$want"
    done
  done
  ((seen)) || die "No CUBE_*.pkg or CUBE_*.img in $HOLD or $IMGDIR."
}

extract_one() {
  local ver=$1 b img off f
  b=$(find_base "$ver" "$IMGDIR" img) || exit 1
  img=$IMGDIR/$b.img
  title "$img"
  off=$(sfdisk -J "$img" 2>/dev/null | jq -r '.partitiontable.partitions[0].start // empty' 2>/dev/null)
  mount -t vfat -o "ro,loop,offset=$((${off:-63} * 512))" "$img" "$MNT" || die "Cannot mount the first partition of $img."
  for f in "$MNT/$b"_*.pkg; do [[ -e $f ]] || die "No split .pkg files in $img."; copy_file "$f" "$HOLD"; done
  umount "$MNT"
  if parts_complete "$HOLD" "$b"; then ok "$(count_parts "$HOLD" "$b") split files"; else bad "$b is incomplete"; fi
}
do_extract_img() {
  local v list=${1:-}
  if [[ $list == all ]]; then list='3.1.10 3.1.20 3.2.0'; else valid_ver "$list"; fi
  mkdir -p "$HOLD" "$MNT" || die 'Cannot create the target directories.'
  trap cleanup_mount EXIT
  for v in $list; do extract_one "$v"; done
  sync
}

do_check_pkg() {
  local p f files seen=0
  for p in "$HOLD"/CUBE_*.pkg; do
    [[ -s $p ]] || continue
    seen=1; files='rootfs.cgz initramfs.cgz'
    if is_split "$p" && [[ $p != *_0.pkg ]]; then files=rootfs.cgz; fi
    for f in $files; do
      if debugfs -R "cat /$f" "$p" 2>/dev/null | gzip -t 2>/dev/null; then ok "$(basename "$p") $f"; else bad "$(basename "$p") $f is damaged"; fi
    done
  done
  ((seen)) || die "No CUBE_*.pkg in $HOLD."
}

# ---------------------------------------------------------------- health
ceph_check() {
  local j n up in unclean st other
  j=$(ceph status -f json 2>/dev/null) || { bad 'ceph status failed'; return; }
  read -r n up in <<< "$(jq -r '"\(.osdmap.num_osds) \(.osdmap.num_up_osds) \(.osdmap.num_in_osds)"' <<< "$j")"
  if [[ $n == "$up" && $n == "$in" && ${n:-0} != 0 ]]; then ok "Ceph OSD: $up up, $in in, of $n"; else bad "Ceph OSD: $up up, $in in, of $n"; fi
  unclean=$(jq -r '[.pgmap.pgs_by_state[]? | select(.state_name | startswith("active+clean") | not) | .count] | add // 0' <<< "$j")
  check 'Ceph PGs not active+clean' "$unclean" 0
  st=$(jq -r .health.status <<< "$j")
  other=$(jq -r '[.health.checks // {} | keys[] | select(startswith("AUTH_INSECURE") | not)] | join(" ")' <<< "$j")
  if [[ $st == HEALTH_OK ]]; then ok 'Ceph HEALTH_OK'
  elif [[ -z $other ]]; then warn "Ceph $st: only AUTH_INSECURE_* (old key type). Goes away by itself about 3 hours after the 3.2.0 upgrade."
  else warn "Ceph $st: $other"; fi
}
nova_check() {
  local out n line
  out=$(openstack compute service list --service nova-compute -f value -c Host -c Status -c State) || { bad 'cannot list nova-compute'; return; }
  for n in $COMPUTE; do
    line=$(awk -v h="$n" '$1 == h {print $2, $3}' <<< "$out")
    check "nova-compute $n" "$line" 'enabled up'
  done
}
pcs_check() {
  local s
  s=$(pcs status 2>/dev/null) || { bad 'pcs status failed'; return; }
  if grep -qE '(Remote)?OFFLINE:' <<< "$s"; then bad "Pacemaker: $(grep -E 'OFFLINE:' <<< "$s" | xargs)"; else ok 'Pacemaker: no node offline'; fi
  if grep 'cinder-volume' <<< "$s" | grep -q Started; then ok 'cinder-volume Started'; else bad "cinder-volume: $(grep cinder-volume <<< "$s" | xargs)"; fi
}

do_health() {
  local out n
  load_nodes; rc_env
  title 'cluster check'
  out=$(hex_cli -c cluster -c check 2>&1); echo "$out"
  if grep -qw NG <<< "$out"; then bad 'cluster check has NG items. Right after an upgrade, wait a few minutes and run it again.'; else ok 'cluster check'; fi
  title 'Ceph'; ceph_check
  title 'Pacemaker'; pcs_check
  title 'nova-compute'; nova_check
  title 'CephFS and free space'
  for n in $ALL; do
    if on "$n" 'mountpoint -q /mnt/cephfs'; then ok "$n $(on "$n" 'df -h / | tail -1' | awk '{print "free on /: " $4}')"; else bad "$n: /mnt/cephfs is not mounted"; fi
  done
  title 'VMs'
  out=$(openstack server list --all-projects -f value -c Status -c Name) || { bad 'cannot list the VMs'; return; }
  echo "$out" | awk '{print "  " $0}'
  if grep -qw ERROR <<< "$out"; then bad 'a VM is in ERROR'; else ok 'no VM in ERROR'; fi
}

# ---------------------------------------------------------------- 3. every hop
do_stage() {
  local ver=${1:-} b full old f n
  valid_ver "$ver"; load_nodes; no_running_roll
  b=$(find_base "$ver" "$HOLD" pkg) || exit 1
  if [[ -s $HOLD/$b.pkg ]]; then full=yes; else full=no; parts_complete "$HOLD" "$b" || die "$b is incomplete in $HOLD."; fi
  mkdir -p "$UPDATE" || die "Cannot create $UPDATE."
  # The installer loads every file whose name starts with the release: never leave both forms, move the other one away.
  old=$HOLD/replaced-$(date +%Y%m%d%H%M%S)
  for f in "$UPDATE"/CUBE_"$ver"_*.pkg; do
    [[ -e $f ]] || continue
    if [[ $(base_of "$f") == "$b" ]]; then
      if [[ $full == yes ]]; then is_split "$f" || continue; else { is_split "$f" || [[ ! -s $f ]]; } && continue; fi
    fi
    mkdir -p "$old" && mv "$f" "$old/" && warn "moved $(basename "$f") to $old" || die "Cannot move $f away."
  done
  if [[ $full == yes ]]; then
    copy_file "$HOLD/$b.pkg" "$UPDATE"
  else
    for f in "$HOLD/$b"_*.pkg; do is_split "$f" && copy_file "$f" "$UPDATE"; done
    : > "$UPDATE/$b.pkg"   # the empty marker lets rolling_update find the name; the installer skips it and loads the parts
  fi
  sync
  ((FAILS == 0)) || die 'Copy failed.'
  staged_check "$ver"
}
staged_check() {
  local ver=$1 b n want
  b=$(find_base "$ver" "$UPDATE" pkg) || { FAILS=$((FAILS + 1)); return; }
  want=1
  if [[ ! -e $UPDATE/$b.pkg ]]; then bad "$b.pkg (the full name) is missing in $UPDATE"; fi
  if [[ ! -s $UPDATE/$b.pkg ]]; then
    if parts_complete "$UPDATE" "$b"; then want=$(($(count_parts "$UPDATE" "$b") + 1)); else bad "$b is incomplete in $UPDATE"; fi
  elif (($(count_parts "$UPDATE" "$b"))); then bad 'full and split packages are both in /var/update'; fi
  for n in $ALL; do check "$n files in /var/update" "$(on "$n" "ls /var/update/$b*.pkg 2>/dev/null | wc -l" | xargs)" "$want"; done
}

virtqemud_state() { on "$1" 'grep -E "^max_(client_requests|workers)" /etc/libvirt/virtqemud.conf | tr -d " " | sort | xargs'; }
VQ_WANT='max_client_requests=20 max_workers=40'
wait_nova() {
  local n=$1 i s=
  for ((i = 0; i < 18; i++)); do
    sleep "$POLL"
    s=$(openstack compute service list --service nova-compute --host "$n" -f value -c Status -c State)
    [[ $s == 'enabled up' ]] && { ok "$n nova-compute enabled up"; return 0; }
  done
  bad "$n nova-compute is '$s' after $((18 * POLL)) seconds"; return 1
}
do_set_virtqemud() {
  local n
  load_nodes; rc_env; no_running_roll
  confirm "Raise the virtqemud limits and restart virtqemud on: $COMPUTE. Running VMs are not affected."
  for n in $COMPUTE; do
    title "$n"
    if [[ $(virtqemud_state "$n") == "$VQ_WANT" ]]; then ok 'already set'; continue; fi
    on "$n" 'F=/etc/libvirt/virtqemud.conf
      cp -a $F /root/virtqemud.conf.bak-$(date +%Y%m%d%H%M%S) &&
      sed -i -E "/^(max_client_requests|max_workers)[ =]/d" $F &&
      printf "\nmax_client_requests = 20\nmax_workers = 40\n" >> $F &&
      systemctl restart virtqemud && systemctl is-active --quiet virtqemud' || die "virtqemud on $n could not be changed or restarted."
    check 'limits' "$(virtqemud_state "$n")" "$VQ_WANT"
    wait_nova "$n" || die 'Stopped here; the remaining nodes were not changed.'
  done
}

do_dryrun() { hex_cli -c cluster -c rolling_update dryrun; }
mariadb_pending() { on "$1" '[ -e /var/lib/_mysql ] && echo pending || echo done'; }
rabbit_disabled() { on "$1" 'o=$(rabbitmqctl -q list_feature_flags name state) && echo "$o" | grep -c disabled'; }

ready_checks() {
  local ver=$1 prev n s v
  prev=$(previous "$ver")
  title "Ready for $ver?"
  s=$(job_state)
  case "$s" in none | done | aborted | cancelled) ok "no upgrade in progress ($s)" ;; *) bad "previous upgrade job is '$s'" ;; esac
  for n in $ALL; do check "$n version" "$(node_version "$n")" "$prev"; done
  staged_check "$ver"
  for n in $COMPUTE; do check "$n virtqemud" "$(virtqemud_state "$n")" "$VQ_WANT"; done
  ceph_check; pcs_check; nova_check
  if [[ $ver == 3.1.10 ]]; then
    for n in $ALL; do
      if [[ $(on "$n" 'hex_cli -c cluster -c rolling_update status' 2>&1) == *'Unknown command'* ]]; then bad "$n: fixpack 003 is missing"; else ok "$n: fixpack 003"; fi
    done
    return
  fi
  for n in $CTRL; do
    check "$n MariaDB finalize" "$(mariadb_pending "$n")" done
    check "$n RabbitMQ disabled flags" "$(rabbit_disabled "$n")" 0
    [[ $ver == 3.1.20 ]] && check "$n placement buffer-size" "$(on "$n" 'grep "^buffer-size" /etc/placement/placement-uwsgi.ini' | cut -d= -f2 | xargs)" 65535
  done
  for n in $ALL; do
    v=$(on "$n" 'git -C / log -1 --format=%s' 2>/dev/null)
    if [[ -z $v ]]; then bad "$n: / has no git record. Wait a few minutes; if it stays, contact Bigstack."
    elif [[ $v == *"$prev"* ]]; then ok "$n git record: $v"; else warn "$n git record: $v (does not name $prev)"; fi
  done
}
do_ready() { valid_ver "${1:-}"; load_nodes; rc_env; ready_checks "$1"; }
do_start() {
  local ver=${1:-} b
  valid_ver "$ver"; load_nodes; rc_env; ready_checks "$ver"
  ((FAILS == 0)) || die "$FAILS check(s) failed. The upgrade was not started."
  b=$(find_base "$ver" "$UPDATE" pkg) || exit 1
  echo; echo "Starting the upgrade to $b. Every node will reboot, the VIP holder first."
  echo 'Follow it from another control node with --watch. The next prompt comes from CubeCOS.'
  cd / || exit 1
  hex_cli -c cluster -c rolling_update "$b.pkg"
}
do_status() { hex_cli -c cluster -c rolling_update status; }
do_watch() { hex_cli -c cluster -c rolling_update status_watch; }
do_continue() {
  check 'upgrade state' "$(job_state)" paused
  ceph_check
  ((FAILS == 0)) || die 'Not resumed. Every OSD must be up and every PG clean first.'
  do_status
  confirm 'Has the cause of the pause been fixed? The upgrade will go on with the next reboot.'
  hex_cli -c cluster -c rolling_update continue
}
do_abort() {
  local n v first=
  load_nodes; do_status
  for n in $ALL; do
    v=$(node_version "$n"); [[ -n $v ]] || die "Cannot read the version of $n; it may be rebooting. Not aborted."
    [[ -n $first ]] || first=$v
    [[ $v == "$first" ]] || die "Some nodes already run a new version ($n: $v, others: $first). Do not abort; contact Bigstack."
  done
  confirm "All nodes still run $first. Cancel the upgrade?"
  hex_cli -c cluster -c rolling_update abort
}

do_verify() {
  local ver=${1:-} n v k first= size c rel
  valid_ver "$ver"; do_health
  title "Version $ver"
  check 'upgrade state' "$(job_state)" done
  for n in $ALL; do
    check "$n version" "$(node_version "$n")" "$ver"
    k=$(on "$n" 'uname -r'); [[ -n $first ]] || first=$k
    check "$n kernel" "$k" "$first"
    v=$(git_record "$n" "$ver")
    if [[ -n $v ]]; then ok "$n git record: $v"; else bad "$n: no git record of $ver. The last node needs a few minutes; if it stays, contact Bigstack before the next hop."; fi
  done
  title 'MariaDB and RabbitMQ'
  size=$(mysql -N -e "show status like 'wsrep_cluster_size'" | awk '{print $2}')
  check 'MariaDB cluster size' "$size" "$(wc -w <<< "$CTRL" | xargs)"
  for n in $CTRL; do
    check "$n MariaDB finalize" "$(mariadb_pending "$n")" done
    check "$n RabbitMQ disabled flags" "$(rabbit_disabled "$n")" 0
  done
  title 'nova-compute errors in the last 5 minutes'
  for n in $COMPUTE; do
    c=$(on "$n" 'awk -v c="$(date -d "-5 min" "+%F %T")" "(\$1 \" \" \$2) >= c" /var/log/nova/nova-compute.log | grep -cE "ResourceProviderSyncFailed|Got 502"')
    check "$n placement errors" "$c" 0
  done
  title 'Ceph release'
  check 'Ceph versions running' "$(ceph versions -f json | jq -r '.overall | length')" 1
  ceph versions -f json | jq -r '.overall | keys[]' | sed 's/^/        /'
  case "$ver" in 3.1.10) rel=quincy ;; 3.1.20) rel=reef ;; 3.2.0) rel=squid ;; esac
  check 'require_osd_release' "$(ceph osd dump -f json | jq -r .require_osd_release)" "$rel"
  if [[ $ver == 3.1.20 ]]; then
    title 'OVN'
    for n in $CTRL; do
      v=$(on "$n" 'rpm -qa | grep "ovn.*central"' | xargs)
      if [[ $v == *24.03* ]]; then ok "$n $v"; else bad "$n '$v' (expected 24.03)"; fi
    done
  elif [[ $ver == 3.2.0 ]]; then
    title 'K3s'
    while read -r n _ _ _ v; do [[ -n $n ]] && check "$n K3s" "${v%%+*}" v1.32.13; done < <(k3s kubectl get nodes --no-headers)
    v=$(k3s kubectl get nodes --no-headers | awk '$2 != "Ready"'; k3s kubectl get pods -A --no-headers | grep -vE 'Running|Completed')
    if [[ -z $v ]]; then ok 'all nodes Ready, all pods running'; else bad 'not ready:'; echo "$v"; fi
  fi
}

# ---------------------------------------------------------------- 4. after 3.1.10 / 3.1.20
do_mariadb_check() { local n; load_nodes; for n in $CTRL; do check "$n MariaDB finalize" "$(mariadb_pending "$n")" done; done; }
do_mariadb_finalize() {
  local n todo= dir=${BACKUP_DIR:-} f i s
  load_nodes; no_running_roll
  for n in $CTRL; do
    s=$(mariadb_pending "$n"); case "$s" in pending) todo="$todo $n" ;; done) ok "$n already done" ;; *) die "Cannot check $n." ;; esac
  done
  [[ -n $todo ]] || return 0
  confirm "Back up all databases, then run mariadb-upgrade on:$todo (one at a time)."
  [[ -n $dir ]] || { if [[ -d /store ]]; then dir=/store; else dir=/root; fi; }
  f=$dir/mysql-before-finalize-$(date +%Y%m%d%H%M%S).sql
  (umask 077; mysqldump --all-databases --single-transaction > "$f") && tail -1 "$f" | grep -q 'Dump completed' || die "Backup failed: $f. Nothing was upgraded."
  ok "backup: $f"
  for n in $todo; do
    title "$n"
    on "$n" 'hex_sdk os_mariadb_version_uniform && [ -e /var/lib/_mysql ] && /usr/bin/mariadb-upgrade -u root --skip-write-binlog && rm -rf /var/lib/_mysql' \
      || die "mariadb-upgrade failed on $n. Stopped; the remaining nodes were not touched."
    s=
    for ((i = 0; i < 12; i++)); do
      s=$(on "$n" "mysql -N -e \"show status like 'wsrep_local_state_comment'\"" | awk '{print $2}')
      [[ $s == Synced ]] && break
      sleep "$POLL"
    done
    [[ $s == Synced ]] || die "$n is '$s', not Synced. Stopped; the remaining nodes were not touched."
    ok "$n finalized, Synced"
  done
}

do_fix_placement() {
  local n i rows=
  load_nodes; rc_env; no_running_roll
  n=${CTRL%% *}; check "$n version" "$(node_version "$n")" 3.1.10
  ((FAILS == 0)) || die 'Only 3.1.10 needs this change.'
  confirm "Set placement buffer-size on $CTRL and restart nova-compute on $COMPUTE. VMs keep running, but none can be created or migrated meanwhile."
  for n in $CTRL; do
    on "$n" 'F=/etc/placement/placement-uwsgi.ini
      grep -q "^buffer-size" $F || { cp -p $F /root/placement-uwsgi.ini.bak && printf "\nbuffer-size = 65535\n" >> $F; }
      systemctl restart openstack-placement-api && sleep 8 && systemctl is-active --quiet openstack-placement-api && grep -q "^buffer-size = 65535" $F' \
      && ok "$n placement" || die "placement on $n failed. Stopped here."
  done
  for n in $COMPUTE; do
    on "$n" 'systemctl restart openstack-nova-compute' || die "nova-compute on $n did not restart. Stopped here."
    wait_nova "$n" || die 'Stopped here.'
  done
  # Every host must have reported within the last 3 minutes, with one hypervisor version.
  for ((i = 0; i < 12; i++)); do
    rows=$(mysql -N -e "select count(*) from nova.compute_nodes where deleted=0 and timestampdiff(second,updated_at,utc_timestamp())>180") || rows=error
    [[ $rows == 0 ]] && break
    sleep "$POLL"
  done
  check 'hosts not reporting' "$rows" 0
  mysql -t -e "select host,hypervisor_version,updated_at from nova.compute_nodes where deleted=0"
  check 'hypervisor versions' "$(mysql -N -e "select count(distinct hypervisor_version) from nova.compute_nodes where deleted=0")" 1
  check 'leftover COMPUTE_STATUS_DISABLED' "$(mysql -N -e "select count(*) from placement.resource_provider_traits x join placement.traits t on t.id=x.trait_id where t.name='COMPUTE_STATUS_DISABLED'")" 0
}

# ---------------------------------------------------------------- 6. after 3.2.0
do_fix_pool() {
  local p=default.rgw.buckets.non-ec
  ceph osd pool get "$p" size || die "Pool $p does not exist."
  confirm "Set $p to size 3, min_size 2?"
  ceph osd pool set "$p" size 3 && ceph osd pool set "$p" min_size 2 || die 'Failed.'
}

# import_image NAME FILE SDK_FUNCTION
import_image() {
  local name=$1 file=$2 fn=$3 old new arch=archive_$1
  title "$name"
  [[ -f $GLANCE/$file ]] || { warn "$GLANCE/$file not found, skipped"; return 1; }
  old=$(openstack image list --name "$name" -f value -c ID) || die 'Cannot list the images.'
  [[ $(wc -w <<< "$old") -le 1 ]] || die "More than one image is named $name. Rename the old ones first."
  if [[ -n $old ]]; then
    [[ -z $(openstack image list --name "$arch" -f value -c ID) ]] || arch=$arch-$(date +%Y%m%d%H%M%S)
    openstack image set "$old" --name "$arch" || die "Cannot rename $old."
    ok "old image $old is now $arch"
  fi
  hex_sdk "$fn" "$GLANCE" "$file"
  new=$(openstack image list --name "$name" --status active -f value -c ID)
  if [[ -z $new || $(wc -w <<< "$new") -ne 1 ]]; then
    [[ -z $old || -n $new ]] || { openstack image set "$old" --name "$name" && warn 'the old image got its name back'; }
    die "Import of $file failed."
  fi
  ok "new image $new"
  NEW_IMAGE=$new
}
do_import_images() {
  local id
  rc_env
  confirm 'Rename the current amphora and manila images to archive_* and import the epoxy ones?'
  if import_image amphora-x64-haproxy amphora-x64-haproxy_epoxy.qcow2 os_octavia_image_import; then
    [[ $(openstack image list --tag amphora -f value -c ID) == *"$NEW_IMAGE"* ]] || die 'The new image has no amphora tag. The old tag was kept.'
    for id in $(openstack image list --tag amphora -f value -c ID); do [[ $id == "$NEW_IMAGE" ]] || openstack image unset --tag amphora "$id" || bad "cannot remove the tag of $id"; done
    check 'images tagged amphora' "$(openstack image list --tag amphora -f value -c ID | xargs)" "$NEW_IMAGE"
  fi
  import_image manila-service-image manila-service-image_epoxy.qcow2 os_manila_image_import || true   # a missing file is only a skip
}

do_lb_list() { rc_env; openstack loadbalancer list -c id -c name -c vip_address -c provisioning_status -c operating_status; }
do_lb_failover() {
  local ids=${1:-} id i p= o=
  [[ -n $ids ]] || die 'Give a load balancer ID or all. See --lb-list.'
  rc_env
  [[ $ids != all ]] || ids=$(openstack loadbalancer list -f value -c id | xargs)
  [[ -n $ids ]] || die 'No load balancer found.'
  do_lb_list
  confirm "Rebuild the amphora of: $ids. Connections through each LB can drop for about a minute. The VMs behind them must be running."
  for id in $ids; do
    title "$id"
    openstack loadbalancer failover --wait "$id" || die 'Failover failed. Stopped; the remaining ones were not touched.'
    for ((i = 0; i < 12; i++)); do
      p=$(openstack loadbalancer show "$id" -f value -c provisioning_status); o=$(openstack loadbalancer show "$id" -f value -c operating_status)
      [[ $p == ACTIVE && $o == ONLINE ]] && break
      sleep "$POLL"
    done
    [[ $p == ACTIVE && $o == ONLINE ]] || die "$id is $p / $o. Check its backend VMs. Stopped; the remaining ones were not touched."
    ok "$id $p $o"
  done
}

# Nodes that do not have the kernel fixpack in their own history.
kernel_missing() { hex_sdk fixpack_missing_nodes "$HOLD/$KFIX.fixpack" | xargs; }
running_kernel() { on "$1" 'uname -r' 2>/dev/null; }
do_kernel_install() {
  local f=$HOLD/$KFIX.fixpack n v miss
  load_nodes; no_running_roll
  [[ -s $f && -s $f.md5 ]] || die "Put $KFIX.fixpack and $KFIX.fixpack.md5 in $HOLD first."
  check "$KFIX.fixpack md5" "$(md5sum < "$f" | cut -d' ' -f1)" "$(cut -d' ' -f1 "$f.md5" | head -1)"
  for n in $ALL; do
    check "$n version" "$(node_version "$n")" 3.2.0
    # The installer refuses a node with modified system files that are not recorded; deleted ones are fine.
    v=$(on "$n" 'git -C / status --porcelain -uno') || { bad "$n: cannot read the git status of /"; continue; }
    v=$(grep -vE '^( D|D )' <<< "$v" | grep . | xargs)
    if [[ -z $v ]]; then ok "$n: no unrecorded system file changes"; else bad "$n: unrecorded changes, contact Bigstack: $v"; fi
  done
  ((FAILS == 0)) || die 'Nothing was installed.'
  mkdir -p "$FIXDIR" && copy_file "$f" "$FIXDIR" || die "Cannot copy to $FIXDIR."
  miss=$(kernel_missing) || die 'Cannot read the fixpack status.'
  [[ -n $miss ]] || { ok "$KFIX is already installed on every node"; return 0; }
  confirm "Install $KFIX on: $miss? It cannot be rolled back. Nothing reboots yet."
  hex_cli -c fixpack install local "$KFIX.fixpack" "${miss// /,}" < /dev/null
  miss=$(kernel_missing)
  if [[ -z $miss ]]; then ok "$KFIX is installed on every node"; else bad "$KFIX is not installed on: $miss. Do not reboot; contact Bigstack."; fi
  for n in $ALL; do [[ -n $(git_record "$n" "$KFIX") ]] || warn "$n: no git record of $KFIX. If the output above says 'not pushed', run on $n: hex_sdk git_push '$KFIX'"; done
}
do_kernel_reboot() {
  local n miss todo=
  load_nodes; rc_env; no_running_roll
  miss=$(kernel_missing) || die 'Cannot read the fixpack status.'
  check "nodes without $KFIX" "$miss" ''
  for n in $ALL; do [[ $(running_kernel "$n") == "${KFIX#kernel-}".* ]] || todo="$todo $n"; done
  [[ -n $todo ]] || { ok 'every node already runs the new kernel'; return 0; }
  for n in $COMPUTE; do check "$n virtqemud" "$(virtqemud_state "$n")" "$VQ_WANT"; done
  ceph_check; pcs_check; nova_check
  ((FAILS == 0)) || die "$FAILS check(s) failed. No node was rebooted."
  echo; echo "Rolling restart of:$todo. One node at a time, the VIP holder last."
  echo 'Follow it from another node with --watch. The next prompt comes from CubeCOS.'
  # shellcheck disable=SC2086
  hex_cli -c cluster -c rolling_restart $todo
}
do_kernel_verify() {
  local n k
  load_nodes; title "Kernel $KFIX"
  for n in $ALL; do k=$(running_kernel "$n"); if [[ $k == "${KFIX#kernel-}".* ]]; then ok "$n $k"; else bad "$n runs '$k' (expected ${KFIX#kernel-})"; fi; done
  do_health
}

# ---------------------------------------------------------------- 7. troubleshooting
do_restart_nova() {
  local n=${1:-}
  load_nodes; rc_env
  [[ -n $n && " $COMPUTE " == *" $n "* ]] || die "Give one of: $COMPUTE"
  confirm "Restart nova-compute on $n? Running VMs are not affected."
  on "$n" 'systemctl restart openstack-nova-compute' || die 'Restart failed.'
  wait_nova "$n"
}
do_vm_reset_stop() {
  local id=${1:-} t
  [[ -n $id ]] || die 'Give a VM ID.'
  rc_env
  t=$(openstack server show "$id" -f value -c OS-EXT-STS:task_state) || die "VM $id not found."
  [[ $t == powering-off ]] || die "VM $id is not stuck in powering-off (task state: $t)."
  confirm "Reset VM $id to active and stop it?"
  openstack server set --state active "$id" && openstack server stop "$id" && ok 'stop requested' || die 'Failed.'
}
do_enable_cinder() {
  pcs status | grep cinder-volume
  confirm 'Enable cinder-volume in Pacemaker?'
  pcs resource enable cinder-volume || die 'Failed.'
  sleep 20; pcs_check
}
do_collect() {
  local f n
  mkdir -p "$STATE" || die "Cannot create $STATE."
  f=$STATE/collect-$(date +%Y%m%d%H%M%S).txt
  load_nodes; rc_env
  (
    umask 077
    {
      echo "cos-upgrade.sh $RELEASE  $(date)"
      title 'rolling_update status'; do_status
      title 'ceph'; ceph -s; ceph health detail; ceph versions
      title 'pcs status'; pcs status
      title 'nova-compute'; openstack compute service list --service nova-compute
      for n in $ALL; do title "$n"; on "$n" 'cat /etc/version 2>/dev/null; uname -r; uptime; systemctl --failed --no-legend --plain; grep "hex_config.*took" /var/log/messages | tail -30'; done
    } > "$f" 2>&1
  )
  ok "saved: $f"
}

# ---------------------------------------------------------------- 8. known issues
do_check_keycloak() {
  local run ship
  run=$(k3s kubectl -n keycloak get sts keycloak-keycloakx -o jsonpath='{.spec.template.spec.containers[?(@.name=="keycloak")].image}')
  ship=$(awk '$1 == "tag:" {gsub(/["\047]/, "", $2); print $2; exit}' /opt/keycloak/chart-values.yaml)
  [[ -n $run && -n $ship ]] || die 'Cannot read the Keycloak version.'
  if [[ ${run##*:} == "$ship" ]]; then ok "Keycloak $ship"
  else warn "Keycloak runs ${run##*:}, shipped version is $ship. Login works. Plan the update with Bigstack; until then do not change tunings and do not run the Keycloak repair."; fi
}
do_check_csi() {
  local pods pvc
  k3s kubectl get sc
  pods=$(k3s kubectl get pods -A --no-headers | grep -i csi); pvc=$(k3s kubectl get pvc -A --no-headers 2>/dev/null)
  if [[ -n $pods ]]; then ok 'Ceph CSI pods:'; echo "$pods"
  elif [[ -z $pvc ]]; then warn 'No Ceph CSI pods, and no PVC uses them: services are not affected. Contact Bigstack before using PVCs here.'
  else bad 'No Ceph CSI pods, but PVCs exist. Contact Bigstack.'; echo "$pvc"; fi
}

# ---------------------------------------------------------------- appendix: VMs
# wait_vms STATUS ID...
wait_vms() {
  local want=$1 i left; shift
  for ((i = 0; i < 30; i++)); do
    left=$(openstack server list --all-projects -f value -c ID -c Status | awk -v w="$want" -v ids="$*" 'BEGIN {n = split(ids, a, " "); for (i = 1; i <= n; i++) q[a[i]] = 1} ($1 in q) && $2 != w {print $1}')
    [[ -z $left ]] && { ok "$# VM(s) $want"; return 0; }
    sleep "$POLL"
  done
  bad "not $want: $(xargs <<< "$left")"; return 1
}
do_vm_stop() {
  local list first last
  rc_env; no_running_roll; mkdir -p "$STATE" || die "Cannot create $STATE."
  list=$(openstack server list --all-projects --status ACTIVE -f value -c ID -c Name) || die 'Cannot list the VMs.'
  # amphora and manila service VMs stay up: Octavia would rebuild an amphora that stops.
  list=$(awk '$2 !~ /^(amphora-|manila_service_instance)/' <<< "$list")
  [[ -n $list ]] || { ok 'no running VM to stop'; return 0; }
  echo "$list"
  confirm "Stop these $(wc -l <<< "$list" | xargs) VM(s)?"
  { [[ ! -f $VMLIST ]] || cat "$VMLIST"; echo "$list"; } | sort -u > "$VMLIST.new" && mv "$VMLIST.new" "$VMLIST" || die "Cannot save $VMLIST. Nothing was stopped."
  ok "list saved: $VMLIST"
  first=$(awk -v m="${MASTER_RE:-master}" '$2 !~ m {print $1}' <<< "$list" | xargs); last=$(awk -v m="${MASTER_RE:-master}" '$2 ~ m {print $1}' <<< "$list" | xargs)
  if [[ -n $first ]]; then openstack server stop $first; wait_vms SHUTOFF $first || die 'The K8s masters were not stopped.'; fi
  if [[ -n $last ]]; then openstack server stop $last; wait_vms SHUTOFF $last; fi
}
do_vm_start() {
  local first last
  rc_env; no_running_roll
  [[ -s $VMLIST ]] || die "$VMLIST not found: --vm-stop has not stopped any VM."
  cat "$VMLIST"
  confirm 'Start these VMs?'
  first=$(awk -v m="${MASTER_RE:-master}" '$2 ~ m {print $1}' "$VMLIST" | xargs); last=$(awk -v m="${MASTER_RE:-master}" '$2 !~ m {print $1}' "$VMLIST" | xargs)
  if [[ -n $first ]]; then openstack server start $first; wait_vms ACTIVE $first; [[ -z $last ]] || { echo '  waiting 2 minutes for the K8s masters'; sleep $((POLL * 12)); }; fi
  if [[ -n $last ]]; then openstack server start $last; wait_vms ACTIVE $last; fi
  if ((FAILS == 0)); then mv "$VMLIST" "$VMLIST.started-$(date +%Y%m%d%H%M%S)"; else echo "List kept, run --vm-start again: $VMLIST"; fi
}

main() {
  local a action= arg=
  for a in "$@"; do
    case "$a" in
      --yes) YES=yes ;;
      --help | -h) usage; exit 0 ;;
      --version) echo "$RELEASE"; exit 0 ;;
      --*) [[ -z $action ]] || die 'One action at a time.'; action=${a#--} ;;
      *) [[ -n $action && -z $arg ]] || die "Unexpected argument: $a"; arg=$a ;;
    esac
  done
  [[ -n $action ]] || { usage; exit 1; }
  case "$action" in
    extract-qcow2 | extract-img | stage | start | ready | verify | lb-failover | restart-nova | vm-reset-stop) ;;
    nodes | precheck | check-md5 | check-pkg | health | set-virtqemud | dryrun | status | watch | continue | abort | mariadb-check | mariadb-finalize | \
      fix-placement | fix-pool | import-images | lb-list | kernel-install | kernel-reboot | kernel-verify | enable-cinder | collect | check-keycloak | check-csi | vm-stop | vm-start)
      [[ -z $arg ]] || die "--$action takes no argument." ;;
    *) die "Unknown action: --$action. See --help." ;;
  esac
  [[ $(id -u) == 0 || ${COS_UPGRADE_TEST:-no} == yes ]] || die 'Run as root.'
  "do_${action//-/_}" "$arg" || FAILS=$((FAILS + 1))
  echo
  if ((FAILS)); then echo "RESULT --$action: FAILED ($FAILS problem(s), see the BAD lines above)"; exit 1; fi
  echo "RESULT --$action: OK"
}
main "$@"
