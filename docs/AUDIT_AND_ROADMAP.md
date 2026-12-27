# 源码审计报告与轻量化改造记录

> **设计参考**：`https://gitlab.com/fscarmen/warp`（提交 `3f801392`）。当前仓库已完成**清洁室重写**并统一采用 **MITNC-1.0（MIT + NO CLAUDE）** 许可（不含上游源码）。

## 一、已确认并处理的上游缺陷

### 1. 严重 / 高危（已全部消除）

- [x] **`scripts/legacy/docker.sh` 文件损坏（重复拼接）**：已移除 `scripts/legacy/`。
- [x] **`scripts/legacy/mac.sh` 失修（`sw_vesrs` 拼写错误、缺失二进制）**：已移除 `scripts/legacy/`。
- [x] **供应链与 TLS 安全隐患**：
  - 移除运行期 `bash <(curl ... api.sh)`、BBR 与 `unlock.sh` 动态执行。
  - 移除全部 `curl -k` 与 `wget --no-check-certificate`，强制 `--proto '=https' --proto-redir '=https' --tlsv1.3`。
  - 所有二进制与远程 `api.sh` 均强制校验 `SHA256SUMS`。
  - 新增透明可审计补丁 [wireguard-go-patch/reserved.patch](../wireguard-go-patch/reserved.patch)（基于 `WireGuard/wireguard-go@0.0.20250522`），替代黑盒预编译二进制。
- [x] **硬编码共享账户凭证**：已随 `menu.sh` 重构彻底移除。

### 2. 逻辑与兼容 Bug（已全部修复）

- [x] **`NonGlobal.sh` 策略路由残留**：修复 `stop` 删错规则问题，并改为动态读取账户 `v4` 地址（兼容免费版 `172.16.0.2` 与 Zero Trust Team `100.96.x.x`）。
- [x] **`api.sh` Zero Trust `get_token()` 兼容性 Bug**（实测 `your-org.cloudflareaccess.com` 发现）：兼容 `HTTP/1.1` 与 `HTTP/2`、Header 不区分大小写、完整透传 `kid=...&meta=...` 查询串、邮箱 `@` URL 编码。
- [x] **`api.sh` 安全与健壮性**：移除 `root` 强制要求、移除第三方密钥生成接口 `warp.cloudflare.now.cc` 回退、`register_account()` 增加 5 次上限重试、补齐 `json_escape()`、增加 `--cancel` 别名、清理全部 13 处 ShellCheck error/warning。
- [x] **`wireproxy` 旧源与 `ACTION[n]()` 语法阻断**：统一改用 `windtf/wireproxy`，彻底消除 `ACTION[n]()` 与 `eval`。
- [x] **遥测与明文 IP 接口依赖**：移除 `stat.cloudflare.now.cc` 与 `http://ip.cloudflare.nyc.mn`，统一切换为自建 HTTPS Worker（`https://warp.example.com`）+ 原生 `/cdn-cgi/trace`。

## 二、轻量化体量对比

- **改造前（上游基线）**：`scripts/` 共 **6 个脚本文件、7,300+ 行**（含损坏/失修的 `legacy/`、2,848 行 `menu.sh`、1,444 行 `warp-go.sh`、996 行 `api.sh`）。
- **改造后（当前轻量版）**：`scripts/` 仅保留 **2 个脚本文件**（`warp.sh` 一屏扁平 `0–18` 菜单 + 加固版 `api.sh`），零 `eval`、零遥测、`shellcheck --severity=warning` **0 告警阻断**。

## 三、已完成 / 待线上部署路线图

### 本地研发与校验（已完成）
- [x] 移除冗余/损坏脚本与非核心杂项（BBR、Netflix 爬虫、`unlock.sh`、官方 Client、`iptables` 分流、导出功能）。
- [x] 重构 `scripts/warp.sh`（一屏 `0–18` 扁平菜单、完整 `IPv4`/`IPv6` 文案、内核/`wireguard-go` 手动切换、IPv4/IPv6 出站优先、Free/Zero Trust Team/License 账号管理）。
- [x] 真机实测 Cloudflare Zero Trust（50 席位 Free 计划）WireGuard `curve25519` 入组与后端核验。
- [x] 升级 `worker/` 为 IP API + R2 一体化服务，并补充零依赖单元测试。
- [x] 创建并验证 `wireguard-go-patch/reserved.patch`（`go test ./...`、`GOOS=linux GOARCH=amd64 go build`、`git apply --check`）。
- [x] 启用 `.github/workflows/lint.yml` 严格阻断门禁，并升级 `sync-binaries.yml`（透明编译 + Releases + 可选 R2 同步）。

### 线上部署（待确认执行）
- [ ] 在 Cloudflare 创建专用 R2 桶 `warp-suite`。
- [ ] 部署 `worker/` 并绑定自定义域 `warp.example.com`。
- [ ] 推送仓库至 GitHub/GitLab 并触发一次 `sync-binaries.yml` 填充 R2 与 GitHub Releases。
