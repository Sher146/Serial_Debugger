# 2026-12-12 完整测试报告

本轮测试覆盖仓库最新版本 1.0.11（`366ffbba9310eedd1b05e4d09e24bda62e03e4b1`），并对发现的问题作未提交修复。测试开始时通过 `git ls-remote` 核对，本地 HEAD、远端 main 与 v1.0.11 指向同一提交。未 commit、push 或发布新版本。

## 环境与证据

- macOS 27.2.1（26B131）、Apple Silicon arm64、Xcode 27.2（27B52）。
- 实机：`/dev/cu.wchusbserial2120`，USB2.0-Serial，VID `0x1A86` / PID `0x7523`，WCH CH340 系列；芯片 revision 未确认。用户连接 TX–RX 回环并配合真实拔插。
- GUI 与 HTTP MCP 实测使用本地 ad-hoc 签名的 Release App，已核对 App Sandbox、serial、network.server entitlement。
- 自动化统一使用 `Scripts/run-automated-tests.zsh`；真实硬件测试独立运行，未混入 mock/PTY 回归。
- 本轮证据目录：`TestArtifacts/Review-20261212/`。包含 HTTP 验证脚本与结果、脱敏客户端配置、真实 NDJSON 日志、截图及硬件对照结果。该目录为 gitignore 产物。

## 发现与修复

| 问题 | 处理与验证 |
|---|---|
| 连接状态为通用可访问性角色，XCTest 读取状态值为空，原版 UI 24 项中 18 项失败 | 为状态徽标明确静态文本语义，为统计行明确容器边界；保留原断言，修复后的原有 24 项已在 Debug 重跑通过 |
| 切换收发格式出现视图更新期间发布状态的警告 | 格式 Picker 延后在 MainActor 写入，并跳过相同值；编辑器桥接屏蔽程序同步期间的回写，窗口初次激活通知也延后处理；最终警告复核见下方最终回归结果 |
| 真实 CH340 拔出返回 ENXIO，偶发停在“连接错误”而不重连 | `SerialError` 将其映射为 portNotFound，但 reader 原本发出无类型 driverError；事件通道可能先于接收错误胜出。现在已打开端口的这类读失败统一发出 deviceRemoved，保留 typed stream error；新增 ENXIO/ENOENT 回归 |
| `--release` 回归无法编译 `@testable` import | 测试入口的 Xcode 调用显式启用 ENABLE_TESTABILITY，适用于 App 与本地 Package；普通 Release 发布构建不修改 |
| UI 测试依赖输入法和控件取值类型 | 搜索输入后提交组合文本；新增 MCP 保存/取消测试，兼容原生 Switch 的 NSNumber 和字符串取值；大字号校验截图使用现有 minimum 窗口参数 |

## 自动化回归

| 执行 | 结果 | 证据 |
|---|---|---|
| 原版 Debug 全量 | SerialCore 3/3、单元/PTY 101/101；UI 6/24，29 个断言失败 | `TestArtifacts/20261212-105120/` |
| 第一轮 UI 修复 + 5 分钟 PTY | 原有 UI 24/24 通过；新增 MCP 测试的控件类型查询失败，随后修正 | `TestArtifacts/20261212-105800/` |
| 热拔插修复后 Debug quick | SerialCore 3/3、单元/PTY 102/102 通过 | `TestArtifacts/20261212-111859/` |
| Release 构建 | 无签名构建、ad-hoc 沙盒构建均通过 | `TestArtifacts/Review-20261212/release-adhoc-build-final.log` |

最终 Release 全量回归 **130/130 通过**：SerialCore 3、单元/PTY 102、UI 25，0 失败、0 跳过；证据为 `TestArtifacts/20261212-114537/`，耗时 392 秒。UI xcresult 的 runtimeWarnings 为空，UI 日志未发现视图更新期间发布状态的警告。以上历史失败保留。

5 分钟 Python PTY 压测：收发均为 **3,456,000 字节**，11,520 B/s，0 stalls、0 write_errors，最大接收间隙 0.1125 秒，峰值 RSS 13,565,952 字节。这是 PTY 脚本进程的指标，不代表 GUI 内存指标，也不代替 30 分钟进程内压测。

## UI 实际走查

后续纠正：本轮最初走查漏查了已连接状态的按钮颜色，130 项自动化通过不代表视觉样式验收通过。用户反馈后确认：`connectionControl` 在已连接分支使用 `.bordered`，跳过了红色 tint。已移除该分支，统一使用 `.borderedProminent` 并按状态应用颜色；本地 Debug 构建通过，真实 `/dev/cu.wchusbserial2120` 连接下已查看浅色/深色红色“断开”，以及断开后的蓝色“连接”，并再次连接复查。截图位于 `TestArtifacts/ButtonReview/`。该修复发生在 v1.0.12 发布后，归入 v1.0.13 发布变更。

后续界面调整：接收内容框与发送输入框统一圆角边框，移除发送区上方横线，并仅取消接收框上下各 8pt 的外边距来扩展内容区域；标题栏位置和高度保持原样。增量 Debug 构建通过，已查看更新后的窗口效果。上述后续调整未重新运行完整 130 项回归。测试截图及构建缓存随后按用户要求清理，文中产物路径为历史证据位置。

实际操作并查看了浅色 ASCII、HEX 重投影、TX [AI] 标记、真实串口连接/拔出/恢复、日志目录授权与重启后书签恢复、两窗口重复连接拒绝、关闭第二窗口后原窗口保持连接。

