# Changelog

QuotaMonitor 版本变更历史。

---

## [1.10.2] - 2026-12-22

**修复登录流程中主线程崩溃（EXC_BAD_ACCESS）。**

### 症状

v1.10.1 发布后，用户完成 Google 登录约 2 秒后 App 崩溃（主线程 `EXC_BAD_ACCESS @ objc_retain`）。
崩溃报告：`~/Library/Logs/DiagnosticReports/QuotaMonitor-2026-12-22-141318.ips`

### 根因

登录流程会连续触发多次 `didFinish`（`/app` → `accounts.google.com` → 落回 `gemini.google.com` → SPA 内部再跳一次）。
旧实现**每次都排一个独立 Task**，且都是「先 await 再判」：

```
Task A  判定成功 → persistCookies → refresh → window.close()   ← WebKit 释放页面内部对象
Task B  还挂在 await evaluateJavaScript 上 → 唤醒时访问已释放内存 → EXC_BAD_ACCESS
```

### 改动

- **登录窗判定任务串行化**：新 `didFinish` **取消**上一个判定任务，同一时刻只有一个 Task 在操作该 WebView
- **每个 await 之后复查存活**：任务未被取消 / 登录窗仍可见 / 这个 WebView 仍是当前登录窗的
- **关窗前再查一次**：`window.close()` 前确认窗口还在、任务没被取消
- `windowWillClose` 与 `openLoginWindow` 都会取消挂起的判定任务
- 页面判定升级为**双信号**（`LoginPageState`）：
  - 有 `[data-testid="current-usage"]` 用量块 → **一定登录态**
  - 有独立的「登录」入口 → **登出墙**
  - 两个都没有 → **不下结论**，继续等页面渲染（最多 6 轮）
  - 以前只看「登录入口消失」一项，页面还没渲染完时会误判

### 验证

- 连续触发登录窗 6 次（制造多 didFinish 并发）→ 只产生一个判定任务，**无崩溃**
- 全量 263/263 单元测试通过（新增 `LoginPageState` 判定 4 例）

---

## [1.10.1] - 2026-12-22

**修复 Gemini 网页版长期显示叹号「响应解析失败 / Usage 页面渲染超时」**。

### 根因（两条，互相叠加）

1. **App 一重启就掉 Google 登录**（真根因）
   - macOS **非沙盒** app 的 WKWebView **不落盘 cookie**
     （`~/Library/WebKit/app.quotamonitor/WebsiteData/Default/Cookies` 恒 0 字节）
   - 实测：Gemini 12-10 ~ 12-15 正常取数（期间 App 未重启）→ 12-16 App 重启后
     Gemini **再没成功过**，而其余 5 个平台全部正常 → 排除「Google 改版」
   - WebKit 的 cookie jar 里**过期 cookie 仍在**（WebKit 不主动清理），
     所以「有没有认证 cookie」不能当作「是否已登录」的判据
2. **会话失效被误报成「解析失败」**（误导性报错）
   - 旧判据：`isAppLanding(url) && !hasGoogleAuthCookies()`
   - 过期 cookie 仍在 jar 里 → `hasGoogleAuthCookies()` 照样 true → 登录墙判断被跳过
     → 白等满 45s 超时 → 报「响应解析失败 / Usage 页面渲染超时」
   - 实测 2026-12-22：连续 177 次失败，全是同一句误导性报错

### 连带挖出的第二个 bug（登录窗 1.1 秒自关）

第一次修复部署后，「重新登录」窗口**开了 1.1 秒就自己关掉**，用户根本没机会登录。
根因同样是 cookie 判据，但比想象的更糟：

> **Google 连未登录访客都会发 SID / SSID / HSID / APISID（匿名会话）**，
> 实测这些 cookie 的有效期到 **2028-01-02**（不是过期 cookie，是**匿名** cookie）。
> → 「有没有认证 cookie」在登出状态下**恒为 true**，
> → 登录窗的 `didFinish` 判定「登录成功」→ 1.5 秒后自动关窗。

DOM 探针实测（登出态 `gemini.google.com/app`）：

```
A | testid=- | aria=- | cls=x1ghz6dp x1717udv ... | text=登录
A | testid=- | aria=登录 | cls=gb_bb gb_je gb_gb gb_3d | text=登录
```

侧边栏/页脚有**多个 innerText 恰好等于「登录」的 `<a>`**，登录成功后它们消失。

### 改动

- **会话 cookie 落盘 / 恢复**（新增 `Services/WebSession/GeminiCookieVault.swift`）
  - 登录成功 / 每次抓取成功后把 google.com 域 cookie 导出到
    `~/Library/Application Support/QuotaMonitor/gemini_cookies.json`（0600，目录 0700）
  - 下次启动首次抓取前灌回 `WKHTTPCookieStore` → **重启不再掉登录**
  - 过期 cookie 不导出、不恢复；「退出登录」时一并清空
- **登录墙判据修正**（`GeminiSessionManager`）
  - usage 页被软跳到 `/app` 即判会话失效（不再要求「无认证 cookie」）
  - 判定顺序：**先查用量元素、后判登录墙** —— 已登录时不会被误判成过期
  - 超时收尾需要「URL 在 /app **且** 页面有『登录』入口」双证据，
    避免页面改版 / 跳转异常被当成会话过期（用户白重登一次）
- **报错分流**：会话失效 → `sessionExpired`（Popup 显示「登录过期」），
  不再混进「解析失败」
- **一键重新登录**：Popup 的 Gemini 卡片在「未登录 / 登录过期」时直接给
  「重新登录 Google」按钮，不用去设置面板翻
- **渲染超时诊断日志**：超时后记录 URL / 标题 / 全部 `data-testid` / 正文前 400 字
  （邮箱脱敏），下次复发一眼看清是改版、登录墙、还是压根没加载出来
- **登录判定全面改为「页面证据」**（BUG-2026-12-22-02）
  - 登录窗 `didFinish`：页面上**没有**独立的「登录」入口才判登录成功；
    有则保持窗口打开等用户操作（原来会 1.1 秒自关）
  - 抓取轮询 / 超时收尾：登录墙判定加同一层页面证据，
    避免「已登录但被 Google 甩到 /app」被误判成会话过期
  - 判定拆成纯函数 `looksLikeLoginWall(labels:)`（采集归 JS、判定归 Swift）→ 可单测
  - 只认「文本 / aria-label **恰好**等于登录」的独立元素；
    宽松的「整页包含登录」会误判（登录后账号下拉里可能有「登录其他账号」）
- **状态栏区分「会话问题」与「机器故障」**（用户需求）
  - 机器故障（断连 / 超时 / 限流 / 5xx / 解析失败）→ 红色 `!`（不变）
  - 会话问题（未登录 / 登录过期）→ **橙色 `↻`**（新增）
  - 理由：会话问题**等着不会好**，必须人去重新登录；机器故障自己会恢复。
    混成一个符号的话，用户只能逐个点开 Popup 才知道原因
  - 符号选型：用户选定圆弧箭头造型；**U+27F3 (⟳) 在状态栏等宽字体里没有字形**
    （实测渲染成小糊块），改用 **U+21BB (↻)** —— 造型几乎一致且字形完好
    （加了字形覆盖单测，防回归）
  - Popup 侧同步：会话类徽标改橙色，与状态栏同一套颜色语义
- **URL scheme 入口**（新增）：`quotamonitor://gemini/login` 打开登录窗、
  `quotamonitor://report` 打开报表窗 —— 终端 / 脚本 / 快捷指令可直接拉起

### 测试

- 新增 `GeminiCookieVaultTests`（7 例：存取往返 / 域过滤 / 过期跳过 / 清空 / 损坏文件 / 权限）
- 新增 `isLoginLanding` 判据用例（2 例）
- 新增 `looksLikeLoginWall` 登录墙判定用例（5 例：登出标签 / 登录后标签 / 长文案不误判 / 英文界面 / 空标签）
- 新增状态栏符号分流用例（6 例：会话问题分流 / 其余错误仍故障档 / 两符号不同 / **字形覆盖实测** / TitlePlan 产出会话 item）
- 全量 259/259 通过

---

## [1.10.0] - 2026-12-10

