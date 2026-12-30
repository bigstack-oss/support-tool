#!/usr/bin/env bash
# Self-check of cos-upgrade.sh with fake cluster commands. Nothing real is contacted. Run: bash tests/test-cos-upgrade.sh
set -uo pipefail
SUT=$(cd "$(dirname "$0")/.." && pwd)/cos-upgrade.sh
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export T CEPHFS=$T/cephfs OPENRC=$T/openrc MNT=$T/mnt POLL=0 BACKUP_DIR=$T COS_UPGRADE_TEST=yes PATH="$T/bin:$PATH"
mkdir -p "$T/bin" "$CEPHFS"/{pkg-hold,update,img,glance,rolling,cos-upgrade}; : > "$OPENRC"
N=0; BAD=0
t() { # t NAME WANT_RC PATTERN ARGS...
  local name=$1 rc=$2 pat=$3 out got; shift 3
  out=$(bash "$SUT" "$@" 2>&1 < /dev/null); got=$?; N=$((N + 1))
  if [[ $got == "$rc" ]] && grep -qE -- "$pat" <<< "$out"; then echo "ok   $name"; else BAD=$((BAD + 1)); echo "FAIL $name (rc $got, want $rc, pattern: $pat)"; echo "$out" | sed 's/^/     /'; fi
}
a() { N=$((N + 1)); if eval "$2"; then echo "ok   $1"; else BAD=$((BAD + 1)); echo "FAIL $1"; fi; }
mock() { cat > "$T/bin/$1"; chmod +x "$T/bin/$1"; }
set_() { echo "$2" > "$T/$1"; }
for kv in ver:3.1.0 fp:yes vq:yes osd_up:4 rabbit:0 mdb:done git:yes buf:65535 health:OK kver:6.12.95-1; do set_ "${kv%%:*}" "${kv#*:}"; done

mock cubectl <<'E'
#!/bin/bash
[[ $* == *control* ]] && l="c1 c2 c3" || l="c1 c2 c3 p1"
for h in $l; do echo "{\"hostname\":\"$h\"}"; done | jq -s .
E
mock ssh <<'E'
#!/bin/bash
while [[ $1 == -* ]]; do [[ $1 == -o ]] && shift; shift; done
n=$1; shift; c="$*"; g() { cat "$T/$1"; }
echo "$n: $c" >> "$T/ssh.log"
case "$c" in
  *sys.product.version*) echo "sys.product.version = $(g ver)" ;;
  *'rolling_update status'*) [[ $(g fp) == yes ]] && echo idle || echo 'Unknown command: cluster rolling_update' ;;
  *'fixpack -c history'*) echo 'v3.1.0-003|x|Installed' ;;
  *'sed -i'*virtqemud*) echo yes > "$T/vq" ;;
  *virtqemud.conf*) [[ $(g vq) == yes ]] && printf 'max_client_requests=20 max_workers=40\n' ;;
  *'find /lib/modules'*) echo 4519 ;;
  *'uname -r'*) cat "$T/kver" ;;
  *chronyc*) printf 'Reference ID : 0A000001\nLeap status : Normal\n' ;;
  *max_concurrent*) echo 'max_concurrent_live_migrations = 3' ;;
  *'ls /var/update'*) ls "$CEPHFS"/update/CUBE_*.pkg 2>/dev/null | wc -l ;;
  *mariadb-upgrade*) [[ ! -e $T/mdbfail ]] && echo done > "$T/mdb" ;;
  *'/var/lib/_mysql'*) g mdb ;;
  *wsrep_local*) echo 'wsrep_local_state_comment Synced' ;;
  *list_feature_flags*) g rabbit ;;
  *placement-uwsgi*restart*) echo 65535 > "$T/buf" ;;
  *placement-uwsgi*) echo "buffer-size = $(g buf)" ;;
  *'git -C / status'*) cat "$T/dirty" ;;
  *'git -C /'*) cat "$T/gitlog" 2>/dev/null; [[ $(g git) == yes ]] && echo "CUBE_$(g ver)_x" ;;
  *nova-compute.log*) echo 0 ;;
  *mountpoint*|true) ;;
  *'df -h'*) echo '/dev/sda 1 1 100G 1% /' ;;
  *'rpm -qa'*) echo ovn24.03-central-24.03.8 ;;
