# Unified Rancher maintenance

Copy only **`rancher-upgrade.sh`** to a CubeCOS Linux controller and run `bash rancher-upgrade.sh`. It contains all four operations and does not need any companion shell script. The old filenames remain optional compatibility launchers.

1. Online upgrade
2. Offline upgrade (downloads missing package/files automatically)
3. Rollback after restoring a matching Rancher backup
4. Download offline package

The interactive menu shows a numbered version list fetched from the configured Rancher chart repository for online upgrades/downloads; the download menu shows only the latest patch of each minor (2.11.19, 2.12.15, 2.13.11, 2.14.7, 2.15.3). Offline mode lists local package versions first; rollback lists retained Helm versions. Press Enter to select v2.11.16 when it is available. CLI download availability never filters this list. Explicit command-line version arguments still bypass the menu.

Default target: **v2.11.16**. Accepted targets: **v2.11.16–v2.15.3**, including intermediate patch versions when their artifacts are available. This is an input range, not certification that every version pair is compatible. An upgrade to the currently installed version is rejected as a no-op. Downloads do not need a running cluster.

```bash
bash rancher-upgrade.sh download v2.11.16 /data/rancher-v2.11.16
bash rancher-upgrade.sh verify v2.11.16 /data/rancher-v2.11.16
bash rancher-upgrade.sh online v2.11.19 /data/rancher-v2.11.19
bash rancher-upgrade.sh offline v2.11.19 /data/rancher-v2.11.19
```

Controller IPs are discovered on each upgrade/rollback using exactly:

```bash
cubectl node list -r control
# cc141,10.32.10.141,control-converged
# cc142,10.32.10.142,control-converged
# cc143,10.32.10.143,control-converged
```

Column 2 supplies the IP. Blank rows are ignored; invalid rows/IPs stop the command; duplicates are removed. There are no fixed IPs or fixed controller count. Every discovered controller's separate registry is seeded before Helm. Single-controller upgrades use the same surge-free rollout and have an interruption.

## What changed from the old scripts

| Previous behavior | Unified behavior |
| --- | --- |
| Separate online/offline implementations | One canonical `rancher-upgrade.sh`; old entry points are wrappers |
| Stable chart selection filtered by matching CLI download | Explicit target, no CLI availability filter or server/CLI version equality requirement |
| Site-specific 2.11.19 lock and three fixed IPs | Default 2.11.16, range through 2.15.3, dynamic controller discovery |
| Missing offline files fail immediately | Missing files trigger HTTPS download; corrupt checksums stop rather than silently replacing evidence |
| Automatic `helm --atomic` rollback | No automatic data-unsafe rollback; guarded post-restore Helm rollback |
| Rollout patch before Helm/single-node only | Patch after Helm for every node count; preserve required anti-affinity |
| CLI sync required for server success | Optional CLI download/install/sync, unavailable CLI leaves installed CLI in place |

Old invocation styles remain:

```bash
bash rancher-upgrade.sh v2.11.19                   # online
bash rancher-offline-upgrade.sh /data/package v2.11.19
bash rancher-download.sh /data v2.11.16            # /data/rancher-offline-v2.11.16
```

The old offline wrapper infers a version from `manifest.tsv` or a single top-level Rancher chart if version is omitted. Old Docker `manifest.tsv` bundles are not imported as OCI archives: the missing new inventory triggers a download of the new format. Keep old packages intact if no internet is available. Previously staged OCI bundles from the site-specific maintenance script can be reused after verification.

## Packages, internet fallback and CLI

Requirements: Bash, Python **3.9+**, Helm 3, skopeo, curl, GNU sha256sum/find/sort/xargs. Upgrade/rollback additionally need kubectl, cubectl and jq. Run on Linux/amd64. Helm 3.18+ is required for Rancher 2.12+; use a Helm version supported by your target release.

Default source is the Prime chart/image channel because newer patches such as 2.11.16 are not published to Docker Hub. Defaults:

- `CHART_REPO=https://charts.rancher.com/server-charts/prime`
- `ASSET_BASE=https://prime.ribs.rancher.io/rancher`
- `SOURCE_REGISTRY=registry.rancher.com`
Package layout (default `./offline`, override with `OFFLINE_ROOT`): one folder for every version, images stored once.

```
offline/
  images/                 # shared store: one <repo>_<tag>.tar per image, used by every version
  v2.13.11/  images -> ../images, rancher-2.13.11.tgz, images.tsv, SHA256SUMS, ...
  v2.14.7/   images -> ../images, ...
```

An image already in `offline/images` is reused (not downloaded again) only if its current SHA-256 matches a manifest from this or another version. Carry the whole `offline/` folder: `rsync -a offline/ host:/root/offline/` or `tar -cf offline.tar offline` (relative symlinks survive; skip gzip, layers are already compressed). Older `rancher-offline-vX` folders with a real `images/` directory still work.

