# rancher-upgrade.sh 使用手冊

只要把 **`rancher-upgrade.sh`** 複製到 CubeCOS 的 Linux controller，執行 `bash rancher-upgrade.sh` 即可。它包含所有操作，不需要任何其他腳本（舊的 wrapper 腳本已移除）。

1. 線上升級（Online）
2. 離線升級（Offline；缺少的套件或檔案會自動下載）
3. 還原對應的 Rancher 備份後，執行 Rollback
4. 下載離線包
5. 上傳離線包到各 controller 的 registry（`:5080`）
6. 清理 registry（移除舊的 Kubernetes 映像）
7. Preflight 檢查（唯讀；每次線上或離線升級前也會自動先跑）

互動選單的行為：

- 線上升級與下載：從設定的 Rancher chart repository 取得版本，列成編號清單；下載選單只列每個 minor 的最新 patch（2.11.19、2.12.15、2.13.11、2.14.7、2.15.3）。
- 下載選單（選項 4）的清單最後有 `a. all of the above`：輸入 `a` 會依序下載清單中每個版本（每個版本一個套件目錄，共用映像儲存）。「套件大小」與「映像範圍」只問一次，套用到全部。某個版本失敗不會中斷，其餘繼續，最後列出失敗的版本並以非 0 結束；重跑會續傳。這個選項只出現在下載選單，命令列沒有對應的 `all` 參數。
- 離線模式：先列本機已有的套件版本。
- Rollback：列出保留的 Helm 版本。
- 直接按 Enter 會選 v2.11.16（如果清單裡有）。
- CLI 能否下載不會影響這份清單；在命令列明確給版本時，會略過選單。

預設目標版本：**v2.11.16**。可接受的目標版本：**v2.11.16 及以上，沒有上限**。
- 高於 v2.15.3（本工具最後測試過的版本）會印出 NOTE，提醒先讀該版 release notes。
- 版本欄位寫 `latest` 會選 chart repository 裡最新的版本。
- 只要對應的檔案存在，中間的 patch 版本也可以。
- 這只是輸入範圍，**不代表每一組版本搭配都經過相容性認證**。
- 目標版本與目前安裝版本相同時，視為「重新套用」：重新套用 chart 設定並安裝對應的 CLI（會印 NOTE）。
- 下載不需要有運作中的叢集。

```bash
bash rancher-upgrade.sh download v2.11.16 /data/rancher-v2.11.16
bash rancher-upgrade.sh verify v2.11.16 /data/rancher-v2.11.16
bash rancher-upgrade.sh online v2.11.19 /data/rancher-v2.11.19
bash rancher-upgrade.sh offline v2.11.19 /data/rancher-v2.11.19
```

每次升級／rollback 都會用下面這個指令找 controller IP：

```bash
cubectl node list -r control
# cc141,10.32.10.141,control-converged
# cc142,10.32.10.142,control-converged
# cc143,10.32.10.143,control-converged
```

- 第 2 欄是 IP；空白列忽略；格式錯誤的列或 IP 會讓指令停止；重複的 IP 會去除。
- 沒有寫死的 IP，也沒有固定的 controller 數量。
- Helm 動作之前，會把映像推到**每一台** controller 各自的 registry。
- 單一 controller 的升級走同樣的「不多開 pod」（surge-free）rollout，過程中服務會有中斷。

## 與舊腳本的差異

| 舊行為 | 現在的行為 |
| --- | --- |
| online、offline 各有一套實作 | 只有一支 `rancher-upgrade.sh`；舊 wrapper 腳本已移除 |
| 依「能否下載對應 CLI」過濾 chart 版本 | 明確指定目標版本；不再過濾 CLI，也不要求 server 與 CLI 版本一致 |
| 針對特定站台鎖定 2.11.19、三個固定 IP | 預設 2.11.16，2.11.16 以上任意版本，controller 動態探測 |
| 離線檔案缺少就直接失敗 | 缺少的檔案自動以 HTTPS 下載；checksum 損毀則停止，不會悄悄覆蓋證據 |
| 自動 `helm --atomic` rollback | 不做可能傷資料的自動 rollback；還原備份後才做有防護的 Helm rollback |
| 只在 Helm 之前、單節點才調整 rollout | 所有節點數都在 Helm 之後調整，並保留必要的 anti-affinity |
| CLI 同步失敗就算 server 升級失敗 | CLI 下載、安裝、同步都是選用；CLI 不可用就保留原本的 CLI |

