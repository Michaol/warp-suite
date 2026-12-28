# warp-suite

[![CI](https://github.com/Michaol/warp-suite/actions/workflows/lint.yml/badge.svg)](https://github.com/Michaol/warp-suite/actions/workflows/lint.yml)
[![Quality Gate Status](https://sonarcloud.io/api/project_badges/measure?project=Michaol_warp-suite&metric=alert_status)](https://sonarcloud.io/summary/overall?id=Michaol_warp-suite)
[![License: MITNC-1.0](https://img.shields.io/badge/License-MITNC--1.0-red.svg)](./LICENSE)
[![ShellCheck](https://img.shields.io/badge/ShellCheck-0%20warnings-brightgreen.svg)](./.github/workflows/lint.yml)
[![Cloudflare Workers + R2](https://img.shields.io/badge/Cloudflare-Workers%20%2B%20R2-F38020.svg?logo=cloudflare&logoColor=white)](./worker)
[![Linux Multi-Arch](https://img.shields.io/badge/Linux-amd64%20%7C%20arm64%20%7C%20386%20%7C%20s390x-lightgrey.svg)](#目录结构)

受 [fscarmen/warp](https://gitlab.com/fscarmen/warp) 等优秀开源项目启发、从零清洁室重构的**轻量化、自托管、全链路透明构建** Cloudflare WARP 工具集（全仓采用 **MITNC-1.0 / MIT + NO CLAUDE** 许可）。

通过 **1 个 Cloudflare Worker + 1 个专用 R2 桶 + 2 个轻量 Shell 脚本**，彻底移除遥测上报、硬编码共享凭证、动态远端脚本执行、第三方反代测速以及失修的历史脚本，同时支持 **IPv4 / IPv6 / 双栈、全局 / 非全局、内核 / `wireguard-go-reserved` 切换、WireProxy SOCKS5、IPv4 / IPv6 出站优先级、Free / Zero Trust Team / License 账号管理**。

> 所有线上域名与凭证均为占位符（如 `warp.example.com`、`your-org`），仓库本身不包含任何个人隐私数据或预编译黑盒二进制。

---

## 目录

- [核心特性](#核心特性)
- [目录结构](#目录结构)
- [从 0 开始部署指南](#从-0-开始部署指南)
- [VPS 日常使用（一屏菜单 + 快捷命令）](#vps-日常使用一屏菜单--快捷命令)
- [独立使用 api.sh](#独立使用-apish)
- [一体化 Worker 路由与环境变量](#一体化-worker-路由与环境变量)
- [透明构建 wireguard-go-reserved](#透明构建-wireguard-go-reserved)
- [致谢与上游项目](#致谢与上游项目)
- [许可与声明](#许可与声明)

---

## 核心特性

- **一屏扁平交互菜单（`0–18`，零二级菜单）**：顶部实时展示系统信息、出站优先级、IPv4 / IPv6 与 WARP 状态、账号类型、隧道 IPv4（兼容免费版 `172.16.0.2` 与 Zero Trust `100.96.x.x`）。
- **供应链安全**：强制 HTTPS 与 TLS 1.3（`--proto '=https' --proto-redir '=https' --tlsv1.3`），安装后所有二进制与远程 `api.sh` 下载前强制校验 `SHA256SUMS`（首次自举下载 `warp.sh` 可选手动核验 `SHA256SUMS`）；优先使用 Linux **内核原生 WireGuard**，仅在内核不支持或手动切换（菜单 `6` / `warp b`）时启用透明补丁编译的 `wireguard-go-reserved`（[reserved.patch](./wireguard-go-patch/reserved.patch)）。
- **零外部限流 IP API**：本机查询 `/` 直接读取 Cloudflare 边缘原生 `request.cf`，不消耗第三方 API 额度；指定 IP 查询 `/<ip>` 依次回退 `geojs.io` (HTTPS) → `ip.sb` (HTTPS) → `ip-api.com` (HTTP 兜底)。
- **零费用自托管**：运行在 Cloudflare Workers + R2 免费层（R2 出站流量永久免费，存储免费 10 GB-月，本项目脚本与多架构二进制总计 < 50 MB）。
- **严格工程质量**：`bash -n`、`shellcheck --severity=warning`（零告警阻断）、Worker `tsc --strict`（覆盖 `src/` 与 `test/`）、零依赖 Node 单测及补丁 `go test` / `go build` 全链路验证。

---

## 目录结构

```text
warp-suite/
├── deploy.sh                   # Linux VPS 一键交互部署脚本（下载源配置、SHA256 校验安装与引导启用）
├── scripts/
│   ├── warp.sh                 # 一屏扁平交互菜单 (0-18) + 快捷 CLI 管理脚本
│   └── api.sh                  # Cloudflare WARP (WireGuard / MASQUE / Zero Trust) 纯 Shell 工具
├── worker/                     # 一体化 Cloudflare Worker (IP API + R2 脚本/二进制分发)
│   ├── src/index.ts
│   ├── test/
│   │   ├── index.test.ts       # 零依赖 Node 单元测试
│   │   └── node-test.d.ts
│   ├── wrangler.template.jsonc # 部署配置模板（复制为 wrangler.jsonc 使用，已被 .gitignore 忽略）
│   ├── package.json
│   ├── package-lock.json
│   └── tsconfig.json
├── wireguard-go-patch/         # wireguard-go 0.0.20250522 Reserved 透明补丁
│   ├── reserved.patch
│   └── README.md
├── docs/
│   └── AUDIT_AND_ROADMAP.md    # 上游源码审计报告与轻量化改造记录
├── .github/workflows/
│   ├── lint.yml                # 严格 ShellCheck + Worker 类型/单测 + 补丁编译校验
│   ├── sonar.yml               # SonarQube Cloud 代码质量与安全扫描
│   └── sync-binaries.yml       # 编译 wireguard-go-reserved + 镜像 wireproxy + 同步 Releases/R2
├── sonar-project.properties    # SonarQube Cloud 项目与扫描范围配置
├── LICENSE                     # MITNC-1.0 (MIT + NO CLAUDE)
└── NOTICE.md                   # 上游致谢与许可边界声明
```

---

## 从 0 开始部署指南

支持两种部署形态：**方式 A（推荐，Cloudflare Worker + R2 一体化）** 和 **方式 B（仅 GitHub Releases，无需 Cloudflare 账号）**。

### 懒人一键交互部署（推荐新手，直接在 VPS 运行）

登录你的 Linux VPS，粘贴这一条命令即可：

```bash
curl -fsSLo /tmp/deploy.sh "https://raw.githubusercontent.com/Michaol/warp-suite/main/deploy.sh" && sudo bash /tmp/deploy.sh
```

脚本会自动完成以下全部动作：
- 检测 VPS 系统、架构与 IPv4/IPv6 网络栈，缺 `curl` / `sha256sum` 时引导自动补齐。
- 默认使用官方 GitHub Releases（免 Cloudflare 账号、免域名、免自建 Worker），也可在向导里选用自建 Worker + R2 或自己的 GitHub Fork。
- 强制 HTTPS TLS 1.3 + `SHA256SUMS` 校验下载 `warp.sh` / `api.sh`，安全写入 `/etc/wireguard/warp-suite.env` 并安装全局 `warp` 命令。
- 安装完成后按当前 VPS 网络情况推荐并引导直接启用 WireGuard（IPv4 / IPv6 / 双栈）或 WireProxy SOCKS5。

如需非交互直装，也可直接传参数，例如：

```bash
# 免交互直接走官方源并安装 WireProxy SOCKS5
sudo bash /tmp/deploy.sh --official --action w -y

# 使用自建 Worker + R2 地址
sudo bash /tmp/deploy.sh --url "https://warp.yourdomain.com"
```

> 如果你想自行托管 Cloudflare Worker + R2 或查看每一步手动命令，请继续参考下方分步说明。

### 前置准备

- 一个 GitHub 账号（用于 Fork 本仓库和运行 Actions 自动构建）。
- （方式 A 需要）一个 Cloudflare 账号 + 1 个托管在 Cloudflare 的域名（下文以 `warp.example.com` 为例）+ 本地 Node.js 26+。
- 一台 Linux VPS（Debian / Ubuntu / CentOS / Rocky / Alma / Fedora / Alpine / Arch，架构 `amd64` / `arm64` / `386` / `s390x`）。

### 步骤 1：Fork 并克隆仓库

1. 在 GitHub 上点击本仓库右上角 **Fork** 到你的账号下（假设为 `<YOUR_GITHUB>/warp-suite`）。
2. 克隆到本地：

```bash
git clone https://github.com/<YOUR_GITHUB>/warp-suite.git
cd warp-suite
```

### 步骤 2：部署一体化 Cloudflare Worker + R2（方式 A）

```bash
cd worker
npm ci

# 登录你的 Cloudflare 账号（会打开浏览器授权）
npx wrangler login

# 运行本地类型检查与单元测试
npm run typecheck
npm test

# 1. 创建专用 R2 存储桶（仅首次需要）
npx wrangler r2 bucket create warp-suite

# 2. 复制配置模板（wrangler.jsonc 已被 .gitignore 忽略，不会泄露你的域名）
cp wrangler.template.jsonc wrangler.jsonc
```

编辑 `worker/wrangler.jsonc`，取消注释 `routes` 并填入你的子域名：

```jsonc
"routes": [
  { "pattern": "warp.example.com", "custom_domain": true }
]
```

部署并验证：

```bash
npm run deploy

# 核验健康状态（r2 应为 true）
curl -fsSL https://warp.example.com/health
# 核验本机 IP 与本地化查询
curl -fsSL "https://warp.example.com/?lang=zh-CN"
```

> 若暂时不想绑定自定义域名，也可以直接使用 `workers_dev: true` 分配的 `https://warp-suite.<your-subdomain>.workers.dev`（注意 Cloudflare `caches.default` 边缘缓存仅在自定义域下生效）。

### 步骤 3：通过 GitHub Actions 编译二进制并同步至 Releases / R2

1. 打开你 Fork 的 GitHub 仓库 → **Settings → Secrets and variables → Actions**。
2. （方式 A 同步 R2 必配；仅用方式 B GitHub Releases 可跳过）添加以下两个 Secrets：
   - `CLOUDFLARE_ACCOUNT_ID`：Cloudflare Dashboard 右侧栏的 Account ID。
   - `CLOUDFLARE_API_TOKEN`：在 Cloudflare 创建的 API Token，仅需授予 **R2 Storage Edit**（限定到 `warp-suite` 桶）最小权限。
3. 打开仓库 **Actions** → 选择 **Build & Sync Binaries (Releases + R2)** → 点击 **Run workflow**。
   - 工作流会自动拉取最新 `windtf/wireproxy`（4 架构）、基于 `WireGuard/wireguard-go@0.0.20250522` 应用 [reserved.patch](./wireguard-go-patch/reserved.patch) 交叉编译 4 架构 `wireguard-go-reserved`、打包 `scripts/warp.sh` 与 `scripts/api.sh`、生成统一 `SHA256SUMS`。
   - 产物会发布至 GitHub Release（标签 `upstream-binaries-latest`）；若配置了上述 Secrets，还会自动上传至 R2 桶 `warp-suite`。
4. （方式 A 验证）：

```bash
curl -fsSL https://warp.example.com/bin/SHA256SUMS
curl -fsSI https://warp.example.com/warp.sh
```

> 如需每周自动同步，取消 `.github/workflows/sync-binaries.yml` 中 `schedule` 的注释即可。

### 步骤 4：在 Linux VPS 上安装并运行

#### 方式 A：通过你的 Worker + R2 一体化入口运行（推荐）

先持久化你的服务地址（避免每次手动传环境变量）：

```bash
sudo mkdir -p /etc/wireguard && sudo chmod 700 /etc/wireguard
sudo tee /etc/wireguard/warp-suite.env >/dev/null <<'EOF'
WARP_BASE_URL="https://warp.example.com"
EOF
sudo chmod 600 /etc/wireguard/warp-suite.env
```

然后下载并启动交互菜单（不要使用 `sudo bash <(curl ...)`，默认 `sudoers` 会关闭 `/dev/fd/*`）：

```bash
curl -fsSLo /tmp/warp.sh "https://warp.example.com/warp.sh"
sudo bash /tmp/warp.sh
```

首次安装 WireGuard 或 WireProxy 后，脚本会自动把 `warp.sh` 与 `api.sh` 安装到 `/etc/wireguard/` 并创建 `/usr/local/bin/warp` 软链，之后直接输入 `warp` 即可呼出菜单或执行快捷命令。

#### 方式 B：不使用 Cloudflare R2（直接走 GitHub Releases）

```bash
sudo mkdir -p /etc/wireguard && sudo chmod 700 /etc/wireguard
sudo tee /etc/wireguard/warp-suite.env >/dev/null <<'EOF'
WARP_BASE_URL="https://github.com/<YOUR_GITHUB>/warp-suite/releases/download/upstream-binaries-latest"
WARP_ASSETS_BASE="https://github.com/<YOUR_GITHUB>/warp-suite/releases/download/upstream-binaries-latest"
WARP_IP_API=""
EOF
sudo chmod 600 /etc/wireguard/warp-suite.env

curl -fsSLo /tmp/warp.sh "https://github.com/<YOUR_GITHUB>/warp-suite/releases/download/upstream-binaries-latest/warp.sh"
curl -fsSLo /tmp/api.sh "https://github.com/<YOUR_GITHUB>/warp-suite/releases/download/upstream-binaries-latest/api.sh"
sudo bash /tmp/warp.sh
```

> `WARP_IP_API=""` 时，状态探测会自动回退到 Cloudflare 官方 `https://www.cloudflare.com/cdn-cgi/trace`，无需自建 Worker 也能完整识别 `warp=on/plus/off`。

---

## VPS 日常使用（一屏菜单 + 快捷命令）

### 交互式一屏菜单（`0–18`，零二级菜单）

直接运行 `warp`（首次为 `sudo bash scripts/warp.sh`）：

- **`[WireGuard]`**：`1` 仅 IPv4 / `2` 仅 IPv6 / `3` 双栈 IPv4+IPv6 / `4` 全局↔非全局（`Table = off`，动态适配 `172.16.0.2` 与 Zero Trust `100.96.x.x`）/ `5` 开启↔关闭 / `6` 切换内核↔`wireguard-go`
- **`[WireProxy]`**：`7` 安装/重装 / `8` 开启↔关闭 / `9` 修改监听端口
- **`[出站优先级]`**：`10` IPv4 优先 / `11` IPv6 优先 / `12` 恢复系统默认（基于 `/etc/gai.conf`，Alpine musl 会给出提示）
- **`[账号与出口]`**：`13` 刷新出口 IP（Free 重注册，Team/Plus 仅重启重连）/ `14` 切换免费账号 / `15` 登录 Zero Trust Team（支持组织名 + 邮箱 6 位验证码，或直接粘贴 `com.cloudflare.warp://` Token）/ `16` 填写 26 位 WARP+ License
- **`[系统维护]`**：`17` 刷新状态 / `18` 彻底卸载 / `0` 退出

### 快捷子命令

```bash
warp 4 | 6 | d          # WireGuard 仅 IPv4 / 仅 IPv6 / 双栈
warp g                  # 切换全局 / 非全局 (Table = off)
warp o                  # 开启 / 关闭 WireGuard 接口
warp b                  # 切换内核 / wireguard-go-reserved 后端
warp w [port]           # 安装 WireProxy SOCKS5（默认 40000）
warp p [port]           # 修改 WireProxy 监听端口
warp s [4|6|d]          # 切换 IPv4 优先 / IPv6 优先 / 系统默认
warp n                  # 刷新出口 IP
warp team               # 登录 Zero Trust Team
warp status             # 查看实时状态（IPv4/IPv6 并行探测）
warp u                  # 彻底卸载
warp -h | -v            # 帮助 / 版本
```

---

## 独立使用 `api.sh`

`scripts/api.sh` 为纯 Bash / awk 零依赖工具（无需 `root` 权限，支持 WireGuard、MASQUE 与 Zero Trust）：

```bash
# 注册免费 WireGuard 账号
bash scripts/api.sh --register --file warp-account.conf

# 注册 Zero Trust Team（邮箱验证码获取 Token 并直接注册）
bash scripts/api.sh -o your-org -e you@example.com --file team-account.conf

# 单请求注册 MASQUE 设备（自动区分 Consumer / Zero Trust SNI）
bash scripts/api.sh --masque-register --file masque.json

# 查看 Client ID 与 Reserved 三字节数组
bash scripts/api.sh --id --file warp-account.conf

# 注销设备（兼容旧拼写 --cancle）
bash scripts/api.sh --cancel --file warp-account.conf
```

---

## 一体化 Worker 路由与环境变量

### Worker 路由

| 路由 | 说明 |
| :--- | :--- |
| `GET/HEAD /health` | 健康检查与 R2 绑定状态 |
| `GET/HEAD /` / `/?lang=zh-CN` | 本机 IP、归属地与 WARP 状态（直读 `request.cf`，零外部限流） |
| `GET/HEAD /<ipv4-or-ipv6>` | 指定 IP 查询（`geojs.io` → `ip.sb` → `ip-api.com` 顺序回退，非法输入返回 `400`） |
| `GET/HEAD /warp.sh`、`/api.sh` | 从 R2 桶 `warp-suite` 分发脚本（支持 `ETag`/`304`、`Cache-Control`、`caches.default`） |
| `GET/HEAD /bin/<name>` | 从 R2 分发 `wireproxy`、`wireguard-go-reserved`、`SHA256SUMS`、`VERSIONS.txt`（严格文件名校验防路径穿越，统一 `max-age=300` 防止哈希错配） |

### 客户端环境变量（可写入 `/etc/wireguard/warp-suite.env`）

| 变量名 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `WARP_BASE_URL` | `https://warp.example.com` | 一体化 Worker 地址 |
| `WARP_IP_API` | `${WARP_BASE_URL}` | IP 查询接口（置空则仅用官方 `/cdn-cgi/trace`） |
| `WARP_ASSETS_BASE` | `${WARP_BASE_URL}/bin` | 二进制与 `SHA256SUMS` 下载源（必须 HTTPS） |
| `WARP_ENDPOINT` | *(自动)* | 可选，覆盖默认 WireGuard / WireProxy Endpoint（如 IPv4 UDP 2408 受阻时设为 `[2606:4700:d0::a29f:c001]:2408`） |
| `WARP_SOCKS_PORT` | `40000` | WireProxy 默认 SOCKS5 监听端口 |
| `WARP_KEEPALIVE_INTERVAL` | `5m` | 保活连通性探测间隔 |

> 脚本采用白名单键值解析读取 `/etc/wireguard/warp-suite.env`（不执行 `source`），并拒绝加载组/其他用户可写的配置文件。

---

## 透明构建 `wireguard-go-reserved`

当 VPS 内核不支持原生 WireGuard 或所在网络需要携带 Cloudflare WARP 的 3 字节 `Reserved` 字段时，可在菜单 `6`（或 `warp b`）一键切换至 `wireguard-go-reserved`。详细补丁说明与本地复现命令见 [wireguard-go-patch/README.md](./wireguard-go-patch/README.md)。

---

## 致谢与上游项目

本项目的发展离不开以下优秀的开源项目与社区贡献者：

- **[fscarmen/warp](https://gitlab.com/fscarmen/warp)**：本项目的轻量化架构设计、VPS 极端环境适配思路与交互体验灵感均致敬于 `fscarmen/warp`（本仓库代码均为清洁室重写，不含上游 GPL 源码）。感谢原作者长期维护与社区贡献。
- **[WireGuard](https://www.wireguard.com/) / [WireGuard/wireguard-go](https://github.com/WireGuard/wireguard-go)**：现代化、高性能加密隧道协议及官方 Go 用户态实现。
- **[windtf/wireproxy](https://github.com/windtf/wireproxy)**（源自 **[pufferffish/wireproxy](https://github.com/pufferffish/wireproxy)**）：轻量级用户态 WireGuard → SOCKS5/HTTP 代理工具。
- **[Cloudflare](https://1.1.1.1/)**：提供免费的 WARP、Zero Trust、Workers 与 R2 基础设施。
- **相关生态项目与先驱**：[ViRb3/wgcf](https://github.com/ViRb3/wgcf)、[ProjectWARP/warp-go](https://gitlab.com/ProjectWARP/warp-go)、[P3TERX/warp.sh](https://github.com/P3TERX/warp.sh)、[badafans/warp-reg](https://github.com/badafans/warp-reg)。

---

## 许可与声明

本项目遵循 **MIT + NO CLAUDE License (`MITNC-1.0`)** 许可证（`LicenseRef-MITNC-1.0`，见 [LICENSE](./LICENSE)）；对所有非排除方（含商用）完全开放，仅明确排除 Anthropic, PBC 及其关联方 / Claude 模型与爬虫。其中 [wireguard-go-patch/reserved.patch](./wireguard-go-patch/reserved.patch) 为兼容上游 `WireGuard/wireguard-go` 采用标准 **MIT** 许可。相关说明详见 [NOTICE.md](./NOTICE.md)，设计与改造记录见 [docs/AUDIT_AND_ROADMAP.md](./docs/AUDIT_AND_ROADMAP.md)。