**新增「用量报表」窗口** —— 各平台的用量趋势与占比可视化。

### 新增

- **报表窗口**（入口：Popup 底部「报表」按钮 / 状态栏右键菜单「用量报表…」⌘U）
  - **图1 单平台使用情况**：柱形图，可切平台（6 个）+ 切时间粒度（小时/日/周/月/年）
  - **图2 平台占比汇总**：堆叠面积图，Y 轴 0~100%，各平台的消耗份额
- **用量历史库**（`Services/History/`，SQLite，系统自带库无第三方依赖）
  - 路径：`~/Library/Application Support/QuotaMonitor/usage_history.sqlite`
  - 每轮刷新采样一次各平台的配额水位；**5 分钟降采样**（同平台只留最新一条）
  - 原始采样保留 180 天；WAL 模式（报表在读时 refresh 也能写）
  - 红线：不含任何凭据、不碰 Keychain、写入失败静默（历史挂了不影响主功能）

### 关键设计

- **「水位 → 消耗量」的换算**（`UsageConsumption`）
  - 各平台 API 只给**当前窗口**的水位（已用百分比），没有历史查询接口 → 历史只能自己采样
  - 5 小时窗口会重置，直接对相邻采样做差会把重置前后的用量整个抹掉
    → **按窗口分段**：段内用水位差累加，段与段之间不直接相减
    （例：10 → 25 →(重置) 5 → 12 ⇒ 消耗 15 + 7 = 22）
- **采样与抓取链路解耦**（照 v1.5.0「对外快照出口」的教训）
  - 历史采样走**独立 60s 周期任务**，从 store 取当前水位写库
  - 任何平台卡住（钥匙串授权弹窗 / WebView 渲染慢）时，其余平台的读数仍会持续进历史库
  - refresh 成功后也会即时写一次（降采样保证不会重复膨胀）
- **口径说明（重要）**
  - 各平台的**绝对量不统一**：Kimi 给 token、MiniMax 给次数、GLM / Gemini / AGY 只有百分比
    → 图表 Y 轴统一用**配额百分点**（跨平台可比、才能堆叠占比）
  - 有绝对值的平台会一并入库（`abs_used` / `abs_total`），暂未上到 Y 轴
- **借鉴 CC Switch 的做法**：它的 `usage_daily_rollups` 按「日期 + 维度键」预聚合、
  原始表与聚合表分层；本项目的聚合层（`UsageAggregator`）是同一思路的内存版
  （差异：cc-switch 代理请求能拿到每次请求的精确 token 数，本 app 只有水位）

- **Popup 平台卡片增加 7 天配额的重置信息**
  - 周窗口那行原来只有「7d + 进度条 + 百分比」，现在补上：
    - **剩余时长**：不足 1 小时 → `45 分钟`；不足 1 天 → `18 小时`；≥ 1 天 → `1 天 02 小时`
    - **绝对时间**：`12月13日 00:24 重置`（几月几日几点几分）
  - 对所有有周窗口的平台生效（AGY / Gemini / GLM / 火山；Kimi 与 MiniMax 无周窗口）
  - 剩余时间 ≤ 0 时不显示（Gemini 周重置解析失败会兜底成「现在」，隐藏比显示「0 分钟」诚实）

### 改进

- **`ReportContent` 纯展示层与数据加载分离** → 可用 ImageRenderer 离线渲染成图自查
  （配套 `ReportRenderTests`：合成 30 天数据 → 渲染 PNG，不必等真实数据积累）
- **`QuotaResetFormatter`** 抽成纯函数（可单测）+ `PopupRenderTests` 离线渲染卡片自查排版

---

## [1.9.0] - 2026-12-10

**Antigravity 状态栏：超限时追加「停止使用后多久追回标准线」** —— 直接告诉你还能停多久。

### 新增

- **状态栏形态：`18 (62/58) (6h43m)`**
  - `18` = 5 小时窗口已用%
  - `62/58` = 当前周已用% / 此刻按平均速度不该超过的极限%
  - `(6h43m)` = **超限后「停止使用」，还要多久周已用% 才会回落到此刻极限%**
    （两者相等时不再显示这个括号）
- **追回时长的推导**
  - 停止使用 → 周已用% **冻结**在当前值；极限% 按周期匀速线性上涨
    （`d(limit)/dt = 100 / 周期长度` %/秒）
  - 追平时间 = 差值% × 周期 / 100
  - 例：62% vs 58%，7 天周期 → 4% × 168h ÷ 100 = 6.72h ≈ **6h43m**
- **判定口径统一用「四舍五入后的显示值」**
  - 显示成 `62/58` 就算超限（橙色），显示成 `62/62` 就不算、也不显示追回时长
  - 与用户眼睛看到的数字一致，不出现「数字看着没超却变橙」
- 新增纯函数 `MenuBarTitlePlan.recoveryDuration(weekly:now:)`（可单测）

---

## [1.8.0] - 2026-12-09

**Antigravity（AGY）状态栏加「周用量 vs 此刻极限」对比** —— 一眼看出有没有用超。

### 新增

- **AGY 状态栏形态：`38 (46/47)`**
  - `38` = 5 小时窗口已用百分比
  - 括号里 `46/47` = **当前周已用% / 此刻按平均速度不该超过的极限%**
  - 极限算法 = Popup 进度条上那条「日均参考线」（7 天周期线性匀速假设），
    两边**共用同一个常量** `QuotaWindow.weeklyPeriodSeconds` → 数值始终一致
  - **超限 → 主数字和括号一起转橙**（例：极限 46、实际 50 → `38 (50/46)` 全橙）；
    未超限 → 括号绿色
- **状态栏标题进日志**：`[app.quotamonitor:MenuBar] title:    0   32   0   0   0 | 38 (46/47)`
  - 「屏幕上到底显示了啥」有据可查 —— 排查显示问题不必再靠截图
    （截图还要屏幕录制权限，缺失时日志是唯一可靠出口）

### 改动

- `MenuBarTitlePlan` 新增三个纯函数（均可单测）：
  `weeklyLimitPercent(weekly:now:)` / `isOverWeeklyLimit(weekly:now:)` /
  `weeklyParenthetical(weekly:now:)`

---

## [1.7.1] - 2026-12-09

**修阈值「改了不生效」的根因**：设置存在旧的 UserDefaults 域，app 读不到，一直走默认值。

### 修复

- **旧 bundle id 域的一次性迁移**
  - app 的 bundle id 从 `com.user.quotamonitor` 改成 `app.quotamonitor` →
    `UserDefaults.standard` 跟着换域 → 用户调过的 `qm.warningThreshold` 等键再也读不到
  - 症状隐蔽：设置面板能改能存，但**状态栏颜色分档完全对不上**（实际走默认 75/90/99）
  - 修法：`SettingsStore.migrateLegacySettings` —— 新域没有 + 旧域有 → 取旧值写进新域，
    并清掉旧域；**新域已有值一律不覆盖**（用户在当前域改过就不能被旧值盖掉）
- **init 统一回写配置**
  - `@Published` 属性在 init 期间赋值**不触发 didSet** → 读到的配置从来不会落盘
    （实测 `qm.enabledProviders`、阈值等键在 plist 里根本不存在，全靠每次启动重算默认值）
  - 改为 init 末尾把「当前生效的值」统一写回一次 → 配置显式可见、可核对

### 踩到的坑

- **`UserDefaults.standard` 的写入是异步落盘的**（cfprefsd 批量刷盘）：
  迁移后 plist 里**看不到**搬过去的键 → 进程一退就丢。必须显式 `defaults.synchronize()`
- **单测不能碰真实域**：迁移逻辑支持注入旧域名，`SettingsStore.init` 加
  `migrateLegacySettings: Bool = true` 开关，测试传 `false` —— 否则跑一次测试
  就把用户真实配置搬走

---

## [1.7.0] - 2026-12-09

**下线百度千帆平台**（不再续费）+ **AGY 状态栏加周用量括号**。

### 移除