請直接呼叫 `rancher-upgrade.sh`：

```bash
bash rancher-upgrade.sh v2.11.19                   # online
bash rancher-upgrade.sh offline v2.11.19 /data/package
bash rancher-upgrade.sh download v2.11.16 /data/rancher-offline-v2.11.16
```

舊的 Docker `manifest.tsv` 格式套件不會被匯入成 OCI 封存檔：缺少新格式的清單時，會觸發新格式的下載。沒有網路時，請保留舊套件不要動。

## 套件、網路備援與 CLI

需求：Bash、Python **3.9+**、Helm 3、skopeo、curl、GNU sha256sum／find／sort／xargs。升級與 rollback 另外需要 kubectl、cubectl、jq。在 Linux／amd64 上執行。Rancher 2.12 以上需要 Helm 3.18 以上；請使用目標版本支援的 Helm 版本。

預設來源是 Prime 的 chart 與映像通道，因為較新的 patch（例如 2.11.16）不會發佈到 Docker Hub。預設值：

- `CHART_REPO=https://charts.rancher.com/server-charts/prime`
- `ASSET_BASE=https://prime.ribs.rancher.io/rancher`
- `SOURCE_REGISTRY=registry.rancher.com`

套件目錄結構（預設 `/mnt/cephfs/glance/rancher-images`；該目錄不存在時退回 `./rancher-images`；用 `OFFLINE_ROOT` 覆寫）：所有版本共用一個資料夾，每個映像只存一份。

```
rancher-images/
  images/                 # 共用儲存：每個映像一個 <repo>_<tag>.tar，所有版本共用
  v2.13.11/  images -> ../images, rancher-2.13.11.tgz, images.tsv, SHA256SUMS, ...
  v2.14.7/   images -> ../images, ...
```

- `rancher-images/images` 裡已有的映像，只有在它目前的 SHA-256 與這個版本或其他版本的清單吻合時才會重用，不會重新下載。
- 搬運時要整個 `rancher-images/` 資料夾一起帶：`rsync -a rancher-images/ host:/root/rancher-images/`，或 `tar -cf rancher-images.tar rancher-images`（相對路徑的符號連結會保留；不要再 gzip，映像層本身已壓縮）。
- 舊的 `rancher-offline-vX` 資料夾（有實際的 `images/` 目錄）仍可使用。

### 套件範圍與瘦身選項

- `SCOPE=openstack`（預設；選單選項 1）：`rancher-images.txt` 去掉 Azure、GKE、Alibaba、vSphere、Harvester，以及 AWS 的 operator、CAPI、CCM、CSI 映像（v2.15.3：196 個中留 175 個）。
- `SCOPE=openstack-aws`（選單選項 2）：同上，但保留 `eks-operator`、`cluster-api-aws-controller`、`mirrored-cilium-operator-aws`（v2.15.3：196 個中留 178 個）。
- 兩種 openstack 範圍還會依該版本的 `rancher-images-sources.txt`，去掉只被 Apps & Marketplace chart 使用的映像（monitoring、logging、Istio、Longhorn、NeuVector、compliance、alerting、Elemental…）。同時被核心、RKE2、K3s 用到的映像會保留，`shell` 與 `kuberlr-kubectl` 也保留。`MARKETPLACE=yes` 全部保留。2.12.15→2.15.3 的不重複映像數：1323 → 1205。
- `K8S_MIN=1.35`（任何範圍）：去掉綁定舊 Kubernetes minor 的下游映像：`hardened-kubernetes`、`rke2-runtime`、`rke2-upgrade`、`rke2-cloud-provider`、`k3s-upgrade`、`system-agent-installer-rke2/k3s`、`appco-kubernetes-cluster-autoscaler`。預設全部保留。下游叢集一次只能升一個 Kubernetes minor，所以最舊的下游叢集到目標版本之間的每個 minor 都要保留。以 openstack、不含 marketplace、`K8S_MIN=1.35` 計算，2.12.15→2.15.3 為 841 個不重複映像（54.7 GB，原為 98.7 GB）。
- `SCOPE=full`：目標版本完整的 `rancher-images.txt`（Linux／amd64）。需要足夠的磁碟與下載時間，清單上可能有數百個映像。
- `SCOPE=management`：僅限 2.11 的部分管理元件，不是完整的離線佈建套件。2.12 以上元件不同，會被拒絕。

