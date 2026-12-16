# QuotaMonitor

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Platform: macOS 13+](https://img.shields.io/badge/platform-macOS%2013%2B-lightgrey.svg)](#系统要求)
[![Swift: 5.9+](https://img.shields.io/badge/Swift-5.9%2B-orange.svg)](https://swift.org)
[![Tests: 238/238](https://img.shields.io/badge/tests-238%2F238%20passing-brightgreen.svg)](#单元测试)

macOS 状态栏原生应用，实时监控 Kimi Code / MiniMax / 智谱 GLM / **Google Gemini** / **火山方舟 Volcengine** / **Google Antigravity CLI** 六大平台的配额百分比、剩余量与重置倒计时。

Kimi / MiniMax / GLM 走 API Key；火山方舟走 AK/SK 签名；Gemini 走网页登录会话（订阅配额）；Antigravity CLI 读本机 AGY 运行时落盘的配额快照（无需任何凭证、不发网络请求）。

---

## 截图

> 应用启动后驻留在状态栏，点击图标展开下拉面板。
> 状态栏显示格式：`K 35 M 60 G 12 Z 31 V 33 | 18 (62/58) (6h43m)`（K=Kimi，M=MiniMax，G=Google Gemini，Z=智谱 GLM，V=火山方舟 Volcengine，后面跟已用百分比；
> 最右的 AGY（Antigravity CLI）用**竖线**与常规项分隔，三个数字分别是：
> - `18` = 5 小时窗口已用%
> - `62/58` = 当前周已用% / 此刻按平均速度**不该超过**的极限%（7 天周期匀速推算，与 Popup 面板那条参考线同源）
> - `(6h43m)` = 超限时追加：若此刻**停止使用**，还要多久周已用% 才会回落到极限%；两者相等时不显示
>
> **周用量超了这条线 → 整个 AGY 项转橙**，一眼看出用超了
> **全绿时自动进入安静模式**：只显示绿色数字（`35 60 12 31`），不带平台字母；
> 任何一个平台进入红色档（打满 100%）时，字母回归，并在该数字后附括号倒计时（`K 100 (1h56m)`）
> 数字颜色按最高已用百分比切换：< 阈值 绿 / 阈值~严重 黄 / 严重~危险 橙 / ≥ 危险 红
> （阈值可在"设置 → 颜色阈值"调节，**支持 slider 拖动 + 数字框直接输入**）

**状态栏**：实时显示六平台已用百分比；全绿时只留数字（安静模式），非全绿时带平台字母，红色档附重置倒计时；AGY 一项以竖线分隔，显示 `18 (62/58) (6h43m)` 形式（5 小时 + 周用量/极限 + 超限追回时长），超限转橙。

![状态栏](docs/screenshots/menubar.png)

**Popup 面板**：点击状态栏图标展开，查看各平台 5h 窗口配额、重置倒计时与刷新状态。
有 7 天配额的平台（AGY / Gemini / GLM / 火山）还会显示周窗口的**剩余时长**（`余 1 天 18 小时`）
与**绝对重置时刻**（`12月13日 00:24 重置`）。
底部「报表」按钮（或状态栏右键 →「用量报表…」）打开**用量报表窗口**。

![Popup](docs/screenshots/popup.png)

**用量报表**（新增）：两张图 —— 单平台用量柱状图（可切平台 / 切小时·日·周·月·年）+
各平台占比堆叠面积图。数据来自本机持续采样的用量历史库（`~/Library/Application Support/QuotaMonitor/usage_history.sqlite`）。

> 各平台 API 只提供**当前配额水位**、没有历史接口，所以历史从本功能上线后开始积累，
> 无法回填；Y 轴统一用**配额百分点**（各平台的绝对量单位不一：token / 次数 / 只有百分比）。

**设置面板**：配置 API Key、调节颜色阈值、设置 Bark 推送与刷新频率。

![设置](docs/screenshots/settings.png)

---

## 功能特性

| 模块 | 实现 |
|------|------|
| 状态栏极简面板 | 单数字 + 颜色状态（绿/黄/橙/红） |
| 六平台并行查询 | actor + withTaskGroup（API Key 三家 + 火山 AK/SK 签名）+ 网页会话一家 + 本地快照一家 |
| 智能节流轮询 | 30s 活跃 / 1m 普通 / 5m 空闲 / 暂停于系统休眠 |
| 阈值可调 | slider + 数字框双向同步，实时改变状态栏颜色 |
| Keychain 安全存储 | `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` |
| 银行级 Key 显示 | LAContext（Touch ID / Apple Watch / 系统密码） |
| 系统通知告警 | UNUserNotificationCenter 3 级 + 5h 窗口去重 |
| Bark 远程推送 | iOS 端轻量 HTTP 推送（可选） |
| 数据平滑 | 防 MiniMax 被动流失导致 UI 闪烁 |
| Gemini 网页登录 | 内嵌浏览器登一次即长期有效，5 分钟独立限频抓取 |
| Antigravity CLI 接入 | 读 AGY statusLine 钩子落盘的本地快照（`~/.cache/agy-usage/`），无凭证、无网络请求；状态栏显示 `18 (62/58) (6h43m)`（5 小时 + 周用量/此刻极限 + 超限追回时长），超限转橙 |
| 设置面板 | API Key 管理 + Gemini 登录 + 阈值调节 + 频率微调 + Bark 配置 |
| 用量报表 | SQLite 用量历史 + Swift Charts 双图（单平台趋势 + 平台占比堆叠），可切时间粒度 |

---

## 系统要求

- macOS 13 (Ventura) 及以上
- Apple Silicon（M1/M2/M3）或 Intel Mac
- 状态栏驻留应用（不显示在 Dock）

---

## 快速开始

### 1. 编译并运行

```bash
# 在项目根目录
swift build -c release

# 打包成 .app（必须，否则 UNUserNotificationCenter 崩溃）
mkdir -p build/QuotaMonitor.app/Contents/MacOS
cp .build/release/QuotaMonitor build/QuotaMonitor.app/Contents/MacOS/QuotaMonitor
cp QuotaMonitor/Resources/Info.plist build/QuotaMonitor.app/Contents/Info.plist
codesign --force --deep --sign - build/QuotaMonitor.app

# 启动
open build/QuotaMonitor.app
```

或者用 Xcode 打开 `Package.swift` → Run。

### 2. 配置 API Key

首次启动后点击状态栏图标 → **设置** → 在"平台配置"区填入 API Key：

| 平台 | Key 获取地址 |
|------|-------------|
| Kimi Code | https://kimi.com → 设置 → API Key |
| MiniMax | https://platform.minimax.io → Coding Plan → Key |
| 智谱 GLM | https://bigmodel.cn → API Keys |
| Google Gemini | 设置面板点「登录」走 Google 账号（无 API Key） |
| 火山方舟 Volcengine | https://console.volcengine.com/iam/keymanage → Access Key ID + Secret Access Key（控制面 OpenAPI 签名，与推理 API Key 是两套凭据） |
| Antigravity CLI | 无需任何配置（读本机 AGY 落盘的快照，见下方「AGY 接入」） |

填完点击"保存"即可。Key 存到 macOS Keychain，重启不会丢。
**显示已保存的 Key 需要身份验证**（Touch ID / Apple Watch / 系统密码）。

### 3. 启用系统通知

首次启动会弹系统通知授权对话框，同意即可在配额达到阈值时收到原生通知。

### 4. 启用 Bark 推送（可选）

iOS 端装 Bark App → 复制 device key → 设置里勾选"启用 Bark"并粘贴。

---

### 5. AGY 接入（可选 · Antigravity CLI）

AGY（`agy` CLI）的配额**没有公开可拉的 API**，只能靠它自带的 statusLine 钩子把数据推到本机：

1. 采集脚本放在 `~/.gemini/antigravity-cli/agy_statusline_bridge.py`
2. 在 `~/.gemini/antigravity-cli/settings.json` 里启用（**不要覆盖原有配置**）：

```json
{
  "statusLine": {
    "type": "command",
    "command": "python3 ~/.gemini/antigravity-cli/agy_statusline_bridge.py",
    "enabled": true,
    "padding": 0,
    "stack_with_default": true
  }
}
```

3. 在 AGY 交互式终端里发一条消息 → 脚本把配额写到 `~/.cache/agy-usage/state.json`
   → 本 App 读到，状态栏最右侧显示「竖线 + 5 小时已用百分比」

> `stack_with_default: true` 会保留 AGY 自带的底部状态栏，并把脚本输出叠在下一行。
> 不想要那行就把脚本的 stdout 清空（只保留落盘）。
>
> **注意**：`agy --print` 这种非交互模式不会触发 statusLine 钩子（没有 TUI 就没有状态栏要刷新），
> 必须在交互式终端里跑一次。

---

## 对外快照出口（供外部程序只读消费）

App 会把内存里已有的配额读数写成一个极简 JSON，供其他本地程序读取：

- **路径**：`~/Library/Application Support/QuotaMonitor/quota_snapshot.json`
- **内容**：

```json
{"updatedAt": 1795483609000, "items": {"M": 57, "G": 17}}
```

| 字段 | 含义 |
|------|------|
| `items.M` | MiniMax 5 小时限额已用百分比（0~100，未知为 `null`） |
| `items.G` | Google Gemini 主限额已用百分比（0~100，未知为 `null`） |
| `updatedAt` | 写盘时刻（epoch 毫秒） |

- **节奏**：固定 **60 秒**写一次（另在每轮抓取结束后补写一次）
- **安全**：载荷只有上面三个字段——不含账号名 / API Key / Token / Cookie，也不触碰 Keychain
- **写盘**：同目录临时文件 + `rename(2)` 原子替换，读取方不会读到半截 JSON

> Gemini 的读数来自 WKWebView 渲染 `gemini.google.com/usage` 后抓 DOM，进程外读不到，
> 只能由 App 自己导出——这也是本文件存在的唯一理由。
>
> 文件里的数值与状态栏显示的**完全一致**（同一份内存快照），
> 取整口径也统一（`.toNearestOrAwayFromZero`）。

---

## 使用技巧

| 场景 | 操作 |
|------|------|
| 手动刷新 | 点击 popup 右上角刷新图标 / 状态栏右键"手动刷新" |
| 改阈值（拖动） | 设置 → 颜色阈值 → 拖动 slider |
| 改阈值（精确） | 设置 → 颜色阈值 → 直接在数字框输入百分比 |
| 暂停某平台 | 设置 → 取消勾选某平台（不再抓取该平台） |
| 退出应用 | 状态栏右键 → 退出 / 或 popup 左下角"退出" |

---

## 技术栈

- **语言**：Swift 5.9+
- **UI**：SwiftUI + AppKit 混合（NSStatusItem + NSPopover + NSHostingView 桥接）
- **网络**：URLSession + async/await
- **并发**：actor + withTaskGroup
- **安全**：Keychain Services + LocalAuthentication
- **通知**：UserNotifications.framework
- **远程推送**：Bark（iOS）

---

## API Key 平台的关键差异

| 平台 | 端点 | 鉴权陷阱 |
|------|------|---------|
| Kimi | `https://api.kimi.com/coding/v1/usages` | `Bearer` Token + **必须携带 User-Agent `KimiCLI/1.30.0`** |
| MiniMax | `https://api.minimax.io/v1/api/openplatform/coding_plan/remains` | 必须是 Coding Plan Key；`current_interval_remaining_percent` 是"剩余"非"已用"；选 `general` 模型 |
| 智谱 GLM | `https://api.z.ai/api/monitor/usage/quota/limit` | **禁止** `Bearer` 前缀（裸 Token）；响应在 `data.limits`（不在顶层）；5h 配额用 `TOKENS_LIMIT + unit=3`（不是 `TIME_LIMIT + unit=5`） |

详见 [`docs/HANDOFF_v1.0.2_github_open_source_2026-06-17.md`](docs/HANDOFF_v1.0.2_github_open_source_2026-06-17.md) 关键陷阱章节。

---

## 项目结构

```
QuotaMonitor/
  QuotaMonitor/
    App/                     # @main + AppDelegate
    Core/
      Models/                # ProviderKind / ProviderQuota / QuotaWindow / ActivityLevel
      Errors/                # QuotaError
      Protocols/             # Provider / KeychainStoreType
    Services/
      Networking/            # HTTPClient / KimiProvider / MiniMaxProvider / GLMProvider / NetworkingService
      WebSession/            # GeminiSessionManager + GeminiUsageParser（网页会话型平台）
      LocalSnapshot/         # AgyUsageReader（Antigravity CLI 本地快照型平台）
      Snapshot/              # QuotaSnapshotExporter（对外只读快照出口）
      Security/              # KeychainStore
      Throttling/            # SmartRefreshScheduler / SystemActivityMonitor
      Diagnostics/           # DiagnosticsExporter（脱敏诊断 JSON）
    State/                   # AppState / QuotaStore / SettingsStore
    UI/
      DesignTokens/          # Spacing / SemanticColors / Typography
      Popup/                 # 4 个 popup 组件
      MenuBar/               # MenuBarController
      Notifications/         # AlertLevel / AlertStateMachine / NotificationManager / BarkClient
      Settings/              # SettingsView + SettingsWindowController
  QuotaMonitorTests/         # 238 个单元测试
  docs/                      # 设计文档 + 各版本交付报告
  .github/                   # Issue / PR 模板
  README.md                  # 本文件
  CHANGELOG.md               # 版本变更历史
  USER_GUIDE.md              # 用户使用指南（图文）
  CONTRIBUTING.md            # 贡献指南
  SECURITY.md                # 安全漏洞报告流程
  LICENSE                    # MIT
  .env.example               # 配置示例
  Package.swift              # Swift Package Manager 配置
```

---

## 单元测试

```bash
swift test
```

**当前：238 个测试用例，全部通过，~0.9s**

| 测试文件 | 用例数 | 验证目标 |
|----------|--------|----------|
| SettingsStoreTests | 20 | Keychain + UserDefaults 持久化 + AGY 启用迁移只补一次 |
| AgyUsageReaderTests | 15 | AGY 快照：剩余↔已用方向 / 过期归零 / 陈旧标记 / 三分支读取 |
| QuotaSnapshotExporterTests | 14 | 对外快照出口：字段结构 / 原子替换 / 无凭据 |
| MenuBarControllerTests | 26 | 显示决策 + 竖线分隔 + AGY 周用量/极限括号 + 超限判定 + 追回时长 |
| UsageHistoryTests | 10 | 消耗量换算（窗口重置感知）+ 时间桶聚合 + SQLite 存取/降采样 |
| QuotaErrorTests | 13 | 错误矩阵 |
| MiniMaxProviderTests | 12 | 反直觉字段 + 多 model 选择 |
| AlertStateMachineTests | 12 | 3 级阈值 + 5h 去重 |
| GeminiUsageParserTests | 11 | Gemini 网页用量解析 |
| KimiProviderTests | 10 | Kimi 鉴权 + 真实响应解析 |
| DiagnosticsExporterTests | 10 | 诊断 JSON 结构 + 脱敏 |
| GLMProviderTests | 9 | 裸 Token 鉴权 + 5h 窗口识别 |
| NetworkingServiceTests | 8 | 并行 + 平滑 + Key 缺失 |
| QuotaWindowTests | 7 | 百分比 / remaining 计算 |
| ProviderKindTests | 7 | 7 平台枚举字段 |
| VolcengineProviderTests | 6 | 控制面 OpenAPI + 时间戳单位 |
| SmartRefreshSchedulerTests | 6 | 4 级间隔 + forceTick |
| KeychainStoreTests | 6 | InMemoryKeychain CRUD |
| ProviderQuotaTests | 5 | 5h 窗口指纹 |
| LoginItemManagerTests | 5 | SMAppService 封装 + 开机自启持久化 |
| GeminiSessionTests | 4 | 会话状态机 + 平台字母顺序 |
| DiagHistoryStoreTests | 4 | 诊断历史环形缓冲 |
| BarkClientTests | 4 | URL 构造 + 编码 + 错误 |
| VolcengineSignerTests | 3 | V4 签名规范化 |
| ReportRenderTests | 1 | 报表离线渲染成 PNG（开发自查用） |
| QuotaResetFormatterTests | 5 | 重置文案格式（分钟/小时/天+小时/绝对时间） |
| PopupRenderTests | 1 | Popup 卡片离线渲染成 PNG（开发自查用） |
| **合计** | **238** | |

---

## 关键文档

- [`CHANGELOG.md`](CHANGELOG.md) — 版本变更历史
- [`USER_GUIDE.md`](USER_GUIDE.md) — 用户使用指南
- [`CONTRIBUTING.md`](CONTRIBUTING.md) — 贡献指南
- [`SECURITY.md`](SECURITY.md) — 安全漏洞报告流程
- [`docs/HANDOFF_v1.0.2_github_open_source_2026-06-17.md`](docs/HANDOFF_v1.0.2_github_open_source_2026-06-17.md) — 完整业务上下文 + 关键技术陷阱
- [`docs/legacy/DECISIONS.md`](docs/legacy/DECISIONS.md) — 1.x QuotaCat → 2.0 QuotaMonitor 决策追溯

---

## 致谢

本项目由 cc 独立设计与实现，未直接引用第三方开源代码。若发现任何遗漏的参考来源，欢迎提交 issue 指正。

若本项目对你有帮助，欢迎 Star / Issue / PR。

---

## 许可证

本项目基于 [MIT 协议](LICENSE) 开源。
