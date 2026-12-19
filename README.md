# Tier7

**A self-configuring local relay + status dashboard for Hearthstone Deck Tracker — unzip, double-click once, done.**

## Tier7 中转站 · Windows 便携版

> 仅 Windows 10/11，PowerShell 5.1+

一个绿色便携文件夹：本机起一个只监听 `127.0.0.1` 的中转内核，HDT 照常连它，内核负责取数、缓存、换出口，并给你一块状态看板。证书、口令、Clash 控制口密钥**全部在本机现场生成/探测**，不预置、不联网下发、不写进仓库。

---

## 30 秒上手

1. **解压**整个文件夹到硬盘（别在压缩包里直接双击），路径随便，含空格也行。
2. **双击 `⓪ 一键初始化.cmd`** —— 全自动跑完：查环境 → 补 Node 运行时 → 生成并信任证书 → 探测 Clash 控制口 → 定位并修复 HDT 配置 → 写本机状态 → 自检。首次需要联网（下载 Node 运行时）。
3. **日常就两步**：

```
开 Clash（托盘挂着即可，系统代理开关不用动）
双击 ① 打开看板.bat   →  浏览器自动打开 http://127.0.0.1:28318/
看板顶部显示「生效中」就对了
```

打完了想收工：双击 `② 关闭Tier7.bat`（只关本工具，Clash 不受影响）。

---

## 它自动做了什么

| 步骤 | 内容 | 是否需联网 | 失败时怎么办 |
|---|---|---|---|
| 1 环境检查 | Windows 10/11 + Windows PowerShell 5.1，检查脚本目录完整性 | 否 | 按提示升级 PowerShell；确认 `kernel\lib\` 没被删 |
| 2 补齐 Node 运行时 | 无 `kernel\node.exe` 时自动下载 Node 22.14.0 并解压出 node.exe | **是**（首次） | 换网络重跑 `⓪`；或自己下载 `node.exe` 放进 `kernel\` 再跑 `⓪` |
| 3 生成并信任证书 | 现场生成本机自签证书（`CN=hsreplay.net` + `www` / `api` 两个 SAN，10 年），装进**当前用户**根证书区 | 否 | 不需要管理员；失败见 FAQ「证书要手动装吗」 |
| 4 探测 Clash 控制口 | 读 `clash-verge.yaml` 拿 `mixed-port` / `external-controller` / `secret`，再实探 9097/9090/9091/9093/6170/9092，自动挑节点最多的 Selector 组 | 否（只连本机） | 未检测到也能跑（走直连出口）；见 FAQ「Clash 未检测到」 |
| 5 定位并修复 HDT 配置 | 进程路径 → 注册表卸载项 → `%LOCALAPPDATA%\HearthstoneDeckTracker`(`app-*`) → Program Files (x86) → 桌面 HDT → 便携版同级，找到 `HearthstoneDeckTracker.exe.config` 注入 `system.net/defaultProxy`；改前备份 `.hdtbak` + `kernel\backup\` | 否 | 找不到就跳过，装好 HDT 后跑 `③` |
| 6 写本机状态 | 把端口、证书指纹/口令、Clash 密钥写进 `kernel\local.json`（唯一状态源） | 否 | 重跑 `⓪` |
| 7 自检 | 端口监听、证书可读可信任、内核 `/status` 可达 | 否 | 跑 `④ 生成诊断报告.cmd` |

## 日常四个入口

| 文件 | 作用 | 什么时候用 |
|---|---|---|
| `⓪ 一键初始化.cmd` | 一键做完全部准备（可重复跑，幂等） | 第一次；换电脑；哪都修不好时 |
| `① 打开看板.bat` | 起内核 + 打开看板 `http://127.0.0.1:28318/` | 每次开工 |
| `② 关闭Tier7.bat` | 只关本工具的 node 与守护进程，不动 Clash | 收工 |
| `③ 修复HDT配置.bat` | 重新定位 HDT 并补回代理配置（自动备份） | HDT 更新之后 |
| `④ 生成诊断报告.cmd` | 生成 `诊断报告-yyyyMMdd-HHmmss.txt` | 出问题时先跑这个 |

---

## 目录说明

