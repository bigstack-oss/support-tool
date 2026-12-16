# k3s-upgrade.sh 使用手冊

升級 CubeCOS／Rancher 所在的 **local k3s 叢集**（1cc 或 3cc），一次升一個 minor，一路升到目標版本。腳本單檔、獨立，不需要其他腳本。

> 狀態：單節點流程只用模擬環境（假 kubectl、k3s、systemctl）測過，沒有用這支腳本在真實 CubeCOS 上跑過。**多節點（ssh／scp）流程尚未在實機驗證**，3cc 請先用 `--dry-run`，並在維護時段執行。

## 1. 什麼時候用

| 情況 | 是否適用 |
|---|---|
| 舊 CubeCOS（例如 3.1.0）的 k3s 還是 v1.26.6，要升到 Rancher 新版支援的版本 | 適用 |
| 沒有新韌體可換，但要先升 k3s | 適用 |
| 新韌體已內建升級流程（`hex_sdk k3s_upgrade_ladder`） | 優先用韌體，不要再用這支 |
| Rancher 建出來的**下游** k3s／RKE2 叢集 | 不適用（在 Rancher UI 升級） |

k3s **一次只能升一個 minor，不能跳**。例如 1.26 → 1.29 要經過 1.27、1.28、1.29，腳本會自動逐級處理。

## 2. 兩個動作

```
k3s-upgrade.sh download [DIR] [all|MINOR...]
k3s-upgrade.sh upgrade [DIR] [--to 1.29] [--dry-run] [--yes]
k3s-upgrade.sh preflight [DIR] [--to 1.29]     # 等同 upgrade --dry-run，只檢查
k3s-upgrade.sh                                 # 不帶參數：互動選單
k3s-upgrade.sh --version | --help
```

### 互動選單（比照 rancher-upgrade.sh）

在終端機直接執行 `bash k3s-upgrade.sh`（不帶參數）會出現選單：

```
1. Upgrade k3s (one minor at a time)
2. Download k3s packages (online host)
3. Preflight check (read-only, upgrade --dry-run)
Select [1-3]:
```

| 選項 | 之後會問 | 結果 |
|---|---|---|
| 1 升級 | 套件目錄（Enter = 預設目錄）→ 列出目錄裡每個 minor 的版本，選要升到第幾個（Enter = 最高） | 跑 `upgrade DIR --to <minor>`，先做 preflight，再問 `Proceed? [y/N]`，回答後自動背景執行 |
| 2 下載 | 下載目錄 → minor 範圍：1 = 1.27–1.32（預設）、2 = 全部、3 = 自己輸入（例如 `1.31 1.32`） | 跑 `download` |
| 3 Preflight | 同選項 1 | 只檢查，不改任何東西 |

沒有終端機（pipe、cron）又不帶參數時，只印用法並以非 0 結束，不會等待輸入。帶參數的用法跟以前完全一樣。

| 動作 | 在哪裡跑 | 做什麼 |
|---|---|---|
| `download` | 有網路的主機（Mac 或 Linux） | 從官方抓每個 minor 最新 patch 的 `k3s` binary、airgap 映像、checksum，放進 `DIR` |
| `upgrade` | k3s controller，root | 讀 `DIR`，一次一台、一級一級升 |

## 3. 準備：下載

`download` 與 `upgrade` 的目錄預設為 `/mnt/cephfs/glance/k3s-images`（該路徑不存在時退回 `./k3s-images`；用 `K3S_LADDER_DIR` 覆寫，或在指令中直接給目錄）。以下範例用 `~/k3s-images` 示範自訂目錄。

```bash
# 預設：1.27 1.28 1.29 1.30 1.31 1.32
bash k3s-upgrade.sh download ~/k3s-images

# 指定 minor（可多個）
bash k3s-upgrade.sh download ~/k3s-images 1.27 1.28 1.29

# 從 1.27 一直到官方最新 minor
bash k3s-upgrade.sh download ~/k3s-images all

# 只要 binary，不抓 airgap 映像
NO_AIRGAP=yes bash k3s-upgrade.sh download ~/k3s-images 1.27 1.28 1.29
```

