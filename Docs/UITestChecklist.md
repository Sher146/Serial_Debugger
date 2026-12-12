# UI 测试与界面检查清单

> 更新日期：2026-11-24。运行入口：`zsh Scripts/run-automated-tests.zsh`（含 UI）或
> `xcodebuild ... -only-testing:SerialMonitorUITests`。UI 场景由 `SessionScenarioClient`
> 提供，替换真实串口，不访问硬件。

## 自动化覆盖（`SerialMonitor/Tests/UITests/SerialMonitorUITests.swift`）

| 能力 | 测试 | 结果 |
|---|---|---|
| 启动、端口选择器、连接/取消/断开 | `testLaunchShowsWorkspaceAndConnectsWithScenarioPort`、`testOpeningCanBeCancelled` | 覆盖 |
| 设备移除错误可恢复 | `testDeviceRemovalShowsRecoverableError` | 覆盖 |
| 最小窗口尺寸（980×680） | `testMainWindowRespectsMinimumSize` | 覆盖 |
| 工具栏端口宽度与 32pt 图标命中区 | `testToolbarProvidesWidePortPickerAndLargeIconTargets` | 覆盖 |
| 高速波特率选择（921,600） | `testToolbarSelectsHighSpeedBaudRate` | 覆盖 |
| HEX 非法输入拦截与校验提示 | `testHexInputIsRejectedWithValidationError` | 覆盖 |
| 暂停横幅显隐 | `testPauseShowsBannerAndResumeHidesIt` | 覆盖 |
| ASCII/HEX 接收投影切换 | `testReceiveFormatSwitchReprojectsRecordsAsHex` | 覆盖 |
| 预设新建、单次发送、删除 | `testPresetCanBeCreatedSentAndDeleted` | 覆盖 |
| 日志开始/停止状态 | `testLoggingToggleReflectsRecordingState` | 覆盖 |
| 自动发送循环启停 | `testAutoSendLoopCanStartAndStop` | 覆盖 |
| 大字号下格式栏、循环参数与发送操作可用 | `testSendFormatAndActionsStayUsableWithLargeFont` | 覆盖 |
| 预设与控制台不重叠、编辑器/操作栏左右对齐 | `testPresetAndSendSurfacesStayAligned`、`testWorkspaceAlignmentWithLargeFontAndValidationError` | 覆盖 |
| 菜单/快捷键（⌘K 连接、⇧⌘P 暂停） | `testMenuShortcutsConnectAndTogglePause` | 覆盖 |
| 核心控件可访问标签与取值 | `testCoreControlsExposeAccessibleLabelsAndValues` | 覆盖 |
| 深色/浅色外观可用 | `testAppearanceModesKeepWorkspaceUsable` | 覆盖 |
| 四连接状态截图证据 | `testCaptureConnectionStateScreenshots` | 覆盖（截图为 xcresult 附件） |

截图证据：`testCaptureConnectionStateScreenshots` 以 `XCTAttachment(lifetime: .keepAlways)`
归档 `state-disconnected/opening/connected/error`，可从 `.xcresult` 导出。

## 连接按钮视觉验收（2026-12-12 补充）

自动化状态值、文案及点击断言不验证颜色，截图必须实际查看后才可判定此项通过。

- 浅色与深色分别检查：未连接时为蓝色“连接”，连接后为红色“断开”。
- 点击断开后恢复蓝色，再次连接仍为红色；切换外观后保持与状态相符。
- 检查活动窗口及窗口失焦效果，不能用底栏“已连接”的绿色代替按钮颜色验收。

本次修复移除了已连接时使用普通 `.bordered` 的分支；真实串口下已查看浅色/深色及连接/断开切换，证据在 `TestArtifacts/ButtonReview/`。未建立像素级自动颜色断言。

## 本次界面检查发现与修复