| 路径 | 说明 | 要不要留 | 提不提交 |
|---|---|---|---|
| `kernel\proxy.js` | 内核本体 | 必须 | ✅ |
| `kernel\dashboard.html` | 看板页面 | 必须 | ✅ |
| `kernel\heroes.json` | 英雄表 | 必须 | ✅ |
| `kernel\config.json` | 公共默认值（端口、出口、节点版本） | 必须 | ✅ |
| `kernel\lib\*.ps1`、`kernel\*.ps1` | 公共库与各入口脚本 | 必须 | ✅ |
| `kernel\node.exe` | 运行时，105 MB，首次运行自动下载 | 必须（自动补） | ❌ |
| `kernel\cert.pfx` | 本机生成的证书 + 私钥 | 必须 | ❌ |
| `kernel\local.json` | 本机状态（端口/证书口令/Clash 密钥） | 必须 | ❌ |
| `kernel\clash.json` | Clash 控制口缓存（内核热重连用） | 自动 | ❌ |
| `kernel\log.txt`、`kernel2.log` | 运行日志 | 可删 | ❌ |
| `kernel\cache2.json`、`state2.json`、`herostats.json`、`lock.txt` | 缓存 / 令牌冷却 / 离线兜底 / 进程锁 | 可删，会自动重建 | ❌ |
| `kernel\backup\` | HDT 原配置备份等 | 建议留 | ❌ |
| `*.hdtbak` | 就地备份的 HDT 原配置 | 建议留 | ❌ |

一句话：**`kernel\` 里的 `.ps1`/`.js`/`.html`/`.json`(config) 要留；`node.exe`、`cert.pfx`、`local.json`、日志与缓存都由本机自己长出来。**

---

## 常见问题

### 为什么仓库里没有 `node.exe`？

它 105 MB，超过 GitHub 单文件 100 MB 限制，所以不入库。首次双击 `⓪` 会从 npmmirror 下载 `node-v22.14.0-win-x64.zip` 并解压出 `node.exe`（npmmirror 不通时自动改走 nodejs.org）。你也可以自己下 `node.exe` 直接丢进 `kernel\`，`⓪` 会认。

### 证书要手动装吗？

不用。`⓪` 现场生成自签证书（使用者名称 `hsreplay.net`，颁发者也是 `hsreplay.net`，即自签名）并装进 **当前用户** 的「受信任的根证书颁发机构」（不需要管理员、不改系统代理）。想确认：`certmgr.msc` → 受信任的根证书颁发机构 → 证书 → 看到颁发者为 `hsreplay.net` 的那一条即成功（`⓪` 也会打印指纹）。没装上的话重跑 `⓪` 会重试；仍失败可在 `local.json` 里找到口令后手动把 `kernel\cert.pfx` 导入「受信任的根证书颁发机构」。证书 10 年有效。

### 杀软 / 浏览器报毒怎么办？

三个常见原因：`node.exe` 无签名；本机自签证书被当成可疑；内核会拉起子进程并监听本地端口。把整个文件夹加入杀软白名单/排除项即可（不必关杀软）。浏览器第一次访问 `http://127.0.0.1:28318/` 若提示不安全，是自签证书的正常现象，继续访问本机地址即可。

### 端口被占用怎么办？

默认内核 `28317`、看板 `28318`（看板口 = 内核口 + 1，看板页面里写死了这个号，所以**不要改**）。`⓪` 发现 28317 被别的程序占着会直接报错并退出（多半是旧版 Tier7 还在跑），先双击 `②` 或关掉占用者再重跑。查占用：

```powershell
netstat -ano | findstr 2831
```

确认 `local.json` 里的 `proxyPort` / `adminPort`，再访问对应的看板地址。

### Clash 未检测到 / 换了密钥？

`⓪` 会读 `%APPDATA%\io.github.clash-verge-rev.clash-verge-rev\clash-verge.yaml` 的 `mixed-port` / `external-controller` / `secret`，然后实探 9097/9090/9091/9093/6170/9092（先试 yaml 里的密钥，再试空密钥），自动挑节点最多的 Selector 组。检测不到也能正常跑（只是不自动换节点）。Clash 换密钥后内核会自己重读重连；等不及就 `②` 再 `①`，或重跑 `⓪`。

### HDT 更新后失效？

HDT 更新会用新文件覆盖 `HearthstoneDeckTracker.exe.config`，注入的那段就没了 → 看板停「待命/未生效」。双击 `③ 修复HDT配置.bat`，然后重启 HDT。**每次 HDT 大版本更新后跑一次**，这个修复不会自动发生。

### 怎么彻底卸载？

1. 双击 `② 关闭Tier7.bat`。
2. 删掉整个文件夹（没有服务、没有计划任务、没有注册表启动项，不用清其它地方）。
3. （可选）HDT 还原：把 `kernel\backup\hdt-<时间戳>.config`（或同目录的 `HearthstoneDeckTracker.exe.config.hdtbak`）复制回 HDT 目录并改名为 `HearthstoneDeckTracker.exe.config`。
4. （可选）删证书：`certmgr.msc` → **受信任的根证书颁发机构** → 证书 → 找颁发者/使用者都是 **`hsreplay.net`** 的那条（就是你手动删也一样）→ 删除。

---

## 隐私与安全

- 证书完全本机自签，**私钥不出本机**：`cert.pfx` 只在你的硬盘上，仓库里永远没有它。
- 证书口令 32 位随机 hex，只存在 `local.json`；日志与诊断报告里一律 `***` 掩码，`④` 生成的报告不含证书口令与 Clash 密钥明文。
- 诊断报告会包含本地路径（用户名、HDT/Clash 安装位置）与日志尾部；发给别人前自己扫一眼。
- 唯一的系统改动是把证书写进**当前用户**根证书区；其余全部在本文件夹内。内核、看板只监听 `127.0.0.1`，局域网访问不到。
- 不装服务、不写开机启动项、不改系统代理。

## 改动这个仓库时注意（给二次开发者）

| 约束 | 原因 |
|---|---|
| `.ps1` / `.txt` / `.md` 必须存成 **UTF-8 with BOM**，换行 **CRLF** | Windows PowerShell 5.1 没有 BOM 会按 ANSI 读，中文注释里的引号会把语法读崩 |
| 入口 `.bat` / `.cmd` 保持**纯 ASCII** + CRLF，别加 BOM | cmd 会把 BOM 当成命令的一部分（`'﻿@echo' 不是内部或外部命令`） |
| 端口固定 `28317`（内核）/ `28318`（看板） | `dashboard.html` 里把 `28318` 写死在 JS 中，`proxy.js` 用 `PORT+1` 算管理口 |
| `kernel\proxy.js` 不要改 | 它按 `node proxy.js <port> <pfx> <口令>` 启动，环境变量见文件头部注释 |
| 不要提交 `cert.pfx` / `local.json` / `clash.json` / `node.exe` / 日志 | 已经在 `.gitignore` 里，含私钥、口令与本机密钥 |

## 许可证

GPL-3.0，见 [LICENSE](LICENSE)。

## 免责声明

本项目仅供个人学习与本地调试使用，使用产生的一切后果由使用者自行承担。