- 每個 minor 抓當下官方 channel 的最新 patch，例如 `v1.27.16+k3s1`、`v1.28.15+k3s1`、`v1.29.15+k3s1`。
- 資料夾以 patch 命名，例如 `DIR/v1.27.16/`，裡面有 `k3s`、`k3s-airgap-images-amd64.tar.zst`、`sha256sum-amd64.txt`、`version.txt`。
- 已下載且 checksum 正確的檔案會跳過，可以重複執行補檔。
- 大小約：每個 minor 的 binary 62–70 MB，加 airgap 映像約 130–150 MB。`all` 全部約 2 GB 以上。
- 下載完成後會逐一驗證 checksum，失敗就停止。

把整個資料夾複製到 controller：

```bash
scp -r ~/k3s-images root@<controller>:/root/
```

資料夾路徑只能包含英數字、`.`、`_`、`-`、`/`，否則腳本拒絕執行。

## 4. 升級前確認

1. **Rancher 的支援範圍。** 目標 k3s 版本要在目前 Rancher 版本的支援清單內。Rancher 2.11 最高支援到 k8s 1.32；1.33 以上要先升 Rancher。順序是**先升 Rancher，再升 k3s**。（支援矩陣請對照 SUC／Rancher 官方文件，本手冊未逐版查證。）
2. 所有 control-plane 節點 Ready（`kubectl get nodes`）。
3. 3cc：節點之間要能用金鑰 `ssh root@<其他 controller>`，不能問密碼。
4. 已安排維護時段：每台重啟 k3s 時，Rancher、Keycloak 等服務會短暫中斷（1cc 每一級都有一段中斷；3cc 一次只停一台）。
5. 不需要 tmux／screen（CubeCOS 沒有）。在終端機執行時，回答 `Proceed? [y/N]` 之後腳本會**自動改成背景執行**（`setsid nohup`），輸出寫到 `$LOG_DIR/k3s-upgrade-<時間>.out`，目前的視窗只是即時顯示。Ctrl-C 或 SSH 斷線只會結束顯示，升級繼續；重新 ssh 後用 `tail -f <那個 .out 檔>` 接回。`DETACH=no` 可關閉，改在目前視窗執行。沒有終端機（例如腳本呼叫）時在原處執行，要加 `--yes` 或 `APPLY=yes`。

## 5. 執行

```bash
cd /root
D=/root/k3s-images

# 先看計畫，什麼都不會改
bash k3s-upgrade.sh upgrade $D --to 1.29 --dry-run

# 正式執行（會問 Proceed? [y/N]；加 --yes 或 APPLY=yes 跳過）
bash k3s-upgrade.sh upgrade $D --to 1.29
```

**一定要加 `--to`。** 不加的話，預設升到 `DIR` 裡最高的 minor。如果資料夾是用 `all` 下載的，會一路升到官方最新版，遠超過 Rancher 支援的範圍。

### 5.1 Preflight

每次 `upgrade` 先逐項檢查並印出 `OK` 或 `FAIL`，有任何 FAIL 就停止，不會動任何東西：

```
Preflight, k3s ladder from /root/k3s-images:
  OK    node cc149         v1.26.6+k3s1 Ready
  OK    v1.27.16           checksums match
  OK    v1.28.15           checksums match
  OK    v1.29.15           checksums match
Plan: v1.27.16 v1.28.15 v1.29.15  x 1 node(s): cc149, one node at a time.
```

| 檢查項目 | FAIL 時怎麼辦 |
|---|---|
| 缺 `kubectl`、`jq`（正式執行還要 `systemctl`、root） | 安裝，或在 controller 上執行 |
| `kubectl` 連不到叢集 | 在 k3s controller 上執行，或設 `KUBECONFIG` |
| 節點 NotReady | 先修好該節點 |
| 其他 controller 不能用金鑰 ssh 為 root，或沒有 k3s | 設好 root 金鑰登入 |
| 節點之間差超過 1 個 minor | 先把落後的節點升到同一個 minor（手動） |
| `DIR` 缺某個 minor | 到有網路的主機重新 `download` 補齊 |
| checksum 或檔案不對 | 重新下載該版本 |

