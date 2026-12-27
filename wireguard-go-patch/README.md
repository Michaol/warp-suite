# wireguard-go (`Reserved`) 透明构建补丁

基于官方 **`WireGuard/wireguard-go` 标签 `0.0.20250522`** 的最小可审计补丁 [reserved.patch](./reserved.patch)，替代上游黑盒预编译二进制。

## 补丁原理

补丁通过新增 `reserved_warp.go` 包装 `conn.Bind`（在 `main.go` 仅改动 1 行调用）：

1. 启动时优先读取环境变量 `WG_RESERVED`；未设置则扫描 `/etc/wireguard/<iface>.conf` 中的 `#Reserved = [a, b, c]`（严格校验 `0–255`，完整保留零字节如 `[0, 54, 0]`）。
2. 在 `reservedBind.Send()` 中对 WireGuard 报文类型 `1–4`（`len >= 4`）将 3 字节 `reserved` 写入头部偏移 `[1:4]`。
3. 未配置 `Reserved` 时零额外开销，直接透传原 `conn.Bind`。

## 本地复现与构建

```bash
git clone --depth 1 --branch 0.0.20250522 https://github.com/WireGuard/wireguard-go.git wg-go
cd wg-go
git apply /path/to/warp-suite/wireguard-go-patch/reserved.patch
go test ./...
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags="-s -w" -o wireguard-go-reserved_linux_amd64 .
```

## 自动化构建矩阵

[.github/workflows/sync-binaries.yml](../.github/workflows/sync-binaries.yml) 自动应用本补丁并编译以下 4 个目标，生成统一 `SHA256SUMS` 后发布至 GitHub Releases 与（可选）Cloudflare R2：

- `linux/amd64`
- `linux/arm64`
- `linux/386`
- `linux/s390x`