设置七组均完成页面检查；深色、特大字体下检查常规、显示与可读性、数据格式、数据保留、日志、会话与预设、MCP 页面。MCP 长页面可滚动到底部，复制配置和保存/取消按钮可达；切回“跟随系统”后内容恢复浅色。相应截图保存在证据目录。大负载期间仍能打开设置、切换页面并保存。

未进行像素级对比度测量、真实 VoiceOver 朗读、Reduce Motion 实际系统开关检查或 macOS 14–25 Material 降级实测。

## MCP 实际 HTTP 与串口测试

通过运行中的 App 的 `POST /mcp` 执行 JSON-RPC，不使用场景替身。`mcp-readonly.json` 记录 10 项只读检查，`mcp-full.json` 记录 25 项检查，均通过；客户端复制配置已校验 JSON 与 Bearer header 结构，保存副本中令牌已脱敏。

| 工具或协议 | 实测内容 |
|---|---|
| initialize / ping / tools/list | 应用版本 1.0.11、列出完整 7 工具、初始化通知返回 202 空响应 |
| list_sessions | 真实端口、连接状态、波特率、权限、统计；不存在的 session 不回退到活动窗口 |
| send_data | 默认只读拦截且 TX 不增加；开启权限后 ASCII、UTF-8 中文、含 NUL/80/FF 的 HEX 字节完整回环；非法 HEX 和非法等待正则在发送前拒绝 |
| read_output | 标记切片、RX/TX [AI]、HEX 原始字节重组、最新游标后无新增时返回空数组 |
| search_output | 正则搜索、方向过滤与上下文；非法正则拒绝 |
| wait_for_output | 超时显式返回；一个客户端等待时，另一个客户端可发送并触发真实回包匹配 |
| add_marker | 内存序号与 NDJSON 标记落盘 |
| get_log_file_info | 路径、格式、录制状态与实际文件一致 |
| HTTP 边界 | 无令牌/错误令牌 401，外部 Host/Origin 403，GET /mcp 405，错误路径 404；错误 JSON 和未知方法返回 JSON-RPC error |

串口是字节流，不保证一次 write 对应一次 read。实机将 7 字节二进制回包拆为多个片段，因此二进制正确性以 HEX 接收片段拼接后逐字节比较；不依赖整包落在一条 HEX 输出行。HEX 视图/搜索的“行”仍按接收记录投影，跨分片匹配不属于本轮已验证能力。未实际启动 Claude/Cursor 等第三方客户端。

## 真实硬件结果及未通过项

| 项目 | 结果与证据 |
|---|---|
| 9600 / 19200 / 38400 / 57600 / 115200 / 230400 打开与短回环 | 六档全部通过，见 `hardware-six-bauds.json` |
| 驱动重复打开 | 驱动允许共享打开，不能声称驱动独占通过 |
| 应用跨窗口租约保护 | 第二窗口拒绝连接且原窗口保持连接，见 `live-port-lease-conflict.png` |
| 沙盒访问 | 本地 ad-hoc Release 串口收发、MCP 服务、用户选择目录写日志通过；Developer ID/公证未验证 |
| 真实热拔插 | 修复前进入 error，见 `hotplug-before-fix.json`；修复后 connected → reconnecting → connected，保留同一 session 和波特率，重连后 MCP 回环通过，见 `hotplug-result.json` |
| App 大块持续回环 | **未通过**：115200、4096 字节/0.5 秒、240 次；TX 983,040，RX 983,000，少 40 字节，集中在第 30 号块；连接未断，NDJSON 与接收统计一致，见 `hardware-soak-first-failure.json` |
| 绕过 App 的独立对照 | **未通过**：同端口同负载，TX 983,040，RX 982,960，少 80 字节，见 `raw-hardware-control.json`。因此该现象可在 GUI/MCP 路径之外复现，尚不能定位具体设备、驱动、USB 链路或调度原因 |
| 降低负载的独立对照 | 115200、1024 字节/0.5 秒、120 次；TX/RX 均 122,880，SHA-256 相同，见 `raw-hardware-control-small.json`；不能用此结果覆盖大块负载失败 |

**不作“所有功能和硬件负载均无误”的结论。** 大块持续传输的链路完整性仍未验收；需要更换 USB 拓扑/线缆/适配器或驱动进行进一步交叉对照。CP210x、FTDI、CDC-ACM、其他系统版本、Developer ID 签名和公证矩阵仍未验证。

## 收尾

用户要求尽快结束后，停止追加测试，未进行计划中的最终构建低负载 App 复测；低负载通过仅指上表独立 POSIX 对照。测试应用已退出，恢复测试前应用偏好并逐字节校验；串口及 MCP 47321 监听已释放。修复保留在工作区，未提交。

对保留的独立对照脚本复核：使用非阻塞 fd，处理部分写入，以 select 持续读取，发送结束后仍允许 10 秒排空；以完整字节序列及 SHA-256 比较，而非只比较显示行数。应用写入循环同样处理部分写入，读循环累计实际返回字节。因此现有证据不足以把丢字节归因于显示截断或测试提前结束，也不足以支持修改应用的分包大小作为修复。

后续定位需用户提供另一只适配器或可切换的 USB 连接方式，按相同 115200、8N1、无流控、4096B/0.5s、240 次负载进行单变量交叉对照，同时保留当前失败结果。该条件具备前，高负载验收保持未通过，不继续重复同一设备的长时间测试。
