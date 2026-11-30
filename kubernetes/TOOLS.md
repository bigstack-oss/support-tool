# Rancher / RKE2 工具說明

`support-tool/kubernetes/` 下的腳本：用在 CubeCOS 上的 Rancher 升級、建立下游 RKE2 cluster、排查卡住的 cluster、離線補 image。
內容整理自 2026-11 北醫（TMUH，離線站點）處理經驗。

依症狀找做法（機器一直重建、缺 image、mirror…）請看 **[SCENARIOS.md](SCENARIOS.md)**。

## 1. 一覽

| 腳本 | 在哪裡跑 | 什麼時候用 | 會改東西嗎 |
|---|---|---|---|
| `rancher-upgrade.sh` | CubeCOS controller | Rancher 升級 / 回滾 / 下載離線包 | 會（Helm upgrade） |
| `create-k8s.sh` | CubeCOS controller | 一次問完（名稱、project、網路、image、pool、版本），直接在 Rancher 建好下游 RKE2 cluster；`--dry-run` 只驗證不建 | 會（project_create、rke2-generator、Rancher 物件，先詢問） |
| `rke2-generator.sh` | CubeCOS controller | 要建一個新的下游 RKE2 cluster，產生 Rancher UI 要貼的設定 | 會（OpenStack role、flavor） |
| `rancher-operation.sh --watch` | CubeCOS controller | cluster 建立中，想看進度與錯誤 | 不會 |
| `rancher-operation.sh --cleanup` | CubeCOS controller | 在 UI 修正 machine pool 後，清掉還在用舊設定的 MachineSet | 會（刪 MachineSet，先詢問） |
| `rancher-operation.sh --repo` | CubeCOS controller | 下游 cluster 的 registry mirror：查看、設定、清除 | `update` / `reset` 會 |
| `rancher-operation.sh --download` / `--upload` | 有網路的主機 / 離線 controller | 缺 image，要從外面帶進離線站點 | `--upload` 會（推進 registry） |
| `rancher-operation.sh --verify` | 離線 controller | 建 cluster 前，確認清單上的 image 都已在 VIP registry | 不會 |
| `rancher-operation.sh --connect` | CubeCOS controller | 要 SSH 進下游 cluster 的 VM（自動取金鑰、FIP、sshUser） | 不會（金鑰存到 `/tmp/rancher-keys-<uid>`） |
| `rancher-node-ssh-with-kubeconfig.sh -f KUBECONFIG [-tls 0] [MACHINE] [-- CMD]` | 工作站（Mac / Linux），只需 kubectl | 沒有 controller 權限，只有 Rancher 下載的 cluster kubeconfig，要 SSH 進下游 VM；連 Rancher 給的 IP，FIP 用 `SSH_IP=` | 不會（金鑰放暫存目錄，結束即刪） |
| `k8s-status.sh` | 下游 VM 內（sudo） | VM 已開機，想知道 RKE2 卡在哪 | 只有 `--retry`、`--retry-hard` 會 |

不寫死 IP：`rancher-operation.sh` 從 `/etc/settings.txt` 讀（`cubesys.control.addrs`、`cubesys.control.vip`），`rancher-upgrade.sh`、`rke2-generator.sh` 用 `cubectl node list -r control`。每台 controller 有自己的 registry（`:5080`，HTTP，互不同步），所以上傳一律推到每一台。

`rancher-operation.sh`、`rancher-upgrade.sh` 每次執行的輸出都會另存 log，連同升級的 recovery 紀錄，一律放在 `/var/log/kubernetes/`（`LOG_DIR` 可改；目錄不可寫時只警告、照常執行）：

| 檔案 | 來源 |
|---|---|
| `rancher-operation-<option>[-<cluster或清單>]-<時間>.log` | `rancher-operation.sh` 各選項 |
| `rancher-upgrade-<action>-v<版本>-<時間>.log` | `rancher-upgrade.sh` |
| `rancher-recovery-<舊版本>-XXXXXX/` | 升級前的 Helm values / history，回滾用 |

複製腳本到站點後先比對 `md5sum`，並在**腳本所在目錄**執行；舊版腳本少了新函式會出現 `command not found`。