### Slim（預設）與 Full

**`download`、`offline`、`online` 預設都是 slim。** `--full`（寫在參數的任何位置，或選單中「套件大小」問題選 2）會關閉 slim。它與 `SCOPE` 互相獨立。

- **只保留指定的 Kubernetes patch**（`K8S_PATCHES`）：
  - 預設 `1.30.12 1.30.13 1.30.14 1.31.12 1.31.13 1.31.14 1.32.11 1.32.12 1.32.13`；每個 patch 的所有 revision 都保留，例如 `v1.30.14-k3s1` 與 `v1.30.14-k3s2`。
  - 作用對象：`hardened-kubernetes`、`rke2-runtime`、`rke2-upgrade`、`k3s-upgrade`、`system-agent-installer-rke2/k3s`。`rke2-cloud-provider` 與 autoscaler 有自己的版本號，只依列出的 minor 篩選。
  - `K8S_PATCHES=`（設成空）保留所有 patch；`K8S_LATEST=yes`（每個 minor 只留最新 patch）仍可單獨使用。
  - 在其他 patch 上的叢集（例如 RKE2 v1.32.4）會繼續運作，但在升到清單內的 patch 之前，無法用這個套件升級或新建。
- **cilium 是唯一的 CNI**（`CILIUM_ONLY=yes`）：
  - 移除 Calico、Canal、Flannel（`calico-cni`、`hardened-calico`、`mirrored-calico-*`、`hardened-flannel`、`mirrored-flannel-flannel`、`flannel-cni`），以及次要網路元件 Multus、Whereabouts、`hardened-cni-plugins`。
  - `kube-vip` 保留（它不是 CNI）。
  - RKE2 預設 CNI 是 canal，所以**每個叢集都必須用 `cni: cilium` 建立**；使用 calico、canal、flannel、multus 的叢集會拉不到映像。k3s 內建 flannel，不受影響。
  - `CILIUM_ONLY=no` 可覆寫。
- `--full`：下載所有 patch 與所有 CNI。
- slim／full 記錄在 `mode.txt`。沒有這個檔案的套件視為 full；已存在的 slim 套件不能用在 `--full`（反之亦然），請改用另一個 `OFFLINE_ROOT`。

```bash
SCOPE=management bash rancher-upgrade.sh download v2.11.19 /data/management-2.11.19
UPDATE_CLI=yes CLI_VERSION=2.11.3 bash rancher-upgrade.sh download v2.11.16 /data/new-package
```

### Rancher CLI

- 每個套件都帶有對應版本的 Rancher CLI（`cli.tgz` 與 `cli-version.txt`，例如 v2.14.7 的套件就帶 v2.14.7）。對既有套件重跑 `download` 會補上缺少的 CLI，不會重新下載映像。
- 升級時會在**所有 controller** 安裝它，所以 `rancher -v` 會和 server 一致。`UPDATE_CLI=no` 兩者都跳過；`CLI_VERSION=x.y.z` 可指定別的 CLI。CLI 取不到時，套件仍會建立，並保留原本的 CLI。腳本不保證另外指定的 CLI 版本與 API 相容，請依你的作業流程自行評估。
- **舊 CLI 的處理**：每台 controller 上原本的 `/usr/local/bin/rancher` 會先改名為 `/usr/local/bin/rancher-<舊版本>`（不含 `v`，例如 `rancher-2.11.2`；版本沒變就不改名），再安裝並同步新 CLI；沒回應的節點會警告。要換回舊版：`mv /usr/local/bin/rancher-2.11.2 /usr/local/bin/rancher`。

