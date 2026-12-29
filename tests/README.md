# tests\ —— 漏洞与风险测试模块

一句话：**不改代码就能判断"这套系统现在还健康吗、哪里藏着雷"**，输出一份机器可读的报告给夜里自动跑的修复任务，也给人看。

不需要 Pester，不需要装任何依赖（PS 5.1 自带够用；`node` 有就用，没有自动跳过两条 JS 语法用例）。

---

## 1. 怎么跑

```powershell
# 全套（默认安全模式：只读探测 + 静态分析，不会弹出抽屉、不改待办）
powershell -ExecutionPolicy Bypass -File .\tests\Run-Tests.ps1

# 只跑某一类
powershell -ExecutionPolicy Bypass -File .\tests\Run-Tests.ps1 -Case SEC      # 安全
powershell -ExecutionPolicy Bypass -File .\tests\Run-Tests.ps1 -Case 契约     # 中文分类名也行

# 只跑一个用例
powershell -ExecutionPolicy Bypass -File .\tests\Run-Tests.ps1 -Case STA-005

# 只看高/中危
powershell -ExecutionPolicy Bypass -File .\tests\Run-Tests.ps1 -Severity high

# 连"会改动桌面可见状态"的用例一起跑（会在跑完还原 todo.txt）
powershell -ExecutionPolicy Bypass -File .\tests\Run-Tests.ps1 -Intrusive
```

**退出码 = 高/中危失败用例数**。0 表示干净；非 0 可以直接当 CI 判据用。

产物：

| 路径 | 给谁 |
|---|---|
| `tests\out\last-report.json` | 机器（夜间修复任务读这个：`results[]` 里有 id / severity / status / detail / hint） |
| `tests\out\last-report.md` | 人（总览 → 待修问题 → 风险建议 → 全量明细） |
| `tests\out\history\<时间戳>.json` | 趋势；下次运行会据此算出「新增失败」「对比上次已修复」 |
| `tests\baseline\locked-hashes.json` | 上游不可改文件的基线（首次运行自动生成） |

---

## 2. 安全边界（为什么默认模式不能随便改）

这套系统的测试有一个天然的坑：**大部分接口是"写"而不是"读"**。
发一个 `/summon.gif` 真的会把抽屉弹出来，发 `/todo.gif` 真的会改待办，夜里两点弹一下能吓醒人。

所以规则是：

- **默认（Safe）**：只做静态分析、读文件、`*.js` 接口的 GET、`/icon/` 探测、一条 `/audit.gif` 自测行、一条 `summon.cmd=diag`（只落日志不弹窗）。
- **`-Intrusive`**：额外允许改 `todo.txt`、`panel-rect.txt` 这类状态；用例自己负责备份与还原。
  **2026-11-05 起已无用例需要它**——原来唯一标侵入式的 `SEC-008` 改成"临时目录 + 独立端口 + 独立 `LOCALAPPDATA` 的隔离实例"来验，不碰真实 `todo.txt`。开关保留只为兼容旧脚本。
- **永不**：不重启进程、不调用 `schtasks`、不打开抽屉、不触碰 `layout.dat` / `items.tsv`。

夜间自动任务用默认模式跑。

---

## 3. 结果怎么读

| 状态 | 含义 | 影响退出码 |
|---|---|---|
| `pass` | 断言全过 | 否 |
| `fail` | 断言失败（代码/部署确实有问题） | **是**（high / medium）；low 只记录 |
| `warn` | 能跑但不符合最佳实践：设计取舍、需要白天人工判断 | 否 |
| `skip` | 前置条件不满足（进程没起、没装 node、需要 `-Intrusive`） | 否 |

严重级：

- `high`：会让功能直接坏掉，或构成真实安全面（端口不一致、路由死链、注入、未部署）。
- `medium`：会在"跑一段时间后"或"换机器后"出问题（无轮转日志、字段缺失、抖动）。
- `low`：卫生问题（个人路径残留、备份堆积、孤儿数据）。

---

## 4. 用例清单

