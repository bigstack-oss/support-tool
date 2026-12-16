# k8s-status.sh 使用手冊

在 **Rancher 建出來的下游 RKE2 節點（VM）內**執行，回答「這台節點卡在哪、為什麼」。從開機、cloud-init、Rancher agent、registry mirror、rke2 服務、image 拉取，一路查到 node／pod 與 cattle-cluster-agent，每一項印 `[OK]` / `[INFO]` / `[WARN]` / `[ERROR]`。

> 預設唯讀。只有 `--retry`、`--retry-hard`、`--revert` 會改東西，後兩者會中斷節點上的 pod，執行前會問 `yes`。

## 1. 什麼時候用

| 情況 | 用什麼 |
|---|---|
| VM 已開機，但 cluster 一直停在 Waiting／Provisioning，想知道卡哪 | 直接跑 `sudo bash k8s-status.sh`；要持續看用 `--watch` |
| 不確定這台能不能連外網、是線上還是離線站點 | `--net` |
| image 拉不到（ErrImagePull／ImagePullBackOff），要知道缺哪些 | `--missing` → 帶去離線站點補（見 `rancher-operation.sh --download / --upload`） |
| image 補進 registry 之後，想立刻重拉，不等 kubelet 退避 | `--retry` |
| 想把這個 cluster 用到的 image 整理成清單，預先備好下一個站點 | `--used` |
| `--watch` 自動停下，提示 stale etcd；或 rke2-server 一直重啟並出現 `failed to reconcile with local datastore` | `--retry-hard` |
| etcd 資料毀損（例如 bbolt：`Page expected to be ... but self identifies as 0`），要退回 snapshot | `--revert` |
| 在 CubeCOS controller 上，想對下游 VM 一次檢查多台 | 用 `rancher-operation.sh --node-cmd <cluster> all -- sudo bash k8s-status.sh`（見 README） |
| 是 CubeCOS 層的問題（VM 建不起來、machine 一直刪了重建） | 不適用，用 `rancher-operation.sh --watch / --debug` |

## 2. 怎麼把腳本放到 VM

- 在 controller：`bash rancher-operation.sh --connect <cluster> <machine>` 會自動把 `k8s-status.sh` 複製到 VM 家目錄並 ssh 進去；或 `--connect <cluster> <machine> -- sudo bash k8s-status.sh` 直接執行（非互動，`--retry-hard`、`--revert` 要加 `--yes`）。
- 在工作站：`bash k8s-node-ssh.sh -f <kubeconfig> <machine> -- sudo bash k8s-status.sh`（見 [k8s-node-ssh.md](k8s-node-ssh.md)）。
- 需要 root（`sudo`）與 bash 4；`--missing` 另需 `jq`（沒有時只讀 containerd log，pod 的 image 會略過）。

## 3. 動作

| 指令 | 作用 | 會改東西嗎 |
|---|---|---|
| `sudo bash k8s-status.sh` | 檢查一次。有 `[ERROR]` 時 exit 1，否則 exit 0 | 不會 |
| `--watch` | 每 `INTERVAL`（預設 5 秒）重查，只印新訊息，Ctrl-C 結束。偵測到 stale etcd 會自動停止（見 4.2） | 不會 |
| `--net` | 只做連外檢查，見 4.1 | 不會 |
| `--missing [FILE]` | 輸出拉不到、**目前仍不存在**的 image，預設 `missing-images.txt`。來源：containerd log 的 `PullImage … failed`，加上 pod 狀態為 ErrImagePull／ImagePullBackOff 的 image。已經拉成功的會濾掉 | 只寫檔 |
| `--used [FILE]` | 輸出本機 containerd 的 image 加上全 cluster 所有 pod（含 initContainer）用到的 image，預設 `used-images.txt`；pod 部分要在 server 節點跑 | 只寫檔 |
| `--retry` | server 節點：刪掉 ErrImagePull／ImagePullBackOff 的 pod，讓 controller 重建、立刻重拉。worker 節點（沒有 kubeconfig）：直接 `crictl pull` 失敗的 image，kubelet 下次重試就會起來（最久 5 分鐘） | 會（重啟 pod） |
| `--retry-hard [--yes]` | 停 rke2-server／agent → `rke2-killall.sh` → 確認 etcd、kube-apiserver、containerd-shim 都結束 → `start --no-block`。有殘留程序就**不啟動** | 會，本節點**所有 pod 中斷**；單一 master 等於整個 API 停 |
| `--revert [SNAPSHOT] [--yes]` | 從本機 etcd snapshot 還原，見 4.3 | 會，snapshot 之後的資料全部消失 |

