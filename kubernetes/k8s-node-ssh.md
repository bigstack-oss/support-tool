# k8s-node-ssh.sh 使用手冊

在**工作站**上，用 Rancher 下載的**下游 cluster kubeconfig**，SSH 進該 cluster 的節點 VM。不需要 CubeCOS controller 權限。

## 1. 什麼時候用

| 情況 | 用這支嗎 |
|---|---|
| 只有 Rancher 下載的 cluster kubeconfig，要登入節點排查 | 用 |
| 有 CubeCOS controller 權限 | 改用 `rancher-operation.sh --connect`（自動查 FIP、複製 `k8s-status.sh`、記錄連線）；要對多台節點跑同一個指令用 `--node-cmd` |
| 節點不是 Rancher node driver 建立的（custom cluster、匯入的叢集） | 不適用：沒有 `<machine>-machine-state` secret，取不到金鑰 |

## 2. 需求

- 工作站：macOS 或 Linux，bash 3.2 以上（macOS 內建即可）。
- 指令：`kubectl`、`base64`、`tar`、`ssh`（缺少會直接報錯）。
- 從 Rancher UI 下載的下游 cluster kubeconfig（Cluster → Download KubeConfig），server 必須是 `https://<rancher>/k8s/clusters/<id>` 的形式。
- **kubeconfig 的使用者必須能讀 Rancher local cluster 的 `fleet-default` namespace**（clusters、machines、secrets）。權限不足會出現 `cannot read clusters in Rancher local cluster`。
- 工作站要能連到節點的 IP（內網、VPN 或路由）。Rancher 記錄的通常是內部 IP；要走 floating IP 見下面的 `SSH_IP`。

## 3. 用法

```
bash k8s-node-ssh.sh -f KUBECONFIG [-tls 0|1] [MACHINE] [-- COMMAND...]
```

| 參數 | 說明 |
|---|---|
| `-f KUBECONFIG` | 必填。下游 cluster 的 kubeconfig |
| `-tls 1` | 驗證 Rancher 憑證（預設） |
| `-tls 0` | 不驗證 Rancher 憑證，用在憑證無法驗證時（自簽、過期） |
| `MACHINE` | CAPI machine 名稱。省略就列出該 cluster 的所有 machine 讓你選號碼 |
| `-- COMMAND...` | 執行這個指令後結束，不開互動 shell |

環境變數：

| 變數 | 預設 | 說明 |
|---|---|---|
| `NS` | `fleet-default` | machine 與 secret 所在的 namespace |
| `SSH_IP` | 空 | 改連這個 IP，而不是 Rancher 記錄的 IP（例如 floating IP） |

### 範例

```bash
# 列出節點 → 輸入號碼 → 登入
bash k8s-node-ssh.sh -f ~/Downloads/cluster.yaml

# 直接指定 machine
bash k8s-node-ssh.sh -f ~/Downloads/cluster.yaml runai-gpu-g4lj9-5j7fc

# 登入後執行一個指令就結束（VM 上要已有該腳本，這支不會幫你複製）
bash k8s-node-ssh.sh -f ~/Downloads/cluster.yaml runai-gpu-g4lj9-5j7fc -- sudo bash k8s-status.sh

# Rancher 憑證無法驗證
bash k8s-node-ssh.sh -f ~/Downloads/cluster.yaml -tls 0 runai-gpu-g4lj9-5j7fc

# 改連 floating IP
SSH_IP=<floating-ip> bash k8s-node-ssh.sh -f ~/Downloads/cluster.yaml runai-gpu-g4lj9-5j7fc
```

選單的樣子：

```
cluster runai (c-m-xxxxxxxx):
  1  runai-gpu-g4lj9-5j7fc   Running   runai-gpu-g4lj9-5j7fc
  2  runai-master-abcde-xyz  Running   runai-master-abcde-xyz
Machine number:
```

## 4. 運作流程

1. 從 kubeconfig 的 `server` 取得 Rancher 位址與 cluster ID。
2. 用同一個 token 連到 Rancher **local** cluster（`/k8s/clusters/local`），在 `fleet-default` 找出對應的 cluster 和 machine。
3. 讀 secret `<machine>-machine-state`，解出 SSH 金鑰和 `config.json`（等同 UI 的 Download SSH Key）。
4. 從 `config.json` 取得 `SSHUser`（沒有則 `root`）、`SSHPort`（沒有則 `22`）、IP（沒有則取 machine 的 InternalIP；`SSH_IP` 優先）。
5. `ssh` 連線；結束後刪除暫存的金鑰。