- **百度千帆（Token Plan）整体下线**
  - 删除 `ProviderKind.baidu`、`BaiduSessionManager` / `BaiduUsageParser` 及其单测
  - 状态栏的 `B` 项与 Popup 面板里的百度千帆卡片一并消失
  - 连带清理：`SettingsStore` 的 keyState 分支、`SettingsView` 的登录行、
    `NetworkingService` 的会话分流、`DiagnosticsExporter` 的诊断字段、
    `ProviderCardView` 的「日均参考线」标记（千帆包月总量制专用）
  - 老用户存档里的 `qm.enabledProviders` 死项会在启动时自动写回清理，
    `qm.baidu.sessionState` 键一并清掉
  - 用户侧遗留文件 `~/Library/Application Support/QuotaMonitor/baidu_cookies.json`
    **保留未删**（平台下线不影响已存的 cookie；需要清理可手动删）

### 新增

- **AGY 状态栏双读数**：`18 (41)`
  - 竖线右侧 = **5 小时**窗口已用百分比；紧随其后的括号 = **每周**窗口已用百分比
  - 括号用「周用量的语义色 + 降透明度」：保留色相（能看出周配额吃紧）但弱于主指标
  - 取不到周窗口时不显示括号，退化成纯数字
  - 括号文案抽成纯函数 `MenuBarTitlePlan.weeklyParenthetical(weekly:)`，可单测

### 修复

- **测试用例硬编码日期导致假失败**
  - `AgyUsageReaderTests` 里 `reset_time` 写死 `2026-12-03`，到了 12-09 之后
    窗口「已过期」→ 代码正确归零 → 断言全挂（4 个用例）
  - 改为**动态生成**「距今 N 秒后」的时间戳，测试不再随日历推移失效

### 顺带记录

- **改动 AGY 项时注意**：AGY 插入在 `SettingsView` 的 `VolcengineKeyRow` 之前；
  删除 `BaiduLoginRow` 时按 MARK 区间整段切，会把 `AgyRow` 一起带走（本次已补回）

---

## [1.6.0] - 2026-12-03

**新增第 7 个平台：Google Antigravity CLI（AGY）** —— 本地快照型接入。
状态栏最右侧以「竖线 + 数字」展示 AGY 的 5 小时窗口已用百分比（例：`... B 71 | 6`）。

### 新增

- **AGY statusLine 采集脚本**（`~/.gemini/antigravity-cli/agy_statusline_bridge.py`）
  - AGY 原生支持 statusLine 钩子（`settings.json` 的 `statusLine.command`）；会话状态变化时
    AGY 自动把配额 JSON 从 **stdin** 推给脚本
  - 脚本原子落盘 `~/.cache/agy-usage/`：`raw-latest.json`（原始 payload，排障用）+
    `state.json`（标准化指标，供本 App 读）
  - 遵守 AGY 运行期硬约束：**退出码恒为 0**（连续失败 30 次本会话被熔断）、
    5s 强杀（纯本地磁盘操作，**不发任何网络请求**）、异常静默吞掉不打堆栈
  - 已在 `~/.gemini/antigravity-cli/settings.json` 写入 `statusLine` 配置
    （**原有 gcp / model / trustedWorkspaces 全部保留**）
- **`AgyUsageReader`**（`Services/LocalSnapshot/`）：读 `state.json` → 映射成统一配额模型
  - 5h 窗口作主窗口（`displayName` = "5h"），周窗口作副窗口（"7d"）
  - **窗口过期归零**：`now >= reset_time` → 已用按 0% 计（AGY 闲置期间旧窗口已重置）
  - **陈旧标记**：`updated_at` 距今 > 30 分钟 → 诊断里标 `stale`
- **`ProviderKind.agy`**：排在最右（`sortOrder` = 6，百度千帆之后）
- **状态栏版式**：AGY 前用**竖线**分隔（其余平台两个空格），竖线右侧**只放数字、不带平台字母**
- **设置面板**：新增 AGY 行（启用开关 + 快照路径 + 就绪状态；无凭证、不需要登录）
- **Popup 卡片**：AGY 5h / 周窗口双进度条 + 重置倒计时；无数据时给的是
  「无数据（在 AGY 里发一条消息即可刷新）」而不是「未配置 API Key」

### 红线（实现中逐条落实）

| 红线 | 落实方式 |
|---|---|
| 不发任何网络请求 | AGY 链路只读本地文件；`AgyUsageReader` 不 import HTTPClient |
| 不碰 Keychain | AGY 无凭证，`keyState` 恒为 configured；读取路径完全不经过 KeychainStore |
| 不影响既有平台 | AGY 在 `NetworkingService.fetchOne` 里单独分流；对外快照出口的载荷契约不变（仍只有 M / G） |
| AGY 不做数据平滑 | 平滑是给 MiniMax 防「被动流失后回弹」的；AGY 的 5h 窗口过期归零是**明确语义**，被平滑判成「倒退」反而会把过期的旧值一直留着 |
| 老用户升级即生效 | 新平台默认启用（一次性迁移标记）；用户手动关掉后不会再被强行打开 |
| AGY 没数据 ≠ 故障 | 快照不存在 → 灰色占位 `--`，不报红（它只是附加读数）；快照存在但解析失败才报错 |

### 实测踩到并固化的两个坑

1. **真实 payload 里混着「未初始化占位桶」，键名还带 5h / weekly**
   - 实测（AGY 1.5.18 / Google AI Pro）：`quota` 里除 `gemini-5h` / `gemini-weekly` 外，
     还有一组 `3p-5h` / `3p-weekly`，特征是 `remaining_fraction=1`、
     `reset_time="1970-01-01T00:00:00Z"`、`reset_in_seconds=0`
   - 危险点：**占位桶的键名同样含 "5h" / "weekly"** → 只按关键词匹配会选中占位桶，永远显示 0%
   - 固化：选桶顺序 = **有效性过滤**（`reset_in_seconds > 0` 且 `reset_time` 不是 epoch 0）
     → `gemini-` 前缀优先 → 关键词匹配 → `reset_in_seconds` 周期推断兜底
   - 另：真实 `remaining_fraction` 是 **0~1 小数**（不是 0~100），已用 = 1 − 剩余
2. **`agy --print` 不触发 statusLine 钩子**
   - 非交互 print 模式没有 TUI → 不会调用 statusLine 脚本，快照目录根本不会被创建
   - 必须交互式 TUI 会话才会推送（`script -q /dev/null agy` 分配伪终端即可触发）
   - AGY changelog 也印证：statusLine 是在「agent 流式输出期间定期刷新配额」时调用

### 顺带记录（本次未修，留档）

- **阈值设置存在旧 UserDefaults 域**：app 当前 bundle id 是 `app.quotamonitor`，
  但用户调过的 `qm.warningThreshold=60` 等键存在旧的 `com.user.quotamonitor` 域 →
  当前实际用的是默认 75 / 90 / 99（颜色分档按 75 走，不是用户以为的 60）。
  同域错位还影响 `qm.baidu.sessionState` 等旧键。

---

## [1.5.0] - 2026-11-24

**对外只读快照出口**（外部消费方：CC-Remote 安卓顶栏读 M / G 读数）。

### 新增

- **`QuotaSnapshotExporter`**（`Services/Snapshot/`）：把 App 内存里已有的读数写成极简 JSON
  - 路径：`~/Library/Application Support/QuotaMonitor/quota_snapshot.json`
  - 载荷：`{"updatedAt": <epoch ms>, "items": {"M": <0~100|null>, "G": <0~100|null>}}`
  - `M` = MiniMax 5h 窗口已用百分比；`G` = Google Gemini 主限额已用百分比；未知写 `null`（键必须存在）
- **写盘时机（两条腿）**：
  1. 每次 `AppState.refresh()` 结束后写一次（数据最新）
  2. **独立 60s 周期任务**写一次（`AppState.startSnapshotWriter`）
- **为什么要独立周期任务**：`refresh()` 要等**所有**平台都返回才落 store。任何一个平台卡住
  （WebView 渲染慢 / 钥匙串授权待确认 / 锁屏读不到钥匙串）都会让整轮 refresh 悬空，
  快照就永远写不出来。→ 周期任务与抓取链路解耦，写的是 store 里**当前显示着的**那组值
  （与状态栏完全一致），单个平台卡死不影响其余平台出数