輸出的 image 名稱一律完整（`rancher/x` → `docker.io/rancher/x`），可直接給 `rancher-operation.sh --download` 或 `--verify`。

## 4. 各功能細節

### 4.1 一般檢查的順序與意義

主機 → 連外 → cloud-init → rancher-system-agent → registry mirror → rke2 服務 → image 拉取 → node／pod → cattle-cluster-agent。

| 檢查 | 看什麼 | 常見 `[ERROR]`／`[WARN]` 與意思 |
|---|---|---|
| 主機 | hostname 可否解析、`resolv.conf` 有無 nameserver、`/var/lib` 使用率、NTP 同步 | `/var/lib N% full`（≥90%，ERROR）；沒有 nameserver（子網沒 DNS，docker.io 等名稱會失敗，mirror 要用 IP）；時鐘未同步（憑證可能失敗） |
| 連外 | 預設路由、nameserver、rke2 proxy；docker.io、registry.k8s.io、quay.io、registry.rancher.com、nvcr.io 各自的 DNS 與 HTTPS（IP、HTTP 狀態、回應時間） | 全部連不到只算 `[WARN]`：離線站點靠 mirror。HTTP 401 屬正常（代表連得到）。`NET_URLS` 可改清單；一般檢查與 `--watch` 只跑一次 |
| cloud-init | done／running／error | error：看 `/var/log/cloud-init-output.log`（agent 安裝來自 userdata） |
| rancher-system-agent | 有無在跑、是否已註冊、Rancher `/ping` 是否通 | agent 沒在跑＝還沒安裝或註冊失敗，回頭看 cloud-init；`Rancher …/ping unreachable`＝DNS、路由或防火牆 |
| registry mirror | `registries.yaml` 內每個 mirror 位址能否連 | `registry … unreachable from this node`＝mirror 位址不通；沒有任何 mirror＝image 直接走網際網路 |
| rke2 服務 | rke2-server／rke2-agent 是否 active、最近 `SINCE`（預設 15 分鐘）的 error／fatal | 已過濾雜訊（learner management、runtime core not ready、Waiting for、retrying 等） |
| image 拉取 | containerd log 的 `PullImage … failed`，只報**仍不存在**的 image | `image pull failed: <ref> -- <原因>` |
| node／pod | `/readyz`、node Ready、非 Running／Completed 的 pod；CrashLoop 附最後 2 行 log | 只在 server 節點（有 `rke2.yaml`）才做 |
| cattle-cluster-agent | deployment 是否 available、錯誤 log | 沒有＝尚未部署；不可用時列出 x509、refused、timeout 類錯誤 |

### 4.2 `--watch` 與 stale etcd

`--watch` 偵測到以下三項**同時**成立時自動停止：rke2-server 被 systemd 自動重啟 ≥3 次、最近 2 分鐘 journal 有 `failed to reconcile with local datastore`、etcd 程序仍在。這代表舊的 etcd 程序殘留（containerd-shim 沒隨 rke2 結束），新的 rke2-server 起不來，**等不會好**。照提示執行：

```bash
sudo bash k8s-status.sh --retry-hard      # 先問 yes
sudo bash k8s-status.sh --watch           # 再看
```

