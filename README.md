# org-sync

把 `HyperSynapseNetwork` GitHub 组织下的公开仓库镜像到 Gitee 组织 `HyperSynapse-Network`，并保持自动同步。

## 范围

- GitHub 侧：`HyperSynapseNetwork` 下所有非空公开仓库（含归档仓库）。
- Gitee 侧：同名仓库；已存在则用 `git push --mirror` 覆盖分支与 tag，不存在则通过 Gitee API 创建。
- 同步内容：分支、tag、提交历史；Release（tag 对应的名称/说明；默认上传最新 Release 的资产到 Gitee，可用 `asset_releases` 调整）；仓库 description/homepage；**不包含** GitHub Issues、PR、Actions secrets。
- Gitee 已有但 GitHub 没有的仓库（例如 `phira`）不会被删除或修改。

## 启用

1. 在 Gitee 生成私人令牌（设置 → 私人令牌，勾选 `projects` 读写）。
2. 在 GitHub 仓库 `HyperSynapseNetwork/org-sync` 添加 Actions secret：

   ```sh
   gh secret set GITEE_TOKEN --repo HyperSynapseNetwork/org-sync
   ```

   或在仓库 Settings → Secrets and variables → Actions 中添加 `GITEE_TOKEN`。

3. 如 Gitee 用户名不是 `firefly_hsn`，添加仓库变量 `GITEE_USER`（Settings → Variables），或修改 workflow 的默认值。
4. 手动触发一次：

   ```sh
   gh workflow run sync-to-gitee.yml --repo HyperSynapseNetwork/org-sync
   ```

之后每小时的第 17 分钟自动同步；也可以在 Actions 页面手动 dispatch，`repos` 输入可只同步指定仓库（逗号分隔），`release_sync` 可关闭 Release/元数据同步，`asset_releases` 控制同步资产的最近 Release 数量（默认 `1`，可设 `3` 或 `all`），`max_asset_mb` 控制单资产大小上限（默认 `100`，`0` 为不限制；只想快速同步 Release 说明/小资产时设 `10`），`upload_parallel` 控制并发上传数（默认 `2`），`dry_run=true` 只打印将执行的操作不写入 Gitee。

## 本地一次性迁移

```sh
GITEE_TOKEN=... GITEE_USER=firefly_hsn \
  bash scripts/sync-to-gitee.sh
```

也可以只迁移指定仓库：

```sh
GITEE_TOKEN=... REPOS="Phira-mp-plus,HSNPhira" bash scripts/sync-to-gitee.sh
```

## 限制

- `git push --mirror` 会覆盖 Gitee 侧同名仓库的历史；不要直接在 Gitee 上改这些镜像仓库，改动会在下一次同步被覆盖。
- Gitee 仓库的默认分支会在同步后按 GitHub 的 HEAD 设置。
- 首次同步会把现有 6 个旧 Gitee 仓库更新到 GitHub 最新状态，并新建缺少的仓库。
- 令牌只存放在 GitHub secret 中；脚本不会把令牌写入文件或日志（GitHub Actions 会自动掩码 secret）。
- Release 资产默认只同步最新 Release（`RELEASE_ASSET_RELEASES` 默认 `1`，可设 `3`/`all`）：GitHub-hosted runner 跨境上传 Gitee 实测约 14–20 KB/s，单个 Release（13 个资产约 102 MB）全量上传约需 1.5–2 小时，3 个 Release 约 300 MB 需 4–5 小时（接近单 job 6 小时上限）。因此 `max_asset_mb` 默认 `100`（Gitee 单附件上限），可用 `max_asset_mb=10` 做只同步 Release 说明/小资产的快速运行；超过上限的资产会跳过并告警。大二进制也可在**国内网络本地**补传：`GITEE_TOKEN=... RELEASE_MAX_ASSET_MB=0 RELEASE_UPLOAD_PARALLEL=1 bash scripts/sync-releases-to-gitee.sh`（按附件名幂等、可续传；受超时/丢连接影响可能需多次重试）。
- 上传按文件大小动态设置超时并检测卡死（`--speed-limit`）；超过 Gitee 单附件 100 MB 的资产会跳过；失败会以 warning 记录，下次运行按附件名幂等补传，不阻塞代码镜像与 Release 元数据同步。
- 仓库元数据 PATCH 需要携带 `name`（Gitee 要求，即使名称不变）；description/homepage 为空时不会覆盖 Gitee 已有值。