- **原子替换**：同目录临时文件 + `rename(2)` 覆盖 → 读取方不会读到半截 JSON

### 红线（实现中逐条落实）

| 红线 | 落实方式 |
|---|---|
| 载荷只含两个数值 + 时间戳 | `QuotaSnapshotPayload` 只有 `updatedAt` / `items.M` / `items.G` 三个字段，其余平台一律不进载荷 |
| 不含账号名 / Key / Token / Cookie | 数据只取自 `store.snapshots`（内存里的 `ProviderQuota`），序列化字段由类型层面限定 |
| 不触碰 Keychain 与凭据 | 导出器不 import `KeychainStore`，只读内存快照 |
| 不改现有行为 / 接口 / 发布器链路 | 只在 `AppState.refresh()` 里加了一次写盘调用；`qg_publish_qm.py` 与 `~/.claude/quota_gate/` 链路零改动 |
| 不新增第三方依赖 | 纯 Foundation + POSIX `rename` |

### 顺带踩到并记录的一个既有陷阱：重新签名 → 钥匙串 ACL 失配 → 整轮抓取挂起

- 本项目 App 是 **ad-hoc 签名**部署的，代码签名一变（每次重新 build + `codesign --force`）
  → cdhash 变 → 旧钥匙串条目 ACL 里的「可信应用」不再匹配 → `SecItemCopyMatching`
  弹 **SecurityAgent 授权框**并**阻塞**在那一行
- 症状：`sample <pid>` 显示线程卡在 `KeychainStore.read` → `SecItemCopyMatching`；
  `refresh()` 悬空 → **状态栏和快照都不更新**
- 两种诱因：
  1. 重新签名后钥匙串失信 → 需要用户在弹窗点「始终允许」（**弹窗在锁屏后面看不见**）
  2. 会话处于**登录窗口（锁屏）**状态 → 登录钥匙串锁着 → 读钥匙串直接挂住
- 处置：登录回桌面 + 授权弹窗点「始终允许」；之后 `refresh()` 自动恢复
- 本次为此把快照写盘与抓取链路**解耦**（上面的 60s 周期任务），
  避免「一个平台挂住 → 整个快照出口哑火」

### 取整口径

与状态栏完全一致（`ProviderQuota.displayPercent`，`.toNearestOrAwayFromZero`）——
外部读到的数与用户在状态栏看到的数始终相同，不会出现「状态栏 57%、外部 56%」。

### 备注：为什么 G 必须由本 App 导出

Gemini 走 WKWebView 渲染 `gemini.google.com/usage` 后抓 `[data-testid=current-usage]` 的 DOM，
**数据不在初始 HTML 里，进程外读不到，外部 HTTP 更拿不到**。
已有的 `~/.claude/quota_gate/qm_state.json`（`scripts/qg_publish_qm.py` 发布）里
`rows[provider=gemini]` 恒为 `ok:false / usedPercent:null / 外部不可达`——
本次新增的快照出口正是补上这一段缺口（M 本来就走 qm_state 那条路）。

### 测试

- `QuotaSnapshotExporterTests` 14 个用例：字段结构、null 键存在性、取整、0~100 夹紧、
  凭据字段不存在、原子替换无临时文件残留、覆盖写、目录自建、JSON 往返解码
- 196/196 全过（`swift test`，~0.6s）

---

## [1.4.0] - 2026-11-12

**限额展示分类 + 状态颜色三色化 + 平均消耗参考线**。

### 限额规则分类（各平台 7 天进度条取舍）

- **MiniMax**：当前订阅每周 unlimited 不限额 → 去掉周进度条（`weeklyWindow` 置 nil，仅 5h）
- **智谱 GLM**：新增周窗口（`TOKENS_LIMIT + unit=6`，`percentage` 直接是已用百分比）
- **火山引擎 / Gemini**：已有周窗口，维持不变
- **百度千帆**：包月维度，不计入 7 天监控
- **Kimi**：周维度 `usage` 字段真实结构未确认，暂未接（仅 5h，`weeklyWindow = nil`）

### 状态颜色三色化（popup 进度条生效）

原「绿 <75 / 黄 75-90 / 橙 90-99 / 红 >=99」四色，改为三色：

- 绿（正常）< 75%
- 橙（警告，还能用）75% ~ 100%
- 红（耗尽，不可用）= 100%

黄色并入橙色；「耗尽」从 99% 上移到严格 100%（剩余 0%）。

### 平均消耗参考线（竖虚线，参考千帆算法）

- **千帆月窗口**：自然月分 30 份，竖虚线每天前移一格（`BaiduUsageParser.expectedPercent`）
- **各平台 7 天窗口**：固定 7 天分 7 份参考线（`QuotaWindow.expectedPercentByElapsedPeriod`）
- 进度条从原蓝色 `ProgressView(.linear)` 改为语义色 `QuotaProgressBar`：未超线绿、超线橙、耗尽红

### 修正

- 火山引擎名称：`Volcengine` → 「火山引擎」（下拉菜单标题 + 设置面板登录行）

### 测试

- 182/182 全过；新增 GLM 周窗口解析、千帆自然月参考线 5 卡点、7 天参考线 5 卡点

---

## [1.3.0] - 2026-11-12

**新平台：百度千帆 Token Plan（第 6 个监控目标）** — 状态栏 `K M G Z V B`，网页会话型（控制台「我的订阅」页抓取）。

### 新增

- **`ProviderKind.baidu`**：状态栏第 6 段 `B`（「百度千帆」），排序在火山 V 之后
- **`BaiduSessionManager`**（WebKit）：可见登录窗（百度账号）+ 隐藏 WebView 抓取 + cookie 持久化 + 会话状态机 + 5 分钟限频
- **`BaiduUsageParser`**：千帆是**包月总量制**（非 5h 滚动窗口）——「剩余 665,463,337 / 总量 700,000,000 Token」+「2026-12-11 14:51:08 重置」→ 映射为单窗口（`used = 总量 − 剩余`，displayName「月」）
- **设置面板**：百度千帆行（网页登录型，无 API Key）

### 选型记录（关键经验）

- **千帆 Token Plan 没有公开的「套餐余量」API**（穷尽排查）：千帆 API 文档全部 **424 个页面**只有 vdb 免费额度与服务调用明细导出；数据面 7 个 `/limits` `/usage` 候选路径全 404；控制面 95 组 Action×Service 盲探全 404；社区参照实现 CC Switch 的 Token Plan 模板（Kimi/GLM/MiniMax/火山/OpenCode/CommandCode）也不含千帆 → **只能走控制台网页抓取**
- **AK/SK 无法查余量**：用户提供的 `bce-v3/<AK>/<SK>` 签名有效（探测返回路由层 404 而非鉴权错误），但仅能调模型/账单，查不到 Token Plan 套餐余量

### Bug 修复（本次迭代踩的 6 个坑）