## 5. 安全

- 金鑰存在權限 700 的暫存目錄，離開時（正常結束或中斷）自動刪除。
- 使用 `-tls 0` 時，會在同一個暫存目錄寫一份只含 token 的 kubeconfig，同樣在結束時刪除。
- `sshUser`、`sshPort`、IP 都來自 cluster 物件，會先驗證格式；不合格就拒絕，避免被當成 ssh 選項。
- 連線使用 `IdentitiesOnly=yes` 和 `StrictHostKeyChecking=accept-new`：第一次連線的主機金鑰會記入你自己的 `~/.ssh/known_hosts`，之後主機金鑰變了會被拒絕。VM 重建後 IP 相同、金鑰改變時，需要先清掉 `known_hosts` 裡的舊紀錄。
- 這支腳本使用你的 Rancher token，等於你有多大權限，就能連多少節點；請保管好 kubeconfig。

## 6. 錯誤對照

| 訊息 | 原因與處理 |
|---|---|
| `no Rancher server (https://<rancher>/k8s/clusters/<id>) in ...` | 不是 Rancher 產生的下游 cluster kubeconfig，或是用了直連（非 Rancher 代理）的 kubeconfig |
| `no token in ...` | `-tls 0` 需要 kubeconfig 內有 token；用 token 方式的 kubeconfig |
| `cannot read clusters in Rancher local cluster (...)` | 該使用者沒有讀 `fleet-default` 的權限；換有權限的帳號，或改在 controller 上用 `rancher-operation.sh --connect` |
| `no cluster in fleet-default with id ...` | kubeconfig 的 cluster 不是 Rancher 佈建（RKE2／K3s）的叢集，或 `NS` 不對 |
| `no machines in cluster ...` | 該 cluster 沒有 CAPI machine（例如 custom／匯入的叢集） |
| `no SSH key in secret ...-machine-state (not a node-driver machine, or not created yet)` | 不是 node driver 建的 machine，或 VM 還沒建好 |
| `no IP for <machine>; set SSH_IP` | Rancher 沒有記錄 IP；用 `SSH_IP=` 指定 |
| `refusing sshUser / sshPort / IP ...` | cluster 物件裡的值格式不合法，不會連線；請檢查該 machine 的設定 |
| ssh 逾時或 `Connection refused` | 工作站連不到該 IP（VPN／路由）；用 floating IP 時加 `SSH_IP=` |
| `Permission denied (publickey)` | 該 machine 的金鑰與實際 VM 不符（VM 被重建）；確認 machine 名稱 |
| `REMOTE HOST IDENTIFICATION HAS CHANGED` | VM 重建後主機金鑰改變；刪除 `~/.ssh/known_hosts` 中該 IP 的舊紀錄 |

## 7. 與 `rancher-operation.sh --connect` 的差別

| | `k8s-node-ssh.sh` | `rancher-operation.sh --connect` |
|---|---|---|
| 在哪裡跑 | 工作站 | CubeCOS controller |
| 需要什麼 | kubeconfig（加讀 `fleet-default` 的權限） | controller 權限、`cubectl`、openrc、`jq` |
| IP | Rancher 記錄的 IP；用 `SSH_IP` 手動指定 FIP | 自動查 OpenStack 的 floating IP |
| 其他 | 無 | 自動把 `k8s-status.sh` 複製到 VM、記錄連線、host key 固定在專用檔案 |
| 對多台節點跑同一指令 | 不支援（一次一台） | `--node-cmd` |

## 8. 已知限制

- 一次只連一台；要對多台跑指令，用 controller 上的 `rancher-operation.sh --node-cmd`。
- 只支援 node driver（OpenStack、vSphere 等）建立的節點。
- 沒有連線紀錄檔，也不會複製檔案到 VM；要用 `k8s-status.sh` 請先 scp，或用 `--` 搭配 `sudo bash -s` 之類自己處理。
- 有 `known_hosts` 衝突時，不會自動處理。