`--retry-hard` 之後 systemd 的重啟計數會歸零，所以訊息會暫時消失；journal 裡的舊 fatal 不影響判斷。

### 4.3 `--revert`：還原 etcd

用在 etcd 資料毀損、無法起來，而本機有 snapshot 時。**只能在 server 節點跑**（rke2-server 已 enable）。

```bash
sudo bash k8s-status.sh --revert                                 # 還原最新的 snapshot
sudo bash k8s-status.sh --revert /path/to/snapshot --yes         # 指定檔案，不問
```

- 預設找 `/var/lib/rancher/rke2/server/db/snapshots` 下最新的檔；會先列出最近幾個與還原時間點，要輸入 `yes` 才繼續。
- 流程：停 `rancher-system-agent`（否則 Rancher 會在還原中途重套 plan 把 rke2 拉起來）→ 停 rke2-server → `rke2-killall.sh` → 確認無殘留程序 → `rke2 server --cluster-reset --cluster-reset-restore-path=<snapshot>` → 啟動 rke2-server 與 agent。
- **snapshot 時間點之後寫入 cluster 的資料全部遺失。**
- 還原失敗時 rke2-server 與 agent 維持停止，舊 etcd 資料保留為 `/var/lib/rancher/rke2/server/db/etcd-old-*`。
- 多個 server 節點：在其中一台還原，其餘每台 server 節點要 `systemctl stop rke2-server`、`rm -rf /var/lib/rancher/rke2/server/db`、`systemctl start rke2-server`，讓它重新加入。這部分腳本不處理。

## 5. 常見流程

**離線站點 image 拉不到**

```bash
sudo bash k8s-status.sh --missing missing-images.txt     # 在 VM 上產生清單
# 把清單帶到有網路的主機：
bash rancher-operation.sh --download missing-images.txt
# 搬到離線 controller：
bash rancher-operation.sh --upload
# 回 VM：
sudo bash k8s-status.sh --retry
sudo bash k8s-status.sh --watch
```

**為下一個站點預先備 image**：在已經正常的 cluster 上 `sudo bash k8s-status.sh --used`，再走 `--download` → 搬運 → `--upload`。

## 6. 環境變數

| 變數 | 預設 | 作用 |
|---|---|---|
| `INTERVAL` | `5` | `--watch` 重查秒數 |
| `SINCE` | `15min` | rke2 journal 往前看多久 |
| `NET_URLS` | docker.io、registry.k8s.io、quay.io、registry.rancher.com、nvcr.io 的 `/v2/` | `--net` 與連外檢查的網址清單 |
| `NET_TIMEOUT` | `5` | 連外檢查每個網址的逾時秒數 |
| `KUBECTL_INSECURE_SKIP_TLS_VERIFY` | `no` | 設 `yes` 暫時略過 API 憑證驗證（不安全，只用於診斷，會印 WARN）：`sudo env KUBECTL_INSECURE_SKIP_TLS_VERIFY=yes bash k8s-status.sh` |
| `ROOT` | 空 | 測試用，檔案路徑前綴，平常不要設 |

## 7. Exit code

0：最後一輪沒有 `[ERROR]`（動作類選項為成功）；1：有 `[ERROR]`，或動作失敗／被取消。`--watch` 因 stale etcd 停止時也是 1。

## 8. 限制

- 只在**下游 RKE2 節點**有意義；不是用來檢查 CubeCOS 本身或 local k3s。
- 不寫 log 檔，只印畫面；經 `rancher-operation.sh --node-cmd` 執行時輸出會進 controller 的 log，經 `--connect -- …` 不會。
- 沒有 kubeconfig 的 worker 只做主機、agent、registry、rke2、image 檢查，不做 node／pod／cattle-cluster-agent。
- `--revert` 的多 server 節點流程與 `--retry-hard` 之外的恢復動作要自己做。