- **BUG-2026-11-11-01/02 登录窗关闭必崩**：`windowWillClose` 的延迟闭包里 `self.loginWindow = nil` 会 release 一个 AppKit 可能已释放的 NSWindow → `objc_BAD_ACCESS` @ `objc_release` 崩主线程（实测两次）。→ 改为**窗口永不释放**，复用同一窗口 + 同一 WebView（cookie 不受影响）
- **BUG-2026-11-11-03 WKWebView cookie 不落盘**：macOS 上**非沙盒** app 的 WebKit 不持久化 cookie（`~/Library/WebKit/app.quotamonitor/…/Cookies` 恒为 0 字节）→ 每次重启都要重新登录。→ 自己把 cookie 导出到 `~/Library/Application Support/QuotaMonitor/baidu_cookies.json` 并在启动时灌回
- **BUG-2026-11-11-04 登录判据永远不成立**：千帆控制台是 SPA，数据靠 JS 渲染，`didFinish` 触发时只有骨架、渲染完成**不再触发 didFinish** → 改为 didFinish 后**轮询等待**；且**不按 cookie 名判登录**（BDUSS 是通行证域的，console 域是另一套）
- **BUG-2026-11-11-05 离屏窗口不渲染 SPA**：**macOS 不合成屏幕外窗口** → WebKit 不渲染 → `innerText` 只剩 165 字符骨架。实测同一页面屏幕内 1541 字符。→ 抓取窗口改为**完整尺寸 + 位置挪到屏幕右缘外**（露出 2px）；另注意 `contentView` 会裁剪子视图，窗口尺寸必须 ≥ webView
- **BUG-2026-11-11-06 同进程多 WebView 抢资源**：登录窗与抓取窗同时加载重 SPA 会互相干扰 → 登录成功后卸载登录页（`about:blank`）；抓取时检测「渲染停滞」自动 reload
- **BUG-2026-11-12-01 钥匙串授权弹窗点不动，且会阻塞整个 app**：WebKit 密码自动填充因页面存在 `<input type=password>` 而访问 macOS 钥匙串 → 弹 SecurityAgent 授权框。该框是 **app-modal**，一旦弹出 app 就进入 modal session → **MainActor 被挂起 → refresh 永不执行**（实测：杀掉弹窗后 app 立刻恢复抓取，cookie mtime 同步跳动）。→ 根治：抓取 WebView 注入脚本把页面里的 password input 全部改成 text，让 WebKit 认不出（Gemini 同理，其登录页必有 password input）；另在 Info.plist 的 `NSUserDefaults` 里禁 `WebKitPasswordAutosaveEnabled` / `WebKitPasswordAutoFillEnabled`
- **BUG-2026-11-12-02 通知权限请求挡在首次刷新前**：`UNUserNotificationCenter.requestAuthorization` 在用户**未决定**时一直挂起等系统弹窗响应 → `bootstrap()` 里排在 `await refresh()` 之前 → **首次刷新被饿死，app 启动后一个平台都不抓**。→ 权限请求挪进独立 Task，不阻塞刷新

### 测试

- `BaiduUsageParserTests` 10 个用例，其中含**探针实抓的真实页面文案**（剩余 665,463,337 / 总量 700,000,000 / 重置 2026-12-11 14:51:08）
- 独立探针程序（注入 cookie 复刻抓取）验证：app 的确切窗口配置 **3 次独立进程全部命中**
- 179/179 全过（`swift test`，~0.55s）

---

## [1.2.1] - 2026-11-07

**Bug 修复：火山方舟 5h 配额用光后，倒计时显示「497849573 小时」「重置于 6,712年11个月」**

### 修复

- **根因**：`VolcengineProvider.extractResetTime` 的时间戳单位判断条件**写反了**
  （`ms < 1e12 ? ms / 1000 : ms`），把服务端 13 位**毫秒**时间戳当成秒直接用
  → 换算后落到公元 5 万多年。状态栏倒计时显示 `497849573h53m`，
  popup 里 SwiftUI 的 relative 渲染成 `重置于 6,712年11个月`（两个现象同源）
- **修复**：判断条件改为 `ms >= 1e12 ? ms / 1000 : ms`（与 `MiniMaxProvider.epochMillis` 一致）
  - 13 位 = **毫秒**（`GetAFPUsage` 的 `ResetTime`，实测 `1794052512000`）→ /1000
  - 10 位 = **秒**（`GetCodingPlanUsage` 的 `ResetTimestamp`，官方示例 `1782057600`）→ 原样使用
  - 火山两个接口单位本就不同，两个方向都必须对
- **顺带修复**：数字字符串形式的时间戳（`"1778806800000"`）此前会被 ISO8601 解析分支短路
  → 解析失败后静默 fallback「5 小时后重置」，现在按数字正确换算
- **纵深防御**：换算结果若远在未来（> 60 天）视为异常，返回 nil 交由调用方 fallback，
  杜绝「几万年 / 6,712 年」这类会误导用户的病态倒计时

### 选型记录（关键经验）

- **测试断言要卡具体时刻，不能只 `XCTAssertNotNil`**：原测试只断言 `resetAt` 非 nil，
  公元 5 万多年同样满足「非 nil」→ bug 从 v1.2.0 一路逃逸到线上
- **库内已有正确实现可对照**：`MiniMaxProvider.epochMillis` 的单位判断是对的（`>1e12 → /1000`），
  火山实现写反了 —— 排查同类问题时优先在库内找同类实现对照，而不是重新推导

### 测试

- `VolcengineProviderTests`：新增 3 个用例（毫秒 / 秒 / 数字字符串 / 病态值兜底），
  并把官方示例夹具的 `XCTAssertNotNil` 升级为「精确时刻」+「距今 ≤ 30 天」双重断言
- 真实 API 响应回归：实采 `GetAFPUsage` 响应走真实解析路径，5h 重置时刻 = `2026-11-07T11:55:12Z`
  （距今 1.7 小时；修复前是 497,849,573 小时）
- 169/169 全过（`swift test`，~0.6s）

---

## [1.2.0] - 2026-11-07

**新平台：火山方舟 Volcengine Agent Plan（第 5 个监控目标）** — 控制面 OpenAPI + AK/SK V4 签名。

### 新增

- **`ProviderKind.volcengine`**：状态栏第 5 段 `V`（`K M G Z V`），排序在智谱 Z 之后
- **`VolcengineSigner`**（CryptoKit）：火山引擎 V4 签名（HMAC-SHA256）。算法是 AWS SigV4 的火山变体，两处致命差异：
  1. canonical headers 固定顺序 `host;x-date;x-content-sha256;content-type`（不按字母序）；
  2. algorithm 串 `HMAC-SHA256`（无 `AWS4` 前缀）、credential scope 结尾 `request`（非 `aws4_request`）、签名密钥 `kDate=HMAC(SK, date)`（SK 不加 `AWS4` 前缀）
- **`VolcengineProvider`**：
  - 端点 `POST https://open.volcengineapi.com/?Action=GetAFPUsage&Region=cn-beijing&Version=2024-01-01`（控制面网关，**不是**数据面推理域名 `ark.cn-beijing.volces.com`）
  - 主窗口 `AFPFiveHour.{Quota, Used, ResetTime}`，已用% = Used/Quota×100；副窗口 `AFPWeekly`（7d）
  - 降级链：AFPFiveHour Quota<=0（未订阅 Agent Plan）→ 再调 `GetCodingPlanUsage`（QuotaUsage 数组，Level=session/weekly/monthly）
- **双凭证**：AK + SK 两套凭据，以 JSON 串存 Keychain（account=`volcengine`），与推理 API Key 完全分离
- **设置面板**：Volcengine 行两个输入框（Access Key ID / Secret Access Key），IAM 密钥管理页获取

### 选型记录（关键经验）

- **火山用量查询无「API Key 直查」公开端点**：官方途径只有 Ark CLI / 控制台网页 / AI 追问。实现参照开源项目 CC Switch（farion1231/cc-switch）的 Rust 实现 `src-tauri/src/services/coding_plan.rs`，端点与签名算法逐字对照
- **签名 bug**：canonical headers 块与 signed headers 之间必须空一行（SigV4 规范），漏一个换行 → 网关返 401 `SignatureDoesNotMatch`。已用独立 Swift 小程序拿真实凭证验证 200 后才打包
- **不手动设 Host 头**：URLSession 从 URL 自动设，手动塞会导致重复头

### 测试

- `swift test` → 166/166 通过（新增 6 条：签名确定性 3 条 + AFP 解析 3 条，含官方 GetAFPUsage 响应例子夹具）

---

## [1.1.1] - 2026-10-29

**修复：MiniMax 重置倒计时一直是假的 + 状态栏形态调整 + 平台字母重命名**

### 修复

- **MiniMax 重置时间不准确（用户反馈：实际 1h56m 后恢复，App 显示「4 小时 59 分」）**：
  `MiniMaxProvider` 此前找的是**不存在的字段**（顶层 `resetTime` / `interval_end_time`），
  永远落到 `Date() + 5h` 兜底 —— 所谓倒计时只是「抓取时刻 + 5 小时」，与服务端窗口无关。
  真实响应（2026-10-29 实测）里窗口结束时刻是 `end_time`（毫秒时间戳），
  另有 `remains_time`（剩余毫秒）互证。修复后按 `end_time` → `remains_time` → 旧字段 → 兜底
  四级优先取真实重置时刻。同时接入此前完全没用的**周窗口**
  （`weekly_end_time` + `current_weekly_remaining_percent` → `weeklyWindow`）
