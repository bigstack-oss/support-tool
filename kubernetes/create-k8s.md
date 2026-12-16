# create-k8s.sh 使用手冊

在 CubeCOS controller 上，一次問完所需資訊，直接在本機 Rancher 建好一個**下游 RKE2 cluster**（OpenStack node driver）。它把原本「先跑 `rke2-generator.sh`、再到 Rancher UI 貼設定」的手動流程合成一步。

> 會改動 OpenStack（project、role、flavor、Manila share network）與 Rancher（cluster 物件）。最後的 `kubectl apply` 前會顯示摘要並詢問，沒有回答 `y` 就不會建立 cluster。

## 1. 什麼時候用

| 情況 | 是否適用 |
|---|---|
| 要在 CubeCOS 上建一個新的下游 RKE2 cluster（含 GPU worker pool 等） | 適用 |
| 想先確認參數、網路、image、版本都沒問題，但還不要建 | 適用，用 `--dry-run`（見 5） |
| 只想重新產生 Rancher UI 要貼的設定檔，不透過腳本建 cluster | 改跑 `rke2-generator.sh` |
| 已建好的 cluster 要改 machine pool、registry mirror | 不適用。改用 Rancher UI 與 `rancher-operation.sh --cleanup / --repo` |
| 建好之後要追進度 | 建立完成會問要不要接著跑 `rancher-operation.sh --watch <cluster>` |

## 2. 前置條件

- 在 **CubeCOS controller** 上以可用 `/etc/admin-openrc.sh` 的帳號執行；`rke2-generator.sh` 必須與本腳本**在同一個目錄**。
- 需要 `openstack`、`jq`、`curl`、`cubectl`。
- Rancher 的 **OpenStack node driver 必須是 active**。
- 離線站點：把 `charts/` 目錄連同腳本一起複製到 controller（與腳本同層），離線版 manifest 會自動使用；沒有時會改用線上版，離線站點會拉不到 chart。
- 離線站點要先確認選用的 RKE2 版本，其 image（至少 `rancher/rke2-runtime`）已在各 controller 的 registry（`:5080`）。

## 3. 怎麼用

```bash
bash create-k8s.sh             # 互動式
bash create-k8s.sh --dry-run   # 除了最後的 kubectl apply 都會做
```

## 4. 會問的問題（依序）

| # | 問什麼 | 規則 |
|---|---|---|
| 1 | Region | 只有一個時自動選 |
| 2 | Cluster 名稱 | 小寫英數與 `-`（RFC1123），最長 63；不能是 `local`，不能與既有 cluster 同名 |
| 3 | Project | 選既有的（不列 admin、service、`_diagnostics` 與 heat domain），或新建 |
| 4 | 管理網路（節點 FIP）與對外網路（LB FIP） | 既有 project 只列其 router 有 external gateway 的網路；沒有任何 router 有 external gateway 會直接失敗 |
| 5 | Image | 只列 `os_distro=ubuntu` 的 image，同名重複會拒絕。SSH user 取 image 的 `os_admin_user` 屬性，沒有才問（預設 `ubuntu`） |
| 6 | 節點配置 | **All-in-one**（單一 pool，預設名 `pool1`、數量 1），或 **control plane + workers**（master 預設 3、worker 預設 2，可再加額外 worker pool，例如 GPU）。etcd 節點數只能是 1／3／5。Flavor 只列 ≥4 vCPU、≥8 GB RAM、≥160 GB 磁碟的 |
| 7 | Kubernetes 版本 | 取自 Rancher 的 KDM（只列這版 Rancher 支援的，每個 minor 最新 patch），標 `(local)`＝`:5080` 已有 `rancher/rke2-runtime`，`(online)`＝沒有。手動輸入須符合 `v1.xx.y+rke2rN`；選了 registry 沒有的版本會警告並詢問 |
| 8 | 摘要與 `Proceed? y/N` | 看過再回答 `y` |

CNI 固定 cilium（IPv6 關閉）。

## 5. `--dry-run` 實際會做什麼

只省略最後的 `kubectl apply`，改成 `kubectl apply --server-side --dry-run=server` 向 Rancher 驗證。**之前的步驟照常執行**：新 project 會真的 `hex_cli app project_create`，`rke2-generator.sh` 也會真的加 role、建 flavor。要完全不碰 OpenStack，請選既有 project，並接受 flavor／role 可能被補建。

## 6. 接著自動做的事

1. 新 project：`hex_cli -c app project_create <project> <mgmt> <ext>`。這步若被中斷會失敗，需依 appctl／terraform 狀態處理，不要直接重跑。
2. 以環境變數無提示呼叫 `rke2-generator.sh`（`PROJECT_ID`、`REGION`、`MGMT_NET`、`EXT_NET`、`IMAGE_NAME`、`SSH_USER`），產生 role、flavor、Manila、`01`／`02`／`03` 與 `values.env`。
3. 雲端憑證：已有 `generated_<project>`（`cattle-global-data` 的 secret）就沿用，密碼不同時警告；沒有就建立 `cc-gen-<project>`。
4. 產生 `./rke2-config/<project>/<cluster>-cluster.yaml`，內容：
   - 憑證 Secret（需要時）；
   - 每個 pool 一個 `OpenstackConfig`（secGroups `default,default-k8s`、`insecure: true`、sshPort 22）；
   - `Cluster`（`provisioning.cattle.io/v1`，namespace `fleet-default`），additionalManifest 優先用 `02-additional-manifest-offline.yaml`（chart 內嵌），否則 `02-additional-manifest.yaml`，再加 `03-edit-cluster.yaml`（含各 registry → 每台 controller `:5080` 的 mirror）。
5. 確認後 `kubectl apply --server-side -f`，再詢問是否 `exec bash ./rancher-operation.sh --watch <cluster>`。

## 7. Log

`/var/log/kubernetes/create-k8s-<時間>.log`（`--dry-run` 為 `create-k8s-dry-run-<時間>.log`），600 權限，含 `rke2-generator.sh` 的輸出，`password` 列遮成 `<masked>`；你鍵入的答案不寫入，選單與最後的 Summary 會。`LOG_DIR` 可改位置，目錄不可寫時只警告。

## 8. 常見問題

| 現象 | 原因／做法 |
|---|---|
| flavor 清單沒有 `appfw.*` | 該站點第一次跑 `rke2-generator.sh` 後才會出現 |
| 找不到 ubuntu image／`imageName` 是 `null` | 只認 `os_distro=ubuntu`（generator 單獨跑時認名稱 `ubuntu` 開頭）。先上傳符合條件的 image，或手動填 |
| 網路清單是空的／直接失敗 | 既有 project 的 router 沒有 external gateway，先在 CubeCOS 設好 |
| 版本標 `(online)`，站點是離線 | `:5080` 沒有該版本 image，先用 `rancher-operation.sh --download / --upload` 補，或選 `(local)` 的版本 |
| 建好後卡住 | `bash rancher-operation.sh --watch <cluster>` 看進度；`--debug <cluster>` 看卡在哪；README 第 4 節有依症狀的做法 |
| 要在 VM 內查 | 見 [k8s-status.md](k8s-status.md) |

## 9. 限制

- 單一 region 一次建一個 cluster，不能批次。
- 只建 RKE2＋cilium；不支援其他 CNI 或 k3s。
- 不處理建好之後的變更（改 pool、改 mirror、升版）。