esac
E
mock ceph <<'E'
#!/bin/bash
up=$(cat "$T/osd_up")
case "$*" in
  'status -f json') echo "{\"health\":{\"status\":\"HEALTH_OK\"},\"osdmap\":{\"num_osds\":4,\"num_up_osds\":$up,\"num_in_osds\":4},\"pgmap\":{\"pgs_by_state\":[{\"state_name\":\"active+clean\",\"count\":9},{\"state_name\":\"active+clean+scrubbing\",\"count\":1}]}}" ;;
  versions*) echo '{"overall":{"ceph version 18.2.8":9}}' ;;
  'osd dump'*) echo '{"require_osd_release":"reef"}' ;;
esac
E
mock pcs <<'E'
#!/bin/bash
echo '  * Online: [ c1 c2 c3 ]'; echo '  * cinder-volume (systemd): Started c2'
E
mock hex_cli <<'E'
#!/bin/bash
echo "$*" >> "$T/hex.log"
[[ $* == *'fixpack install'* && ! -e $T/fpfail ]] && : > "$T/miss"
[[ $* == *'-c check'* ]] && echo "Storage $([[ $(cat "$T/health") == OK ]] && echo ok || echo NG)"; exit 0
E
mock hex_sdk <<'E'
#!/bin/bash
echo "$*" >> "$T/hex.log"; [[ $1 == fixpack_missing_nodes ]] && cat "$T/miss"; [[ $1 == os_octavia* ]] && echo "new1 amphora-x64-haproxy amphora" >> "$T/images"; exit 0
E
mock openstack <<'E'
#!/bin/bash
echo "$*" >> "$T/os.log"
case "$*" in
  *'service list'*--host*) echo 'enabled up' ;;
  *'service list'*) for h in c1 c2 c3 p1; do echo "$h enabled up"; done ;;
  *'server list'*'--status ACTIVE'*) awk '$3 == "ACTIVE" {print $1, $2}' "$T/vms" ;;
  *'server list'*'-c ID -c Status') awk '{print $1, $3}' "$T/vms" ;;
  *'server list'*) awk '{print $3, $2}' "$T/vms" ;;
  'server stop'*|'server start'*) w=$([[ $2 == stop ]] && echo SHUTOFF || echo ACTIVE); shift 2
    awk -v w="$w" -v ids="$*" 'BEGIN {n=split(ids,a," "); for(i in a) q[a[i]]=1} {if ($1 in q) $3=w; print}' "$T/vms" > "$T/v2"; mv "$T/v2" "$T/vms" ;;
  'image list --tag'*) awk '$3 == "amphora" {print $1}' "$T/images" ;;
  'image list --name'*) awk -v n="$4" '$2 == n {print $1}' "$T/images" ;;
  'image set'*) awk -v i="$3" -v n="$5" '{if ($1 == i) $2 = n; print}' "$T/images" > "$T/i2"; mv "$T/i2" "$T/images" ;;
  'image unset'*) awk -v i="$5" '{if ($1 == i) $3 = ""; print}' "$T/images" > "$T/i2"; mv "$T/i2" "$T/images" ;;
  *'loadbalancer list'*) printf 'lb1\nlb2\n' ;;
  *'loadbalancer show'*provisioning*) echo ACTIVE ;;
  *'loadbalancer show'*) cat "$T/lbstate" ;;
esac
E
mock mysqldump <<< $'#!/bin/bash\necho "-- Dump completed on x"'
mock mysql <<'E'
#!/bin/bash
case "$*" in *wsrep_cluster*) echo 'wsrep_cluster_size 3' ;; *distinct*) echo 1 ;; *count*) echo 0 ;; esac
E
printf 'vm1 web ACTIVE\nvm2 k8s-master-1 ACTIVE\nvm3 amphora-aa ACTIVE\nvm4 old SHUTOFF\n' > "$T/vms"
printf 'old1 amphora-x64-haproxy amphora\n' > "$T/images"; echo ONLINE > "$T/lbstate"
H=$CEPHFS/pkg-hold; U=$CEPHFS/update
B1=CUBE_3.1.10_20261021-1028_556e5c33; B2=CUBE_3.1.20_20261014-0841_7462e394