- `SCOPE=openstack` (default; menu option 1): `rancher-images.txt` minus Azure/GKE/Alibaba/vSphere/Harvester and AWS operator/CAPI/CCM/CSI images (v2.15.3: 175 of 196).
- `SCOPE=openstack-aws` (menu option 2): as above but keeps `eks-operator`, `cluster-api-aws-controller`, `mirrored-cilium-operator-aws` (v2.15.3: 178 of 196).
- Both openstack scopes also drop images used only by Apps & Marketplace charts (monitoring, logging, Istio, Longhorn, NeuVector, compliance, alerting, Elemental, ...), using the release's `rancher-images-sources.txt`. An image also used by core/RKE2/K3s is kept, as are `shell` and `kuberlr-kubectl`. `MARKETPLACE=yes` keeps them all. 2.12.15→2.15.3 unique images: 1323 → 1205.
- `K8S_MIN=1.35` (any scope) drops downstream images tied to an older Kubernetes minor: `hardened-kubernetes`, `rke2-runtime`, `rke2-upgrade`, `rke2-cloud-provider`, `k3s-upgrade`, `system-agent-installer-rke2/k3s`, `appco-kubernetes-cluster-autoscaler`. Default keeps all. Downstream clusters upgrade one Kubernetes minor at a time, so keep every minor between the oldest downstream cluster and the target. With openstack + no marketplace + `K8S_MIN=1.35`, 2.12.15→2.15.3 is 841 unique images (54.7 GB, from 98.7 GB).
- `SCOPE=full`: the entire target `rancher-images.txt` for Linux/amd64. Allow ample disk and download time; hundreds of images may be listed.
- `SCOPE=management`: limited 2.11 management components; not a full offline provisioning package. Rejected for 2.12+ where components differ.

```bash
SCOPE=management bash rancher-upgrade.sh download v2.11.19 /data/management-2.11.19
UPDATE_CLI=yes CLI_VERSION=2.11.3 bash rancher-upgrade.sh download v2.11.16 /data/new-package
```

Every package carries the matching Rancher CLI (`cli.tgz` + `cli-version.txt`, e.g. v2.14.7 for the v2.14.7 package); re-running `download` on an existing package adds a missing CLI without re-downloading images. Upgrades install it on all controllers, so `rancher -v` matches the server. `UPDATE_CLI=no` skips both; `CLI_VERSION=x.y.z` picks another CLI. If the CLI is unavailable, server package creation proceeds and the installed CLI is kept. The script does not assert that a separately selected CLI version is API-compatible; review it for your workflow.

Online mode downloads/verifies the bundle before using the same registry-backed upgrade path as offline mode. A valid cached bundle is reused, including its recorded scope. To build a different scope/CLI selection, use a new directory. Offline mode makes no external requests when the bundle is complete. If required files are missing, it attempts download; lack of internet stops before Helm. A corrupt bundle is rejected and must be quarantined/replaced deliberately. SHA-256 covers the chart, inventory and referenced images, and the Rancher chart is checked against its published index digest. Interrupted downloads use `.part` files; unverified leftover image archives are fetched again.

The full image list does not include every third-party app, custom image, backup storage configuration or Kubernetes host binary. Prepare those separately. Prepare/install the version-compatible Rancher Backup operator and its charts before disconnecting; its image may be in the package, but the script does not install/configure the operator.

## Upgrade prerequisites

```bash
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
export COMPATIBILITY_REVIEWED=yes
export DOWNSTREAM_IMAGES_READY=yes
export BACKUP_NAME=my-fresh-preupgrade-backup
export BACKUP_FILE=/secure/off-cluster-copy/backup.tar.gz
export RESTORE_TESTED=yes
# For an adjacent-minor upgrade only, after verifying latest-patch sequencing:
export LATEST_PATCH_PATH_REVIEWED=yes
# Noninteractive execution, after reviewing the proposed target:
APPLY=yes bash rancher-upgrade.sh offline v2.11.19 /data/rancher-v2.11.19
```

These flags record operator checks; they do not replace them. The script checks a Ready Backup resource, but you must ensure the local archive is the **fresh corresponding archive** and that restoration was rehearsed. Save its encryption configuration separately. Retain old server/agent/companion images, original chart, Helm history and a separate K3s etcd snapshot/server token for disaster recovery. Etcd restore affects every local Kubernetes workload.

`COMPATIBILITY_REVIEWED` includes support lifecycle, local and downstream Kubernetes versions, OS/platform support, custom Bigstack image replacement and CMP integrations. Upgrades cannot skip minor versions. For adjacent minors, verify that source and destination are their latest patches using current release metadata before setting `LATEST_PATCH_PATH_REVIEWED`. If the latest patch is outside this tool's requested range, do not use an older patch to bypass the supported path; revise the range/plan first. The script never upgrades Kubernetes automatically.

**The previously inspected K3s 1.32/CubeCMP site must not be assumed ready for 2.14/2.15.** Bigstack documents Kubernetes 1.32 support loss and removal of embedded provisioning CAPI. Rancher Turtles migration and infrastructure changes require a separate plan.