## 2. 依情境

### A. 升級 Rancher（離線）

1. 有網路的主機：`bash rancher-upgrade.sh download v2.15.3 /data/rancher-v2.15.3`
2. 把資料夾帶到站點 controller
3. `bash rancher-upgrade.sh offline v2.15.3 /data/rancher-v2.15.3`（或直接 `bash rancher-upgrade.sh` 用選單）
4. **一次只升一個 minor**：2.11 → 2.12 → 2.13 → 2.14 → 2.15

### B. 建新的下游 RKE2 cluster

1. Controller 上：`bash rke2-generator.sh`，選 region / domain / project
2. Rancher UI 建 cluster，貼入：
   - `01-rke2-config.txt` 的值（OpenStack 連線資訊）
   - `02-additional-manifest-offline.yaml`（離線站點）或 `02-additional-manifest.yaml`（有網路）→ Additional Manifest
   - `03-edit-cluster.yaml` 的 `registries` 段 → Edit as YAML，放在 `spec.rkeConfig` 下
3. 確認 cluster 要的 image 已在 `:5080`（RKE2 core + 所選 CNI + chart images，見 D）
4. 跟進度：`bash rancher-operation.sh --watch <cluster>`

### C. Cluster 卡住

```text
controller: bash rancher-operation.sh --watch <cluster> --once   # Rancher 端：機器、plan 失敗、建 VM 失敗
      VM:   sudo bash k8s-status.sh                         # 節點端：agent、registry、rke2、image、pod
```

- machine pool 設定錯（SG、flavor、network…）→ 在 Rancher UI 改好，再 `bash rancher-operation.sh --cleanup <cluster>`
- 沒 mirror → `bash rancher-operation.sh --repo <cluster> update`
- 缺 image → 走 D，傳完在 VM 上 `sudo bash k8s-status.sh --retry`

### D. 離線補 image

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

## 3. 各工具

### rancher-upgrade.sh

- **哪裡**：CubeCOS controller（需 kubectl、helm、skopeo、jq、cubectl）
- **怎麼用**：

  ```bash
  bash rancher-upgrade.sh                                   # 選單：1 線上 2 離線 3 回滾 4 下載
  bash rancher-upgrade.sh download v2.15.3 /data/rancher-v2.15.3
  bash rancher-upgrade.sh verify   v2.15.3 /data/rancher-v2.15.3
  bash rancher-upgrade.sh offline  v2.15.3 /data/rancher-v2.15.3
  ```

- **自動處理**：把 image 灌進每台 controller 的 `:5080`。2.14 以後 CAPI provider image 寫死 `registry.rancher.com`，腳本會加 mirror；在舊 k3s（v1.26，CubeCOS 3.1.0）上還會預先 tag image。升級後等 `capi-controller-manager` 就緒，並列出 ImagePullBackOff 的 pod。
- **注意**：下載選單只列每個 minor 的最新 patch。完整說明見 [`rancher-maintenance.md`](rancher-maintenance.md)。

### rke2-generator.sh

- **哪裡**：CubeCOS controller（需 `/etc/admin-openrc.sh`）
- **怎麼用**：`bash rke2-generator.sh`，依提示選 region、domain、project；選既有專案編號可重新產生設定檔
- **產出**（`./rke2-config/<project>/`，並 rsync 到所有 controller）：

  | 檔案 | 用途 |
  |---|---|
  | `01-rke2-config.txt` | Rancher UI 要填的 OpenStack 值 |
  | `02-additional-manifest.yaml` | Additional Manifest（從網路抓 chart） |
  | `02-additional-manifest-offline.yaml` | 同上，chart 內嵌（`chartContent`），離線站點用 |
  | `chart-images.txt` | 上述 chart 用到的 image（需 helm） |
  | `03-edit-cluster.yaml` | 含 `registries`：docker.io、registry.k8s.io、quay.io、registry.rancher.com → 每台 controller `:5080` |

- **前置**：離線版需要 chart tgz 放在 `CHART_DIR`（預設 `./rke2-config/charts`），檔頭有 `helm pull` 指令。
- **會改**：在 project 加 admin role、建立 `appfw.*` flavor。
- **已知問題**：`imageName` 只找名稱 `ubuntu` 開頭的 image，找不到會是 `null`，需手動填。

