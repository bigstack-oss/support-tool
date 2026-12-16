# Rancher 下游 RKE2 叢集工具

`kubernetes/` 下的腳本，涵蓋三件事：**建立與排查下游 RKE2 cluster**（OpenStack node driver）、**離線補 image**、**Rancher 與 local k3s 的升級維護**。內容整理自 2026-11 離線站點與 2026-12 升級作業的處理經驗。

共 11 支腳本。**不知道用哪一支，先看[第 1 節](#1-一覽)的「依情境選腳本」**；每支的詳細手冊見表中連結。

## 目錄

1. [一覽](#1-一覽)
2. [常用流程](#2-常用流程)
3. [各工具](#3-各工具)
4. [依症狀找做法](#4-依症狀找做法)
5. [常見訊息對照](#5-常見訊息對照)
6. [常用一行](#6-常用一行)
7. [測試](#7-測試)
8. [升級與維護腳本](#8-升級與維護腳本)

## 1. 一覽

### 依情境選腳本

| 我現在要… | 用這支 | 手冊 |
|---|---|---|
| 下游 cluster 的追進度、除錯、mirror、離線 image、SSH（整組功能） | `rancher-operation.sh` | [rancher-operation.md](rancher-operation.md) |
| 在 CubeCOS 上**建一個新的下游 RKE2 cluster** | `create-k8s.sh`（`--dry-run` 先驗證） | [create-k8s.md](create-k8s.md) |
| 只要產生 Rancher UI 要貼的設定，不自動建 | `rke2-generator.sh` | 第 3 節 |
| cluster 建立中，**看進度、看錯誤** | `rancher-operation.sh --watch` | 第 3 節 |
| cluster 卡住，**一次看清楚為什麼** | `rancher-operation.sh --debug`，再 `--fix`（離線站點 machine-provision image 缺） | 第 3 節 |
| 在 UI 改了 machine pool，**舊設定還在重建機器** | `rancher-operation.sh --cleanup` | 第 4 節場景 2 |
| 下游 cluster 的 **registry mirror** 要查／改／清 | `rancher-operation.sh --repo` | 第 4 節場景 6、7 |
| 離線站點**缺 image**，要從外面帶進來 | `k8s-status.sh --missing`（或自備清單）→ `--download` → `--upload`；上傳前後用 `--verify` 確認 | 第 2.2 節 |
| 要 **SSH 進下游 VM**（有 controller 權限） | `rancher-operation.sh --connect` | 第 3 節 |
| 要 SSH 進下游 VM，但**只有 Rancher 下載的 kubeconfig**（沒有 controller） | `k8s-node-ssh.sh` | [k8s-node-ssh.md](k8s-node-ssh.md) |
| **同一個指令／腳本**要在多台節點跑 | `rancher-operation.sh --node-cmd` | 第 4 節場景 12 |
| VM 已開機，**RKE2 卡在哪**；連不連得外網；image 拉不到 | `k8s-status.sh`（`--watch`、`--net`、`--missing`、`--retry`） | [k8s-status.md](k8s-status.md) |
| rke2-server 一直重啟、`failed to reconcile with local datastore` | `k8s-status.sh --retry-hard` | [k8s-status.md](k8s-status.md) |
| etcd 資料毀損，要退回 snapshot | `k8s-status.sh --revert` | [k8s-status.md](k8s-status.md) |
| App Framework 建立卡在 `harbor: waiting for registry ingress … reachable` | `fix-appfw-registry-ingress.sh`（先 `--check`） | 第 8 節 |
| **升級 Rancher**（含離線）、升級前檢查、回滾 | `rancher-upgrade.sh`（先 `preflight`） | [rancher-upgrade.md](rancher-upgrade.md) |
| **升級 local k3s**（Rancher／CubeCOS 所在叢集），要逐級升 | `k3s-upgrade.sh` | [k3s-upgrade.md](k3s-upgrade.md) |
| 在 Rancher UI 對 local cluster 按了 Save 之後，k3s 被排了升級計畫，要**取消** | `cancel-k3s-upgrade.sh` | [k3s-upgrade.md](k3s-upgrade.md) 9.2 |
| 重設 CMP portal 的 Keycloak admin 帳密 | `cmp-set-admin.sh`（先 `--check`） | 第 8 節 |

### 全部腳本

| 腳本 | 在哪裡跑 | 什麼時候用（一句話） | 會改東西嗎 |
|---|---|---|---|
| `create-k8s.sh` | CubeCOS controller | 一次問完（名稱、project、網路、image、pool、版本），直接建好下游 RKE2 cluster；`--dry-run` 只驗證不建 | 會（project_create、rke2-generator、Rancher 物件，先詢問） |
| `rke2-generator.sh` | CubeCOS controller | 產生 Rancher UI 要貼的設定與 Additional Manifest；`create-k8s.sh` 內部也會呼叫 | 會（OpenStack role、flavor） |
| `rancher-operation.sh --watch` | CubeCOS controller | cluster 建立中，看進度與錯誤 | 不會 |
| `rancher-operation.sh --debug` | CubeCOS controller | 一次快照：為什麼卡住（Ready 訊息、machine、provision job 與 image 拉取錯誤） | 不會 |
| `rancher-operation.sh --fix` | CubeCOS controller | 離線站點 machine-provision pod 卡 ImagePullBackOff：檢查各 controller registry、改 `machine-provision-image`、刪卡住的 machine 重建 | 會（每步先問，`--yes` 略過） |
| `rancher-operation.sh --cleanup` | CubeCOS controller | 在 UI 修正 machine pool 後，清掉還在用舊設定的 MachineSet 與卡住的 helm-operation pod | 會（先詢問） |
| `rancher-operation.sh --repo` | CubeCOS controller | 下游 cluster 的 registry mirror：查看、設定、清除 | `update` / `reset` 會 |
| `rancher-operation.sh --download` / `--upload` | 有網路的主機 / 離線 controller | 缺 image，要從外面帶進離線站點 | `--upload` 會（推進各 controller registry） |
| `rancher-operation.sh --verify` | 離線 controller | 建 cluster 前，確認清單上的 image 都已在 VIP registry | 不會 |
| `rancher-operation.sh --connect` | CubeCOS controller | SSH 進下游 VM（自動取金鑰、FIP、sshUser） | 不會（金鑰存到 `/tmp/rancher-keys-<uid>`） |
| `rancher-operation.sh --node-cmd` | CubeCOS controller | 同一個指令或本機腳本要在多台（或全部）節點跑 | 視指令而定（先確認） |
| `k8s-node-ssh.sh -f KUBECONFIG [-tls 0] [MACHINE] [-- CMD]` | 工作站（Mac / Linux），只需 kubectl | 沒有 controller 權限，只有 cluster kubeconfig，要 SSH 進下游 VM；FIP 用 `SSH_IP=` | 不會（金鑰放暫存目錄，結束即刪） |
| `k8s-status.sh` | 下游 VM 內（sudo） | VM 已開機，想知道 RKE2 卡在哪、能否連外、缺哪些 image | 只有 `--retry`、`--retry-hard`、`--revert` 會 |
| `rancher-upgrade.sh` | CubeCOS controller | 升級／回滾 Rancher、離線包下載與上傳、升級前 `preflight` | 會（升級、上傳；先檢查） |
| `k3s-upgrade.sh` | 有網路的主機（`download`）/ controller root（`upgrade`） | local k3s 要升級，一次一個 minor | 會（`upgrade`；先做 etcd snapshot） |
| `cancel-k3s-upgrade.sh` | 工作站（ssh 到 k3s server） | 取消 Rancher UI 觸發、尚未開始的 local k3s 升級計畫 | `--apply` 才會 |
| `fix-appfw-registry-ingress.sh` | CubeCOS control node（root） | App Framework 建立卡在 registry ingress 不可達 | `--repair` 才會 |
| `cmp-set-admin.sh` | 有 kubeconfig 的主機 | CMP portal 的 Keycloak admin 帳密改存 Secret | 非 `--check` 會 |

不寫死 IP：`rancher-operation.sh` 從 `/etc/settings.txt` 讀（`cubesys.control.addrs`、`cubesys.control.vip`），`rke2-generator.sh` 用 `cubectl node list -r control`。每台 controller 有自己的 registry（`:5080`，HTTP，互不同步），所以上傳一律推到每一台。

### Log（`/var/log/kubernetes/`）

`create-k8s.sh`、`rke2-generator.sh`、`rancher-operation.sh` 在 controller 上每次執行的畫面輸出都會另存 log。`LOG_DIR` 可改位置；目錄不可寫時只警告、照常執行。log 檔只有擁有者可讀（600）。

| 檔案 | 來源 | 備註 |
|---|---|---|
| `create-k8s-<時間>.log`、`create-k8s-dry-run-<時間>.log` | `create-k8s.sh` | 含它呼叫的 `rke2-generator.sh` 輸出（同一份，不另開）；cluster 名稱見 log 內的 Summary；`password` 列同樣遮蔽 |
| `rke2-generator-<時間>.log` | 單獨執行 `rke2-generator.sh` | 01-rke2-config 表中的 `password` 列在 log 內遮成 `<masked>`，畫面照常顯示 |
| `rancher-operation-<option>[-<cluster或清單>]-<時間>.log` | `rancher-operation.sh` 各選項 | `--node-cmd` 會連同節點上的輸出一起記錄 |
| `rancher-node-connect.log` | `rancher-operation.sh --connect` | 互動 ssh 不錄內容，每次連線只記一行（時間、使用者、cluster、machine、IP） |

不寫 log：`k8s-status.sh`（在 VM 上跑，只印到畫面；經 `--node-cmd` 執行時會進 controller 的 log，經 `--connect -- ...` 不會）、`k8s-node-ssh.sh`（在工作站上跑）。使用者鍵入的答案不會寫進 log，選單與最後的 Summary 會。

複製腳本到站點後先比對 `md5sum`，並在**腳本所在目錄**執行；舊版腳本少了新函式會出現 `command not found`。

## 2. 常用流程

順序：**建立（2.1）→ 離線站點補 image（2.2，建立前或缺 image 時）→ 卡住時診斷（2.3）**。

### 2.1 建立下游 RKE2 cluster（第一步）

先有 cluster 才有後面的追蹤與診斷。一律從 `create-k8s.sh` 開始；離線站點先依 2.2 把 image 備進 `:5080`。

**用 `create-k8s.sh` 一次建好**（`--dry-run` 先看摘要；dry-run 仍會執行 `project_create` 與 `rke2-generator.sh`，兩者會改 OpenStack）：

```bash
bash create-k8s.sh --dry-run
bash create-k8s.sh
bash rancher-operation.sh --watch <cluster>
```

**只有需要在 Rancher UI 手動建時**，才改用 `rke2-generator.sh`：

1. Controller 上：`bash rke2-generator.sh`，選 region / domain / project
2. Rancher UI 建 cluster，貼入：
   - `01-rke2-config.txt` 的值（OpenStack 連線資訊）
   - `02-additional-manifest-offline.yaml`（離線站點）或 `02-additional-manifest.yaml`（有網路）→ Additional Manifest
   - `03-edit-cluster.yaml` 的 `registries` 段 → Edit as YAML，放在 `spec.rkeConfig` 下
3. 確認 cluster 要的 image 已在 `:5080`（RKE2 core + 所選 CNI + chart images，見 2.2）
4. 跟進度：`bash rancher-operation.sh --watch <cluster>`

### 2.2 離線站點補 image

| 來源 | 什麼時候 |
|---|---|
| RKE2 release 的 `rke2-images-core`、`rke2-images-calico` 或 `rke2-images-cilium`（`.linux-amd64.txt`） | 新 RKE2 版本 / 新站點，**整包先備好** |
| `rke2-generator.sh` 產生的 `chart-images.txt` | CCM / Cinder / Manila / NFS CSI |
| `k8s-status.sh --missing` | 節點上還缺的（補漏用） |
| `k8s-status.sh --used` | 已跑起來的 cluster 實際用到的全部 image，拿去預備下一個站點 |

```bash
# 有網路的主機（例：cc141）
bash rancher-operation.sh --download images.txt offline-images-xxx
# 帶到站點 controller
cd /絕對路徑/ && bash rancher-operation.sh --upload offline-images-xxx
bash rancher-operation.sh --verify images.txt         # 例：46/46 ok
```

> `--missing` 只列出**已經失敗過**的 image。補一個、往前一步、再缺下一個，會來回很多次；先用 release 的完整清單。

### 2.3 Cluster 卡住（診斷）

兩端搭配：Rancher 端在 CubeCOS controller 用 `rancher-operation.sh`；節點端在下游 VM 內用 `k8s-status.sh`。

`rancher-operation.sh --connect` 會先把 `k8s-status.sh` 複製到 VM，所以兩支通常這樣搭配：

**CubeCOS**：Rancher 端看 cluster 狀態

```bash
bash rancher-operation.sh --watch <cluster>
```

**CubeCOS → VM**：從 CubeCOS 連進節點跑 `k8s-status.sh`，看節點實際卡在哪

```bash
bash rancher-operation.sh --connect <cluster> <machine> -- sudo bash k8s-status.sh
```

controller 端每次執行的輸出都存在 `/var/log/kubernetes/`（見 [Log](#logvarlogkubernetes)）。


```text
controller: bash rancher-operation.sh --watch <cluster> --once   # Rancher 端：機器、plan 失敗、建 VM 失敗
      VM:   sudo bash k8s-status.sh                         # 節點端：agent、registry、rke2、image、pod
```

- machine pool 設定錯（SG、flavor、network…）→ 在 Rancher UI 改好，再 `bash rancher-operation.sh --cleanup <cluster>`
- 沒 mirror → `bash rancher-operation.sh --repo <cluster> update`
- 缺 image → 走 2.2，傳完在 VM 上 `sudo bash k8s-status.sh --retry`

## 3. 各工具

### create-k8s.sh

完整手冊：[create-k8s.md](create-k8s.md)。

- **哪裡**：CubeCOS controller；`rke2-generator.sh` 必須在同一個目錄
- **怎麼用**：

  ```bash
  bash create-k8s.sh             # 互動式
  bash create-k8s.sh --dry-run   # 除了最後的 kubectl apply 都會做
  ```

- **只問這些**：region → cluster 名稱（小寫英數與 `-`，最長 63）→ project（既有或新建）→ 管理網路、對外網路 → image（image 沒有 `os_admin_user` 屬性時會問 SSH user）→ 節點配置（All-in-one，或 control plane + workers，可再加 GPU 等 worker pool；etcd 節點數只能 1／3／5）與各 pool 的 flavor、數量 → Kubernetes 版本。CNI 固定 cilium。
- **版本清單**：取自 Rancher 的 KDM（只列這版 Rancher 支援的），標示 `(local)`（`:5080` 已有 `rancher/rke2-runtime`）或 `(online)`；選了 `:5080` 沒有的版本會警告，離線站點會拉不到。
- **接著自動做**：新 project 時先 `hex_cli app project_create` → 以環境變數無提示呼叫 `rke2-generator.sh`（role、flavor、Manila、01／02／03 與 `values.env`）→ 產生 `./rke2-config/<project>/<cluster>-cluster.yaml` → 顯示摘要、確認後 `kubectl apply` 到本機 Rancher。
- **會改**：OpenStack（project、role、flavor、Manila share network）與 Rancher（cluster 物件）。`--dry-run` 只是不 apply，`project_create` 與 `rke2-generator.sh` 仍會執行。
- **注意**：flavor 只列既有的 public flavor；`appfw.*` 在站點第一次跑 `rke2-generator.sh` 後才會出現。
- **離線站點**：連同 `charts/` 目錄一起複製到 controller（與腳本同層）；離線 manifest 會自動使用。
- **紀錄**：`/var/log/kubernetes/create-k8s-<時間>.log`（`--dry-run` 為 `create-k8s-dry-run-<時間>.log`），含 `rke2-generator.sh` 的輸出，`password` 列遮蔽。

### rke2-generator.sh

- **哪裡**：CubeCOS controller（需 `/etc/admin-openrc.sh`）
- **怎麼用**：`bash rke2-generator.sh`，依提示選 region、domain、project；選既有專案編號可重新產生設定檔
- **無提示模式**（`create-k8s.sh` 使用）：設 `PROJECT_ID` 與 `REGION`（需一起給），可選 `MGMT_NET`、`EXT_NET`（預設第一個 router gateway）、`IMAGE_NAME`、`SSH_USER`（預設最新的 `ubuntu*` image 與其 `os_admin_user` 屬性）
- **產出**（`./rke2-config/<project>/`，並 rsync 到所有 controller）：

  | 檔案 | 用途 |
  |---|---|
  | `01-rke2-config.txt` | Rancher UI 要填的 OpenStack 值 |
  | `02-additional-manifest.yaml` | Additional Manifest（從網路抓 chart） |
  | `02-additional-manifest-offline.yaml` | 同上，chart 內嵌（`chartContent`），離線站點用 |
  | `chart-images.txt` | 上述 chart 用到的 image（需 helm） |
  | `03-edit-cluster.yaml` | 含 `registries`：docker.io、registry.k8s.io、quay.io、registry.rancher.com → 每台 controller `:5080` |

- **前置**：離線版需要 chart tgz。沒設 `CHART_DIR` 時依序找 `./rke2-config/charts`、腳本旁的 `charts/`（support-tool 已附 `kubernetes/charts/` 的 CCM、Cinder CSI、Manila CSI、NFS CSI），同一個 chart 以先找到的目錄為準；設了 `CHART_DIR` 就只找那裡。都找不到時只印 `Offline manifest skipped`，`create-k8s.sh` 會改用線上版 manifest（離線站點會拉不到 chart）。要更新版本，檔頭有 `helm pull` 指令。
- **會改**：在 project 加 admin role、建立 `appfw.*` flavor。
- **已知問題**：`imageName` 只找名稱 `ubuntu` 開頭的 image，找不到會是 `null`，需手動填。
- **紀錄**：單獨執行時寫 `/var/log/kubernetes/rke2-generator-<時間>.log`，01-rke2-config 表的 `password` 列在 log 內遮成 `<masked>`；由 `create-k8s.sh` 呼叫時併入 create-k8s 的 log。

### rancher-operation.sh

完整手冊：[rancher-operation.md](rancher-operation.md)。

一支腳本十個功能：`--watch`、`--debug`、`--fix`、`--cleanup`、`--connect`、`--node-cmd`、`--repo`、`--download`、`--upload`、`--verify`。`--debug [CLUSTER]` 唯讀，一次印出卡住的原因；`--fix [CLUSTER] [--yes]` 處理離線站點 machine-provision image 缺少，每步先問。`bash rancher-operation.sh` 不帶參數會顯示說明。
共用環境變數：`NS=fleet-default KUBECTL="k3s kubectl"`。需 bash 4（CubeCOS 內建即可）；`--watch`、`--repo` 另需 jq；`--download`、`--upload` 另需 skopeo。

#### --watch：跟 cluster 建立進度

- **哪裡**：CubeCOS controller
- **怎麼用**：

  ```bash
  bash rancher-operation.sh --watch                    # 列出所有 cluster，輸入編號後開始跟
  bash rancher-operation.sh --watch <cluster>          # 持續跟，Ready 結束
  bash rancher-operation.sh --watch <cluster> --once   # 看一次
  ```

- **顯示**：cluster 狀態訊息變化、各機器 phase、plan 失敗內容（`failed-output`）、建 VM 失敗的 provision job log
- **Exit code**：0 Ready、1 未就緒或逾時、2 找不到 cluster
- **環境變數**：`INTERVAL=5 TIMEOUT=3600`

#### --cleanup：UI 修正 machine pool 後，清掉舊的 MachineSet

- **為什麼需要**：在 UI 改 machine pool，Rancher 會產生新的 MachineSet，但舊的那組照舊用舊 template。滾動更新要等新機器 Ready 才會縮掉舊的；舊機器一直失敗，就會一直「建立 → 失敗 → 刪除 → 再建」。
- **流程**：`--watch` 看到錯誤 → UI 修正 → `--watch` 會提示 `MachineSet ... still builds machines from old template ...; remove it: ... --cleanup` → 執行 `--cleanup`
- **怎麼用**：

  ```bash
  bash rancher-operation.sh --cleanup                  # 列 cluster → 選
  bash rancher-operation.sh --cleanup <cluster>        # 列出、問 y/N 再刪
  bash rancher-operation.sh --cleanup <cluster> --yes  # 不問
  ```

- **顯示**：每個舊 MachineSet 的新舊 template 差異，例如 `secGroups: "defaultmdefault-k8s" -> "default,default-k8s"`（password / secret / token 會遮蔽）
- **安全規則**：只刪「沒有任何機器曾加入 cluster」（無 `nodeRef`）的舊 MachineSet，標 `DELETE`。有機器加入過的標 `KEEP`，那是正常滾動更新，可能有 etcd 資料，留給 Rancher 處理。
- 刪除後 MachineDeployment 會用新 template 補足數量。

#### --connect：SSH 進下游 cluster 的 VM

- **哪裡**：CubeCOS controller（需 openstack admin；會自動 source `/etc/admin-openrc.sh`）
- **怎麼用**：

  ```bash
  bash rancher-operation.sh --connect                   # 選 cluster → 選 machine → ssh
  bash rancher-operation.sh --connect <cluster> <machine>
  bash rancher-operation.sh --connect <cluster> <machine> -- sudo bash k8s-status.sh   # 只跑一個指令
  ```

- **流程**：從 secret `<machine>-machine-state` 取出 SSH 金鑰（等同 UI 的 Download SSH Key）→ `/tmp/rancher-keys-<uid>/<machine>-id_rsa`（600，目錄 700、須為自己擁有）→ `openstack server list --all-projects --name <machine>` 找 FIP（找不到就用 Rancher 自己連的 IP）→ 從 OpenstackMachine 取 `sshUser` / `sshPort` → ssh
- **紀錄**：互動式 ssh 不走 run log；每次連線一行寫入 `/var/log/kubernetes/rancher-node-connect.log`（不錄 session 內容）
- **Host key**：第一次連線記錄到 `/tmp/rancher-keys-<uid>/<machine>-known_hosts`，之後同一台的 key 若改變會拒絕連線
- **注意**：金鑰用完可自行刪除（`rm -rf /tmp/rancher-keys-$(id -u)`）；`KEY_DIR` 可改位置。

#### --node-cmd：在多台節點執行同一個指令或腳本

- **哪裡**：CubeCOS controller（SSH 金鑰、IP、user 取法同 `--connect`，但不會複製 `k8s-status.sh`）
- **怎麼用**：

  ```bash
  bash rancher-operation.sh --node-cmd                                   # 依序問 cluster、machine（編號或 a = 全部）、指令，再確認
  bash rancher-operation.sh --node-cmd <cluster> all -- "<command>"
  bash rancher-operation.sh --node-cmd <cluster> <machine1> <machine2> -- "<command>"
  bash rancher-operation.sh --node-cmd <cluster> all --bash <script.sh> [ARG...]   # 本機腳本經 ssh stdin 給 sudo bash -s，節點上不留檔
  ```

- **all**：所有已加入 cluster 的機器，依序逐台執行；輸出縮排在 `== <machine>` 下，最後印 `3/4 ok` 與失敗的機器，有失敗時 exit 1
- **注意**：會在節點上執行任意指令，先確認內容與範圍

#### --repo：registry mirror 的 check / update / reset

- **哪裡**：CubeCOS controller
- **怎麼用**：

  ```bash
  bash rancher-operation.sh --repo                     # 列 cluster → 選 → 1 update / 2 reset / q
  bash rancher-operation.sh --repo <cluster> check     # 只看
  bash rancher-operation.sh --repo <cluster> update
  bash rancher-operation.sh --repo <cluster> reset
  ```

- **check**：顯示 cluster spec 的 `registries`，以及每台機器的 plan 實際會寫到節點的 mirror（`NO MIRROR` / `(no plan yet)`）
- **update**：先選要 inject 的 registry（`1) ALL 2) docker.io 3) index.docker.io 4) quay.io 5) registry-1.docker.io 6) registry.k8s.io 7) registry.rancher.com 8) nvcr.io`，可多選如 `2 4 6`，Enter = ALL；設 `MIRROR_HOSTS` 則不問），再問 mirror URL（Enter = CubeCOS VIP `http://<cubesys.control.vip>:5080`，單節點用 `cubesys.controller.ip`；可輸入多個，以空白分隔；只打 IP 會自動補 `http://` 和 `:5080`；設 `ENDPOINTS` 則不問），確認可連後把選的 registry 指過去；保留原有其他 mirror 和 configs；原值印在畫面（也在 run log）；已設定過就不動
- **reset**：清除全部 mirror 和 configs（`registries = {}`），node 回到直接連外網拉 image；原值印在畫面（也在 run log）。離線站點 reset 後無法拉新 image，需再 `update`
- **注意**：update / reset 只改 spec，Rancher 依 `upgradeStrategy` concurrency（預設 1）逐台套用並重啟 rke2，`check` 會在還沒輪到的 node 後面標 `<- old plan`；過幾分鐘再 `check`。若 bootstrap 節點一直沒收到新 plan，見第 5 節「仍是 mirrors null」。

#### --download / --upload：離線帶 image

- **哪裡**：`download` 在有網路的主機（例：cc141）；`upload` 在離線站點 controller（需 skopeo）
- **怎麼用**：

  ```bash
  bash rancher-operation.sh --download <list.txt> [DIR]   # DIR 預設 ./offline-images
  bash rancher-operation.sh --upload [DIR]
  ```

- **清單格式**：每行一個 image，可省略 registry；`#` 為註解
- **download**：存成 oci-archive，加上 `images.tsv` 和 `SHA256SUMS`；可續傳；最後列出失敗項
- **upload**：推到每台 controller 的 `:5080`。controller 清單依序取：`REGISTRY_HOSTS="ip1 ip2"` → `/etc/settings.txt` 的 `cubesys.control.addrs` → `cubesys.controller.ip`（單節點）→ `cubectl node list`。路徑去掉 registry host（`registry.rancher.com/rancher/x` 和 `docker.io/rancher/x` 都對應 `rancher/x`），所以任何 registry 名稱都能透過 mirror 拿到；重複上傳無害（registry 已有的 layer 不會再傳）
- **verify**：`bash rancher-operation.sh --verify <list.txt> [OUT]`
  - 逐一查 VIP registry（`http://<cubesys.control.vip>:5080`，`REGISTRY_URL` 可改）是否有該 image:tag（manifest HEAD）
  - 缺的印成 `MISSING docker.io/rancher/x:tag  (HTTP 404)`，最後一行 `10/12 ok on http://...`；全部都在時 exit 0
  - 給了 `OUT` 會把缺的寫成清單，可直接拿去 `--download`
- **手動查單一 repo**：`curl -s http://<controller>:5080/v2/<repo>/tags/list`

### k8s-status.sh（原 rke2-node-check.sh）

完整手冊：[k8s-status.md](k8s-status.md)。

- **哪裡**：下游 VM 內，`sudo` 執行（需 bash 4；`--missing` 用 jq 讀 pod）
- **怎麼用**：

  | 指令 | 作用 |
  |---|---|
  | `sudo bash k8s-status.sh` | 檢查一次，有 `[ERROR]` 時 exit 1 |
  | `--watch` | 每 5 秒重查，只印新訊息。偵測到舊 etcd 卡住（rke2-server 自動重啟 ≥3 次、近 2 分鐘有 `failed to reconcile with local datastore`、etcd 程序仍在）會自動停止，提示改跑 `--retry-hard`（等待不會自己好） |
  | `--missing [FILE]` | 輸出拉不到、目前仍不存在的 image（預設 `missing-images.txt`） |
  | `--used [FILE]` | 輸出本機 containerd 的 image 加上全 cluster pod 使用的 image（預設 `used-images.txt`，需在 server 節點） |
  | `--net` | 只檢查連外：預設路由、DNS、rke2 proxy，以及 docker.io / registry.k8s.io / quay.io / registry.rancher.com / nvcr.io 各自的 DNS 與 HTTPS（IP、HTTP 狀態、回應時間）。一般檢查也會跑一次（`--watch` 只跑第一輪）；都連不到只算 WARN（離線站點靠 mirror） |
  | `--retry` | 刪除 ErrImagePull / ImagePullBackOff 的 pod 讓它立即重拉 |
  | `--revert [SNAPSHOT] [--yes]` | 從本機 etcd snapshot 還原（預設最新，只限 server 節點）：停 rancher-system-agent 與 rke2 → `rke2 server --cluster-reset --cluster-reset-restore-path` → 啟動。**snapshot 之後的資料全部遺失**。詳見 [k8s-status.md](k8s-status.md) |
  | `--retry-hard [--yes]` | `systemctl stop` rke2-server/agent → `rke2-killall.sh` → 確認 etcd / kube-apiserver / containerd-shim 全結束 → `start --no-block`。**本節點所有 pod 會中斷**（單一 master = 整個 API 停）。先問 `yes`；非互動（`--connect ... --`）要加 `--yes`。有殘留就不啟動 |

- **檢查順序**：hostname / DNS / 磁碟 / NTP → cloud-init → rancher-system-agent（能否連 Rancher）→ registries.yaml 的 mirror 可否連 → rke2-server/agent 狀態與錯誤 → image 拉取失敗 → node Ready、異常 pod → cattle-cluster-agent
- **已過濾的雜訊**：probe 找不到 CA cert（rke2-server 還沒起來時一定會有）、`watch ended`、`secret received was too old`
- **輸出的 image 名稱**一律完整（`rancher/x` → `docker.io/rancher/x`），可直接給 `rancher-operation.sh --download`。

### k8s-node-ssh.sh

- **哪裡**：工作站（Mac／Linux）。只需 `kubectl`、`base64`、`tar`、`ssh`，macOS 內建 bash 3.2 也可以
- **什麼時候用**：沒有 CubeCOS controller 權限，只有從 Rancher 下載的下游 cluster kubeconfig，要 SSH 進該 cluster 的 VM（node driver 建立的機器）
- **怎麼用**：

  ```bash
  bash k8s-node-ssh.sh -f <kubeconfig>                      # 列出 machine → 選 → ssh
  bash k8s-node-ssh.sh -f <kubeconfig> <machine>
  bash k8s-node-ssh.sh -f <kubeconfig> <machine> -- sudo bash k8s-status.sh
  bash k8s-node-ssh.sh -f <kubeconfig> -tls 0 <machine>     # Rancher 憑證無法驗證時（預設 -tls 1 驗證）
  SSH_IP=<floating-ip> bash k8s-node-ssh.sh -f <kubeconfig> <machine>   # 改連 FIP
  ```

- **流程**：從 kubeconfig 的 server（`https://<rancher>/k8s/clusters/<id>`）取 Rancher 位址與 cluster ID → 用同一個 token 讀 Rancher **local** cluster 的 `fleet-default` → 取 secret `<machine>-machine-state` 裡的 SSH 金鑰（等同 UI 的 Download SSH Key）→ 取 IP 與 `sshUser`／`sshPort` → ssh
- **權限**：kubeconfig 的使用者必須能讀 Rancher local cluster 的 `fleet-default`（clusters、machines、secrets）；否則會出現 `cannot read clusters in Rancher local cluster`
- **IP**：預設連 Rancher 使用的 InternalIP；要走 floating IP 時設 `SSH_IP=`
- **安全**：金鑰放在暫存目錄，結束即刪；`sshUser`、`sshPort`、IP 會先檢查格式，避免被當成 ssh 參數
- **與 `rancher-operation.sh --connect` 的差別**：`--connect` 在 controller 上跑，自動查 FIP、複製 `k8s-status.sh`、記錄連線；本工具只靠 kubeconfig，不需要 controller

## 4. 依症狀找做法

每個場景附上 2026-11 實際遇到的案例。

### 4.0 場景索引

| # | 在哪 | 症狀 | 從哪開始 |
|---|---|---|---|
| 1 | CubeCOS | 機器一直「建立 → 失敗 → 刪除 → 再建」 | `--watch` |
| 2 | CubeCOS | UI 改了 machine pool，還是用舊設定在重建 | `--watch` → `--cleanup` |
| 3 | CubeCOS | VM 建不起來：`Instance is in ERROR state` | `--watch` → Nova |
| 4 | VM | VM 起來了但 rke2 沒裝、沒啟動 | `k8s-status.sh` |
| 5 | VM → CubeCOS | 拉不到 image：`ImagePullBackOff`、`not found` | VM `k8s-status.sh --missing` → CubeCOS `--verify` / `--download` / `--upload` → VM `--retry` |
| 6 | VM → CubeCOS | 節點直接連外網拉 image（沒走 mirror） | VM `k8s-status.sh` → CubeCOS `--repo` |
| 7 | CubeCOS | 改了 mirror，部分節點還是舊的 | `--repo check` |
| 8 | VM | 要不要離線、能不能線上安裝 | `k8s-status.sh --net` |
| 9 | CubeCOS | 要 SSH 進某台 VM | `--connect` |
| 10 | VM → CubeCOS | 為下一個站點預先準備 image | VM `--used` → `--download` / `--upload` |
| 11 | CubeCOS | App Framework create 卡在 `waiting for all pods to be ready`（`helm-operation-*` 停在 `Running 1/2`） | `--watch` → `--cleanup` |
| 12 | CubeCOS → VM | 同一個指令 / 腳本要在多台（或全部）節點跑 | `--node-cmd` |

「在哪」：**CubeCOS** = CubeCOS controller（`rancher-operation.sh`）；**VM** = 下游 cluster 的節點內（`sudo bash k8s-status.sh`）；**VM → CubeCOS** = 先在 VM 找出問題，再到 controller 處理。

---

### 1. (CubeCOS) 機器一直刪除又重建

**症狀（在 Rancher UI / CubeCOS 看到）**：UI 的 machine pool 顯示 `0 of 1`，機器名稱一直換（例如 `runai-gpu-55nbv-4b8gr` → `-x98sp` → …），狀態在 Provisioning / Deleting 間循環。

**做法**：

**CubeCOS**：沒給 cluster 名稱時，會列出所有 cluster 讓你選

```bash
bash rancher-operation.sh --watch <cluster>
```

`--watch` 只印變化，重點看三種 ERROR：

| `--watch` 的訊息 | 意思 | 下一步 |
|---|---|---|
| `[ERROR] provision job <machine>-machine-provision-xxx failed:` + 下面幾行 log | 建 VM 的 job 失敗（OpenStack 認證、SG、flavor、quota、網路） | 依 log 內容在 Rancher UI 修 machine pool，然後看場景 2 |
| `[ERROR] machine <m>: plan failed (failures N); output:` + failed-output | VM 起來了，但節點上執行 plan 失敗 | 場景 4（進 VM 看） |
| `[ERROR] machine <m>: <failureMessage>` | CAPI 層級失敗 | 依訊息處理 |

**案例（runai，11-23）**：

```text
[ERROR] provision job runai-gpu-55nbv-4b8gr-machine-provision-fpl4z failed:
        error creating machine: ... Unable to find security_group with name or id 'defaultmdefault-k8s'
```

security group 打錯（應為 `default,default-k8s`）。另一個案例（mytestk8s）是 OpenStack `authUrl` 前面多了空白：`parse " http://...": first path segment`。

> `--watch` 每 5 秒查一次。機器若在兩次之間就被刪掉，錯誤可能來不及抓到；看到機器一直換名字卻沒有 ERROR 時，直接看場景 3 的 Nova 查法。

### 2. (CubeCOS) UI 改了，還在用舊設定重建

**症狀（在 CubeCOS 看到）**：在 UI 修好 machine pool（例如 SG），`--watch` 還是一直出現同樣的錯誤。

**原因**：UI 修改 machine pool 會產生**新的 MachineSet**，但舊的 MachineSet 仍用舊 template；滾動更新要等新機器 Ready 才縮掉舊的，舊機器一直失敗，就一直重建。

**做法**：

**CubeCOS**：修好 UI 後繼續觀察，會提示舊的 MachineSet

```bash
bash rancher-operation.sh --watch <cluster>
```

[WARN ] MachineSet runai-gpu-55nbv still builds machines from old template runai-gpu-cc757a51

(current runai-gpu-005c5e0a); remove it: bash rancher-operation.sh --cleanup runai   # [CubeCOS]

**CubeCOS**：列出差異，問 y/N 再刪（加 `--yes` 不問）

```bash
bash rancher-operation.sh --cleanup <cluster>
```

`--cleanup` 的輸出：

```text
== MachineSet runai-gpu-55nbv (pool runai-gpu): template runai-gpu-cc757a51, current runai-gpu-005c5e0a
     secGroups: "defaultmdefault-k8s" -> "default,default-k8s"
   DELETE none of its machines ever joined the cluster (nothing to lose; it only re-creates failing machines).
```

- 只刪「**沒有任何機器加入過 cluster**」的舊 MachineSet（`DELETE`）；有機器加入過的標 `KEEP`，那是正常滾動更新，可能有 etcd 資料，留給 Rancher。
- 不要手動刪「已初始化 cluster」的所有 etcd 機器：Rancher 會要求 `Restoration from etcd snapshot is required`，只能刪掉 cluster 重建（mytestk8s 的教訓）。

### 3. (CubeCOS) VM 建不起來：Instance is in ERROR state

**症狀（在 CubeCOS 的 `--watch` 看到）**：

```text
[ERROR] provision job runai-gpu-xrq4k-s7sfv-machine-provision-bvqgn failed:
        error creating machine: error in driver during machine creation: Instance creation failed. Instance is in ERROR state
```

Rancher 只知道 VM 進了 ERROR，原因在 Nova。VM 很快會被 Rancher 刪掉，所以要用 action events（刪除後仍可查）：

**CubeCOS**：找出剛被刪掉的 VM 的 ID

```bash
openstack server list --all-projects --deleted --name <machine-prefix> -f value -c ID -c Name | head -3
```

**CubeCOS**：列出該 VM 的 action（找 `create` 那筆的 Request ID）

```bash
openstack --os-compute-api-version 2.21 server event list <ID>
```

**CubeCOS**：看是哪個 event 失敗（`result: Error`）

```bash
openstack --os-compute-api-version 2.21 server event show <ID> <create 的 Request ID> -f json
```

**CubeCOS**：用 Request ID 在三台 controller 的 scheduler log 找原因

```bash
cubectl node exec -r control -p "grep -h <Request ID> /var/log/nova/nova-scheduler.log | grep -iE 'candidates|Filter|valid host'"
```

| 失敗的 event / scheduler log | 意思 |
|---|---|
| `conductor_schedule_and_build_instances` → `select_destinations` | 排程失敗（NoValidHost） |
| `Got no allocation candidates from the Placement API` | 資源、traits 或容量不符 |
| `Filtering removed all hosts ... 'XxxFilter: (start: 1, end: 0)'` | 被該 filter 排除 |
| `compute_build_and_run_instance` | 排程成功，在 compute node 上失敗（看 nova-compute.log） |

**案例（runai 4-GPU worker，11-23）**，兩個原因接連出現：

1. 沒有 allocation candidates：多 GPU device profile 寫成一個 group 要 `PGPU=4`，但每張 GPU 是獨立 provider（total 1）。改成「4 個 group、每個 PGPU=1」。
2. `AggregateInstanceExtraSpecsFilter: (start: 1, end: 0)`：flavor 的 `group_policy=isolate` 沒有 scope，filter 要求 aggregate 也有；`openstack aggregate set --property group_policy=isolate gb300` 後解決。

### 4. (VM) VM 起來了，但 rke2 沒裝或沒啟動

**做法**：

**CubeCOS**：連進 VM（`k8s-status.sh` 會自動複製到 VM 家目錄）

```bash
bash rancher-operation.sh --connect <cluster> <machine>
```

**VM**：檢查一次

```bash
sudo bash k8s-status.sh
```

**VM**：每 5 秒重查，只印新訊息（Ctrl-C 結束）

```bash
sudo bash k8s-status.sh --watch
```

檢查順序：主機（hostname / DNS / 磁碟 / NTP）→ 連外 → cloud-init → rancher-system-agent → registry mirror → rke2 → image → node / pod → cattle-cluster-agent。

| `k8s-status.sh` 的訊息 | 意思 / 處理 |
|---|---|
| `rke2 installed (...) but no rke2-server/rke2-agent enabled yet (plan not applied)` + `plan:` 行 | plan 卡住；看上面的 `agent:` ERROR（常見是拉 installer image 失敗 → 場景 5、6） |
| `agent: ... error loading CA cert for probe ...` | rke2-server 還沒起來時一定會有，已自動過濾；不是原因 |
| `rke2-server not active (activating auto-restart)` + `failed to get runtime image ...` | 拉不到 rke2-runtime → 場景 5、6 |
| `hostname X not resolvable (add to /etc/hosts; sudo warns)` | `echo "127.0.1.1 $(hostname)" \| sudo tee -a /etc/hosts`；映像檔 / cloud-init 應設 `manage_etc_hosts: true` |
| `no nameserver in /etc/resolv.conf` | VM 沒 DNS；Ubuntu 24.04 映像檔常見 `/etc/resolv.conf` symlink 壞掉：`sudo ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf` |
| `clock not NTP-synchronized` | 修 NTP，否則憑證可能失效 |
| `agent registered but Rancher .../ping unreachable` | VM 到 Rancher 的路由 / 防火牆 |

**案例**：1cc 的 VM 顯示 5 行 probe CA 錯誤，真正原因藏在後面：`lookup index.docker.io on [::1]:53: connection refused`（VM 沒 DNS、也沒 mirror）→ 場景 6。

### 5. (VM → CubeCOS) 拉不到 image

**症狀（在 VM 看到）**：`sudo bash k8s-status.sh` 出現

```text
[ERROR] image pull failed: registry.rancher.com/rancher/mirrored-cilium-cilium:v1.20.4 -- not found
[ERROR] pod kube-system/cilium-m78tn Init:ImagePullBackOff (see image pull lines)
```

`not found` 代表 mirror 有通、但 `:5080` 沒有這個 image；`i/o timeout` 代表根本沒走 mirror（場景 6）。

**做法**：共 5 步，在三個地方執行。

| 步驟 | 在哪執行 | 做什麼 |
|---|---|---|
| 1 | **VM**（出問題的節點） | 列出缺的 image |
| 2 | **站點 CubeCOS**（離線站點的 controller） | 取回清單，確認 registry 實際缺哪些 |
| 3 | **有網路的 CubeCOS**（例 cc141） | 下載 image |
| 4 | **站點 CubeCOS** | 上傳到每台 controller 的 `:5080`，再驗證 |
| 5 | **VM** | 讓卡住的 pod 立刻重拉 |

**步驟 1｜VM**：列出缺的 image

**VM**：結果寫到 `~/missing-images.txt`（完整 image 名稱）

```bash
sudo bash k8s-status.sh --missing
```

**步驟 2｜站點 CubeCOS**：取回清單，確認 VIP registry 實際缺哪些

**CubeCOS**：把清單從 VM 複製回來（金鑰與 FIP 見 `--connect` 的輸出）

```bash
scp -i /tmp/rancher-keys-0/<machine>-id_rsa ubuntu@<FIP>:missing-images.txt .
```

**CubeCOS**：比對 VIP registry，印出 `10/12 ok` 與缺的 image，缺的寫到 `missing-now.txt`

```bash
bash rancher-operation.sh --verify missing-images.txt missing-now.txt
```

**步驟 3｜有網路的 CubeCOS**：把 `missing-now.txt` 帶過去，下載

**CubeCOS**（有網路的）：下載到 `offline-images-fix/`

```bash
bash rancher-operation.sh --download missing-now.txt offline-images-fix
```

**步驟 4｜站點 CubeCOS**：把 `offline-images-fix/` 帶回來，上傳並驗證

**CubeCOS**：用絕對路徑進入放 `offline-images-fix/` 的目錄（避免 `getcwd` 錯誤）

```bash
cd /絕對路徑/
```

**CubeCOS**：推到每台 controller 的 `:5080`

```bash
bash rancher-operation.sh --upload offline-images-fix
```

**CubeCOS**：再比對一次，應為 `N/N ok`

```bash
bash rancher-operation.sh --verify missing-now.txt
```

**步驟 5｜VM**：讓卡住的 pod 立刻重拉

**VM**：讓卡住的 pod 立刻重拉（server 節點刪 pod，worker 節點直接 `crictl pull`）

```bash
sudo bash k8s-status.sh --retry
```

**VM**：確認 `image pull failed` 消失、pod 變成 Running

```bash
sudo bash k8s-status.sh --watch
```

- `--retry` 在 server 節點刪除 ImagePullBackOff 的 pod；在 worker（沒有 kubeconfig）改用 `crictl pull` 直接把缺的 image 拉下來，kubelet 下次重試就會啟動。
- 站點 CubeCOS 本身能連外時（`curl https://registry-1.docker.io/v2/` 有回應），步驟 3 可直接在站點 CubeCOS 執行，不必搬檔案。
- **`--missing` 只列出已經失敗的 image**：補一個、往前一步、再缺下一個，會來回很多次。新版本、新站點請先用完整清單：RKE2 release 的 `rke2-images-core` 加上**所選 CNI**（`rke2-images-cilium` 或 `-calico`）加上 chart 的 `chart-images.txt`。
- 步驟 4 上傳時出現 `getcwd: cannot access parent directories`：shell 所在目錄被刪除或重新掛載，用絕對路徑重新 `cd`。

**案例（runai，11-20）**：叢集選了 Cilium，但離線包只帶了 Calico，`--missing` 每次只抓到 2–3 個，補了三輪；最後直接下載整份 `rke2-images-cilium.linux-amd64.txt`（9 個 image）一次解決。

### 6. (VM → CubeCOS) 節點直接連外網拉 image（沒走 mirror）

**症狀（在 VM 看到）**：`sudo bash k8s-status.sh` 出現

```text
[WARN ] no registry mirror on this node (cluster spec rkeConfig.registries empty): images pull from the internet
[ERROR] rke2-server: ... failed to get runtime image registry.rancher.com/rancher/rke2-runtime:v1.36.6-rke2r1: ... dial tcp 18.198.47.126:443: i/o timeout
```

或 agent 拉 installer image 失敗：`lookup index.docker.io on [::1]:53: connection refused`。

**原因（在 CubeCOS 設定）**：cluster spec 沒有 `rkeConfig.registries`，Rancher 下發給節點的 registries.yaml 是空的，節點只能直接連外網。修正在 CubeCOS 端做，Rancher 再把新設定推到節點。

| 步驟 | 在哪執行 | 做什麼 |
|---|---|---|
| 1 | **VM** | 確認節點拿到的是空的 mirror 設定 |
| 2 | **CubeCOS** | 確認 cluster spec 沒有 mirror |
| 3 | **CubeCOS** | 加上 mirror |
| 4 | **CubeCOS** | 等 Rancher 逐台推到節點 |
| 5 | **VM** | 確認 mirror 生效、rke2 起來 |

**步驟 1｜VM**：確認節點拿到的 mirror 設定

**VM**：看節點拿到的 mirror 設定；`{"configs":{},"mirrors":null}` 代表沒有 mirror

```bash
sudo cat /etc/rancher/rke2/registries.yaml
```

**步驟 2｜CubeCOS**：確認 cluster spec

**CubeCOS**：看 cluster spec 的 registries，以及每台節點 plan 帶的 mirror

```bash
bash rancher-operation.sh --repo <cluster> check
```

```text
== spec.rkeConfig.registries of roy-test
{}
== mirrors in each node's plan (what lands in /etc/rancher/*/registries.yaml)
  roy-test-pool1-9twlq-cvpfm                    NO MIRROR
```

**步驟 3｜CubeCOS**：加上 mirror

**CubeCOS**：先選要 inject 的 registry（Enter = ALL），再選 URL（Enter = VIP:5080）

```bash
bash rancher-operation.sh --repo <cluster> update
```

```text
Registries to mirror:
  1) ALL
  2) docker.io  3) index.docker.io  4) quay.io  5) registry-1.docker.io
  6) registry.k8s.io  7) registry.rancher.com  8) nvcr.io
Select, several allowed (e.g. 2 4 6) [1]:
Mirror URL(s), space-separated [http://<cubesys.control.vip>:5080]:
```

- **`registry.rancher.com` 一定要選**：RKE2 v1.36 的 runtime 與 Rancher 2.14+ 的 CAPI image 都從這裡拉。
- **`nvcr.io`**：要離線裝 NVIDIA GPU Operator 時才需要。
- Mirror 預設指向 VIP；`--upload` 會推到每台 controller（`cubesys.control.addrs`），所以 VIP 換到哪台都有 image。
- 原值會印在畫面上（也在 `/var/log/kubernetes/` 的 run log）。

**步驟 4｜CubeCOS**：等 Rancher 逐台推到節點（見場景 7）

**CubeCOS**：確認每台節點都顯示選的 registry，沒有 `<- old plan`

```bash
bash rancher-operation.sh --repo <cluster> check
```

**步驟 5｜VM**：確認 mirror 生效

**VM**：確認出現 mirrors

```bash
sudo cat /etc/rancher/rke2/registries.yaml
```

**VM**：應看到 `registry http://<VIP>:5080 reachable`，接著 `rke2-server active`

```bash
sudo bash k8s-status.sh --watch
```

若之後出現 `image pull failed: ... not found`：mirror 已生效、只是 `:5080` 缺 image → 場景 5。

- `--repo <cluster> reset`（CubeCOS）會清掉所有 mirror 與 configs（`registries = {}`），離線站點 reset 後無法拉新 image。

**案例**：roy-test、1cc 都是在 UI 手動建的 cluster，沒有 registries；`rke2-generator.sh` 產生的 `03-edit-cluster.yaml` 會自動帶上。

### 7. (CubeCOS) 改了 mirror，部分節點還是舊的

**症狀（在 CubeCOS 看到）**：`--repo update` 或 `reset` 後，`check` 顯示有節點還是舊的設定。

```text
== mirrors in each node's plan (what lands in /etc/rancher/*/registries.yaml)
  v35-pool1-srkp5-69w27      NO MIRROR
  v35-pool1-srkp5-bgzgg      docker.io,quay.io,registry.k8s.io,registry.rancher.com   <- old plan, not rolled out yet
2 node(s) pending: Rancher rolls plans node by node (upgradeStrategy concurrency, default 1); re-check in a few minutes.
```

**原因**：`--repo` 只改 cluster spec，Rancher 依 `upgradeStrategy` concurrency（預設 1）**逐台**套用並重啟 rke2，不是腳本漏做。過幾分鐘再 `check`。

**例外**：cluster 從未起來、bootstrap 節點一直沒收到新 plan（`check` 一直顯示 `NO MIRROR`）時，在該 VM 手寫 `/etc/rancher/rke2/registries.yaml` 後 `systemctl restart rke2-server`，或刪掉 cluster 重建。

### 8. (VM) 能不能連外（線上 / 離線決策）

**VM**：只檢查連外（一般檢查也會跑這段）

```bash
sudo bash k8s-status.sh --net
```

```text
[INFO ] network: default route 192.168.1.1 (ens3), nameservers 8.8.8.8 10.170.51.110, rke2 proxy none
[OK   ] internet: registry-1.docker.io reachable (52.7.124.56, HTTP 401, 0.60s)
[WARN ] internet: nvcr.io resolves to 34.215.85.124 but HTTPS fails (firewall, no route, or proxy needed)
[WARN ] internet: quay.io DNS lookup failed
[OK   ] internet: 3/5 registries reachable
```

- HTTP 401 是 registry 對 `/v2/` 的正常回應，代表可連。
- 全部連不到只算 WARN：離線站點本來就靠 mirror。
- 要逐台檢查整個 cluster：

  **CubeCOS → VM**：在 CubeCOS 執行，逐台連進 cluster 的每個節點跑 `k8s-status.sh --net`

  ```bash
  for m in $(k3s kubectl -n fleet-default get machines.cluster.x-k8s.io -l cluster.x-k8s.io/cluster-name=<cluster> -o jsonpath='{.items[*].metadata.name}'); do echo "== $m"; bash rancher-operation.sh --connect <cluster> "$m" -- sudo bash k8s-status.sh --net; done
  ```

**案例（runai，11-23）**：3 台 control 都能連外，GPU worker 能 ping 8.8.8.8 但 DNS 失敗（GPU 映像檔缺 `/etc/resolv.conf`），修好 DNS 後 GPU Operator 改用線上安裝。

### 9. (CubeCOS) SSH 進某台 VM

**CubeCOS**：選 cluster → 選 machine → 登入

```bash
bash rancher-operation.sh --connect
```

**CubeCOS**：直接指定 cluster 與 machine

```bash
bash rancher-operation.sh --connect <cluster> <machine>
```

**CubeCOS → VM**：不登入，只在 VM 上跑一個指令

```bash
bash rancher-operation.sh --connect <cluster> <machine> -- sudo bash k8s-status.sh
```

- 自動取 SSH 金鑰（secret `<machine>-machine-state`，等同 UI 的 Download SSH Key）、找 FIP（`openstack server list --all-projects`）、取 `sshUser`。
- 每次連線前把 `k8s-status.sh` 複製到 VM 家目錄。
- 金鑰在 `/tmp/rancher-keys-<uid>/`（目錄 700），用完可 `rm -rf /tmp/rancher-keys-$(id -u)`。
- 要對多台一次執行，用場景 12 的 `--node-cmd`。

### 10. (VM → CubeCOS) 為下一個站點預先準備 image

在一個**已經跑起來**的 cluster 上：

**VM**（server 節點）：本機 image 加上全 cluster pod 用到的 image，寫到 `used-images.txt`

```bash
sudo bash k8s-status.sh --used
```

**CubeCOS**（有網路的）：下載

```bash
bash rancher-operation.sh --download used-images.txt offline-images-next
```

帶到新站點 controller

**CubeCOS**（新站點）：上傳到每台 controller 的 `:5080`

```bash
bash rancher-operation.sh --upload offline-images-next
```

**CubeCOS**（新站點）：確認都在 registry

```bash
bash rancher-operation.sh --verify used-images.txt
```

再加上新站點會用到但這個 cluster 沒用到的元件（例如不同 CNI、GPU Operator 的 `gpu-operator-images.txt`）。

### 11. (CubeCOS) App Framework create 卡在 `waiting for all pods to be ready`

`/var/log/appctl/appctl.log` 停在 `kubernetes: waiting for all pods to be ready ...` 很久沒動（appctl 會等 60 分鐘後失敗，錯誤訊息寫成 `after 2400 seconds`）。

常見原因：Rancher 同時跑兩個 `helm upgrade` 搶同一個 release（例如 `rancher-webhook`），輸的那個 `helm-operation-*` pod 的 `helm` container 結束了（`Error: UPGRADE FAILED: another operation (install/upgrade/rollback) is in progress`），但 `proxy` sidecar 不結束，pod 永遠停在 `Running 1/2`，appctl 一直等它 ready。

**CubeCOS**：看有沒有卡住的 helm operation（`--watch` 會 WARN 一次）

```bash
bash rancher-operation.sh --watch <cluster> --once
```

```text
08:12:01 [WARN ] helm operation helm-operation-4zkvk (rancher-webhook) is over but its proxy sidecar keeps it Running 1/2, blocking appctl 'waiting for all pods to be ready'; release now: deployed (revision 1); remove: bash rancher-operation.sh --cleanup cmp-test2
```

**CubeCOS**：列出細節後刪除（先問；`--yes` 不問）

```bash
bash rancher-operation.sh --cleanup <cluster>
```

```text
== helm operation cattle-system/helm-operation-4zkvk: helm exited 123 at 2026-11-26T06:39:20Z, proxy sidecar still running (Running 1/2)
     release rancher-webhook (cattle-system) is now: deployed (revision 1)
     last helm output:
        Error: UPGRADE FAILED: another operation (install/upgrade/rollback) is in progress
   DELETE the operation is over; only the sidecar keeps the pod alive (blocks appctl 'waiting for all pods to be ready').
Delete 1 stuck helm-operation pod(s): cattle-system/helm-operation-4zkvk? [y/N] y
Deleted. appctl's pod wait checks every 10s and goes on by itself.
```

- 只挑 `helm` 已結束超過 120 秒、`proxy` 還在跑的 `helm-operation-*`；剛結束、正在收尾的不動。
- release 現況不是 `deployed` 時會加 `WARN`：刪 pod 不會修好 release，要到 Rancher Apps 重做。
- 透過 `fleet-default/<cluster>-kubeconfig` 讀下游 cluster，不需要另外準備 kubeconfig。
- 案例：2026-11-26 cube-r730 `cmp-test2`，刪掉 `helm-operation-4zkvk` 後 create 在 07:06 繼續；`rancher-webhook` 早已由另一個 operation 裝好。根本修正（appctl 應把 helm 已結束的 helm-operation pod 視為完成）已報給 RD。

### 12. (CubeCOS → VM) 同一個指令 / 腳本在多台節點跑

**CubeCOS**：全部問（選 cluster → 選 machine：數字或 `a` = 全部 → 輸入指令 → 確認）

```bash
bash rancher-operation.sh --node-cmd
```

```text
  a  ALL machines that joined the cluster
Machine number(s), space separated, or a: a
Runs as the machine's ssh user: prefix sudo for root. Or: --bash SCRIPT [ARG...] (runs as root).
Command: sudo ip r replace 10.32.0.0/16 via 192.168.1.254; ip r get 10.32.2.49 | head -1
Cluster cmp-test2, 4 machine(s): cmp-test2-master-c6g6r-jzscc cmp-test2-worker-4kbcf-2hstv ...
Run: sudo ip r replace 10.32.0.0/16 via 192.168.1.254; ip r get 10.32.2.49 | head -1
Proceed? [y/N] y
== cmp-test2-master-c6g6r-jzscc
   10.32.2.49 via 192.168.1.254 dev enp1s0 src 192.168.1.116 uid 1000
...
4/4 ok
```

**CubeCOS → VM**：全部寫在命令列（不問、不確認，可放進腳本）

```bash
# 所有已加入 cluster 的節點
bash rancher-operation.sh --node-cmd <cluster> all -- "sudo ip r replace 10.32.0.0/16 via 192.168.1.254"

# 指定節點（依給的順序）
bash rancher-operation.sh --node-cmd <cluster> <machine1> <machine2> -- "grep registry /etc/hosts"

# 本機腳本以 root 執行（經 ssh stdin 給 sudo bash -s，節點上不留檔案）
bash rancher-operation.sh --node-cmd <cluster> all --bash fix.sh <arg1> "<arg with spaces>"
```

- 連線方式與 `--connect` 相同（SSH 金鑰、FIP、`sshUser`），但不複製 `k8s-status.sh`。
- 一台接一台；每台輸出縮排在 `== <machine>` 下，結尾 `N/M ok` + 失敗清單，有失敗 exit 1。某台失敗不影響其他台。
- `-- COMMAND` 以 ssh 使用者（通常 `ubuntu`）執行，要 root 自己加 `sudo`；`--bash` 一律 root。
- 在提示輸入 `--bash SCRIPT ARG...` 時參數只依空白切開（不認引號）；參數有空白請寫在命令列。
- ⚠️ 在**沒設** `KUBECONFIG` 的 shell 跑（它讀本機 Rancher）；設了會報 `cluster fleet-default/<cluster> not found`。
- 案例：2026-11-26 cube-r730 `cmp-test2`，4 台節點改 `/etc/hosts` 的 registry IP、補 `10.32.0.0/16` host route。

---

## 5. 常見訊息對照

| 看到 | 原因 | 處理 |
|---|---|---|
| `error loading CA cert for probe ...: no such file` | rke2-server 還沒啟動，是結果不是原因 | 看其他錯誤 |
| `lookup index.docker.io on [::1]:53: connection refused` | VM 沒有 DNS，且沒有 mirror | `rancher-operation.sh --repo <cluster> update` |
| 節點 `registries.yaml` 是 `{"configs":{},"mirrors":null}` | cluster spec 沒有 `registries` | `rancher-operation.sh --repo <cluster> update` |
| update 後節點仍是 mirrors null | bootstrap 節點的 plan 沒更新 | VM 上手寫 `/etc/rancher/rke2/registries.yaml` 後 `systemctl restart rke2-server`，或刪掉 cluster 重建 |
| `failed to get runtime image registry.rancher.com/...: i/o timeout` | 沒 mirror，直接連外網 | 同上，mirror 要包含 `registry.rancher.com` |
| `image pull failed: ... -- not found` | mirror 正常，但 `:5080` 沒這個 image | 補 image（2.2），再 `--retry` |
| Cilium pod `Init:ImagePullBackOff`，node `Ready=Unknown` | 選了 Cilium 但只帶了 Calico 的 image | 下載 `rke2-images-cilium` 清單 |
| `no matches for kind "VolumeSnapshotClass"`（cinder-csi helm-install） | snapshot CRD chart 還沒裝（node 未 Ready） | 等 node Ready 後會自動成功 |
| `dial tcp :10250: connection refused`、`proxy error ... 10250` | node 未 Ready | 先解決 CNI |
| `Unable to find security_group ...` 等建 VM 錯誤，UI 改了仍重複出現 | 舊 MachineSet 仍用舊 template | `rancher-operation.sh --cleanup <cluster>` |
| `failed to bootstrap cluster data: failed to reconcile with local datastore: context deadline exceeded` 每 15 秒重複 | 舊 etcd 被 containerd-shim 留著且卡住，新的 rke2-server 每次都讀它逾時（cmp-fw-33，2026-11-26） | master 上 `sudo bash k8s-status.sh --retry-hard`；不要動 registries、不要 `cluster-reset` |
| `Restoration from etcd snapshot is required` | 初始化過的 etcd 機器全被換掉 | 刪掉 cluster 重建（不要只刪機器） |
| provision log：`parse " http://...": first path segment` | authUrl 前面多了空白 | 修 YAML 後重建機器 |
| `hostname ... not resolvable` | `/etc/hosts` 沒有自己的 hostname | 加 `127.0.1.1 <hostname>` |
| `sudo: kubectl: command not found` | sudo 的 secure_path 不含 rke2 bin | 用 `/var/lib/rancher/rke2/bin/kubectl --kubeconfig /etc/rancher/rke2/rke2.yaml`，或 `sudo -i` |
| upload 時 `getcwd: cannot access parent directories` | shell 所在目錄被刪除或重建（例：cephfs 重掛） | 用絕對路徑重新 `cd` |

## 6. 常用一行

| 要做什麼 | 在哪 | 指令 |
|---|---|---|
| 跟 cluster 建立進度 | CubeCOS | `bash rancher-operation.sh --watch <cluster>` |
| 清掉用舊 template 的 MachineSet、卡住的 helm-operation pod | CubeCOS | `bash rancher-operation.sh --cleanup <cluster>` |
| 看 / 改 mirror | CubeCOS | `bash rancher-operation.sh --repo <cluster> check \| update \| reset` |
| image 在不在 registry | CubeCOS | `bash rancher-operation.sh --verify <list>` |
| 下載 / 上傳 image | CubeCOS（下載：有網路的；上傳：站點） | `--download <list> [DIR]`（有網路主機）/ `--upload [DIR]`（離線 controller） |
| 進 VM | CubeCOS | `bash rancher-operation.sh --connect <cluster> <machine>` |
| 多台節點跑指令 / 腳本 | CubeCOS | `bash rancher-operation.sh --node-cmd <cluster> all -- "<cmd>"` / `--bash <script> [ARG...]` |
| 節點狀態 | VM | `sudo bash k8s-status.sh [--watch]` |
| 缺的 image / 用到的 image | VM | `sudo bash k8s-status.sh --missing` / `--used` |
| 讓 pod 立刻重拉 | VM | `sudo bash k8s-status.sh --retry` |
| 連外檢查 | VM | `sudo bash k8s-status.sh --net` |

## 7. 測試

不需要 cluster，用 stub 跑。需要 bash 4 以上；macOS 內建的 bash 3.2 會失敗，請在 Linux（例：cc141）執行。

```bash
for t in tests/test-*.py; do python3 "$t"; done
```

## 8. 升級與維護腳本

這幾支不屬於「建立下游 cluster」流程，各自獨立。除表中連結的手冊外，不重複說明。

| 腳本 | 什麼時候用 | 重點 |
|---|---|---|
| `rancher-upgrade.sh`（[手冊](rancher-upgrade.md)） | 升級 Rancher（含離線）、升級前檢查、回滾 | `preflight` 唯讀，列 OK／WARN／FAIL 與處理方式，`upgrade` 會先自動跑。離線包預設 slim：只留 cilium、k8s 1.30.12–14 / 1.31.12–14 / 1.32.11–13；升級後各 controller 舊 CLI 改名 `rancher-<舊版本>` |
| `k3s-upgrade.sh`（[手冊](k3s-upgrade.md)） | 舊 CubeCOS 的 local k3s（例如 v1.26.6）要升級，沒有新韌體可換 | 不帶參數會出現互動選單（升級／下載／preflight）；`download` 在連網主機抓各 minor 最新 patch；`upgrade DIR --to 1.29` 在 controller 以 root 一次一台、一級一級升，先做 etcd snapshot、保留舊 binary；結束後把 Rancher 記的期望版本同步成實際版本，消除 UI 警告。多節點路徑尚未在實機驗證 |
| `cancel-k3s-upgrade.sh`（[手冊 9.2](k3s-upgrade.md)） | 有人在 Rancher UI 對 local cluster 按了 Save，`cattle-system` 出現 `k3s-master-plan`／`k3s-worker-plan` 且 job 卡 Pending；或要用 `k3s-upgrade.sh` 前發現這些 plan 存在 | 預設 dry-run，`--apply` 才改；節點版本不一致或有 job 在執行時拒絕。**不會**回復已經升上去的版本 |
| `fix-appfw-registry-ingress.sh` | App Framework 建立卡在 `harbor: waiting for registry ingress ... to become reachable` | 檢查 ingress LB、Designate 記錄、FIP 與 VIP 回程路由是否非對稱；預設 `--check` 唯讀，`--repair` 才搬 FIP 並更新 DNS。與 `rancher-operation.sh --repo`（下游 containerd mirror）無關 |
| `cmp-set-admin.sh` | CMP portal 還在用明文或預設的 Keycloak admin，要換成專用帳號並存進 Secret | `bash cmp-set-admin.sh KUBECONFIG [--check]`。已有 Secret `cmp-portal-keycloak-admin` 時**只報告、不改**；`--check` 只列出會切換的 container；否則建立專用 Keycloak admin、存 Secret、更新 deployment。Helm upgrade 可能覆蓋這些設定。可用 `CMP_NAMESPACE`、`KEYCLOAK_NAMESPACE`、`KEYCLOAK_SERVICE`、`KEYCLOAK_PATH` 覆寫 |

```bash
bash cancel-k3s-upgrade.sh root@10.32.1.210            # dry-run
bash cancel-k3s-upgrade.sh root@10.32.1.210 --apply
```
