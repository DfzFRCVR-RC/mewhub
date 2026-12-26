# MewHub Work Mode / 远端工作模式部署与使用指南

> [中文指南](#中文指南) · [English Guide](#english-guide)

---

## 中文指南

**MewHub 远端工作模式（Work Mode）** 允许你在手机（Android / iOS）上随时指挥部署在自己服务器（VPS、家用 NAS、Linux 主机、macOS 或 Docker 容器）上的 AI 编程代理（内置 **OpenAI Codex CLI**），实现代码检索、多文件重构、终端执行、四级安全审批、Diff 审阅、Shadow Git 一键回滚、端口反代预览以及零密钥泄漏的四路协议桥接。

- **你的代码与算力留在你自己的服务器**；
- **你的 API Key 通过端到端加密（X25519 + HKDF-SHA256 + AES-256-GCM + Ed25519）同步到远端零泄漏金库**，沙箱内的 Agent 与工具子进程只能持有短期会话伪令牌（`mht_v1.*`），永远接触不到真实上游 Key；
- **安装与实时热更新使用同一份 GitHub Release 统一拓展包（`MewHub-WorkPack`）**，支持 A/B 原子切换与两阶段试用期自动回滚。

---

### 1. 系统要求

| 维度 | 最低要求 | 推荐配置 |
|---|---|---|
| **操作系统与架构** | Linux `x86_64` / `arm64`，macOS `arm64` / `x86_64`（其他架构自动源码编译） | Ubuntu 22.04 / 24.04 LTS、Debian 12、macOS 14+ |
| **内存** | 1 GB RAM（低于 2 GB 自动进入低内存模式） | 2 GB+ RAM |
| **磁盘** | 2 GB 可用空间 | 10 GB+ 可用空间 |
| **网络** | 开放一个 TCP 端口（默认 `8443`）或配合 Tailscale / Cloudflare Tunnel | 公网 IP / 域名 / Tailscale |

> **自动依赖补全**：一键安装脚本会自动检测 `apt-get` / `dnf` / `yum` / `apk` / `pacman` / `brew`，补齐 `curl`、`tar`、`gzip`、`ca-certificates`、`git`、`tmux`、`bubblewrap`，并在 Ubuntu 24.04+ 自动配置 `bwrap` 的 AppArmor 策略。

---

### 2. 一键部署服务端（5 分钟上手）

在你的服务器终端（SSH）中执行以下命令：

#### 2.1 标准安装（海外服务器 / 直连 GitHub）

```bash
curl -fsSL https://github.com/mizaawa/mewhub/releases/latest/download/install-work.sh | bash -s -- --port 8443
```

#### 2.2 国内网络镜像加速安装

```bash
curl -fsSL https://ghproxy.net/https://github.com/mizaawa/mewhub/releases/latest/download/install-work.sh \
  | bash -s -- --port 8443 --mirror https://ghproxy.net/
```

#### 2.3 常用可选参数

| 参数 | 说明 |
|---|---|
| `--port <端口>` | 指定 HTTPS/WSS 监听端口（默认 `8443`） |
| `--domain <域名>` | 绑定域名以启用域名 TLS 证书（不填则自动生成包含公网 IPv4/IPv6 SAN 的自签证书并输出 SPKI 指纹） |
| `--mirror <前缀>` | GitHub 下载镜像前缀（如 `https://ghproxy.net/`） |
| `--with-docker` | 自动安装并启用 Docker 容器级强隔离（`Tier-S`） |
| `--with-dev-tools` | 一并安装常用开发工具链（`python3`、`nodejs`/`npm`、`ripgrep`、`gcc`） |
| `--bundle <tar.gz>` | 离线安装已提前下载的 `MewHub-WorkPack-*.tar.gz` |
| `--home <路径>` | 自定义 `$MEWHUB_HOME`（Linux root 默认 `/opt/mewhub`，非 root / macOS 默认 `~/.local/share/mewhub`） |
| `--non-interactive` | 非交互静默模式，适合自动化脚本与 CI |

安装完成后，`mewhubctl` 会自动启动 `mewhub-watchdog` 与 `mewhubd` 系统服务，并在终端打印**连接卡片与配对二维码**（含服务器地址、一次性/高熵验证密钥 `mew_live_*` 以及 TLS 证书 SPKI 短指纹 `XXXX-XXXX-XXXX-XXXX`）。

---

### 3. 在 MewHub App 中连接与同步配置

1. 打开 MewHub App，点击顶栏右侧的 **`>_`（工作模式）** 图标，或前往 **「设置 → 远端工作模式」**；
2. 点击 **「添加服务器节点」**：
   - **扫码配对（推荐）**：直接扫描服务器终端输出的二维码，自动填充地址、验证密钥与 SPKI 指纹；
   - **手动填写**：输入服务器地址（如 `https://your-ip:8443` 或 `https://work.example.com:8443`）与验证密钥 `mew_live_*`，首次连接自签证书节点时核对屏幕显示的 **SPKI 指纹短码**（TOFU 固定）；
3. **选择性 E2EE 同步配置**：
   - 在节点详情页勾选需要授权给该节点的本地 **供应商（Provider）**、**MCP 服务器**、**搜索服务** 与 **快捷指令/技能**；
   - 手机本地敏感 Header（`Authorization`、`x-api-key`、`Token` 等）会自动归入加密 Secret Plane，本机回环代理（`127.0.0.1` / `localhost`）不会被错误上传；
   - 同步后的模型无论属于 **OpenAI Responses**、**OpenAI Chat Completions**、**Anthropic Messages** 还是 **Google Gemini / Vertex**，均由服务端内置的四路协议桥接代理透明翻译为 Codex CLI 所需的 Responses 协议。

---

### 4. 安全架构与四级审批机制

#### 4.1 零泄漏金库（Zero-Leak Vault）与预算熔断

- **两种金库模式**：
  - `machine_sealed`（默认）：本机生成 `0600` 权限随机 32 字节 VMK，使用 AES-256-GCM 加密持久化 `secrets.vault.enc`；
  - `ram_only`：所有 API Key 仅存内存、零磁盘落盘，进程重启后由手机重新推送。
- **短期会话伪令牌**：每次工作会话仅签发短期 `mht_v1.<sid>.<hex>` 伪令牌；真实 API Key 仅在沙箱外的回环桥接层注入上游请求；
- **滑动尾缓冲脱敏（Secret Scrubber）**：所有上游流式 SSE 与报错响应在返回给沙箱前均经过跨包滑动尾缓冲脱敏（覆盖原文、Base64、URL 编码、JSON `\/` 转义），防止错误日志泄漏真实密钥；
- **预算熔断**：可为每个节点设置单轮 Token 上限、单轮 USD 上限与每日 USD 上限，超额返回 HTTP `402 (mewhub_budget_exceeded)`，可在手机端一键追加单轮额度后继续。

#### 4.2 L0–L3 四级风险审批

| 级别 | 触发场景示例 | 审批策略 |
|---|---|---|
| **L0** | 工作区内只读探查（`ls`、`rg`、`cat`、`git status`、`git diff`） | 自动静默执行并聚合进「探查卡」 |
| **L1** | 沙箱内代码编辑、单测运行 | `ask` 模式下点击浮卡确认；`sandbox_auto` 模式自动放行 |
| **L2** | 安装依赖、外网请求（`npm`/`pip`/`go get`/`curl`/`git push`） | **强制人工确认**，支持「本会话放行」 |
| **L3** | 越界删除、提权、强推、访问敏感路径（`rm -rf`、`sudo`、`~/.ssh`、`git push --force`） | **红色警示抽屉 + 滑动确认**，严禁自动放行 |

#### 4.3 节点隔离等级（Security Tier）

- **`Tier-S`（强隔离）**：Docker 独立容器或双 OS UID + 沙箱活体探针通过；
- **`Tier-B`（内核挂载隔离）**：单用户 `bwrap` MountNS 探针通过；
- **`Tier-C`（降级提示）**：宿主机不支持 userns / 容器隔离（如部分 OpenVZ VPS），App 明确警示并强制禁用 `sandbox_auto` 与磁盘落盘金库。

---

### 5. 统一拓展包实时更新与自动回滚

MewHub 服务端（`mewhubd`、`mewhubctl`、`mewhub-watchdog`）与固定版本 `codex` CLI 打包为统一的 **`MewHub-WorkPack`** 发布在 GitHub Releases：

- **一键在线热更新**：当 App 检测到新版本拓展包时，在节点页点击「升级」，服务端按 `下载 → SHA-256 / Ed25519 验签 → 解压 → 排空活跃会话 → 原子切换 current/previous 软链` 完成无损升级；
- **手机离线中转升级**：若服务器无法直连 GitHub，可由手机下载拓展包后通过分片上传接口直接中转推送至服务器并自动验签安装；
- **两阶段试用期（`TENTATIVE`）自动回滚**：新版本启动后先进入试用期；若 `mewhub-watchdog` 检测到试用期内连续崩溃 2 次，会自动将 `current` 切回 `previous` 槽位并将故障版本写入 `bad-versions.json` 黑名单，确保无人值守服务器永不失联；
- **随时手动回滚**：在 App 点击「回滚上一版本」，或在服务器执行 `mewhubctl rollback`。

---

### 6. 常用运维命令（`mewhubctl`）

```bash
mewhubctl status                 # 查看服务状态、当前 WorkPack 与 Codex 版本、隔离等级
mewhubctl doctor                 # 一键自检 git / bwrap / AppArmor / 磁盘 / 内存与端口
mewhubctl pair                   # 重新打印连接卡片与配对二维码
mewhubctl key show               # 查看验证密钥摘要
mewhubctl key rotate             # 轮换服务器验证密钥
mewhubctl devices list           # 列出已绑定设备
mewhubctl devices revoke <id>    # 吊销丢失手机的访问权限
mewhubctl upgrade                # 检查并应用最新 WorkPack 更新
mewhubctl rollback               # 立即回滚到上一可用 WorkPack 版本
```

---

### 7. 常见问题排查

- **Ubuntu 24.04 提示 `bwrap: setting up uid map: Permission denied`**：执行 `mewhubctl doctor` 检查 `/etc/apparmor.d/mewhub-bwrap` 是否已加载，或重新以 `sudo` 运行一次安装脚本自动配置 AppArmor 规则；
- **手机连接超时**：确认云服务商安全组 / 防火墙（`ufw` / `firewalld`）已放行对应端口（默认 `8443/tcp`）；若服务器无公网 IP，建议搭配 Tailscale 或 Cloudflare Tunnel 使用；
- **国内服务器拉取 GitHub 慢**：安装时加 `--mirror https://ghproxy.net/`，或在 App 的节点更新页使用「手机中转推送拓展包」。

---

## English Guide

**MewHub Remote Work Mode** lets you drive an AI coding agent (**OpenAI Codex CLI** bundled inside `MewHub-WorkPack`) running on your own Linux/macOS server, VPS, NAS, or Docker host right from MewHub on Android and iOS—complete with structured tool timelines, L0–L3 risk approvals, diff inspection, Shadow Git checkpoints, loopback web previews, and a zero-leak multi-protocol vault proxy.

### 1. One-Click Server Installation

Run on your server via SSH:

```bash
curl -fsSL https://github.com/mizaawa/mewhub/releases/latest/download/install-work.sh | bash -s -- --port 8443
```

Optional flags:

- `--port <PORT>`: HTTPS/WSS port (default `8443`)
- `--domain <DOMAIN>`: Bind a domain for TLS (omit to auto-generate a self-signed ECDSA P-256 certificate with public IPv4/IPv6 SANs and SPKI pin)
- `--mirror <PREFIX>`: Optional GitHub download mirror prefix
- `--with-docker`: Install/enable Docker container isolation (`Tier-S`)
- `--with-dev-tools`: Install common developer tools (`python3`, `node`, `ripgrep`, C/C++ build tools)
- `--bundle <FILE>`: Offline install from a pre-downloaded `MewHub-WorkPack-*.tar.gz`
- `--non-interactive`: Non-interactive mode for automation

The installer automatically installs missing OS prerequisites (`curl`, `tar`, `gzip`, `ca-certificates`, `git`, `tmux`, `bubblewrap`, plus the Ubuntu 24.04 AppArmor `bwrap` profile), verifies the WorkPack SHA-256 checksum (and Ed25519 `.sig` when a pinned public key is provided), sets up `systemd`/`launchd`, and prints a pairing QR code + connection card.

### 2. Pairing & Zero-Leak Configuration Sync

1. Open MewHub on Android or iOS and tap **`>_` (Work Mode)** in the top bar (or go to **Settings → Remote Work Mode**).
2. Scan the pairing QR code printed by your server (or manually enter the server URL, access secret `mew_live_*`, and verify the SPKI certificate fingerprint on first connect).
3. Select which local **Providers**, **MCP servers**, **Search engines**, and **Skills** to sync to this node.
   - All secrets are end-to-end encrypted (`X25519` + `HKDF-SHA256` + `AES-256-GCM` + `Ed25519`).
   - Sandboxed Codex sessions receive only short-lived capability tokens (`mht_v1.*`). Real upstream keys stay inside the loopback vault proxy and are never exposed to tool subprocesses; all upstream responses and errors are scrubbed via a sliding tail-buffer secret scrubber.
   - **Four-protocol bridge**: Use OpenAI Responses, OpenAI Chat Completions, Anthropic Messages (with prompt caching & cross-family safe thinking signatures), or Google Gemini / Vertex (with schema sanitization & `thoughtSignature` passthrough) seamlessly with Codex CLI, plus a built-in `/v1/responses/compact` fallback and budget circuit breaker (`402 mewhub_budget_exceeded`).

### 3. Live WorkPack Updates & Auto-Rollback

- Both initial installation and over-the-air updates consume the exact same **`MewHub-WorkPack`** release bundle (`mewhubd`, `mewhubctl`, `mewhub-watchdog`, and SHA-256-pinned `codex` CLI).
- Firewalled servers can be updated via **mobile-relayed chunked upload** directly from the MewHub app.
- Upgrades use atomic `current`/`previous` symlink swaps and enter a two-stage **`TENTATIVE`** trial state: if the new build crashes twice before confirmation, `mewhub-watchdog` automatically rolls back to `previous` and blacklists the faulty version in `bad-versions.json`.

### 4. Useful `mewhubctl` Commands

```bash
mewhubctl status                 # Service health, WorkPack/Codex version, security tier
mewhubctl doctor                 # Check git, bubblewrap, AppArmor, disk, memory
mewhubctl pair                   # Reprint pairing QR code & connection card
mewhubctl key rotate             # Rotate the node access secret
mewhubctl devices list           # List paired mobile devices
mewhubctl devices revoke <id>    # Revoke a lost device
mewhubctl upgrade                # Check & apply the latest WorkPack
mewhubctl rollback               # Roll back to the previous WorkPack slot
```