| 问题 | 位置 | 处理 |
|---|---|---|
| 控制台/预设工具条被窗口工具条遮挡（内容使用全尺寸 content view） | `WindowConfigurationBridge` | 移除 `.fullSizeContentView`，恢复内容位于工具条之下 |
| 容器 `accessibilityIdentifier` 覆盖子控件标识 | `SessionView`/`SettingsView` | 容器加 `.accessibilityElement(children: .contain)` |
| 记录行可访问性标签触发无限递归崩溃 | `ConsoleRecordRow` | 改为 `.accessibilityElement(children: .ignore)` 单一元素 |
| 暂停横幅 `Label` + `.combine` 触发递归崩溃 | 暂停横幅 | 改用 `Image` + `Text` + `.contain` |
| 视图中同步 `@Published` 写入（“Publishing changes from within view updates”） | `SendEditor.onChange` | 延迟到 `Task { @MainActor in … }` |
| 控制台接收格式分段控件暴露为单一 CheckBox | `ConsoleToolbar` | 移出 `ControlGroup`，暴露为 RadioGroup |

## 2026-10-17 问题清单修复

| 问题 | 根因 | 处理 |
|---|---|---|
| 新接设备不自动识别，必须手动刷新 | 仅在启动/手动刷新时枚举端口，无热插拔感知 | `SessionCoordinator` 增加轮询（默认 1.2s，变化才发布 `.portsChanged`）+ 窗口激活时刷新；`testPortMonitorPublishesWhenPortsChange` |
| 顶部端口/波特率“当前值”空白，下拉才显示 | 工具栏 `Picker` 在 macOS 26/27 不绘制选中值 | 端口/波特率/行结束符改为 `Menu` + 显式值标签 |
| 行结束符 CRLF 显示不全（“C…”) | `.frame(width: 120)` 容纳标签+值被截断 | 改为 `Menu` 自绘值（“行结束符 CRLF”），宽度自适应 |
| 控制台 ASCII/HEX 控件点击跳动、与“时间戳”重叠 | 分段 `Picker` 固有宽度随选择变化而溢出 | 新增固定尺寸 `FormatSegmentedControl`，控制台/发送区统一替换 |
| 日志换行怪异、UTF-8 被切断、无法跨行复制 | 每个接收分片渲染成独立 `Text` 行 | 新增 `ConsoleTextView`（NSTextView）+ `ConsoleLineAssembler`：按 `\n` 行缓冲、原生换行、跨行选择/复制、增量追加 |
| 预设不显示原始指令 | 预设行只显示名称与格式 | 预设行增加等宽内容回显（HEX 原样、超长截断 + `.help`） |
| HEX 输入不自动两两分组 | 输入无格式化 | 新增 `HexInputFormatter`，发送区与预设编辑器 HEX 模式下自动分组；`testHexInputFormatterGroupsPairsAndFiltersNoise` |

对应 UI 断言更新：控制台内容改通过 `app.textViews["console.records"].value` 校验（`FIRST`、`46 49`、`AT`）。

## 2026-10-17 字号/圆角/标题图标

| 问题 | 根因 | 处理 |
|---|---|---|
| 全局字体大中小无反应 | 仅用 `.dynamicTypeSize`，而 UI 全是固定点值/语义字号 | 新增 `\.appFontScale` Environment + `.appFont(role)`：字号 = 基值 × multiplier，替换全部 `.font` |
| 同行字号不一致 | 固定点值、语义字号、控制台独立字号混用 | 统一到角色 token；移除独立的“控制台字号”，控制台/编辑器用 `.appFont(.mono)`（随全局缩放） |
| 字号档位太少 | 仅 3 档 | `AppFontScale` 扩为 5 档：特小/小/标准/大/特大（0.85/0.925/1.0/1.1/1.2） |
| 组件/文本框圆角不统一 | 各写各的 5/7/直角 | 统一 `controlCornerRadius=6`、`containerCornerRadius=10`；新增 `containerSurface()` 应用于控制台面板、文本框、预设卡片、Popover |
| 标题旁可点胶囊图标 | `ToolbarItem(placement:.navigation)` 被渲染成玻璃胶囊 | 删除工具栏项，改为控制台工具条行首的纯装饰图标（`.allowsHitTesting(false)`） |

新增测试：`testGlobalFontScaleChangesTextSize`（通过启动参数切换字号并比较文本高度）、`testFontScaleMultipliersIncreaseAndScaleMonoSize`。

