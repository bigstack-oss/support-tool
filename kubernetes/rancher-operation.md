# rancher-operation.sh 使用手冊

在 CubeCOS controller 上操作 Rancher 建出來的**下游 RKE2／K3s cluster**：追進度、查卡住原因、清舊 MachineSet、SSH 進節點、批次下指令、改 registry mirror、離線帶 image。一支腳本十個功能，用第一個參數選。

```bash
bash rancher-operation.sh <--watch|--debug|--fix|--cleanup|--connect|--node-cmd|--repo|--download|--upload|--verify> [參數]
bash rancher-operation.sh --help
```

## 1. 什麼時候用

| 情況 | 功能 |
|---|---|
| cluster 建立中，想看進度與錯誤（像 UI 的 log） | `--watch` |
| cluster 卡住，想一次看清楚原因 | `--debug` |
| 離線站點，machine-provision pod 卡 `ImagePullBackOff` | `--fix` |
| 在 UI 修好 machine pool 後，舊設定的機器還在重建；或 `Running 1/2` 的 helm-operation pod 擋住 appctl | `--cleanup` |
| 要 SSH 進下游 VM | `--connect` |
| 同一個指令或腳本要在多台（或全部）節點跑 | `--node-cmd` |
| 下游 cluster 的 registry mirror 要查、改、清掉 | `--repo` |
| 離線站點缺 image，要從外面帶進來 | `--download` → 搬運 → `--upload` |
| 建 cluster 前，確認 image 清單都已在離線 registry | `--verify` |

沒有 controller 權限、只有 kubeconfig 時，SSH 改用 [k8s-node-ssh.md](k8s-node-ssh.md)。VM 內部檢查用 [k8s-status.md](k8s-status.md)。

## 2. 前置條件

- 在 **CubeCOS controller** 執行（用 `k3s kubectl` 連本機 Rancher；`KUBECTL` 可改）。需 bash 4。
- 各功能另需：`--watch`、`--debug`、`--fix`、`--cleanup`、`--repo`、`--node-cmd` 要 `jq`；`--connect` 要 `jq`、`tar`、`ssh`；`--fix`、`--verify` 要 `curl`；`--download`、`--upload` 要 `skopeo`（`--download` 另需 `sha256sum`）。
- 不寫死 IP：controller 位址讀 `/etc/settings.txt`（`cubesys.control.addrs`，單機為 `cubesys.controller.ip`，再不行用 `cubectl node list -r control`），VIP 讀 `cubesys.control.vip`。每台 controller 有**自己的** registry（`:5080`，HTTP，彼此不同步）。
- 省略 `CLUSTER` 時會列出 cluster 讓你選號碼。

## 3. 功能

### 3.1 `--watch [CLUSTER] [--once]`

追建立進度，每 `INTERVAL`（5 秒）一輪，只印新訊息，最久 `TIMEOUT`（3600 秒）。印的內容：cluster 狀態訊息（同 UI，取 Updated／Provisioned／Ready 第一個非空訊息）、machine 階段與失敗、節點 plan 失敗的輸出（`failed-output`）、失敗的 machine-provision job（OpenStack 認證、quota、flavor、網路錯誤出現在這裡）、舊範本 MachineSet 與卡住的 helm-operation 的提示。

`--once`：只做一輪。不給 CLUSTER 時列出所有 cluster（含 OpenStack project）。
Exit：0 Ready、1 逾時或未 Ready、2 找不到 cluster。

### 3.2 `--debug [CLUSTER]`

唯讀快照：OpenStack project、Ready／Provisioned／Updated 條件、每台 machine（階段、InfrastructureReady 訊息）、`fleet-default` 內該 cluster 的每個 pod（node、image、狀態與拉取／啟動錯誤）、相關事件，最後印出要在該節點執行的 registry 檢查指令（`curl http://localhost:5080/v2/<repo>/tags/list`）。Exit 0；找不到 cluster 為 2。

### 3.3 `--fix [CLUSTER] [--yes]`

離線站點 machine-provision pod 卡 `ImagePullBackOff` 的處理。步驟：

1. 檢查**每台 controller 的 registry** 是否都有該 cluster 需要的 image：`machine-provision-image`（Rancher setting）、`rancher/system-agent-installer-rke2:<k8s版本>`、`rancher/system-agent:<版本>-suc`。
2. machine-provision image 缺時，提議把 setting `machine-provision-image` 改成**每台 controller 都有的最新** `rancher/machine` tag（舊值會印出，可改回）。**這是全域 setting，影響所有 cluster。**
3. 若該 cluster 有 pod 卡在拉 image，提議刪掉它的 machine 讓它重新建（pod 不會自己換新 image）。
4. 最後列出仍缺的 image 與補法。