### 5.2 逐級升（一次只升一級）

`--to` 是上限，要一級一級確認時，每次把上限加一級：

```bash
bash k3s-upgrade.sh upgrade $D --to 1.27 --yes
kubectl get nodes                       # 確認都是 v1.27.x 且 Ready
bash k3s-upgrade.sh upgrade $D --to 1.28 --yes
kubectl get nodes
bash k3s-upgrade.sh upgrade $D --to 1.29 --yes
```

已升完的節點會自動略過，所以任何時候都可以重跑。

## 6. 腳本做了什麼

**開始前**（只做一次）：在執行腳本的這台做 etcd snapshot，名稱 `pre-k3s-ladder-<時間>`。失敗就停止，什麼都還沒動。

**每一級、每個節點**（一次一台，全部節點到齊才進下一級）：

1. 驗證 checksum，確認 binary 的版本字串就是這一級。
2. `systemctl stop k3s`。
3. 舊 binary 保留為 `<k3s路徑>.<舊版本>`（例如 `/usr/local/bin/k3s.v1.26.6+k3s1`）。
4. 安裝新 binary。
5. 複製 airgap 映像到 `/var/lib/rancher/k3s/agent/images/`。
6. 寫入 `/var/lib/rancher/k3s/cube-k3s-version`。
7. `systemctl start k3s`。
8. 等該節點 Ready、版本正確、`/readyz` 回 ok（預設最多 900 秒）。

**計時**：每個節點每一級完成後印 `<節點> <版本> took 0m57s`；全部結束（或中途失敗）時印總耗時與起訖時間，例如 `Upgrade finished: total 3m07s (2026-12-16 11:40:22 CST -> 2026-12-16 11:43:29 CST)`，失敗時是 `Upgrade STOPPED (exit 1): total …`。從確認 `Proceed?` 之後開始算，不含等你輸入的時間；也會寫進 log。

**全部結束後**：把 Rancher local cluster 的「期望 k3s 版本」同步成實際版本（見第 8 節）。

3cc 的順序：每一級都依序處理每一台，第一台做完且 Ready，才換下一台。遠端節點的檔案會用 `scp` 複製到同一個路徑，再用 `ssh` 執行同樣的步驟。

## 7. 環境變數

| 變數 | 預設 | 說明 |
|---|---|---|
| `APPLY` | `no` | `yes` 等於 `--yes`，不再詢問 |
| `SKIP_ETCD_SNAPSHOT` | `no` | `yes` 跳過升級前的 etcd snapshot（不建議；sqlite 的 k3s 沒有 etcd snapshot，只能這樣跳過） |
| `K3S_STEP_TIMEOUT` | `900` | 每個節點等 Ready 的秒數 |
| `RANCHER_SYNC` | `yes` | `no` 不同步 Rancher 的期望版本 |
| `NO_AIRGAP` | `no` | `download` 時不抓 airgap 映像 |
| `LOG_DIR` | `/var/log/kubernetes` | root 執行 `upgrade` 時，輸出同時寫到 `LOG_DIR/k3s-upgrade-<時間>.log` |
| `KUBECONFIG` | `/etc/rancher/k3s/k3s.yaml` | |
| `K3S_DATA` | `/var/lib/rancher/k3s` | |

## 8. 完成後

```bash
kubectl get nodes -o wide                         # 全部 Ready，版本是目標版本
kubectl get --raw=/readyz
kubectl get pods -A | grep -v -E 'Running|Completed'
kubectl -n cattle-system get pods                 # Rancher 回來了
```

### Rancher UI 的版本警告

手動升級後，Rancher UI 的 local cluster → Edit Config 會顯示舊版本為 "(current)"，並警告 "The selected version is lower than the actual version of this cluster."。