### 10-static · 静态完整性（27 条）
| 编号 | 查什么 |
|---|---|
| STA-001 | 25 个核心文件在位 |
| STA-002 | 编码契约：`.ps1` UTF-8 **带 BOM**、`.vbs` UTF-16LE、`.ahk` 无 BOM |
| STA-003 | 壁纸 13 个 JS 过 `node --check` |
| STA-004 | 27 个脚本过 `Parser::ParseFile` |
| STA-005 | **源工程 ↔ `%LOCALAPPDATA%\DesktopPage` 逐字节一致**（不一致=改了半天跑的不是仓库这份代码）。detail 里必须带**方向**：`源码较新`（→ 拷到运行时后重启）还是`运行时较新`（→ 先 diff，以运行时为准入库）。方向搞反会删掉跑在本机的前沿补丁且不报错（2026-11-17 游戏守卫差点被这样覆盖） |
| STA-006 | 上游不可改文件（`app.js` / 两个 css / 两个 exe）未被改动 |
| STA-007 | `app.js` 依赖的 6 个节点 id 仍在 `index.html` 里 |
| STA-008 | 源码里没有个人绝对路径（`C:\Users\<你>`） |
| STA-009 | **壁纸源工程 ↔ Lively 运行时目录一致**（漏拷 = 屏幕上还是旧页面，404 会被兜底掩盖） |
| STA-010 | `Write-Js` 只拼一次 `dbg` 键（拼两次会让 `/state.js` 出现重复字段，前端 `JSON` 或取值错位） |
| STA-011 | **图标缓存先编译后落盘**：`Add-Type` 成功之前不许动 `icons\`（Low IL 下必失败，先删后建 = 图标全空，2026-11-14 事故） |
| STA-012 | 重命名框必须压在覆盖层**上面**（覆盖层先撤、对话框后抬顶） |
| STA-013 | 重命名收尾要把覆盖层补回来（确定/取消都恢复；监视计时器不许误杀重命名框） |
| STA-014 | 点击层收尾后仍在最顶；无配对的鼠标抬起不许收起抽屉 |
| STA-015 | 天气城市按 IP 定时重解析（多家兜底 → `ipwho.is`/`ipinfo.io`/`ip-api.com`、`LOC_TTL` 重建 URL、`wx-loc.json` 缓存） |
| STA-016 | 天气城市**以 Windows 系统定位为主、IP 兜底**（`GeoCoordinateWatcher` → Nominatim 反查，定位拿不到才降级） |
| STA-017 | 图标开关必须走代理 `/icons.gif`（抽屉是 Low IL，本地 `DesktopIcons.ps1` 的 `Add-Type` 必失败），本地兜底要留日志 |
| STA-018 | 重扫不许抹空 `desktop_positions.tsv`：先快照 → dpos 非空就跳过重抓 → 抓不到保留旧文件 |
| STA-019 | 改布局前先拍快照、抛错自动回滚（`LayoutOp`；快照按名字排序、只留最近 40 份） |
| STA-020 | 拖文件夹时只藏被拖的那一个，其它合成文件夹保持可见 |
| STA-021 | 滚轮桥存活走**互斥体**（不再按命令行匹配，探针会误匹配）；启动失败要留 stderr + boot 阶段痕迹；卡死按 pid 文件 + 心跳处理 |
| STA-022 | **游戏守卫在跑时不补抽屉**：`SessionGuard` 的 `game-guard.on` 新鲜（≤120s）时 `ensure-all` 只记 `skipped`；守卫分支之后必须接回 `elseif (-not (DrawerAlive))`（拉起抽屉的代码不许落在守卫分支里）；守卫自愈要有 `Test-Path` 闸、心跳 >60s 或进程不在才重拉且失败留痕。**2026-12-21 扩面**：守卫标记的 120 秒判定也认睡眠唤醒 —— 陈旧标记再走 `Get-ResumeAgeSec` + `Test-PredatesWake`（180 秒窗）：标记比「距上次唤醒」还老就按仍在守卫处理（不补抽屉、记 `game guard mark … predates the wake … treated active`），醒够久 / 无唤醒证据照旧放手自愈；静态断言 + 沙箱五形态（新鲜 / 睡前陈旧+刚醒 / 睡前陈旧+醒够久 / 无唤醒证据 / 标记删除） |
| STA-023 | **反查城市有第二家兜底（Nominatim 常年超时不再一票否决）**：`Get-CityFromLatLon` 原来只调 `nominatim.openstreetmap.org`，而它在本机**一次都没成功过**（2026-12-01 实测连续 20+ 轮 12 秒打满「操作超时」）——「`GeoCoordinateWatcher` 出坐标 → 反查城市名」这条最准的路等于白拿，每轮退回 IP 定位（11-14 实测 IP=香港 / 系统定位=广州），而日志里 `via windows+nominatim` 是写死的，看不出实际走了哪一家。判据：①顺序 —— `Get-CityFromLatLon` 必须「Nominatim → BigDataCloud」；②两家都带超时，且 Nominatim 超时 ≤8s（它常年不通，12s 是每轮白等）；第二家必须是 BigDataCloud `reverse-geocode-client` 且要中文；③`src` 诚实 —— 函数返回 `@{city;src}`，`Resolve-Loc` 拼 `windows+nominatim` / `windows+bigdatacloud`，剥掉整行注释后全文不许再出现写死的 `'windows+nominatim'`；④函数级活体三形态（桩掉 `Invoke-RestMethod`）：Nominatim 超时 → 换第二家且剥「市」、恰好试两家；两家都不通 → 返回 `$null`（不许拿空串冒充成功）；第一家有结果 → 只打一家（2026-12-01） |
| STA-024 | **城市名不跟着语言抖（同一地点沿用旧名，真搬城市照旧跟随）**：`Resolve-Loc` 每 15 分钟重解析，系统定位 + 两家反查同时失手的那一轮会退回 `ipinfo.io`（只给英文名），下一轮中文源回来又改回中文 —— 面板上的地名在「北京 / Beijing」之间来回跳（`wxmon.log` 12-01 22:31 / 22:47 各一次），同一地点两套坐标（差 6 km）还会让温度数值跟着抖。判据：①`Merge-StableCity` 必须接在**两处**（启动 + 每 15 分钟重解析，只接一处等于没接）；②启动路径必须先 `Load-Loc` 当名称记忆（`$locPrev` 在 `Resolve-Loc` 之前）；③`Test-SamePlace` 必须同时比较经纬度、阈值落在 0.05~2 度之间（太大 → 换城市也被按住，太小 → 等于没有稳定器）；④函数级活体四形态：同一地点换英文名 → 名字沿用旧的、坐标与 `src` 取新的、恰好一行 `keep` 日志；真换城市（北京→上海）→ 必须采纳新值且不记 `keep`；名字相同 → 采纳新坐标、不记日志；首次解析 / 解析失败 → 原样返回（2026-12-02） |
| STA-025 | **Nominatim 连续失败要熔断**：`Get-CityFromNominatim` 每轮 6 秒 `-TimeoutSec`，而它在本机从 12-01 起**每一轮都失败**（`wxmon.log` 每 15 分钟一行 `reverse-geo(nominatim) failed: 操作超时`，一天约 96 行）—— 亏的是每轮白等 6 秒，还有把 `weather: fetch failed`（真正的信号）埋在成百行同款噪音里；城市不受影响，第二家 BigDataCloud 一直能接住。判据：①失败计数 + 跳过截止时间两个状态；②跳过判断必须在 `Invoke-RestMethod` **之前**（写在后面等于照旧白等）；③阈值 2~10 次、冷却 10~240 分钟；④拿到响应必须复位（网络恢复不用重启进程）；⑤函数级活体五形态：失败两次不熔断 / 第三次熔断并留痕 `N in a row … skip 60 min` / 熔断期内**零请求零日志** / 冷却到点只放一次探测 / 恢复后计数归零且日志退回普通一行（2026-12-03） |
| STA-026 | **位置重解析失败后 5 分钟就重试，不是 25 分钟**：`wxmon.ps1` 失败分支原来写 `$locAt = [DateTime]::UtcNow.AddSeconds($LOC_TTL - $LOC_RETRY)`（正向 +600），把「下次再试」的时间点**往后推**，而主循环判据是 `(UtcNow - locAt) > LOC_TTL`（900）—— 于是失败一次要等 600+900=1500 秒（约 25 分钟）才重试，而不是设计里的 `LOC_RETRY` = 300 秒（`wxmon.log` 12-07 22:10:27 → 22:35:28 正好 1501s）。后果：系统定位 + 两家反查偶发全失手后，城市名最多停留在 IP 英文名（如 `Shazui` / `Beijing`）约 25 分钟而非 5 分钟（天气/温度不受影响）。判据：①静态 —— 失败分支（锚点：下一行是 `loc: resolve failed, keep`）里重算 `$locAt` 的那一行必须存在，且不许再是原来的正向 `$LOC_TTL - $LOC_RETRY`；②活体 —— 把 `AddSeconds(...)` 实参抽出来代入 `LOC_TTL`/`LOC_RETRY` 真求值，再按主循环判据模拟：偏移必须为负、重试窗口 `ttl+off` 不超过 `LOC_RETRY` 且 > 0（不能靠「推到过去很远」让判据恒成立）；三变异（回退正向 / 偏移 -900 / 偏移 -300）全中（2026-12-29） |
| STA-027 | **启动解析失败退回缓存：重试按 LOC_RETRY，且不再补打一行成功日志**：12-29 修 §8-68 只改了主循环失败分支；启动路径 `wxmon.ps1` 在 `Resolve-Loc` 失败、退回 `wx-loc.json` 缓存时还有两处 —— ①`$locAt` 仍是 `UtcNow`，要等满 `LOC_TTL`=900 秒才重试，而不是 `LOC_RETRY`=300 秒；②退回缓存后 `$loc` 非空，接着掉进「解析成功」的 `else`，多打一行 `loc: <城市> (lat,lon) via <源>`，与上一行 `using cache` 自相矛盾（看日志的人会以为这次真解析成功了）。判据：①静态 —— 缓存分支里重算 `$locAt` 的 `AddSeconds(...)` 实参（锚点：`using cache` 日志）代入常量求值必须为负偏移、重试窗口 `ttl+off` ≤ `LOC_RETRY` 且 > 0；成功分支必须由 `elseif ($locFresh)` 闸住、`$locFresh = [bool]$loc` 存在；②活体 —— 把启动段整段取出来用桩函数跑三形态：解析失败退回缓存（恰好一行 `using cache`、无成功日志、`Save-Loc` 一次、重试窗口约 300 秒）/ 解析成功（一行 `loc: 广州 … via windows+nominatim`、`$locAt` 为本次时刻）/ 全失败退回默认（一行 `using default`、`$locAt` 保持 `MinValue` 立刻重试）；四变异（回退旧代码 / `elseif`→`else` / 偏移 `-900` / 删 `Save-Loc`）全中（2026-12-30） |

### 20-contract · 契约一致性（30 条）
| 编号 | 查什么 |
|---|---|
| CON-001 | **代理端口单一配置源**：`drawer\agent-config.ps1` 里 `$AgentPort` 是唯一值；三个 ps1 dot-source 它（`-Port` 默认 0，不再写死）；代理启动写 `agent-port.txt` 与 Lively 目录 `port.js`，AHK / 壁纸都读生成物；`install.ps1` 也生成这两份。运行态再校验 `agent-port.txt` 与配置一致（2026-11-11，原 9 处写死 17433） |
| CON-002 | 路由表里每个 handler 都有对应函数 |
| CON-003 | 前端调的每条路由都在路由表里（反之=按钮失灵） |
| CON-004 | 路由表与 `项目地图.md` §3 双向对齐（防死文档） |
| CON-005 | `index.html` 脚本加载顺序（`todo-data` → `port` → `api` → `todo` → `audit` → `dsh` → `media` 最后） |
| CON-006 | CSP 的 `connect-src` / `object-src` / `base-uri` 仍为 `none` |
| CON-007 | 壁纸侧不出现 `fetch` / `XMLHttpRequest` |
| CON-008 | 8 个 JSONP / 数据变量名（`window.__X`）生产端与消费端一致 |
| CON-009 | `index.html` 引用的每个 `<script src>` 文件都存在 |
| CON-010 | **PowerShell 5.1 兼容**：全部 `.ps1` 不出现 `[Environment]::TickCount64`（5.1 里静默 `$null` → 缓存 age 恒 0 → 面板永远显示旧内容），且 `dsh-agent.ps1` 必须用 `$script:clock`/`Stopwatch` 做缓存时钟 |
| CON-011 | **桥通道不吞向上滚 + 滚动立即生效**：`WheelBridgeMsg` 不许再出现 `(up \|\| !DesktopUnderCursor())`、`curPage=0` 必须调用 `WheelHandle(up ? -1 : 1, "bridge")`；`dsh.js` 的 `/scroll.js` 轮询必须是 40ms、`queueScroll` 不许排 `setTimeout`（2026-11-06 用户报"只能向下滚、卡"的回归） |
| CON-012 | **热重载只走单入口**：页面侧不许再出现 `location.reload()` / `st.reload` 分支（2026-11-11 合并到 `/scroll.js`）；`dsh.js` 仍须定义 `window.__DSH_RELOAD_OK` 供软重载；代理 `Invoke-ScrollJs` 仍须调该钩子（Lively WebView2 上硬刷会白屏） |
| CON-013 | **巡检结果落进桌面控制台**：`parseLog` 必须认 `[HH:mm:ss] <<< 文本` 并生成带自己时间的 DSH 气泡；`Nightly-Check.ps1` 必须有 `Send-ConsoleNote`，把结果以 `<<<` 写进 `DesktopPage\dsh-run.log`（写成 `>>>` 就变成"用户说的话"了） |
| CON-014 | **巡检报告不乱码**：`Nightly-Check.ps1` 调 git 前必须把 `[Console]::OutputEncoding` 切到 UTF-8，且 git 带 `-c core.quotepath=false`（PS 5.1 默认用 GBK 解 git 的 UTF-8 输出 → `琛ユ湰…`） |
| CON-015 | **会话区支持按住拖动滚动**：`dsh.js` 的 `#dshLog` 必须有 `pointerdown` 抓拽（4px 阈值、`dsh-dragging` 类、GEN 守卫），`todo.css` 必须有 grabbing 光标 + 禁选词，且滚动条 ≥12px（壁纸 WebView2 里原生滚动条收不到 mousedown；2026-11-06 用户报"滚轮好了但拖不动"） |
| CON-016 | **巡检推送有直连兜底**：`Nightly-Check.ps1` 必须有 `Invoke-GitPush`，先按仓库代理推，只有"连不上"类错误（`Failed to connect` 等）才用 `-c http.proxy= -c https.proxy=` 直连重试一次；rejected/凭据错照旧上报（2026-11-06 代理关着时巡检推送会红） |
| CON-017 | **热重载令牌：先清后发**：`Invoke-ScrollJs` 判「有没有令牌」必须走 `Get-ReloadToken > 0`，不许用 `Test-Path page-reload.txt`（空文件也算"有"）；且必须先清令牌、确认清掉再下发，清不掉这一轮不发（否则 40ms 一轮无限重插 `dsh.js`）。2026-11-11 起 `/state.js` 不再携带 `reload` 字段，唯一入口是 `/scroll.js`；活体验证：空令牌 0 次下发、真令牌恰好 1 次 —— 令牌常被壁纸那 40ms 一轮抢先取走（2026-11-15 10:10 实测连写 5 个全被抢），所以不靠「测试自己拿到 `__DSH_RELOAD_OK`」判，改看 `dsh-agent.log` 里 `scroll: page-reload emitted` 的增量（谁取到都算数） |
| CON-018 | **图标启动：带参快捷方式也必须走代理/队列**：`LaunchItem` 不许再按 `args = ""` 分流（带参 .lnk 会绕过代理直跑，AHK 祖先让鹰角启动器弹 `Load launcher failed, module init error`）；顺序必须是「代理 → 启动队列 → 直连兜底」（2026-11-08 明日方舟：终末地 `--game=Endfield --reason=4` 点一次弹一次） |
| CON-019 | **rect 零矩形三端约定**：控制台隐藏时 `dsh.js` 必须显式上报 `x=0&y=0&w=0&h=0`（不能再退回 `aside` 兜底 —— `display:none` 的 `getBoundingClientRect()` 也是 0×0，与「没上报」无法区分）；代理 `Invoke-RectGif` 必须接受 `w=0` 并原子写 `0 0 0 0`；AHK `PanelRect` 读到 `w<=0` 必须返回零矩形且 `ConsoleUnderCursor` 判「不在控制台」（否则面板关掉后右侧栏继续吃滚轮，2026-11-11 修） |
| CON-020 | **DockAdd 单写者**：AHK `DockAdd` 不许再 `FileAppend` / 自己拼 `DockFile()`，只能发 `AgentDockAdd(...)` → `/dock.gif?op=add`；查重、6 项上限、`Save-Dock` 原子覆盖全在代理。另断言 `op=del` 的整数 `i` 锚定行尾（`i=9831016285b4.png` 这类图标名不能被当 Int32，否则整条 add 返回 `{"ok":false}`，2026-11-11 实测踩到） |
| CON-021 | **组件契约表与路由表对齐**：`drawer\components.md` 的「**路由**：」那一行必须把 `$script:ROUTES` 的 24 条 + `/icon/` 前缀一条不漏地列全，且不许写路由表里没有的（死路由）。管的是与 `CON-004`（项目地图 §3）**平行的第二份文档** —— 2026-11-20 实测它缺 `/log.js` `/reload.gif` `/dbg.gif` `/iconbuild.gif` `/icons.gif` 五条，排障时照它查「谁调这条接口」会查不到 |
| CON-022 | **summon 命令表四处对齐**：`$SUMMON_CMDS`（真相）↔ `components.md` 的「**文件命令**」半句 ↔ `项目地图 §6.1` 速查表（这两处双向：漏了/多写都报）↔ `项目地图 §5` 的 `summon.cmd` 数据文件行（那一列允许 `<路径>` 占位，只要求命令名被提到）。另断言表里每个 `fn:` 都能在 `DesktopPage.ahk` 里找到同名函数定义（改名后留下死引用）。2026-11-21 实测 §5 少了 `rescan` / `rollback` / `snaptest` 三条（11-14 才加的快照回滚与重扫），照着它排障的人会以为抽屉没这两个入口 |
| CON-023 | **summon 前缀命令：`prefix` 字段与 `SummonTick` 匹配逻辑一致**。三组断言：①静态形状 —— `SummonTick` 必须仍是「先精确（`SUMMON_CMDS.Has(cmd)`）再只对 `prefix:true` 走前缀」，`if !e.prefix` 后必须紧接 `continue`，前缀比较与取参仍是 `SubStr(cmd,1,StrLen(name))` / `SubStr(cmd,StrLen(name)+1)`；②表自洽 —— `prefix:true` 的名字必须以 `=` 结尾（否则任何以它开头的输入都被吞），`prefix:false` 的不许以 `=` 结尾（否则参数永远进不来），两两不许互为前缀（否则结果依赖声明顺序）；③可达性模拟 —— 按真实顺序跑一遍，12 条命令的样本必须各自唯一命中自己。2026-11-22 新增：这个字段此前没人盯，把 `log=` 改成 `prefix:false` 会让 `log=200` 永久不可达，而 `SummonTick` 对未知命令静默忽略、日志干净，表现成「写了 `summon.cmd` 没反应」 |
| CON-024 | **架构图自检**：三张 HTML（`E:\DSHWORK\pkg\`，仓库外、无版本控制）必须①以 `</html>` 结尾、`div/section/table/svg/tr/td/g` 开闭相等、没有半截闭合标签（`</tr` 少个 `>` 浏览器能容忍、肉眼看不出来，2026-11-26 真踩过）；②整体图必须把 `$script:ROUTES` 里带 `.gif/.js` 尾巴的 23 条路由**一条不漏、也不许多画**（按 token 集合相等判，不按「子串出现过」—— 旧判据下图上写了 `/state.js`，`/state` 这条就永远算「有」）；不带尾巴的 `/state` 与 `/icon/` 前缀按子串判；③图里出现的路由不许是代码中不存在的（照着幻影路由排障会查空）；④图里点名的 `.ps1/.ahk/.vbs` 必须真实存在；⑤角标带「依据 dev 分支 `<code>哈希</code>` + 日期」。目录不在就 `skip`（架构图只在本机发布包目录）。目录可用 `DSH_PKG` 覆盖，便于在沙箱里做负向验证 |
| CON-025 | **用例条数与文档对齐（含根目录入口文档）**：`docs\项目地图.md` 的 §0 阅读路径与 §4.1 模块表长期写着「101 条用例」，而实际已经 106 条 —— 每轮都在 `tests\README.md` 与日志里改数字，偏偏漏了这份「全局索引」，而「验这套还好着吗」正是从那里点进去跑的。判据：实际条数（cases 目录里 `^Test-Case` 的唯一编号，顺带查重号）= README 的「合计 N 条」= 项目地图 §0/§4.1 两处「N 条用例」，且每个编号在 README 的清单里都有一行（新增用例忘了写文档也会红）。§9 变更记录里「53 条用例」是当时的实况，不参与比对（2026-12-03）。**2026-12-17 扩面**：根目录 `README.md` 与 `改造指南.md` 里的「N 条用例」也纳入比对（两份长期写着 54 条，实际 123 条） |
| CON-026 | **数据文件表的写者列与代码对得上**：§5 的「写者」列是排障起点（「这个文件是谁写的」），却是手写软事实 —— 脚本改名、写者换代都不会有人发现，照着一份过期的表去 grep 等于白查（`CON-021` 修的是同一类事的另一半）。判据只咬「明确点名了某个 `.ps1/.ahk/.vbs`」的行：文件必须真实存在，且它的**代码**里（剥掉注释行；`.vbs` 按 UTF-16 读）必须真的出现这一行第一列的第一个数据文件名 —— 只按全文找会被注释骗过（`hwmon.ps1` 的注释就写着「与 `wxmon.hb` 同一套」，2026-12-04 首版判据就是这么把错配判成对的）。实测 11 处写者全部对得上；写者写成「代理 / AHK / 三端 / 各脚本 / 生成物」的 25 行不参与比对（那要读实现才知道，属人判） |
| CON-027 | **入口文档的软事实与代码对得上（轮询节奏 / 路由表驱动 / todo 字段）**：`改造指南.md` 与 `项目地图.md` 里的毫秒数、函数名、数据结构是手写软事实 —— 改代码不会让它们跟着变（§8-43 的用例条数停在 54、§8-64 的 80ms / `{t,on}` / `CreateDrawer()` / `switch` 分发都是这么烂掉的）。判据只咬「能从代码里算出唯一正确答案」的几条：①壁纸轮询节奏 —— `dsh.js` 的 `after(40, scrollPoll)` / `every(1200, poll)` / `every(1500, dockPoll)` 与 `media.js` 的 `schedule(1500)`（取 `jsonp('/media.js'` 之后那段里的那个值）↔ `项目地图` §3.1 四行的「每 Ns / Nms」、`改造指南` §3 的 `scrollPoll()` 行与 §6 的「稳态请求」行；②代理路由是表驱动 —— 源码必须有 `$script:ROUTES = @{` 与 `$script:ROUTES_PREFIX = @(`，`改造指南` §4.1 必须提 `$script:ROUTES`、不许再出现 `if ($path -eq` 与「所有路由在一个 `switch` 里」；③`todo-data.js` 的条目字段是 `{t, d}`（代理生成处有 `', d: `）—— `改造指南` §2.3 不许再写 `{t,on}`。三变异（改造指南回退 80ms + `if ($path -eq` + `{t,on}` / `dsh.js` 40→80 / 项目地图 dock 1.5s→2s）全精确报红（2026-12-25） |
| CON-028 | **实现手册（§1–§8 现状章节）的软事实与代码对得上**：项目地图 §7.2 矩阵把 `实现手册.md` 的 §3.1 / §4.1 / §4.2 / §4.4 列为「改代码必须同步」的现状章节，但它们和 `改造指南` 一样是手写软事实 —— 实际已漂了 15 处：§3.1 写 `dsh.js` 400 行（实际 808）、`todo.js`「每 3 秒比对 mtime」（实际 `setInterval(reloadFile, 10000)` = 10 秒）、缺 `api.js` / `audit.js` / `port.js` / `audio-host.js` 四行；§3.3 与 §4.4 的 `/state.js` 字段还带 2026-11-11 已删的 `reload`、漏 `drawerUp`；§3.3 的 `/scroll.js` 还写 80ms（实际 40ms）；§4.1 写根本不存在的 `CreateDrawer()`、行数 2100（实际约 4200）、`EnsureOverlay` 说成「毛玻璃/亚克力备选」；§4.2 的 `items.tsv`（3 列→4 列）/ `dock.txt`（tab→竖线）/ `todo.txt`（`<完成:0/1>`→`x ` 前缀）三种格式全错；§4.4 路由表漏 `/iconbuild.gif` `/icons.gif` `/audit.gif`；§7 还写 `dsh-agent.log`「256KB 自动清空」（实际轮转 `.1`）。判据只咬能从代码算出唯一答案的几项：§4.4 路由表 ↔ `$script:ROUTES` 双向、§3.3 字段集合 = `Write-Js` 实际字段、`/scroll.js` 节奏 = `after(N, scrollPoll)`、`EnsureWindow` 存在且无 `CreateDrawer`、`DesktopPage.ahk` / `dsh.js` 行数偏差 ≤10%、§3.1 四个脚本行 + `todo.js` 间隔 = `setInterval(reloadFile, N)`、§4.2 三种格式（`\t` 计数 / `|<名称>|` / `x 开头`）、§7 轮转 `.1`；§9 起是历史记录不参与比对。`CON-025` 同步加固：用例编号必须独占 `| XXX-000 |` 一行（12-25 把 CON-026/027 拼进了同一行，旧写法照样命中）（2026-12-26） |
| CON-029 | **使用手册 / 部署指南的软事实与代码对得上**：`docs\使用手册.md` 与 `给DSH的部署指南.md` 同样是手写软事实（§8-43 / §8-64 / §8-65 同族）—— 部署指南 §6 路由一览漏了 `/log.js` `/reload.gif` `/dbg.gif` `/iconbuild.gif` `/icons.gif` `/audit.gif`（且没提 `/state` 别名、`/dock.gif?op=add`）；§2 包内结构漏了 `api.js` / `audit.js` / `port.js` / `agent-config.ps1` / `wheel-bridge.ps1`；§7 还教人改 `dsh-agent.ps1` 的 `param([int]$Port)`（端口唯一源是 `agent-config.ps1` 的 `$AgentPort`）、还写「抽屉每 5 秒自动重装钩子」（2026-11 起不再周期重装）；§0/§4.2 抽屉方向与触发带写反、§5 把 `hidden.dat` 写反成「被收进抽屉」；使用手册 §十一 顶栏按钮名与 `BAR_BTNS` 的 `bls` 不一致（实际「原始桌面」「重新扫描」），审计示例写 `launch dir` / `media toggle`（实际 `launch.new` / `media.toggle`），§十三 把启动抽屉按钮说成看 DSH 在线。判据只咬能从代码算出唯一答案的几条：①部署指南 §6 路由 ↔ `$script:ROUTES` 双向（`/state` 按非 `.js` 匹配）；②§2 包内结构必须点名 `wallpaper\*.js`（除 `*-data.js`）与 `drawer\*.ps1` 的全部实际文件（新增脚本忘了写会红）；③端口源指向 `agent-config.ps1` / `$AgentPort` 且不许再出现 `param([int]$Port)`；④AHK 里没有 `SetTimer(RearmHooks ...)` 且指南不再写「每 5 秒自动重装钩子」；⑤使用手册 §十一 覆盖 `bls` 四个标签且不许留旧名；⑥审计事件 `launch.new` / `media.toggle` 与 AHK / `media.js` 一致；⑦余额缓存 `Cache-Get 'bal' 300000` ↔ 使用手册「约 5 分钟刷新一次」；⑧部署指南不许再写「从屏幕底部滑出」「右下角」「被收进抽屉的桌面图标路径列表」。七变异（路由 / 文件清单 / 端口 / 钩子 / 按钮名 / 审计事件 / hidden.dat）全部精确报红（2026-12-27） |
| CON-030 | **快捷启动栏加项按 `items.tsv` 第 2 列（路径）查图标**：`dock-add-host.ps1`（点「＋」的常驻宿主）与备用单次版 `dock-add.ps1` 原先都用 `$_.StartsWith($f + "`t")` 去 `items.tsv` 里找图标 —— 拿「路径 + TAB」比**第一列**，而 `items.tsv` 是 `名称<TAB>路径<TAB>图标PNG<TAB>类型`，永远匹配不上：①每加一项都白跑一次 `Build-IconCache.ps1 -AddPath`（`Add-Type` 编译几秒，卡住宿主循环）；②新加项图标恒为空 → `dock.txt` 第三列空 → 壁纸快捷启动格只画「·」。判据：两脚本都不许再出现 `StartsWith($f + "`t")`，必须有 `Find-ItemIcon([string]$path)` 且函数体按 `$cols[1] -eq $path` 比对、从第 3 列取 `GetFileName($cols[2])`；函数级活体五形态（临时 `items.tsv`：命中 / 路径大小写不同 / 文件夹 / 查不到返回 `$null` / 有行但图标列为空返回空串）。三变异（宿主回退旧版 / 改 `-ceq` 区分大小写 / 只回退 `dock-add.ps1`）全部精确报红（2026-12-28） |


### 30-security · 安全风险（8 条）
| 编号 | 查什么 |
|---|---|
| SEC-001 | `/icon/` 挡住 4 种路径穿越写法 |
| SEC-002 | 未知路由只回 `{"ok":false}`，不泄露堆栈/路径 |
| SEC-003 | `/audit.gif` 不能被 `%0A` 注入伪造日志行 |
| SEC-004 | `/launchpath.gif` 有无来源校验（无 = 本机任意进程可拉起任意 exe） |
| SEC-005 | CSP 是否收敛 `script-src` |
| SEC-006 | 代理只监听 `127.0.0.1`（不是 `+` / `0.0.0.0`） |
| SEC-007 | 4 份日志里没有 `sk-` 密钥明文 |
| SEC-008 | 待办正文换行不能注入多行 —— 用**隔离实例**验（临时目录 + 独立端口 + 独立 `LOCALAPPDATA`），不写真实 `todo.txt`，因此 Safe 模式也会跑 |

### 40-runtime · 运行时健康（18 条）
| 编号 | 查什么 |
|---|---|
| RUN-001 | 抽屉 / 代理 / 看门狗 / Lively 存活，且抽屉只有 1 个实例 |
| RUN-002 | `drawer.pid` 等 pid 文件与实际进程一致 |
| RUN-003 | 心跳 ≤45s **且空闲也前进**（历史事故：只在有请求时刷 → 被看门狗误杀）；采样最多 3 次 × 800ms，三次都不动才红（单次 1.3s 会因整机瞬时抢占假红，2026-11-07 实测一次） |
| RUN-004 | 4 个数据接口 200 且 **<200ms**（单线程代理的连坐红线） |
| RUN-005 | `/state.js` 9 个字段齐全（含 `sig/err/dbg`；`reload` 已于 2026-11-11 收敛到 `/scroll.js`，不再要求） |
| RUN-006 | `state.lines` 是可渲染字符串数组（防空 `System.Object[]`） |
| RUN-007 | `/state.js` 连测 5 次无抖动 |
| RUN-008 | `/media.js` 8 个字段齐全 |
| RUN-009 | `/dock.js` 项数 ≤6、`__DOCK_BUSY` 存在 |
| RUN-010 | `OPTIONS` 回 204、`.js` 的 `Content-Type` 是 `application/javascript` |
| RUN-011 | **抽屉文件通道可达**：写 `summon.cmd=diag`，验证 400ms 内被消费且 `wheel.log` 落了 `diag:` 快照（唯一能验到 AHK 主循环的手段） |
| RUN-012 | **滚轮桥热跟随**：`wheel-bridge.log` 末条 `beat` 必须有 `follows=`（没有 = 桥还在跑旧脚本，旧版不会跟随抽屉重启），且 `beat target=` 要等于 `wheel-bridge.hwnd` 内容。只读文件、不碰钩子。**过渡窗口不算故障**：beat 是 60 秒一行、follow 是 5 秒一次 tick，抽屉刚重启时「最后一次 beat 之后已经有 `target: follow hwnd=<当前目标>` 行」直接判过（2026-11-09 修：旧判据只看 30 秒窗口，重启后 30~60 秒那段会直接抛红）；hwnd 文件比日志新且不到 30 秒时降级 `warn` |
| RUN-013 | **`/log.js` 会话正文通道**：`window.__DSH_LOG="…"` 前缀、≤60000 字符（超了单线程代理会排队）、`Content-Type` 是 `application/javascript`；日志为空时 `sig` 尚未生成属正常 |
| RUN-014 | **`wxmon.hb` 心跳新鲜**：pid 只能证明进程还在，「进程在、循环不动」这台机器上真发生过两次（2026-11-24 冻 12 小时、11-25 睡眠后延迟两分半）。判据 = 心跳文件存在、内容是 `ts=<epoch毫秒>`、不晚于当前时间 120s 以上、mtime 距今 ≤900s（3 个周期）；机器恢复通电不足 900s 时只报数值不判红 |
| RUN-015 | **`hwmon.hb` 心跳新鲜**：与 `RUN-014` 同构（2026-11-26 加）。`hwmon` 每 2 秒写一次 `hw-data.js`，卡住时硬件面板只是冻在最后一帧、pid 判活看不出来；判据 = 心跳文件存在、内容 `ts=<epoch毫秒>`、mtime 距今 ≤180s（2s × 90 轮，与 `ensure-all` 采样段的阈值一致），机器恢复通电不足 180s 时只报数不判红 |
| RUN-016 | **启动路径唯一**：本系统的进程不许被 `install.ps1` 之外的第二条自启路径拉起。三组取证：①`HKCU/HKLM/HKLM32` 的 `Run` 键里有没有值指向 `DesktopPage.ahk` / `DesktopPage\AutoHotkey64.exe` / `SessionGuard.exe`（本机实测三条遗留项，抽屉的父进程直接是 `explorer.exe`）；②启动文件夹里有没有 `.vbs/.cmd/.bat/.ps1` 调用 `start-all.vbs`（本机 `DesktopPage.vbs` 每次登录把整条链再跑一遍）；③`start-all.log` 里开机后 10 分钟内是否出现两轮 `start: appDir=`。命中只报 `warn`（删自启项属「改用户自启配置」，按铁律需人确认），挂 §8-46（2026-12-06） |
| RUN-017 | **兜底巡检自己在转吗**：整条自愈链只有一个定时驱动（计划任务 `DesktopPage Ensure` 每 2 分钟跑 `ensure-all.vbs`，抽屉/代理/看门狗/两个采样/滚轮桥/dock 宿主/守卫全靠它补），它既没有心跳、也只在「动手」时才写一行日志，而 `verify.ps1` 的任务段只看「存在且已启用」。判据分两半：①装机侧 —— `install.ps1` 建完任务后必须 `Set-ScheduledTask` 归一调度（`-AllowStartIfOnBatteries` / `-StartWhenAvailable`），否则 `schtasks /create` 的默认「只在交流电下启动」会让笔记本一拔电就整链静默停摆（本机 2026-12-08 实测 `DisallowStartIfOnBatteries=True` / `StartWhenAvailable=False`，对照 `DesktopPage Autostart` 三个值全反）；②运行侧 —— 本机任务的 `LastRunTime` 距今 ≤900s（这段若比机器清醒时长还长只记 info，睡眠不算停摆）、`LastTaskResult` ∈ {0, 267009}、`DisallowStartIfOnBatteries` 必须为假。命中只报 `warn`（挂 §8-48） |
| RUN-018 | **登录启动链本身起得来吗**：`DesktopPage Autostart` 是整条链唯一的入口，它被禁用 / 触发器被关 / 动作指向的文件没了（仓库或安装目录搬过家）/ 调度退回「只在交流电下启动」，登录后屏幕上什么都不会变，而 `verify.ps1` 只报「已注册（Ready）」—— 与 `RUN-017` 同族，坏在入口而不是驱动者。判据：两个任务逐个查 `State` 不是 `Disabled`、动作参数里的 `.vbs` 落地文件必须存在（本机两处不对称：`Autostart` 带引号、`Ensure` 不带，正则要两种都认）、`DisallowStartIfOnBatteries` / `StopIfGoingOnBatteries` 为假、至少一个启用的触发器、`Autostart` 的 `LastTaskResult` ∈ {0, 267009, 267011}。命中只报 `warn`（挂 §8-48，2026-12-09） |

### 50-resilience · 健壮性与容量（39 条）
| 编号 | 查什么 |
|---|---|
| RES-001 | `wheel.log` / `dsh-run.log` **有 256KB 轮转**（查写入方代码里的阈值 + `FileMove`/`Move-Item` 改名，不只看尺寸）+ 未超 1MB |
| RES-002 | 有上限的 5 份日志未超限（2026-11-29 加 `dock-add-host.log`） |
| RES-003 | 安装目录 `.bak` 堆积情况（`layout.bak`/`hidden.bak` 是 `--selftest` 的功能文件，不算堆积） |
| RES-004 | `launch-queue.txt` 无残留（有残留=点了图标没反应） |
| RES-005 | 数据落盘用 tmp + 原子覆盖（hw / wx / 代理侧 todo、todo-data、dock 六处，**外加 `dock-add-host.ps1` 的 `dock.txt` / `dock-add.state`**）。宿主那侧 2026-11-28 才补：它原来 `WriteAllLines` 直写，而 `dock.txt` 每次 `/dock.js` 都被读、`/launchpath.gif` 的白名单也读它 —— 静态四条（有 `Write-Atomic`、里面是 `Move-Item -Force`、不再 `WriteAllLines($dock)`、不再 `WriteAllText($state)`）+ 活体（把 `Write-Atomic` 取出来在临时目录真跑：内容换掉、不留 `.tmp`、目标不存在时也建得出来）。**2026-12-20 再补**：`wxmon.ps1` 的 `Save-Loc` 写 `wx-loc.json`（天气城市缓存）原来是 `WriteAllText` 直写 —— 先截成 0 字节再补齐，撞上 `Load-Loc` 读到空/半截就当没缓存、退回 IP 重解析；判据加静态两条（`Move-Item … $locFile … -Force` 存在、不许再 `WriteAllText($locFile`）+ 活体（把 `Save-Loc` 取出来在临时目录真跑：写得进、读得回、不留 `.tmp`）。**2026-12-22 再补**：`Build-IconCache.ps1` 全量模式的 `items.tsv` 整份重写（原 `WriteAllLines` 直写）与备用单次版 `dock-add.ps1` 写 `dock.txt`（原 `WriteAllLines` 直写）都改成 tmp + `Move-Item -Force`；静态四条（两处都不许直写、必须 tmp + Move-Item -Force）—— `-AddPath` 仍是单行追加、不截断整个文件，不在原子整份重写之列。**2026-12-24 再补**：`/reload.gif` 的热重载令牌 `page-reload.txt`（原 `WriteAllText` 直写）、代理 `agent-port.txt` 与 `media-pos.json`（原直写）、`install.ps1` 的 `agent-port.txt` / `port.js`（原直写）四处都改 tmp + `Move-Item -Force`；静态 9 条 + `Invoke-ReloadGif` 活体（临时目录真跑两次：令牌是数字、不留 `.tmp`、记 `reload: token written`、覆盖旧令牌成立） |
| RES-006 | `panel-rect.txt` 是 4 个 0..10000 的整数 |
| RES-007 | 看门狗没有「还在发生」的重启风暴：①**`restart FAILED` 只报仍然失败的**——最近 60 分钟内失败过，或最后一次动手失败之后没有成功重启；几小时前排掉的历史失败写成 detail 不报红（机器满载时冷启动十几秒，看门狗会正常记一条 FAILED，下一轮就好了）；②「10 分钟内 ≥3 次」的风暴按**风暴窗口的最后一次**（`$burstEnd`，不是全局最后一次重启）算是否还在发生 —— 一次合法的单发自愈不该把几小时前的旧风暴重新标成"仍在发生"（2026-11-15 修） |
| RES-008 | `start-all.log` **最近一轮**走到 `done`、无 `STILL DOWN`。按 `start: appDir=` 切轮次，不拿末尾 N 行一刀切（一轮只写 4~6 行，40 行窗口里能躺 8 轮，一次失败会连着红七八轮）；最新一轮若还在跑（无 `done` 且 ≤120 秒）先跳过、判上一轮；**没 `done` 又超过 120 秒 = 卡住了**（2026-11-05 `start-all.vbs` 漏 `Dim`，wscript 弹不可见模态框，日志停在中途、计划任务一直 `Running`，旧判据只会报 `STILL DOWN` 或干脆看不出来） |
| RES-009 | `hw-data.js` ≤15s、`wx-data.js` ≤330s 在更新。**过期不必然是故障**：机器刚从睡眠恢复（事件 `Power-Troubleshooter 1` / `Kernel-Power 107`）不足 900s、或采样进程刚启动时降 `warn` 并写清原因（睡眠会冻结 `Start-Sleep` 的计时，2026-11-25 首跑就是这么假红 43853s）；机器醒满 900s 仍过期才判红。宽限期固定在 900s（= `ensure-all` 判 wxmon 假死的阈值），不按年龄放开 |
| RES-010 | `scroll.dat` 有上限：写入方超 64KB 截断（`$script:SCROLL_MAX`）、读取方超 1MB 兜底；否则消费方一停就只增不减，而 `Take-Scroll` 是整份 `ReadAllText`，会拖死单线程代理 |
| RES-011 | **启动队列「删掉才算消费」**：`agent-watch.ps1`（1s 一轮）与 `ensure-all.ps1`（2min 一轮）消费 `launch-queue.txt` 时不许再用 `Remove-Item -Force -ErrorAction SilentlyContinue`（两处的错误偏好都是静默，删失败不抛也不记 → 队列留着 → 下一次 tick 把同一批路径**再启动一遍**）；必须有 `File::Delete` + `Test-Path` 复核 + `$consumed` 闸，且启动循环在闸内（2026-11-08 修） |
| RES-012 | **信标落盘也原子替换**：`Invoke-RectGif` / `Invoke-SummonGif` 必须 tmp + `Move-Item -Force` 覆盖 `panel-rect.txt` / `summon.cmd`。AHK 每 400ms 读这两个文件，而 `SummonTick` **读完无论读成什么都会删文件** —— 直写时「存在但为空」的那一瞬就等于命令被静默吞掉；另带一条活体并发探针（连打 `/rect.gif` 的幂等值 30 轮 × 每轮读 6 次，读到空/字段不足 4 个即失败） |
| RES-013 | **滚轮意图「读到≠取走」**：`Take-Scroll` 不许「读完就 `File::Delete`、删没删掉不管」，必须有 `$cleared` 闸（删 → `Test-Path` 复核 → 截空复核 → 都不成就这一轮返回 0）。删除失败时（写方持有句柄 / 杀软）旧写法会把同一批意图 40ms 后再交付一次 = 滚一格跳两格。**活体是把 `Take-Scroll` 单独取出来在临时目录里跑**（不碰真实 `scroll.dat`、不占端口）：正常路径取走 4 → 占住句柄后两轮都必须是 0 → 放开后恰好交付一次 5 |
| RES-014 | **文件召唤「删掉才算消费」**（AHK 侧）：`SummonTick` 必须在 `FileDelete(SUMMON_FILE)` 之后、派发之前有一道「文件还在就 `return`」。旧写法删失败也照样派发 → 同一条命令每 400ms 重放（`foldertest=` 反复弹窗、`log=N` 反复导出）。判据只认「FileDelete 之后紧跟 FileExist→return」——函数头的 `if !FileExist(SUMMON_FILE) return` 和 `if (cmd = "") return` 都会让弱判据永远为绿；活体走文件通道写一条 `diag` 证明没把正常命令挡掉 |
| RES-015 | **审计轮转判据要对齐真实尺寸**：`audit.log` 是 `[AHK ]`/`[API ]`/`[WEB ]` 三端共写（实测 2331 行里 1999 行来自抽屉 ≈ 90%），只累加「自己写进去的字节」会与真实尺寸脱钩 —— 偏小则代理那段轮转形同虚设，偏大则在别人刚轮转完时「提前轮转」一个小文件、把上一份真历史 `audit.log.1` 覆盖掉。要求代理侧 `Write-Audit` 每 32 条回到 `FileInfo.Length`，AHK 侧 `AuditLog` 的 `Mod(AUDIT_WRITES, 32)` + `FileGetSize` 不许被删；活体：把 `Write-Audit` 取到临时目录、造「计数器 1KB / 真实 2.2MB」，补一条写入必须当场轮转（2026-11-10 修） |
| RES-016 | **轮转是两步，改名失败不许截空**：老写法 `Move-Item … -ErrorAction SilentlyContinue` 之后无条件 `WriteAllText($log,'')` —— 改名失败（AHK 正持有句柄追加 / 有人开着 `audit.log.1` / 上一轮 dsh 的 `>>` 占着 `dsh-run.log`）时整份历史被抹成 0 字节，而 `.1` 还是上一代内容，**历史与它唯一的备份一起没了**，且哪儿都不报错。要求 `audit.log` 与 `dsh-run.log` 两处都「改名成功才许截空」，失败要把计数器拉回真实尺寸并写一行 `dsh-agent.log`；静态只看代码（剥注释，注释里引用了旧写法）；活体：`.1` 被只读句柄占住时 2.68MB 原样留着，放开句柄再写一条必须当场轮转（2026-11-11 修） |
| RES-017 | **审计轮转互斥**：`audit.log` 的 AHK 与代理两个轮转者必须共用 `Global\DesktopPage_audit` 命名互斥体，`WaitForSingleObject` / `WaitOne(250)` 抢到锁后**复检真实尺寸**再改名；抢不到就跳过本轮。否则两端同时越过 2MB 时，后一个会把 `.1` 覆盖成刚建的小文件，前一个 2MB 历史丢失（2026-11-11 修） |
| RES-018 | **AHK 滚动写入有 64KB 上限；桥日志改名成功才截空**：`AgentScroll` 追加前必须 `FileGetSize(SCROLL_FILE) > 65536` 先截空（读取方 1MB 兜底是第二道，不是唯一一道）；`wheel-bridge.ps1` 的 `Log()` 不许再 `File.Copy` + 截空，必须 `File.Replace` / `File.Move` 成功后才 `WriteAllText(empty)`（2026-11-11 修） |
| RES-019 | **代理重启只有一个动手者**：`agent-watch.ps1`（5s 一轮）与 `ensure-all.ps1`（2min 一轮）原来都会 `taskkill` + 重新拉起代理，2026-11-14 21:39~22:06 两者交替动手把重启打成了风暴（`watch: restart FAILED` 与 `ensure: agent restart FAILED` 混着出现）。现在唯一权威是看门狗：`ensure-all.ps1` 只在 `-not (ProcAlive $agentPid)`（进程根本不在）时补起一个并记 `ensure: agent missing … started`，「在但不健康」只记 `ensure: agent alive but unhealthy …, left to watch`、**不许再 `taskkill`**；静态同时咬住看门狗仍保留 `taskkill.exe /PID $pid2` 与 `watch: restart ` 结论行，防止收敛过头变成两边都不动手（2026-11-15 收敛） |
| RES-020 | **采样进程看护（`ensure-all` 3b 段）**：表驱动管两个采样进程（2026-11-26 从「只管 wxmon」扩到 `wxmon` + `hwmon`）。静态咬住「`wxmon` 阈值 900s（300s×3）/ `hwmon` 阈值 180s（2s×90）」「两个心跳文件都要看」「卡死留痕」「复核后心跳前进就放走」；再在沙箱里用桩函数跑三形态 —— 两个 pid 都缺失时各补起一次、只有 `wxmon` 心跳 2000s 前时只重拉它（`hwmon` 心跳新鲜不许被杀）、两个都新鲜时**零动作**（段里的 `taskkill` 打的是真实探测过不存在的 pid）。这条段 2026-11-24 加上时只有手测证据。**2026-11-29 再补三条**：`verify.ps1` 的采样自检里两个阈值必须与 `ensure-all` 逐字一致（180 / 900 —— 同一常量写两处是本仓库的老病，改一处忘另一处会让自检按旧阈值放过真卡死），且它必须看心跳文件（只判 pid 会放过「进程在但不动」）**；2026-12-19 扩面**：复核判据改成直接比心跳文件 `mtime`（`LastWriteTimeUtc -gt $spMtime`），不许拿两次算出来的年龄相减（系统时钟回拨 5.2 秒会把真卡死当成 `refreshed` 放走）；沙箱三形态 → 五形态（新增「时钟回拨 + 文件没动 → 必须判卡死」「mtime 真前进 → `refreshed` 零重拉」） |
| RES-021 | **睡眠恢复后采样不拖延**：`wxmon` 主循环不许再 `Start-Sleep -Seconds $Interval`（系统睡眠会冻结它，醒来后仍要睡完剩余时间），必须按墙钟算 `$deadline = (Get-Date).AddSeconds($Interval)` 并 5 秒粒度轮询、睡过头记 `wake gap`；**「开工之后才睡着」那一轮也要留痕**：每轮开头记 `$roundT0`、收尾算 `$roundSpan`，超过 120 秒（正常一轮最长约 40 秒）记 `round span …` —— 那种形态下 `$roundEnd` 被写成醒来后的时刻，`wake gap` 永远写不出来；`hwmon`（2s 一轮）不许跟着改 |
| RES-022 | **代理看护的行为级护栏（`ensure-all` 代理段）**：`RES-019` 只做静态文本断言，能在 `elseif (-not (AgentHealthy))` 分支里塞一句 `StartHidden` 而不被它发现（文本上仍然没有 `taskkill`、`left to watch` 也还在），行为却变回「每 2 分钟拉起一个新代理」。这条把代理段取到沙箱、用桩函数跑三形态：pid 不在 → 恰好补起一次；pid 在但不健康 → 只记 `left to watch`、**不许拉也不许杀**；pid 在且健康 → 一个动作一行日志都不许有 |
| RES-023 | **快捷启动栏宿主有看护（`ensure-all` 4b 段）**：`dock-add-host.ps1` 原来只在登录时被拉起一次、之后没人管，挂了的表现是「点＋没反应」（代理只写 `dock-add.trigger`），而那条 trigger 会一直留着、下次登录自己弹框。要求和 `dock-add-host.ps1` 里新建互斥体时用的名字**逐字一致**（错一个字符就变成每 2 分钟拉一个立刻退出的进程，而日志看起来很像是它在自愈），只按互斥体判活（扫命令行会被探针命令误匹配）；**三处**（宿主 / `ensure-all` / `verify.ps1`）的互斥体名必须逐字一致 —— 只改前两处、漏了自检，自检就永远报「宿主没在跑」（那是 info，不挡退出码，慢慢就没人信了）；沙箱两形态：互斥体在 → 零动作、不在 → 恰好拉起一次。**2026-11-29 补 6 条**（宿主自己写日志）：日志必须落在安装目录的 `dock-add-host.log`、必须有 `Log()` 函数、`Add-Type` 失败与启动成功都要留痕（前者是「起来就退」最常见的一种，缺它就只看到 `ensure-all` 每 2 分钟拉一次）、超 256KB 必须**改名成 `.1`** 而不是截空（截空会把唯一的历史抹掉） |
| RES-024 | **采样写盘失败要留痕（心跳新鲜 ≠ 数据写进去了）**：两个采样脚本的写盘分支原来都是 `try { … } catch { }` —— 壁纸目录被换掉 / 权限变了 / 文件被占住时异常被吞掉，而心跳照旧每轮刷新，于是 `ensure-all` 判「它在转」、`verify.ps1` 判「心跳新鲜」、`RUN-014/15` 全绿，面板却冻在最后一帧（只有 `RES-009` 会报，而它还可能被「机器刚睡醒」的宽限解释成 warn）。三段判据：①静态 —— 两个脚本必须把写盘失败写进自己的日志（`hwmon.log` / `wxmon.log`，含 `write failed` 与 `write ok (recovered`）、`Move-Item` 必须带 `-ErrorAction Stop`（本仓库常驻脚本的 `$ErrorActionPreference` 都是 `SilentlyContinue`，不加它函数会把失败当成成功）、换壁纸目录要留 `dir:`、启动要留 `start pid=… dir=…`；②静态 —— `verify.ps1` 在心跳之外必须再看壁纸目录里那份数据文件的 mtime（心跳只说循环在转，不说数据写进去了）；③活体 —— 把 `hwmon.ps1` 拷进沙箱（互斥体加 `_SANDBOX`、`LOCALAPPDATA` 指沙箱、目录复核间隔 1 秒），先用同名目录挡住 `hw-data.tmp` → 必须写失败 + 留痕 + 心跳照旧；移开障碍 → 必须自己恢复；把沙箱壁纸目录搬走 → 必须自己跟到含 `dsh.js` 的新目录（2026-11-30） |
| RES-025 | **天气取数失败要留痕（源挂了不许只剩一个不动的 `upd`）**：`wxmon.ps1` 的失败分支只把上次正文重写一遍并刷新 `ts`，姿势本身是对的（壁纸不会卡在旧值上），但它**一行日志都不写** —— 天气源挂三个小时，`wx-data.js` 的 mtime 每 300s 照旧前进，于是 `RES-009`、`verify.ps1` 的数据文件新鲜度、`wxmon.hb` 心跳全绿，屏幕上只有一个不再变化的 `upd`（与 11-24「进程活着但不动」、11-30「心跳新鲜但没写盘」同一族）。判据：①静态 —— 必须有 `weather: fetch failed` / `weather: recovered after` / `$weatherFailN++` / 限流（`TotalMinutes -ge N`），且这些日志必须在 `catch` 分支里（只在注释里写不算）；②活体 —— 把脚本拷进沙箱（互斥体加 `_SBX`、`LOCALAPPDATA` 与 `DSH_WALLPAPER` 指沙箱、**所有外网主机换成 `127.0.0.1:9`**），种一份 `wx-data.js`：必须留下失败日志、几秒内多轮只记 1 行（限流）、上次正文（`city` / `temp`）原样保留且 `ts` 前进（2026-12-01） |
| RES-026 | **采样进程刚起时不许误报「心跳不存在」**：`wxmon` 启动要先定位（系统定位 8s + 反查 6s/8s + IP 三家，全失手 40 秒以上），而心跳原来只写在循环末尾 —— 这段窗口里 `verify.ps1` 判 `[FAIL] wxmon 不健康（心跳文件不存在）—— 自愈也没成功`（实测 2026-12-02 02:12，进程完全正常）；同时 `ensure-all` 的 `$spAge=-1` 让两个分支都不进（真卡死在首次定位里反而没人管）。判据：①静态 —— `Write-WxHb` 必须在**pid 落盘之后、`Resolve-Loc` 之前**被调用一次，且循环里还要继续刷（`Write-WxHb` ≥ 3 处）；`verify.ps1` 要认「刚起」（看 `StartTime`）且宽限有上界（300 秒），且该分支必须排在判 FAIL 之前；②活体 —— 沙箱里把 `Resolve-Loc` 换成 `Start-Sleep 25` 模拟慢启动，心跳必须 8 秒内出现；③活体 —— `verify.ps1 -InstallDir` 指向假安装目录：「pid 在、没有心跳」且进程刚起 → 只记 info；换成存在 600 秒以上的进程 → 仍然 FAIL（2026-12-02） |
| RES-027 | **常驻日志按「改名」轮转，不原地截空**：`dsh-agent.log` / `agent-watch.log` / `ensure-all.log` 原来超 256KB 时是 `WriteAllText('')` 原地清空（而同系统的 `wheel.log` / `audit.log` / `hwmon.log` / `wxmon.log` / `dock-add-host.log` 早就都是改名成 `.1`）。实测代价：代理进程从 11-26 14:31 连续跑到 12-04（7.5 天），`dsh-agent.log` 里却只剩 12-03 22:15 起的 3.8 小时（97KB / 1269 行）—— 每约 10 小时被静默抹一次且不留 `.1`，「昨晚三点它为什么重启」已经无从查起。判据：①静态 —— 三处都必须有 `Move-Item … '.1' -Force -ErrorAction Stop`，且剥掉注释后不许再出现 `WriteAllText(<日志变量>, '')`；②活体（函数级，三份各跑一遍）—— 300KB 老日志 + 写一条 → 老内容进 `.1`、主文件只留新那一行；占住 `.1`（只读句柄）→ 改名失败但历史必须原样留着（不许截空）；放开句柄再写 → 必须当场轮转（说明失败后会重试，不是永久哑火）（2026-12-04） |
| RES-028 | **采样进程刚起时不许把「上一次开机留下的心跳」当卡死**：`ensure-all` 的采样段只看 `$spAge > maxAge` 就杀，而 `.hb` 是跨开机存在的文件 —— 2026-12-05 12:21 实测：机器 12:20:09 开机，`start-all` 12:21:03 拉起 hwmon（pid 9296），巡检 12:21:07 读到的 `hwmon.hb` 还是上一次开机那份（age 42850s），复核 2.1 秒没等到刷新就把这个**刚起 4 秒**的正常进程杀了重拉（`hwmon.log` 里 08 秒内连着两条 `start`）—— 它只是第一轮采样还没跑完（`Get-CimInstance` + CPU 计数器 + `nvidia-smi`，冷启动 3~10 秒）。判据：①静态 —— `hwmon.ps1` 必须有 `Write-HwHb` 且在第一轮采样（`$proc = Get-CimInstance Win32_Processor`）**之前**先调一次，心跳写入只许一处、且仍是 tmp + `Move-Item`；②静态 —— 采样段必须有「`$spPidAge` < 300 且 `$spAge > $spPidAge`」这条**可证伪**的宽限（心跳比进程活得还久 ⇒ 那份心跳必然不是它写的），且宽限要写在 `taskkill` 之前、定点杀不许被删；③活体 —— 沙箱里把 hwmon 第一轮卡住 6 秒，启动心跳仍必须 3.5 秒内出现（实测 0.6s）；④活体 —— 巡检段对着「真实刚起的进程 + 2000s 前的心跳」必须只记 `just started … left alone`、零重拉（2026-12-05） |
| RES-029 | **睡眠唤醒后不许白杀采样进程、自检也不许因此假红**：`ensure-all` 的采样段判 `$spAge > maxAge` 就杀，而机器睡多久心跳就停多久；12-05 加的 `$spFromPrev`（心跳比进程还老 ⇒ 必然是上一次开机留下的）只管「刚开机」，唤醒时进程与心跳一样老、判不到 —— 2026-12-07 实测：机器 13:27:36 从睡眠恢复（`Power-Troubleshooter Id=1`），`13:27:45` 巡检就落 `wxmon hung (no heartbeat 54746s), killed pid=13844, restarted`（54746 秒正是这一觉的长度），唤醒后 wxmon 要重跑首次定位（最长 40 秒），面板空窗；同一时刻人跑 `verify.ps1` 也报「自愈也没成功」—— 它的宽限看 `LastBootUpTime`，而那个数只记开机、不记唤醒（当时 59471 秒，早过 900 秒）。判据：①静态 —— `ensure-all` 必须有 `Get-ResumeAgeSec`（读 `Power-Troubleshooter Id=1` 与 `Kernel-Power Id=107`），采样段必须有「`$spWakeAge` < 600 且 `$spAge > $spWakeAge`」这条**可证伪**的宽限（心跳年龄比「距上次唤醒」还大 ⇒ 它必然写在机器醒来之前），且写在 `taskkill` 之前、定点杀不许被删；②静态 —— `verify.ps1` 的宽限必须用 `$awakeAge`（min(开机时长, 距上次唤醒)）而不是 `$bootAge`；③活体 —— 沙箱里把「距上次唤醒」注入成 30 秒、心跳 20000 秒前：只许记 `predates the wake … left alone`、零重拉；注入成 5000 秒（超出 600 秒窗口）则必须不再放过（证明这条宽限有边界，不是常开）（2026-12-07） |
| RES-030 | **睡眠唤醒后不许白杀代理（计数器也不许带过睡眠）**：唯一会 `taskkill` 代理的是 `agent-watch.ps1`（5 秒一轮、连输两次就杀），而「唤醒档」此前只加在 `ensure-all` 的采样段与 `verify.ps1` 上 —— 唤醒后第一轮检查常常早于代理进程被调度（心跳 250ms 一刷也得先拿到 CPU），读到的是睡前那份心跳（2026-12-10 真机 `wake gap 80217s`）；更硬的一条是 `$fails` 这个跨轮次计数器：机器在 `fails=1` 那一刻睡下去，醒来第一轮就是 `fails=2`，当场杀、没有复核。判据：①静态 —— 必须有 `Get-AwakeAgeSec`（读 `Power-Troubleshooter Id=1` / `Kernel-Power Id=107`）、`$script:wakeGraceSec = 60`、`$script:sleepGapSec = 120`，唤醒宽限要带可证伪的那一半（`$hbAge > $awakeAge` ⇒ 心跳写在醒来之前）、且写在 `taskkill` 之前；跨睡眠分支必须把 `$fails` 归零并留痕。②活体三形态（沙箱整脚本 + 假代理）：刚醒 30 秒 + 心跳 20000 秒前 → 只许记 `predates the wake … left alone`、零杀；醒着 5000 秒 + 同样陈旧的心跳 → 必须照旧杀（证明宽限有边界）；「每轮都跨睡眠」→ 必须 `counters reset` 且零杀（2026-12-10） |
| RES-031 | **睡眠唤醒后不许白杀滚轮桥与游戏守卫**：唤醒档此前只加在采样段（12-07）与看门狗（12-10），`ensure-all` 里还剩两处「心跳老了就杀」没有任何唤醒判据 —— 1b 滚轮桥（`wheel-bridge.log` >180s → `taskkill` 桥）与守卫段（`guard-heartbeat.txt` >60s → 杀 `SessionGuard` 重拉）。机器睡多久这两份 beat 就停多久，唤醒后读到的必然是睡前那份，日志却写成 `hung` / `heartbeat stale`；而 2026-12-08 起 `DesktopPage Ensure` 带 `StartWhenAvailable`，错过的轮次会在唤醒那一刻立刻补跑，正好落在「所有 beat 都还是睡前那份」的窗口里。判据：①静态 —— 必须有统一判据 `Test-PredatesWake`（只用可证伪的那一半：beat 年龄 > 距上次唤醒 ⇒ 必然写在醒来之前）与 `$killWakeGraceSec = 180`，两段都要走它、都要留在 `taskkill` 之前、定点杀不许被删；②沙箱两形态（段内 `taskkill` 打的是自己起的 dummy，守卫用 `ping.exe` 的副本冒充同路径同名进程）—— 刚醒 30 秒 + beat 3000 秒前 → 只许记 `predates the wake … left alone`、零杀零重拉；醒着 5000 秒 + 同样陈旧 → 宽限必须失效、照旧杀并留痕。收尾还要求库外那个真守卫必须活着（判据认错进程名/路径会先红）（2026-12-11） |
| RES-032 | **自检（`verify.ps1`）的守卫段跨睡眠不许假红**：`verify.ps1` 的「游戏守卫」段是这一族最后一块没有唤醒档的判据 —— 它拿 `guard-heartbeat.txt` 的**绝对年龄**比 600 秒，而机器睡多久这份心跳就停多久。真机证据（2026-12-12 的 21.8 小时长睡）：机器 01:06:39 睡下、22:53:36 醒，心跳到 22:56 才刷新，那 2.4 分钟里这一段会报「已 78,000 秒没恢复，自愈也失败过」，而 `ensure-all` 的唤醒宽限（2026-12-11，180 秒）正故意不动它。判据：①静态 —— 必须看 `$awakeAge`、必须有可证伪的那一半（`$gStale -gt $awakeAge` ⇒ 标记必然写在醒来之前）、必须把判据换成 `$gJudge = $awakeAge` 且写在`if ($gJudge -gt 600)` 之前（阈值口径不许退回绝对年龄）、`guard.pid` 兜底与 `Bad (` 失败路径都不许删、必须留「停在睡之前」的文案；②沙箱四形态（把整段抽出来跑，`$awakeAge` 由 `$global` 注入）—— 刚醒 40 秒 + 心跳 78,000 秒前 → 只 info 且留痕；醒着 5,000 秒 + 同样陈旧 → 照旧红且说清「醒来后已」；心跳 900 秒（比清醒时长新，即醒来后才写的）→ 不许被宽限遮住；拿不到唤醒事件（`$awakeAge = -1`）→ 不许放宽（2026-12-12） |
| RES-033 | **自检（`verify.ps1`）的启动链段只判最新一轮，被睡眠打断的那一轮不许判「卡住」**：这一段的起点是**绝对年龄**（`$ageSec` 从 `start:` 行算到「现在」，机器睡多久就白涨多久），而且最新一轮没 done 且 ≤120 秒时用 `continue` 跳到**上一条**轮次、再把上一条的结论写成「最近一轮」—— 上一条留着 `STILL DOWN` 就当场报红，而真正那一轮正在跑（「建完计划任务顺手跑一次自检」正好落在这 120 秒里）。判据：①静态 —— 必须只取 `$rounds[-1]`、不许再有 `$i -eq ($rounds.Count - 1)` 的回退、必须看 `$awakeAge`、必须有可证伪的那一半（`$ageSec -gt $awakeAge` ⇒ 起点必然在醒来之前）、跨睡眠宽限必须先要求 `$ageKnown`（时间戳解析成功，日志格式坏掉不许吃宽限）、120 秒闸与「卡住了」的 FAIL 文案都不许删；②沙箱六形态（把整段抽出来跑，`$InstallDir` 与 `$awakeAge` 由沙箱注入、`start-all.log` 现造）—— 刚醒 40 秒 + 起点 10 小时前 → 只 info 且留痕；醒着 99999 秒 + 同样陈旧 → 照旧红；最新一轮在跑而上一条带 `STILL DOWN` → 只 info、不许拿上一条下结论、也不许说「走到 done」；正常一轮 → Ok；时间戳解析不出来 → 照旧红；最新一轮自己带 `STILL DOWN` → 不许被「还在跑」吞掉（2026-12-13） |
| RES-034 | **延迟红线认得「机器刚醒」（冷 I/O 不算代理抖动）**：`RUN-004` / `RUN-007` 原来一律「>200ms 就红」，而长睡醒来后代理进程的页面要重新从休眠文件换回内存，头十几分钟每个 `/state.js` 都可能是 150ms~12s（真机：`12-13 11:32:21` 唤醒、`11:32:32` 那次 6922ms、`11:32:56` 9484ms，之后逐轮衰减；慢的那几次 `cache=0` 列表里 `web` / `bal` 有的有有的没有 ⇒ 与余额探测、3080 探测无关）。判据：①静态 —— `lib\DshTest.ps1` 必须有 `$script:DshLatencyGraceSec = 900` 与 `Get-DshLatencyVerdict`，两个用例都必须调它、都仍传 `-limit 200`（红线本身不许动）、FAIL 路径必须走 `$lv.Status`、不许再有一行「>200ms 直接 throw」；②活体七形态（纯函数，唤醒信息直接注入）—— 150ms / 正好 200ms → ok；刚醒 40 秒、刚醒 899 秒 → warn；醒满 900 秒、醒着 5000 秒、拿不到唤醒信息（`$null`）→ fail；warn 的 detail 必须写清「刚醒 N 秒」（2026-12-13） |
| RES-035 | **自检（`verify.ps1`）的「代理心跳与端口」段认睡眠唤醒**：这是全脚本最后一对「绝对年龄 / 绝对可达」判据 —— 心跳拿 `$hbAge -le 45` 一刀切、端口拿 `Test-Tcp 600` 一刀切判「代理没监听」，而睡眠会把心跳冻结在睡前那一刻、把端口探测挤进冷启动里。真机证据（本轮自动化就是在唤醒后 13 秒起跑的）：`12-14 21:07:23` 唤醒，`agent-watch.log` `21:07:36` 记 `agent unhealthy #1 pid=13240 alive=True hb=True port=False` —— 进程在、心跳新鲜，400ms 的探测就是打不住；`dsh-agent.log` 同一时刻第一次 `/state.js` 6516ms，到 `21:08:13` 才回到 46ms。旧写法落在这个窗口里必报「127.0.0.1:17433 连不上（代理没监听）」→ 退出码 1，而代理完全正常。判据：①静态 —— 段里必须看 `$awakeAge`、必须有可证伪的那一半（`$hbAge -gt $awakeAge` ⇒ 心跳必然写在醒来之前）、宽限必须有 120 秒边界、端口宽限必须同时要求「进程在」（`$agentAlive`）、两条真 FAIL 路径（`心跳过期` / `连不上（代理没监听）`）都不许删；②沙箱七形态（整段抽出来跑，`$awakeAge` / `$agentAlive` / `Test-Tcp` 由沙箱注入、心跳文件现造）—— 心跳 5 秒 + 端口通 → Ok（两条文案都对）；刚醒 40 秒 + 心跳 30000 秒前 → 只 info 且说清「停在睡之前」；醒着 99999 秒 + 心跳 300 秒 → 照旧红；刚醒 40 秒 + 端口不通 + 进程在 + 心跳新鲜 → 只 info（真机形状）；进程已死 / 醒过 5000 秒 / 拿不到唤醒事件（`$awakeAge=-1`）→ 三种照旧红（2026-12-14） |
| RES-036 | **测试自己的 HTTP 超时也认「刚醒」**：延迟红线（RES-034）认了「刚醒」，但 `tests\lib\DshTest.ps1` 里 `Invoke-DshHttp` 的超时还是热态值（`Test-DshApiUp` 1200ms / `RUN-004` 3000ms / `RUN-013` 5000ms）。真机：`12-14 21:07:23` 唤醒后第一次 `/state.js` 6516ms（超过 3000ms）；`12-16 20:54:20` 唤醒后 `20:54:33 /scroll.js` 2515ms、`20:54:38~50 /state.js` 890~1156ms —— 刚醒时单跑 `RUN-004` 会假红。判据：①静态 —— `$script:DshHttpWakeTimeoutMs = 15000`、`Get-DshHttpTimeoutMs` 必须读共享的 `DshLatencyGraceSec` 并带「清醒秒数 < 宽限」与「只抬不降」两条；`Invoke-DshHttp` 的 `Timeout` / `ReadWriteTimeout` 都接到 `$effTimeout`，不许还直用 `$TimeoutMs`；②七形态 —— 刚醒 40/899 秒时 1200/3000/5000 → 15000、请求 20000 不被压低；醒满 900 秒 / 醒 5000 秒 / 无唤醒信息 → 原样返回（2026-12-16） |
| RES-037 | **沙箱互斥体名按测试进程隔离**：`RES-024` / `RES-025` / `RES-026` / `RES-030` / `SEC-008` 的沙箱互斥体名写死了固定后缀（`hwmon_SANDBOX` / `wxmon_SBX` / `wxmon_HB` / `agentwatch_SBX` / `dshagent_SEC008`），而沙箱目录是 GUID 的、端口是动态的。2026-12-17 22:39「每日巡检」补跑起了自己的 `Run-Tests`，与本轮全量重叠：两份几乎同时跑到 `RES-025`，后到的沙箱 wxmon 拿不到锁直接 `exit 0` → `RES-025` 假红（中危）。判据（静态 6 处）：每个改名点所在行都必须带 `$PID`（或 `RES-028` 那处本来就有的 guid `$tag`），改名点不见了也报红（2026-12-17） |
| RES-038 | **自检（`verify.ps1`）的「HTTP 接口」段认睡眠唤醒**：7 条 GET 原来全是固定 `-TimeoutSec 6`、失败一律 `Bad`，而睡眠醒来后第一次访问代理要先把页面从休眠文件换回内存（`dsh-agent.log` 实测：12-13 11:32:32 唤醒 +11s `/state.js` 6922ms、11:32:56 9484ms；12-14 21:07:44 +21s 6516ms；12-15 21:46:50 10781ms、21:48:42 41781ms）—— 唤醒窗口里跑自检会逐条报「GET /state.js 失败：操作已超时」→ 退出码 ≥1，而代理正常（与 §8-54/55/56 同族）。判据：①静态 9 条 —— 看 `$awakeAge`、默认 6 秒 / 窗内 15 秒 + 900 秒边界、`Invoke-WebRequest` 接 `$httpTimeoutSec`、不许剩写死的 `-TimeoutSec 6`、失败宽限要求 `$agentAlive` 与 `$hbFresh -or $hbSlept`、真 FAIL 路径不许删；②沙箱七形态（桩掉 `Invoke-WebRequest` 并记录用了多少秒超时：正常 / 刚醒 40s 心跳停在睡前 / 刚醒 899s 心跳新鲜 / 刚醒无心跳证据 / 进程已死 / 醒 5000s / 拿不到唤醒事件）（2026-12-18） |
| RES-039 | **`ensure-all` 守卫段拉起复核改比 mtime 前进**：守卫段（patch B）拉起 `SessionGuard` 后用 `$a2 = (Get-Date) - mtime < 10 秒` 确认，这是单次年龄阈值 —— 系统时钟往前跳一次（>10 秒，唤醒后 NTP/w32time 校正）就会把刚写了心跳的新守卫算出 >10 秒，记成 `SessionGuard start FAILED … no fresh heartbeat in 8s`，每 2 分钟一条噪音把真失败埋掉（守卫有单实例互斥体不会多开）。判据与 `RES-020` 同一口径：先存 `$gMtime0 = LastWriteTimeUtc`（必须在拉起之前），复核只看 `LastWriteTimeUtc -gt $gMtime0`，`$a2 -lt 10` 不许再出现。①静态 —— 比 mtime 的写法、捕获点在 `Start` 之前、判断在置 `$up` 之前、`start FAILED` 路径不许删；②沙箱三形态（整段取出来跑、`Start` 换桩，时钟跳 60 秒写心跳也必须判 ok、没人写心跳照旧判 FAILED）（2026-12-20） |

### 60-data · 数据完整性（9 条）
| 编号 | 查什么 |
|---|---|
| DAT-001 | `layout.dat` 首行 `V2`、`P`/`F` 行字段数、`F` 有成员 |
| DAT-002 | `items.tsv` 4 列、路径有效率 ≥80% |
| DAT-003 | `hidden.dat` 无孤儿条目 |
| DAT-004 | `dock.txt` ≤6 行、`路径\|显示名\|图标`、路径有效 |
| DAT-005 | `hw/wx/todo-data.js` 语法合法（半个对象会让整页脚本挂）。**先快照再验**：`hwmon` 每 2 秒用「写 tmp + `Move-Item -Force`」覆盖 `hw-data.js`，Windows 上覆盖式移动会短暂出现「目标不存在」，所以「文件在不在」和「快照读得到」共用同一个 `5 × 120ms` 重试窗口 —— 5 次都没见到才判缺失（2026-12-09：此前单次 `Test-Path` 在整机忙时假红过两轮） |
| DAT-006 | `desktop_positions.tsv` 3 列且坐标是整数 |
| DAT-007 | `items.tsv` 引用的图标文件在 `icons\` 里存在 |
| DAT-008 | **待办生成物整份替换**：`SyncTodoFile` 不许「先 `FileDelete(TODO_JS)` 再 `FileAppend`」（删成功后有「文件不存在」空窗，壁纸 10 秒热加载会读到空面板；删失败则追加在旧内容后面，每次同步再叠一份 `__TODO_TS`，只增不减且 `node --check` 照样过）；必须走 `WriteFileAtomic`（tmp + `FileMove`，`UTF-8-RAW` 与代理侧一致）。活体看真实 `todo-data.js` 是否只有 1 份定义（2026-11-10 修） |
| DAT-009 | **图标重建失败时不毁旧图标**：在临时副本上把 `Add-Type` 换成必抛异常，验证「非 0 退出 + 旧图标原样保留 + `icons.new-*` 暂存目录清理干净 + stderr 有 `add-type` 提示」。判据用 `ProcessStartInfo` 起子进程（本机 PS 5.1 的 `Start-Process -RedirectStandard*` 有 bug，会以「测试手法坏了」的形状假红，2026-11-15 修） |

合计 131 条。

---

## 5. 加一条用例

在 `cases\` 下对应的文件末尾追一段，不用改框架：

```powershell
Test-Case XXX-001 '分类' '一句话说明' medium {
    # 断言失败就 throw '原因'；通过就返回一句明细
    $p = Join-Path (Get-DshInstall) 'some-file'
    Assert-File $p 'some-file'
    '检查通过'
} -Hint '失败时人会看到的修复建议'

# 要 warn / skip 时返回哈希表
Test-Case XXX-002 '分类' '需要人工判断的' low {
    return @{ Status = 'warn'; Detail = '现象描述' }
}
```

可用工具（`lib\DshTest.ps1`）：

| 函数 | 用途 |
|---|---|
| `Get-DshRoot` / `Get-DshInstall` / `Get-DshWall` / `Get-DshTestsDir` | 路径。**不要用 `$PSScriptRoot`**（跨文件调用时它指向调用方） |
| `Read-Raw <path>` | 按 UTF-8 读全文（不经过 cmdlet 的编码猜测） |
| `Invoke-DshHttp -Path '/x.js' [-Method OPTIONS] [-TimeoutMs 3000]` | 本机探测，返回 `@{Ok;Status;Ms;Body;ContentType;Error}`；已绕开 `HTTPS_PROXY` |
| `Test-DshApiUp` | 代理是否在线 |
| `Assert-True/Equal/Match/NotMatch/File`、`Fail` | 断言（失败即 throw） |
| `Contract-RouteTable` | 解析 `dsh-agent.ps1` 的 `$script:ROUTES`，返回 `@{Src;Routes;Handlers}` |

编号规则：`STA/CON/SEC/RUN/RES/DAT` + 三位序号，新增往后排，**不要复用已删除的编号**（历史报告靠它对齐）。

---

## 6. 已知的假阳性与不适用场景

- **RUN-004 会消耗一次 `scroll.dat`**：`/scroll.js` 是"读后清零"的语义，探测一次最多吃掉一个滚轮刻度，无实际影响。
- **STA-005 / STA-009 在"故意只改源工程、还没部署"时会红**：这是设计意图，不是误报 —— 那正是最容易骗人的状态。
- **SEC-003 会在 `audit.log` 留一行 `SELFTEST-INJECT`**：这是探针本身，`grep -v SELFTEST` 可以滤掉。
- **RUN-011 会往 `wheel.log` 追加一行 `diag:`**，并临时创建/由抽屉删除 `summon.cmd`。`diag` 只写快照不弹窗，但确实会改一个运行时文件；不想要它就 `-Case` 排除。
- **RES-012 会重写一次 `panel-rect.txt`**：它把文件里当前的四个数原样再打一遍 `/rect.gif`（幂等、不改实际矩形），只为制造写入压力看会不会读到半截。壁纸页每 4 秒也会重报同一个值，不想要它就 `-Case` 排除。
- **RES-014 会往 `wheel.log` 追加一行 `diag:`**（与 RUN-011 同类，走文件通道写 `summon.cmd=diag`）。
- **临时探针绝不放 `tests\out`**：`STA-002`（BOM）与 `STA-004`（Parser 全量 `.ps1`）会扫到，放进去就是假红；一律放 `%TEMP%`，跑完删。
- **RES-015 / DAT-008 / RES-016 各会写一份临时目录**（`%TEMP%\dsh_audit_*` / `dsh_todo_*` / `dsh_rot_*`）：`RES-015` 把 `Write-Audit` 取出来跑一次轮转，`DAT-008` 只读真实 `todo-data.js`，`RES-016` 先把 `.1` 用只读句柄占住再造一次「改名失败」；跑完自己删目录，**不碰真实 `audit.log`**。
- **RES-024 会起一个沙箱 `powershell` 子进程**（`%TEMP%\dsh_hwwrite_*`：`hwmon.ps1` 副本 + 假壁纸目录 + 假 `LOCALAPPDATA`），跑 3~20 秒后自己杀掉并删目录；互斥体带 `_SANDBOX` 后缀，**不会碰真实采样进程**，也不会写真实 `hw-data.js`。它只在沙箱目录里读写。
- **`RES-025` 同样会起一个沙箱 `powershell` 子进程**（`%TEMP%\dsh_wxfail_*`：`wxmon.ps1` 副本 + 假壁纸目录 + 假 `LOCALAPPDATA`），不同之处是它把**所有外网主机都换成 `127.0.0.1:9`**（必然连不上），所以除建进程外不产生任何出网请求；互斥体带 `_SBX` 后缀、`wx-data.js` 只写沙箱目录，跑完自己杀掉进程并删目录 —— **不会碰真实 wxmon，也不会写真实 `wx-data.js`**。它要跑 10~30 秒（等第一行失败日志），是全套里第二慢的一条。
- **`RES-026` 会起两个沙箱子进程**（`%TEMP%\dsh_hbearly_*`：跑一份「`Resolve-Loc` 已被换成 `Start-Sleep 25`」的 `wxmon.ps1` 副本，互斥体带 `_HB` 后缀；`%TEMP%\dsh_vfyhb_*`：给 `verify.ps1 -InstallDir` 用的假安装目录，另配一个 `Start-Sleep 120` 的桩进程冒充「刚起的采样」），跑 3~8 秒后自己杀掉并删目录 —— **不碰真实 wxmon，也不写真实 `wx-data.js`**。
- **`RES-028` 也会起两个沙箱子进程**（`%TEMP%\dsh_hwhb_*`：一份「第一轮采样被 `Start-Sleep 6` 卡住」的 `hwmon.ps1` 副本，互斥体带 `_sbx` 后缀、`LOCALAPPDATA` 指沙箱；另起一个 `Start-Sleep 30` 的桩进程冒充「刚起的采样」），跑 2~5 秒后自己杀掉并删目录 —— **不碰真实 hwmon，也不写真实 `hw-data.js`**。
- **用例里绝对不要用 `/summon.gif` 造测试数据**：那条路由只认 `d=1|hide`，其余一切（包括 `d=diag`）都会写成 `show` —— 深夜跑测试会把抽屉弹到用户脸上（2026-11-09 踩过，改成直接写 `summon.cmd` 文件）。
- **`STA-022` 只校验仓库里的 `drawer\ensure-all.ps1`**：游戏守卫本体（`SessionGuard.exe` / `.ini`）装在 `%LOCALAPPDATA%\SessionGuard\`、**不在本仓库**，所以这条只咬「守卫联动代码还在不在、判据对不对」，不检查守卫本身是否在跑 —— 换了台没装守卫的机器它照样绿（那是对的：没守卫就该正常补抽屉）。守卫**运行时**状态看 `verify.ps1` 的「游戏守卫（库外进程）」段：进程 + 心跳两项，给了 10 分钟宽限（`ensure-all` 每 2 分钟自愈，按秒判会假红）。
- **AHK 不能靠 `/validate` 证明没问题**：本机 `AutoHotkey64.exe /validate <script>` 返回 exit=0 且无任何输出（既不是 Syntax OK，也不是失败），所以别把它当验收。 `DesktopPage.ahk` 只查编码、函数定义位置、原子写模式这些静态特征；**改完仍要重启抽屉看 `wheel.log` / `audit.log` 里动作对不对**。`RUN-011` 只能证明"主循环还在转"。滚轮判定层可脚本化验证：`summon.cmd` 写 `classify=<hwnd>`，壁纸页 WebView2 的 RenderWidgetHost 应回 `desk=1`（root=Progman），Chrome 的应回 `desk=0`。
- **`schtasks` 被拉黑**：所以测试不验证计划任务是否注册（那是 `verify.ps1` 用 `Get-ScheduledTask` 查的，走的是 COM 不是 exe）。
- **本机 PS 5.1 的 `Start-Process -RedirectStandardInput/-Output/-Error` 有 bug**：任何一条重定向都会抛「已添加项。字典中的关键字:“path”所添加的关键字:“Path”」，与本仓库代码无关（`Start-Process -FilePath cmd.exe -RedirectStandardOutput x.txt -Wait` 单行即可复现，裸 `ProcessStartInfo` 反而正常）。所以**测子里要拿子进程的输出，一律用 `ProcessStartInfo` + `ReadToEndAsync()`**（`DAT-009`、`tests\ai-review.ps1` 均已改成这套）。历史上它把 `DAT-009` 变成假红、把夜间巡检的「AI 点评」变成永远空的（小工 exit 5、0 字节），2026-11-15 才定位到。