Local registry defaults: controller-IP`:5080`, HTTP (`REGISTRY_TLS_VERIFY=false`), server image `localhost:5080/rancher/rancher`. Change `REGISTRY_PORT` and `SERVER_IMAGE` together if needed. Optional `SYSTEM_DEFAULT_REGISTRY` overrides the Helm setting; otherwise existing values are preserved. Verify all local/downstream mirrors for both `docker.io` and `registry.rancher.com` and stage downstream registries independently. Each controller runs its own `registry:2` on local disk (not shared), so images go to every controller IP, never only the VIP. `upload` (menu 5) pushes a verified bundle without upgrading: `bash rancher-upgrade.sh upload v2.15.3` (uses `./offline/v2.15.3`) (cubectl discovery) or with `REGISTRY_HOSTS='ip1 ip2 ip3'` from a host without cubectl. This script seeds only the controller registries from cubectl; a controller's localhost address is not a usable registry address for downstream nodes. It does not change registry credentials. Before Helm, `upgrade` adds a `registry.rancher.com` -> `http://localhost:5080` mirror on every controller (k3s `certs.d/registry.rancher.com/hosts.toml`, applied on the next pull without a k3s restart, plus `/etc/rancher/k3s/registries.yaml` and `/opt/k3s/registries.yaml` so it survives restarts): the Prime Turtles/CAPI providers in 2.14+ hard-code `registry.rancher.com` images (e.g. `cluster-api-controller`), which otherwise hang in `ContainerCreating`. It is idempotent, and the upgrade stops if any controller does not confirm the mirror. Older k3s (e.g. CubeCOS 3.1.0, k3s v1.26.6) has no `config_path` and reads mirrors only at start: the script then pre-tags the package's `rancher/turtles*` and `rancher/cluster-api-*` images on every controller (`k3s ctr -n k8s.io images tag --force localhost:5080/<img> registry.rancher.com/<img>`) so CAPI starts without a restart, and warns that `systemctl restart k3s` (one controller at a time, at a convenient time) makes the mirror permanent for any other image. After the rollout, `upgrade` waits up to ~10 min for `cattle-capi-system/capi-controller-manager` (2.14+) and lists any pod stuck in `ErrImagePull`/`ImagePullBackOff`; these are warnings, the server upgrade is already done.

User Helm values are saved and reused with an explicit target image/tag. New chart defaults are merged normally; rendered manifests are checked against the live Kubernetes version. The rollout strategy is patched to `maxSurge=0/maxUnavailable=1` after Helm. Progress is shown every `WAIT` seconds (default 10), with `HELM_TIMEOUT=15m`; rollout failures return nonzero. No CLI update can silently select a different Rancher server version.

## Rollback option

This option completes the Helm stage of **backup-based recovery**, not an arbitrary version downgrade. It requires the recovery directory saved during the corresponding upgrade, retained Helm revision, matching completed Restore resource, and old images in every registry. Existing historical installs lacking such a record require the official manual recovery procedure; the script will not fabricate one.

1. Stop administrative changes, use the direct cluster kubeconfig, and follow the official same-cluster backup restore workflow (including scaling Rancher down and selecting real backup storage/encryption configuration).
2. Resolve all version-specific recovery prerequisites. Crossing from 2.14+ to 2.13 or older has CAPI CRD storage-version issues; perform the official cleanup/migration procedures before restore. Do not blindly run cleanup against a live site.
3. Wait for the Restore to report Ready with a completion timestamp. Confirm the archive matches the recovery record and that the restored release is compatible with the current Kubernetes version and support lifecycle.
4. Complete the Helm rollback:

```bash
RECOVERY_DIR=/var/log/kubernetes/rancher-recovery-2.11.16-XXXXXX \
RESTORE_NAME=restore-preupgrade \
ROLLBACK_IMAGES_READY=yes COMPATIBILITY_REVIEWED=yes \
APPLY=yes bash rancher-upgrade.sh rollback v2.11.16
```

For a reviewed cross-minor recovery, also set `CROSS_MINOR_RECOVERY_REVIEWED=yes`. This acknowledgement does not perform CAPI cleanup or make every cross-minor pair supported. The default revision comes from the saved pre-upgrade history; `ROLLBACK_REVISION` can select another retained revision only if its app version matches the requested target. The Restore must match the saved backup filename, belong to the same cluster, have observed its latest generation, and not ignore restore errors.

The script does not automatically create a Restore resource or delete CAPI CRDs. After Helm rollback it reapplies the rollout strategy, waits for Rancher, and checks server-version. Verify Fleet/webhook reconciliation, CMP/SAML, and all downstream connections manually. Rancher backup does not restore downstream application data.

References:

- [Official upgrade sequencing](https://documentation.suse.com/en-us/cloudnative/rancher-manager/latest/en/installation-and-upgrade/upgrades.html)
- [Official backup-based rollback and CAPI recovery exceptions](https://documentation.suse.com/en-us/cloudnative/rancher-manager/latest/en/installation-and-upgrade/rollbacks.html)
- Local Bigstack runbook: `bigstack-handbook/kb/cubecos/runbooks/build-rancher-from-source-for-offline-sites.md`

Validation: `python3 tests/test-rancher-maintenance.py` uses command stubs and temporary packages; it makes no network or live cluster changes. A successful test is not a live upgrade/recovery rehearsal.