每個變更前先問；`--yes` 略過詢問。Exit：0 沒缺或已修、1 仍缺、2 找不到 cluster。
限制：`system-agent` 的 `-suc` 後綴是依 3.2.0 的觀察寫的，其他版本可能不同。

### 3.4 `--cleanup [CLUSTER] [--yes]`

在 UI 修正 machine pool 後使用。UI 修改 pool 會產生新的 MachineSet，舊的繼續用壞掉的舊範本重建機器。

- **MachineSet**：列出仍用舊範本的，顯示範本差異（舊 → 新，密碼／憑證／userdata 遮蔽）。**沒有任何機器加入過 cluster** 的才刪；已有機器加入的是正常滾動更新，保留，Rancher 自己會縮掉。
- **helm-operation pod**：列出 helm 容器已結束 >120 秒、proxy sidecar 仍在跑（`Running 1/2` 永遠不結束）的 pod；這會擋住 appctl 的 `waiting for all pods to be ready`（等 60 分鐘後建立失敗）。列出 exit code、最後 helm 輸出與 release 現況，確認後刪除。若 release 本身不是 `deployed`，刪 pod 解決不了，要到 Rancher Apps 重做。

每次刪除前先問；`--yes` 略過；非互動又沒 `--yes` 時什麼都不刪。

### 3.5 `--connect [CLUSTER] [MACHINE] [-- COMMAND...]`

SSH 進下游 VM。省略參數會列出選單。

- 金鑰取自 secret `<machine>-machine-state`（等同 UI 的 Download SSH Key），存到 `KEY_DIR`（預設 `/tmp/rancher-keys-<uid>`，700，必須是自己的目錄）。
- IP：先用 OpenStack 查該 VM 的 **floating IP**；沒有才用 Rancher 記的 IP。`sshUser`／`sshPort` 取自 OpenstackMachine，格式不符就拒絕。
- host key 第一次連線釘住（每台一個 known_hosts）。
- 預設會把 `k8s-status.sh`（與本腳本同目錄，`K8S_STATUS` 可改）複製到 VM 家目錄，登入後可直接 `sudo bash k8s-status.sh`；複製失敗不擋登入。
- `-- COMMAND` 在遠端執行該指令代替登入 shell：`--connect runai runai-gpu-g4lj9-5j7fc -- sudo bash k8s-status.sh`。
- 不寫完整 log（互動式）；每次連線只在 `LOG_DIR/rancher-node-connect.log` 記一行（時間、使用者、cluster、machine、IP）。

### 3.6 `--node-cmd [CLUSTER] [MACHINE...|all] -- COMMAND` / `--bash SCRIPT [ARG...]`

同一個指令或本機腳本，在一台、數台或全部節點上**一台接一台**執行。

```bash
# all = 所有已加入 cluster 的 machine
bash rancher-operation.sh --node-cmd cmp-test2 all -- "sudo ip r replace 10.32.0.0/16 via 192.168.1.254; ip r get 10.32.2.49 | head -1"
# 本機腳本，以 root 執行（經 ssh stdin 給 sudo bash -s，節點上不留檔案）
bash rancher-operation.sh --node-cmd cmp-test2 all --bash fix-route.sh 10.32.0.0/16
# 全省略：依序問 cluster、機器（號碼或 a=全部）、指令，最後確認
bash rancher-operation.sh --node-cmd
```

- `COMMAND` 以節點的 ssh 使用者身分執行，要 root 自己加 `sudo`；`--bash` 的腳本一律以 root 跑，參數會逐一加引號。
- 輸出縮排在 `== <machine>` 下，最後印 `N/M ok` 與失敗清單，有失敗 exit 1。
- 不複製 `k8s-status.sh`。
- 非互動（沒有終端機）時，cluster、機器、指令都必須在命令列給齊。
- 這會對**全部節點**動手，先用 `all` 以外的單台測試。

### 3.7 `--repo [CLUSTER] [check|update|reset]`

下游 cluster 的 registry mirror（`spec.rkeConfig.registries`）。不帶參數：選 cluster → 先做 `check` → 選動作。

| 動作 | 做什麼 |
|---|---|
| `check` | 顯示 spec，以及每台節點 plan 實際帶的 mirror；與 spec 不同的標示 `<- old plan, not rolled out yet` |
| `update` | 選要 mirror 的 registry（Enter = 全部：docker.io、index.docker.io、quay.io、registry-1.docker.io、registry.k8s.io、registry.rancher.com、nvcr.io），再給 mirror URL（Enter = `http://<cubesys.control.vip>:5080`，可多個）。先確認 mirror 連得到；已一致則不動；其他既有設定保留 |
| `reset` | 清掉所有 mirror 與設定（`registries = {}`），節點改直接連外網。**離線站點 reset 後拉不到新 image** |