### 線上、離線與套件驗證

- 線上模式會先下載並驗證套件，之後與離線模式走同一條「經由 registry」的升級路徑。有效的快取套件會重用，包含它記錄的範圍；要換範圍或 CLI 設定，請用新的目錄。
- 離線模式在套件完整時不會對外連線。缺少必要檔案時會嘗試下載；沒有網路就在 Helm 之前停止。套件損毀會被拒絕，必須由你自己決定隔離或更換。
- SHA-256 涵蓋 chart、清單和被引用的映像；Rancher chart 另外與官方 index 的 digest 比對。中斷的下載使用 `.part` 檔；沒驗證過的殘留映像封存檔會重新抓取。
- 完整映像清單**不包含**每一個第三方應用、自訂映像、備份儲存設定或 Kubernetes 主機上的 binary，請另外準備。斷網前也要先準備並安裝與版本相容的 Rancher Backup operator 與其 chart；它的映像可能在套件裡，但腳本不會替你安裝或設定這個 operator。

## Preflight 檢查

`bash rancher-upgrade.sh preflight v2.11.19 [BUNDLE]`（選單 7）是唯讀的，`online` 與 `offline` 會先自動執行。它會跑**所有**檢查項目，印出一張表，並列出每個問題該怎麼處理：

```
  OK    controllers          3: 10.32.10.141 10.32.10.142 10.32.10.143
  WARN  downstream clusters  not Ready/Connected: bad(Ready=True Connected=False)
  FAIL  registry 10.32.10.142 :5080 does not answer; image upload would stop
Preflight: 4 OK, 1 WARN, 1 FAIL.
What to do:
  - registry 10.32.10.142: on 10.32.10.142: docker ps -a | grep registry; docker start registry
```

| 等級 | 意義 | 項目 |
| --- | --- | --- |
| FAIL | 升級會停止或壞掉；整個流程停止 | 缺指令；controller 探測失敗；kubectl 連不到叢集；Rancher pod 沒有完成 rollout；版本路徑不合法（跳 minor、目標比現行舊）；目標 2.12 以上但 Helm 低於 3.18；沒有套件、套件損毀、或缺檔且沒有網路；任一 controller 的 `:5080` registry 沒回應；找不到 `k3s`（`SKIP_ETCD_SNAPSHOT=yes` 時除外） |
| WARN | 升級會繼續，但有東西降級了 | k3s 節點 NotReady；套件沒有 CLI；缺檔但有網路（會下載）；某台 controller 的剩餘磁碟小於套件大小；下游叢集不是 Ready／Connected（etcd snapshot 時會跳過）；叢集有未完成的變更（`Updated` 不是 True，例如 "waiting for etcd snapshot"）；`ETCD_BACKUP_DIR` 不可寫；沒有 `BACKUP_NAME`；`SKIP_ETCD_SNAPSHOT=yes` |

- `PREFLIGHT=warn`：FAIL 項目也放行（印警告）；`PREFLIGHT=skip`：不執行 preflight。
- 不會重新計算 hash（要用 `--verify`）。
- **偵測不到**：下游節點的 `rancher-system-agent` 已停止套用 plan，但叢集仍顯示 `Updated=True` 的情況。

## 自動 etcd snapshot

每次 `online` 或 `offline` 升級，在映像驗證完成之後、`helm upgrade` 之前，會在**執行腳本的那台 controller** 執行 `k3s etcd-snapshot save --name pre-rancher-<from>-to-<to>-<時間>`。

- snapshot 失敗，或儲存後列不出來，升級就在改動任何東西之前停止。
- snapshot 名稱會印出來，記錄在復原紀錄（`etcd-snapshot` 檔），也在最後一行重複。
- `SKIP_ETCD_SNAPSHOT=yes` 可跳過（不建議）。
- 需要使用內嵌 etcd 的 k3s；如果是 sqlite，或是在沒有 `k3s` 的工作站上執行，請用跳過變數並自行備份。
- 還原 snapshot 會影響該 k3s 叢集上的所有工作負載。