## 2026-10-17 布局对齐与标题图标

| 问题 | 根因 | 处理 |
|---|---|---|
| 预设卡片只有半宽、不左右对齐 | 行 `VStack` 未撑满，`listRowInsets` 与标题内边距不一致 | 行加 `.frame(maxWidth: .infinity, alignment: .leading)`，卡片内边距与行内边距统一为 `contentInset(12)` |
| 发送框光标与占位词对不齐 | `TextEditor` 内边距与占位词内边距不同，且内部还有行内边距 | 发送框/预设框改用自绘 `PlainTextEditor`（`textContainerInset=8`、`lineFragmentPadding=0`），占位词用同样 8pt 内边距 |
| 标题图标被移位 | 上一轮擅自把 `ToolbarItem` 换成内容区图标 | 删除内容区图标；用 `NSTitlebarAccessoryViewController(.leading)` 在标题栏左侧放纯 `NSImageView`（非交互、无玻璃胶囊） |
| 到处对不齐、间距不统一 | 水平内边距混用 8/12 | 新增 `DesignTokens.contentInset = 12`，统一控制台工具条/卡片、发送区、预设标题与行的水平内边距 |
| 顶部选项框圆角与系统弹出菜单不一致 | 端口/波特率/行结束符用了 `.menuStyle(.borderlessButton)`；ASCII/HEX 为自绘 | 菜单改回系统默认样式；ASCII/HEX 改回系统 `Picker(.segmented)`（固定宽度 120） |

自动化测试运行改为**在副屏显示**（`UITestWindowPlacementBridge`，仅当存在第二块屏幕且带 `-ui-testing-scenario` 时生效），避免占用主屏。

## 2026-10-18 设计规范对齐（Apple HIG）

设计基线改为 Apple 官方 Human Interface Guidelines，并更新 `Serial_Monitor_UI设计规范_V1.0.html`。落地令牌：

- **间距**：8pt 栅格；`compactSpacing 8` / `standardSpacing 16` / `sectionSpacing 20` / `contentInset 20`（顶部各栏、行、状态栏水平留白）。
- **圆角**：`controlCornerRadius 6` / `containerCornerRadius 10`（仅两级）。
- **字号**：`AppFontRole` 取 HIG macOS text styles —— title 17 / title3 15 / headline 13(半粗) / body 13 / callout 12 / subheadline 11 / caption 10 / mono 12 / control 13；仍随“全局字号”整体缩放。


## 2026-11-24 视觉协调调整

- 控制台与发送区使用连续的实色背景；移除控制台、预设内容区的大面积外框，用细分隔线与系统侧栏底色划分区域。
- 顶部端口宽度收敛至 280pt，参数、辅助操作和连接状态分组；图标保留 32pt 命中区，连接后断开按钮使用次要样式。
- 发送区按格式栏、80pt 编辑器、底部操作栏排列；循环参数与常规尺寸的“发送 ⌘↩”并列，替代原 96pt 高发送按钮。
- 预设检查器收敛至 280pt，标题与行统一 20pt 边距；编辑、删除收进更多菜单，空态保留一组说明与“新建预设”入口。
- 时间戳、跟随使用原生小型复选框；状态栏改为常规字重的辅助文字，状态色按浅色/深色外观分别定义。
- 设置窗口沿用同一侧栏底色和底部细分隔线。

自动化检查控件位置、状态值和操作入口；外观测试仅检查启动、连接并保存截图，没有断言标签文字完整性，也不能证明浅色外观实际生效。测试通过不代表视觉检查通过。

### 连接状态文字溢出修正

- 之前的连接状态截图中存在文字超出工具栏容器的问题，人工检查漏检。
- 状态图标与文字改用显式 `HStack`，状态与连接按钮作为同一个自适应宽度的 `ToolbarItem`，避免原生工具栏按图标宽度分配状态标签空间。
- 本次仅后台编译与离屏状态组件渲染，不启动占用桌面的 UI 自动化；实际窗口最小宽度下的原生工具栏显示仍待复核。

### 整体布局复查