更新前的舊值會印出並記在 log。Rancher **一台一台**推出變更（預設 concurrency 1），過幾分鐘再 `check`。`ENDPOINTS`、`MIRROR_HOSTS` 可略過互動選單。

### 3.8 `--download LIST [DIR]`

在有網路的主機（例：cc141）。把清單內每個 image 存成 oci-archive 放到 `DIR`（預設 `./offline-images`），產生 `images.tsv` 與 `SHA256SUMS`。可續傳（已存在的略過），結束列出失敗的。固定抓 linux/amd64。

`LIST`：一行一個 `name:tag`，`#` 註解；不含 tag 的會被略過。來源可以是 `k8s-status.sh --missing` / `--used` 的輸出，或 RKE2 release 的 `rke2-images-*.txt`。

### 3.9 `--upload [DIR]`

在離線 controller。把 `DIR` 推到**每一台 controller 的 `:5080`**（路徑去掉 registry 主機名，對應 containerd mirror 的要求）。要換目標用 `REGISTRY_HOSTS="ip1 ip2"`。推完在節點上 `sudo bash k8s-status.sh --retry`，或等 kubelet 退避重試。

### 3.10 `--verify LIST [OUT]`

清單內每個 image 是否都在 VIP 後面的 registry（`REGISTRY_URL` 可改）。印 `MISSING <image>  (HTTP <code>)` 與 `10/12 ok`；`OUT` 會寫入缺的清單，可直接給 `--download`。全部都在 exit 0，否則 1。注意它只查 VIP 指到的那一台；各 controller 是否一致用 `--fix` 的檢查。

## 4. 常見流程

**離線站點缺 image**

```bash
# 在 VM：
sudo bash k8s-status.sh --missing missing-images.txt
# 有網路的主機：
bash rancher-operation.sh --download missing-images.txt offline-images
# 搬到離線 controller：
bash rancher-operation.sh --upload offline-images
bash rancher-operation.sh --verify missing-images.txt
# 在 VM：
sudo bash k8s-status.sh --retry
```

**建 cluster 卡住**：`--watch <cluster>` 看進度 → `--debug <cluster>` 看原因 → machine-provision 拉不到 image 用 `--fix` → 在 UI 改過 pool 用 `--cleanup`。

**改 mirror 後確認**：`--repo <cluster> update` → 等幾分鐘 → `--repo <cluster> check` 看是否全部節點已更新。

## 5. 環境變數

| 變數 | 預設 | 作用 |
|---|---|---|
| `NS` | `fleet-default` | cluster 所在 namespace |
| `KUBECTL` | `k3s kubectl` | kubectl 指令 |
| `INTERVAL` / `TIMEOUT` | `5` / `3600` | `--watch` 輪詢秒數與逾時 |
| `ENDPOINTS` | 空 | `--repo update` 的 mirror URL（略過詢問） |
| `MIRROR_HOSTS` | 空 | `--repo update` 的 registry 清單（略過選單） |
| `LOG_DIR` | `/var/log/kubernetes` | log 位置 |
| `KEY_DIR` | `/tmp/rancher-keys-<uid>` | `--connect`／`--node-cmd` 的金鑰與 known_hosts |
| `OPENRC` | `/etc/admin-openrc.sh` | 沒有 `OS_AUTH_URL` 時載入，用來查 floating IP 與 project |
| `K8S_STATUS` | 同目錄 `k8s-status.sh` | `--connect` 複製到 VM 的檔案 |
| `REGISTRY_HOSTS` | 讀 settings.txt | `--upload` 的目標 |
| `REGISTRY_URL` | VIP `:5080` | `--verify` 的 registry |
| `REGISTRY_PORT` | `5080` | registry 埠 |

## 6. Log

除 `--connect` 外，每次執行的畫面輸出另存 `LOG_DIR/rancher-operation-<option>[-<cluster或清單>]-<時間>.log`（600 權限）；目錄不可寫只警告。`--node-cmd` 連節點上的輸出一起記錄。

## 7. Exit code

0 成功；1 錯誤、未 Ready、仍缺 image 或有節點失敗；2 找不到 cluster（`--watch`、`--debug`、`--fix`）。

## 8. 限制

- 只處理 `fleet-default` 的 provisioning cluster（`NS` 可改）；`--repo` 只列有 `rkeConfig` 的。
- `--fix` 改的是全域 setting。
- `--download` 只抓 amd64。
- `--verify` 只查 VIP 後面那一台 registry。
- 腳本複製到站點後先比對 `md5sum`，並在**腳本所在目錄**執行（`--connect` 要找同目錄的 `k8s-status.sh`）。