- 原因：Rancher 保存一個「期望版本」（`clusters.management.cattle.io/local` 的 `spec.k3sConfig.kubernetesVersion`），裝機時寫入，手動升級不會更新它。
- 腳本在結束時（包括「沒有事要做」的情況）會把它改成實際版本。檢查：
  ```bash
  kubectl get clusters.management.cattle.io local -o jsonpath='{.spec.k3sConfig.kubernetesVersion}{"\n"}'
  ```
- 腳本沒辦法改時（例如 Rancher 的 webhook 拒絕不在支援清單的版本）只會印警告，升級本身不算失敗。這時**不要在 Edit Config 畫面按 Save**：Rancher 會把你選的版本當成期望版本，透過 system-upgrade-controller 建立升級計畫，可能造成非預期的升降版。
- 這個同步動作的行為，在真實的 Rancher 上是否被接受，尚未驗證。

## 9. 失敗、取消與回復

### 9.1 失敗怎麼辦

| 狀況 | 怎麼辦 |
|---|---|
| Preflight 有 FAIL | 照第 5.1 節處理，什麼都還沒動，修好後重跑 |
| 某節點等不到 Ready（逾時） | 在該節點看 `journalctl -u k3s -n 100`，修好後重跑，已完成的節點會略過 |
| 某節點步驟中途失敗，k3s 停著 | 見 9.3 的 A |
| 升級後要回到升級前的資料 | 見 9.3 的 B |
| 想降回舊 minor | **不支援**。k3s 不能跨 minor 降版，只能還原 etcd snapshot 加舊 binary（9.3 的 B） |

### 9.2 什麼時候需要 `cancel-k3s-upgrade.sh`

`cancel-k3s-upgrade.sh` 處理的是**另一條升級路徑**：有人在 Rancher UI 的 local cluster **Edit Config** 選了 k3s 版本並按 Save。Rancher 會透過 system-upgrade-controller 在 `cattle-system` 建立 `k3s-master-plan`、`k3s-worker-plan` 與 `apply-k3s-(master|worker)-plan-*` 的 job，叢集會被自動升（或降）到那個版本。它**不是** `k3s-upgrade.sh` 的一部分，兩者不整合。

用它的時機：

| 情況 | 動作 |
|---|---|
| UI 按了 Save 之後反悔，`cattle-system` 出現 `k3s-*-plan`，job 的 pod 卡在 Pending | 用 `cancel-k3s-upgrade.sh` |
| 準備用 `k3s-upgrade.sh` 手動升級，但 `kubectl -n cattle-system get plans.upgrade.cattle.io` 看到 `k3s-master-plan` / `k3s-worker-plan` | **先 cancel**。兩條路徑同時動 k3s binary 會互相打架 |
| 只是 UI 出現「selected version is lower than the actual version」警告，沒有 plan | 不需要 cancel。這只是 Rancher 記的期望版本過舊，`k3s-upgrade.sh` 結束時會自動同步（見第 8 節） |
| 升級 job 的 pod 已經在跑（Running／Completed／Error） | 腳本會拒絕，先檢查該 pod，不要硬取消 |

用法（在工作站，需 ssh 到 k3s server）：

```bash
bash cancel-k3s-upgrade.sh root@10.32.1.210            # 預設 dry-run，只列出會做什麼
bash cancel-k3s-upgrade.sh root@10.32.1.210 --apply    # 真的取消
```

它做的事：把 Rancher 的期望版本（`clusters.management.cattle.io/local` 的 `spec.k3sConfig.kubernetesVersion`）改成目前實際版本，刪除 `k3s-master-plan`、`k3s-worker-plan` 與其 job，等最多 60 秒確認 Rancher 沒有重建，並確認 k3s 仍在跑、所有節點 Ready。

安全條件，任一不符就拒絕、什麼都不改：k3s 沒在跑；任一節點不是 Ready；節點版本與本機 k3s binary 版本不同（可能已升到一半）；任何升級 job 的 pod 不是 Pending。