## 下游叢集 etcd snapshot

本機 snapshot 之後，`online`／`offline` 會請 Rancher 對**每個由 Rancher 佈建的下游叢集**做 snapshot（`spec.rkeConfig.etcdSnapshotCreate.generation + 1`，等同 UI 的 Take Snapshot）：

1. 等每個 etcd 節點產生新的 `etcdsnapshots.rke.cattle.io`（`SNAPSHOT_WAIT`，預設 600 秒，**所有叢集共用這一份時間**，不是每個叢集各 600 秒）。
2. 把每個節點本機的 snapshot 複製到 `ETCD_BACKUP_DIR`（預設 `/mnt/cephfs/k8s`），路徑是 `<叢集>/<yyyymmdd-hhmmss>/<snapshot 檔>`。
3. 複製經由節點自己的 SSH 進行（使用該 machine 的 `-machine-state` secret 內的金鑰，方式同 `rancher-operation.sh --connect`），而且只有在位元組數與節點上 `stat` 的結果相符時才保留。
4. 已經在 S3 上的 snapshot 不會複製。

Rancher 升級會重啟每個下游節點上的 RKE2，所以萬一有節點恢復後損壞，這就是復原點。

這一步**永遠不會讓升級停止**：

- 叢集不是 Ready／Connected、Rancher 拒絕請求、時間內沒有產生 snapshot（或只有部分 etcd 節點產生）、或複製失敗，都會跳過並警告。
- 結束時（升級後會再印一次）會有 `NOTICE ... SAVE THE LOGS` 區塊列出這些叢集，並指出本次的 log。請保留這份 log 與復原紀錄：它們記錄升級前叢集的狀態，以及節點上有哪些 snapshot。
- 名稱會寫入復原紀錄（`downstream-etcd-snapshots.txt`）。
- `DOWNSTREAM_ETCD_SNAPSHOT=no` 跳過這一步。
- 不是由 Rancher 佈建的匯入叢集沒有 `rkeConfig`，不在涵蓋範圍內，請直接在節點上備份。

## 在背景執行（預設，不需要 tmux）

CubeCOS 沒有 tmux／screen。`online`／`offline` 在終端機執行時：先在前景跑 preflight 並問 `Proceed`，確認後腳本自動改成背景執行（`setsid nohup`），輸出寫到 `$LOG_DIR/rancher-upgrade-<action>-v<版本>-<時間>.out`，目前視窗即時顯示。Ctrl-C 或 SSH 斷線只結束顯示，升級繼續；重新 ssh 後 `tail -f <.out 檔>`。完整 log 仍在 `/var/log/kubernetes/rancher-upgrade-*.log`。

- `DETACH=no`：關閉，在目前視窗執行。
- 已在 tmux／screen 內，或沒有終端機（stdin 不是 tty）：在原處執行。
- 背景階段不再提問，`APPLY=yes` 與 `PREFLIGHT=skip` 由腳本帶入；升級前提的環境變數（`COMPATIBILITY_REVIEWED` 等）要先 `export`。

## 計時

每次執行結束（成功或失敗）都會在最後印一行總耗時與起訖時間，也寫進 log，例如 `offline v2.12.16 finished: total 14m02s (2026-12-16 11:29:00 CST -> 2026-12-16 11:43:02 CST)`，失敗是 `STOPPED (exit N)`。這是整次執行的牆上時間，含互動提問的等待；`download`、`upload`、`clean`、`verify`、`preflight` 也一樣。

## 升級前提

```bash
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
export COMPATIBILITY_REVIEWED=yes
export DOWNSTREAM_IMAGES_READY=yes
export BACKUP_NAME=my-fresh-preupgrade-backup
export BACKUP_FILE=/secure/off-cluster-copy/backup.tar.gz
export RESTORE_TESTED=yes
# 只有相鄰 minor 的升級，且確認過 latest-patch 順序之後：
export LATEST_PATCH_PATH_REVIEWED=yes
# 不互動執行，在確認過目標版本之後：
APPLY=yes bash rancher-upgrade.sh offline v2.11.19 /data/rancher-v2.11.19
```