- **Kimi / GLM 未受影响**：Kimi 用 `detail.resetTime`（ISO 串）、GLM 用 `nextResetTime`（毫秒时间戳），均已核对为真实服务端时间

### 新增

- **状态栏安静模式**：四平台全绿时只显示绿色数字（`35 60 12 31`），不带平台字母；任一平台非绿（黄/橙/红/失败/未配置）则字母回归
- **打满 100% 时附倒计时**：红色档平台的数字后追加括号倒计时（`K 100 (1h56m)`），倒计时取该平台窗口重置时刻，紧凑格式 `1h56m / 45m / 12s`
- **`MenuBarTitlePlan`**：状态栏渲染方案抽成纯函数（可单测），渲染留在控制器

### 变更

- **平台字母重命名**：`GLM` 的 `G` → `Z`（智谱 Zhipu）；`Gemini` 的 `X` → `G`（Google Gemini）
- **状态栏顺序**：K → M → G → Z（Gemini 移到 GLM 前，字母读起来顺）
- Gemini 周窗口标签 `每周` → `7d`（与 MiniMax 周窗口统一）

### 测试

- `swift test` → 160/160 通过（新增 9 条：MiniMax 重置时间回归 3 条、状态栏方案 5 条、字母与排序 1 条）

---

## [1.1.0] - 2026-10-29

**新平台：Google Gemini（订阅网页版配额，第 4 个监控目标）** — 无 API Key，走 Google 网页登录会话。

### 新增

- **`ProviderKind.gemini`**：状态栏第 4 段 `X`（`K 35 M 60 G 12 X 31`），排序在 GLM 之后
- **`GeminiSessionManager`**（`Services/WebSession/`）：网页会话型平台的完整链路
  - 登录窗口：App 内嵌 WKWebView → Google 账号登录（含两步验证）→ 认证 cookie 持久化在 App 专属 WebKit 存储，长期免登录
  - 隐藏抓取 WebView：常驻复用，每轮加载 `gemini.google.com/usage`，等 DOM 渲染出 `[data-testid="current-usage"]` 后提取
  - 会话状态机：`notLoggedIn / loggedIn / expired`，过期自动降级 + 系统通知引导重登
  - 频率下限 5 分钟（独立于三平台的 30s–5m 智能节流，避免高频打 Google）
- **`GeminiUsageParser`**（纯函数）：解析两个用量块 → `已使用 X%` + `重置时间`
  - 主选择器 `data-testid`（Google 自家测试锚点，比 utility class 稳定）
  - 候选链兜底：`已使用 X%` 文本 → 进度条内联样式 `--x-width: X%`（语言无关）
  - 重置时间解析：`13:01`（当天/次日）、`11月2日16:01`（月日+时刻，跨年回退）
- **模型映射**：`current-usage` → `primaryWindow`（状态栏主数字 + 倒计时），`weekly-usage` → `weeklyWindow`（Popup 副窗口）
- **`QuotaError.sessionMissing / sessionExpired`**：会话型错误，用户可操作（引导去设置页重登）
- **设置面板**：Gemini 行改为「登录 / 重新登录 / 退出登录」，显示登录状态徽标

### 选型记录（关键经验）

- **WKWebView 内嵌 Google 登录可行**：必须伪装完整桌面 **Safari** UA（`AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.6.2 Safari/605.1.15`）。用 Chrome UA 会被 Google 判「此浏览器或应用不安全」——WKWebView 里没有 `window.chrome`、不发 client-hints，特征自相矛盾；Safari UA 下 WKWebView 与真 Safari 同引擎同 TLS 栈，登录可完整走通（含两步验证）
- **登录判据必须是认证 cookie**（`SID/SSID/HSID/SAPISID`）：登录墙页面本身也在 `gemini.google.com` 域上，只看域名会误报「登录成功」
- **数据不在初始 HTML**：Gemini 是 React SPA，必须等 DOM 渲染完再提取；未登录时 `/usage` 被 JS 软跳到 `/app`（HTTP 200，不跳账号域），靠 cookie + 路径双判据识别
- **NSWindow 释放时序**：登录窗口自动关闭时，若在 `windowWillClose` 里立刻释放引用，会踩 AppKit 窗口关闭动画未结束导致的过度释放（`-[_NSWindowTransformAnimation dealloc]` 崩溃）；改为延迟 0.5s 释放，并对多次导航触发的自动关窗做去重

### 测试

- `swift test` → 151/151 通过（新增 15 条：真实 DOM 夹具解析 11 条 + 会话通道分流 4 条）

---

## [1.0.12] - 2026-06-20

**Bug 修复：Pop 菜单数字卡在打开时刻（状态栏新、Pop 旧，稳定分裂）** — 详见 `docs/incident-reports/2026-06-20-popup-vs-menubar-unverified.md`（注：原报告标题误标"unverified"，实际根因已定位并修复）。

### 修复

- **Pop 菜单不响应 `store.snapshots` 变化**：`PopupView` 仅用 `@ObservedObject var appState: AppState`，但 `AppState.store` 是 `let` 属性（非 `@Published`），`store.snapshots` 变化不会触发 `appState.objectWillChange`，PopupView body 只在 NSPopover 首次显示时求值一次、之后不更新。结果就是状态栏（用 `appState.store.$snapshots` 直接订阅，会响应）持续更新、Pop 停在用户打开 Pop 那刻的快照——形成"状态栏新、Pop 旧"的稳定数字差。修复：`PopupView` 内部把 `appState.store` 单独提取成 `@ObservedObject private var store: QuotaStore`，body 内统一改用 `store.xxx`，让 SwiftUI 订阅 `store.objectWillChange`，body 在 `store.snapshots` 变化时自动重算

### 测试

- `swift test` → 136/136 通过（无新增用例；SwiftUI view body 重算测试需 UI 框架，非 unit test 范围；本次修复为 SwiftUI idiomatic + 实机验证覆盖）

---

## [1.0.11] - 2026-06-19

**维护：GLM 窗口标签修复 + 文档同步 + git 身份配置**

### 修复

- **GLM 窗口显示「3h」→「5h」**：`GLMProvider` 此前把 GLM 的 `unit` 字段值（3）直接当小时数，拼出错误标签「3h」。实际 `unit=3` 是窗口类型枚举（代表 5h 滚动窗口，见陷阱表）。新增 `unit → 真实小时数` 映射（`3→5h` / `6→周` / `5→月` / default `5h`），连带修正缺失 `nextResetTime` 时的 fallback 推算。**仅影响窗口标签显示，不影响百分比数值**。同步修正了此前固化该 bug 的 4 个测试期望

### 文档

- 同步 README / CLAUDE.md 元信息：版本号（v1.0.2 → v1.0.11）、测试数（105 → 136）、修正失效的 HANDOFF 短名路径（→ `_github_open_source_` 全名）

### 其他

- 配置 git 全局身份（`user.email`），后续 commit 正确关联账户、计入 GitHub Contributors

### 测试

- `swift test` → 136/136 通过（本轮未增减用例，仅修正 GLM 4 个测试的错误期望）

---

## [1.0.10] - 2026-06-19

**诊断功能升级（schema /2）** — 借 BUG-2026-06-19-01 实战反馈，让诊断 JSON 显式记录「中间层决策」，把「数据被平滑篡改」类问题从「靠 AI 推断」变成「JSON 直读」。详见 `docs/superpowers/specs/2026-06-19-diagnostics-export-evaluation.md`。

### 新增 / 改进

- **A 记录平滑决策**：`snapshots.<kind>` 新增 `smoothing: {applied, rawUsedPercent}`。`applySmoothing` 保留旧值时标记 `applied=true` 并记录被丢弃的本次真实值。本次 bug 正是靠 `usedPercent(13) vs percentage(3)` 反差推断出 smoothing 篡改——升级后这类信号直接写在 JSON 里，无需推断
- **B 记录窗口指纹**：`snapshots.<kind>` 新增 `fingerprint` 字段（= `windowFingerprint`），让「新旧窗口指纹相同」一眼可见
- **D 修正 `lastRefreshAt` 语义**：原本误用导出时刻，现改为真实最后刷新时间（`store.lastRefreshAt`）；无值时不输出
- **E Popup 反馈**：Popup「诊断」按钮点击后显示「已导出+已复制」2 秒（失败显红），不再静默无声
- **G schema 升版** `QuotaMonitor-diag/1` → `QuotaMonitor-diag/2`