t 'help' 0 'Usage: cos-upgrade.sh' --help
t 'unknown action' 1 'Unknown action' --nope
t 'bad version' 1 'Version must be' --stage 3.3.0
t 'nodes' 0 'compute : c1 c2 c3 p1' --nodes
t 'precheck ok' 0 'RESULT --precheck: OK' --precheck
set_ fp no; t 'precheck without fixpack 003' 1 'BAD +fixpack 003' --precheck; set_ fp yes
t 'stage without package' 1 'No CUBE_3.1.10' --stage 3.1.10
for i in 0 1 2 3 4 5 6 7 8; do echo "p$i" > "$H/${B1}_$i.pkg"; done
t 'stage incomplete split' 1 'expected 10' --stage 3.1.10
echo p9 > "$H/${B1}_9.pkg"
t 'stage split' 0 'p1 files in /var/update: 11' --stage 3.1.10
a 'empty marker exists' '[[ -e $U/$B1.pkg && ! -s $U/$B1.pkg ]]'
t 'ready 3.1.10' 0 'RESULT --ready: OK' --ready 3.1.10
echo full > "$H/$B1.pkg"
t 'stage full replaces split' 0 'p1 files in /var/update: 1$' --stage 3.1.10
a 'only the full package is left' '[[ $(ls "$U" | xargs) == "$B1.pkg" && -s $U/$B1.pkg ]]'
a 'replaced files are kept' '[[ $(ls "$H"/replaced-*/ | wc -l) -eq 10 ]]'
printf 'x\n' | md5sum > /dev/null 2>&1 && { (cd "$H" && md5sum < "$B1.pkg" > "$B1.pkg.md5"); t 'md5 ok' 0 'OK +CUBE_3.1.10' --check-md5; echo 'bad -' > "$H/$B1.pkg.md5"; t 'md5 mismatch' 1 BAD --check-md5; }
rm -f "$T/hex.log"; set_ osd_up 3
t 'start refused, OSD down' 1 'was not started' --start 3.1.10 --yes
a 'nothing was started' '! grep -q "CUBE_" "$T/hex.log" 2>/dev/null'
set_ osd_up 4; set_ vq no
t 'start refused, virtqemud' 1 'BAD +c1 virtqemud' --start 3.1.10 --yes
t 'no answer means no change' 1 Cancelled --set-virtqemud
t 'set virtqemud' 0 'RESULT --set-virtqemud: OK' --set-virtqemud --yes
t 'start 3.1.10' 0 'Starting the upgrade' --start 3.1.10 --yes
a 'started with the full name' 'grep -qx -- "-c cluster -c rolling_update $B1.pkg" "$T/hex.log"'
echo '{"state":"running"}' > "$CEPHFS/rolling/job.json"
t 'refused while running' 1 'upgrade is running' --vm-stop --yes
t 'continue needs paused' 1 "expected 'paused'" --continue --yes
echo '{"state":"paused"}' > "$CEPHFS/rolling/job.json"
set_ osd_up 3; t 'continue refused, OSD down' 1 'Not resumed' --continue --yes; set_ osd_up 4
t 'continue' 0 'RESULT --continue: OK' --continue --yes
echo '{"state":"done"}' > "$CEPHFS/rolling/job.json"; set_ ver 3.1.10; echo full > "$H/$B2.pkg"
t 'stage 3.1.20' 1 'c1 files' --stage 3.1.20   # the fake ls counts both versions
rm "$U/$B1.pkg"
set_ mdb pending; t 'ready 3.1.20, MariaDB open' 1 'BAD +c1 MariaDB' --ready 3.1.20
touch "$T/mdbfail"; t 'mariadb failure stops' 1 'failed on c1. Stopped' --mariadb-finalize --yes; rm "$T/mdbfail"
t 'mariadb finalize' 0 'RESULT --mariadb-finalize: OK' --mariadb-finalize --yes
set_ buf ''; t 'ready 3.1.20, placement open' 1 'BAD +c1 placement' --ready 3.1.20
t 'fix placement' 0 'RESULT --fix-placement: OK' --fix-placement --yes
set_ rabbit 6; t 'ready 3.1.20, rabbit flags' 1 'BAD +c1 RabbitMQ' --ready 3.1.20; set_ rabbit 0
set_ git no; t 'ready 3.1.20, no git' 1 'no git record' --ready 3.1.20; set_ git yes
t 'ready 3.1.20' 0 'RESULT --ready: OK' --ready 3.1.20
set_ ver 3.1.20; t 'verify 3.1.20' 0 'RESULT --verify: OK' --verify 3.1.20
set_ health NG; t 'health NG' 1 'NG items' --health; set_ health OK
t 'vm stop' 0 'RESULT --vm-stop: OK' --vm-stop --yes
a 'amphora kept, others off' '[[ $(awk "{print \$3}" "$T/vms" | xargs) == "SHUTOFF SHUTOFF ACTIVE SHUTOFF" ]]'
a 'master stopped last' '[[ $(grep "^server stop" "$T/os.log" | tail -1) == "server stop vm2" ]]'
t 'vm start' 0 'RESULT --vm-start: OK' --vm-start --yes
a 'only our VMs started' '[[ $(awk "{print \$3}" "$T/vms" | xargs) == "ACTIVE ACTIVE ACTIVE SHUTOFF" ]]'
a 'master started first' '[[ $(grep "^server start" "$T/os.log" | head -1) == "server start vm2" ]]'
: > "$CEPHFS/glance/amphora-x64-haproxy_epoxy.qcow2"
t 'import images' 0 'images tagged amphora: new1' --import-images --yes
a 'old image archived' 'grep -q "^old1 archive_amphora-x64-haproxy" "$T/images"'
t 'lb failover' 0 'lb2 ACTIVE ONLINE' --lb-failover all --yes
echo ERROR > "$T/lbstate"; : > "$T/os.log"; t 'lb failover stops at the first problem' 1 'lb1 is ACTIVE / ERROR' --lb-failover all --yes
a 'second LB untouched' '! grep -q "failover --wait lb2" "$T/os.log"'
# kernel security fixpack
export FIXDIR=$T/fixpack; K=kernel-7.3.10-1; set_ ver 3.2.0; : > "$T/dirty"; echo c1 > "$T/miss"; echo p1 >> "$T/miss"; echo 'k3s v1.32.13+k3s1' > "$T/gitlog"; rm -f "$T/hex.log"
t 'k3s commit on top of the release commit' 1 'OK +c1 git record: CUBE_3.2.0' --verify 3.2.0   # rc 1: the fake Ceph is still reef
t 'kernel install without the file' 1 'Put kernel-7.3.10-1.fixpack' --kernel-install --yes
echo fp > "$H/$K.fixpack"; echo 'bad  -' > "$H/$K.fixpack.md5"
t 'kernel install, bad md5' 1 'Nothing was installed' --kernel-install --yes
(cd "$H" && md5sum < $K.fixpack > $K.fixpack.md5)
set_ ver 3.1.20; t 'kernel install refused on 3.1.20' 1 'Nothing was installed' --kernel-install --yes; set_ ver 3.2.0
echo ' M usr/bin/x' > "$T/dirty"; t 'kernel install, unrecorded change' 1 'unrecorded changes' --kernel-install --yes
echo ' D usr/bin/x' > "$T/dirty"
t 'kernel reboot refused before the install' 1 'No node was rebooted' --kernel-reboot
touch "$T/fpfail"; t 'kernel install fails' 1 'not installed on: c1 p1' --kernel-install --yes; rm "$T/fpfail"
t 'kernel install' 0 'installed on every node' --kernel-install --yes
a 'only the missing nodes' 'grep -qx -- "-c fixpack install local $K.fixpack c1,p1" "$T/hex.log"'
set_ osd_up 3; t 'kernel reboot refused, OSD down' 1 'No node was rebooted' --kernel-reboot; set_ osd_up 4
a 'no restart so far' '! grep -q rolling_restart "$T/hex.log"'
t 'kernel reboot' 0 'RESULT --kernel-reboot: OK' --kernel-reboot
a 'rolling restart of the nodes' 'grep -qx -- "-c cluster -c rolling_restart c1 c2 c3 p1" "$T/hex.log"'
t 'kernel verify, old kernel' 1 'BAD +c1 runs' --kernel-verify
set_ kver 7.3.10-1.el9.x86_64; t 'kernel verify' 0 'RESULT --kernel-verify: OK' --kernel-verify
t 'kernel reboot, nothing left' 0 'already runs the new kernel' --kernel-reboot
echo; echo "$((N - BAD))/$N passed"; ((BAD == 0))