這些旗標用來**記錄你已做過的檢查**，不能取代檢查本身。

- 腳本會檢查有一個 Ready 的 Backup 資源，但你必須自己確保本機的備份檔是**對應的最新檔案**，並且已演練過還原。
- 加密設定要另外保存。
- 請保留舊的 server、agent、companion 映像、原本的 chart、Helm 歷史，以及另外一份 K3s etcd snapshot 與 server token，以備災難復原。
- etcd 還原會影響本機 Kubernetes 上的所有工作負載。

`COMPATIBILITY_REVIEWED` 涵蓋：支援生命週期、本機與下游的 Kubernetes 版本、作業系統與平台支援、Bigstack 自訂映像的替換、CMP 整合。

- 升級不能跳過 minor。相鄰 minor 的升級，在設定 `LATEST_PATCH_PATH_REVIEWED` 之前，請先用最新的 release 資訊確認來源與目標都是各自的最新 patch。
- 如果最新 patch 超出本工具要求的範圍，不要用舊 patch 繞過受支援的路徑；請先修正範圍或計畫。
- **腳本不會自動升級 Kubernetes。**

> **先前檢查過的 K3s 1.32／CubeCMP 站台，不可假設已經準備好升到 2.14／2.15。** Bigstack 文件指出 Kubernetes 1.32 已失去支援，且內嵌的 provisioning CAPI 已移除。Rancher Turtles 遷移與基礎設施變更需要另外的計畫。

### Registry 與映像

- 本機 registry 預設：controller IP 加 `:5080`、HTTP（`REGISTRY_TLS_VERIFY=false`）、server 映像 `localhost:5080/rancher/rancher`。需要改的話，`REGISTRY_PORT` 與 `SERVER_IMAGE` 要一起改。
- 選用的 `SYSTEM_DEFAULT_REGISTRY` 會覆寫 Helm 設定；沒設就保留既有的值。
- 請確認所有本機與下游的 mirror 都涵蓋 `docker.io` 與 `registry.rancher.com`，並分別準備下游 registry。
- **每台 controller 各跑自己的 `registry:2`，資料存在本機磁碟（不共用）**，所以映像要推到每一個 controller IP，不能只推 VIP。
- `upload`（選單 5）只上傳已驗證的套件，不升級：`bash rancher-upgrade.sh upload v2.15.3`（使用 `/mnt/cephfs/glance/rancher-images/v2.15.3`，用 cubectl 探測 controller），或在沒有 cubectl 的主機上用 `REGISTRY_HOSTS='ip1 ip2 ip3'`。
- 腳本只會把映像放進 controller 的 registry；controller 的 localhost 位址對下游節點不是可用的 registry 位址。它不會變更 registry 的認證。

### registry.rancher.com mirror

`upgrade` 在 Helm 之前，會在**每台 controller** 加上 `registry.rancher.com` → `http://localhost:5080` 的 mirror：

- 寫在 k3s 的 `certs.d/registry.rancher.com/hosts.toml`（下一次拉取就生效，不用重啟 k3s），並寫入 `/etc/rancher/k3s/registries.yaml` 與 `/opt/k3s/registries.yaml`，重啟後依然有效。
- 原因：2.14 以上的 Prime Turtles／CAPI provider 把 `registry.rancher.com` 的映像寫死（例如 `cluster-api-controller`），否則會卡在 `ContainerCreating`。
- 這個動作是冪等的；只要有任何一台 controller 沒有確認 mirror，升級就停止。
- **較舊的 k3s**（例如 CubeCOS 3.1.0、k3s v1.26.6）沒有 `config_path`，只在啟動時讀 mirror：腳本會在每台 controller 預先給套件內的 `rancher/turtles*` 與 `rancher/cluster-api-*` 映像加上 tag（`k3s ctr -n k8s.io images tag --force localhost:5080/<img> registry.rancher.com/<img>`），讓 CAPI 不用重啟就能起來，並警告：之後要在方便的時候逐台 `systemctl restart k3s`（一次一台），才能讓 mirror 對其他映像也永久生效。
- rollout 之後，`upgrade` 最多等約 10 分鐘讓 `cattle-capi-system/capi-controller-manager`（2.14 以上）就緒，並列出卡在 `ErrImagePull`／`ImagePullBackOff` 的 pod。這些都只是警告，server 已經升級完成。