### 实现

- `ProviderQuota` 新增 `SmoothingInfo` 类型 + `smoothing` 字段（init 默认 nil，不破坏现有调用）
- `DiagnosticsExporter`：`export` 加 `lastRefreshAt` 参数；`okDict` 输出 `fingerprint` + `smoothing`；schemaVersion → `/2`
- `NetworkingService.applySmoothing` 保留旧值时填 `SmoothingInfo(applied: true, rawUsedPercent: 被丢弃真实值)`

### 测试

- 新增 `DiagnosticsExporterTests` 4 例（smoothing applied / notApplied、fingerprint、lastRefreshAt 真实值）+ `NetworkingServiceTests` 1 例（平滑保留时携带 smoothing 信息）
- `swift test` → 136/136 通过（1.0.9 为 131，本轮净增 5）

---

## [1.0.9] - 2026-06-19

**Bug 修复：GLM 额度卡在旧值（网页 3% / 状态栏 13%，刷新无效）** — 服务端窗口重置后真实值回落，被数据平滑逻辑误判为「同窗口倒退」而永久卡住。详见 `docs/incident-reports/2026-06-19-glm-smoothing-stuck-at-stale-value.md`。

### 修复

- **窗口指纹相位错位（根因）**：`ProviderQuota.windowFingerprint` 此前用 `capturedAt/18000` 机械切 5h 桶，与服务端真实窗口边界（`resetAt`）相位错位。真实窗口在桶内重置时指纹不变，`applySmoothing` 把新窗口的合法低值（如 3%）误判为「同窗口被动流失倒退」，丢弃真实值、保留旧值（如 13%），导致刷新多少次都不变。改为锚定 `primaryWindow.resetAt`（取整到分钟吸收服务端毫秒抖动）：同一 `resetAt` = 同一窗口（防抖 / 告警去重仍生效）；窗口重置 → `resetAt` 变 → 指纹变 → 平滑跳过 → 接受真实新值。连带修正 `AlertStateMachine` 去重语义——窗口重置后越过阈值能正确重新告警（旧实现跨桶边界会漏报）

### 测试

- 新增 `NetworkingServiceTests.testSmoothing_acceptsLowerValueWhenServerWindowResets`：GLM 上窗口 13% → 窗口重置后真实 3%，断言接受 3（修复前卡在 13）
- 改写 `ProviderQuotaTests` 指纹用例为 resetAt 语义：`testWindowFingerprint_stableForSameResetAt`（同 resetAt 同指纹）、`testWindowFingerprint_changesWhenServerWindowResets`（resetAt 变则指纹变）、`testWindowFingerprint_distinguishesPlatforms`
- `swift test` → 131/131 通过（1.0.8 为 130，本轮净增 1）

### 已知后续（本轮未做）

- GLM 窗口显示「3h」应为「5h」：`GLMProvider` 把 `unit=3` 直接当小时数，实际 unit=3 代表 5h 窗口。同源小问题，不影响主数值，待单独修复

---

## [1.0.8] - 2026-06-18

**新功能：诊断日志导出** — 一键"拍照式"导出当前配额状态镜像 + 近期刷新轨迹为脱敏 JSON（剪贴板 + 文件双写），供 AI 快速诊断。详见 `docs/superpowers/specs/2026-06-18-diagnostics-export-design.md`。

### 新增
- 右键菜单 / Popup 加"导出诊断日志"：写 `~/Downloads/QuotaMonitor-diag-<ts>.json` + 复制到剪贴板；右键还在 Finder 定位文件
- `DiagHistoryStore`：ring buffer 存最近 20 条刷新轨迹，导出时按 5 分钟窗口过滤
- `DiagnosticsExporter`：纯逻辑导出脱敏 JSON（各平台提炼关键字段如 GLM selected/availableLimits，非 raw dump；递归正则清除 Authorization/Bearer/Key 作安全网）
- `QuotaError.networkUnreachable` 加 `underlying`，错误信息能说清"为什么不可达"（落地 incident report A-2）

### 测试
- 新增 `DiagnosticsExporterTests`（6）、`DiagHistoryStoreTests`（4）；补 `QuotaErrorTests` underlying（2）
- `swift test` → 130/130 通过

---

## [1.0.7] - 2026-06-18

**Bug 修复：网络错误错误归因 + 状态栏忽略 error 状态** — 修复"MiniMax/GLM 显示 Kimi Code 网络不可达"与"状态栏数字与 Popup 离线不一致"。详见 `docs/incident-reports/2026-06-18-error-misattribution-statusbar-mismatch.md`。

### 修复

- **网络错误归因错误（根因 A，总根因）**：`HTTPClient.swift` 此前把所有 `URLError` 硬编码成 `networkUnreachable(.kimi)`，而 HTTPClient 无状态、不感知当前请求属于哪个 provider。后果：MiniMax / GLM 一遇网络异常，错误对象内部 provider 被钉死成 Kimi，UI 显示 "Kimi Code 网络不可达" 挂在错误的卡片下（用户误以为"状态串台"）。改为 HTTPClient 不再归因、`URLError` 原样冒泡，由 `NetworkingService.fetchOne`（持有当前 `kind`）归因为 `networkUnreachable(kind)`
- **状态栏忽略 error 状态（根因 B）**：`MenuBarController.refreshStatusItemTitle` 此前只读 `snapshots`、完全不读 `errors`，与 Popup 的 error 优先渲染不对称——某平台失败时状态栏仍显示旧百分比或 `--`，而 Popup 显示"离线"红标。新增纯值类型 `MenuBarSegment`（error > 成功快照 > 占位 三级决策），状态栏失败时显示 `!` 红色，与 Popup 对齐

### 测试

- 新增 `NetworkingServiceTests.testNetworkError_attributedToCallingProvider_notHardcodedKimi`：验证 MiniMax / GLM 网络错误归因到各自 kind（修复前被钉死成 kimi）
- 新增 `MenuBarControllerTests`（5 用例）：`MenuBarSegment.resolve` 的 error 优先、成功值、占位、取整一致性
- `MockURLProtocol.handler` 扩展为可 `throw`（支持模拟 `URLError`）
- `swift test` → 118/118 通过（本轮新增 6 个用例）

### 已知后续（按既定顺序，本轮未做）

- **根因 C**（GLM `G 33` vs 网页 2% vs "离线" 时序）：需运行时诊断数据，待"诊断日志导出"功能落地后取证再修，禁止盲改
- **诊断日志导出功能**（右键/下拉菜单加"导出诊断日志"）：独立 feature，走 brainstorming
- **文档元信息滞后**：README 测试数（实际 118）、CLAUDE.md 版本/测试数待统一更新

---

## [1.0.6] - 2026-06-18

**Bug 修复：状态栏与 Popup 百分比显示不一致**

### 修复

- **状态栏与 Popup 数字不同步**（实测：状态栏 MiniMax 显示 2、Popup 显示 1%）。双层根因，缺一不可：
  - **时序滞后（主因）**：`MenuBarController` 监听 `store.objectWillChange`，而 `snapshots` 是 `@Published`——`objectWillChange` 在 `willSet` 触发、新值尚未写入，导致状态栏读到上一周期的旧快照、滞后一个刷新周期。改为监听 `store.$snapshots`（`didSet` 后 send），读到当前快照。此陷阱与 v1.0.2 修阈值 slider 时遇到的同类（项目陷阱表已记录），`snapshots` 这条此前漏修
  - **取整不一致（次因）**：状态栏 `Int()` 截断 vs Popup `String(format:"%.0f")` 四舍五入，同一非整数值差 1。新增 `ProviderQuota.displayPercent`（四舍五入、`.5` 向上）作为两处共用的显示值；颜色阈值判定仍用原始 `Double` 的 `primaryUsedPercent`，避免边界颜色错位

### 测试