使用实际视图源码、`SessionPreviewClient` 和隔离的偏好存储，在未显示的 `NSWindow` 中渲染；不激活窗口、不注入鼠标键盘、不访问串口。离屏画面位于 `TestArtifacts/UIReview-final/`，前后循环参数对比为 `interval-comparison.png`。

| 发现或风险 | 处理 | 核对方式 |
|---|---|---|
| 间隔数字被固定 96pt 框裁切，与 ms 重叠 | 按实际数字和字号测量宽度，取消数字分组，单位保留独立宽度 | 复现并对比 10 位数字；补查 `Int.max` |
| 特大字号下次数占位文字、发送控件可能挤压 | 输入框按字号留宽，按钮保留完整宽度，空间不足时分行 | 最小宽度、五档字号、长间隔与剩余次数 |
| 长串口名、累计字节数、错误提示争抢状态栏 | 串口名中间省略；统计保留完整宽度；字节数扩展 GB/TB 等单位；错误单独显示两行并提供全文详情 | 长设备名、20 万记录、TB 级统计、截断次数与长错误文案 |
| 长预设名无行数限制，导致卡片过高 | 名称最多两行，并提供完整名称提示；辅助信息统一为 callout | 特大字号、长名称与两行指令内容 |
| 设置页只有标题/说明继承字号，正文控件保持原字号 | 根容器应用 control 字号，字号和外观使用草稿值即时预览 | 六个设置分组的浅色/深色、特大字号 |
| 高级参数面板宽度固定、缺少统一字号 | 随字号增加面板宽度，显式继承 control 字号 | 特大字号离屏面板 |
| 波特率值固定 68pt，较长数字可能裁切 | 值按内容计算宽度，保留最小宽度 | 代码及编译检查；原生工具栏仍待验证 |
| 日志失败显示“连接错误” | 独立文案“记录失败”，错误区可查看日志错误详情 | 注入日志失败事件并核对离屏画面 |
| 接收数据颜色与状态色不一致 | 接收方向使用同一套浅色/深色状态色 | 两种外观的主工作区画面 |

核对包含：主工作区、暂停横幅、HEX 校验错误、连接错误、日志失败、预设编辑器、高级参数、六个设置分组。错误区加入两行上限后，长提示不再把离屏窗口高度撑大。

边界：离屏窗口处于非激活状态，不能证明原生标题栏、工具栏玻璃、侧栏选中态、菜单展开、悬停/焦点和弹出详情的实际显示正确；这些项目未验收。本轮没有重新运行桌面 UI 自动化，也未以此前通过数量作为当前版本的视觉结论。

## 2026-11-30 外观切换修复

- 问题：从显式浅色/深色切回「跟随系统」后，标题栏与工具栏恢复系统外观，内容区仍停留在旧配色。
- 处理：不再向 `preferredColorScheme` 传 `nil`；跟随系统时镜像当前系统外观，并监听系统主题变化与应用激活。
- 核对：系统→深色→系统→浅色→系统、系统深色启动、运行中系统深/浅切换、有收发记录时切换。自动化仍不包含颜色断言，离屏与截图核对不等于人工视觉验收。

## 仅人工验证（本轮未自动化）

| 项目 | 说明 | 状态 |
|---|---|---|
| macOS 26 原生 Liquid Glass 视觉走查 | 工具栏、状态栏、检查器、Popover 系统 Glass 层级一致性 | 待人工 |
| VoiceOver 实际朗读路径 | 自动化仅断言 label/value，未做真实朗读 | 待人工 |
| 对比度与 Reduce Motion | Reduce Motion 已在代码中处理，未做视觉对比度测量 | 待人工 |
| macOS 14–25 Material 降级 | 当前仅 macOS 26 环境；无法运行 14–25 | 阻塞 |
| 真实窗口拖拽/缩放交互 | 仅验证最小尺寸约束 | 部分覆盖 |

## 已知偏差

- 暂停横幅由 `Label` 改为 `Image` + `Text`，视觉一致，仅为规避系统可访问性递归缺陷。
- 控制台在 ASCII/GB18030 模式按 `\n` 行缓冲：设备未以换行结尾的裸流会显示为一行（符合“流式终端”语义），不再按接收分片断行。