### Helm 值與 rollout

- 使用者的 Helm 值會保存，並搭配明確的目標映像與 tag 重新套用；chart 的新預設值正常合併；渲染出來的 manifest 會與實際的 Kubernetes 版本比對。
- Helm 之後 rollout 策略會調成 `maxSurge=0`／`maxUnavailable=1`。
- 進度每 `WAIT` 秒顯示一次（預設 10），`HELM_TIMEOUT=15m`；rollout 失敗會回傳非零。
- 不會因為更新 CLI 而悄悄改選另一個 Rancher server 版本。

## Rollback

這個選項完成的是**以備份為基礎的復原**中的 Helm 階段，**不是**任意版本降級。它需要：

- 對應那次升級所保存的復原目錄；
- 保留下來的 Helm revision；
- 已完成且相符的 Restore 資源；
- 每個 registry 裡都有舊的映像。

沒有這類紀錄的既有歷史安裝，請走官方的手動復原程序；腳本不會憑空捏造。

1. 停止管理性的變更，使用直連叢集的 kubeconfig，並依官方的同叢集備份還原流程進行（包括把 Rancher 縮到 0、選擇真正的備份儲存與加密設定）。
2. 處理好所有與版本相關的復原前提。從 2.14 以上退回 2.13 以下，會遇到 CAPI CRD 的 storage-version 問題；還原之前，請先做官方的清理或遷移程序。不要在線上站台盲目執行清理。
3. 等 Restore 顯示 Ready 並有完成時間戳記。確認備份檔與復原紀錄相符，且還原後的版本與目前的 Kubernetes 版本及支援生命週期相容。
4. 完成 Helm rollback：

```bash
RECOVERY_DIR=/var/log/kubernetes/rancher-recovery-2.11.16-XXXXXX \
RESTORE_NAME=restore-preupgrade \
ROLLBACK_IMAGES_READY=yes COMPATIBILITY_REVIEWED=yes \
APPLY=yes bash rancher-upgrade.sh rollback v2.11.16
```

- 已審查過的跨 minor 復原，還要設 `CROSS_MINOR_RECOVERY_REVIEWED=yes`。這個確認**不會**替你做 CAPI 清理，也不代表每一組跨 minor 都受支援。
- 預設的 revision 取自升級前保存的歷史；`ROLLBACK_REVISION` 可以選另一個保留的 revision，但它的 app version 必須與要求的目標相符。
- Restore 必須與保存的備份檔名相符、屬於同一個叢集、已處理過最新的 generation，且沒有忽略還原錯誤。
- 腳本**不會**自動建立 Restore 資源，也不會刪除 CAPI CRD。Helm rollback 之後會重新套用 rollout 策略、等 Rancher 起來、檢查 server-version。請自行驗證 Fleet／webhook 的協調、CMP／SAML、以及所有下游連線。Rancher 備份不會還原下游的應用資料。

## 參考資料

- [官方升級順序](https://documentation.suse.com/en-us/cloudnative/rancher-manager/latest/en/installation-and-upgrade/upgrades.html)
- [官方以備份為基礎的 rollback 與 CAPI 復原例外](https://documentation.suse.com/en-us/cloudnative/rancher-manager/latest/en/installation-and-upgrade/rollbacks.html)
- Bigstack 內部 runbook：`bigstack-handbook/kb/cubecos/runbooks/build-rancher-from-source-for-offline-sites.md`

## 驗證

`python3 tests/test-rancher-maintenance.py` 使用指令替身（stub）與暫存套件，不會連網，也不會改動任何實際的叢集。測試通過**不等於**做過實際的升級或復原演練。