- 新增 `ProviderQuotaTests`：`displayPercent` 四舍五入边界（`0.5→1`、`1.6→2`、`2.5→3`、`59.6→60`）及无窗口返回 `nil`

## [1.0.5] - 2026-06-18

**Bug 修复与 UI 完善**

### 修复

- **保存 Key 后 popup 仍显示"无 KEY"**：`ProviderKeyRow.save()` / `delete()` 在 Keychain 写入/删除成功后立即触发 `AppState.refresh()`，状态栏与 popup 实时同步
- **查看 Key 时闪退**：`TextField` / `SecureField` 切换时加 `.id(showKey)`，强制 SwiftUI 重新创建视图，规避 macOS 在 secure/plain 文本框间切换的已知崩溃

### 新增

- **版本号显示**：popup 底部显示当前应用版本号（读取 `Info.plist` 的 `CFBundleShortVersionString`）
- **状态栏图标**：状态栏按钮左侧增加 SF Symbol 模板图标，解决 DMG 安装版"图标空白"问题

---

## [1.0.4] - 2026-06-17

**新增开机自动启动功能**

### 新增

- **开机自启**：设置面板新增"登录时自动启动 QuotaMonitor"选项，使用 Apple 主推的 SMAppService API
- **系统设置跳转**：当 macOS 需要授权时，一键打开"系统设置 → 登录项"

### 变更

- 最低系统要求从 macOS 12 提升至 macOS 13（SMAppService 需要）

### 技术细节

- 新增 `LoginItemManager` 封装 SMAppService 注册/注销/状态查询
- `SettingsStore` 新增 `launchAtLogin` 持久化字段
- `AppDelegate` 启动时同步 SMAppService 与设置状态

---

## [1.0.3] - 2026-06-17

**修复 GitHub Release 的 .dmg 安装包无法启动的问题** — 根因：CI 打包步骤未复制 `Info.plist`，导致 .app bundle 结构不完整。

### 修复

- **CI 打包修复**：`.github/workflows/release.yml` 的 Package .app 步骤现在会复制 `QuotaMonitor/Resources/Info.plist`
- **源码管理 Info.plist**：将 `Info.plist` 和 `QuotaMonitor.entitlements` 纳入版本控制，本地构建与 CI 使用同一份配置
- **release.sh 更新**：版本号 bump 现在修改源代码中的 `Info.plist`，并同步到本地 build 目录
- **README 构建步骤更新**：本地手动打包步骤加入 `Info.plist` 复制

---

## [1.0.2] - 2026-06-17

**UI 修复** — 阈值颜色实时响应设置变更，阈值支持数字框精确输入。

### 修复

- **阈值 slider 颜色失效**：`MenuBarController.nsColor(for:)` 改读 `SettingsStore`，`observeState()` 用 `Publishers.Merge3` 监听 3 个 `$publisher`，避免 `objectWillChange` 1 帧滞后
- **ThresholdSlider 加可编辑 TextField**：slider 拖动 + 数字框输入双向同步

### 已知问题

- GLM 周维度（`TOKENS_LIMIT + unit=6`）和 MCP 月度（`TIME_LIMIT + unit=5`）暂未展示

---

## [1.0.1] - 2026-06-17 (热修)

**3 平台 Provider 解析逻辑全部按真实 API 响应重写** — 根因：v1.0 全部基于猜测的字段路径，实际响应结构与假设不符。

### 修复

- **Kimi**：`limits[0].detail.{limit, used, resetTime}` 嵌套结构（字段值是字符串）
- **MiniMax**：用 `current_interval_remaining_percent` 字段反算 usedPercent（"general" 模型优先）
- **GLM**：`data.limits` 结构（不在顶层），`percentage` 直接给百分比，`nextResetTime` 是毫秒时间戳
- **GLM 5h 窗口识别**：用户反馈网页第一个百分比才是 5h 配额，应选 `type="TOKENS_LIMIT" + unit=3`（不是 `TIME_LIMIT + unit=5`，那是 MCP 月度额度）

### 变更

- 105 个测试用例（v1.0 是 95；新增 10 个反直觉字段测试）
- `swift test` → 105/105 通过，~0.5s
- 清理所有 v1.0 调试代码（GLMProvider os_log + writeDebugRaw / NetworkingService catch diag / AppState refresh diag）

### 已知问题

- GLM 数据为 5h token 窗口的 `TOKENS_LIMIT` 维度（`unit: 3`），周维度（unit=6）和 MCP 月度（TIME_LIMIT+unit=5）暂未展示

---

## [1.0.0] - 2026-06-17

**正式版发布** —— macOS 状态栏原生应用，监控 Kimi / MiniMax / GLM 三大 AI 平台 5h 配额。

### 新增

- **状态栏常驻**：NSStatusItem + NSPopover，点击展开 3 平台卡片
- **3 平台并行抓取**：actor + withTaskGroup，平均 200ms 内完成
- **智能节流**：4 级自适应（活跃 30s / 普通 60s / 空闲 5m / 休眠暂停）
- **数据平滑**：同窗口 used 不倒退，对治 MiniMax 被动流失
- **Keychain 安全存储**：API Key 走 macOS Keychain
- **设置面板**：3 平台 Key 管理 + 启用开关 + 3 级阈值调节 + 刷新频率微调
- **系统通知告警**：UNUserNotificationCenter 3 级（75/90/99%），5h 窗口指纹去重
- **Bark 远程推送**：iOS 端 HTTP 推送（可选）
- **首次启动引导**：未配置 Key 时 popup 顶部显示引导
- **95 个单元测试**，覆盖核心模型 / 3 平台 Provider / 网络 / 调度 / 设置 / 告警 / 推送

### 验证

- `swift test` → 95/95 通过，~0.5s
- macOS 12+ 编译，0 warning
- 关键反直觉场景测试：
  - MiniMax `current_interval_usage_count` 是"剩余"非"已用"
  - GLM 禁止 "Bearer " 前缀
  - Kimi 必须带 `KimiCLI/1.30.0` User-Agent

### 文件

- 40 个 Swift 源文件 + 13 个测试文件
- 总代码量约 4000 行

---

## [0.6.0] - 2026-06-17 (内测)

- 引入 Bark 远程推送客户端（BarkClient + 4 测试）
- SettingsStore 加 Bark 配置（启用开关 + 服务器 + device key）

## [0.5.0] - 2026-06-17 (内测)

- NotificationManager（UNUserNotificationCenter 封装）
- AlertStateMachine（3 级阈值 + 5h 窗口指纹去重，12 测试）
- AlertLevel（none/warning/critical/danger）
- 启动时申请通知权限

## [0.4.0] - 2026-06-17 (内测)

- SettingsStore（Keychain + UserDefaults 统一封装，18 测试）
- SettingsView（3 平台 Key 输入 + 阈值 slider + 高级频率）
- SettingsWindowController（单例 NSWindow）
- AppState 接入 SettingsStore，从 enabledProviders 决定 fetchAll
- MenuBarController 右键菜单加"设置"入口
- PopupView 加"设置"入口

## [0.3.0] - 2026-06-17 (内测)

- 9 个测试文件 + MockURLProtocol helper
- 61 个测试用例全部通过
- 关键反直觉断言（MiniMax 字段、GLM 鉴权、Kimi User-Agent）

## [0.2.0] - 2026-06-17 (内测)

- UI 壳子：DesignTokens + QuotaStore + AppState
- 4 个 Popup 组件（ProgressBar / CountdownLabel / ProviderCardView / PopupView）
- MenuBarController（NSStatusItem + NSPopover + Combine 监听）
- AppDelegate + @main，accessory 模式不显示在 Dock

## [0.1.0] - 2026-06-17 (内测)

- Core 层：ProviderKind / QuotaWindow / ProviderQuota / ActivityLevel
- QuotaError 完整定义（isRetryable / isUserActionable 矩阵）
- KeychainStore（真机 Keychain + InMemory mock）
- HTTPClient（URLSession 极薄包装）
- 3 平台 Provider 实现
- NetworkingService（actor 并行抓取 + 数据平滑）
- SmartRefreshScheduler（4 级节流 + NSWorkspace 监听）
- SystemActivityMonitor（IDE 前台检测）
- AF Inventory 注册：#68 standalone-macos-app