### 9.3 回復（rollback）

`k3s-upgrade.sh` **沒有自動 rollback**。要退回，照下表手動做。

| 情境 | 做法 |
|---|---|
| **A. 該節點的 binary 已換、k3s 還沒成功啟動**（步驟中途失敗） | 舊 binary 已保留為 `<k3s路徑>.<舊版本>`。`systemctl stop k3s`，`mv <k3s路徑>.<舊版本> <k3s路徑>`，把 `/var/lib/rancher/k3s/cube-k3s-version` 寫回舊版本，`systemctl start k3s`。若新版本已經寫過資料（apiserver 已起來過），舊 binary 可能起不來，改走 B |
| **B. 新版本已經跑過，要回到升級前的狀態** | 用升級前自動建立的 etcd snapshot（名稱 `pre-k3s-ladder-<時間>`，`k3s etcd-snapshot ls` 列出）。步驟：1) `systemctl stop k3s`；2) 換回舊 binary（同 A）；3) `k3s server --cluster-reset --cluster-reset-restore-path=<snapshot檔>`；4) 成功後 `systemctl start k3s`。**snapshot 之後寫入的資料全部消失**，整個叢集的工作負載都受影響 |
| **C. 3cc 要做 B** | 在**一台**執行 B。其他 server 節點要停 k3s、清空 `/var/lib/rancher/k3s/server/db`、換回舊 binary，再啟動讓它重新加入 |
| **D. 想降回舊 minor，但沒有 snapshot** | 沒有辦法。k3s 不支援跨 minor 降版 |

注意：B、C 的做法依 k3s 官方的 cluster-reset 流程，**尚未在 CubeCOS 實機驗證**。若 `SKIP_ETCD_SNAPSHOT=yes` 跳過了升級前 snapshot，B 做不了；要退回只能靠自己的備份。維護前建議另外把 snapshot 複製出節點。

## 10. 完全手動的做法

腳本內部做的事如下，沒有腳本時可以照做。3cc 一次一台。

```bash
# 只做一次：備份
k3s etcd-snapshot save --name pre-ladder-$(date +%Y%m%d-%H%M)
kubectl get nodes -o wide

# 每一級（以 1.27 為例），在該節點上、root
V=v1.27.16
cd /root/k3s-images/$V
grep -E ' (k3s|k3s-airgap-images-amd64.tar.zst)$' sha256sum-amd64.txt | sha256sum -c -
./k3s --version | head -1

BIN=$(readlink -f $(command -v k3s))
OLD=$(k3s --version | awk 'NR==1{print $3}')
systemctl stop k3s
cp -a $BIN $BIN.$OLD
install -m 0755 ./k3s $BIN
mkdir -p /var/lib/rancher/k3s/agent/images
cp k3s-airgap-images-amd64.tar.zst /var/lib/rancher/k3s/agent/images/
echo "v1.27.16+k3s1" > /var/lib/rancher/k3s/cube-k3s-version
systemctl start k3s

# 每台做完立刻確認，過了才換下一台
kubectl get nodes
kubectl get --raw=/readyz
```

全部節點到齊再換下一級（`V=v1.28.15`、`v1.29.15`…）。

## 11. 已知限制

- **多節點流程未在實機驗證**（ssh／scp 路徑），含 3cc 的順序與回報。
- `cube-k3s-version` 的內容格式（`v1.27.16+k3s1`）是依內部文件的描述寫入，尚未在實機核對。
- 腳本在節點上用 `sha256sum -c --ignore-missing`，需要 GNU coreutils 8.25 以上，較舊的系統可能不支援。
- 韌體的 `cubectl commitK3s()` 在日後的遷移開機時可能再覆蓋 k3s binary，腳本管不到。
- 只升級 **control-plane（server）節點**；沒有處理單獨的 agent 節點。
- 不處理 ingress-nginx 等附加元件與 Rancher 本身的升級。
- airgap 映像會保留在 `agent/images`，不會自動清除舊檔（同名檔案會被覆蓋）。