### k8s-status.sh（原 rke2-node-check.sh）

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
  | `--retry-hard [--yes]` | `systemctl stop` rke2-server/agent → `rke2-killall.sh` → 確認 etcd / kube-apiserver / containerd-shim 全結束 → `start --no-block`。**本節點所有 pod 會中斷**（單一 master = 整個 API 停）。先問 `yes`；非互動（`--connect ... --`）要加 `--yes`。有殘留就不啟動 |

- **檢查順序**：hostname / DNS / 磁碟 / NTP → cloud-init → rancher-system-agent（能否連 Rancher）→ registries.yaml 的 mirror 可否連 → rke2-server/agent 狀態與錯誤 → image 拉取失敗 → node Ready、異常 pod → cattle-cluster-agent
- **已過濾的雜訊**：probe 找不到 CA cert（rke2-server 還沒起來時一定會有）、`watch ended`、`secret received was too old`
- **輸出的 image 名稱**一律完整（`rancher/x` → `docker.io/rancher/x`），可直接給 `rancher-operation.sh --download`。

### rancher-operation.sh

一支腳本七個功能：`--watch`、`--cleanup`、`--connect`、`--repo`、`--download`、`--upload`、`--verify`。`bash rancher-operation.sh` 不帶參數會顯示說明。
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
- **注意**：update / reset 只改 spec，Rancher 依 `upgradeStrategy` concurrency（預設 1）逐台套用並重啟 rke2，`check` 會在還沒輪到的 node 後面標 `<- old plan`；過幾分鐘再 `check`。若 bootstrap 節點一直沒收到新 plan，見第 4 節「仍是 mirrors null」。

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

## 4. 常見訊息對照

| 看到 | 原因 | 處理 |
|---|---|---|
| `error loading CA cert for probe ...: no such file` | rke2-server 還沒啟動，是結果不是原因 | 看其他錯誤 |
| `lookup index.docker.io on [::1]:53: connection refused` | VM 沒有 DNS，且沒有 mirror | `rancher-operation.sh --repo <cluster> update` |
| 節點 `registries.yaml` 是 `{"configs":{},"mirrors":null}` | cluster spec 沒有 `registries` | `rancher-operation.sh --repo <cluster> update` |
| update 後節點仍是 mirrors null | bootstrap 節點的 plan 沒更新 | VM 上手寫 `/etc/rancher/rke2/registries.yaml` 後 `systemctl restart rke2-server`，或刪掉 cluster 重建 |
| `failed to get runtime image registry.rancher.com/...: i/o timeout` | 沒 mirror，直接連外網 | 同上，mirror 要包含 `registry.rancher.com` |
| `image pull failed: ... -- not found` | mirror 正常，但 `:5080` 沒這個 image | 補 image（情境 D），再 `--retry` |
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
| 2.14+ CAPI provider `Unavailable`、ErrImagePull | CAPI image 寫死 `registry.rancher.com` | `rancher-upgrade.sh` 已自動處理；舊 k3s 需 tag 或滾動重啟 k3s |

## 5. 其他腳本

| 腳本 | 說明 |
|---|---|
| `rancher-maintenance.sh`、`rancher-offline-upgrade.sh`、`rancher-download.sh` | 舊入口，轉呼叫 `rancher-upgrade.sh` |
| `codex-rancher-upgrade.sh` | 另一份獨立的 2.11 → 2.12 升級工具，未納入上述流程 |
| `rancher-openstack-offline.sh` | 獨立打包工具：Rancher + RKE2 + OpenStack CCM / Cinder / Manila / NFS |
| `cmp-set-admin.sh` | CMP portal 的 Keycloak admin 設定（`bash cmp-set-admin.sh KUBECONFIG [--check]`） |

## 6. 測試

不需要 cluster，用 stub 跑。需要 bash 4 以上；macOS 內建的 bash 3.2 會失敗，請在 Linux（例：cc141）執行。

```bash
for t in tests/test-*.py; do python3 "$t"; done
```
