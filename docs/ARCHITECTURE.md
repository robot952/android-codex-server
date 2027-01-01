# Codex Remote Android 架构与协作手册

本文面向维护者和 AI 编码代理，回答四个问题：当前代码从哪里启动、状态如何流动、哪些能力真的
可用、修改后怎样验证。README 面向使用者；本文是迁移边界和协作规则的主文档。

## 0. 文档基线和真实性

当前 Android 运行入口已经从旧 Kotlin/Compose 工程迁到 Flutter：

| 项目 | 当前事实 |
| --- | --- |
| Flutter 入口 | flutter_app/lib/main.dart |
| 应用根组件 | flutter_app/lib/src/app/codex_remote_app.dart |
| Flutter | 3.44.8 stable |
| Dart | 3.12.2 |
| App 版本 | 1.8.236+368，来自 flutter_app/pubspec.yaml |
| Android | minSdk 26、targetSdk 34、compileSdk 36 |
| Java / Gradle / AGP / Kotlin | Java 17 / Gradle 9.1.0 / AGP 9.0.1 / Kotlin 2.3.20 |
| 当前交付目标 | Android Flutter APK、Windows x64 Flutter EXE |

app/ 是旧 Kotlin/Jetpack Compose 的完整实现，只能作为迁移参考和历史行为基线，不能写成当前
Flutter 应用的运行架构、构建入口或已验收能力。文中出现“迁移目标”或“历史参考”时，表示尚未
在当前 Flutter APK 中完成。

当前工作在独立的 flutter-refactor 分支进行。开始任何任务先执行：

~~~bash
git status --short --branch
git branch --show-current
~~~

保留共享工作区中不属于当前任务的改动和未跟踪文件；不要用 reset、checkout 或 clean 覆盖它们。

## 1. AI 五分钟入口

1. 每次开始工作都从仓库磁盘重新完整阅读根目录 `AGENTS.md` 和本文；新会话、任务恢复、上下文压缩或
   摘要恢复后同样必须重读，聊天记录、记忆和压缩摘要只能辅助定位，不能代替原文。涉及构建、测试或
   发布时还必须完整阅读 `docs/LOCAL_WORKFLOW.md`。
2. 只在本仓库目录工作，不修改同级 ssh-client、lobe-android、mihomo-web 或其他人的工作区。
3. 仓库存在 .codegraph/ 时，理解源码前先运行：

   ~~~bash
   codegraph explore "描述问题，并写出相关文件或符号"
   ~~~

   若 PATH 中没有命令，使用 /root/.local/bin/codegraph。先看本文的当前实现、迁移缺口和回归矩阵。
4. 第一次写文件前记录开始时间；手工编辑使用 apply_patch，不顺手重构无关模块，不运行 flutter clean
   或 Gradle clean。
5. 先通过 ./scripts/flutter-tool.sh 运行格式化和最接近改动的定向测试，再按风险只选择 quick、check、
   full 或 publish 中一个主门禁；不要机械串行重复全部门禁。具体风险表、缓存和模拟器规则见
   LOCAL_WORKFLOW.md。
6. 源码修改完成后运行 codegraph sync；纯文档修改不需要同步索引。最后运行 git diff --check，记录从
   第一次写文件到最终检查的总耗时和 .workflow-cache/latest-workflow-timing.tsv 中的阶段耗时。
7. 代码修改通过对应门禁后必须创建 Git 提交，提交信息必须使用中文；提交成功后必须立即将当前分支
   分别推送到 Gitee `origin` 和 GitHub `github`，两个远端都成功才算完成。只有用户明确要求暂缓提交
   或推送时才例外。

## 2. 项目边界

通过 SSH 连接一台或多台服务器，在无 PTY 的 exec channel 中启动 Codex、OpenCode 或 Claude Code，
将事件渲染为共享的移动端工作界面。Codex 使用 app-server JSONL，OpenCode bridge 转换 REST/SSE，
Claude Code bridge 转换已安装 CLI 的 stream-json/control 协议。三种 Agent 按 lane 隔离，复用会话列表、
Work 页面、审批、缓存和恢复状态机；各自的可见操作由 capability 决定。

当前已经接入并应按“已完成”理解的能力包括：

- 多服务器 Profile、严格 SSH 指纹确认、密码/私钥认证、连接状态和 CPU/内存/磁盘/网络指标；
- Codex JSONL、OpenCode bridge 和 Claude Code bridge 的握手、会话列表/搜索、新建、恢复、历史处理、有界
  事件解析和各自模型目录；
- Work 页面发送/停止、审批和用户输入、权限模式、会话级模型/思考强度、草稿、上下文用量、压缩、
  回退、归档、重命名、代码审查和线程目标；
- 时间线 reducer（消息、思考、计划、命令、文件修改、工具、图片和协作活动）、图片预览/保存、
  generation 过滤以及按 lane 的会话缓存；
- 本地图片/文件选择、有界本地暂存、实际发送时才 SFTP 上传；Codex/OpenCode/Claude Code 共用多消息
  FIFO 队列，支持文字/附件、删除、编辑和显式“引导”，上传失败保留内容并复用已成功文件；
- Markdown 中的远程绝对文件链接、安全 SFTP 流式下载，以及 Android 系统文件选择器导出；
- 独立 SSH PTY 终端（每台服务器独立 channel、xterm-256color、bounded scrollback）和 SFTP 文件管理
  （浏览、上传、下载、重命名、删除、复制/移动）；
- Android 后台连接保护（前台 Service、partial wake lock）、回合完成通知/去重/点击直达，以及可选的
  Debug 日志采集、崩溃记录、脱敏、轮转、预览和系统分享；
- Android 应用内更新：启动自动检查与手动检查 Gitee 稳定 Release、SemVer 比较、更新日志、忽略版本、
  可恢复的 DownloadManager 下载进度、浏览器手动下载、未知来源授权后的系统 APK 安装，以及包名/版本/稳定签名校验；
- Agent 首次成功连接时的一次性工作目录提示、SFTP 目录浏览、确认保存和设置菜单手动重开；
- Codex 与 OpenCode 版本运行时探测、当前 SSH 用户目录隔离安装、HTTP/HTTPS 下载代理、流式安装
  进度、最小化/失败重试、安装后复检和自动连接，以及只触碰当前用户托管路径的卸载脚本；Claude Code
  版本列表和当前 SSH 用户 CLI 的升级/降级也已接入，保留原有登录与配置；
- Codex、OpenCode 与 Claude Code 全局配置读取/保存、真实 API 连通性测试、OpenCode 自定义模型同步，以及按服务器 +
  Agent 的本地默认值持久化。

仍未形成可交付端到端验收的部分必须明确标为“缺口”：本轮 Flutter test、新 debug APK 和高分辨率
模拟器启动回归已经通过，但尚未在授权真实服务器验证 OpenCode 固定版本下载/安装/卸载、真实
Provider/API、长时 turn/steer/interrupt、断线和后台行为，也未在真机完成应用内更新的下载、未知来源授权
与覆盖安装。Codex 子 Agent 独立 thread 导航/父子返回栈已经接入 Flutter，但仍需真实设备长时回归。
Codex/OpenCode 自动安装、Claude Code 首次安装、现有 CLI 版本切换与连接组件安装，以及共享终端、文件管理、后台保护、完成通知和
Debug 日志已经有 Flutter/Android 实现，
但仍需在目标设备上做权限、厂商后台限制和长时运行回归；不要因为代码、纯单元测试和启动 smoke 已通过，
就把真实服务器或系统安装流程写成已完成。

下列内容不属于仓库提交内容：真实服务器密码、私钥、Codex 登录缓存、OpenAI API key、FRP token、
本机 .workflow-cache/、.codegraph/ 索引和本地资料目录 codex-manual-markdown (8)。不要把它们
写进日志、截图、文档或 Git。

## 3. 当前目录与职责

| 路径 | 当前职责 | 状态 |
| --- | --- | --- |
| flutter_app/lib/main.dart | Flutter 进程入口、ProviderScope | 当前运行 |
| flutter_app/lib/src/app/codex_remote_app.dart | MaterialApp、全局错误 Snackbar、页面动画和 Back 行为 | 当前运行 |
| flutter_app/lib/src/app/app_controller.dart | Riverpod StateNotifier；Profile、SSH、Agent lane、会话恢复/缓存、模型目录、Work 状态和持久化编排 | 当前运行 |
| flutter_app/lib/src/app/app_controller_message_queue.dart | AppController 同库队列编排；按服务器/Agent/线程排队、明确终态调度、编辑/删除/引导、发送失败保护 | 当前运行；队列和附件正文仅在内存中 |
| flutter_app/lib/src/app/app_controller_thread_title.dart、flutter_app/lib/src/agent/thread_title.dart | 新会话首次发送后的异步智能标题、请求/响应校验和手动改名竞态保护 | 当前实现；失败保持原名，不插入聊天回合 |
| flutter_app/lib/src/app/request_usage_controller.dart、flutter_app/lib/src/domain/request_usage.dart | 独立用量状态、单次请求身份/指标归一化、去重、日期筛选及有界保留 | 当前运行；消费实时用量，非回合计时或账单 |
| flutter_app/lib/src/persistence/request_usage_store.dart | 本机请求统计元数据、独立 isolate 编解码、串行原子落盘和读取失败保护 | 当前运行；不保存正文、地址或凭据 |
| flutter_app/lib/src/domain/models.dart | Freezed/JSON 领域模型、Agent/线程/时间线/审批/上下文，以及安装/工作区/全局设置状态 | 当前与预留并存 |
| flutter_app/lib/src/domain/thread_ordering.dart | 会话更新时间单位归一化、稳定降序排列；页面时间标签与排序共用 | 当前运行 |
| flutter_app/lib/src/domain/model_catalog.dart | 自定义模型 ID/名称/token 上限归一化、远端/自定义目录合并、隐藏、编辑恢复与 API 模型选项映射 | 当前运行；供控制器和展示层共用 |
| flutter_app/lib/src/agent/codex_model_catalog.dart | 校验 CLI 内置模型 ID，按实际发送的模型 ID 过滤 Codex 目录，处理无中继的兼容路径 | 当前运行 |
| flutter_app/lib/src/persistence/profile_store.dart | 加密 Profile 存储、边界归一化、旧原生数据迁移 | 当前运行 |
| flutter_app/lib/src/ssh/server_connection_manager.dart | 每个 profileId 一个主机客户端、锁和 generation | 当前运行 |
| flutter_app/lib/src/ssh/ssh_server_client.dart | dartssh2 socket、认证、指纹、有界 exec、stdin 脚本、长任务逐行输出、SFTP/PTY 能力 | 当前运行；配置和安装脚本不会进入 SSH 命令参数 |
| flutter_app/lib/src/agent/remote_agent_client.dart | Agent 中立连接、事件、列表、回合、会话变更、全局设置和可选运行时契约 | 当前运行；Codex/OpenCode/Claude Code 共用，能力由各 adapter 声明 |
| flutter_app/lib/src/agent/remote_bootstrap.dart | Codex/Node 固定版本、Linux 探测、安装/卸载脚本、代理校验和进度解析 | 当前运行；仅管理当前 SSH 用户目录 |
| flutter_app/lib/src/agent/codex_agent_client.dart | Codex JSONL、pending RPC、独立 SSH exec channel、回合/审批/会话变更、运行时、全局配置和远端 API 模型列表 | 当前运行；脚本经 SSH stdin 执行 |
| flutter_app/lib/src/agent/codex_global_settings.dart | Codex `config.toml`/认证/代理脚本、Provider URL 与 `supports_websockets` 传输策略、解析、校验、真实 API 测试与兼容 `/models` 请求脚本 | 当前运行；仅修改远程用户全局文件 |
| flutter_app/lib/src/agent/opencode_agent_client.dart | OpenCode adapter；托管 bridge 命令、运行时、全局设置、Provider 模型映射和自定义模型同步 | 当前运行；复用 Codex JSONL 传输、reducer 和共享状态机 |
| flutter_app/lib/src/agent/open_code_bootstrap.dart | 固定 OpenCode/共享 Node 探测、两阶段安装、bridge hash 校验和范围受限的卸载 | 当前运行；仅管理当前 SSH 用户目录下的 OpenCode 内容 |
| flutter_app/lib/src/agent/open_code_bridge_asset.dart | 将打包的 OpenCode bridge 作为受校验安装输入加载 | 当前运行 |
| flutter_app/lib/src/agent/npm_version_catalog.dart | 解析 npm 稳定版本，按数值排序、去重和限制数量 | 当前运行 |
| flutter_app/lib/src/agent/remote_version_catalog.dart、ui/version_network_field.dart | 通过 SSH 在服务器上查询 CLI 版本，提供服务器直连、服务器代理和设备直连选择 | 当前运行 |
| flutter_app/assets/opencode-bridge.cjs | OpenCode REST/SSE 到 Agent JSONL 的远端兼容 bridge | 当前运行；只监听远端 loopback 随机端口并启用随机 Basic Auth |
| flutter_app/lib/src/agent/claude_code_agent_client.dart | Claude Code adapter，复用共享 JSONL，独立启动环境 | 当前运行；Linux SSH |
| flutter_app/lib/src/agent/claude_code_bootstrap.dart | 探测已有 Claude CLI/Node，按 Profile 版本升级/降级 CLI 并校验、安装连接组件 | 以当前 SSH 用户权限更新现有安装及 App 连接组件，不用 sudo，不改登录或配置 |
| flutter_app/lib/src/agent/claude_code_bridge_asset.dart、flutter_app/assets/claude-code-bridge.cjs | 打包资源及 Claude stream-json/control 到共享会话协议的转换 | 当前运行；App 创建的历史单独持久化 |
| flutter_app/lib/src/agent/agent_connection_manager.dart | `profileId + AgentKind` lane、锁、generation 和状态 | 当前运行 |
| flutter_app/lib/src/agent/codex_protocol.dart | JSONL 编解码、兼容 payload 解析和有界字段 | 当前运行 |
| flutter_app/lib/src/agent/thread_session_cache.dart | 每个 Agent lane 的有界会话/时间线/上下文内存缓存 | 当前运行；由 AppController 接入 Work 恢复 |
| flutter_app/lib/src/ssh/server_metrics.dart | Linux CPU、内存、磁盘和网络采样脚本及有界结果解析 | 当前运行 |
| flutter_app/lib/src/ssh/server_status.dart、flutter_app/lib/src/domain/server_status.dart | 详情页专用 Linux 采样、计数器差分和快照 | 当前运行 |
| flutter_app/lib/src/app/server_status_monitor.dart | 状态概览及子页在前台时调度单路采样、检查 SSH 连接、维护最近五分钟曲线 | 当前运行 |
| flutter_app/lib/src/ui/server_status_screen.dart、server_status_charts.dart、server_status_sections.dart | 状态详情入口、实时曲线和可折叠的资源明细 | 当前运行 |
| flutter_app/lib/src/ui/server_status_share.dart | 预览、复制数值摘要、按用户操作分享 PNG | 当前运行 |
| flutter_app/lib/src/ui/server_process_screen.dart、server_process_view.dart | 进程页生命周期、筛选、排序、详情和操作确认 | 当前运行 |
| flutter_app/lib/src/domain/server_process.dart、flutter_app/lib/src/ssh/server_process.dart | 短期进程快照、Linux 采样和信号发送 | 当前运行 |
| flutter_app/lib/src/ui/server_detail_screen.dart、server_detail_app_bar.dart | 详情子页共用的前台调度、连接校验和刷新选项 | 当前运行 |
| flutter_app/lib/src/ui/server_storage_view.dart、server_system_view.dart | 存储、定时任务、服务、用户与组的只读列表和详情 | 当前运行 |
| flutter_app/lib/src/domain/server_storage.dart、server_system.dart 和 flutter_app/lib/src/ssh/ 下的同名文件 | Linux 设备、任务、服务与本地账户的数据结构及采集 | 当前运行 |
| flutter_app/lib/src/ui/server_screen.dart | 服务器列表、设置编辑、私钥导入、连接遮罩和外链 | 当前运行 |
| flutter_app/lib/src/ui/thread_list_screen.dart | Codex/OpenCode/Claude Code lane 切换、搜索/刷新、真实会话列表、新建入口、运行状态、工作目录、Agent 配置、终端和文件管理入口 | 当前运行；三种 Agent 均由真实 adapter 驱动，配置入口按 capability 显示 |
| flutter_app/lib/src/ui/agent_settings_dialog.dart | 服务器实际配置、草稿 URL/Key/代理模型获取与下拉选择、模型/effort、Codex 自定义 Provider 的 WebSocket/HTTPS 传输选择、带动画的真实测试、回显和保存确认 | 当前运行；Codex/OpenCode/Claude Code 后端均已接入 |
| flutter_app/lib/src/ui/remote_setup_dialog.dart | 运行时信息、代理输入、总体/下载进度、失败重试和安装中最小化；代理聚焦时收起运行时信息 | 当前运行；IME 安全，与旧 Compose 聚焦行为一致 |
| flutter_app/lib/src/ui/workspace_picker_dialog.dart | 当前远端路径、父/子目录浏览、加载/错误显示和目录确认 | 当前运行 |
| flutter_app/lib/src/ui/work_screen.dart | 当前线程时间线、Composer、附件选择/上传、审批、模型/自定义模型管理/权限、会话操作、图片预览/保存、远程文件保存、上下文环和子 Agent 子会话入口 | 当前运行 |
| flutter_app/lib/src/ui/request_usage_summary.dart、flutter_app/lib/src/ui/usage_history_screen.dart | 处理中单行指标、整块点击入口、请求明细/汇总、四种日期筛选和确认清空 | 当前运行；列表设置也可离线进入 |
| flutter_app/lib/src/ui/sub_agent_presentation.dart | 子 Agent 活动分组、稳定身份色、独立状态映射和终态保护 | 当前运行；由 WorkScreen 接线 |
| flutter_app/lib/src/ui/model_selection_presentation.dart | wire 模型名、当前模型匹配、思考强度和模型容量展示映射 | 当前运行；由 WorkScreen 接线 |
| flutter_app/lib/src/app/profile_scoped_back_stack.dart | 按 profile + Agent 隔离的父子会话返回栈、pending pop 幂等和清理 | 当前运行 |
| flutter_app/lib/src/ui/work_content.dart | Codex 图片结果识别、文件名和 MIME 辅助 | 当前运行 |
| flutter_app/lib/src/ui/markdown_links.dart | HTTP/HTTPS Markdown/裸链接和远程绝对文件路径的内部安全链接 | 当前运行 |
| flutter_app/lib/src/platform/local_file_exporter.dart | Android 文件导出 MethodChannel 抽象和分块会话 | 当前运行 |
| flutter_app/lib/src/platform/windows_local_server_client.dart | Windows 本地 Host、原生 Codex/OpenCode 进程、安装、工作区/附件和用户配置/API | 已实现；不依赖 WSL/SSH，待 Windows x64 实机验收 |
| flutter_app/lib/src/agent/codex_host_capabilities.dart | Host 原生 Codex/OpenCode 运行时与配置可选能力 | SSH 脚本和 Windows Dart 实现共用 Agent adapter |
| flutter_app/lib/src/platform/background_connection_bridge.dart | Flutter 到 Android 前台连接保护 Service 的启停桥接 | 当前运行；平台失败隔离 |
| flutter_app/lib/src/platform/turn_completion_notifications.dart | 回合完成通知、bounded 去重、子 Agent 过滤和点击深链 | 当前运行；通知权限/插件失败降级 |
| flutter_app/lib/src/platform/diagnostic_logger.dart | 有界内存 Debug 日志、边界 gzip 保存、崩溃记录、脱敏、轮转及压缩导出 | 当前运行；普通日志需显式开启 |
| flutter_app/lib/src/platform/app_update_manager.dart | Gitee Release 检查、SemVer/资源筛选、忽略版本持久化、下载/安装状态机和 Android MethodChannel 抽象 | 当前运行；只在 Android 自动检查 |
| flutter_app/lib/src/ui/diagnostic_log_sheet.dart | Debug 日志预览、复制、清空、分享和关闭 Debug | 当前运行 |
| flutter_app/lib/src/ui/app_update_dialog.dart | 更新日志、下载进度、浏览器手动下载、后台继续、忽略版本、失败重试和安装操作 | 当前运行 |
| flutter_app/lib/src/ssh/terminal_manager.dart | 每 profile 独立 SSH PTY、输出历史、resize、重试和 generation 隔离 | 当前运行 |
| flutter_app/lib/src/ui/terminal_screen.dart | 旧版黑绿 xterm、复制/粘贴、两排快捷键、重连、隐藏和显式关闭 | 当前运行 |
| flutter_app/lib/src/ui/file_manager_screen.dart | SFTP 文件浏览、上传/下载、重命名、删除、复制/移动和 SAF 保存 | 当前运行；尚需真机回归 |
| flutter_app/android/app/src/main/kotlin/top/asdb/agent/ConnectionForegroundService.kt | Android 前台连接保护通知、partial wake lock 和粘性进程恢复 | 当前运行；`START_STICKY`，强制停止/厂商限制除外 |
| flutter_app/android/app/src/main/kotlin/top/asdb/agent/DiagnosticLogBridge.kt | Java/Native/ANR 历史退出恢复、主线程 watchdog、原生日志轮转与脱敏 | 当前运行；Android 11+ 使用 `ApplicationExitInfo`，旧系统使用进程标记兜底 |
| flutter_app/lib/src/ui/server_metrics_strip.dart | 两个列表共用的紧凑资源指标和点击详情 | 当前运行 |
| flutter_app/lib/src/ui/theme.dart | Flutter 主题和产品色值 | 当前运行 |
| flutter_app/android/app/src/main/kotlin/.../MainActivity.kt | legacy Profile、file_export、background Service、app_update 和 local_linux MethodChannel | 当前运行；负责旧 Profile 导入、SAF 分块文件导出、服务启停、连接期 FlutterEngine 保留、系统下载/安装及本机 Linux 桥接 |
| flutter_app/android/app/src/main/kotlin/.../LocalLinuxManager.kt | ARM64 PRoot Debian 生命周期、下载校验、解压和回环 SSH | 当前实验能力；只支持 ARM64 Android |
| flutter_app/android/app/src/main/AndroidManifest.xml | Android 权限、Activity、前台 Service 和应用名 | 当前运行；包含联网、通知、wake lock、dataSync 和未知来源安装声明 |
| flutter_app/lib/src/domain/models.freezed.dart、models.g.dart | 生成代码 | 不要手工编辑 |
| flutter_app/test | Flutter 单元测试和 Widget 测试 | 当前门禁 |
| app/ | Kotlin/Compose、Codex 协议、终端、文件管理等旧实现 | 历史参考，不是入口 |
| server、protocol、scripts | 服务器辅助工具、版本资料、构建/测试/发布 | 独立辅助层 |
| keystore | 稳定签名身份 | 严禁替换 |
| docs/UI_SPEC.md | 视觉和交互契约 | 参考；当前实现边界以本文为准 |
| docs/LOCAL_WORKFLOW.md | 本地构建、模拟器和发布命令 | 当前流程 |

修改 models.dart 后，只有在需要更新生成文件时才运行：

~~~bash
cd flutter_app
dart run build_runner build --delete-conflicting-outputs
~~~

生成文件的变更必须和源模型同一任务审查；不要为了格式化而重新生成无关内容。

## 4. 当前运行时架构

~~~text
main.dart
  |
  +-- ProviderScope
        |
        +-- CodexRemoteApp / _AppRoot
              |
              +-- ServerScreen <------ AppUiState ------ AppController
              +-- ThreadListScreen                             |
              +-- WorkScreen                                   +-- SecureProfileStore
                                                               |     |
                                                               |     +-- flutter_secure_storage
                                                               |     +-- legacy MethodChannel (Android)
                                                               |
                                                               +-- ServerConnectionManager
                                                                     |
                                                                     +-- DartSshServerClient
                                                                           |
                                                                           +-- dartssh2 / SSH socket
                                                                           +-- bounded exec/metrics/SFTP/PTY
                                                                           +-- TerminalManager (profile PTY lanes)
                                                                     |
                                                                     +-- WindowsLocalServerClient (Windows EXE)
                                                                           +-- Process / native file system / HttpClient
                                                                           +-- codex.exe app-server --listen stdio://
                                                               +-- AgentConnectionManager
                                                                     |
                                                                     +-- CodexAgentClient
                                                                     |     +-- dedicated DartSshServerClient / SSH socket / JSONL exec
                                                                     +-- OpenCodeAgentClient
                                                                     |     +-- dedicated DartSshServerClient / SSH socket
                                                                     |     +-- bundled bridge -> loopback OpenCode serve
                                                                     +-- ClaudeCodeAgentClient
                                                                           +-- dedicated DartSshServerClient / SSH socket
                                                                           +-- bundled bridge -> installed Claude CLI stream-json/control
              +-- platform bridges: foreground service, local notifications,
                  diagnostic logger, Android SAF file export and app update
              +-- AppUpdateController -> Gitee Release API
                                      -> app_update MethodChannel -> DownloadManager/installer
~~~

AppController 是 SSH、Agent 和工作区业务的唯一编排点；独立的 `AppUpdateController` 只管理应用自身版本、
Release 检查和系统下载/安装，不进入 profile 或会话状态。Widget 可以保留弹窗、草稿编辑和焦点等短生命周期状态，
但不能自己复制一份长期 Profile 或连接状态。连接状态通过 ServerConnectionManager.stateChanges
流回控制器，再由 AppUiState.connectionStates 按 profile 更新页面；资源采样通过独立的
serverMetricChanges 流回 AppUiState.serverMetrics，不得把采样失败写成全局连接错误。

Windows EXE 使用固定 `agent-local-windows` Profile 和 `WindowsLocalServerClient`，不经过 SSH 或 WSL。
该 Host 实现 Codex 和 OpenCode 的本地进程、运行时安装、用户配置/API、工作区目录、附件、图片和文件下载。
`CodexAgentClient` 把本地 `Process` 适配成既有 `CodexSession`，initialize、RPC、JSONL、有界解析、审批、
reducer、缓存和页面状态均与 SSH Codex 共用，不允许复制 Windows 专用 Agent 协议栈。OpenCode 复用同一
`CodexAgentClient` JSONL 层，由本机 Node 启动打包 bridge，bridge 再启动 OpenCode loopback 服务；普通
SSH Profile 在 Windows 仍保持可用。

当前页面选择逻辑：

~~~text
AppScreen.servers  -> ServerScreen
AppScreen.threads  -> ThreadListScreen
AppScreen.work     -> WorkScreen
AppScreen.agentWork -> WorkScreen（与 Work 共用页面；标题、返回方向和会话状态按子 Agent 独立处理）
AppScreen.fileManager -> FileManagerScreen
AppScreen.terminal -> TerminalScreen
AppScreen.serverStatus -> ServerStatusScreen
~~~

AnimatedSwitcher 提供前进/返回的淡入滑入动画。Work 顶部返回按钮调用 `backToThreadList`；文件管理通过
确认关闭返回会话列表，系统返回只上行一级目录，在根目录停留；终端调用 `closeTerminal`。系统 Back 由根 `PopScope` 处理服务器 ->
会话列表 -> Work/文件/终端的页面层级；Work 内的子 Agent 使用独立 thread、父快照栈和嵌套返回。连接、指纹
确认和需要阻断交互的操作期间由遮罩或页面状态阻止重复操作。

## 5. 当前状态模型

AppUiState 是 Flutter 展示状态，字段分为：

| 类别 | 当前字段/含义 | 真实状态 |
| --- | --- | --- |
| 服务器 | profiles、selectedProfileId、connectionStates、serverMetrics | 已使用 |
| 连接流程 | pendingFingerprint、loading、error | 已使用 |
| 页面 | screen、subAgentBackNavigation、debugModeEnabled | `screen` 与子 Agent 返回动画方向已使用；Debug 开关已连接持久化日志 |
| Agent lane | agentConnectionStates、activeAgent、activeAgentCapabilities、agentThreadLists、agentModelLists、agentLoadingStates | Codex/OpenCode/Claude Code 均已使用并按 lane 隔离；不支持的目录保持为空 |
| 当前会话 | threads、activeThread、timeline、olderTurnsCursor、activeTurnId、running、turnTiming、aggregateDiff | 三种 Agent 共用 Work 链路；具体操作按 capability 开关 |
| 会话控制 | models、selectedModel、selectedEffort、approvalMode、sandbox、approval、approvalQueue、activeGoal | 三种 Agent 共用；模型和 effort 按 lane、会话独立选择，其他操作按 capability 显示 |
| 草稿/附件/上下文 | composerDraft、attachments、attachmentUploading、composerClearNonce、tokenUsage | 已使用；待发附件只属于当前活动会话，不长期持久化 |
| 待发送队列与发送反馈 | queuedMessages、messageSending | 按 profile + Agent + thread 投影；空闲立即发送不显示队列行，上传/发送确认中按钮旋转禁用；支持多条待发、编辑和失败恢复，不写入历史或 Profile JSON |
| 工作区 | workspacePickerVisible、workspaceLoading、workspaceCurrentPath、workspaceParentPath、workspaceDirectories、workspaceError | 已接入首次提示和手动目录浏览 |
| 文件管理 | fileManagerProfileId、fileManagerLoading、fileManagerCurrentPath、fileManagerEntries、clipboard、operation、error | 控制器和 `FileManagerScreen` 已接入；按 profile/generation 校验 |
| 安装/全局设置 | remoteSetup*、agentSetupStates、agentSettings*、apiModelOptions* | Codex/OpenCode 运行时与全局设置已接入；Claude Code 按版本探测、确认首次安装或升级/降级、安装/卸载连接组件并读取/保存原生 URL、Key、默认模型和 effort |
| Agent 版本目录 | codexVersions*、openCodeVersions*、claudeCodeVersions* | 三个独立目录、加载状态与错误；本地保留已选版本，不因目录失败中断连接 |

应用自身更新不属于 `AppUiState`：`appUpdateProvider` 持有独立 `AppUpdateState`，记录已安装版本、检查中、
可用 Release、是否自动提示和 DownloadManager 状态。不要把它混入某个服务器 profile，也不要把远程
Agent 运行时或连接组件安装状态与手机 APK 更新状态混为一谈。

请求消耗统计同样独立于 `AppUiState`：`requestUsageProvider` 持有本机 `UsageHistoryState`，
`AppController` 在实时事件入口观测用量，Widget 只按当前服务器、Agent、Provider 和线程选择最近一笔。
统计页使用普通 Navigator 路由，不改变连接、活动会话、输入草稿或正在运行的回合。

ServerProfile 当前保存名称、主机、端口、用户名、密码/私钥、指纹、工作目录、代理、权限模式、
`remoteCommand` 和 Agent 偏好。新增字段必须有默认值并保持旧 JSON 可解析。`AgentCapabilities` 描述
adapter 可以承载的协议能力，不代表所有 Agent 支持相同操作；默认 factory 当前分别创建
`CodexAgentClient`、`OpenCodeAgentClient` 和 `ClaudeCodeAgentClient`。Codex 的 `subAgents` 同时控制协作活动投影和独立 child
thread 导航；OpenCode 支持模型、两种 API 协议、effort、审批、重命名、停止、steer、压缩和全局设置，
但 rollback、review、thread goals、subagents 和 archive capability 当前关闭，UI 必须据此隐藏操作。

`StoredProfiles` 已持久化草稿、会话模型/思考强度偏好和回合计时，键统一为：

~~~text
profileId + NUL + stable Agent key + NUL + threadId
~~~

最近时间线及 TokenUsage 使用有界压缩加密文件缓存，审批队列和写入权限不持久化。
缓存只能提前显示历史，不能凭磁盘记录恢复操作权限。任何新增会话级数据必须先确定隔离键，不能退化
成所有服务器和会话共用的全局单值。

## 6. Profile 持久化和迁移

SecureProfileStore 的关键行为：

1. 读取加密键 profiles_v2；解析失败降级为空配置并保留错误边界。
2. 若没有 v2，调用 Android MethodChannel top.asdb.agent/legacy 读取当前包内旧格式 profiles_v1。
3. 成功解析后写入 v2，并写迁移标记 profiles_v1_migration_complete=1，再清理旧值。
4. 每次读写都执行 normalizeStoredProfiles：去重 ID、补默认名称/用户名、限制端口、限制草稿和
   复合键数量，并保留有效的 selected profile。

Android 端只负责旧 EncryptedSharedPreferences 的读写桥接；Flutter 端负责 JSON 解码和新格式保存。
不要让新业务继续直接读取旧 Kotlin Preference 名称。

SSH 主机连接身份包括 host、port、username、认证方式、密码/私钥和指纹；这些字段变化时
`ServerConnectionManager` 替换客户端，`AppController` 清理该 profile 的缓存、草稿、会话偏好和完成
计时。Agent lane 在此基础上还把 `remoteCommand`、workspace 和该 Agent 的版本纳入身份。
`codexVersion`、`openCodeVersion`、`claudeCodeVersion` 分别持久化；旧 Profile 自动补默认值。
只修改版本时，仅替换该 Agent lane、废弃该 lane 的旧探测和缓存复用资格，不断开 SSH 或其他 Agent。
名称、代理、workspace 等展示/运行参数不会单独替换 SSH 客户端；其中
workspace 会在启动命令和 turn 参数中使用；Profile 的 `proxyUrl` 用于安装/下载流程，Codex 全局配置页的
代理则写入远程 `codex-remote.env` 并由 managed wrapper 在启动前加载。
删除 Profile 必须同时删除其 SSH/Agent 连接和所有 profile 前缀数据，不能影响其他服务器。

## 7. SSH 连接生命周期

### 7.1 指纹和认证

连接分两步：

1. probeFingerprint 建立短暂 SSH socket，拒绝 host key 但捕获规范化的 SHA256: 指纹。
2. 用户在不可绕过的对话框核对后，保存指纹并执行正式连接；正式连接只接受完全匹配的指纹。
3. 已保存指纹与服务器当前指纹不同时，显示旧/新 SHA-256 并要求再次确认；确认后替换指纹并自动
   重连，取消则保留旧指纹且不连接。

主机或端口改变会清空旧指纹。不能为了提高成功率自动接受未知主机，也不能在不同功能中复制一套
宽松的 SSH 配置。默认用户名归一化为 root，但生产环境仍推荐非 root 账户。

### 7.2 多服务器和 generation

ServerConnectionManager 为每个 profile 保存：

- 一个 RemoteServerClient；
- 一个 Lock，串行化该服务器的探测、连接和断开；
- 一个 generation，丢弃旧连接、旧关闭回调和配置替换后的异步结果。
- 至多一个进行中的资源采样请求；同一 profile 的重叠刷新复用该请求。

不同 profile 可以同时连接。选择 B 不会断开 A；断开 A 只改变 A 的状态。`ConnectionPhase` 枚举包含
disconnected、probing、connecting、installing、connected、failed；当前 SSH/Agent 连接使用除
installing 外的阶段，Agent 运行时安装和卸载使用 installing。

### 7.3 Dart SSH 客户端

DartSshServerClient 使用 dartssh2：

- 密码认证或 SSHKeyPair.fromPem 私钥认证；私钥密码只在连接调用内存中使用。
- Android 前台 Service 每 10 秒触发一次 SSH keepalive；握手/认证有超时，pending socket 可取消。
- host key 回调执行规范化的 SHA256 严格比较。
- run() 为独立 exec channel 收集 stdout/stderr，有最大输出字节数和超时，避免无界拼接导致 OOM。
- RemoteServerImageClient 用 SFTP 读取绝对路径图片，默认最大 20 MiB；读取前校验长度和完整性。
- RemoteServerAttachmentClient 将不超过 20 MiB 的附件分块写入 `$HOME/.codex-mobile/uploads`，失败时
  尽力删除半成品；`ServerConnectionManager` 在返回路径前再次检查 profile 身份和 generation。
- RemoteServerDirectoryClient 用 SFTP `realpath` 和 `stat` 确认目录，流式扫描最多 2000 个协议条目，
  过滤点目录、非目录和异常名称，稳定排序后返回绝对 current/parent/children；请求前后校验 profile
  身份、client 和 generation，断开或切换身份后的旧结果不得写回。
- RemoteServerFileClient 只接受最长 4096 字符的绝对路径；SFTP `stat(..., followLink: false)` 后拒绝目录、
  符号链接和特殊文件，默认最多 2 GiB，并以 64 KiB 分块顺序写给调用方。每个分块前后都检查 SSH
  profile 身份和 generation，断开、重连或配置替换会中止下载。
- disconnect/close 会同时清理已认证客户端、pending client 和 pending socket。

AppController 当前把 SSH 主机通道用于指纹、登录、资源采样、远程图片读取、附件上传、终端 PTY 和远程
文件管理；每个 Codex/OpenCode/Claude Code Agent lane 另建专用 `DartSshServerClient`。OpenCode 和 Claude Code 在该 transport 上打开
无 PTY bridge exec；Codex 默认使用旧版无 PTY stdio exec，只有显式启用 durable transport 时才转发远端私有 Unix socket。这个边界与
旧版 JSch 实现一致，Host 指标、SFTP、PTY 和心跳异常不能直接关闭正在工作的 Agent turn。Composer 通过系统 picker
读取本地图片/文件，复制为不可变的有界本地待发项，不在选择时访问服务器。空闲发送、排队轮到该消息或
点击“引导”时才上传到原 profile 的 SFTP 目录；队列捕获目标 `profileId + AgentKind + threadId`，
每个上传及发送步骤检查连接身份和代次。远程文件下载不把完整文件载入 Dart 内存，而是通过
`top.asdb.agent/file_export` MethodChannel 逐块写入 Android `ACTION_CREATE_DOCUMENT` 返回的 URI；
取消、写入失败或未完成会尽力关闭并删除半成品。长时间安装通过独立流式 `sh -s` capability
逐行回传进度；脚本正文和代理不会进入 SSH 命令参数。

### 7.4 服务器资源采样

server_metrics.dart 通过一个最长 15 秒、最大输出 64 KiB 的 SSH exec 读取 Linux /proc 和 df：CPU 与
默认路由网卡连续采样 1 秒，内存使用 MemAvailable，磁盘读取根文件系统。协议行为固定为：

~~~text
CODEX_METRICS|cpu|memory|disk|memoryTotalKiB|memoryUsedKiB|cores|
diskTotalKiB|diskUsedKiB|downloadBytesPerSecond|uploadBytesPerSecond
~~~

AppRoot 仅在 App 位于前台且当前页面是服务器列表或会话列表时轮询：服务器列表立即刷新所有已连接
profile，随后每 10 秒刷新；会话列表只刷新当前 profile。进入 Work 页面或切到后台后停止计时器。
断开、删除、掉线、关闭或连接身份变化会清除对应指标；旧 client/generation 的迟到结果必须丢弃。
采样失败保留 SSH connected 状态，只在该 profile 的 ServerMetrics.error 中记录简短原因。

会话列表网速右侧的“更多服务器信息”按钮打开当前 SSH 主机的独立详情页。原有数字点击提示保留，
本机 Windows Host 不显示 Linux 详情入口。App 在前台、当前界面为 AppScreen.serverStatus、SSH 可用
且未打开全局设置、配置或工作区选择层时，ServerStatusMonitor 持续只读采集。概览、各资源子页、
分享预览和进程确认框共用同一条概览采样任务。首帧和手动刷新读取完整信息。每次请求结束约 2 秒后
读取一次 CPU、内存、磁盘和网络计数器，距上次完整采样至少 15 秒才再带上进程、挂载点、TCP、
温度、GPU 和系统信息。速率按远端运行时长差分，首帧留空。概览按 ps 生命周期平均 CPU 排序，
只返回前五项的 PID、占用率和进程名，以及总数和运行数，不传命令参数。驱动不提供的指标不作零值显示。

概览使用已认证连接，每次执行限时 10 秒、输出上限 64 KiB，概览请求之间不重叠。采集失败保留上次结果，
10 秒后重试。切后台、离开、断连时停止详情调度并丢弃过期结果，恢复或换连接后重新建立基线。
仅在页面内存保留最近五分钟、最多 151 次采样。列表与后台的基础采样不调用详情脚本。
进出子页保留差分基线和轮询节奏，返回时图表直接显示期间采到的数据。跨后台等暂停区间不计算速率。
分享预览固定使用打开时的快照，用户点击后才复制文本或调用系统分享 PNG，省略主机名、地址、
进程和设备名。

CPU 核心固定每行六列，不足一行时从左侧第一列排起。每次概览采样在同一条 SSH 请求中按逻辑核心编号
读取 /proc/cpuinfo 的 cpu MHz，缺失时尝试对应 cpufreq/scaling_cur_freq（kHz），最多 256 个。
频率取系统报告值，标题显示本次有效读数的平均值。每张卡上行显示 GHz，下行并排显示编号和占用率。
某个核心没有有效读数时，该卡仍为上行编号、下行占用率，不填入平均值或历史频率。
曲线上方横向标签直接显示最新值，选定设备后
该指标的标签和曲线读取相同设备。磁盘占用默认选根挂载点，缺失时选择第一个可用挂载点。
标签与图表使用已有快照，点击或横滑不发起请求。概览的完整采样附带存储和系统计数，以及首个
失败服务的名称和可用退出码，快速采样沿用这些值。无权限或不支持时以缺失显示。

文件系统下的“存储”和系统与硬件下的“定时任务”“服务”“用户与组”使用独立只读子页。
与进程页共用 ServerDetailScreen，只额外读取当前项目的完整清单，默认手动刷新，可选
10、30、60 秒自动刷新。弹层遮挡和后台暂停清单刷新，过期连接的回包丢弃。完整列表不进入持久化或分享。
存储使用 lsblk、mdstat 和系统已支持的 ZFS 信息，限时 12 秒、512 KiB，工具缺失时降级。
维护仅显示工具、TRIM 定时器与容量提示，扩容候选不保证可直接扩容。
系统类页面限时 10 秒、1 MiB、最多 4096 条。定时任务只展示当前 SSH 用户的 crontab 计划和
短命令名，过滤参数和环境变量。服务范围是已加载的 systemd 服务，点击失败卡片预填服务名称。
用户与组取本地账户及组成员关系，管理员按 UID 0 或 sudo、wheel 组估算，不读取 shadow。

点击“进程”卡片进入独立路由。仅在进程页读取完整列表，默认手动刷新，可选每次
请求完成后隔 3、5、10 或 30 秒刷新。弹窗、切后台、退出和断连时停止进程列表调度。按名称、命令、
用户或 PID 搜索和八种排序都在本地完成。默认隐藏内核线程，“全部（含内核）”可显示。
列表采集限时 12 秒，最多 16384 项，传输上限 4 MiB，截断时提示。命令参数在远端限制长度并
隐藏常见敏感参数，进程表仅留在页面内存中。ps 不支持所需列时回退到 procfs 基本数据。
读写速率需连续两次采集到相同 PID、启动时刻和可读的 I/O 计数器。

操作仅限 TERM、KILL、HUP、STOP、CONT。确认弹窗显示主机、进程、PID 和用户，发送前再次检查
当前页面、快照对象和 SSH 连接代次。排除 PID 1、内核线程、僵尸和缺少启动时刻的进程。
使用当前 SSH 权限，在远端复核 /proc 启动时刻。优先使用 Python 的 pidfd，旧主机在 shell
信号调用前复核，仍存在极短的 PID 复用窗口。发送后重新读取列表，不把发送成功当作进程已退出。

### 7.5 SSH 终端（当前实现）

`TerminalManager` 为每个 `profileId` 维护独立的交互式 PTY。它复用已认证的主机连接，但为终端打开独立
`SSHSession.shell`，设置 `xterm-256color`，并对列/行、输入块、输出历史和事件缓冲设上限。每个 session
带 generation 和连接身份校验；服务器断开、Profile 身份变化或显式关闭会使旧 channel 失效，迟到输出不得
写入新终端。隐藏终端只隐藏页面并保留 PTY，关闭终端才释放 channel；用户可在断开/失败状态重试。
`TerminalScreen` 使用 xterm widget 恢复 bounded scrollback，终端 channel 不与 Codex JSONL、metrics 或
SFTP stdout 混用。

### 7.6 SFTP 文件管理（当前实现）

`FileManagerScreen` 通过当前 SSH profile 的 SFTP 能力浏览目录和文件，并支持多选、上级目录、新建文件夹、
上传、下载、重命名、删除确认、复制/剪切/粘贴（服务端复制/移动）。路径、文件名、大小和条目数量均有边界，目录/文件/
符号链接/特殊文件按类型处理；所有异步列表和操作按 profile、连接身份与 request id 校验，切换服务器或断开
不会把旧结果写回当前页面。下载经 Android `ACTION_CREATE_DOCUMENT` 和 `file_export` MethodChannel 分块
写入，失败/取消会清理半成品；文件管理是独立页面，不是 `ThreadListScreen` 的占位回退。

## 8. 当前 UI 行为

### 8.1 ServerScreen

- 首屏是服务器列表；没有 Profile 时显示添加入口。
- 每行显示钥匙图标、固定位置的连接状态点、服务器名、用户/连接状态和设置图标。
- 长按普通服务器行可拖动排序，拖动中浮起并高亮，接近视口边缘自动滚动；松手后通过既有加密 Profile
  列表保存顺序，重启后恢复。本机 Linux/Windows 面板固定，不参与排序；排序不切换当前服务器或重建连接。
- 未连接点击行先询问，确认后探测指纹；已连接点击行进入真实会话列表；断开按钮需二次确认。
- 连接/探测时显示全屏半透明遮罩，中央只显示转动圆环及下方“取消连接”按钮，不显示服务器名、
  “连接中”或连接阶段说明；保留不可见的读屏标签。遮罩只绑定 SSH 主连接阶段，不会因 Agent
  加载或成功后的过渡状态残留，成功后直接切换页面。
- 设置编辑支持名称、host、port、用户名、密码/私钥、私钥密码、指纹和工作目录等表单；私钥文件
  读取限制为 1 MiB，输入页使用 imePadding/可滚动布局。
- Codex/Agent 标题连续点击 10 次开启 `debugModeEnabled` 并持久化 Debug 日志开关；Debug 日志入口支持
  预览、选择性复制、清空、脱敏导出和系统分享，关闭 Debug 会停止普通事件记录但仍保留崩溃记录。
- 顶部版本区域使用随字体缩放的固定宽度，版本文字单行省略；检查中、版本长度和更新标记变化不得移动左侧推广按钮。
  显示当前 `PackageInfo` 版本；启动后自动检查 Gitee 稳定 Release，检查中显示小转圈，发现
  更新显示绿色状态点。点击版本区域可手动检查或重开更新弹窗，网络/格式错误只显示短提示，不影响服务器连接。
- https://ai2api.vip 通过 url_launcher 交给系统浏览器，不能改成内嵌 WebView。
- 首页推广框缩为 `108x36 dp`，保留名称和域名；窄屏或放大字体时使用图标入口，为左侧 Agent 标题留出空间。
- 每个已连接服务器显示 CPU、内存、磁盘和上下行合计网速；指标位置在无数据时保持稳定，-- 表示尚无
  有效采样，不代表服务器返回了零值。

### 8.2 ThreadListScreen（Agent 会话列表）

当前显示服务器标题、当前服务器的真实资源指标、Codex/OpenCode/Claude Code 三段控件、搜索、刷新和新建会话。
SSH 已连接后页面按需启动当前 Agent；当前 Agent 完成握手后显示对应 adapter 的真实
`thread/list` 会话，搜索（350 ms 防抖）和刷新会请求远端，运行中的会话显示固定尺寸转圈。点击会话
进入共享 Work 页面；终端图标打开独立 SSH PTY。只要主机已连接，就可以手动选择工作目录并打开远程
文件管理，全局配置入口按 capability 显示。三种 Agent 的连接、列表、模型和错误状态按 `profileId + AgentKind` 隔离。
顶部操作顺序与原版一致：终端、刷新、新建会话、设置、切换服务器；设置和切换服务器分别使用独立
弹窗，服务器弹窗显示连接状态、用户名/地址、当前选中标记和“管理服务器”入口。Agent 选择器使用
状态圆点和绿色选中边框，任务列表标题显示“最近任务/搜索结果”和当前筛选的总数量；会话行显示终端图标、
相对时间、预览、工作目录和来源。列表与右侧时间统一依据 `updatedAt` 降序排列，Codex 原生分页使用
`updated_at`；缓存展示、搜索及刷新/分页合并也按同一规则稳定排序。
如果远程 Agent 运行时或连接组件正在安装，最小化安装弹窗不会停止任务；对应 Agent 分段按钮显示独立
总体进度条和百分比，点击当前进度会恢复该 lane 的安装弹窗，不会重复启动下载。
点击 CPU、内存、磁盘或网络指标会显示同一个持久 Tooltip，包含 CPU 核心数和占比、内存/磁盘已用与
总量，以及上下行速度。

工作目录提示只在当前 Profile 的当前 Agent 首次成功连接后处理，单纯 SSH 登录或失败的 Agent 连接
不能消费提示标记。控制器在显示前立即持久化 `workspacePromptShown=true`；因此“稍后”、遮罩、系统
Back、目录读取失败或随后断线都不会在下次自动重弹，但齿轮菜单仍可手动打开。已保存 workspace 时
不弹窗但同样消费标记。同连接身份保存旧表单时必须保留已经为 true 的标记。浏览请求按递增 request
ID、profile、Agent、连接身份和 generation 校验；连续浏览只采用最后结果，切服务器/Agent、返回列表、
断开、删除和身份替换都会关闭弹窗并使旧结果失效。加载时只禁用确认，目录导航、“稍后”、遮罩和
Back 仍可操作；确认保存的是当前展示路径，不是某个目录行。首次打开目录时若配置或上次浏览的路径已不存在，使用该登录用户的主目录；浏览回退本身不改写配置。会话页的重试入口展示本次失败的主机或 Agent 原因，有缓存任务时仍可查看。

会话列表消费 `agentThreadLists[profileId + AgentKind]`，并通过 Agent 中立的可选分页契约消费远端
`nextCursor`。接近列表底部时自动加载下一页，控制器按 lane 保存游标、合并去重并丢弃刷新/搜索/断线后
的过期结果。Codex/OpenCode/Claude Code 每页最多请求 10 条。支持本版 relay 的原生 Codex 使用
`useStateDbOnly` 读取列表索引，避免逐个准备历史；未协商到此能力时保留普通列表请求。
短页和过滤后无可见行时仍提供“加载更多”，每次只读取一页，不自动下载全部列表。
分页进行中禁用按钮，失败可重试，搜索或服务器切换不会被旧分页完成事件解锁。
标题和数量固定在下拉区域外，手势只移动列表。总数来自适配器的 `totalCount` 或独立后台计数，
不能用当前页长度冒充总数；未取得总数时显示 `—`。Codex relay 按相同搜索、Provider、未归档条件在
服务器内遍历索引页，仅返回去重后的数量，不读取历史正文或把各页传给手机；计数最多 500 页/约 25 秒，
失败不返回部分总数、不阻塞首屏或停止请求。旧查询、刷新代次及连接代次的迟到结果不能覆盖当前数量。
Agent lane 意外断开时页面保留该 lane 的上次成功快照，但连接依赖的打开、刷新、新建等操作
保持禁用，避免回到前台时误显示“0 个任务”。`active/running/working/inProgress` 等运行态统一显示转圈；不支持分页的轻量适配器仍可只实现基础列表契约。不要在此页面临时实现一套只支持 Codex
的会话状态；新增状态必须复用 Agent 中立契约，并按 profileId + AgentKind + threadId 隔离。

默认会话列表同时持久化为有界的本地快照（仅标题、预览、目录和状态元数据，不包含对话正文），应用启动时
先恢复快照，再在后台刷新远端 `thread/list`；成功刷新后替换并保存快照。快照过期或损坏只影响首屏占位，
不会阻塞连接恢复，也不会把旧列表当成远端权威数据。

从服务器列表返回已连接服务器时，如果当前 Agent lane 仍然连接且已有线程快照，会直接复用缓存，
不会重复运行时探测、Agent 握手或 `thread/list`；断线恢复同样保留已有列表，只有没有任何快照的首次加载、
显式刷新和搜索变更才请求 `thread/list`。
模型目录独立异步加载，同一连接代次的请求去重；慢模型不阻塞列表，完成时使用最新 Profile 的模型设置。
进入列表不自动请求 CLI 版本目录，打开版本弹窗或点击其刷新时再读取。

从对话返回列表仍在后台更新摘要和排序，但已连接的 Agent 直接复用运行时，不再探测并递增连接代次。
同一 lane 的返回刷新间隔至少 10 秒，新建/归档后取消节流；手动刷新和搜索始终可主动更新。
列表刷新与对话恢复分别拥有加载/错误状态；列表请求尚未返回时可以打开已有会话，列表结果不能提前
解锁输入框或覆盖对话错误。连续点击同一会话去重，不同会话只采用最后一次导航；取消或切页后的结果不能退回列表。

齿轮菜单提供工作目录、当前 Agent 配置和当前 Agent 版本入口，文件管理由顶栏入口打开。
菜单还提供独立的“消耗统计”，SSH/Agent 离线时仍可进入本机记录；连接依赖的原操作继续灰显。
Codex、OpenCode、Claude Code 均可从版本弹窗刷新稳定版本列表并选择升级或降级；目录请求与错误独立，
请求失败仍可使用已保存版本。已连接的 SSH 服务器默认由服务器直连，也可选择服务器代理或手机直连。
弹窗可临时修改代理，关闭后不会改写服务器下载配置。Claude Code 明确提示直接修改服务器现有 CLI、保留登录配置。
配置项只在当前 Agent 已连接且声明
`globalSettings` capability 时可用；打开后先读取远程实际配置。保存会二次确认、更新该服务器该 Agent
的 `preferredModel/preferredEffort/testModel`，然后重连当前 Agent；测试只发起真实最小模型请求，不会
保存或断线。

### 8.3 WorkScreen（Agent 对话）

Work 页面由 Codex、OpenCode 和 Claude Code 共用，具体操作由当前 `AgentCapabilities` 控制：

- 支持定位分叉的 Codex 主会话，在每个确认成功完成的回合左下方提供双箭头；用户气泡靠右。失败、中断及状态不明的回合不提供分叉。
  确认后使用 `thread/fork(threadId, lastTurnId, excludeTurns: true)`，以原生回合 ID 为界（含本轮），新对话独立、文件仍共用。旧运行时不退回到复制整个会话。分页时按回合 ID 对齐原生状态，不以工具退出或条目数量推断。
  新分支用「原标题 (1)」这样的编号名。已有编号则继续递增，并跳过服务器列表里已占用的名字。名称写入新分支，不修改原对话或此前已存在的同名对话。
  分叉左侧的复制按钮只取所点回合最终一条 AI 回复，按原始 Markdown 写入剪贴板；不包含命令、思考过程或告警。只有预览时点击才按条目读取详情，未取得完整正文、内容受限或已经切换对话时不写入剪贴板。
  复制与分叉图标各 14 dp，点击区各 28 dp，靠左相邻。紧随其后的用户气泡与按钮顶部对齐、间隔 6 dp，可用满右侧剩余宽度。
  按钮仍操作前一轮；没有相邻用户消息时留在原回复下方，不越过提示、命令等条目。单独显示的用户气泡最多占视口宽度的 80%。

- 可写、空闲的 Codex 主会话在用户消息右下方提供编辑入口。原位编辑只改文字，图片可预览并按原顺序重发。
  取消不修改历史。发送前核对 `thread/items/list` 升序返回的回合首条用户消息、正文与附件，并在原主机只读验证文件。
  `app_controller_history_edit.dart` 通过 `thread/revert` 的 `beforeTurnId` 回退原回合及后续内容，清除对应缓存及旧计时，
  再由原会话发送队列执行 `turn/start`。回退成功但重发未确认时，保留修改内容及原附件供人工重试，有草稿时保留到暂停队列。
  旧服务不支持精确回退时提示升级。禁止用条数推算回退位置。同一回合中途引导、缺少原文的预览和无法还原的附件不单独编辑。

- 当前 Flutter 展示以旧 Compose `WorkScreen.kt` 的实际工作布局为视觉基线：顶部为返回、会话标题、工作目录副标题和更多菜单；
  助手 Markdown 直接铺在背景上，用户输入使用克制的表面容器；普通思考/计划是带搜索图标和折叠箭头的单行。
  同一回合的连续命令折叠为一张旧式圆角描边卡片，点整行即可展开或收起，箭头固定在右侧。
  一级标题跟随组内最近一条正在执行的操作，结束后显示 `运行了命令`。
  一级标题和展开列表里正在执行的命令共用「正在处理」从左到右的流光。单条命令展示执行结果。
  Codex 原生标记的读取、搜索、列目录分别显示书本、放大镜和文件夹，编辑文件使用铅笔图标。
  展开的命令列表显示有界的操作摘要，
  再点单条才展开或读取可滚动、可复制的 Shell 详情。命令组不跨其他条目或回合，流式追加及状态变化保持展开选择。
  图片工具统一使用双眼睛图标、`查看了图片` 和单行远程路径。不要把所有时间线条目重新套成同一种消息卡片。
- MCP 等普通工具默认折叠为名称、状态和箭头，点击标题展开或收起；流式输出和完成状态更新不改变用户
  当前的展开选择。折叠时不创建正文组件，展开后沿用有界、可选择复制的详情；图片工具保持原有预览入口。
- Composer 保持固定底部的一体化边框区域：输入框上方可显示附件，底部顺序固定为加号、更多、权限、上下文圆环、模型/思考强度、
  发送或停止圆形按钮。输入框最小高度稳定在约 72 dp，只有 Composer 外层 1 dp 边框，内部编辑区不得继承全局输入框填充或焦点边框；
  加号和更多按钮均固定 36 dp，权限按钮高 36 dp、最宽 64 dp，不能由 Material 默认 48 dp 点击区挤压右侧模型文字。IME 通过
  viewInsets 与时间线同帧移动，不能让键盘盖住输入框或让正文滞后。顶部更多菜单使用旧版 48 dp 行高和填充图标，宽度在
  `112-232 dp` 范围内按可见菜单项自适应；左下角附件菜单同样在 `112-184 dp` 范围内收缩。两个菜单统一使用与对话背景有明确层级差的深灰表面、描边和阴影。Debug 日志项仅在 Debug 模式
  开启时显示，并与普通会话操作之间保留分隔线。
- 当用户滚离最新消息时，跳转按钮居中悬浮在时间线和 Composer 之间；只在确实存在更新内容时显示，不能固定在右下角遮住命令卡片。

- 打开会话先显示内存或压缩加密的本地快照；有本地正文快照时，Codex 主会话先通过不带历史正文的
  `thread/resume` 校验 writer、Provider 和更新时间，再复用本地历史；只有元数据不匹配、校验失败或没有
  快照时才完整恢复。该校验不等待完整 Agent 列表加载，避免长对话打开被 SSH 往返和历史解析阻塞。
  只读/子会话始终读取服务器；
  进行中的同线程恢复请求跨页面进出复用，超时可保留过期快照作为回退；
- Codex 明确报告其他进程持有同一线程的 writer 时，改用有界 `thread/read` + `thread/turns/list`，
  保留主会话标题与历史，底部显示“已在另一个应用中打开”和重试。该状态由
  `AgentThread.isExternallyOwned` 随 lane 内线程缓存维护，不持久化、不依据运行状态猜测占用；
  页面和控制器共同阻止发送、停止、审批、权限/模型及会话修改，草稿保留。重试成功恢复输入，失败仍只读。
  只读页面保持当前路由并以有界轮询读取最新元数据和回合历史，不能要求用户返回列表后再进入才能看到进度；轮询不得恢复
  writer，也不得因为暂时读取失败覆盖最后一份可见快照。
- Composer 有文字或附件时始终显示发送按钮；只有正在对话且正文/附件都为空时显示停止按钮，停止仍需确认。
  空闲点击发送直接进入发送流程，运行中发送则加入当前会话的多条 FIFO 队列，不隐式引导或中断。
  上传附件和等待 start/steer 确认期间，按钮改为旋转刷新图标并禁用，防止重复点击；实时回合已开始但
  RPC 尚未确认时也保持旋转。空闲立即发送只复用内部派发互斥，不在可见队列中闪现；完成后恢复发送/停止，
  失败恢复正文与附件，已有新草稿或切页时则保留可重试的失败队列项。发送中仍可编辑下一条草稿，但确认前不能再次发送。
  队列只在匹配的回合明确成功结束后自动发送下一条，不能凭最终答案文本认定完成。
  Composer 上方显示紧凑待发消息，可删除、通过三点菜单编辑正文/图片/文件，或点击“引导”立即发送；
  编辑不改变顺序或覆盖主草稿，编辑中的队首暂停自动发送。显式引导在运行中使用 `turn/steer`，空闲时立即发送所选消息。
  队列按服务器、Agent 和线程隔离；切页不会把消息发到新会话，断线、主动停止或失败后保留并暂停，需用户确认重试。
  上传中停止会取消尚未派发的消息，不因没有远端 turn ID 而忽略；引导上传期间原回合结束时保留消息待确认，
  不发送过期 turn/steer。异步问题回答与普通队列共用同线程派发互斥，避免完成通知与回答请求并发开启两轮。
  服务器身份、工作目录、Agent 版本或 Provider 变化使旧队列失效，保留内容但禁止发到新配置；删除 Profile 清理所属队列。
  每线程最多 20 条，全局最多 100 条、正文总量 1 MiB 字符；队列只在当前 App 进程保留，不承诺进程被杀后恢复。
  实际上传完成后才插入 optimistic user row，`turn/start` 返回稳定 turn ID 后合并；事件 reducer 继续合并
  delta、命令输出、文件修改、思考/计划和完成状态；
- 命令、文件修改和权限保留底部审批面板；`item/tool/requestUserInput`（兼容 `tool/requestUserInput`）
  使用独立提问弹窗，显示多问题、选项说明、`isOther` 自定义回答和 `isSecret` 私密输入。
  全部问题填写后才可提交，不默认选择或自动发送答案；跳过回复空 answers 映射。
  `agentMessage` 携带 `delivery: async` 和 `questions` 时，时间线只显示标题与紧凑的“回答问题”入口，
  选项及自由输入放独立弹窗。新实时问题首次弹出一次，历史恢复不自动弹；关闭、返回或跳过只在本地收起，
  不发空消息、不停止模型，保留入口及填写草稿。只读和子 Agent 不可回答。提交使用带问题 ID 的
  `send_user_message_question_reply` envelope，经 `turn/steer` 或结束后的 `turn/start` 发送；
  不伪造同步提问 RPC 回复，不清空主输入框草稿、不携带其附件。失败保留弹窗输入，跨会话提交拒绝。
  历史回复显示问题与答案，隐藏原始 envelope 标签。
  弹窗适配竖屏、放大字体与软键盘，失败保留草稿供重试；服务器 `serverRequest/resolved`、断线或离开
  目标会话会关闭对应弹窗，不误关其他路由。权限 sheet 提供
  请求批准、替我审批、完全访问，启用完全访问需要二次确认；审批队列按
  `profileId + AgentKind + threadId` 分桶，迟到的其他会话请求不会覆盖当前面板，旧适配器缺少
  `threadId` 时仅使用 lane 级兼容回退；
- 模型面板按 `model.model` 发送真实 wire 名称，并兼容用 catalog `id` 恢复选中项；选择模型后面板保持
  打开。会话和设置页共用思考强度滑条，点按可选档，只有白色滑块内可以开始拖动，松开吸附并提交一次。
  普通档为蓝色，Ultra 为蓝紫渐变。仅在 Codex 当前模型明确声明 `persistent` 时显示独立 ∞ 按钮。
  点按后滑条与按钮合成深紫色条，气泡在条内独立往返，只重绘气泡层，系统关闭动画时静止。
  同一面板再次点按恢复之前的强度，重新打开面板后再退出则回到模型默认普通档。
  持续与普通档共用 `selectedEffort`，旧偏好 `persistent: true` 在读取时迁移为 `effort: "persistent"`。
  新回合只传一个 effort，排队时记录选择，派发时再次检查模型支持。运行计时旁的 ∞ 取自已接受回合的
  `TurnTiming.effort`，不跟随下一条消息的选档变化。淡紫高光沿双环连续移动，每两秒一圈，仅重绘图标。
  系统关闭动画时显示静态淡紫 ∞。输入栏的 ∞ 始终静止。模型和 effort 写入持久化的
  thread preference；模型管理页支持新增、编辑、删除自定义模型，以及隐藏/恢复远端模型。目录按
  profile + Agent 合并。Codex 只合并当前 CLI 的内置模型和用户手动保存的定义，同 ID 覆盖项继承内置档位。
  其他 Agent 仍可恢复远端标记为 custom 的条目。草稿按同一复合键 260 ms 防抖保存并在离开或父子会话切换前 flush。
- 仅在用户点击“新增模型”中的“获取”后，已连接且支持全局设置的 Agent 才通过服务器请求兼容
  `/models`。结果按 profile + Agent + request id + connection generation 校验后写入 `apiModelOptions*`。
  编辑器可按 ID/显示名筛选有限选项，选择后只回填模型 ID、空显示名和正值 token 上限，不会改写用户
  已填字段或持久化 API key；
- 顶部历史分页复用旧 Compose 的释放触发状态机：只读取列表顶部的真实 overscroll，不累计重复通知；
  手势可以从列表中间开始并在到达顶部后继续下拉，回拉到阈值以内会取消 armed，只有抬手时仍越过阈值
  才调用 cursor 分页。恢复完成后若没有更早游标，下拉显示“暂无更早消息”。释放到实际请求之间
  要复核当前服务器、Agent 和会话。时间线使用带固定尾部 center sliver 的 `CustomScrollView`，所有消息向上增长，
  底部原点固定为 `pixels=0`，不依赖懒列表的估算 extent 做首屏或分页位置补偿；“正在加载更多...”作为
  覆盖层显示，不参与滚动几何。不满一屏时按消息 sliver 的真实高度补足尾部空白，使普通对话内容从顶部开始；
  只有后台子 Agent 活动记录的会话不补这段空白，活动行贴近输入区，避免把短活动记录
  渲染成页面中间一大片空白。内容超过一屏后空白归零并继续保持最新消息位于底部。阅读旧消息时显示回到底部箭头；
- 上下文圆环只按服务器返回的 `last.total / modelContextWindow` 计算，中心显示已用百分比，点击显示已用/剩余 tokens；
  圆环和模型名称组成靠右的弹性区域，模型变长时向权限按钮方向扩展并单行缩放，不能因固定空白提前省略；有效
  TokenUsage 在 lane cache 中保留，返回同一会话可立即恢复；未知窗口显示 `?`，不猜比例；
- 只有正在处理时，耗时尾行右侧显示最近单次请求的输入、输出、缓存命中及首字延迟，单行使用小图标与数值；
  整块区域可点击进入“消耗统计”，完成后不保留该指标块。未知值显示 `—`，不影响原上下文圆环。
- Markdown 可选择文本，解析出的 HTTP/HTTPS Markdown link 和紧邻中文标点的裸 URL 显示蓝色，点击先确认
  后交给系统浏览器；标准 Markdown link 只显示 label，不把目标 URL 复制到正文；
- `[名称](/absolute/server/path)` 会转换成仅 App 内部识别的安全链接；PNG/JPG/WebP/GIF/BMP 路径点击后
  直接使用 Work 页图片查看器预览，其他文件才通过系统保存位置选择器流式下载。内部链接不会交给浏览器；
  同一 Work 页面一次只允许一个远程文件下载；
  图片工具统一显示“查看了图片”，点击通过 SFTP 预览，长按确认后用系统保存入口写入手机；
  最近 20 张预览图片共用最多 64 MiB 的原始字节内存缓存，按最近查看淘汰；相同请求共享下载，
  以服务器、连接实例/代数、路径及读取限制隔离，并在复用前核对远端大小和修改时间；缺少修改时间
  时重新读文件，失败不缓存。断线、配置身份变化、删除服务器和退出
  App 清理对应缓存。预览右上角“重新加载图片”跳过缓存，适用于同一路径被覆盖；缓存不跨进程持久化。
- 对声明 `subAgents` 的 Agent，时间线按事件原序显示图标、名称和动作单行，开始、完成和发送消息分别保留，
  不折叠成一个最新状态标签。存在有效 child thread ID 时点击进入只读 `AppScreen.agentWork`，
  Codex 使用 `thread/read` 和有界 `thread/turns/list`，不直接恢复或配置子任务。
  子页面标题为该 Agent 的名字和身份图标，底部留空，不显示 Composer、模型、权限、审批、提问弹窗或会话修改菜单。
  父代理发送消息显示为不可操作的“已向父代理发送消息”，不能将父线程计为新的子 Agent。
  Composer 上方不再显示“几个后台智能体”的数量面板；时间线中的子 Agent 活动、只读详情入口及实际等待提示保留。
- Composer 的附件菜单支持调用系统相机拍照，以及多选图片或文件；每条消息最多 8 项、总计不超过 40 MiB；单个普通附件
  不超过 20 MiB，内联文本不超过 512 KiB，当前草稿和队列保留的本地文件总计不超过 80 MiB。
  选择与排队时只显示本地可移除 chip，不执行 SFTP；轮到实际发送才显示无百分比上传进度。
  发送时可只有附件而没有正文。离开会话会清空未入队的待发项，已入队内容留在原会话队列。
  上传或 `turn/start` 失败保留消息/附件；首条空闲发送失败且没有新草稿/队列时恢复输入框，否则保留失败队列项。
  成功上传的文件在本进程按原连接身份复用，后续文件或发送失败重试不会重复上传；删除未发送项不触发上传。失败时移除
  尚未得到服务器确认的 optimistic user row。服务器把文本附件内联回显时按文件名与乐观行合并；图片仍按
  远程路径合并，避免一条图片+日志消息被显示成两条，也不会把同名不同图片误合并。

### 8.4 FileManagerScreen（远程文件）

文件管理从会话列表工具栏进入，仅使用当前已连接 SSH profile。页面显示当前路径、目录条目、权限/大小/修改
时间，并支持上级目录、刷新、多选、新建文件夹、上传、下载、重命名、删除确认和复制/剪切/粘贴。新建文件夹
复用文件名边界和 SFTP 连接代次校验，创建成功后刷新当前目录；上传使用系统文件 picker
并顺序流式发送；下载使用 Android SAF 保存位置选择器和分块导出。操作期间显示进度并阻止冲突操作，切换服务器、
断开或确认关闭会使进行中的页面请求失效。安卓系统返回与左上箭头使用服务器返回的父目录，在根目录不会退出；
选择模式下左上按钮取消选择。刷新右侧的白色 × 确认后只关闭文件管理，不断开 SSH；服务器列表仍用红色电源按钮断开连接。

### 8.5 TerminalScreen（远程终端）

会话列表的终端图标只在 SSH 已连接时启用。页面显示独立 xterm PTY，支持键盘输入、resize、输出历史、重试、
隐藏（向下箭头或安卓系统返回，保留 PTY）和显式关闭（右上白色 × 确认后只释放当前 PTY）；SSH 服务器连接及 Agent JSONL 通道不受影响。
长按文字后显示可拖动的选区手柄及复制、全选、取消操作；选区底色必须半透明，不能遮住 xterm 先绘制的
文字。调整选区不会自动覆盖剪贴板，也不会向 PTY 发送输入；用户明确复制后才写入剪贴板。

## 9. 当前 Agent 层和验收边界

Agent 中立层、Codex/OpenCode/Claude Code adapter、Codex/OpenCode 托管运行时、Claude Code 现有 CLI 版本切换与连接组件、
共享回合状态机、Work UI 和 Codex 子 Agent 独立导航已经落地。本节同时记录当前代码事实和仍需真实
服务器/设备验证的边界；全局设置、终端、文件管理、后台保护和 Debug 日志不再属于代码迁移缺口，但仍需端到端回归。

### 9.1 连接和能力

~~~text
ServerConnectionManager (profileId, SSH host session)
          |
AgentConnectionManager (profileId + AgentKind)
          |
RemoteAgentClient (shared session/event/cache contract)
   +-- Codex adapter
   +-- OpenCode adapter/bridge
   +-- Claude Code adapter/bridge
~~~

`RemoteAgentClient` 当前定义连接、能力、模型、会话列表/恢复/分页和关闭；回合、新建、审批和会话
变更通过可选 interface 扩展。`AgentCapabilities` 决定 UI 是否显示操作。OpenCode 和 Claude Code 特有逻辑只能留在
adapter/bridge，不能复制共享 UI 和状态机；当前默认 factory 对 Codex 返回 `CodexAgentClient`，对
OpenCode 返回 `OpenCodeAgentClient`，Claude Code 返回 `ClaudeCodeAgentClient`。

每个 Agent lane 由 `AgentConnectionManager` 以 `profileId + AgentKind` 独立持有 client、锁、事件
subscription 和 generation。它只在 SSH 主机会话已连接后启动；生产 adapter 随后持有自己的 SSH
transport。Host 意外断开时独立 Agent 保持运行，Host 单独恢复；用户明确断开、Profile 身份改变或 lane
被替换时才使 Agent 请求失效并关闭专用 transport。三个 Agent 默认使用独立无 PTY exec，
Codex 也支持显式启用 Unix-socket forward，均不与 metrics/SFTP 共用 transport 或 stdout。

### 9.2 Codex JSON-RPC/JSONL（当前实现）

Codex adapter 读取 Profile 的 stdio `remoteCommand`、加载 `$HOME/.codex/codex-remote.env` 并可切换
workspace，默认直接通过独立 SSH exec channel 启动 app-server，保持旧版 Android 客户端的 JSONL stdio 行为。
只有显式启用 durable transport 时，才通过 `nohup`/`setsid` 启动仅监听远端用户私有 Unix socket 的
app-server，使用 `direct-streamlocal@openssh.com` 转发并执行 RFC 6455 握手，将 JSONL 行映射为带 mask
的 WebSocket text frame。durable 路径不可用时会清理已启动进程并回退到 stdio exec。连接顺序是
initialize -> initialized；普通请求默认 120 秒，会话请求默认 180 秒，单条消息最大 8 MiB，stderr
单行最大 8 KiB。

意外 SSH 断线在 stdio 模式下销毁手机侧 transport 并通过 `thread/resume` 恢复会话；显式 durable 模式只销毁
forward，保留远端 app-server 与 turn 并在重连后复用同一 socket。用户显式断开时，`AgentConnectionManager`
先调用 durable cleanup，再关闭 Agent 和 Host SSH。Unix socket、PID、启动锁和有界日志位于远端
`XDG_RUNTIME_DIR` 或用户专属 `/tmp` 目录，PID 清理会核对 `/proc/<pid>/cmdline` 中的 socket 路径，避免误杀复用 PID。

JSONL 写入只把完整行加入当前 SSH session 的 stdin，并由 `_writeTail` 串行化；不能在 channel 上传
循环并发运行时调用 `SSHSession.flush()`，因为 dartssh2 会暂时绑定底层 Socket sink，迟到的 channel
数据会触发 `StreamSink is bound to a stream`。Agent 断开先销毁自己的 exec channel，再关闭专用 SSH；
异常断线时销毁操作必须幂等并吞掉已关闭 transport 的 EOF/close 错误。

当前 RPC 覆盖：model/list、thread/list、thread/start、thread/resume、thread/turns/list、turn/start、
turn/interrupt、审批/用户输入响应、thread/compact/start、thread/rollback、thread/archive、
thread/name/set、review/start 和 thread/goal/get|set|clear。协议层保持 thread、turn、item 三层概念；
`codex_event_reducer.dart` 幂等合并 started/delta/completed、乐观用户消息、token usage、目标和状态更新；
用户消息的空 `item/started` 会先接管最近的本地乐观行，再由同 item id 的 completed 内容补全，不能短暂
显示两条相同输入。
未知通知保留但可忽略；未知 server request 回复 JSON-RPC -32601，避免远端永久等待。

对配置了上游 URL 且经过 App 兼容代理的 Responses 请求，普通发送和上下文压缩共用同一处子 Agent 正文处理。
Codex 0.171.0 的派工消息会把任务头和正文分成两个块。任务头与发送方、收件方匹配时，兼容层可以把误标为
`encrypted_content` 的可辨认明文按原样发为 `input_text`。带 `c2a-msg-v1:` 的历史正文支持规范的
标准 Base64 和 Base64URL，并校验 UTF-8。真正的密文和磁盘上的原始会话记录保留原样。

Codex 的 `thread/start` 和 `thread/resume` 显式携带会话级配置
`features.default_mode_request_user_input=true`，使普通 Default/Agent 模式也能使用已有提问弹窗。
同时传入 `suppress_unstable_features_warning=true`，关闭会话中的英文开发功能提示；提问和其他错误提示照常处理。
该配置只进入 Codex adapter，不发送给 OpenCode；不修改服务器全局配置、启动命令、模型、权限或
collaboration mode。服务端版本和管理员策略仍需支持该功能；已运行线程可能忽略 resume 配置覆盖，
升级 App 后应在任务结束时断开并重连服务器，再打开会话。不能用切换 Plan 或 full-access 代替提问开关。

固定 Codex 版本变化前必须核对官方 schema、本地 `codex-manual-markdown (8)` 资料和协议测试，不能靠
放宽动态 Map 或无限提高响应上限兼容未知格式。

### 9.3 OpenCode adapter/bridge（当前实现）

`OpenCodeAgentClient` 继承 `CodexAgentClient`，复用逐行 JSON、pending RPC、连接 generation、事件 reducer
和共享 Work 状态机，只把 OpenCode 的启动、运行时、配置及模型语义留在 adapter。连接时从 App asset
加载 bridge，以安全 shell quoting 传递 workspace，并启动托管的
`~/.local/bin/codex-remote-opencode-bridge`；默认 factory 已直接创建该客户端，不再经过占位实现。

bridge 在远端选择随机端口，只让固定版本 OpenCode `serve` 监听 `127.0.0.1`，并为内部 REST/SSE 请求
生成随机 Basic Auth。它把 OpenCode 的 Provider、Session、Message、Permission 和 Question 数据映射成
共享 JSONL，当前覆盖 model/list、thread/list/start/resume/read、turn/start/steer/interrupt、
thread/name/set、thread/compact/start、审批/用户输入、TokenUsage、agent/settings/read|write 和
agent/models/sync。`turn/start` 在异步 prompt 前立即返回稳定的 synthetic turn ID；同一活动回合的
`turn/steer` 复用该身份再次发起异步 prompt，后续 user message ID 不能覆盖活动 turn ID。
`thread/resume` 将恢复出的 turns 投影为 `initialTurnsPage`，遵守请求的 `limit`、`sortDirection` 和
`full/summary/notLoaded` items view，使客户端的大历史四级降级能够实际缩小 bridge 响应。

`AgentCapabilities.openCode` 当前支持模型、Chat Completions/Responses 两种 API 协议、思考强度、审批、
重命名、停止、steer、压缩和全局设置；rollback、review、thread goals、subagents 和 archive 关闭。
bridge 即使保留兼容 RPC，也不能绕过 capability 在 UI 暴露未承诺的功能。

### 9.3.1 Claude Code adapter/bridge

`ClaudeCodeAgentClient` 复用 Codex JSONL 传输、reducer 和控制器，但启动命令直接执行自己的 launcher，
不会读取 Codex 的 `codex-remote.env`、传入 Codex feature 设置或改写服务器认证。支持 Linux SSH，
Android 本机 Linux 沿用其回环 SSH；Windows 原生 Host 暂不支持。

Linux SSH 用户没有可见的 Claude CLI 时，进入 Claude Code 会弹出与其他 Agent 共用的安装确认框，
确认前不下载、不改服务器；确认后为当前用户安装所选版本。连接组件需要 Node.js 18+；
优先复用系统或 App 托管的 Node，缺少时在支持的主机上准备共享 Node，不额外安装 Codex CLI。
连接时 Claude CLI 须精确匹配所选的稳定 2.1+ 版本
（当前支持 2.x）。探测先采用 PATH 中的 `claude`，再查找 `~/.local/bin/claude`、用户 npm/nvm
目录和 Claude 原生安装目录；Node 可复用
Codex/OpenCode 的托管运行时。Profile 默认版本为 `2.1.293`，版本列表从 npm 稳定元数据读取。
版本切换先识别当前安装：npm 安装沿用当前全局路径安装固定版本，其他安装调用现有 CLI 的原生安装器。
旧 CLI 可以进入升级流程，安装后严格复查原路径版本；不创建独立托管 CLI 副本。
已是目标版本时跳过 CLI 下载，仅安装或更新经过 SHA-256 和语法校验的连接组件至
`~/.local/share/codex-remote/claude/bridge.cjs`，launcher 为 `~/.local/bin/codex-remote-claude-bridge`。
安装有锁和原子替换，卸载连接组件保留用户 CLI、登录、配置和历史；launcher 为当前 bridge 进程设置
`DISABLE_AUTOUPDATER=1` 与 `DISABLE_UPDATES=1`，避免后台自动更新偏离 Profile 版本。安装弹窗显示可选
HTTP/HTTPS 下载代理，只作用于本次 CLI/连接组件安装。

每个回合启动已安装的 CLI，使用 `--input-format stream-json --output-format stream-json`、
initialize control 握手、`--permission-prompt-tool stdio` 和 `--resume`。工具请求转成现有审批/提问面板，
默认由用户授权；只有用户已明确启用完全访问时才自动允许普通工具，提问仍等待回答。停止请求与
进程退出有界处理，上一 CLI 释放写入锁后才能开始下一轮，断开不承诺远端任务持续运行。

已接入新建、搜索、恢复、历史分页、文本/图片输入、流式回复、工具折叠、批准/拒绝、提问、停止和重命名。
Claude lane 有独立模型目录，包含准确的 `claude-opus-5-5` wire ID；会话可覆盖模型和思考强度，未覆盖时
沿用服务器设置。全局配置从当前 SSH 用户的 Claude 原生设置读取/保存 URL、Key、默认模型、effort 和
上下文大小；测试对当前草稿发最小真实请求，保存前确认，连接组件安装和正常会话恢复不会改写这些值。

设置页的“上下文大小”必须**同时**写 `CLAUDE_CODE_AUTO_COMPACT_WINDOW` 和
`CLAUDE_CODE_MAX_CONTEXT_TOKENS`。前者才是决定自动压缩时机的变量；只写后者时 CLI 仍按模型 auto
窗口（1M 模型约 800K）判断压缩，用户填了 256000 也会在 300K 之后才压缩，表现为“不生效”。两个变量
都不在 App 侧推算实际模型窗口，取值限制为 CLI 接受的 `100000–1000000`（`claude --autocompact` 范围），
越界值在写盘前拒绝，避免把无效值写进服务器 settings.json。读取时优先回显
`CLAUDE_CODE_AUTO_COMPACT_WINDOW`，老配置只有 `MAX_CONTEXT_TOKENS` 时退回读它。上下文用量来自 CLI
真实 usage，窗口未知时不猜测百分比，自定义模型容量仅作独立参考，不用于重算占用圆环。压缩、回退、审查、目标、
归档或子 Agent 独立导航能力仍关闭。

`1.8.182` 起 Claude 同样支持显式“引导”：bridge 在同一 CLI 进程发出原生 interrupt，等旧请求的 result
边界后向双向 stream-json stdin 写入新文字/图片；App turn ID 保持稳定，不另开竞争会话 writer。
保留原生后台 Agent，不把引导等同于杀进程。初始化、压缩、重复引导或失效 turn 明确拒绝；等待有界，
失败保留客户端消息供确认重试。普通发送仍由共享 FIFO 队列等待回合结束，不自动调用 interrupt。

App 创建的会话摘要和有界回合存入当前 SSH 用户的 `~/.local/share/codex-remote/claude-history`，
按工作目录筛选列表；通过私有文件、原子替换与 writer lock 防止并发覆盖。读取损坏记录不会使其他会话消失。
本轮不导入服务器原有 `~/.claude/projects` 对话。真实 CLI 的隔离测试使用本地 Anthropic 协议 fixture，
验证依据和未验收边界见 [Claude Code 验证记录](CLAUDE_CODE_VALIDATION.md)。

子 Agent 模型只有一个来源：设置页的**全局默认子模型**。它写在原生 `settings.json` 的
`CLAUDE_CODE_SUBAGENT_MODEL`，bridge 通过 `launchEnvironment()` 读取并写进 CLI 进程环境与
`--settings`，per-turn 的 `subagentModel` 参数一律忽略。会话级选择、`ThreadModelPreference`
和对话页的“子模型”选择区都已移除，因此不同对话不会互相覆盖，也不需要在每个会话里重复设置。

子 Agent 模型的环境变量优先级是 CLI 版本相关的行为，改动前必须按本机 CLI 重新实测。在
Claude Code 2.1.293 上，只设 `CLAUDE_CODE_SUBAGENT_MODEL` 会被忽略，所有子 Agent 静默回落到主模型；
必须同时设 `CLAUDE_CODE_SUBAGENT_MODEL_FORCE=1`。同一版本还遵循 settings.json
`env` > 进程环境变量、命令行 `--settings` > settings.json 文件的优先级，而 per-agent frontmatter 在
只设环境变量时仍会胜出。因此 bridge 把解析后的子 Agent 模型同时写进进程环境和 `--settings`，
设置页保存默认值时也把 FORCE 开关写进原生 `settings.json`，使手机 App 与用户在电脑上直接执行
`claude` 两种用法结果一致。该开关生效时 Agent 工具调用点显式传入的 `model` 参数会被忽略；
不要依赖调用点覆盖。`CLAUDE_CODE_SUBAGENT_MODEL_FORCE=1` 同时写进原生设置的 env 后，
普通 CLI 用户的子 Agent 也遵循该设置。

### 9.4 会话缓存、分页和上下文（当前实现与缺口）

`AppController._openThread` 优先显示缓存。`AgentConnectionManager` 按 lane、管理器及远端连接代次、
thread、权限模式与只读模式共享进行中的恢复请求；导航变更仅替换呈现，避免快速进出重复下载。
`ThreadSessionCache` 默认每 lane 最多 8 个 transcript、TTL 30 分钟、
约 2 MiB 字符权重，并额外保留有限的有效 TokenUsage。更早历史通过 cursor 获取，按
`(turnId, kind, id)` 复合身份去重后前插并更新缓存。

Codex 的内存和加密磁盘快照通过非空游标或 `reachedHistoryStart` 标识历史边界。只有可靠的
服务端历史确认已到起点时才保存该标记。增量更新保留它，淘汰后重建的片段、截短的导航快照和
缺少该标记且没有游标的旧快照可作预览，重开须取最近一页。按条目分页时，在刷新页首条
`(turnId, id)` 之前有连续缓存且边界已知，才沿用缓存前缀和对应游标。否则使用服务器最新页
及其游标，避免同一长回合的部分缓存遮住更早记录。移除旧配置提示时保留分页位置。

上下文压缩按条目自身生命周期显示：官方 v2 历史 `contextCompaction` 可能只有 `id/type`，此时显示为
历史已完成，不能继承父回合的 `inProgress/failed/interrupted`。父回合在压缩完成后仍可继续运行。
只有条目明确的状态或实时 `item/started` 才显示正在压缩，`item/completed` 结束该状态；真实的新压缩
事件仍正常显示。打开/恢复页面不会主动请求模型压缩，也不因历史提示而修改服务器压缩阈值。

resume 期间同 generation 的实时通知会进入有界 `ResumeNotificationBuffer`；响应携带入站
`responseSequence`，控制器先用 `reconcileResumedTimeline` 合并已缓存旧页与服务器快照，再按 wire
sequence 重放快照之后的通知。缓冲区保留终态、合并相邻 delta，并在溢出时给出诊断。客户端对超大
首屏恢复和只读响应依次尝试 `full/1 -> summary/1 -> notLoaded/1`；旧历史分页仍依次尝试
`full/4 -> full/1 -> summary/1 -> notLoaded/1`，避免只提高内存和 timeout。首屏保留服务器游标，
更早内容按需下拉加载。只有 Codex 同连接成功的完整可写恢复可以建立实时复用资格；断线、关闭、归档、
删除、回退、notLoaded/systemError、协议丢失/错误、权限变化或缓存淘汰后重新校准。磁盘快照、只读读取、
子会话和 OpenCode 不建立可写复用资格，不能绕过跨端占用检查。有效内存缓存也必须通过小型 metadata
恢复请求校验 writer，随后重放校验期间的全部通知；保留历史游标、上下文用量和当前回合起始时间。

`updatedAt` 的变化不等于历史被删除：最新有界页与缓存存在共同回合且仍有更早游标时，保留共同回合
之前的已加载前缀，但丢弃服务端最新回合之后的旧缓存尾部；更新时间变化后改用新游标。变更后的完整
快照仍可替换旧历史，无共同回合时不按 UUID 猜测顺序或盲目拼接。主会话首屏如果只有用户提问且有更早
游标，会在首屏就绪后后台补读一页上下文，不循环拉取整段历史；失败保留当前内容及手动分页入口。
分页用 `older_timeline_merge.dart` 在共同回合及条目锚点处补齐缺失内容，已显示行顺序与实时内容优先，
避免新游标重复读取造成乱序。请求绑定导航、连接代次及当前游标，快速退出再进入同一会话也丢弃旧结果。
手动下拉收到空页或完全重叠的页面且有下一页时继续读取，每次手势最多请求四页。每页合并
当前实时消息并保存进度，遇到重复游标停止并提示重试。自动补读仍只请求一页。
恢复合并还会处理实时缓存与新快照的 wire 顺序差异：同一 `command` 条目的稳定 item id 会在整页
范围内一对一匹配，再按服务端顺序输出，避免实时回合在最终回答之后收到命令时把同一命令保留并再次追加到
底部。OpenCode 的 live synthetic turn id 与历史快照 turn id 不同时，只要命令 id 唯一且 command/cwd
兼容也沿用该身份；命令 id 在当前时间线中重复时不使用跨 turn 回退。仅有缓存、服务端没有对应条目的
命令详情仍按原缓存策略保留，不能因此删除合法的工具记录。最终回答后在 `turn/completed` 前继续出现的
新命令仍是有效事件，不能用界面排序或“最终回答”文本直接过滤。

`EncryptedThreadSnapshotStore` 在应用私有缓存目录保存最近历史：JSON 经 gzip 后使用 AES-256-GCM，
随机 nonce，作用域及线程 ID 参与认证；主密钥由系统安全存储单独保管。序列化、压缩和加解密在独立
isolate 完成。默认最多 16 份/8 MiB、单份密文 1 MiB、展开 4 MiB、7 天过期；合并待写快照并限制队列
正文权重，原子替换文件。损坏、过期、插件或存储失败当作缓存未命中，不阻塞服务器读取。
作用域绑定服务器连接身份与 Agent，读取额外核对 Provider 和线程；身份变更、删除服务器、切换 Provider、
归档/回退清除对应缓存。缓存与网络并行读取，迟到的本地结果不能覆盖新消息、另一页面或最新服务端响应。
缓存写入点为恢复完成、离开会话和回合完成；不逐个流式 delta 写盘，也不保存审批队列或占用授权。
这是本地历史缓存压缩，不改变模型上下文，也不修改现有 SSH/JSONL 传输格式。
Work 页在时间线源列表不变时复用正文归一化和分组结果，消息卡片只在滚动视口需要时创建；
输入草稿、加载状态和键盘尺寸更新不会重新解析整份历史。Debug 日志记录单次打开的缓存条目数、
恢复耗时和失败原因，不记录对话正文，用于区分历史读取等待与网络心跳异常。
子 Agent resume 仍会校验返回的 thread ID，错误 ID 连续重试一次后拒绝污染当前页面；导航 generation
也会丢弃切页后的迟到结果。流式 delta、缓冲溢出、降级响应和列表分页游标失效仍必须重点回归。

实时事件只有在 `profileId + AgentKind` 匹配、当前页面是 `work/agentWork` 且 threadId 匹配可见会话时
才写入前台状态；会话列表、其他会话、父子会话切换和其他 lane 的事件会以该 thread 的 stale cache 或
列表行为基线，在独立 `ThreadSessionCache` 中继续归并 timeline、状态、cursor 和 TokenUsage。嵌套在
`turn/thread` 对象中的 threadId 会先规范化再进入 reducer/resume buffer，当前 lane 的 `threads` 与
`agentThreadLists` 同步更新。这样返回列表后服务器继续输出，再进入同一会话时可立即显示最新缓存，且
不会把后台会话事件写进当前 Work 页面。

Codex 的 `error` 通知在 `willRetry=true` 时只更新当前回合的一条重连提示，保留服务端给出的进度。
首条通知就从 `codexErrorInfo` 和 `additionalDetails` 提取 HTTP 状态码或已知原因，无法识别时说明
原因暂不可用。原始附加详情不进入时间线。临时提示只留在内存中，恢复历史后按同一连接、会话和
活动回合补回，收到新模型输出、结束或停止后清理。命令输出和用量更新不代表模型已恢复。
最终失败用同一条目显示，允许随加密快照存储。历史包含 `turn.error` 时使用服务端结果，避免重复。

**修复对话** 适用于 Codex 上游无法复用旧响应的场景。可写主会话可通过右上角菜单进入。
只有最后一条失败提示含明确的 `previous_response_not_found` 或等价英文错误时，提示下方才出现
快捷入口。单独的 409 或 502 无法确定原因。两个入口均提供重新连接、原地修复、新建对话恢复和
恢复上次备份。除重新连接外均需二次确认。操作不自动发起模型请求，不重发失败回合。
会话须空闲，发送、排队、审批、附件处理或历史翻页期间不能启动。切换会话或连接后不跳回旧页面。

**重新连接** 只重启本应用在当前服务器独立启动的 Codex stdio 进程，保留 SSH、其他 Agent 和原会话 ID。
`RemoteAgentOriginalRepairClient` 分页列出已加载的会话并检查状态，任何活动回合、待处理请求、
不确定状态或并发变化都会阻止重启。上游错误后可能出现 `systemError`，须再确认最后一轮为
`failed`。控制器另外检查同一连接的队列、审批、Host 及 Agent 连接代次和页面身份。
`app_controller_original_repair.dart` 在主动断开期间暂停该连接的自动恢复，之后走完整
`thread/resume` 和历史合并流程，不复用旧进程快照。恢复失败不会自动重放磁盘操作。

**原地修复和恢复上次备份** 仅适用于有 Python 3、原生写锁和本地会话文件的 Linux 服务器。
关闭本应用的 Codex 连接后，将两个 Python asset 经 SSH 标准输入发送到服务器。核对当前用户、
`CODEX_HOME/sessions` 中唯一的活动记录、RPC 路径、会话 ID、文件类型和权限，获取原生
`thread-writer-locks` 写锁；拒绝目录跳转、链接、并发变化和大于 64 MiB 的会话。只处理最近
一条可验证的 `compacted` 文字压缩记录，核对 `replacement_history` 的末条内容和本地摘要后，
将 `compaction_response_id` 置空，让新进程从已有内容恢复。先前回合、后续事件和附件引用保留。
不解码密文，不改写用量记录，不触碰 SQLite。缺少可用摘要或压缩后有回退时拒绝修改。

原始记录以私有权限完整备份到 `$CODEX_HOME/.codex-remote-repairs/`，默认根目录为 `~/.codex`。
文件名绑定会话 ID、修复后和修复前的 SHA-256。备份校验后才原子替换并回读。
写入后本地校验失败且文件仍未变化时尝试自动回滚。手动恢复须当前文件和备份均与对应摘要一致，
新增任何记录后拒绝覆盖。备份保留在原服务器，不传回客户端。重连和解除关联的成功提示仅说明
本地操作和重新打开成功，无法保证原上游状态可用。

**新建对话恢复** 在原工作目录建立独立会话，原对话、草稿与文件保留。
`app_controller_thread_repair.dart` 独立读取最近的正式历史，最多读取 12 页和 16 条延迟正文。
按回合和消息身份去重，沿用显示限制和思考内容过滤，逆向选取至多 120 条、共 60000 个 UTF-16
代码单元以内的完整可见用户和助手正文。最新失败回合的末条提问留作新会话草稿。没有其他文字时可
直接新建并预填。原文件、附件、工具调用、隐藏推理、压缩条目和旧响应标识不作为协议状态导入。

`RemoteAgentThreadRepairClient` 仅在 Codex 通道使用。复用当前模型、审批策略和沙箱调用
`thread/start`，检查新 ID 和空会话后按原顺序一次调用 `thread/inject_items` 写入文字消息。
超时不重放，不使用分叉或回退，不自动发起模型请求。原生 0.171.0 中导入内容只作为模型背景，
原消息气泡仍在旧会话查看，新会话发出首条消息后出现在服务端列表。旧版本缺少导入能力时提示升级。

OpenCode bridge 已按上述稳定 turn 身份处理 `turn/start` 和 `turn/steer`；相关 Node/Flutter 回归测试是
代码门禁，但不能替代真实 OpenCode Provider、长时流式回合、审批和断线恢复验收。旧 Kotlin bridge
仍只作为历史参考，不能替代当前 Flutter asset 的测试。

模型、思考强度、输入草稿、活动 thread、TokenUsage 和缓存键必须至少包含：

~~~text
profileId + AgentKind + threadId
~~~

审批队列与其他会话级数据一致，按 `profileId + AgentKind + threadId` 分桶；Flutter 使用
`AppController._pendingApprovalsByThread`，Kotlin 使用对应的 `pendingApprovalsByThread`。回答时同时校验
requestId 和 threadId，切换会话、迟到事件、断线和归档只影响对应分桶。

### 9.4.1 新会话智能标题

仅当前 App 进程新建且可重命名的主会话，在第一条普通消息成功被服务器接受后尝试一次；采用该次
发送实际选择的模型及其 Provider，异步生成并远程重命名，同时更新 lane 列表与内存缓存。
不延长发送按钮的旋转阶段，不增加用户/助手回合，不发送附件、历史、工具或系统凭据到提示正文。
只摘要首条正文的前 6000 个 Unicode 字符，标题限单行 80 字符；纯附件首条、旧会话、引导和后续消息不补生成。
失败、超时、无有效文字、拒答或截断响应均保留原截断标题，不自动重试，也不显示额外聊天错误。

Codex 从当前服务器读取 API 配置，以独立 Responses 请求生成；Windows 原生 Host 使用同一解析器。
OpenCode 从所选模型解析实际 Provider、wire ID 和协议，当前支持 OpenAI Responses 与 OpenAI-compatible
Chat Completions SDK；Claude 使用原生设置的 Anthropic Messages API。OAuth/CLI 登录但没有可用 API key、
未知 Provider SDK 或没有配置模型时直接回退，不读取 OAuth token、不新增 CLI 会话。
这是一次额外模型请求，可能产生少量 token 费用；不承诺所有 Provider/登录方式均可生成。

请求结果绑定 profile + Agent + thread、连接身份及双层 generation；删除、归档、Provider/身份变更、
断线或销毁后不应用迟到结果。切到别的会话仍可更新原会话，但不污染当前标题或时间线。
用户手动重命名立即取消自动结果；已在途的自动改名与手动改名串行，最终以用户命名为准。
Claude 当前 bridge writer 内的改名同时更新活动 run 对象，避免后续流式保存恢复旧名字；其他进程
的 writer 占用仍然拒绝修改。

### 9.4.2 本机请求消耗统计

统计入口来自实时 `thread/tokenUsage/updated`，在导航/恢复缓冲前观测一次；恢复重放不重复观测，
历史快照、上下文容量变更和 bridge 标记 `requestMetrics.historical=true` 的通知不新增请求。
记录身份绑定 `profileId + AgentKind + Provider + threadId`：有上游 request/message ID 时取其稳定身份，
Codex v2 缺少请求 ID 时使用 turn ID 与累计计数标识该次用量。重复通知及同 ID 的流式用量合并为一笔，
相同 token 数但累计量不同的请求仍分开；晚到旧请求不替换最近请求的时间戳。后台会话也记录，
但不把其指标显示到当前会话。模型优先采用上游实际模型，否则采用该 turn 开始时捕获的选择值。

OpenCode bridge 将 assistant message ID/模型作为实时请求元数据，并统一输入包含 cache read/write、
输出包含 reasoning 的口径；没有 context window 时仍可统计实际 Token，圆环继续显示未知窗口。
Claude bridge 使用真实 assistant message ID 聚合 start/delta/final usage；缺少 stream message ID 时
等最终稳定 ID 再记录，防止临时 ID 与最终 ID 双计。迟到旧消息更新其自身用量，不借用最新消息数据。
缓存命中是输入的子集，不再次加入总 Token；缺失、无效或负数与真实的零值区分。

首字与总耗时只接受明确属于单次模型请求的 `requestMetrics.firstTokenMillis/durationMillis`，禁止使用
手机接收时间计量。SSH Codex 的默认 stdio 启动在远端加载 `codex-request-metrics.cjs`：用原生 OTLP
成功 HTTP/WS 请求事件的服务端时间减去请求阶段 duration 定位请求开始，用 response.completed 定位结束，
再关联同 thread/turn 范围内服务端 `emittedAtMs` 的首个非空文本/推理增量计算首字。若一轮模型先发起
工具调用而没有文字增量，则只接受 `item/started` 中的模型输出 item（使用其服务端 `startedAtMs`）作为
首次模型输出；`commandExecution` 仅接受 `source` 缺省或 `agent`，用户 Shell、启动命令、工具输出、
未知 item 和历史回放均排除。收集器只保存时间、turn 和 item ID，不保存命令、参数、路径或结果。
只有 response.created、工具输出或历史回放不能充当首字；工具间隔、失败重试前的时间和 WS 预热不加入成功请求耗时。
本机接收延迟、应用后台或遥测批量迟到不参与计算。独立 `thread/requestMetrics/updated` 只补统计，
保留原 turn+累计量身份，不回退上下文圆环或修改时间线；服务端开始时间可修正首次接收时间，
`hasServerTimestamp` 随记录持久化，避免跨日后台延迟改变请求归属。
收集器只监听带随机令牌的 loopback HTTP，配置仅对当前进程生效，禁用 prompt 导出且不保存原始遥测；
绕过外部 HTTP 代理，不改 Provider URL、凭据或 config.toml。已有 OTEL 配置/环境变量时保留原出口；
没有 Node 18+、旧运行时无时间戳、自定义命令/显式 CLI 配置、durable/Windows Native Host 路径不接管。
这些兼容路径，以及 OpenCode/Claude 未提供可靠单请求时间点时仍显示 `—`，不使用整轮耗时猜测。
仅记录本机实际收到的 Agent 用量，不补算离线期间请求、不抓取账单；独立标题/API 测试未上报用量时
也不计入。不保证与供应商账单一致，不因缺指标新增付费请求或改写现有模型调用。

`UsageHistoryScreen` 展示逐笔模型、Agent、时间、输入/输出/缓存、首字/首次模型输出、总耗时和总 Token，以及范围汇总；
支持全部日期、今天、昨天、近 7 天、近 30 天，时间范围按本机自然日边界筛选，每分钟刷新日期；
可同时选择全部模型、某个模型或模型未上报。筛选后的汇总含加权缓存命中率（有效配对记录的缓存合计
除以原始输入合计），显示参与笔数，缺失数据或零分母不伪装为 0%。从 `1.8.204` 起，统计页汇总、
逐笔卡片和对话状态条的输入均展示原始输入减缓存命中；逐条校验后求和，缓存未知或大于原始输入时
该条展示 `—` 且不计入净输入汇总，参与笔数随筛选变化。原始持久化输入、总 Token、缓存率及上下文
圆环维持含缓存语义，避免重复扣减；历史记录直接使用新显示规则。清空需二次确认，删除所有日期的
本机明细，不删对话或中断请求；保留有界身份哈希，避免已清空记录被重复通知恢复。两个入口共用同一页。
统计和对话状态条按十进制缩写 Token 数量：千为 k、百万为 M、十亿为 B。缩写不改变原始计数或字节单位。

数据位于应用私有支持目录 `request_usage_v1.json`，只含数值、时间、模型和不含 URL 的作用域 ID，
不保存提示/回答、服务器地址、Key 或原始通知。最多近 90 天/10000 笔及 20000 个已删除身份哈希，文件
上限 12 MiB；编解码在独立 isolate，写入串行且临时文件原子替换。读取失败显示错误并禁止自动覆盖原文件，
新用量仍在内存显示；重试合并原数据，用户明确清空才可替换损坏文件。保存失败保留内存并允许重试。

### 9.5 Work UI、IME 和子 Agent（当前实现与缺口）

- Composer 用 viewInsets 驱动 170 ms `AnimatedPadding`，时间线在键盘视口缩小时直接 jump 到底部；
  FocusNode 没有 autofocus，Work 页面在生命周期进入 `inactive/paused/hidden/detached` 时主动 unfocus 并
  请求隐藏系统输入法，避免切回前台自动弹键盘。键盘动画与消息同帧移动仍需真机验证。
- 空闲发送、运行时多消息排队/编辑/删除/显式引导、空输入运行时停止、停止确认、权限模式、审批、上下文详情、回到底部、Markdown 链接确认、图片保存、
  当前会话独立 effort 选择和自定义模型管理均已接入。
- 子 Agent 事件由 `SubAgentPresentation` 按事件原序显示为紧凑活动行；后台索引单独按 child ID 合并。后台状态按
  `pendingInit/running/completed/interrupted/failed/shutdown/notFound` 和 activity 映射；同 turn 终态具有
  单向保护，后续 turn 才允许重新激活。有效 thread ID 的标签调用 `openSubAgentThread`，无 ID 的活动不会
  伪造会话入口；Composer 上方的后台 Agent 数量面板已移除，不影响时间线的活动与详情导航。
- 标准 `collabAgentToolCall` 按 receiver/agentsStates 投影独立子 Agent；无 receiver 的 wait 保持普通工具，
  创建失败不显示运行中。父回合完成或停止不能推断子回合也已完成；子 `turn/started`、匹配回合的终态与
  协作状态才更新当前子任务。按 lane + childThreadId 保存有界回合记录，迟到旧回合事件不得覆盖新任务。
- 子任务状态事件省略名称时保留已有路径/名称；同名任务按 thread ID 分开，长按可查看完整路径。
  子任务标签在窄屏和大字体下收缩名称；返回父会话采用最新审批队列和缓存，保留恢复期间的输入修改。
- `openSubAgentThread` 在按 `profileId + AgentKind` 隔离的 `ProfileScopedBackStack` 中保存有界
  `_SessionSnapshot`（时间线、草稿、模型/effort、上下文用量、附件和工作区状态），随后只读取得子历史；
  普通父会话继续使用 `thread/resume`。最多嵌套 8 层；返回先显示缓存父快照，再等读取成功后弹栈。重复返回在 pending 状态幂等，
  父 resume 失败会恢复子页并保留栈以便重试；断线时允许本地返回并提示重连。每次导航递增 generation，
  切服务器/Agent、断开、删除、普通打开或返回列表都会清理栈，迟到回调不能改写新页面。
- 父子切换前会 flush 260 ms 防抖草稿，模型、effort 和 TokenUsage 使用 `profileId + AgentKind + threadId`
  独立缓存，避免子会话覆盖父会话设置。
- 输入附件已串起系统 picker、有界本地读取、待发 chip、实际派发时 SFTP 上传和协议编码。
  选择/编辑/排队不上传；上传结果校验原 profile/thread/连接代次，失败保留消息与本地字节，
  部分成功上传在本进程重试复用。上传/发送确认期间仍可编辑新草稿和暂存附件，但发送按钮保持旋转禁用；
  确认后运行中的后续消息正常入队，不把新内容并入正在发送的消息。

### 9.6 远程安装和全局设置

Codex 运行时已经形成完整链路：`RemoteBootstrap.probeScript` 在已认证 SSH 主机通道中探测 Linux、
架构、libc、HOME、managed/system Codex 版本和路径，以及 sh、tar、sha256sum、flock、`setsid --wait`
和 curl/wget。精确匹配服务器 Profile 当前选择的 `codex-cli` 版本（默认 `0.171.0`）时优先复用 managed 路径，其次复用系统 Codex；Profile
使用自定义 `remoteCommand` 时尊重用户配置并跳过托管探测。

缺少兼容版本时，安装 `Node 22.17.0 + Codex` 当前选择版本到当前 SSH 用户的
`~/.local/share/codex-remote`，启动器为 `~/.local/bin/codex-remote`。安装脚本优先尝试立即持有 flock，
锁忙时显示等待进度并最多等两分钟。取得锁后，若上一任务已装好请求的托管版本且 app-server 可用，
直接报告成功。下载子进程不继承安装锁。脚本保留 300 MB
空间检查、Node SHA-256、临时 release、失败清理和原子 wrapper 替换；不使用 sudo，不修改系统
Node/Codex、VS Code、`~/.codex` 账户/配置或工作区。命令固定为
`CODEX_REMOTE_SSH_PID=$PPID setsid --wait sh -s`，脚本经 stdin 发送，超时 30 分钟，SSH 消失时远端
watchdog 终止安装进程组。

服务器设置和会话列表的版本弹窗按需查询版本目录，进入已连接服务器不会自动查询。
服务器直连和服务器代理复用当前 SSH 连接，通过 stdin 发送脚本，清除继承的代理变量，
仅对本次 HTTPS 请求启用所选代理。服务器用 curl 下载固定 npm 包的元数据，Node.js 或 Python 3
提取稳定版本后通过 SSH 返回列表。Codex 的包为 `@openai/codex`，设备直连仍使用 GitHub 稳定 Release。
未连接的服务器草稿和 Windows 本机使用设备网络。切换网络或修改临时代理会废弃旧请求，超时不会自动切回手机。
版本选择保存在服务器 Profile，只影响该服务器用户目录中的 Codex 托管运行时；URL、API Key、Provider、工作目录和会话不变。
列表请求失败不阻塞连接，已保存版本仍可继续使用。
三种 Agent 的安装弹窗均由 `RemoteSetupPrompt.targetVersion` 捕获本次安装 Profile 版本，分别展示目标版本
和已检测版本；未开始安装时切换版本会废弃旧探测与弹窗，再探测新目标，迟到的旧结果不能覆盖新目标。
安装准备和执行中禁止从任何服务器设置入口切换该 Agent 版本，最小化恢复保留本次目标；
安装失败后允许切换版本，重试使用当前服务器配置，异步保存、进度和完成回调均核对安装目标。
同服务器的版本修改串行保存，保存后再次核对请求代次及最新目标，防止慢保存恢复后重新加载旧版本，
或两个 Agent 同时修改版本时覆盖对方配置；网络探测不持有保存锁。
开始或重试安装会清除上次字节、速度和耗时，安装中收起代理输入并移除其键盘焦点。
编辑下载代理时由 Dialog 统一避让系统键盘，让输入区和重试按钮留在可见范围内。

OpenCode 使用独立的 `OpenCodeBootstrap` 探测与安装链路，默认 `opencode-ai 1.18.11`，版本列表来自 npm
稳定版本元数据，Profile 可选择其他稳定版本；每个版本都在当前 SSH 用户托管目录中隔离保存。安装复用固定
Node `22.17.0`，先准备共享 Node，再通过国内 npm registry 安装 OpenCode 和 bridge；HTTP/HTTPS 下载代理只注入安装进程。安装脚本按远端架构明确选择唯一 glibc 平台包：
ARM64 使用 `opencode-linux-arm64`，x64 根据 AVX2 使用普通版或 baseline，并禁用 `opencode-ai`
postinstall 的自动 musl 兜底。这样 Debian PRoot 不会在首个下载失败后转而报告误导性的 musl 不兼容错误，
且所有 npm 元数据和平台二进制仍优先来自 `registry.npmmirror.com`。只有 CLI 版本和 App 打包 bridge source
的 SHA-256 同时匹配，且 launcher 支持版本参数时才复用已有运行时，防止新版 App 误连旧 bridge。
启动命令始终显式传入所选版本，旧 launcher 会提示重新安装以更新协议。托管路径为：

~~~text
$HOME/.local/share/codex-remote/opencode
$HOME/.local/bin/codex-remote-opencode-bridge
~~~

进度协议为 `::progress::<overall>|<download>|<message>|<detail>|<downloadedBytes>|<totalBytes>|<bytesPerSecond>|<elapsedSeconds>`，并兼容旧四段格式；UI 分开显示安装步骤与当前文件下载进度。
Node 下载从 curl/wget 实际 GET 最终成功响应的 Content-Length 获取总大小，重定向会清除前一个响应的长度；
206 续传响应仅采用有效 Content-Range 中的完整总量，不能把剩余正文长度当文件总量。
未提供总大小或总量为 0 时，当前文件显示已下载量、速度和耗时，使用不确定进度且不显示固定百分比。
有真实总大小时，文件进度由已下载字节与总字节计算；Codex npm 安装仅报告已安装组件数和耗时，
不把磁盘占用当下载量，不把组件比例当下载百分比。
最小化后会将总体进度保留在会话页对应 Agent 按钮中，点击后恢复原弹窗。

Claude Code 版本配置同样保存在服务器 Profile，默认 `2.1.293`；首次安装使用该 Profile 的目标版本，
不会默认为 latest，也不会替用户登录。版本列表来自 npm 的稳定 2.1+ 版本，
设置页和会话列表设置均可刷新、升级或降级。检测到当前 CLI 属于 npm 全局包时，沿用该 npm 全局路径
安装固定版本；其他安装调用现有 CLI 的原生安装器，必要时使用用户目录的原生安装回退。已是目标版本时跳过 CLI
下载，仅补齐或更新 App 自有 bridge。安装以当前 SSH 用户权限操作现有 CLI 路径，不使用 sudo，保留 `~/.claude` 登录、设置和
历史；bridge 启动时禁用 CLI 自动更新，确保运行版本与 Profile 一致。Claude 的下载代理显示在同一安装弹窗中，
只作用于本次安装。安装完成后再次探测目标版本和 bridge hash，随后自动连接。

Windows 原生 OpenCode 复用同一安装弹窗和进度协议：`WindowsLocalServerClient` 在
`%LOCALAPPDATA%\\CodexRemote\\opencode` 下按 Profile 版本隔离写入锁定的 `opencode-ai`、对应
`opencode-windows-x64/arm64` 平台包和打包 bridge。安装优先使用 `registry.npmmirror.com`，失败后切换
官方 npm registry；安装过程中扫描托管目录的文件数/字节数，按已处理量计算实时平均速度和耗时，未知总量
显示不确定进度。连接时由共享 `CodexAgentClient` 通过本机 Node 启动 bridge，bridge 再启动 OpenCode
服务，因此不依赖 WSL、SSH 或重复实现 JSONL 会话协议。
同一服务器安装由 `AgentConnectionManager` 的 profile 级锁串行化，每个 `profileId + AgentKind` 独立
保存弹窗状态。安装中关闭只最小化，任务继续受前台 Service 保护；失败保留弹窗并允许用户修改代理
后重试。成功后必须再次探测，确认兼容命令，再自动连接和加载模型/会话。

Codex/OpenCode 全局设置的“测试连接”直接在已连接的远端 Linux 内通过 curl 请求模型 API，不读取 Android
网络栈。失败反馈使用高对比度文字，并区分缺少密钥/模型、DNS、端口连接、超时、TLS、鉴权和 HTTP 错误；
诊断日志只记录字段是否填写和归一化原因码，不记录 API 密钥、模型 URL、代理 URL 或模型名。
保存成功后只重启当前 Agent lane 以加载新配置，保留 SSH、本机 Linux 和同服务器的其他 Agent。

探测、安装和卸载的长时 SSH 等待不得持有 Agent lane 的连接锁；该锁只保护开始/收尾状态切换，运行中
用 generation 丢弃过期进度和结果。请求入队时同时绑定 Agent generation，以及包含 SSH 连接身份、
client 和 generation 的 connection lease；排队期间修改主机、断开或重连后不得再启动旧任务。profile
级运行时锁保留到 manager 销毁，删除后用相同 ID 重新注册也不能与旧脚本并发。显式断开先关闭主机
SSH，再清理 Agent lane；同一 Agent client 的重叠断开请求复用一个 Future，不能要求 adapter 支持并发
disconnect。远端 watchdog 随后终止安装进程；连接运行时操作中的 lane 必须失败返回，不能与安装脚本
并行启动 app-server。

每台服务器可保存 HTTP/HTTPS 下载代理，只注入该次远端安装进程；宿主机构建下载仍优先使用 7890。
服务器设置的“卸载托管 Codex”当前删除 `~/.local/bin/codex-remote`、整个
`~/.local/share/codex-remote` 和 `~/.codex-mobile`，因此会一并移除共享 Node 和其中的 OpenCode 托管
目录；它会保留系统 Codex、VS Code、`~/.codex` 和工作区。“卸载托管 OpenCode”会先断开该 adapter，
只删除上述 OpenCode 子目录和 wrapper，保留共享 Node、Codex、附件暂存、`~/.codex`、VS Code 和工作区。

Codex 全局配置入口已经在 Flutter 接入，修改当前远程 Unix 用户的：

~~~text
$HOME/.codex/config.toml
$HOME/.codex/auth.json（只通过 CLI 标准输入写入 API key）
$HOME/.codex/codex-remote.env（0600，代理环境）
$HOME/.local/bin/codex-remote（managed wrapper）
~~~

读取以服务器实际配置为准，识别自定义 Provider、模型 URL、默认模型、思考强度、代理、登录状态和
真实 API key。API key 只存在设置页内存，不写入手机持久化、日志、通知或截图；未修改的回显 key 保存
时传空值，避免重复登录。保存以临时文件 + 原子替换更新配置，目录/文件权限分别为 0700/0600；脚本
固定通过可选 `RemoteServerScriptClient` 执行 `sh -s`，密钥和脚本不出现在 SSH 命令参数。保存成功后
关闭设置页并断开整台服务器，重连后生效，不修改项目 `.codex`、shell profile、其他工作区或 VS Code
扩展文件。设置页“测试”从服务器发起最小真实模型请求并显示中文成功/失败结果；测试本身不保存、不改
登录、不主动断线。

OpenCode 全局设置通过 bridge 的 `agent/settings/read` 和 `agent/settings/write` 接入，读取/修改当前远程
用户的全局 OpenCode 配置、Provider 认证和代理文件，而不是工作区配置：

~~~text
$XDG_CONFIG_HOME/opencode/opencode.jsonc 或 opencode.json
$XDG_DATA_HOME/opencode/auth.json
$XDG_CONFIG_HOME/opencode/codex-remote-proxy
~~~

未设置 XDG 目录时分别落到 `$HOME/.config/opencode` 和 `$HOME/.local/share/opencode`。bridge 保留已有
Provider，管理的 Provider ID 为 `custom-api`，并把旧 `codex-remote/` 模型引用迁移到新前缀。自定义模型
通过 `agent/models/sync` 同步模型定义和删除 tombstone；adapter 对已同步定义做连接期缓存，删除、写设置、
断线或 generation 变化都会失效缓存，迟到同步结果不能污染新连接。API `/models` 结果按当前 Provider
补全前缀后再进入共享模型目录。

真实 API 测试必须遵循所选协议：`buildTestCodexGlobalSettingsScript` 收到显式 Responses 时只请求
`/responses`，收到显式 Chat Completions 时只请求 `/chat/completions`，失败均不得偷偷切换协议。只有
Codex 未指定协议的自动模式允许 Responses 失败后回退 Chat；OpenCode 根据自定义模型保存的
`apiProtocol` 传入显式协议，未知模型默认按 Chat Completions 测试。

模型管理页获取 API 模型时沿用同一远端配置：`AppController.fetchApiModelOptions` 先读取当前
profile + Agent 的全局设置，再通过 `AgentConnectionManager` 和支持 `RemoteAgentApiModelClient` 的
adapter 在已连接 SSH 主机上执行脚本。脚本规范化 base URL 与 HTTP/HTTPS 代理，清空继承的代理环境后
仅在本次 `curl` 显式传入 `--proxy`，以 GET 请求 `${baseUrl}/models`；网络请求有连接/总时限、一次重试、
响应大小上限和分块 base64 回传。结果解析为有界、去重的 `ApiModelOption`，401/403、网络、工具缺失、
临时文件和无效响应都映射为短错误，不能覆盖已切换 profile、Agent 或 generation 的页面状态。
连接测试和模型列表均从 stdin 向 `base64` 传入响应，兼容 GNU/Linux 与 macOS BSD 工具；编码退出状态
必须成功后才输出 SUCCESS 和分块 DATA，编码失败不能被后续管道掩盖或被当作有效 API 响应。

API key 由当前读取结果仅在内存和远端脚本 stdin 中短暂传递，不作为 SSH 命令参数、`curl` 参数、诊断字段
或持久化数据。脚本用 `mktemp` 创建 header 与响应 body 临时文件，显式 `chmod 600`，把
`Authorization: Bearer` 写入 header 文件，并用 `curl --header @file` 引用；退出、HUP、INT 或 TERM 时
trap 删除所有临时文件。代理仅限规范化的 HTTP/HTTPS 地址并只作用于这次远端 API 请求；日志只记录
provider 与 URL、key、代理是否已配置，绝不记录其实际值。

当前只接受 HTTP/HTTPS 代理。`codex_global_settings.dart` 的模板使用单次 token 渲染，避免用户值
包含占位符时二次替换；Shell fixture 覆盖 `sh -n`、临时 HOME、Provider 保留、清空默认值、权限、
密钥泄漏和 Responses/Chat 错误映射。

## 10. Android 平台桥接、后台、文件、诊断和更新（当前实现）

`MainActivity` 注册以下平台 MethodChannel，并委托 `LocalLinuxManager` 注册本机 Linux 桥接。新增原生能力必须沿用有界参数、中文错误边界和主线程回调，
不能让 Widget 直接调用 Android API：

| Channel | Flutter -> Android 方法 | 职责 |
| --- | --- | --- |
| `top.asdb.agent/legacy` | `readLegacyProfiles`、`clearLegacyProfiles` | 一次性读取/清理当前包内旧加密 Profile |
| `top.asdb.agent/file_export` | `beginExport`、`writeExportChunk`、`finishExport` | 通过 SAF 选择目标并按最多 256 KiB 分块写入，失败清理半成品 |
| `top.asdb.agent/background` | `start`、`stop`、`moveToBackground` | 启停连接保护前台 Service；有连接时将根页面系统返回转换为移到后台 |
| `top.asdb.agent/app_update` | `enqueueDownload`、`queryDownload`、`installDownload` | 提交系统 APK 下载、查询字节/状态，以及申请权限或打开系统安装页 |
| `top.asdb.agent/diagnostics` | `flush`、`clear`、`setEnabled` | 同步原生内存日志的压缩保存/清空/开关；无 Activity 的后台引擎也注册 |

Android Manifest 声明网络、通知、wake lock 和 `foreground-service:dataSync` 权限。Flutter 的
`BackgroundConnectionBridge` 在任一 SSH/Agent lane 连接或回合运行时启停
`ConnectionForegroundService`；Service 创建低重要度 ongoing notification，并以有界 partial wake lock
和 Wi-Fi lock 提高进程及网络在后台的存活机会，并每 10 秒分别保活 retained Host 与 Agent transport。
Host 与 Agent 使用独立 socket，心跳请求通过各自 transport 发送，不能借 Host 指标连接写入 Agent exec。
Service 的 MethodChannel 心跳同一时刻最多允许一个请求在途；Flutter isolate 被系统暂停时只累计跳过次数，
不会排队堆积调用。Agent transport 同样合并尚未完成的 keepalive，避免回到前台时集中回放 SSH global request。
前台服务和回合完成通知都使用专用白色连接图标并声明 private 锁屏可见性，
不使用彩色启动图标作为 Android small icon。有活动连接时，服务器根页面的系统返回调用
`moveTaskToBack(true)`，不能 finish Activity；Activity 重建期间 `MainActivity` 通过 `FlutterEngineCache`
保留并复用同一 Dart 引擎，SSH/Agent socket 不会因普通 Activity 关闭而断开。用户从最近任务列表划掉 APP
时，`ConnectionForegroundService.onTaskRemoved()` 会先请求 Dart 关闭 SSH/Agent（包括持久化 Codex 会话清理），
再清除恢复意图、销毁缓存引擎并停止服务，不再把退出误当成后台驻留。

为覆盖整个 App 进程被系统回收的情况，Service 使用 `START_STICKY`。Flutter 在成功连接后只把需要恢复的
Profile ID 和 Agent lane 写入原生 `SharedPreferences`，不保存密码、私钥或 Token；Service 被重建时读取这份
意图，创建无界面 FlutterEngine，并通过 `--agent-background-*` 启动参数交给 `AppController`。Dart 会在
Activity 尚未回到前台时直接执行 SSH 和 Agent 恢复，日志顺序应为
`service_start -> sticky_service_restored_flutter_engine -> background_restore_requested -> reconnect_success`。
显式断开、删除服务器、修改 SSH 连接身份或 Controller dispose 会清空恢复意图并停止 Service，避免偷偷重连。
这条机制只覆盖系统普通回收和 Service 的粘性重启；用户“强制停止”应用、设备重启、厂商禁止后台启动或系统
撤销前台服务权限时，Android 不保证重新启动 Service，SSH 仍会断开。进程死亡后不会自动恢复原 Work 页面，
但连接和 Agent 会在后台恢复，重新打开 App 后会显示已连接并可进入会话。

进程仍存活时，`AppController` 会区分“用户明确断开”和 SSH/Agent 意外关闭。成功连接后保留每台服务器及
已连接 Agent lane 的连接意图；意外关闭按 `0/1/2/5/10/30/60` 秒退避（之后每 60 秒）持续恢复，等待期
仍向 UI 投影 `connecting`，使前台 Service 和 wake lock 保持。Host 恢复时，仍存活的独立 Agent 不重启；
Agent 自己断线时才重建其专用 SSH 并恢复 lane。Codex Unix listener 使 turn 不再依赖手机 SSH channel；
恢复 Work/AgentWork 时重新 resume 可见会话以补齐断线期间状态，会话列表已有缓存时不重新加载。用户明确断开、删除服务器、修改 SSH
连接身份或 Controller dispose 会使恢复代次失效，旧异步任务不能重新建立连接。SSH transport 的异常文本
会写入状态日志；仅进程标记未清理但 `ApplicationExitInfo` 没有 crash/native crash/ANR 证据时记录为 WARN，
不能再标成 FATAL 崩溃。

`TurnCompletionNotifier` 监听非当前 lane 的回合终态，在 App 不处于前台时发送本地通知。通知 payload 携带
`profileId + AgentKind + threadId`，由稳定哈希生成 id；`TurnCompletionDeduplicator` 按
`profileId + AgentKind + threadId + turnId` 有界去重。Codex 按会话来源和实际创建子 Agent 的事件判断身份，
收件人、等待对象、当前页面和导航返回栈都不是父子关系的证据。只有确认是主会话才发送完成提醒；
未知身份最多发起一次同一连接代次内的并发元数据查询，不读取聊天记录，不接管会话，无法确认时不提醒。
从协作卡片打开未知收件人时同样先只读查询，主会话按普通聊天打开，子 Agent 保持只读。点击通知时通过
`getNotificationAppLaunchDetails` 或 response callback 恢复目标并打开对应会话，随后取消该通知；通知权限、
插件初始化或厂商限制失败时只降级提醒，不影响 SSH/Agent lane。

终端入口在会话列表启用，`TerminalManager` 为每 profile 打开独立 PTY，`TerminalScreen` 负责 xterm 渲染、
输入、resize、bounded scrollback、隐藏、重试和显式关闭。文件管理入口打开独立 `FileManagerScreen`，通过
当前 SSH 的 SFTP channel 完成目录浏览、上传、下载、重命名、删除确认、复制/移动；下载经 Android SAF
分块写入并清理失败半成品。终端和文件操作不共享 Codex JSONL stdout，也不拼接 shell 路径执行文件动作。

Debug 模式由 Agent 图标连续十次点击开启。`DiagnosticLogger` 和 Android `DiagnosticLogBridge` 将普通事件
先写有界内存，不逐条压缩或写盘；每段按原始 UTF-8 限制为 1 MiB，各自最多保留 5 段内存。
后台生命周期、退出回调、可捕获异常及所有日志读取/分享/附件/清空操作触发 gzip 原子保存，磁盘共用最近
5 份 `.log.gz` 上限；压缩包单份允许 1025 KiB（含 gzip 开销），总上限 5125 KiB。列表显示实际压缩大小。
关闭 Debug 会先保存已有日志；旧 `.log` 启动时脱敏并迁移，失败保留原件。启动清理不依赖 Debug 开关。
FlutterError、
PlatformDispatcher 和 Zone 未捕获异常始终以 FATAL 级别记录。`DiagnosticLogBridge` 在 Android 侧捕获
Java 未捕获异常、进程异常退出线索和主线程长时间卡死（ANR 线索），并写入同一目录，所以下次启动可统一查看。
入缓冲前会移除 ANSI、私钥、URL 凭据、Bearer/API key、password/token/secret 等敏感值。预览解压时再次脱敏；
分享单份和附件直接使用已经脱敏的压缩文件字节，多份分享合并后压缩。解压限制原始大小，拒绝损坏或超限文件。
系统强杀/断电没有可靠退出回调，尚在内存的记录可能丢失；原生退出原因可在下次启动补记，不能声称零丢失。
诊断日志弹窗只读取当前进程正在写入的单个活动分段，不扫描或拼接历史文件；历史日志仅在分享或作为附件时按需列出。
日志 sheet 和选择器支持按文件多选、预览、复制、清空和系统分享；分享只生成临时副本，不删除原日志，清空
同时删除本工具生成的临时分享文件。工作页菜单“添加崩溃 / Debug 日志”默认只选中列表第一份（最新日志），
不优先选择崩溃日志；可手动改选或多选，遵守附件数量上限。确认后只加入输入框 `.log.gz` 文件附件，
MIME 为 `application/gzip`，不展开为提示词正文；发送时上传原压缩字节，选择时不会自动上传或发送。
系统分享入口仍默认不勾选。此前为定位会话滚动问题临时加入的 `TranscriptScroll` 高频事件及其几何采样
已经撤除；当前诊断日志不再记录滚动手势、滚动范围、分页布局或加载头动画。后台连接每 10 秒执行的正常
心跳也保持静默，只记录超过 5 秒的慢心跳、超过 15 秒的投递延迟、调度跳过和连接失败。

连接与加载另用低频 `DiagnosticTiming` 阶段日志定位等待：运行时探测、专用 SSH、Agent channel、
initialize、Provider 配置、会话与模型目录、磁盘快照、历史恢复及合并分别记录开始与终态。
`operation` 关联同一步的两条记录，`profile/agent/thread/generation` 区分并发服务器、会话和过期请求；
`elapsedMs` 用单调 Stopwatch 测量，终态区分成功、失败、超时、过期和跳过，附带可选数量及缓存命中。
记录沿用 Debug 开关、脱敏与轮转，不输出命令、配置、响应正文或异常正文，不增加网络探测、定时器
或逐条消息日志。这里测量的是 App 观察到的整个操作等待，不是服务端纯执行时间，也不用于首字指标。
开始后没有终态可帮助定位尚未返回的步骤；并发目录及嵌套阶段不能简单相加。

`AppUpdateController` 从 `PackageInfo` 读取已安装版本，Android 启动时以 5 秒超时查询 Gitee Release API；
只接受非 prerelease、合法 SemVer 且包含 `Agent-<version>.apk` 或历史兼容
`CodexRemote-<version>.apk` 的 Release。响应、标签、资源名和更新日志都有大小/条数上限；Build metadata
不参与版本先后。自动提示受 SharedPreferences 中的忽略版本约束，手动点击版本区域仍可再次查看已发现更新。

更新弹窗始终提供“手动下载”，点击后通过系统外部浏览器直接打开当前弹窗版本的 Gitee APK 资源地址，
与应用内下载共用 `appUpdateDownloadUrl`，兼容 `Agent` 和历史 `CodexRemote` 资源名。
应用内下载中或失败后仍可使用；该操作不创建或取消 DownloadManager 任务，也不关闭弹窗或忽略版本。
浏览器打开失败时显示可重试的中文提示，弹窗已关闭后的迟到结果不再操作页面。

更新弹窗的操作区显式固定为紧凑两行双列：第一行“忽略此版本 / 下次提醒”，第二行“手动下载 /
下载更新”。提醒操作使用弱化文字，手动下载使用描边，主下载/安装操作保持高亮；下载中隐藏忽略入口，
提醒改为“后台继续”，两个下载操作仍并排。不能把四个按钮直接交给 `AlertDialog` 的默认 `OverflowBar`，
否则普通手机宽度下会全部退为竖排。每个按钮点击区域至少 48 dp；窄屏和大字体允许文字自然换行，
不缩小系统字体或截断操作名称。更新日志独立滚动，底部操作固定可见。

下载交给 Android `DownloadManager`，目标文件名附加时间戳避免同名覆盖；Flutter 以约 1 秒节流轮询下载
字节数并展示下载中、完成、等待未知来源权限、等待系统安装和失败状态。“后台继续”只关闭弹窗，不取消
系统下载。下载版本、资源名和 `downloadId` 以受校验的 JSON 持久化；启动时会重绑仍存在的任务，已完成的
任务继续显示安装入口，失败或已安装版本会清理记录。回到前台时会重新查询处于安装/授权状态的任务；
用户取消系统安装后可重新打开安装，不会永久卡在禁用状态。查询和 APK 元数据读取在独立后台 executor，
MethodChannel 结果统一回主线程。安装前检查下载文件位于应用专属目录，并验证 `applicationId`、版本号递增
和当前 APK 的签名证书一致；随后由系统未知来源设置页授权，再使用下载任务返回的 content URI 打开系统
安装器。Manifest 的 `REQUEST_INSTALL_PACKAGES` 只允许发起该流程，不会绕过 Android 安装确认。

远端 stderr 会去除 ANSI/控制字符并写入有界 Debug 诊断日志，不能用原始 JSON/Rust 日志或环境警告遮挡
仍可用的会话；真正断线、认证失败和不可恢复错误仍明确显示。上述后台、通知、终端、文件和日志实现仍需在目标
Android 设备上验证通知权限、文件选择器、键盘、厂商后台限制和长时运行行为。

Codex 对未识别配置项的同一报告既可能在初始化时以 `configWarning` 发出，又可能在恢复对话时以
`warning` 重发。App 按当前服务器和警告内容的 SHA-256 摘要只提示一次，底部提示条显示 3 秒后
自动消失；期间点「详情」可查看完整报告，已打开的详情不会被超时关闭。
切换对话、重连或重启不会重复提示，忽略的配置项变更可再次提示。旧缓存中的同类系统提示不再显示，
引用警告的聊天正文、其他警告、错误和 Debug 原始日志不受影响。

### 10.1 本机 Linux 实验模式

服务器页的“本机 Linux”入口在 ARM64 Android 上提供可选 Debian 环境。APK 内置由固定 Termux 包复现的
PRoot、loader、libandroid-shmem 和 talloc；首次启用下载固定版本 Debian Trixie ARM64 rootfs，下载上限、
预期大小和 SHA-256 均在原生层校验，归档解压拒绝越界路径、硬链接、符号链接父目录写入和超过 256 MiB 的
展开内容。基础 rootfs 下载约 35 MB、展开约 173 MB，安装 SSH、Git、下载工具和后续 Codex 后占用继续增加。
首次安装的 APT 阶段优先使用阿里云 Debian 镜像，失败后才回退 Debian 官方源；DNS 优先继承 Android 当前
活动网络（包括 VPN），并以阿里云和腾讯公共 DNS 兜底。软件源更新、工具安装和缓存清理分别限时并显示阶段
进度，APT 禁止自动启动服务；已通过 SHA-256 校验的 rootfs 压缩包会在失败重试时复用，避免重复下载。

PRoot 从 APK 的 `nativeLibraryDir` 执行，Manifest 必须保持 `extractNativeLibs=true`；对应 Gradle 配置为
`packaging.jniLibs.useLegacyPackaging = true`。该模式会压缩 APK 中的原生 `.so`，再由 Android 在安装时
解压：Release APK 约 29 MB、包内未压缩内容约 66 MB 是预期结果。它会略微增加打包和安装时间，但显著降低
下载体积，不能为了恢复旧版约 64 MB 的 APK 或缩短少量构建时间而关闭。Android 禁止从可写 App 数据目录
执行下载文件，所以 PRoot 不允许运行时替换。生成脚本固定上游包和哈希，
`scripts/test-local-linux-runtime.sh [apk]` 离线校验 ARM64 ELF、依赖修补、文件哈希及 APK 内容。

Debian 位于 App 私有目录，只向外提供 `/root/workspace`，不主动绑定 Android 共享存储、应用凭据目录或宿主
Home。sshd 使用随机端口和随机密码，只监听 `127.0.0.1`，密码与端口通过 Android Keystore 支持的加密
SharedPreferences 保存；Flutter 将它注册为固定 `agent-local-linux` Profile，然后复用现有 SSH、Agent、终端
和文件管理链路。断开该 Profile 会停止 PRoot sshd，意外断线和进程恢复前会先重启本机 Linux；卸载会删除
Debian、Codex、工作区和本机 Profile。

这不是虚拟机或内核级沙箱：PRoot 只做用户态路径和身份转换，Linux 进程仍受 Android App UID 与系统限制。
当前只有 PRoot 本机 Linux 运行时限 `arm64-v8a`；APK 的 Flutter 运行时仍包含 `armeabi-v7a`、
`arm64-v8a` 和 `x86_64`。x86_64 模拟器只能验证本机 Linux 的 UI、状态机和 APK 内容，首次安装、apt、回环 SSH、Codex
安装/登录、后台恢复和长时运行必须在 ARM64 Android 真机验证。PRoot 环境无法提供 Codex Linux sandbox 所需
的 bubblewrap，因此固定使用 full-access 审批模式；模型推理和 Codex 安装仍需要网络，不是离线模型。

## 11. 隔离规则

| 数据/资源 | 必须的隔离键 | 当前/目标存放 |
| --- | --- | --- |
| SSH 主机客户端、连接状态、metrics request | profileId | 当前 ServerConnectionManager |
| Agent 客户端和连接状态 | profileId + AgentKind | 当前 AgentConnectionManager |
| 会话/模型列表和 loading | profileId + AgentKind + 当前 Provider | 当前 AppUiState lane maps；Codex thread/list 使用 modelProviders 过滤 |
| 活动时间线、运行态、目标 | profileId + AgentKind + Provider + threadId | 当前控制器用 active-key/thread guard；目标对象不长期持久化 |
| transcript/TokenUsage cache | profileId + AgentKind + Provider，cache 内再按 threadId | 当前 ThreadSessionCache；切换 Provider 时清空 lane cache |
| 请求统计/最近一笔指标 | profileId + AgentKind + Provider + threadId + 稳定请求身份 | 独立 requestUsageProvider/私有元数据文件；历史重放不新增，筛选/清空不改会话 |
| 草稿、模型、思考强度、完成计时 | profileId + AgentKind + threadId | 当前 StoredProfiles 复合键 |
| 审批队列 | profileId + AgentKind + threadId（请求 generation 由 Agent 客户端校验） | Flutter/Kotlin 控制器分桶；无 threadId 的旧协议使用 lane 兼容桶 |
| 待发附件 | 当前活动 AppUiState；写回用 profileId + AgentKind + threadId guard | 不持久化；离开会话清空 |
| 待发送消息队列 | profileId + AgentKind + threadId，另校验连接身份和 generation | 只存内存；切页保留原队列，断线/停止/失败暂停，进程结束清理 |
| Agent 安装 job | profileId + AgentKind；同 profile 共享串行锁 | 当前 AppController + AgentConnectionManager；generation 拒绝断开后的旧结果 |
| Agent 全局配置请求/状态 | profileId + AgentKind + requestId + connection generation | 当前 AppController + AgentConnectionManager；远程落盘在服务器用户全局文件 |
| 终端 | profileId | 当前 `TerminalManager` 的独立 PTY session；隐藏可保活，关闭/断开清理 |
| 文件管理列表/操作/剪贴板 | profileId + connection identity + requestId | 当前 `AppController` + `FileManagerScreen`；剪贴板仅内存，不跨服务器持久化 |

任何新增状态先确定隔离键，再决定放入 AppUiState、内存 cache 还是 StoredProfiles。旧 profile、
旧 generation 或旧服务器的异步结果不能写入当前选择。

## 12. 构建、版本、签名和发布

当前唯一 Android 构建入口是 scripts/build-android.sh 调用 Flutter：

~~~bash
./scripts/build-android.sh fast
./scripts/build-android.sh debug
./scripts/build-android.sh release
./scripts/build-android.sh all
~~~

它执行 flutter analyze、Flutter tests 和 flutter build apk，不执行旧 Kotlin app 模块的 Gradle task。APK：

~~~text
flutter_app/build/app/outputs/flutter-apk/app-debug.apk
flutter_app/build/app/outputs/flutter-apk/app-release.apk
~~~

每次应用修改完成后，默认执行本地 `publish --reuse`，交付包含本次修改的新 APK 并更新固定下载文件，
不再等待用户另行索要安装包。沿用稳定签名，同时递增可见 patch 版本和 build number；内网完整下载回验，
外网 FRP 只提供地址、不回验。只有用户明确暂缓出包时例外；纯文档更新不单独生成无功能变化的 APK。

Flutter 迁移已合并到 main；向 GitHub 和 Gitee 推送 main 或功能分支只同步代码，不自动触发云端出包。
两端只在推送 `v<versionName>` 版本标签时自动发布；手动运行也须使用已有且与 Pubspec 匹配的版本标签。
Gitee Go 的 Flutter 发布流水线只监听 `v` 前缀标签推送，使用固定 Flutter `3.44.8`、JDK 17、Android
Platform/Build Tools 36 和 NDK `28.2.13676358` 构建 Release APK。构建后由
`scripts/publish-tag-release.sh` 验证标签与版本、稳定证书，并归档 `Agent-<version>.apk`。随后调用
`scripts/publish-gitee-artifact.cjs` 创建正式 Gitee Release、上传同一 APK，并从公开下载地址回验大小和
SHA-256；全部完成才报告发布成功，不能把构建页的暂存构件当成 Release。仍保留 `dist/` 构件和发布结果元数据。
构建并行准备、缓存上传边界、阶段超时、依赖哈希和 Gradle 诊断的实测方案与 v1.8.175 数据见
[Gitee 线上编译优化记录](GITEE_BUILD_OPTIMIZATION.md)；后续优化暂缓，恢复缓存上传前必须重新核对体积上限。
Gitee Go 必须配置对版本标签构建可用的密文变量 `CODEX_RELEASE_TOKEN`，具备目标仓库写权限；缺失立即退出，
编译前检查身份与仓库访问。令牌只从环境读取，不进入命令参数、输出或下载请求，鉴权 API 不跟随重定向。
标签发布预检核对 `v<versionName>` 与 Pubspec、HEAD 一致；缺失或指向别处则拒绝。
上传前再次核对 origin 标签指向构建提交，不创建或移动标签、不重复编译；同名附件只回验，不覆盖。
发布回归/预检分别上限 120 秒，发布上限 900 秒；API 单次 30 秒、上传及整包回验各 300 秒，仍受总任务预算限制。
`test-gitee-release.cjs` 在云端以 loopback fixture 覆盖创建、补传、幂等、错误哈希、令牌隔离及超时。
仓库只保留 `.workflow/流水线-flutter-refactor-编译.yml` 一个 Gitee Go 配置，历史
`流水线-202608021802.yml` 已移除，旧入口在平台关闭；沿用现有 YAML 文件，自动入口显示为“版本标签发布”。
不要对同一版本同时推送标签和手动重跑；流水线本身不再自动创建标签。
GitHub 沿用 `.github/workflows/flutter-refactor-ios.yml`，标签构建三个平台成功后将附件上传 draft，
下载比对后发布正式 v<version> Release。预检/编译/发布分别限时 5/60/15 分钟，已有标签和附件不可覆盖。

Gitee 的 YAML 只调用 `bash scripts/run-gitee-release.sh`，不传 `main`，由同一个严格 Shell 顺序执行环境准备和
Android SDK 和 Gradle 下载的隔离回归，再调用 `bash scripts/publish-tag-release.sh`；任何阶段失败或超时立即退出，
不能依赖平台多条 commands 自动停止。Gitee 默认传入 `CODEX_RELEASE_BUILD_MODE=release`，只编译交付的
Release APK，不再先编未发布的 Debug APK；仍强制执行 analyze、全量 Flutter tests、稳定验签和原阶段超时。
需要诊断双变体时可显式覆盖为 `all`；其他发布入口的默认行为不变。构建日志打印实际门禁计划。
Gradle 缓存路径回归使用 Git 已跟踪的根目录 Wrapper JAR，
不依赖 Flutter 准备后才生成的、被忽略的 Android Wrapper JAR。
标签检出没有本地标签时，发布入口以 60 秒上限从 origin 获取精确的 `refs/tags/v<versionName>`，
之后仍严格核对标签提交与 HEAD；已有错误标签、远端缺失或获取失败必须拒绝发布，不创建或移动标签。
标签入口与旧分支入口统一通过 `prepare-ci-environment.sh` 准备 Flutter、Android SDK、Gradle 和引擎，
`1.8.175+307` 起，隔离 Gradle home、Node 和托管 Maven 准备后，`prepare-ci-sdk-pair.sh` 最多两路并行：
一路准备 Flutter SDK，另一路顺序准备 Android SDK 与 Gradle。两路都成功才运行原有仓库预检和引擎预热。
共享 3600 秒预算用 Linux 单调时钟传递，不因子 Shell 重置；两路保留各自阶段上限、原 PGID 与取消清理。
任一路失败立即向最外层监督器返回原退出码，由监督器清理存活同组进程；不能在调用方吞掉失败继续构建。
云端回归通过双向屏障确认并发，并覆盖两路失败、嵌套监督、忽略 TERM 的子进程、总预算耗尽和导出路径。
标签、版本和工作区校验通过后才下载，不能绕过旧入口已有的准备逻辑。Shell 变量在仓库脚本中展开，
避免 YAML 的变量预处理清空 SDK 路径。Flutter 缓存根目录可能是平台挂载点，禁止删除；
`prepare-ci-flutter.sh` 在根目录内加锁，从国内 `storage.flutter-io.cn` 下载固定版本的 SDK 压缩包，
核对发布清单固定的 SHA-256 并验证解压后的 revision，再启用子目录 SDK，兼容完整旧缓存。
工具准备不再从 GitHub 克隆；下载采用 HTTP/1.1、每次最多 300 秒、三次尝试和断点续传，失败保留
`.part` 文件供下一轮恢复。Pub 和 Flutter 引擎下载默认使用 Flutter 中国社区镜像，可由环境变量覆盖。
Gradle `9.1.0-all` 由 `prepare-ci-gradle.sh` 提前下载，华为镜像与两个官方地址各最多两次尝试，
HTTP/1.1、连接上限 20 秒、每次上限 300 秒、60 秒低速保护，固定官方 SHA-256 校验后才启用。
保留独立 ZIP 缓存，并按原 `distributionUrl` 的 MD5/base36 写入标准 Wrapper 缓存；不改写仓库 URL、
不伪造 `.ok`、不删除缓存挂载根目录。Wrapper properties 同步固定哈希与 60000ms 网络超时。
CI 的 `prepare-ci-gradle-home.sh` 在 `.workflow-cache/gradle-user-homes/` 创建每次独立的
`GRADLE_USER_HOME`，只链接原目录的 `caches` 和 `wrapper`；不继承用户级 `init.gradle(.kts)`、
`init.d` 或 `gradle.properties`，也不删除原配置、挂载根或依赖缓存。平台注入的项目仓库可能与
Flutter included build 的 `FAIL_ON_PROJECT_REPOS` 冲突，不能通过修改 SDK 或放宽仓库策略绕过。
CI 启用 `CODEX_CI_MAVEN_MIRRORS=1`：应用 settings 的插件仓库和
`ci-repositories.gradle` 中应用及插件子项目的 buildscript/依赖仓库优先使用阿里云镜像，官方源兜底。
Kotlin 的 `org.jetbrains` 与 ASM 的 `org.ow2.asm` 依赖只交给 Maven Central 镜像/官方源；`io.flutter` 引擎与 embedding
只交给 `$FLUTTER_STORAGE_BASE_URL/download.flutter.io`，防止 Google Maven 超时阻断本不属于它的依赖。
Central 必须保持完整 group 解析能力，不能再对它使用仅匹配 Kotlin 的 `exclusiveContent`：
该 API 同时收窄目标仓库，使 ASM、Guava、Gson 等 AGP 传递依赖错过国内 Central 镜像。
改为从其他仓库排除 Kotlin/ASM，覆盖后续添加的 Google 仓库；Flutter 专用仓库仍保持独占策略。
私有 Gradle home 只额外安装仓库内审核的 `ci-flutter-repositories.init.gradle`，按当前 Flutter SDK
的规范路径精确匹配 included build，通过 Settings 层补齐插件/依赖镜像与 Kotlin/ASM 路由；不修改 SDK、
不往其项目层添加仓库、不放宽 `FAIL_ON_PROJECT_REPOS`，不继承 Gitee 原 init 或凭据配置。
仓库预检使用含 Google 错误包与官方回退对照包的离线 Maven fixture，实际解析 Kotlin 编译插件、
三个 ABI 的 Flutter 引擎、embedding、Android 与普通 Central 依赖，并覆盖
`gradle-api:8.11.1 -> asm:9.7.1`、ASM Commons、Guava、Gson 传递依赖。
included-build compileClasspath、app legacy buildscript 和普通依赖均须使用完整 Central 镜像，
不能用官方回退掩盖镜像过滤错误；严格 included-build 仓库策略保持不变。
单次 Gradle 退出后清理其私有目录最多重试 5 次，避免 registry 收尾写入造成偶发“目录非空”误失败。
隔离阶段最多 60 秒；发行包准备后以 240 秒上限运行真实离线 Gradle 仓库预检，验证受污染的
合成用户目录会失败、隔离目录能加载严格仓库策略的 included-build 插件，并核对实际用户目录。
预检只使用临时工程和已校验的固定 Gradle 发行包；不改平台配置，也不向日志输出配置正文。
CI 必须有超时：`run-ci-stage.sh` 为环境/Android SDK/Gradle 隔离回归分别设置 300/300/600 秒，发布总任务上限 5400 秒；
共享环境准备预算 3600 秒，Node、Flutter SDK、Android SDK、Gradle 和引擎阶段分别最多 900/1200/1800/2400/600 秒，
每阶段还受剩余总预算约束。超时先 TERM，最多再等 30 秒强制结束，退出 124/137 并标出阶段；
中断必须清理当前任务子进程，不允许无限等待、无限重试或把超时当作成功。
顶层监督器独立于工作进程组，嵌套阶段复用并校验同一 PGID；sdkmanager/Pub 的阶段超时直接中止任务，
不会留下上一轮子进程继续重试。CI 显式禁用 Gradle 常驻 daemon，避免构建结束后保留无关守护进程。
Gradle HTTP 连接和读取各限 30 秒；Debug 与 Release APK 编译分别最多 1200 秒，
由外层监督整次 Flutter 调用，内部 Gradle 重试不会重新计算这 20 分钟预算。
CI 的 APK 阶段通过 `run-ci-profiled-apk.sh` 临时包装工作区生成的 Gradle launcher，向原 launcher
传入 `--profile`，完成后恢复原文件和权限；冷 checkout 从已验证 Flutter SDK 的 Wrapper 模板取原 launcher。
不修改 Flutter SDK、Wrapper properties、仓库策略或签名，也不新增一次编译、不上传 Build Scan。
`collect-ci-build-diagnostics.cjs` 仅采集本轮新生成的 Gradle HTML 数字字段及最慢 20 个任务，写入
`dist/build-diagnostics/{debug,release}.json`；日志输出阶段与最慢 10 个任务。原 HTML、命令行、环境、URL
和异常正文不进入产物。每轮最多 8 份、每份 4 MiB，报告采集失败不掩盖 APK 状态，强制 KILL 可能没有报告。
同一摘要记录 Gradle modules/build-cache/wrapper、Pub、Flutter 和 Android 的未压缩体积，各目录测量最多
2 秒；缺失或不可测记 null，不当作零字节。仍保持 Gitee `caches: []`，这些体积不是平台压缩上传大小，
也不能据此直接恢复整目录上传。各类 Gradle 操作可能重叠，不能相加；依赖解析耗时也不等同网络下载耗时。
诊断的启动器恢复/退出码/边界 fixture 与真实 Gradle profile 解析随原离线仓库预检运行，不额外启动 Gradle。
强制 KILL 后退出 trap 无法恢复临时 Pub 锁文件映射，失败重跑必须使用干净 checkout；发布入口仍拒绝脏工作区。
Gitee 入口设置 `CODEX_CI_PUB=1`，依赖阶段由 `prepare-ci-pub.sh` 执行：国内默认 Pub 源最多
尝试两次，遇到 HTTP 408/424/429/5xx、连接错误或超时后允许回退 `pub.dev`（同样最多两次），
单次限时 300 秒。每次均使用 `--enforce-lockfile`；镜像尝试只临时映射公共源 URL，保留所有版本
和 SHA-256，结束后恢复原锁文件。成功时刷新锁文件时间戳，避免恢复 checkout 旧时间戳后被 Release 的
`--pub` 判为过期，重复解析、下载并在测试之后漂移依赖版本；失败时仍保留原内容、权限和时间戳。
Release 继续保留 `--pub` 及模式对应的原生插件注册步骤，不用 `--no-pub` 绕过它。
版本冲突、哈希不一致或鉴权失败立即停止；超时/取消退出码不重试，自定义源不自动回退公共源。
错误分类剔除 `[CI]` 监督器行，不能把启动提示中的 `timeout 300s` 误当 Pub 网络超时。
本机默认离线依赖流程保持原行为。`test-ci-pub.cjs` 覆盖独立/监督运行、重试、回退、取消、
锁文件内容/权限及成功与失败的时间戳。
下载失败、半成品和错误 revision 不得破坏缓存挂载点。`scripts/test-ci-flutter.sh` 覆盖缓存与挂载，
`scripts/test-ci-flutter-download.cjs` 覆盖 HTTP 中断续传、Range 不支持回退和错误哈希拒绝。

Gitee YAML 的 `caches: []` 关闭跨构建缓存打包与上传，避免整套工具缓存
触发 HTTP 413 后阻断产出暂存；保留 `dist/` APK/元数据构件、作业内缓存及预装 SDK 复用。
不清理本机缓存，不跳过测试、验签或超时；全新 runner 可能重新下载未预装依赖。
`test-gitee-pipeline.sh` 检查该上传策略，恢复跨构建缓存前须验证体积受控方案。
Android 工具准备由 `prepare-ci-android.sh` 单独负责，不再把 Gitee Android 插件是否预装
`sdkmanager` 当作前置条件。脚本会从 `ANDROID_HOME`/`ANDROID_SDK_ROOT`、PATH 中的 sdkmanager、
常见 SDK 目录和缓存目录依次探测；缺少命令行工具时从 `googledownloads.cn` 下载固定的
Android Command-line Tools 12.0（SHA-256 校验后才启用），并把 SDK 根目录、许可证和
`platform-tools`、`platforms;android-34`、`platforms;android-35`、`platforms;android-36`、
`build-tools;36.0.0`、`ndk;28.2.13676358`、`cmake;3.22.1`
安装到选定的可写 SDK 目录，默认缓存为 `~/.cache/codex/android-sdk`。sdkmanager 的仓库地址通过固定工具实现提供的
`SDK_TEST_BASE_URL` 默认指向国内下载端点；已有完整 SDK 直接复用。缺失包第一次安装失败后，
余下尝试切换到 Google 官方仓库，仍由 sdkmanager 下载并校验，总计最多三次；显式设置
`CODEX_ANDROID_REPOSITORY_URL` 时不自动替换源。超时或取消立即退出，不触发重试或源切换；
SDK 总阶段仍受 1800 秒及共享环境剩余预算限制。隔离回归覆盖默认源缺包后的回退、
两个源均失败、自定义源保持不变，以及超时/取消不重试。
准备清单覆盖锁定插件自己的 compileSdk，而不仅是应用的 API 36：`jni`/`jni_flutter` 使用 API 35，
`package_info_plus`/`share_plus` 使用 API 34。三套 platform 均在准备阶段校验 `android.jar` 和 API 元数据，
优先复用有效缓存或 Gitee 预装，只补缺项；不强改插件 compileSdk，也不延长 APK 的 1200 秒上限。
回归覆盖旧 API-36-only 缓存补齐、只读预装三版本复用、缺失/错误 API 定向修复和 sdkmanager 假成功漏包，
避免 AGP 到 assembleRelease 才联网补装 SDK，耗尽编译预算。依赖升级时应同时复核所需 platform 清单。
缓存根目录、下载和安装均有锁，工具包、许可证、包内容和失败路径都有
`scripts/test-ci-android.sh` 的隔离回归，覆盖无预装 SDK、旧目录布局、空目录、缓存复用、
并发、下载失败、许可证失败和流水线入口环境传递。对 Gitee 导出的只读 SDK（如
`/mnt/pipeline-tools/standard/android/sdk`），先实际创建临时文件验证可写性；失败后切换到独立
SDK 缓存，锁、许可证、下载和包安装全部写到缓存，原 SDK 不会被改写或重新挂载。
切换缓存不再丢弃预装内容：在缓存锁内按 `source.properties` 和必要文件核对版本，
将缺少的兼容组件从预装目录复制到可写缓存，支持 reflink；有效缓存优先，损坏缓存可定向替换。
只复制本项目所需包，不复制整个 SDK、模拟器或系统镜像，也不以指向只读挂载的目录软链接代替安装。
预装 sdkmanager 通过限时版本检查后连同其工具目录复用，许可证复制后可写；完整预装 SDK 无需下载，
不匹配或不完整的组件仍按固定版本补装。单次组件复制限时 300 秒，继续受 SDK 总预算约束。
普通云端回归模拟只读写入失败，覆盖完整/部分预装、版本不符、损坏缓存替换、后续缓存复用和原目录不变；
不要求 Gitee 容器有 mount 权限，真实只读挂载回归复用同一组检查。
应用显式固定 CMake 3.22.1，准备阶段执行 CMake/Ninja 版本检查，缺失或损坏时补齐对应包；
`1.8.173+305`：国内 Android 仓库的 CMake ZIP 返回 404，Gitee runner 访问 Google 又会连接超时；
默认源下通过 `fetch-ci-dependency.sh` 从本仓库 Gitee 的独立孤立分支 `ci-deps` 获取官方原样 ZIP。
固定标签 `ci-deps-cmake-3.22.1-linux-x86_64`，并验证完整提交
`598abbd92d9711f953613ee51987bd5c71b23b4f`；归档大小为 22,308,647 字节，
固定 SHA-256 为 `9196644852a978012caf7a4067ba1898debf6cc204c3341562771e31080d6869`。
已有完整 SDK/预装包优先；PATH 中匹配的 CMake/Ninja 也可连同对应模块目录复制复用，不下载、不改变系统安装。
缺失时使用无凭据的公共 HTTPS Git 浅取固定标签，最多两次、每次 180 秒、低速 30 秒，
超时/取消立即退出；在独立临时裸仓库读取单个 blob，不 checkout、不运行 hooks、不修改应用 HEAD 或索引。
提交 ID 与 SHA-256 均核对后才原子写入 ZIP 缓存，再在临时目录校验版本和工具可执行性后
才替换目标版本；错误哈希或不完整包保留旧安装。其他 SDK 包继续使用国内仓库，避免该 ZIP 的 404
触发全仓库换源和长时间清单请求，不依赖 GitHub 或 Google 下载可达性。
`ci-deps` 包含经过校验的小型依赖、来源和保留的许可证说明及 SHA256SUMS，不放完整 SDK/NDK/Flutter，不合并到 main，
不移动已有标签、不使用 LFS；依赖分支和 `ci-deps-*` 标签不匹配版本发布触发器，不产生出包。
显式自定义 SDK 仓库仍由 sdkmanager 完整处理；自定义 CMake 静态地址要求显式 SHA-256，
保留 curl 连接 20 秒、单次 180 秒、低速 30 秒、两次续传上限。
SDK 回归内调用 `test-ci-dependency.sh`，使用本地 Git fixture 覆盖固定提交、哈希、缓存离线复用、
路径拒绝、失败保留原文件、有限重试和终止码；默认源接线回归验证 Gitee 固定参数与失败停止。
原有工具复用、不兼容版本、ZIP 工具缺失和自定义源隔离继续覆盖，不访问公网，也不依赖 Python。
版本检查接受官方 Android 包的 `3.22.1-g37088a8`（`-g` 加十六进制构建标识）及无后缀的
`3.22.1`，完整匹配首行，拒绝不同补丁版本和预发布后缀；工具非零退出仍判定损坏。
回归使用官方多行版本输出，并覆盖缓存复用、错误版本和工具运行失败；失败日志区分缺失、版本不符与运行失败。
定向修复回归核对许可证确认及实际包安装；默认源的 CMake 由独立 ZIP 修复，未托管包仍由 sdkmanager 安装。
`1.8.174+306`：按用户要求将必要小组件扩展到依赖分支，总归档 344,937,827 字节，每文件最多 40 MB；
依赖总预算 400 MB，免费仓库总上限 500 MB、单文件上限 50 MB。托管 Node 22.17.0 Linux x64、
Android Platform 34/35/36、Build Tools 36.0.0、Platform Tools，以及约 1.58 MB 的 AndroidX 测试依赖包。
组件按独立标签浅取，固定完整提交和 SHA-256；分片只保存一次，合并后验证完整原包。每个标签仅含该组件，
不因下载小包拉取整个依赖分支。保持 Gitee 预装/缓存优先，仅补齐缺失项，并尊重自定义 SDK 源。
更新时检查历史 Git 对象与全部保留版本的总容量；达到预算即停止增加，不自动改写历史。
Gitee 环境准备在 Node 后增加 420 秒上限的 Maven 阶段，使用校验后的私有文件仓库，统一纳入 3600 秒预算。
Flutter integration_test 的 runner/rules `1.2+` 和 espresso-core `3.3+` 只从托管模块元数据解析，
避免 Google 版本查询连接超时；传递依赖仅限定托管的具体版本，不影响其他插件选用新版本或 Central 全量解析。
原包保留 POM/AAR/JAR、许可证、来源及逐文件摘要；动态模块版本元数据只声明归档内实际存在的版本。
云端预检补充分片缺失/乱序/坏哈希、动态版本跨仓库和未托管版本路由回归；签名、Release 发布和超时策略保持。
完整缓存复用不调用 sdkmanager 的安装或许可证步骤。
SDK 回归断言失败输出脚本行号及隔离 fixture 日志末尾，保留原退出码和清理，便于定位快速失败。
将 SDK 的 `cmake/3.22.1/bin` 加入 PATH，避免直到 native 编译才发现缺少 Ninja。
`test-ci-android.sh --read-only-mounts` 在独立 mount namespace 中使用真实只读挂载，验证冷/热缓存、
环境变量和 PATH 探测、只读缓存报错、下游环境传递与原 SDK 内容不变；工作流自测在有挂载权限时自动执行。
SDK 回归使用构建已有的 JDK 17 ZIP 文件系统生成测试工具包，保留 sdkmanager 的 Unix 可执行权限，
文本断言使用基础 grep；不要求 Gitee 容器另外预装 Python 或 ripgrep。依赖缺失在脚本入口明确报错，
回归仍受流水线 300 秒阶段上限约束。

Gitee Android 容器不保证预装 Node。`prepare-ci-node.sh` 在 Flutter 测试前准备 Node 并导出其 bin 目录，
已有 Node 18+ 可复用，否则下载固定 Node 22.17.0，核对官方 SHA-256 后在独立缓存内启用；
下载、锁等待和总阶段均有超时，不改系统 Node。Claude Linux 安装回归仍执行，不能因缺 Node 跳过；
fixture 在创建临时 HOME 前检查依赖，避免把缺工具误报为符号链接路径错误。

构建必须保持 `packaging.jniLibs.useLegacyPackaging = true` 和最终 Manifest 的
`extractNativeLibs=true`。这是原生库压缩交付及 PRoot 从 `nativeLibraryDir` 执行的共同契约；发布门禁使用
`scripts/test-local-linux-runtime.sh <release-apk>` 检查，不得仅依据 APK 文件大小判断 ABI 是否完整。

签名是不可破坏的升级契约：

- keystore/codex-remote-stable.keystore；Debug/Release 共用 stable signing config；
- 证书 SHA-256 为 72:72:22:18:70:9A:6D:7F:D0:E8:0B:94:49:03:AE:29:61:B4:CF:A8:AB:E0:35:86:F6:02:AC:DC:1E:A0:F5:2A；
- 不删除、重生成、替换 keystore 或 alias；每次交付包含代码修改的新 APK，都将 Pubspec 可见语义版本
  至少递增一个 patch 版本，并同时增加 build number，不能只增加 build number。

本机发布脚本会验签、原子替换 `/var/www/html/codex.apk`，同时更新兼容别名
`/var/www/html/agent.apk`，并绕过代理校验：

~~~text
内网：http://192.168.8.107/codex.apk
外网：http://frp.asdb.top:18080/codex.apk
~~~

本机默认只回验内网地址；外网 FRP 地址仍随发布报告提供，但不作为本地出包门禁，只有显式设置
`CODEX_LOCAL_VERIFY_URLS`（或兼容的 `CODEX_LOCAL_VERIFY_URL`）时才回验。

每次交付 APK 或下载链接时，无需用户再次提醒，必须同时给出两个完整地址、版本、APK SHA-256 和签名
证书信息。不要在文档、提交或回复中写访问 token。

## 13. 本地测试环境与门禁

当前本机环境：

~~~text
Android SDK：由 scripts/android-sdk.sh 解析（当前容器为 /var/lib/docker/volumes/android-sdk/_data）
adb：$ANDROID_HOME/platform-tools/adb
AVD：asdb_api34（通常 emulator-5554，以 adb devices -l 为准）
推荐竖屏：1220x2712；后续 UI 验收不再覆盖横屏
自动门禁最低：短边 1080、长边 2400
~~~

冒烟测试会按需启动模拟器：

~~~bash
./scripts/emulator-smoke.sh debug
~~~

emulator-smoke.sh 默认保留 App 数据、服务器 Profile 和 Keystore；仅 --reset-data 才清除当前
应用数据。脚本会验证竖屏截图、最小尺寸、前台包名、Crash/ANR 和系统错误弹窗。推荐尺寸不是
精确硬限制；截图验收应记录实际 PNG 宽高。
直接冒烟或 `check`、`full`、`publish` 的冒烟阶段结束时默认停止项目模拟器。脚本的退出处理
覆盖正常结束、缓存命中、失败和可捕获的中断。只有需要接着手工调试时才设置 `CODEX_KEEP_EMULATOR=1`。
`scripts/test-emulator-smoke.sh` 使用隔离的模拟设备验证启动、缓存、关机与错误码。

### 13.1 当前 Flutter 自动测试

~~~bash
./scripts/flutter-tool.sh analyze --no-pub
./scripts/flutter-tool.sh test --no-pub
~~~

每次修改先运行最近的定向测试，再按风险只选择一个主门禁：纯函数和局部 UI 用 `quick`，普通功能用
`check`，SSH/Agent/持久化/Android 宿主等高风险修改用 `full`，交付 APK 直接用 `publish`。工作流或构建
脚本自身的修改需要先通过 `bash -n` 与 `scripts/test-workflow.sh`，并真实跑一次 `check -> full` 验证缓存
衔接。风险矩阵和完整命令以 `docs/LOCAL_WORKFLOW.md` 为准。

同一源码指纹下，成功的 Debug 或 Release stamp 都证明 analyze 和完整 Flutter 测试已经通过；后续门禁
只补构建缺失的另一种 APK，不重复验证或重建已有 APK。执行前可用
`./scripts/build-android.sh all --reuse --plan` 查看只读计划。`dev-workflow.sh` 每次退出都会输出阶段与总耗时，
并写入 `.workflow-cache/latest-workflow-timing.tsv` 及最多 100 份历史记录。

当前测试文件：

| 文件 | 覆盖 |
| --- | --- |
| test/widget_test.dart | 空服务器首屏、1220x2712 连接阻塞遮罩、Back 阻断、2x 字体、私钥密码入口、未保存编辑确认 |
| test/app/app_controller_test.dart | 初始化/持久化、Profile/指纹/资源/目录、附件与全局配置/API 模型获取/自定义模型目录和同步 generation、运行时安装，以及子 Agent 多层导航、加载中/重复返回、失败重试、错误 thread 防污染、会话设置隔离、审批按 thread 隔离/精确回答和迟到回调保护 |
| test/app/message_queue_test.dart | 三种 Agent 的多条 FIFO、明确终态调度、编辑/删除/引导、延迟上传和部分失败重试、停止/断线/配置失效、跨线程/Agent 隔离、异步问题回复与派发互斥 |
| test/app/thread_title_test.dart、test/agent/thread_title_test.dart | 三种 Agent 首次发送/失败回退、非阻塞队列、手动命名竞态与跨线程隔离；提示边界、完整 Responses/SSE 与 Chat 响应校验 |
| test/app/request_usage_controller_test.dart | 稳定请求合并/去重、累计量拆分、服务器/Agent/Provider/线程隔离、历史过滤、清空防重放、读写失败重试、保留边界、元数据隐私及自然日筛选 |
| test/persistence/request_usage_store_test.dart | 独立实例读写、原子替换、版本/损坏/大小/数量限制、非法行保留有效数据及并发写入 |
| test/ui/usage_history_screen_test.dart | 四种日期范围、汇总/未知值、确认清空、错误重试和单行指标整块点击/窄屏大字体 |
| test/app/profile_scoped_back_stack_test.dart | profile + Agent 栈隔离、pending pop 幂等、取消/迟到回调保护和清理 |
| test/domain/models_test.dart | Profile 默认值、Agent 模型字段、复合偏好键、上下文/差异辅助模型 |
| test/domain/model_catalog_test.dart | 空远端目录下保留会话模型/effort、自定义模型 ID/名称/token 上限、远端/自定义合并、隐藏、编辑恢复、API 选项筛选/应用，以及 OpenCode `custom-api/`、旧 `codex-remote/` 迁移、effort 和 managed ID |
| test/persistence/profile_store_test.dart | 归一化、条目/草稿边界、旧 Agent 键迁移、OpenCode ID 归一化/去重/持久化迁移、旧加密 Profile 一次性导入和损坏数据降级 |
| test/ssh/server_connection_manager_test.dart | 指纹规范化、多服务器隔离、客户端复用、旧结果防护、资源请求去重/断线清理、目录 capability/排序/扫描上限，以及附件上传和远程下载的身份、generation、类型与大小边界 |
| test/ssh/server_metrics_test.dart | 采样协议解析、兼容短格式、非法/哨兵值和大小边界 |
| test/agent/codex_protocol_test.dart | JSONL 编解码、generation、模型/会话/时间线/回合/附件兼容解析和字段边界 |
| test/agent/codex_agent_client_test.dart | app-server 命令的环境加载/workspace shell quoting、空 `remoteCommand` 拒绝，以及缓存校验与完整/只读历史回退计时 |
| test/agent/client_startup_timing_test.dart | 专用 SSH、channel、握手与配置耗时，失败/超时清理及可选计时资源失败降级 |
| test/agent/user_input_flow_test.dart | 真实 JSONL adapter/controller 的提问解析、回答、跳过、撤销、请求编号类型与 thread 隔离 |
| test/ui/user_input_dialog_test.dart | 提问弹窗、选项说明、自定义输入、多问题、队列、键盘/大字体、私密输入与失败重试 |
| test/agent/codex_global_settings_test.dart | Shell 语法、临时 HOME 配置读写、Provider/Key/`supports_websockets` 保留与更新、权限、`/models` 解析/去重、0600 header 文件和密钥不泄漏、自动 Responses/Chat 回退、显式 API 协议严格不回退和 HTTP/网络错误映射 |
| test/agent/opencode_agent_client_test.dart | capability、workspace quoting、运行时生命周期、全局设置、真实 Key、Provider 前缀、模型同步/tombstone/缓存和显式 API 协议 |
| test/agent/open_code_bootstrap_test.dart | 打包 bridge hash、生产 bridge 的缓存包含口径/未知窗口用量、固定版本探测、安装/卸载脚本语法、HTTP/HTTPS 代理防注入和托管卸载边界 |
| test/agent/claude_code_agent_client_test.dart | Claude CLI/Node 探测、连接组件校验与安装/卸载边界、JSONL 接入和启动环境隔离 |
| test/ssh/ssh_server_client_test.dart | `sh -s`/长任务脚本只走 stdin、EOF、非零退出、输出上限、超时，以及跨 chunk UTF-8/CRLF/末行进度回调 |
| test/agent/remote_bootstrap_test.dart | runtime 探测、兼容命令、依赖错误、固定版本、HTTP/HTTPS 代理防注入、进度解析和安装/卸载边界 |
| test/agent/codex_event_reducer_test.dart | turn/delta 生命周期、后台 thread 隔离、TokenUsage 窗口保护、旧 turn 完成防护，以及空 started/完整 completed 的乐观用户消息与图片附件合并 |
| test/agent/agent_connection_manager_test.dart | profile + Agent lane、host 断开、generation/旧请求防护、连接前不提前暴露 capability、steer 转发和自定义模型同步迟到结果隔离 |
| test/agent/thread_session_cache_test.dart | 会话缓存 TTL、LRU、权重上限和上下文用量隔离 |
| test/app/resume_lifecycle_test.dart | resume 通知缓冲/顺序、迟到响应保护、恢复期间统计只记一次，以及返回列表后后台 timeline/TokenUsage/请求统计隔离；并发目录、磁盘预览、恢复/合并/重放与过期请求的阶段日志 |
| test/ui/sub_agent_presentation_test.dart | 子 Agent 状态映射、同 turn 终态保护、跨 turn 重启、相邻活动分组和稳定身份色 |
| test/ui/model_selection_presentation_test.dart | catalog id/wire model 匹配、模型/effort 标签和容量格式 |
| test/platform/local_file_exporter_test.dart | Android 导出会话 begin/write/complete/abort、分块上限和关闭后拒绝写入 |
| test/platform/turn_completion_notifications_test.dart | 完成通知 payload、稳定通知 id、bounded 去重、子 Agent 过滤和点击导航解析 |
| test/platform/diagnostic_logger_test.dart | 十次点击计数、日志开关、1 MiB 原文/5 段内存与 gzip 磁盘保留、升级迁移、脱敏、同步崩溃保存、写失败重试、合并 flush、清空不复活、压缩附件/导出、损坏及解压超限保护 |
| test/platform/diagnostic_timing_test.dart | 阶段开始/终态配对、并发身份、单调耗时、超时/异常保留、日志失败隔离及 Debug 开关 |
| test/ui/diagnostic_log_sheet_test.dart | 最新日志默认选择且不优先崩溃、多选确认、附件数量上限、分享不预选及小屏滚动 |
| test/platform/app_update_manager_test.dart | Gitee Release/资源筛选、SemVer 与 prerelease 排序、忽略提示、进度/容量辅助函数，以及下载到安装的状态机 |
| test/ssh/terminal_manager_test.dart | 每 profile PTY session、generation/身份失效、输入/输出上限、历史恢复、断开和重试 |
| test/ui/markdown_links_test.dart | HTTP Markdown/裸链接识别、label 后中文说明边界、目标 URL 不重复显示、远程路径安全编码/解码、非法路径和保存文件名清理 |
| test/ui/work_content_test.dart | 图片工具路径提取、非图片工具拒绝、图片 MIME 映射、保存文件名清理和附件 MIME/文本分类 |
| test/ui/workspace_picker_dialog_test.dart | 父/子目录、确认、加载和关闭、错误显示，以及窄屏/放大字体边界 |
| test/ui/agent_settings_dialog_test.dart | Codex/OpenCode 字段顺序、真实 Key 回显/隐藏、测试草稿、保存二次确认、Provider 保留、IME 尺寸和忙碌状态 |
| test/ui/remote_setup_dialog_test.dart | 运行时信息、固定版本/路径、代理输入、总体/下载进度、失败重试、最小化，以及先聚焦再注入 IME inset 的键盘避让与信息收起 |
| test/ui/app_update_dialog_test.dart | 更新日志、下载完成、安装等待、后台继续、浏览器地址/失败重试/任务保留，以及 320/360/390 dp 两行双列几何、大字体、长日志滚动和提醒回调 |
| test/ui/thread_list_and_lifecycle_test.dart | Agent 断线隐藏缓存列表、搜索过滤、`working` 运行态、Work 生命周期键盘收起及离线设置进入统计页 |
| test/ui/claude_code_workflow_test.dart | 生产 Claude adapter/controller/WorkScreen 配合受控 JSONL 对端，覆盖 capability 菜单、发送/流式回复、批准/拒绝、停止、重开和跨 Agent 历史隔离 |
| test/ui/server_metrics_strip_test.dart | 资源指标在目标竖屏中保持自然宽度、紧凑间距和左对齐 |
| test/ui/work_screen_layout_test.dart | Work 页面原版时间线布局、思考/命令折叠、图片卡片、Composer 控件顺序、处理中指标显示/完成隐藏与窄屏大字体无溢出 |
| test/ui/message_queue_ui_test.dart | 三种 Agent 的发送/停止按钮、队列操作、附件选择/编辑本地暂存、跨页面 picker 结果隔离、窄屏大字体与键盘避让 |
| test/ui/mcp_tool_card_test.dart | MCP 默认折叠、流式更新保留展开状态、条目/会话隔离、空输出、长按复制和窄屏大字体 |

OpenCode bridge 另有 Node 门禁：`scripts/test-opencode-bridge.cjs`、
`scripts/test-opencode-bridge-scheduling.cjs`、`scripts/test-opencode-bridge-question.cjs` 和
`scripts/test-opencode-bridge-integration.cjs`，统一由 `scripts/test-opencode.sh` 执行，覆盖协议映射、
调度、question/审批和固定 OpenCode runtime 集成。已有 `quick --force` 通过记录只能证明这些 bridge
fixture，当次真实服务器和 Android 端到端仍需单独验证。

Claude Code 的 `scripts/test-claude-code-bridge.cjs` 使用假 CLI 验证协议和异常边界，
`scripts/test-claude-code-cli.cjs` 使用已安装官方 CLI 与隔离的本地 Anthropic SSE fixture 联调。
`claude_code_agent_client_test.dart` 中真正执行 Linux SSH 安装脚本的集成测试只在 Linux 运行，
其余 adapter/协议测试保持跨平台。GitHub Android Ubuntu job 和 iOS macOS job 均执行完整 Flutter
测试，前者验证 Linux 安装、hash 校验、卸载保留用户数据和大脚本 stdin 传输，后者验证 macOS 兼容性。
`integration_test/claude_code_workflow_test.dart` 在 Android 设备上复用上述 Claude UI 工作流，
使用生产 adapter/controller 和受控 JSONL 对端；设备执行结果须单独记录，不能由 Widget 测试通过推定。
这两类受控对端均不调用真实模型，也不替代用户 SSH 服务器登录、实际供应商 API 或厂商后台验收；
验证分层见 [Claude Code 验证记录](CLAUDE_CODE_VALIDATION.md)。

`integration_test/message_queue_workflow_test.dart` 使用真实 AppController/WorkScreen 与内存 Agent/Host 对端，验证
队列及编辑弹窗的 Android 真实软键盘避让；不访问真实 SSH 或模型。附件选择由受控 picker 返回值验证，
不能代替厂商相册/相机/文件选择器的端到端验收。

`integration_test/app_update_dialog_layout_test.dart` 在 Android 使用生产更新弹窗与内存下载/安装对端，
验证真实字体下的两行双列、长日志独立滚动、2 倍字体和下载/安装入口；不检查线上 Release，
不下载真实 APK、不调用系统安装器。设备测试结束后仍须覆盖安装正常 Release。

已有提问弹窗、队列和 Claude 工作流的受控 Android integration 入口，尚无 golden test 或覆盖全部 Work/会话/文件/终端的 UI 测试；真实远端
app-server、Android 前台 Service 和系统通知展示仍没有自动化覆盖（通知协议/去重逻辑已有纯 Dart 测试）。
当前 `codex_agent_client_test.dart` 也未覆盖握手、请求超时、事件、审批或断线。新增共享状态、持久化、
连接生命周期或跨页面行为时，必须补测试，不能只运行一个 Widget 用例。

最近一次本机验收记录（2026-08-08，当前工作树）：`flutter analyze --no-pub` 为 0 问题，完整
`flutter test --no-pub` 共 338 项全部通过；最终 release APK 位于
`flutter_app/build/app/outputs/flutter-apk/app-release.apk`，大小 66,240,919 bytes，SHA-256 为
`c208a45ce9a1225b7d9469ee1471c4d98e47067e6be38e2540669132125781d5`。产物核验结果为
`applicationId=top.asdb.agent`、应用名 `Agent`、`versionName=1.8.5`、`versionCode=125`，签名证书
SHA-256 为 `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`。

本轮对话页视觉迁移（2026-08-08）将 Flutter Work 时间线恢复为原版结构：助手 Markdown 直接铺底、思考/计划
折叠行、命令状态卡、图片查看卡、居中回到底部按钮和一体化 Composer；新增 `work_screen_layout_test.dart`
覆盖 1.5K 竖横屏和展开交互。完整 Flutter test 已增至 340 项，Analyze、Debug/Release 编译和 Android 14
模拟器 smoke 均通过。Release 产物为 `versionName=1.8.6`、`versionCode=126`，SHA-256 为
`65b6d36ce8f78d8226ad54c93597ece9d6c0f0c194f6c40cac937272a85294cb`，继续使用原稳定签名。

2026-08-09 再次以旧版 Compose Work 页面和真机截图逐项核对：Flutter 工作页使用原版局部颜色、6 dp
思考/命令/图片表面、17 dp 主图标和 36 dp 浅色发送/停止按钮；补齐运行中、完成和已停止耗时尾行，
并恢复文件修改、工作区差异卡和全屏差异查看。模型、思考强度、权限和上下文仍按会话实际状态显示，
不为截图写死。主动停止成功后本地停止标记优先于 app-server 随后的 `completed` 状态；最近一次完成或
停止耗时会按服务器、Agent 和会话持久化，返回重进及冷启动均恢复。`work_screen_layout_test.dart` 同步
覆盖停止耗时和文件差异入口。

同一产物经 `./scripts/emulator-smoke.sh release --force-install` 验收：Android 14 模拟器竖屏
1220x2712、横屏 2712x1220 均启动成功，进程存活，最近 1200 行该包 logcat 无 FATAL/ANR。截图位于
`.workflow-cache/emulator/latest-release.png` 和 `.workflow-cache/emulator/latest-release-landscape.png`。
该 smoke 只证明安装、启动、方向、包名和基础页面稳定，不代表真实 Gitee 下载、未知来源授权、覆盖安装、
SSH 或 Agent 端到端已经验收；应用内更新的 Android 系统流程仍按下方手工清单真机验证。

### 13.2 当前手工回归清单

下表是每次相关改动必须执行的场景，不代表本次工作树已经全部通过：

| 场景 | 预期 |
| --- | --- |
| 首次启动 | 只显示服务器列表，不出现异常白框或 Flutter Demo 页面 |
| Profile 编辑 | 默认用户 root；表单可滚动；输入框和键盘不重叠；返回未保存时询问 |
| 密码/私钥连接 | 首次显示 SHA-256 指纹；变化时显示旧/新指纹；取消不保存；确认后严格连接 |
| 多服务器 | 同时连接 A/B，切换和断开不串状态 |
| 资源指标 | 列表进入时立即采样，前台周期刷新；详情单位正确；断开和切后台后停止更新且不串服务器 |
| 连接中 | 半透明遮罩覆盖全屏，中央只有圆环和下方取消连接按钮；Back 和重复点击被阻断，取消可退出，成功后无额外空白等待 |
| Agent lane | SSH 已连接后 Codex/OpenCode/Claude Code 各自 initialize 成功；model/list 与 thread/list 独立失败不让页面崩溃；切换 lane 不串状态 |
| Codex 安装 | 无/旧版本时显示环境与路径；HTTP/HTTPS 代理、总体/下载进度、最小化后按钮进度、点击恢复、失败重试、复检和自动进入列表；系统同版本直接复用 |
| Codex 卸载 | 删除整个 Codex Remote 托管 root、wrapper 和附件暂存；运行中的托管 app-server 被关闭；若曾安装 OpenCode 则需重新安装；系统 Codex、VS Code、~/.codex 和工作区保留 |
| OpenCode 安装 | 缺失、版本不符或 bridge hash 不符时显示两阶段进度；代理、最小化后按钮进度、点击恢复、失败重试、复检和自动进入列表正确；所选版本与打包 bridge 同时匹配且 launcher 支持版本选择才复用 |
| Agent 版本 | 三个版本目录独立刷新；升级/降级只重连对应 lane；安装中冻结目标，失败可换版本重试；Claude 直接修改现有 CLI，保留登录配置并严格复检 |
| OpenCode 卸载 | 只删除 OpenCode 托管子目录和 wrapper；共享 Node、Codex、附件暂存、~/.codex、VS Code 和工作区保留 |
| Agent 全局配置 | Codex/OpenCode 从服务器读取实际 URL/Provider/模型/effort/代理/Key；Claude Code 读取/保存原生 URL/Key/默认模型/effort，保留已有上下文配置；Codex 自定义 Provider 另有 WebSocket 策略；保存需二次确认并重连当前 Agent，测试发真实最小请求且不保存 |
| 工作目录 | 纯 SSH 不弹；当前 Agent 首次成功只弹一次并立即记忆；浏览/上一级/错误/稍后/确认正确；连续请求、切服务器/Agent和断线不串结果 |
| 会话 | 新建、搜索、刷新、重进缓存、180 秒恢复、历史下拉分页和运行转圈不串服务器/Agent |
| Work | 发送/流式输出/停止、审批和 user-input、权限切换、模型/草稿恢复、上下文缓存、压缩/回退/归档/重命名/审查/目标 |
| 会话复制 | 右上角「复制」子菜单可复制当前会话的深度链接，或按时间顺序导出用户和助手的 Markdown 正文。按需只读加载历史与完整正文；读取失败或超过剪贴板上限不复制残缺内容。原有本轮回复复制按钮仍只复制该轮回复 |
| 长历史与流式展示 | Codex 历史超过既有解析上限时保留最近部分；正好达到行数上限不算丢行。未变的不可变消息复用显示解析，行键与索引随历史更新，不随输入框或计数器更新重建；用户引用压缩提示仍显示 |
| 网络切换与分页 | 慢 SSH 连接完成后不得选择回旧服务器；同一 Agent 连接刷新列表失败，保留旧列表及游标。断线使原游标失效 |
| 会话深度链接 | Android 可打开 `asdb-agent://conversation/<profileId>/<agent>/<threadId>`；使用本机已有服务器配置，不包含地址、账号或密钥，不是公共分享。未连接需先确认；无对应配置不创建配置、不猜测服务器 |
| 附件 | 图片/文件多选、大小/数量限制、上传中状态、部分失败、移除、纯附件发送、发送失败恢复和切换会话隔离 |
| 图片/Markdown/文件 | “查看了图片”、远程图片链接与 Markdown 图片说明按点击预览。`sandbox:/mnt/data/…` 栅格图片复用当前服务器的图片读取与缓存，不预取、不访问独立模型沙箱；服务器缺图提示另存到工作目录。图片外层显式链接优先。HTTP/HTTPS 链接继续先确认，其他远程文件链接用 SAF 流式保存 |
| 文件管理 | 目录浏览、上级目录、刷新、多选、上传、下载、重命名、删除确认、复制/剪切/粘贴；切服务器/断开不串结果 |
| 终端 | 会话列表进入 PTY；键盘输入、resize、输出历史、隐藏/重试/显式关闭；Codex JSONL 不被污染 |
| 后台与通知 | 切后台保持服务和 SSH；回合完成只发一次通知；点击通知恢复正确服务器/会话；拒绝通知权限不崩溃 |
| Debug | 连点十次开启；日志持续写入并轮转；预览、复制、清空、系统分享；敏感值不出现在导出文本 |
| 应用内更新 | 自动/手动检查、无更新和失败提示、绿点与更新日志、忽略版本、下载进度、弹窗后台继续、失败重试、手动下载经浏览器打开当前版本 APK、未知来源授权、系统安装页；升级后确认 Profile 仍在且签名未变 |
| 并发与返回 | resume 同时收到 delta、列表与 Work 来回、系统 Back、SSH 断开、切后台再回来不会覆盖错误 thread |
| 竖屏/字体 | 推荐 1220x2712 竖屏、放大字体无截断；同时核对实际截图尺寸 |
| 进程重建 | 加密 Profile 可恢复，断线不会伪装成已连接 |

### 13.3 能力状态矩阵

| 领域 | 当前实现 | 仍需完成/验收 |
| --- | --- | --- |
| Agent 连接 | Codex 按需独立 app-server；OpenCode 使用打包 bridge + loopback `serve` 并支持 Profile 版本切换；Claude Code 使用打包 bridge + 服务器现有 CLI，支持现有 CLI 直接升级/降级且保留登录配置；三者复用进度、重试和自动连接 | 真实服务器 OpenCode 安装、Claude CLI 版本切换/登录/实际模型回合；各 lane 长时运行、断线和后台回归 |
| 工作目录 | 首次 Agent 成功只提示一次；SFTP 浏览、错误显示、确认/记忆和手动重开；thread/start/turn/start 传递 workspace | 真机大目录、权限拒绝、连续切换与断线回归 |
| 会话 | 搜索/刷新/新建/恢复、turn 历史分页、缓存优先、resume 通知缓冲/快照协调/顺序重放、运行转圈 | thread/list 下一页；真实长时 resume/delta 竞态、缓冲溢出和大历史降级压测 |
| 会话设置 | wire 模型和 effort 可独立选择并按 profile + Agent + thread 持久化；自定义模型新增/编辑/删除、远端隐藏/恢复、API `/models` 筛选回填已接入 | 真实服务器 Provider 差异、权限和模型目录回归 |
| 输入 | 草稿按复合键恢复；多条 FIFO 队列及编辑/删除/引导；本地附件延迟上传及失败复用；Composer 有 IME inset 和 viewport 同步，切后台主动收起键盘；受控 picker/Widget 回归已接入 | 真机同帧验证、厂商相册/相机/文件选择器验收 |
| 对话动作 | 发送/停止、权限、审批、上下文、压缩、回退、归档、重命名、审查、目标 | 真实固定 Codex 版本全场景回归 |
| 历史滚动 | Cupertino sliver 分页、三态提示、正文下移留白、位置补偿和回底部箭头 | 真实超长历史与连续分页回归 |
| Markdown/图片/文件 | Markdown/裸 HTTP 链接确认；图片识别、SFTP 预览/保存；非图片远程文件链接经 SAF 流式保存 | 大文件、断线和厂商文件选择器异常路径回归 |
| 子 Agent | 紧凑图标/名称/逐个状态、同 turn 终态保护、真实 child `thread/resume`、父快照栈、最多 8 层返回、失败重试和迟到回调过滤 | 真机长时导航、真实服务器连续协作事件和大历史回归 |
| 后台 | Flutter bridge + Android foreground Service、partial wake lock；根 Back 移到后台；Activity 销毁/重建复用连接期 FlutterEngine，进程存活时 Dart stream 和 SSH 继续 | 真机权限/厂商后台限制、进程被杀后的恢复不保证 |
| 完成通知 | 后台回合通知、稳定 id、bounded 去重、子 Agent 过滤、点击直达 | 真机通知权限、锁屏/厂商通知策略和完整端到端回归 |
| Debug | 十次点击开启；1 MiB 原文/5 文件、内存缓冲及边界 gzip 保存、旧日志迁移、FATAL/Java/ANR 线索、多选压缩分享、清空临时副本、附件默认最新日志且待发送 | 无回调强杀的内存丢失、真机崩溃复现及分享目标兼容 |
| 应用内更新 | Gitee 稳定 Release 自动/手动检查、两种 APK 资源名兼容、忽略版本、DownloadManager 进度、后台继续、任务持久化/重绑、未知来源授权、取消后重试、包名/版本/证书校验和系统安装 | 真机弱网/断网、权限拒绝、下载失败、覆盖升级、真实安装器行为和进程重建回归 |
| 终端/文件 | 每 profile 独立 SSH PTY；SFTP 浏览/上传/下载/重命名/删除/复制移动；SAF 分块导出 | 真机键盘、超大文件、断线和厂商文件选择器回归 |
| 全局配置 | Codex/OpenCode 远程用户全局 Provider、认证、代理读取/保存和真实 API 测试；Codex 自定义 Provider 的 WebSocket/HTTPS 传输策略；OpenCode 自定义模型同步/tombstone、Provider 前缀和显式协议已接入 | 真实服务器 Provider 差异、权限/登录/协议和模型缓存刷新回归；不得把 API key 放入命令参数或手机持久化 |

## 14. 产品长期约束

以下约束来自持续使用反馈，除非用户明确确认，不得删除或弱化；“目标”表示尚未在 Flutter 完成，
不是允许伪造已实现状态：

1. 首页是服务器列表，设置按需展开；默认 SSH 用户为 root。普通服务器支持长按拖动排序并持久保存，
   不影响当前选中项、SSH/Agent 连接或本机运行时面板。
2. 多台服务器可保存、同时连接和切换，状态、审批、会话和资源不得串台。
3. 工作目录第一次连接 Agent 后选择一次并记住；仅 SSH 登录不弹，之后不重复打扰。
4. 输入草稿、模型、思考强度按服务器 + Agent + 会话独立并持久保存；自定义模型管理和远端模型隐藏也按服务器 + Agent 隔离（当前已接入）。
   持续回合的耗时与 Token 之间保留固定的 ∞，高光沿双环移动，下一回合的选档不改变当前标记。
5. 后台返回不得自动弹键盘；IME 出现时输入区和消息同步移动（已有 inset/viewport 处理，仍需真机验收）。
   有 SSH/Agent 连接或活动回合时，根页面系统返回只能将任务移到后台；Activity 重建不得销毁 FlutterEngine
   或关闭 SSH。用户从最近任务列表明确划掉 APP 视为退出，会清除后台恢复意图、停止前台服务并销毁缓存引擎，
   让 SSH/Agent 通道结束；强制停止或系统杀死整个进程也允许连接结束。
6. 会话重进优先显示缓存，较大历史允许更长的后台恢复，不长期白屏（当前缓存 + 180 秒 thread timeout）。
   Codex 主会话没有可见缓存时先只读获取最近一轮内容，预览额外等待最多 2 秒；读取失败仍走正常恢复。
   预览只更新内容，不获得写入权、不建立复用证明；正式恢复前输入保持锁定，迟到预览不得覆盖新页面或正式结果。
   列表后台刷新不得阻塞打开已有会话、重探测已连接运行时或覆盖对话加载状态；快速点击只接受最新导航。
   已验证的实时订阅可在轻量权限校验后复用内存历史；冷启动使用有界压缩加密预览，服务器确认写入权后才解锁输入。
7. 更早历史通过下拉释放加载，提示随手势出现，内容向下留白（当前已接入）。
8. Composer 有文字或附件时显示发送按钮；运行且空输入时才显示停止，列表运行态仍转圈。上传与发送确认中按钮旋转且不可操作，空闲立即发送不短暂显示队列行；结束/失败恢复按钮及可重试内容。运行中普通发送进入多消息 FIFO 队列，支持删除、三点编辑和显式“引导”，Codex/OpenCode/Claude Code 交互一致。上下文小圆环点击只看占用，不弹压缩确认；历史压缩条目不能借用父回合运行态显示为新压缩。
9. 子 Agent 使用稳定身份色图标与名称，开始、完成、发送消息按原时序逐行显示；子页面只读且仅含自己的内容，标题为子 Agent 名字和图标，底部留空，没有输入、停止、审批或配置操作。父向消息为只读记录；允许浏览更下级和逐级返回。父页面 Composer 上方不再显示后台 Agent 数量面板，保留时间线活动和真实等待状态。
10. 目标和操作菜单使用原生 app-server 能力，不依赖复杂斜杠解析（当前 Codex 已接入）。
11. App 在后台时 turn 完成发通知，点击进入正确服务器和会话（当前已接入；通知权限、厂商策略和进程被杀后的恢复仍需真机验收）。
12. Agent 图标连续点击 10 次开启 Debug；普通事件只写有界内存，后台/退出/异常/日志操作时 gzip 保存；
    只保留最近 5 个压缩文件，单份原文 1 MiB，磁盘最多 5125 KiB（含压缩开销）；
    Flutter/Android 共用上限，Debug 关闭时启动也清理超额旧日志。工作页“添加崩溃 / Debug 日志”默认
    只勾选第一份最新日志，不优先选崩溃日志；仍可手动多选作为输入框压缩文件附件，不自动发送。
    系统分享默认不勾选，保持脱敏；Java/Native/ANR 线索尽量在下次启动恢复。
13. 所有输入页面适配键盘、目标竖屏和大字体，不允许控件重叠；横屏不作为 UI 验收范围。
14. Codex/OpenCode 自动安装有可见总体/下载进度，按服务器保存 HTTP/HTTPS 下载代理；安装中可最小化，失败可重试，卸载不得触碰系统 Codex、VS Code、~/.codex 或工作区（两种 Agent 当前均已接入，仍需真实服务器/真机长时验收）。
15. 视觉接近 VS Code Codex：安静、紧凑、工作导向，不使用营销式大卡片、渐变或装饰背景。服务器列表
    和任务列表以旧 Compose 页面为明确视觉基线，保留其 64 dp 顶栏、品牌/推广块、单个服务器整卡、
    无外框 Debug 行、资源行、Agent 分段控件、无描边搜索框和紧凑任务行；可配置模型等新增内容除外。
16. APK 签名永不变化，每次修改版 APK 的可见语义版本至少递增一个 patch 且 build number 必增，交付同时给内网和外网地址；应用内更新只能安装同包名、
    同稳定证书且版本递增的正式 APK，不能用换签名绕过覆盖升级问题。更新弹窗必须保留“手动下载”入口，
    由系统浏览器打开对应版本 APK，供无法在应用内下载的用户使用。
17. 本机构建下载优先使用 127.0.0.1:7890；已有依赖保持离线增量构建。
18. 每次修改按风险执行最近的定向测试并只选择一个主门禁；不能只以“编译通过”代替模拟器和真实流程
    验证，也不要重复执行已经由同指纹成功 stamp 证明的 analyze、全量测试或 APK 构建。第一次写文件前
    开始计时，收尾必须报告总耗时、各阶段耗时、缓存命中和失败返工。用户明确要求“推送到远端并出包”
    时视为已完成本地验收，跳过上述本地门禁，直接推送并只跟踪云端流水线和 Release。
    编码到交付的人工/流程阶段可用 `scripts/task-timing.sh` 追加到同一任务 ledger；只记录阶段名、状态和
    耗时，不记录命令参数、URL 凭据、密钥或对话正文。自动门禁仍以 `latest-workflow-timing.tsv` 为准，失败
    返工保留为独立阶段，不覆盖原始失败。
19. 代码修改必须创建中文 Git 提交，并在提交成功后立即将当前分支分别推送到 Gitee `origin` 和
    GitHub `github`；两个远端均成功才算完成，不能因为当前 upstream 指向 `origin` 就遗漏 GitHub。
    只有用户明确要求暂缓时才不推送。
20. “低价中转站优选”显示 ai2api.vip，必须由系统浏览器打开 https://ai2api.vip，不可内嵌 WebView；
    按钮位置不能随右侧版本长度、检查更新状态或更新标记变化而左右移动。推广框应紧凑，窄屏或放大
    字体时退为图标入口，优先保证左侧 Agent 标题完整显示。
21. 非致命远端 stderr 去除 ANSI/控制字符后写入有界 Debug 日志，不覆盖会话页状态；真正断线、认证失败和不可恢复错误仍明确显示。
22. Codex 配置修改当前远程 Unix 用户的全局模型 URL、密钥、HTTP/HTTPS 代理和自定义 Provider 的 `supports_websockets`，不改项目工作区（当前 Codex 已接入）。
23. 配置页先读取服务器实际 Provider、默认模型、URL、代理、登录状态和 Key；自定义 Provider 不得误报未配置（当前 Codex 已接入）。
24. HTTP/HTTPS Markdown 链接和裸 URL 必须完整、可点击、可长按复制（当前均已接入并有回归测试）。
25. Agent 接入必须通过 RemoteAgentClient/AgentCapabilities，所有异步结果、缓存和审批队列按 profile + Agent + thread 隔离。
26. SSH 登录是前置条件；无 Agent 时终端/文件仍可用，Agent 设置和工作目录灰显不可操作（终端/文件当前已接入；无 Agent 的真机行为仍需回归）。
27. 图片消息使用“查看了图片”中文状态；点击打开图片预览，长按可调用系统保存到手机（当前已接入）。
    最近 20 张图片在连接存续期间有界缓存，重复打开不重复下载；保留手动刷新，并禁止跨服务器、跨连接代复用。
28. 本地图片/文件附件必须有选择、受限暂存、待发列表、移除和失败恢复；选择或加入队列不得上传，只有空闲点击发送、轮到队列项或明确“引导”时才上传。失败重试复用已成功上传文件。只有图片且正文为空时，本地乐观消息与服务器回显也必须按远端路径合并，
    不能因压缩文件名和 UUID 暂存名不同显示两条；受控 picker/Widget 已覆盖，仍需真机厂商选择器回归。
29. Markdown 远程绝对文件链接只能在当前 SSH profile 内通过 SFTP 下载；必须使用系统保存位置选择器、
    分块写入并清理失败半成品，内部链接不得泄露给外部浏览器（当前已接入，仍需真机回归）。
30. Codex 请求 `model/list` 保留 `includeHidden: true` 和完整分页，展示 CLI 内置模型，包括默认隐藏的内置条目。
    思考档位以 CLI 内置元数据为准。仅合并用户在当前服务器的 Codex 下手动保存的模型，同 ID 复用内置能力。
    保留用户主动隐藏的选择。上游目录、旧会话默认值或名称前缀均不能自动注册自定义模型。
31. 两台手机 App 或手机与 VS Code 打开同一 Codex 对话时，先持有服务端写入权的一端继续工作，后打开
    的一端只读并显示占用提示/重试；默认不得自动抢占、停止另一端回合或关闭服务进程。Codex 主会话的只读
    页面可由用户明确确认“强制接管”，此操作只在当前 SSH 用户范围内匹配并终止 Codex app-server，可能中断
    该用户的其他 Codex 对话；不会终止 OpenCode、SSH 或其他 Unix 用户进程。只读仍允许查看、复制、分页、
    图片/差异及子 Agent 导航。占用解除以服务端恢复成功为准，返回列表不等于服务端立即释放 writer。
32. 非阻塞提问不在对话中展开选项或输入框；显示“回答问题”入口，新实时提问首次可弹出，之后用户点击再打开。
    用户可关闭或跳过，模型继续工作；历史恢复不得反复弹出，同一问题的状态按服务器、Agent、线程和条目隔离。
33. 服务器连接弹窗只显示转动圆环及下方“取消连接”按钮，不增加服务器名、“连接中”或阶段说明文字。
    保留连接超时与取消机制；读屏标签可保留，但不渲染成可见文案。
34. MCP 工具调用默认折叠，用户点击后才显示详情；运行中、完成和失败均使用同一交互，状态更新不能自动展开。
35. Gitee 同一版本只保留一个自动构建入口；清理历史分支的旧流水线 YAML 后再推送标签，不同时手动重跑。
    保留发布总超时、阶段超时和有限重试，不能为让构建变绿而跳过失败测试。
36. 每次应用修改完成后都要本地发布包含本次修改的新 APK，并给出完整内外网下载地址，不能只推送源码。
    默认使用 `publish --reuse`，沿用稳定签名并递增版本，内网回验、外网 FRP 不回验；用户明确暂缓出包时例外。
    代码推送两端 main 不自动触发远端出包；只有用户明确要求云端发布时才创建并推送版本标签。
    两端手动云端发布也必须使用已有的匹配版本标签，不能同时重复本地和云端构建。
37. 新对话首条文字成功发送后，使用所选模型异步摘要会话标题；失败保留原截断名，不阻塞对话、不新增
    聊天回合或读取附件内容，手动重命名始终优先。旧会话不批量补标题，不借此触发压缩或额外工具调用。
38. 处理中尾行右侧只用一行小图标/数字显示最近单次请求的输入、输出、缓存命中和首字；完成后隐藏。
    整块可点击进入请求统计，列表设置也保留离线入口；支持全部日期/今天/昨天/近 7 天/近 30 天、
    模型筛选、筛选范围内的加权缓存命中率和确认清空。处理状态与耗时保持同一行，指标使用剩余空间。
    数值达到千位使用 `k` 等紧凑单位；窄屏/大字体可横向滚动但不拆成两行。首字/请求耗时由服务端计算，
    手机只展示。单次请求指标不得冒充回合累计或账单，未知值显示 `—`；历史恢复不能制造额外消耗记录。

39. 会话列表每页请求 10 条，标题旁显示当前筛选的总数，未知时显示 `—`，不得冒充为已加载数量。
    “最近任务/搜索结果”和数量不随下拉刷新移动；模型目录和总数统计不能阻塞首屏。恢复对话的原有转圈保留。
40. 会话列表按右侧显示的 `updatedAt` 从新到旧排序；服务端分页、刷新合并、旧缓存和搜索使用同一依据。
    秒/毫秒时间戳统一比较，同时间保留既有顺序，未知时间放后；不得为排序改写历史修订时间或自动拉取全量会话。
41. 开发测试按需启动项目模拟器，完成后默认关闭以释放内存，保留 AVD、Quick Boot 和 App 数据。
    不关闭共享 ADB 服务或 10888 APK 下载服务。
42. 历史用户消息仅能修改文字，发送时带上原图并从该回合继续原会话。清除后续对话不还原服务器文件。
    发送前无法确认消息身份或读取原图时保留原历史，不允许静默丢图。
43. 已连接 SSH 服务器的 CLI 版本列表默认经服务器网络查询，可选服务器代理或设备直连。
    临时查询代理不改变安装代理。查询失败时保留原配置，只有用户主动应用版本才切换 CLI。
44. 服务器状态概览在前台进入子页或打开页内弹窗时持续采集。切后台、断连或退出服务器状态时停止，
    回前台或重连后从新读数计算速率，保留实际缺测区间。
45. CPU 核心卡片按六列左对齐。能读取频率时上方显示频率，下方并排显示核心编号和占用率。
    读不到频率时保留编号在上、占用率在下的两行布局。

## 15. 修改影响图和顺序

### 修改 Profile 或持久化

~~~text
models.dart
  -> models.g.dart/freezed.dart（生成）
  -> SecureProfileStore normalize/migration
  -> AppController persistence lock
  -> profile_store_test + app_controller_test
  -> force-stop / upgrade / stable-signature smoke
~~~

新增字段必须给默认值，处理旧 JSON、重复 ID、过长草稿和删除 profile 的前缀清理。凭据不得进入普通
首选项、SavedState、日志、通知或截图。

### 修改 SSH 或连接状态

~~~text
ServerProfile / ServerScreen
  -> ServerConnectionManager lock + generation
  -> DartSshServerClient / dartssh2
  -> fingerprint + multi-profile tests
  -> widget connection overlay + emulator smoke
~~~

不要在 Widget 中直接创建 SSH 客户端；不要把主机连接和 Agent app-server channel 混成一个生命周期。

### 修改 Agent 协议或 Work 行为

~~~text
Codex schema / AgentKind / AgentCapabilities / RemoteAgentClient
  -> AgentConnectionManager(profileId + AgentKind)
  -> adapter parser/reducer/cache
  -> AppController active-key/thread guards
  -> AppUiState + Work/Thread UI + StoredProfiles preferences
  -> protocol, cache, cancellation, multi-server tests
  -> real authorized SSH/app-server integration
~~~

先定义 wire 模型、字段上限和 generation 过滤，再接 reducer/控制器/UI；不能把服务器响应直接塞入
全局字符串。新增审批、附件或子 Agent 行为必须同时验证 thread 隔离、返回栈和 resume/delta 竞态。

### 修改应用内更新

~~~text
app_update_manager.dart（Release 解析和状态机）
  -> server_screen.dart + app_update_dialog.dart
  -> top.asdb.agent/app_update MethodChannel
  -> MainActivity DownloadManager/系统安装器 + AndroidManifest 权限
  -> app_update_manager_test + app_update_dialog_test
  -> analyze/test -> APK 包名/版本/签名校验 -> 模拟器 smoke -> 真机更新安装
~~~

Release 资源命名、仓库地址、版本比较或原生状态字符串变化时必须同时更新 Dart 和 Kotlin 两端；自动测试
不覆盖系统未知来源设置和安装确认，最终仍要用上一稳定版真机执行一次真实覆盖升级。

## 16. 故障定位

### 16.1 Flutter 构建/分析失败

先运行 ./scripts/build-android.sh fast --force 查看完整错误。检查 Flutter 版本、PUB_CACHE、
flutter_app/pubspec.lock 和 7890 代理；不要先 clean。模型改动后确认生成文件是否同步。

### 16.2 Profile 读取或迁移失败

检查 profiles_v2 是否是有效 JSON、Android legacy MethodChannel 是否返回字符串、迁移标记是否在
清理成功后写入。损坏数据应安全降级为空配置并显示简短错误，不能崩溃或覆盖其他 profile。

### 16.3 SSH 指纹/连接失败

确认 host、port、用户名、认证材料和服务器实际 SHA-256；主机/端口变化必须重新探测。已固定的主机
密钥变化时，App 应显示旧/新指纹供用户确认，确认后替换并重连，取消时保留旧指纹；不能静默接受。
检查是否有旧 generation 的连接仍在返回，不要通过自动接受 host key 或无限延长 timeout 掩盖错误。

### 16.4 Agent 连接、恢复或回合失败

排查顺序是“SSH connected -> 当前 Agent lane generation -> runtime/command -> initialize ->
model/list/thread/list -> thread/resume -> turn/start|turn/steer -> notification”。Codex 检查 Profile 的
`remoteCommand`、workspace、`$HOME/.codex/codex-remote.env` 和所选 app-server 版本；OpenCode 检查 Profile
所选版本、bridge hash、`codex-remote-opencode-bridge`、loopback `serve` 日志、全局 Provider/认证和代理。
重进异常先比较 cache、active key、threadId 和 generation，再看是否有 resume 响应覆盖实时 delta；stderr
只进入诊断，不能把辅助错误误报成 SSH 断线。

连接或列表慢时，开启 Debug 后重现并导出对应日志，按 `Performance timing` 和
`AgentTransport ... timing` 的 `stage/operation` 对照开始与结束；先区分运行时探测、专用 SSH、
握手及配置读取，再分别比较会话列表和模型列表。打开长会话时比较磁盘快照、Agent 等待、
元数据校验/完整恢复和本地合并耗时。仅凭低网速占用或内网连接不能排除远端启动、磁盘、CPU
或串行等待；这些日志定位阶段，不直接证明该阶段内部的根因。

### 16.5 模拟器、键盘和闪退

检查 AVD service、adb devices -l、推荐两方向截图、UI XML 和
.workflow-cache/emulator/latest-logcat.txt。表单页面使用 resizeToAvoidBottomInset/滚动布局；Work
页面刻意关闭 Scaffold 自动 resize，改由 Composer viewInsets 和 transcript viewport 联动，两套机制
不要叠加。切后台/回来、键盘开合、流式 delta 和阅读旧消息都要回归；不要吞异常来“修复”闪退。

### 16.6 APK 无法覆盖安装

依次检查 applicationId=top.asdb.agent、build number 是否增加、APK 是否由稳定 keystore
签名、证书 SHA-256 是否一致。旧版 top.asdb.codexremote 与 Agent 独立安装、数据互不共享；绝不能换签名、
卸载用户数据或删除 keystore 解决升级问题。

### 16.7 应用内更新失败

先检查 Gitee API 是否返回非 prerelease Release、tag 是否为合法 SemVer、assets 是否包含精确的
`Agent-<version>.apk` 或 `CodexRemote-<version>.apk`，再看 Debug 日志中的 `Update` 分类。下载失败检查
DownloadManager 错误、网络和存储空间；安装失败检查未知来源授权、`top.asdb.agent` 包名、versionCode 和
稳定签名。不要关闭 `usesCleartextTraffic=false` 来兼容 HTTP 更新源，也不要替换 keystore。

### 16.8 远端 403/503

若 Agent 出现 MCP/上游 HTTP 403，普通页面只应显示简短中文说明，详情写入当前的脱敏 Debug 日志；
主 app-server 仍连接时不要把辅助 worker 错误显示成 SSH 断线。503、resume 超时应使用缓存和可取消
request，不能只把全局 timeout 调到很大而留下 pending 请求。

## 17. 已知限制

- Claude Code 已接入 Linux SSH；版本切换直接作用于服务器现有 CLI，不导入原生 CLI 历史、不提供 Windows
  原生 Host。Opus 5.5 经用户授权的服务器真实网关完成两轮请求和桥接重启续聊；
  这不代表其他模型、ARM64 PRoot、真机长时后台或断线行为已验收。
- OpenCode adapter、bridge、真实会话/回合协议、固定版本安装/卸载、全局配置和模型同步代码均已接入，
  但尚未在授权真实服务器验证固定版本下载、实际 Provider/API、长时 turn/steer/interrupt、断线和后台
  行为；rollback、review、thread goals、subagents、archive 和独立历史 cursor capability 当前关闭。
- Codex/OpenCode runtime 探测、安装/卸载和进度 UI 已实现，但尚未在本轮完成真实远端下载、
  断线中止、重装空间累积和 Android 后台长时安装回归。Codex 卸载当前会删除共享托管 root，因此也会
  移除其中的 OpenCode 和共享 Node；OpenCode 独立卸载没有这个范围问题。
- 终端、SFTP 文件管理、后台前台服务、完成通知和 Debug 日志分享已有实现，但缺少 Android integration
  测试；通知权限、进程被杀、厂商省电、长时 PTY 和大文件行为仍需真机回归。
- Markdown 远程绝对文件链接和独立文件管理都已有受限 SFTP/Android SAF 链路，但尚未完成真机大文件、
  断线和不同厂商文件选择器回归。
- 附件已有本地暂存、延迟上传、队列编辑/删除、部分失败重试和受控 picker/Widget 自动化覆盖；厂商相册、相机及文件选择器仍需真机验收。
  子 Agent 已有真实 child thread 导航和父子返回栈，但尚未完成真实服务器长时间嵌套与大历史回归。
- thread/list 下一页入口已接入 Flutter 列表，按 lane 游标分页并自动去重；resume 已有有界通知缓冲、
  快照协调和顺序重放，OpenCode bridge 也会投影 `initialTurnsPage` 并遵守 `itemsView`，但超大活动
  会话、分页游标失效、缓冲溢出和降级链仍需真实服务器压测。
- 应用内更新已接入 Gitee 检查、DownloadManager 和系统安装器；下载任务以受校验记录跨进程持久化并在
  启动时重绑，返回/取消安装可再次打开。真实网络、未知来源权限拒绝/返回、包签名校验和稳定证书覆盖安装
  仍需真机回归。
- Android integration 已覆盖受控提问、队列编辑、Claude 工作流及部分历史/终端场景；尚无 golden/完整 Work、文件管理或终端 Widget 测试；模拟器 smoke 只验证启动、
  方向、包名和 Crash/ANR，不代表真实 Agent 或应用内更新系统流程。本轮 358 项 Flutter test、release APK
  和 1220x2712/2712x1220 模拟器 smoke 已通过，仍不能替代真实服务器和 Android 真机端到端验收。
- 当前 Flutter OpenCode adapter 和打包 bridge 已接线，Node quick gate 也有通过记录；这些自动 fixture、
  server/ 或旧 app/ smoke test 都不能替代授权真实服务器与 Android 端到端验收。
- Flutter iOS 目录是生成骨架，未作为可发布 iOS 版本验收。
- 远程 app-server、OpenCode bridge 和 Codex CLI 协议仍可能变化，必须固定版本并审核 schema 差异。
- Android 厂商省电、强停、网络切换仍可能中断后台 SSH；不得承诺绝对不掉线。

### 17.1 本轮验收记录（2026-08-09）

- 应用版本：`1.8.13+134`。
- Flutter 测试：358 项通过；`flutter analyze` 无问题；Android Kotlin 编译和 release APK 构建通过。
- 模拟器：Android 14，竖屏 `1220x2712`、横屏 `2712x1220` smoke 通过，未发现 FATAL 或 ANR。
- 后台 SSH 实测：Debug 版 Home 后台 65 秒、正式版根页面系统 Back 后台 35 秒，以及 Android 14
  `removeTask` 销毁任务后，前台 Service、partial wake lock、App 进程和同一组服务端 sshd PID 均保持；
  重新打开后复用连接并显示已连接，未发现 `StreamSink is bound to a stream`、FATAL、ANR 或
  `MissingPluginException`。强制停止或系统杀死整个进程仍会断开，这是 Android 进程边界内的预期行为。
- SSH 意外断线恢复实测：在真实 Codex Work 页面从服务端终止 sshd 子进程，前台约 `1.03` 秒恢复；Home
  后台两轮分别约 `2.06` 秒和 `1.33` 秒恢复，正式包同场景约 `0.44` 秒恢复。最新 Debug 构建恢复后继续
  后台 65 秒，App 进程、前台 Service、partial wake lock 和新 sshd PID 均保持，重新打开仍为原 Work
  会话；诊断日志完整记录
  `reconnect_scheduled -> reconnect_attempt -> SSH/Agent connected -> reconnect_success`，未发现 Zone mismatch、
  `StreamSink is bound to a stream`、FATAL、ANR 或二次断线。
- 本机 `codexemu` 端到端：进入 Work、发送、运行中白色耗时圈、停止、返回列表、重新进入和保留数据的
  冷启动均通过；未发现 `StreamSink` 或 SSH 状态异常。
- 本轮再次连接本机 `codexemu`，进入真实 Codex 历史会话并截图核对顶部菜单和 Composer：顶部菜单宽
  196 dp、行高 48 dp；底部加号/更多为 36 dp，权限高 36 dp，输入区只有一层外框；约
  `873x2048` 的窄屏 Widget 画布也无布局溢出。
- `1.8.13` 再次在真实 `1220x2712` Work 页面核对 Composer：上下文圆环和模型靠右，权限文字完整，
  `5.6-Sol 低` 全量显示；运行态切换停止按钮不改变布局。约 `873x2048` 的 Widget 画布使用更长的
  `5.6-Terra-Preview 极高` 验证圆环不会越过权限、模型不会侵入发送按钮且单行不溢出；圆环中心显示
  服务器返回的真实已用百分比，未知用量显示 `?`。
- APK：本轮发布后以 `dist/Agent-1.8.13.apk` 为准；SHA-256 记录在
  `dist/local-release-metadata.txt`，交付时必须同时核对内网和外网下载结果。

### 17.2 页面对齐验收（2026-08-10）

- 应用版本：`1.8.14+137`。
- 服务器列表和任务列表逐项对照旧 Compose 源码与用户提供的 `1172x2748` 截图；服务器品牌栏、推广块、
  服务器整卡、Debug 行，以及任务页顶栏、资源行、Agent 分段控件、搜索框和任务行均恢复旧版布局。
- Android 14 模拟器使用 `1172x2748`、480 dpi（约 390 dp 宽）连接本机 `codexemu`，逐页截图确认无重叠、
  截断、双层输入框或过亮分隔线；标准竖屏与横屏 smoke 同时通过。
- Flutter 362 项测试通过，`flutter analyze` 无问题；新增“返回服务器后复用 Agent 快照”回归测试，
  Release APK 构建、稳定签名和下载哈希由本机发布流程验证。
- APK 以 `dist/Agent-1.8.14.apk` 为准；SHA-256 记录在 `dist/local-release-metadata.txt`。

### 17.3 后台对话链路验收（2026-08-10）

- 应用版本：`1.8.15+138`。
- Flutter 生产 Agent lane 改为持有独立 SSH transport，与旧版 JSch 的 Host/Agent 双连接边界一致；Host
  指标、SFTP 或终端连接意外断开时不再关闭正在工作的 Agent turn，显式断开仍会同时清理两条连接。
- Android 前台 Service 分别保活 retained Host 与 Agent transport；Agent 心跳与 JSONL 写入串行化，避免
  心跳写入和 app-server 请求竞争同一个 SSH channel。
- Android 14 模拟器连接本机 `codexemu`，真实 Codex turn 运行期间先后置于后台约 4 分钟和 2 分钟；恢复
  前台后 turn 仍保持运行，诊断日志无 Agent/SSH 断开、重连、进程重启、FATAL 或 ANR。
- Flutter 365 项测试、`flutter analyze`、Android Debug APK、竖屏/横屏 smoke 和本地发布门禁均通过；APK
  以 `dist/Agent-1.8.15.apk` 为准，SHA-256 记录在 `dist/local-release-metadata.txt`。

### 17.4 后台心跳背压验收（2026-08-10）

- 应用版本：`1.8.16+139`。
- Android Service 的 MethodChannel 心跳改为单请求在途，Flutter isolate 暂停期间不再积压调用；Agent
  keepalive 也会合并尚未完成的请求，防止 App 回到前台时批量 SSH 心跳导致 Agent transport 断开。
- Codex app-server 的 stderr 会去除 ANSI/控制字符并写入 `AgentStderr` Debug 日志，不再用红色诊断覆盖
  仍可工作的对话页；真正的连接中断仍进入恢复状态机。
- Android 14 模拟器连接本机 `codexemu`，后台约 8 分钟后热恢复；App PID 与前台 Service 未变化，Host
  和 Agent 全程保持连接，日志无断开、重连、心跳失败、FATAL 或 ANR。
- Flutter 368 项测试、`flutter analyze`、Android Debug/Release APK 和竖屏/横屏 smoke 均通过；发布产物
  为 `dist/Agent-1.8.16.apk`，SHA-256 是
  `7262f882ffb0ebb45634787bfe84549e19e9796550232341237c859680336828`，稳定签名及内外网下载回验通过。

### 17.5 后台连接关联诊断（2026-08-10）

- 应用版本：`1.8.17+140`。
- Android Service 为每次心跳分配递增 sequence，记录原生 dispatch、在途跳过次数、MethodChannel 完成结果
  和耗时；Flutter 同一 sequence 记录接收延迟、生命周期以及 retained Host/Agent 每条 lane 的开始、成功、
  失败和耗时，可以区分原生调度暂停、Dart isolate 延迟与具体 SSH transport 失败。
- Host/Agent keepalive 异常不再在 manager 内吞掉，而是向心跳调用者传播并写入诊断日志；既有 transport watcher
  仍负责状态转换和自动恢复，不把心跳异常投影为页面错误。
- Agent 专用 SSH socket 的 `done` 结果单独写入 `AgentTransport transport_closed/transport_error`，保留底层
  关闭原因并与 `Agent connection_lost`、SSH 状态和心跳 sequence 对齐。
- Flutter 371 项测试、`flutter analyze`、Android Debug/Release 构建、Android 14 模拟器竖屏/横屏 smoke 和
  内外网 HTTP 200 回验均通过。APK 为 `dist/Agent-1.8.17.apk`，SHA-256 为
  `d2e423401fce929faa353d4c49511739e6ecb03c8723f6d39831a2c59e15e8f1`；稳定证书 SHA-256 为
  `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`。

### 17.6 Android TCP 内核保活（2026-08-10）

- 应用版本：`1.8.18+141`。
- `DartSshServerClient` 不再直接使用 dartssh2 的裸 `Socket.connect`，而是在 SSH 握手前为底层
  Linux/Android socket 设置 `SO_KEEPALIVE`、`TCP_KEEPIDLE=30s`、`TCP_KEEPINTVL=10s`、
  `TCP_KEEPCNT=3` 和 `TCP_NODELAY`。这条保活链路不依赖 Dart Timer 或 Flutter Activity 是否处于 paused。
- 若厂商内核拒绝某个 TCP 调优选项，会保留 SSH 连接并回退到 SSH global-request 心跳，不影响前台连接。
- 本轮 UI 不变；定向 SSH/Agent/Controller 测试 106 项以及 Flutter 全量 371 项测试均通过，
  `flutter analyze`、Android Debug/Release 构建、Android 14 模拟器竖屏/横屏 smoke 和内外网 HTTP 200
  回验均通过。APK 为 `dist/Agent-1.8.18.apk`，SHA-256 为
  `5b8b1700d8f1ff1a12f9ebb03bcc0a0cb253186d632a8e2e4b97376ca9f9f4d4`；稳定证书 SHA-256 为
  `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`。

### 17.7 Codex turn 持久化与列表恢复（2026-08-10）

- 应用版本：`1.8.19+142`。
- 真机日志确认厂商锁屏会同时中止 Host/Agent 两条 SSH socket（`errno=103`），Android 心跳正常送达也无法
  阻止；因此 Codex app-server 改为远端私有 Unix listener，SSH 仅承载可重建的 WebSocket forward。
- 意外断线保留远端 app-server/turn，重连后复用 socket 并 resume；显式断开清理远端进程，不支持 Unix
  forwarding 时有界回退 stdio。
- 会话列表恢复不再清空或自动刷新已有 lane 缓存；截图所示断线状态下保留最近任务，连接操作仍禁用。
- WebSocket 握手/掩码/JSONL 桥接、durable 命令与清理、自动恢复缓存策略已有定向测试；Flutter 全量
  374 项测试、`flutter analyze`、Debug/Release 构建、Android 14 模拟器竖横屏 smoke 和内外网发布回验
  通过。APK 为 `dist/Agent-1.8.19.apk`，SHA-256 为
  `e362d416cd0f36946cee5d844b189850407eb2df1def4628d663f1755fc7cc56`，证书 SHA-256 为
  `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`。目标服务器上的真实 Unix listener、
  60 秒 turn 锁屏与断线重连仍须通过 `durable_transport=unix_socket` 日志真机验收。

### 17.8 服务器资源行紧凑布局（2026-08-10）

- 应用版本：`1.8.20+143`。
- 服务器卡片的 CPU、内存、磁盘和网络指标改为按内容宽度紧凑排列并整体左对齐，不再由四个等宽区域
  拉伸到整行；新增竖屏 Widget 回归，约束相邻指标间距和网络指标的左侧位置。
- 后续模拟器 UI 验收只覆盖目标竖屏，脚本、Widget 测试和工作流文档均移除横屏门禁；历史版本中已完成的
  横屏记录保留为当时事实。
- 定向 8 项测试和 Flutter 全量 375 项测试通过，`flutter analyze`、Android Debug/Release 构建及 Release
  竖屏模拟器 smoke 通过。APK 为 `dist/Agent-1.8.20.apk`，SHA-256 为
  `d6c620d74dae601a4f9b63a65d68c5284d64d8f089358db010cc7fd3663c2b74`；稳定签名及内外网下载回验通过。

### 17.9 对话链接与远程图片预览（2026-08-10）

- 应用版本：`1.8.21+144`。
- GFM 裸链接扩展允许 HTTP/HTTPS URL 紧邻中文标点，`内网：http://...` 等文本可点击并继续使用既有外部
  浏览器确认框；显式 Markdown 链接行为不变。
- 远程绝对路径链接按保守图片扩展名分流：PNG/JPG/WebP/GIF/BMP 直接加载到 Work 页缩放预览，其他文件
  继续使用系统文件导出。交互测试确认图片链接不会启动文件保存器。
- 定向 15 项测试和 Flutter 全量 377 项测试通过，`flutter analyze`、Android Debug/Release 构建及 Debug/
  Release 竖屏模拟器 smoke 通过。APK 为 `dist/Agent-1.8.21.apk`，SHA-256 为
  `1da16324fb4950dd770ce2dc2b8b06044e7b9d04e05f5c12db56013e4a7eda0f`；稳定签名及内外网下载回验通过。
- 本轮修改后计时：格式化与依赖解析 `15.328s`，定向测试 `19.751s`，Debug 全门禁成功轮 `112.004s`，
  Release 发布 `292.379s`。返工包括错误工具路径 `0.003s`、首轮 lint 失败 `26.656s` 和 lint 复核
  `4.068s`；`check` 与 `publish` 仍重复运行 analyze、全量测试和 Debug 构建，是后续主要优化点。

### 17.10 本地修改流程优化验收（2026-08-10）

- 应用版本保持 `1.8.21+144`；本轮只修改工作流脚本和文档，没有发布 APK，也没有更新本机 HTTP 下载包。
- `check` 首次完整验证耗时 `107.346s`：OpenCode full `14.418s`、Android Debug 门禁 `65.021s`
  （依赖 `1.267s`、analyze `3.844s`、377 项测试 `32.052s`、Debug 构建 `26.855s`）、Debug 竖屏
  smoke `22.110s`，其余暂停模拟器、释放 Gradle、CodeGraph 和调度合计 `5.797s`。
- `check` 后的只读计划为 `validation=reuse:debug debug=skip release=build`。随后 `full` 只解析依赖
  `1.274s` 并构建 Release `26.737s`，没有重复 analyze、377 项测试或 Debug 构建；含 Release 竖屏
  smoke 的总耗时为 `52.220s`。
- `full` 后计划为 `validation=cached debug=skip release=skip cacheHit=1`。工作流语法和自测通过，阶段记录
  写入 `.workflow-cache/latest-workflow-timing.tsv` 与 `.workflow-cache/workflow-timings/`。

### 17.11 Work 对话首屏与历史分页定位（2026-08-11）

- 应用版本保持 `1.8.21+144`，本轮不发布 APK、不修改连接恢复逻辑。
- 会话切换或恢复时，时间线先保持不可见并等待内容尺寸建立，再直接跳到 `maxScrollExtent`；首屏锚定完成后才显示列表，
  不再出现先停在顶部、随后内容整体向下掉落的首帧闪动。用户滚动状态由 `UserScrollNotification` 单独记录，布局变化和
  程序化补偿不会误判为用户离开底部。
- 顶部历史分页记录请求前的 `pixels` 与 `maxScrollExtent`，加载后只按新增 extent 补偿原位置；Sliver 子项和尾部 spacer
  提供稳定 key/index 映射，分页后原可见消息保持原屏幕位置，不会自动回到底部。刷新控件在收起动画完成前保持挂载，避免
  cursor 用尽时重建 sliver 造成几何跳变。
- 新增 loading -> 已加载首屏回归和受控竖屏下拉分页回归；WorkScreen 定向 7 项、Flutter 全量 379 项测试、`flutter analyze`、
  Android Debug 构建及 Android 14 模拟器竖屏 smoke 全部通过。横屏本轮按产品约束不验收。
- 本轮从 `2026-08-11T01:00:27.847Z` 首次修改计时至 `2026-08-11T01:18:xxZ` 完成，约 `18m`：问题定位与方案约 `4m`，首轮实现
  与测试约 `8m`，分页测试手势返工约 `2m`，定向验证约 `1m`，`check`（含全量测试、Debug 构建、竖屏 smoke、CodeGraph）约 `1m43s`。
  后续同类 UI 修改应先跑相邻 Widget 测试，再按 `docs/LOCAL_WORKFLOW.md` 只执行一个主门禁。

### 17.12 Work 历史下拉状态机对齐（2026-08-11）

- 应用版本：`1.8.21+148`。Flutter 历史下拉不再依赖越过阈值便立即回调的
  `CupertinoSliverRefreshControl`，改为复用旧 Compose 的释放触发语义：真实顶部 overscroll 达到阈值后
  显示“松开加载更多”，抬手前不请求；回拉到阈值以内会取消；手势从列表中间开始也能在到达顶部后继续下拉。
- 会话首屏恢复不可见锚定后一次性跳到最新消息，移除布局尺寸每次变化都强制纠正到底部的自定义
  `ScrollPosition`。分页加载期间首部 sliver 保留指示区，完成后按新增 extent 补偿，原可见消息保持位置。
- WorkScreen 定向 12 项和 Flutter 全量 384 项测试通过，`flutter analyze` 无问题；Debug/Release APK、
  Android 14 Release 竖屏 smoke、稳定发布与 `agent.apk` 内外网 HTTP 200 回验通过。横屏按产品约束未测试。
  APK SHA-256 为 `175eb13a07207b0aca0ade6e0e2366e03837c13c6f6023fef0bc80f92e6a4821`。
- 从第一次写文件到下载回验约 `39m34s`：实现、返工与定向验证约 `31m19s`，唯一一次 publish 主门禁
  `6m26.013s`，最终 `agent.apk` HTTP/哈希回验约 `1m49s`。publish 内部阶段为 OpenCode `14.758s`、
  暂停模拟器 `21.284s`、Android 全门禁 `147.316s`、Release 竖屏 smoke `43.366s`、本地发布及下载回验
  `158.221s`；本轮主要返工是先采用内置刷新控件，随后从 Flutter 源码确认其越阈值立即触发而改写状态机。

### 17.13 Markdown URL 边界修复（2026-08-11）

- 应用版本：`1.8.23+150`。修复自定义中文标点自动链接语法取消上游前置字符边界的问题；此前
  `[URL](URL)` 会被拆成普通文本和链接节点，导致对话里显示方括号、括号和重复 URL。
- 自动链接现在恢复 GFM 的空白/分隔符边界，仅额外允许常用中文标点；标准 Markdown 链接和
  `内网：http://...` 裸链接均保持单一可点击节点。
- 新增 URL 标签回归测试；Flutter 全量 `385` 项、`flutter analyze`、Release 构建、竖屏模拟器安装验收及
  Agent 内外网 HTTP `200` 回验通过。APK SHA-256 为
  `e821e678ba40a5122892fc183f72f1e5cf121b3f2d7cb9184c07d47baefd71d1`。
- 从 `2026-08-11T08:58:02.113Z` 开始计时至 `2026-08-11T09:07:09.059Z` 完成，共 `9m06.946s`；
  定向复现与修复约 `1m`，主门禁 `302.10s`，安装、元数据和地址回验约 `7s`。

### 17.14 Work 连续历史分页锚点（2026-08-11）

- 应用版本：`1.8.24+151`。历史分页在手势抬起、加载 sliver 出现前记录当前第一页的稳定 row key；
  锚点基准取滚动视口顶部和固定内容边距，不再读取正处于 overscroll 拉伸中的消息坐标。触发分页时先
  结束顶部回弹，分页插入和加载指示区移除后各校正一次锚点，避免快速返回的第二页把回弹位移误算成
  新增历史高度并把列表夹到最底部。
- 滚动范围因变高历史项而在布局阶段重算时，滚动状态延后到当前 frame 结束后提交，避免布局期间
  `setState` 打断锚点校正。连续分页回归使用两页不同高度消息和真实下拉手势，并同时覆盖加载中重复
  下拉不并发、第二页游标耗尽后不发第三次请求、原可见首行坐标保持以及最新消息不进入视口。
- WorkScreen 定向 `13` 项、Flutter 全量 `386` 项测试和 `flutter analyze` 通过；Android 14 竖屏模拟器
  完成 Debug 安装、启动、连接本地 Codex、进入会话和最新消息落点检查，按产品约束未测试横屏。模拟器
  测试会话只有 4 条消息且没有历史游标，因此真实两页数据由受控 Widget 测试覆盖，不把启动 smoke
  记作分页实机验证。
- Debug `check` 用时 `1m30.698s`；强制 Release 门禁用时 `3m23.446s`，其中依赖解析 `1.397s`、
  analyze `4.067s`、全量测试 `34.330s`、Release 构建 `2m43.637s`。内网完整下载一次通过；外网 FRP
  约 `240KB/s`，两次受脚本 `180s` 超时/连接中断后以 `900s` 可续传校验完成，最终完整下载约
  `4m30s`。APK 为 `dist/Agent-1.8.24.apk`，内网、外网和构建产物 SHA-256 均为
  `5e3470a07ee05bc5c6655bb18a847d0d0cb4951b198ba6b7b0ccce5dc85196d0`。
- 本轮从 `2026-08-11T09:21:24.046Z` 第一次写文件开始计时，到
  `2026-08-11T10:42:10.924Z` 最终地址与差异检查完成，共 `1h20m46.878s`。实现、变高分页压力测试
  与定向返工到主门禁开始约 `52m50s`；其余时间用于 Debug/Release 门禁、竖屏模拟器真实连接与进入会话、
  两次外网超时诊断、最终完整下载哈希回验和文档收尾。

### 17.15 Work 对话滚动位置指示（2026-08-11）

- 应用版本：`1.8.25+152`。Work 对话时间线使用 Flutter `Scrollbar`，与消息列表共用同一个
  `ScrollController`；滑动时在右侧显示 4px 滑块，停止后淡出，不常驻显示轨道，并支持直接拖动滑块定位。
  本轮不修改历史分页锚点或连接恢复逻辑。
- Widget 回归验证滚动条和列表共用控制器、参数配置和真实滑动后的可见性。WorkScreen 定向 `13`
  项、Flutter 全量 `386` 项测试和 `flutter analyze` 通过；Android 14 竖屏模拟器完成 Debug 安装、启动和
  `v1.8.25` 版本显示验收，按产品约束未测试横屏。
- 从 `2026-08-11T10:59:57.312Z` 开始修改到 `2026-08-11T11:16:52.864Z` 发布与完整下载回验完成，
  共 `16m55.552s`：实现、定向验证、竖屏验收与收尾约 `8m02s`，Debug 主门禁 `1m42.356s`，
  Release 依赖解析与构建 `2m43.358s`，外网完整回下载 `4m28s`。
- APK 为 `dist/Agent-1.8.25.apk`，包内应用名为 `Agent`，`versionName=1.8.25`、`versionCode=152`；
  构建产物、内网发布文件和外网完整下载的 SHA-256 均为
  `cf91751b5678cf4740d942283e2965b84cae8babc31db6bad10a584cefb283f7`。

### 17.16 Work 历史加载区无跳帧收起（2026-08-11）

- 应用版本：`1.8.26+153`。历史页插入后的最终锚点坐标虽然正确，但旧 Flutter 实现会在加载完成时
  用一帧移除 108px 顶部加载区，肉眼会看到整段内容突然上跳。现在保持现有稳定 key 和分页锚点补偿，
  仅将加载区改为 `220ms` `easeOutCubic` 连续收起，并在这个收尾窗口内禁止第二个分页手势。
- 新增逐帧回归：数据返回的首帧仍保留加载区，接下来 16ms 帧的位移不得等于整段高度，动画结束后
  原消息回到原锚点。同时保留两页连续下拉、不同高度消息、加载中不重复请求和游标耗尽回归。
- WorkScreen 定向 `14` 项、Flutter 全量 `387` 项测试、`flutter analyze`、Debug/Release 构建和
  Android 14 竖屏模拟器安装启动通过；按产品约束未测试横屏。
- 从 `2026-08-11T11:29:40.531Z` 开始修改到 `2026-08-11T11:41:14.076Z` 发布与完整下载回验完成，
  共 `11m33.545s`：实现、定向测试、竖屏截图和元数据收尾约 `4m49s`，Debug 主门禁 `1m48.461s`，
  Release 依赖解析与构建 `2m48.711s`，外网完整回下载 `2m07s`。
- APK 为 `dist/Agent-1.8.26.apk`，包内应用名为 `Agent`，`versionName=1.8.26`、`versionCode=153`；
  构建产物、内网发布文件和外网完整下载的 SHA-256 均为
  `8634a0b16ae9e32cecdcb8d4362e79a061922c733979c92358010e6be9188bbc`。

### 17.17 Work 滚动诊断日志（2026-08-11）

- 应用版本：`1.8.27+154`。此前导出的诊断日志只包含生命周期、连接、心跳和页面导航，无法判断历史
  分页后的跳动发生在请求、布局、锚点选择还是位置补偿阶段。Debug 模式现在增加 `TranscriptScroll`
  日志；日志只记录状态和数字，不记录任何对话正文，关闭 Debug 后不写入。
- 诊断事件覆盖会话视口重置、首次定位到底部、用户/程序滚动起止、跟随输出状态变化、下拉阈值达到、
  释放、取消、分页锚点准备、顶部回弹归零、分页请求开始/结束/失败、分页前后布局、加载区收起和手动
  回到底部。关键事件同时记录 thread、`pixels/min/max`、`extentBefore/extentAfter`、viewport、分页前后
  条数和 cursor、锚点屏幕坐标、补偿策略与补偿量；不逐像素写日志，避免日志本身影响滚动性能。
- WorkScreen 定向 `16` 项、Flutter 全量 `389` 项测试和 `flutter analyze` 通过；Debug 构建及 Android 14
  竖屏模拟器安装、启动和 `v1.8.27` 版本显示通过，按产品约束未测试横屏。Release APK 通过内外网完整
  回下载和元数据核验，应用名为 `Agent`，`versionName=1.8.27`、`versionCode=154`。
- 本轮从 `2026-08-11T11:53:21.530Z` 第一次修改开始，到
  `2026-08-11T12:24:50.740Z` 最终回验和文档收尾完成，共 `31m29.210s`。实现、定向测试和首次门禁
  返工 `18m17.470s`；成功的 Debug 主门禁 `1m33.145s`，其中 Android Debug 门禁 `62.284s`、竖屏
  模拟器 smoke `28.271s`、CodeGraph 同步 `0.961s`；Release 构建 `2m43.371s`；外网完整回下载
  `2m15s`；本地发布、元数据核验、文档和最终差异检查约 `6m40s`。
- APK 为 `dist/Agent-1.8.27.apk`；构建产物、内网发布文件和外网完整下载的 SHA-256 均为
  `c7e36ccf8acc4bcb03fa9e5ddf7543cc00e2225364c60d681cb2bc3596251818`。

### 17.18 Work 滚动范围异常追踪（2026-08-11）

- 应用版本：`1.8.28+155`。`1.8.27` 实机日志已经确认历史分页时稳定锚点经常未挂载，代码退回
  extent 补偿；其中一次 `maxScrollExtent` 从约 `51,903` 瞬时变为约 `19,317,910`，补偿量也被算成
  `19,266,007`，布局恢复后当前位置被夹到底部并重新启用 follow。本轮只增强证据采集，不修改现有
  滚动或分页行为。
- `TranscriptScroll` 新增 `extent_sample` 和 `extent_anomaly`：记录每次 `ScrollMetricsNotification` 以及
  max extent 变化至少 `256px`、达到 `1,000,000px` 或 pixels 越界的滚动通知；字段包括前后 pixels、
  max、viewport 及其 delta、通知类型、outOfRange、分页/加载/首屏/follow 状态。刷新控件同时记录
  idle、refreshing、retracting、pointer、pulled 和 armed，区分异常发生在列表层还是加载控件层。
- 分页事件补充补偿前后 pixels、分页前后 max、deltaMax、越界状态以及锚点和 viewport RenderBox 的
  mounted、attached、hasSize、宽高和屏幕 dy；RenderBox 在布局阶段不可安全读取时只记录
  `unavailable`，诊断代码不会抛错或干扰布局。顶部加载区另外记录 visibility 切换和收起动画的
  controller、factor、高度及状态。日志仍不记录对话正文。
- WorkScreen 定向 `16` 项、Flutter 全量 `389` 项和 `flutter analyze` 通过；发布门禁完成 Debug/Release
  构建、稳定签名、Android 14 Release 竖屏安装启动和 `v1.8.28` 显示验收，按产品约束未测试横屏。
  内外网 `agent.apk`、构建产物、发布文件和 `dist/Agent-1.8.28.apk` 完整 SHA-256 一致，均为
  `c01df2781723a95bdb85318bbf7ee0bec46e1ababdca139d025d6cc671a56f1a`。
- 本轮从 `2026-08-11T12:36:21.843Z` 第一次修改开始，到
  `2026-08-11T13:09:54.647Z` 完成完整回验和文档收尾，共 `33m32.804s`。实现、诊断安全性返工、
  定向测试、analyze 和首次全量测试到发布门禁开始约 `19m04s`；唯一一次 publish 主门禁
  `6m17.232s`，其中暂停模拟器
  `16.221s`、Android full `3m00.258s`、Release 竖屏 smoke `22.040s`、CodeGraph `1.164s`、本地发布
  及其下载回验 `2m35.621s`；其余 `8m11s` 用于内外网 `agent.apk` 额外完整回下载、哈希和元数据
  复核、新事件定向断言、文档及最终差异检查，其中外网完整回下载约 `2m05s`。

### 17.19 Work 滚动日志降噪与位置标记（2026-08-11）

- 应用版本：`1.8.29+156`。`1.8.28` 实机日志确认 `pixels=82201.4`、`max=82197.7` 的约 `3.7px`
  底部回弹属于正常边界收敛，但父列表、刷新控件和 metrics 通知会在同一帧重复记录，使诊断日志快速
  轮转并挤掉分页事件。
- 刷新控件不再重复采样父列表已经接收的滚动 metrics。父列表只记录首个样本、显著的相对 extent 变化、
  `1,000,000px` 大范围状态切换和至少 `24px` 的越界状态切换；连续异常样本至少间隔 `500ms`，普通
  底部弹性回弹不再逐帧写日志。分页、锚点、加载区和 follow 状态事件保持完整。
- 每条 `TranscriptScroll` 关键事件新增 `location=top|middle|bottom`、归一化 `progress` 和 `overscroll`，
  可以直接判断当前滚动到列表顶部、中部还是底部；仍只记录状态与几何数字，不记录会话正文。
- WorkScreen 定向 `17` 项、Flutter 全量 `390` 项和 `flutter analyze` 通过；Debug/Release APK 构建、
  Android 14 Release 竖屏安装启动和 `v1.8.29` 显示验收通过，按产品约束未测试横屏。唯一一次
  `publish` 主门禁用时 `6m40.963s`：服务器/OpenCode 门禁均命中缓存，Android full `3m37.452s`、
  Release 竖屏 smoke `18.426s`、CodeGraph `0.889s`、本地发布和内外网回验 `2m39.437s`。
- APK 为 `dist/Agent-1.8.29.apk`，应用名 `Agent`，`versionName=1.8.29`、`versionCode=156`；构建产物、
  本地发布文件及内外网 `agent.apk` 完整回下载 SHA-256 均为
  `98397ec1a401c2533a22e6ce83e6d65e0a35e6ff41003ac375a1c2a1443a560b`。从第一次写文件到发布、
  别名完整回下载和最终检查约 `17m`，没有失败返工。

### 17.20 Work 历史分页固定中心（2026-08-11）

- 应用版本：`1.8.30+157`。`1.8.29` 实机日志确认分页跳底不是普通回弹：分页时旧锚点已经离开
  lazy sliver 的挂载范围，代码退回 `maxScrollExtent` 差值补偿；最后一页插入 36 条记录时估算范围从
  `13,451.1px` 瞬时增至 `36,770.8px`，错误补偿 `23,319.7px`，加载区收起后范围又降至
  `22,142.7px`，当前位置越界并把 follow 重新切到底部。
- 时间线改为两个 sliver，并以首批数据的第一条稳定 row 作为 `CustomScrollView.center`：现有消息从
  center 向下布局，后续加载的更早消息按反序增长在 center 上方。Flutter 直接保持中心坐标，不再读取
  lazy `SliverList` 的估算 extent，也不要求分页前的 GlobalKey 锚点仍挂载；诊断明确记录
  `strategy=center appliedDelta=0.0`。
- 顶部加载提示改为不参与滚动范围的覆盖层，避免提示收起改变 center 周围的内容间距；加载期间只拦截
  正文滚动，提示收起阶段即可继续下一次分页。回归覆盖连续两页、五页不同批量和不同高度消息、加载中
  重复手势、游标耗尽、加载提示收起及完整诊断链，并断言旧可见行保持坐标且列表不会落到底部。
- WorkScreen 定向 `18` 项、Flutter 全量 `391` 项和 `flutter analyze` 通过；Debug/Release APK 构建、
  Android 14 Release 竖屏安装启动和 `v1.8.30` 显示验收通过，按产品约束未测试横屏。唯一一次
  `publish` 主门禁用时 `6m47.768s`，其中 Android full `3m38.861s`、Release 竖屏 smoke
  `20.173s`、CodeGraph `0.880s`、本地发布和默认下载回验 `2m41.057s`。内外网 `agent.apk` 又分别
  完整回下载并核对哈希；应用名 `Agent`、包名 `top.asdb.agent`、`versionName=1.8.30`、
  `versionCode=157`，稳定签名证书未变化。
- APK 为 `dist/Agent-1.8.30.apk`；构建产物、本地发布文件及内外网 `agent.apk` 完整回下载 SHA-256
  均为 `e3203d611e19932ed260440eafb02454d3421504c828ef6788fbf27dd1c0e948`。

### 17.21 Work 首屏底部原点（2026-08-11）

- 应用版本：`1.8.31+158`。`1.8.30` 修复分页跳底后，实机日志又发现从会话列表打开拥有大量缓存消息的
  会话时，首帧先按懒列表估算的 `maxScrollExtent` 跳到底部；`max` 随后从 `27,570.1px` 膨胀到
  `3,114,064.0px`，再回落到 `113,845.5px`，同时视口因输入框 inset 缩小，造成内容从上方连续冒出。
- 时间线改为尾部空 center sliver，设置 `anchor=1.0`，所有消息反向布局在 center 上方。进入会话时
  `pixels=0/max=0` 已经是底部，首屏不再依赖 `jumpTo(maxScrollExtent)`；跟随输出和回到底部按钮统一
  使用固定的 `0.0` 原点，只有用户确实离开底部时才发生滚动。
- 新增 253 条异高缓存消息的逐帧回归，覆盖缓存加载、数据完成和 `300px` 输入框 inset 动画；每一帧
  均保持 `pixels=0/max=0`，同时保留连续历史分页、异高分页锚点和滚动条测试。
- WorkScreen 定向 `19` 项、Flutter 全量 `392` 项和 `flutter analyze` 通过；Debug/Release APK 构建、
  Android 14 Release 竖屏安装启动和 `v1.8.31` 显示验收通过，按产品约束未测试横屏。唯一一次
  `publish` 主门禁用时 `6m48.154s`，其中 Android full `3m41.211s`、Release 竖屏 smoke
  `20.273s`、CodeGraph `0.911s`、本地发布和默认下载回验 `2m39.005s`。
- 内外网 `agent.apk` 均完成整包回下载，且与 `dist/Agent-1.8.31.apk` 一致：文件大小
  `67,190,311` 字节，SHA-256 为 `c78b676e149d871bf552467019dfbd57de69df58caca729e39f5d7c2fb42f84d`。
  应用名为 `Agent`、包名 `top.asdb.agent`、`versionName=1.8.31`、`versionCode=158`；稳定签名证书
  SHA-256 为 `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`，未发生变化。
- 本轮从第一次写文件到发布、双地址整包下载和最终检查约 `44m27s`；没有失败门禁或重复发布。

### 17.22 Work 链接、短会话与发送回显（2026-08-11）

- 应用版本：`1.8.32+159`。普通 HTTP/HTTPS Markdown link 不再把目标 URL 复制到下一行；label 后面的
  中文说明保持普通文本和标准链接边界，远程绝对文件路径的 App 内安全链接转换不变。
- 固定尾部 center sliver 继续为长会话提供 `pixels=0/max=0` 的稳定底部原点；普通短会话在隐藏首帧读取消息
  sliver 的真实高度，用精确尾部 gap 补满剩余视口，因此首条消息从顶部开始。只有后台子 Agent 活动记录的
  短会话不补 gap，让活动行靠近输入区；gap 会随消息和键盘 inset 增减，超过一屏后归零并显示最新消息。
- Codex 用户消息的 `item/started` 允许空 content。Reducer 现在把这个带服务器 item id 的 started 事件
  合并进最近的 `local-user-*` 乐观行，随后同 id 的 completed 补全正文，避免发送后临时出现两条相同输入；
  重新进入会话时的服务器快照行为不变。
- Markdown、Reducer 和 WorkScreen 定向 `38` 项、Flutter 全量 `395` 项、`flutter analyze`、Debug/Release
  构建和 Android 14 Release 竖屏 smoke 全部通过。唯一一次 `publish` 主门禁用时 `6m45.368s`，其中
  Android full `3m43.983s`、Release smoke `20.164s`、CodeGraph `0.994s`、本地发布和默认下载回验
  `2m34.500s`。
- `dist/Agent-1.8.32.apk`、内网和公网 `agent.apk` 整包回下载一致，大小 `67,190,307` 字节，SHA-256
  为 `2d93965316ff872b485a2670f84ebfb8430f5ee9187c52f830b68ef90d4a5816`。应用名 `Agent`、包名
  `top.asdb.agent`、`versionName=1.8.32`、`versionCode=159`，稳定签名证书未变化。
- 本轮从第一次写文件到发布、双地址整包回下载、元数据和最终差异检查约 `29m34s`；主门禁一次通过。

### 17.23 诊断日志分享选择器（2026-08-12）

- 应用版本：`1.8.33+160`。Flutter 诊断日志分享选择器对齐原生参考布局：宽版圆角弹窗、时间与人类可读大小两行展示、活动日志显示“当前记录中”，不再展示内部 `session-...` 文件名。
- 分享入口默认不预选日志，底部仅提供“取消 / 分享”，未选择时分享按钮禁用；工作页附件入口继续预选最近崩溃日志并保留附件数量上限。
- 列表使用固定行高和受限可滚动区域，覆盖窄屏与长列表；Widget 回归验证 B/KB 大小、当前记录颜色、选择状态、附件限制和无溢出滚动。
- 定向 `4` 项、Flutter 全量 `397` 项、`flutter analyze`、Debug/Release 构建和 Android 14 Release 竖屏 smoke 全部通过。唯一一次 `publish` 主门禁用时 `6m46.205s`，其中 Android full `3m41.154s`、Release smoke `22.447s`、CodeGraph `0.265s`、本地发布和默认下载回验 `2m33.558s`。
- `dist/Agent-1.8.33.apk`、内网和公网 `agent.apk` 整包回下载一致，大小 `67,223,079` 字节，SHA-256 为 `440ce2ee7f273641ddd8169a54f9596a2b732df34ae35f9b6876cd918f001df8`。应用名 `Agent`、包名 `top.asdb.agent`、`versionName=1.8.33`、`versionCode=160`，稳定签名证书未变化。

### 17.24 Work 弹窗锚定对齐（2026-08-12）

- 应用版本：`1.8.34+161`。Work 页右上角会话菜单改为明确锚定在按钮下方，保留 `8dp`
  间距并关闭弹出动画，点击后在同一帧直接显示；菜单宽度、图标和行高保持旧 Compose 页面的
  视觉层级。
- 输入区会话操作菜单固定为 `144dp` 窄菜单并在三点按钮上方展开；恢复与旧版一致的目标、
  压缩会话、选择模型和权限项及图标，并按当前 capability/目标状态动态计算向上偏移。上下文
  用量弹窗恢复约 `232dp` 宽度、相对圆环向左 `200dp` 且向上展开的旧版位置。
- 新增 `420x840` Widget 几何回归，精确断言三个弹窗相对触发按钮的上下方向、左右对齐、
  宽度和间距，并验证右上角菜单无动画。WorkScreen 定向 `21` 项、Flutter 全量 `398` 项、
  `flutter analyze`、Debug/Release 构建和 Android 14 Release 竖屏 smoke 全部通过。唯一一次
  `publish` 主门禁用时 `7m03.643s`，其中 Android full `3m38.995s`、Release smoke `26.096s`、
  CodeGraph `1.216s`、本地发布和默认下载回验 `2m39.334s`。
- `dist/Agent-1.8.34.apk`、构建产物、本地发布文件及内外网 `agent.apk` 独立整包回下载一致，
  大小 `67,305,083` 字节，SHA-256 为
  `5182daff845802d95a7be79116b92cd7fde268d4ce873a436cfa5a0db9581773`。应用名 `Agent`、包名
  `top.asdb.agent`、`versionName=1.8.34`、`versionCode=161`，稳定签名证书未变化。

### 17.25 Work 用量弹窗与链接展示修正（2026-08-12）

- 应用版本：`1.8.35+162`。上下文用量弹窗固定为 `196dp` 宽，在圆环正上方展开；弹窗与圆环的
  水平中心误差不超过 `1dp`，不再偏向圆环左侧。输入区“权限”左侧的三点菜单关闭弹出动画，
  点击后同一帧直接显示。
- 普通 HTTP/HTTPS Markdown 命名链接同时展示链接名称和完整目标地址，名称与地址都可点击，且地址
  链接边界不会吞入后续中文标点；名称本身已经是目标 URL 时不重复显示，App 内远程文件链接仍保持
  原有隐藏目标地址的安全行为。
- Markdown 与 WorkScreen 定向 `28` 项、Flutter 全量 `398` 项、`flutter analyze`、Debug/Release
  构建和 Android 14 Release 竖屏 smoke 全部通过。唯一一次 `publish` 主门禁用时 `6m54.704s`，
  其中 Android full `3m36.040s`、Release smoke `22.391s`、CodeGraph `0.913s`、本地发布和默认
  下载回验 `2m40.500s`。
- `dist/Agent-1.8.35.apk`、构建产物、本地发布文件及内外网 `agent.apk` 独立整包回下载逐字节一致，
  大小 `67,305,083` 字节，SHA-256 为
  `22246806e28d9e2a3c006f5a973e608fb5b533ba031c5c8c10d52b87fdad0d9f`。应用名 `Agent`、包名
  `top.asdb.agent`、`versionName=1.8.35`、`versionCode=162`；稳定签名证书 SHA-256 为
  `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`。

### 17.26 会话列表相对时间与返回刷新（2026-08-12）

- 应用版本：`1.8.36+163`。会话列表右侧更新时间不再显示当天时刻或月/日，统一按当前时间显示
  “刚刚 / N 分钟 / N 小时 / N 天 / N 周 / N 个月”；兼容秒和毫秒时间戳，未来时间按“刚刚”
  处理，列表保持打开时每分钟自动重算可见文案。
- 从普通对话返回会话列表时，先立即展示保留的列表快照，再在后台静默请求当前搜索条件的第一页；
  成功后同步会话的更新时间、摘要、状态及服务端排序，失败时保留原列表且不显示全屏加载动画。
  若用户在静默刷新期间立即滚到底部，分页会先等待第一页完成，再使用新的 cursor，避免旧游标丢页。
- 相对时间单元测试覆盖秒/毫秒输入和全部显示档位，Widget 回归覆盖页面保持打开时的分钟更新；控制器
  回归验证返回列表不闪空并采用服务端的新更新时间，同时保留返回后立即分页的并发测试。
- Flutter 全量 `401` 项、`flutter analyze`、Debug/Release 构建和 Android 14 Release 竖屏 smoke
  全部通过。唯一一次 `publish` 主门禁用时 `6m40.845s`，其中 Android full `3m36.115s`、
  Release smoke `22.164s`、CodeGraph `1.093s`、本地发布和默认下载回验 `2m35.722s`。
- `dist/Agent-1.8.36.apk`、构建产物、本地发布文件及内外网 `agent.apk` 独立整包回下载逐字节一致，
  大小 `67,370,619` 字节，SHA-256 为
  `d0d735e68c47c91ad214ff2723d7e7ef3483953a087d0e5b803597ab028f26f5`。应用名 `Agent`、包名
  `top.asdb.agent`、`versionName=1.8.36`、`versionCode=163`；稳定签名证书 SHA-256 为
  `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`。

### 17.27 会话列表下拉刷新（2026-08-12）

- 应用版本：`1.8.37+164`。已连接 Agent 的会话列表支持从顶部下拉刷新；长列表、短列表及空结果
  都使用可下拉滚动物理效果，松手后复用第一页静默刷新，因此当前会话内容保持可见，不切换到全屏
  加载状态。
- 下拉方向与到底分页明确隔离：只有朝列表底部滚动且剩余范围不足 `240dp` 时才加载下一页，顶部
  下拉不会误触发分页；顶部刷新按钮继续保留并与手势刷新共享请求去重逻辑。Widget 回归直接对短
  列表执行下拉手势，验证只触发一次静默刷新且原会话仍然显示。
- Flutter 全量 `402` 项、`flutter analyze`、Debug/Release 构建和 Android 14 Release 竖屏 smoke
  全部通过。唯一一次 `publish` 主门禁用时 `6m56.777s`，其中 Android full `3m39.121s`、
  Release smoke `26.276s`、CodeGraph `0.624s`、本地发布和默认下载回验 `2m34.840s`。
- `dist/Agent-1.8.37.apk`、构建产物、本地发布文件及内外网 `agent.apk` 独立整包回下载逐字节一致，
  大小 `67,387,007` 字节，SHA-256 为
  `851cb679bea832ed41204d3432c330b62211aadaff7856cbc00328f5a0284bd0`。应用名 `Agent`、包名
  `top.asdb.agent`、`versionName=1.8.37`、`versionCode=164`；稳定签名证书 SHA-256 为
  `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`。

### 17.28 下载链接样式与刷新入口收敛（2026-08-12）

- 应用版本：`1.8.38+165`。普通 HTTP/HTTPS 命名链接改为“普通正文标题 + 下一行完整 URL 链接”，
  不再把“内网下载 / 公网下载”等标题误渲染为蓝色链接；完整 URL 仍可点击和复制。App 内远程
  文件链接继续使用内部安全链接和原有预览/下载处理。
- 会话列表顶部刷新图标已移除，刷新入口统一为列表下拉手势；搜索提交、返回列表静默刷新和底部
  分页逻辑不变。
- Markdown、WorkScreen 与会话列表定向 `38` 项、Flutter 全量 `402` 项、`flutter analyze`、
  Debug/Release 构建和 Android 14 Release 竖屏 smoke 全部通过。成功的 `publish` 主门禁用时
  `6m41.222s`，其中 Android full `3m30.291s`、Release smoke `26.328s`、CodeGraph `0.727s`、
  本地发布和默认下载回验 `2m42.179s`。
- `dist/Agent-1.8.38.apk`、构建产物、本地发布文件及内外网 `agent.apk` 独立整包回下载逐字节一致，
  大小 `67,387,003` 字节，SHA-256 为
  `a1b195351d26edf26b0225638ffab2c1a95f7f7b798607eea705f719731c4cfd`。应用名 `Agent`、包名
  `top.asdb.agent`、`versionName=1.8.38`、`versionCode=165`；稳定签名证书 SHA-256 为
  `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`。

### 17.29 会话区域跟手下拉刷新（2026-08-12）

- 应用版本：`1.8.39+166`。下拉刷新由列表内部的小型 `RefreshIndicator` 改为会话区域级跟手容器；
  搜索框及其上方区域保持固定，搜索框下方的“最近任务 / 数量”、诊断信息和整个会话列表随手势一起
  下移。
- 刷新头按拖动状态显示“下拉刷新 / 松开刷新 / 正在刷新”，越过 `72dp` 阈值后松手触发静默刷新；
  请求期间会话区域固定保留 `52dp` 刷新头，完成后用 `220ms` 动画回位。列表使用 Clamping 物理
  效果，避免系统 overscroll 与自定义位移叠加；底部分页规则保持不变。
- Widget 回归使用可控刷新请求，验证搜索框坐标不变、会话标题跟手下移、三段刷新文案、静默请求和
  完成回位。
- 会话列表定向 Widget `10` 项、Flutter 全量 `402` 项、`flutter analyze`、Debug/Release 构建和
  Android 14 Release 竖屏 smoke 全部通过。成功的 `publish` 主门禁用时 `7m04.190s`，其中
  Android full `3m51.207s`、Release smoke `26.190s`、CodeGraph `0.636s`、本地发布和下载回验
  `2m36.444s`。
- `dist/Agent-1.8.39.apk`、构建产物、本地发布文件及内外网 `agent.apk` 独立整包回下载逐字节一致，
  大小 `67,387,055` 字节，SHA-256 为
  `c9620554cb924fbac74797841976021bc0f7d4d934257d4b98158a0f7a934443`。应用名 `Agent`、包名
  `top.asdb.agent`、`versionName=1.8.39`、`versionCode=166`；稳定签名证书 SHA-256 为
  `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`。

### 17.30 图片预览保持原始比例（2026-08-12）

- 应用版本：`1.8.40+167`。远程图片预览仍将解码尺寸限制在 `2048x2048` 以内以控制内存，但解码
  策略由分别强制宽高的 `exact` 改为保持原始宽高比的 `fit`；显示层继续使用 `BoxFit.contain`，
  因此横图、竖图都只会等比例缩放，不会再被压扁或拉长。保存图片继续写入原始字节，不受预览缩放
  影响。
- WorkScreen Widget 回归同时断言预览解码使用 `ResizeImagePolicy.fit`、显示使用
  `BoxFit.contain`，防止后续重新引入非方形图片变形。
- WorkScreen 定向 `21` 项、Flutter 全量 `402` 项、`flutter analyze`、Debug/Release 构建和
  Android 14 Release 竖屏 smoke 全部通过。成功的 `publish` 主门禁用时 `6m46.019s`，其中
  Android full `3m35.727s`、Release smoke `24.480s`、CodeGraph `0.927s`、本地发布和下载回验
  `2m38.131s`。
- `dist/Agent-1.8.40.apk`、构建产物、本地发布文件及内外网 `agent.apk` 独立整包回下载逐字节一致，
  大小 `67,387,055` 字节，SHA-256 为
  `993872cacef584027d1ded78e746e4de2c4aff15727a0fbc38e3d7d333c38ac9`。应用名 `Agent`、包名
  `top.asdb.agent`、`versionName=1.8.40`、`versionCode=167`；稳定签名证书 SHA-256 为
  `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`。

### 17.31 历史文本附件折叠兼容（2026-08-12）

- 应用版本：`1.8.41+168`。Codex 历史记录可能把用户正文和随后发送的文本附件合并成一个 text
  content，并且不在 `文本附件 <文件名>:` 前补换行。历史解析现在也识别这种直接拼接的传输标记，
  只保留用户正文，将 `.txt`、`.log.txt` 等附件恢复为紧凑附件条目，不再把附件全文展开在用户消息
  气泡中。
- 保留原有分离 content、换行合并 content、图片和普通文件附件兼容；新增与诊断日志历史负载一致的
  无换行拼接回归，断言日志正文被移出可见消息且文件名被恢复。
- Codex 协议定向 `27` 项、Flutter 全量 `403` 项、`flutter analyze`、Debug/Release 构建和
  Android 14 Release 竖屏 smoke 全部通过。成功的 `publish` 主门禁用时 `6m58.800s`，其中
  Android full `3m47.699s`、Release smoke `22.217s`、CodeGraph `0.920s`、本地发布和下载回验
  `2m37.152s`。
- `dist/Agent-1.8.41.apk`、构建产物、本地发布文件及内外网 `agent.apk` 独立整包回下载逐字节一致，
  大小 `67,387,051` 字节，SHA-256 为
  `5a48b1fad1005761ee03c86ec4174d6c322e716b917be9d996ed6dcf2eaba211`。应用名 `Agent`、包名
  `top.asdb.agent`、`versionName=1.8.41`、`versionCode=168`；稳定签名证书 SHA-256 为
  `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`。

### 17.32 Git 风格文件差异（2026-08-12）

- 应用版本：`1.8.42+169`。文件差异页由整块白色纯文本改为按 unified diff 语义逐行渲染：新增行
  使用绿色文字和浅绿色背景，删除行使用红色文字和浅红色背景，`@@` 区块头使用蓝色；`diff --git`、
  `index`、`+++`、`---` 等文件元数据保持中性，避免误判为内容增删。
- 差异仍支持纵向和横向滚动，并通过 `SelectionArea` 保留跨行选择复制。Widget 回归验证增删行的
  前景色与背景色、区块头颜色、文件头例外和可选择性。
- WorkScreen 定向 `21` 项、Flutter 全量 `403` 项、`flutter analyze`、Debug/Release 构建和
  Android 14 Release 竖屏 smoke 全部通过。`publish` 主门禁用时 `6m59.007s`，其中 Android full
  `3m40.881s`、Release smoke `26.171s`、CodeGraph `0.893s`；自动公网下载回验期间连接提前关闭，
  随后独立重试内外网 `agent.apk` 均完整下载并通过逐字节比对。
- `dist/Agent-1.8.42.apk`、构建产物、本地发布文件及内外网 `agent.apk` 大小均为
  `67,387,051` 字节，SHA-256 为
  `70094d09f03b9695af0c5d17998e5add4a9f1cfce3bddba4b8db482d511314a1`。应用名 `Agent`、包名
  `top.asdb.agent`、`versionName=1.8.42`、`versionCode=169`；稳定签名证书 SHA-256 为
  `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`。

### 17.33 ARM64 本机 Linux 实验模式（2026-08-12）

- 应用版本：`1.8.43+170`。服务器页新增独立“本机 Linux”实验入口，在 ARM64 Android App 私有目录安装
  Debian Trixie，通过 APK 内置 PRoot 启动仅监听 `127.0.0.1` 的 SSH，再复用现有 Flutter SSH、Agent、
  会话、终端和文件管理实现。
- rootfs 和四个原生运行库均固定版本与 SHA-256；解压、路径、大小和进程输出有界。回环 SSH 凭据加密保存，
  本机 Profile 固定 workspace、Codex 启动命令和 full-access 模式，不在普通服务器列表重复展示。
- 本机启动覆盖前台连接、指纹确认和后台恢复，主动断开会停止 sshd，删除会清理 Debian、Codex、工作区和
  Profile；UI 显示首次下载进度、ARM64 限制、磁盘增长、联网需求和删除确认。
- 新增本机运行状态、并发启动去重、失败恢复、Profile 安全边界及 AppController 启停回归。Flutter 全量
  `412` 项测试和 `flutter analyze` 通过，Debug/Release APK 构建通过；APK 的四个 ARM64 ELF、哈希、依赖及
  `extractNativeLibs=true` 已校验。当前 x86_64 模拟器不能执行 ARM64 PRoot，完整安装和 Codex E2E 留待
  ARM64 Android 真机验收。

### 17.34 当前诊断记录与拍照附件（2026-08-12）

- 应用版本：`1.8.51+178`。诊断日志弹窗只读取当前进程正在写入的单个活动分段，不再扫描、拼接或渲染
  历史 100 KiB 轮转文件；历史记录仍保留，并且只在选择分享或添加日志附件时按需列出。
- Work Composer 左下角附件菜单新增“拍照”，通过系统相机取得照片后复用既有附件大小、数量、MIME、
  上传中状态和 SFTP 暂存链路；取消拍照不会产生错误，单张照片仍受 20 MiB 上限约束。
- 新增当前日志分段隔离、拍照文件名/MIME/字节和菜单布局回归；`image_picker` 及其平台实现通过
  `pub.flutter-io.cn` 解析并锁定，iOS 同步声明相机用途。

### 17.35 拍照消息回显去重（2026-08-13）

- 应用版本：`1.8.52+179`。图片上传到远端时文件名会增加 UUID 前缀，Codex 回显使用远端 basename，
  而发送瞬间的乐观消息使用相机原文件名；旧逻辑同时比较名称和路径，因而把同一条带图消息显示两次。
- 乐观消息确认现在对有路径的附件使用稳定的 `remotePath + MIME` 匹配，忽略展示名称变化；无路径的内联
  附件仍按名称匹配。回归同时验证同路径不同名称会合并、不同路径不会误合并。

### 17.36 Windows 原生 Codex Host（2026-08-13）

- 应用版本：`1.8.55+182`。Windows x64 EXE 自动创建“本机 Windows”Profile，直接启动 Windows 原生
  `codex.exe app-server --listen stdio://`，不要求 WSL、虚拟机或本机 SSH 服务。
- 本机进程通过 `RemoteServerProcessSession` 适配为既有 `CodexSession`；Codex JSONL、线程、消息、审批、
  模型和 reducer 完全复用。`ServerConnectionManager` 新增 profile-aware Host 工厂，同时保留旧无参数工厂
  以兼容测试和 SSH 调用方；本地 Host 会跳过 Agent 的 dedicated SSH 和 Unix socket durable transport。
- Windows Host 支持用户工作区目录、附件暂存、图片读取、文件导出、`%USERPROFILE%\.codex` 全局配置和
  本机网络 API 测试/模型列表。模型 HTTP 响应与 SSH curl 复用同一个结构化解析器，配置写入使用同目录
  临时文件替换。
- Windows 本机优先复用已有 Codex；未安装时先用系统 npm 安装 App 默认版本（`0.171.0`），下载先尝试 npmmirror，失败自动
  回退 npm 官方源；没有 npm 时调用 OpenAI 官方 Windows 独立安装脚本，不指定版本。OpenCode 则自包含下载并校验固定
  Node，安装固定 OpenCode 平台包和 bridge，并复用同一 JSONL 连接层。当前不提供 Windows 本地终端和
  完整文件管理，SSH 服务器能力不受影响。
- 当前 Linux 门禁已覆盖共享 Agent/Host 逻辑、全量 Flutter 测试和 Android 构建；Windows x64 编译由现有
  GitHub Actions Windows runner 执行。首次 EXE 安装、原生沙箱初始化和真实模型/附件链路仍需 Windows
  实机验收，不能仅凭跨平台单元测试标记为已运行通过。

### 17.37 终端页面与连接状态恢复（2026-08-13）

- 应用版本：`1.8.56+183`。Flutter 终端恢复旧版黑底、绿色默认文字和绿色光标，同时保留远端 ANSI
  调色；顶部恢复复制、粘贴、隐藏和显式关闭，底部恢复 `ESC/TAB`、方向、`HOME/END`、`CTRL/ALT`
  及常用符号快捷键。
- 隐藏终端只退出页面并保留每个 Profile 独立的 SSH PTY；对话列表通过同一个 `TerminalManager`
  监听终端状态，当前服务器的终端连接成功后按钮显示绿色，明确关闭或 SSH 断开后恢复普通颜色。
- `1.8.57+184` 将方向键从单行改为标准方向区：上键居中，左/下/右位于下一排；方向键点击区域至少
  `44x36dp`。`ESC/TAB` 位于方向区左侧，`HOME/END` 位于右侧，修饰键和常用符号保留在底行。
- `1.8.58+185` 将整个快捷键区压缩为固定两行，同时保持上键与下键同列、左/下/右连续排列；终端正文
  支持双指缩放，字号限制在 `8–28pt`，缩放时显示当前字号并自动触发 PTY 行列数重算。
- `1.8.59+186` 移除 Windows 本机 Agent 切换入口和控制器中遗留的 Codex-only 限制；Windows x64
  现在可以从会话列表选择 OpenCode，并进入已有的原生运行时检测、安装进度和本机 bridge 连接链路。

### 17.38 消息识别与命令卡片（2026-08-13）

- 应用版本：`1.8.60+187`。用户消息改为右侧对齐的独立深绿色调气泡和细边框，最大宽度为视口的
  `88%`；不增加“你”等身份标签，助手消息继续直接显示在对话背景上。
- 命令卡片继续显示运行、完成或失败状态，不采集或展示单条命令耗时。命令详情使用 `220ms` 高度
  过渡，箭头同步旋转；用户消息样式和命令展开动画均有回归测试覆盖。

### 17.39 协作工具参数错误自动恢复（2026-08-14，已撤回）

- 应用版本：`1.8.69+196`。Codex 在运行中的父 turn 内反复产生缺少 `message` 或 `target`
  的协作工具参数时，客户端会对当前 thread/turn 发送一次有界纠错引导，要求模型用完整 JSON
  参数重试刚才的协作步骤，不再因连续 stderr 中断父 turn。
- 恢复仅在精确命中 `codex_core::tools::router` 参数校验错误、当前 lane/thread/turn 仍运行且
  Agent 支持 steer 时触发；同一 turn 最多一次，连接断开或 turn 完成时清理，其他 stderr 仍只进诊断日志。
- 定向 AppController `67` 项和 Flutter 全量 `455` 项测试通过，`flutter analyze`、Debug/Release APK 构建、
  Android 14 Release 竖屏模拟器 smoke 和 CodeGraph 同步通过。模拟器保留数据安装后连接本机
  `codexemu`，进入真实历史会话并发送子 Agent 任务；服务端接受 `turn/start`，前后台页面切换后
  同一 turn 继续运行，从 `06:23:59` 到手动停止的 `06:35:00` 冻结为 `11m 1s`，未发现 Flutter
  crash 或 ANR。该测试账号本轮没有返回模型或子 Agent 事件，因此不将本次记为真实 malformed
  自动恢复或子 Agent 端到端通过；这两条由受控 stderr/turn 回归覆盖。

### 17.40 子 Agent 状态、恢复去重与命令耗时收敛（2026-08-14）

- 应用版本：`1.8.70+197`。子 Agent 活动在收到真实 child thread ID 前只显示准备中，不伪造运行转圈；
  子会话终态会同步到当前时间线和缓存中的父会话，Composer 下方恢复显示当前回合的后台 Agent 数量及
  可展开列表。重复的时间线行使用稳定的出现序号，避免 Sliver/`TapRegion` 在恢复和分页期间崩溃。
- resume 快照和实时回放按复合身份及用户消息语义去重，避免重连后重复用户气泡；保留整回合完成/停止耗时，
  命令卡片不再采集或展示单条命令耗时。
- 定向测试、Flutter 全量测试、`flutter analyze`、Release 构建和 Android 14 竖屏模拟器 smoke 已通过；
  `1.8.70+197` Release APK 使用稳定签名并完成内网/外网下载回验。

### 17.41 协作传输回退与父回合保护（2026-08-14）

- 应用版本：`1.8.71+198`。Codex 默认回到旧版 SSH stdio 通道；durable Unix socket 代码仅由显式
  `useDurableTransport=true` 启用，避免远端无 bubblewrap、私有 socket 转发不可用时改变正常回合行为。
- 收到 Codex 协作工具 `missing field message/target` 的 stderr 只进入有界诊断日志，不再自动对父回合发送
  `turn/steer` 纠错文本，避免自动改写父回合、重复调用和连接恢复循环。用户仍可手动发送新的完整指令。
- Flutter 定向 Agent/Controller 测试、全量测试、静态分析、Debug/Release APK、Release 模拟器 smoke 和
  内外网下载回验均通过；真实多 Agent 端到端仍需已认证的 Codex Provider，当前测试账号的模型请求超时不计入通过。

### 17.42 父会话后台 Agent 累计展示（2026-08-15）

- 应用版本：`1.8.72+199`。Composer 上方的后台 Agent 面板恢复旧版会话级语义，不再只保留当前或最近
  一个父 turn 的子 Agent；所有已取得真实 child thread ID 的 Agent 按 thread ID 去重累计，后续 turn
  创建的新 Agent 会追加到已完成列表。
- 未确认的创建尝试仍不计入数量，同一 child thread 的迟到活动和跨 turn 状态继续复用既有终态保护与
  稳定身份色。单元和 Widget 回归直接覆盖第一轮 3 个已完成、第二轮 3 个运行中时显示
  `6 个后台智能体`；在 `emulator-5554`、Android 14、`1220x2712` 模拟器上以同一父会话真实创建
  `t1`、`t2`、`t3`、`fourth`、`fifth2`、`child6` 六个 child thread，最终六个均显示“已完成”，并由
  UIAutomator 核对唯一 child thread ID 与展开面板数量。

### 17.43 回合终态与停止状态收敛（2026-08-15）

- 历史版本 `1.8.73+200` 曾把 `agentMessage` 的 `final_answer` 当作缺失
  `turn/completed` 时的本地终态；该假设已在 `1.8.114+244` 修正。最终答案是内容事件，不能证明
  回合已经结束。
- 点击停止先立即结束本地运行态、清理当前审批和后台 Agent 活动；远端 `turn/interrupt` 失败或请求
  generation 已失效时仍保持可继续发送，并给出可见的远端失败提示。重连或迟到的旧 `turn/started` 不会
  重新点亮旧回合的 spinner。
- 新增 reducer、控制器和恢复流程回归，覆盖缺失 `turn/completed`、停止请求失效、迟到事件和持久化计时。

### 17.44 全局配置重连保留会话列表（2026-08-15）

- 应用版本：`1.8.74+201`。保存 Codex 全局模型 URL、Provider 或代理后，Agent 必须重连并重新读取
  `thread/list`；重连返回的第一页曾与当前 lane 已展示的会话快照合并，避免分页加载的旧会话或重连
  窗口期暂未返回的会话从列表消失。

### 17.45 Codex Provider 会话隔离（2026-08-15）

- 应用版本：`1.8.75+202`。Codex app-server 的 `Thread` 明确带有 `modelProvider`，`thread/list` 支持
  `modelProviders` 过滤；连接时读取当前远端 Provider 并将过滤条件带入列表请求，避免新增或切换 Provider
  后把不同命名空间的历史会话混入当前列表。
- `AgentThread` 保留 Provider 身份，分页合并只允许同 Provider 的线程且以服务器新元数据覆盖旧快照；配置
  保存如果切换 Provider，则完全采用新列表，不再合并旧 Provider 会话。相关回归覆盖 Provider 字段解析、
  请求过滤、同 Provider 更新和切换 Provider 后旧会话不再显示。

### 17.46 默认 Provider 保存配置保留会话（2026-08-15）

- 应用版本：`1.8.76+203`。拆分配置写入的 Provider 保留标志与会话命名空间保留判定；当前已经是默认
  `openai`（Codex）或 `custom-api`（OpenCode）时，保存新的模型 URL 仍属于同一 Provider，不再清空旧
  对话的 transcript cache。
- 只有保存后确实从自定义 Provider 切换到默认 Provider 时才隔离旧会话；默认 Provider 的旧会话与重连
  返回的新列表按线程 ID 合并，并以服务器新元数据覆盖旧条目。

### 17.47 Codex URL 与 Provider 解耦（2026-08-15）

- 应用版本：`1.8.78+205`。Codex 全局设置保存必须始终保留服务器当前的 `model_provider`；修改模型 URL
  只更新该 Provider 的地址，修改 API Key 只更新 Codex 认证，不得隐式切换到 `openai` 或创建另一个
  Provider。
- 当前 Provider 为 `openai` 时只更新根级 `openai_base_url`；当前为自定义 Provider 时只更新对应
  `[model_providers.<Provider>]` 表内的 `base_url`。其他 Provider 表、`env_key`、功能开关和用户配置不得
  因 URL 变化被删除或重置；SSH 服务器和 Windows 本机路径保持相同行为。
- Codex 配置保存后的重连继续使用同一 Provider 会话命名空间并保留已有会话缓存。OpenCode 的 Provider
  管理逻辑不在本约束范围内，仍由其托管 bridge 独立处理。

### 17.48 正文长按选区坐标与顶部历史手势（2026-08-17）

- 应用版本：`1.8.79+206`。对话正文和普通文本统一使用 Flutter `SelectionArea`，不再使用嵌在
  `CustomScrollView(center + anchor: 1)` 中的 `SelectableText` 选区浮层；这样系统选区手柄和复制菜单
  会基于实际正文渲染对象定位，不会从屏幕中间跳到 Composer 上方。
- 时间线保留底部跟随、长按后暂停跟随和中文系统菜单；顶部“下拉加载更多”同时参考快速垂直指针位移与
  ScrollView 的真实顶部 overscroll，并排除长按超过 500ms 后的文本选区拖动，避免选文字误触历史刷新。
- Widget 回归覆盖中段长按菜单定位、普通文本选区、历史下拉取消/触发、非顶部起始拖动、旧消息锚定和链接
  图片预览；Release 模拟器验收需保持 `emulator-5554` 运行。

### 17.49 远程图片统一加载进度（2026-08-17）

- 应用版本：`1.8.80+207`。对话图片卡片、用户图片附件和 Markdown 远程图片链接统一经过同一个预览加载
  状态；点击后立即显示不可重复触发的页面级遮罩，不得再出现后台读取图片但界面没有反馈的情况。
- SSH SFTP 和 Windows 本机文件读取都采用流式读取。文件总长度已知时显示下载百分比与已接收/总字节数；
  总长度暂不可用时显示不定进度动画；文件下载结束后，内存图片尚未完成解码时继续显示解码转圈。
- 连接代次变化后产生的旧进度回调必须被丢弃，图片仍沿用现有路径、大小和解码尺寸限制。Widget 回归覆盖
  正文链接、图片工具卡片、图片附件以及确定/不确定进度状态。

### 17.50 顶部历史加载触发边界（2026-08-17）

- 应用版本：`1.8.81+208`。对话历史刷新只能在当前手势真实到达列表顶部并继续下拉后进入准备或加载状态；
  手势开始时距离顶部的剩余滚动量必须从指针位移中扣除，不能把普通的向上浏览误判成顶部 overscroll。
- 允许用户从接近顶部的位置开始一次连续手势，但只有越过剩余距离并达到刷新阈值后才能触发。Widget 回归
  同时覆盖“尚未到顶不触发”和“同一手势到顶后继续下拉可触发”。

### 17.51 图片附件上传压缩（2026-08-17）

- 应用版本：`1.8.82+209`。对话页通过“选择图片”或“拍照”添加的图片必须在上传前由系统图片选择器缩放
  到最长边不超过 `2048` 像素，并以 `82` 的图片质量重新编码；不得直接上传手机原图。
- 压缩结果仍受单张 `20 MB`、单批 `40 MB` 和待发送附件数量限制。普通“选择文件”保持无损上传语义，
  避免用户明确传输二进制文件时被应用有损修改。测试需固定相册多选和相机入口使用同一组压缩参数。

### 17.52 Work 弹出菜单宽度与层级（2026-08-19）

- 应用版本：`1.8.85+213`。Work 页右上角会话菜单在 `112-232 dp` 范围内按可见内容自适应，不会因隐藏 Debug 日志项
  继续保留空白宽度；左下角附件菜单在 `112-184 dp` 范围内收缩，保留拍照、上传图片和上传文件的单行布局。
- 两个菜单统一使用 `#303030` 表面、`#505050` 细描边、透明 surface tint 和更明确的阴影，与
  `#181818` 对话背景形成稳定层级。Widget 回归直接约束两个弹层的宽度、底色、描边和阴影。
- 服务器列表左上角产品标题统一显示 `Agent`；`Codex`/`OpenCode` 仅用于具体 Agent 类型和配置项，
  不再作为页面品牌标题。

### 17.53 文件管理新建文件夹（2026-08-21）

- 应用版本：`1.8.86+214`。文件管理页的更多操作菜单新增“新建文件夹”，名称输入即时校验空值、长度、
  路径分隔符和控制字符；无效名称保留对话框并显示原因。
- 创建通过当前 SSH profile 的 SFTP `mkdir` 完成，目标目录先解析并确认仍为目录，目标名称必须不存在；
  连接管理器继续按 profile、连接身份和 generation 拒绝迟到结果。成功后沿用统一文件操作状态刷新当前目录。
- 新建和重命名对话框均由其 StatefulWidget 持有输入控制器，路由关闭动画完成后才释放，避免控制器提前销毁。
  回归覆盖 Flutter 菜单与名称校验、控制器创建后刷新，以及连接管理器向当前 SFTP lane 的参数转发。

### 17.54 Provider 思考标签归一化（2026-08-24）

- 应用版本：`1.8.92+221`。部分 OpenAI 兼容 Provider 会在正式 `reasoning` 事件之外，把字面
  `<think>` 或 `<thinking>` 块混入普通助手消息；Work 时间线现在在统一展示入口归一化历史快照和实时流式
  内容，普通回复隐藏内部草稿，正式思考条目保留正文但不再显示原始标签。
- 未闭合的流式思考块在闭合及最终回复到达前保持隐藏；只含空标签的助手或思考条目不再生成空白行和多余
  “思考过程”标题。归一化不改变原始时间线身份、缓存、恢复顺序或命令/文件卡片位置。
- 纯 Dart 回归覆盖完整标签、跨流未闭合标签、大小写变体、多个思考块、空思考条目和可见正文保留。

### 17.55 SSH 指纹变化确认更新（2026-08-26）

- 应用版本：`1.8.93+222`。正式 SSH 连接发现已固定指纹与服务器当前指纹不一致时，不再只显示普通
  连接失败；服务器列表改为弹出不可绕过的安全确认，分别展示已保存和服务器当前的 SHA-256 指纹。
- 用户选择“更新并连接”后才替换该 Profile 的持久化指纹，并使用新指纹自动重试；取消时旧指纹和
  服务器配置保持不变。首次连接仍沿用原有探测、确认和固定流程。
- 该能力不是静默接受未知 host key。控制器回归覆盖取消不保存、确认替换和替换后严格连接成功。

### 17.56 文本选区高对比底色（2026-08-26）

- 应用版本：`1.8.94+223`。全局文本选区显式使用半透明亮蓝底色，与对话背景和
  Markdown 代码块的 `#181818` 表面保持明显层级；光标和拖拽手柄继续使用琥珀色。
- 该选区样式从 `ThemeData.textSelectionTheme` 统一下发，覆盖 Work 正文、代码块、命令输出、
  差异和其他可选文本，不改动现有长按定位、选区菜单和滚动跟随逻辑。Widget 回归固定选区底色
  与手柄颜色，防止深色主题默认值再次导致选中内容不明显。

### 17.57 链接与数字选区对比度（2026-08-29）

- 应用版本：`1.8.96+225`。新增连接时刷新官方 Codex 稳定版本列表，并支持按服务器选择升级或降级；选区底色由与 Markdown 链接同色系的半透明蓝色改为
  不透明中性灰 `#525252`，避免蓝色 URL、版本号和短数字选中后与底色混在一起。
- 光标和拖拽手柄继续使用琥珀色；本轮只调整选区绘制，不修改长按定位、复制菜单或
  对话滚动。Widget 回归直接验证 Markdown 链接、版本号和数字所在 `RichText` 的实际
  `selectionColor`，并约束它与背景、正文和链接前景的对比度。

### 17.58 对话列表 Codex 版本入口（2026-09-05）

- 应用版本：`1.8.97+227`。会话列表“设置”菜单新增“Codex 版本”，直接显示当前托管 CLI 版本、官方稳定版本列表和刷新按钮，支持升级或降级。
- 应用版本选择只更新服务器 Profile 的 `codexVersion`；URL、API Key、Provider、工作目录、会话列表和历史缓存均保持不变。版本变化后复用既有运行时探测和安装进度流程。
- Widget/控制器回归覆盖菜单入口、版本列表和版本切换后的运行时重新加载。

### 17.59 最近任务退出清理（2026-09-05）

- 应用版本：`1.8.98+228`。系统 Home 和服务器根页面返回仍保留后台连接；用户从 Android 最近任务列表
  划掉 APP 时改为明确退出，不再由 `onTaskRemoved()` 重新启动粘性前台服务。
- 最近任务退出先通过原生到 Dart 的 `shutdown` 回调逐台执行显式断开，使普通 stdio Agent 结束并让可选
  持久化 Codex 会话执行远端清理；随后清除后台恢复意图、销毁缓存 FlutterEngine 并停止前台服务。Dart
  无响应时原生层最多等待 5 秒后仍会完成本地清理，避免通知和服务永久残留。
- 控制器和平台桥接回归覆盖退出时 Host/Agent 全部断开、恢复意图清空，以及原有后台心跳不受影响；Android
  发布门禁还需核对 Home 后服务保留、最近任务划掉后服务和进程退出。

### 17.60 纯图片消息回显去重（2026-09-05）

- 应用版本：`1.8.99+229`。修复只发送图片、不带文字时偶发显示两个用户气泡的问题：Codex 的
  `item/started` 有时直接携带完整 `localImage`，旧逻辑只允许完全空的 started 接管本地乐观消息，因而
  把相册压缩文件名和远端 UUID 暂存名当成两条消息。
- 实时 started/completed 和断线恢复快照现在都以规范化的 `remotePath + MIME` 作为已上传图片身份，忽略
  展示文件名变化；图片 MIME 子类型与服务器 `image/*` 兼容。正文为空且路径相同才合并，不同远端路径
  仍保留为不同消息。
- Reducer 与恢复合并回归覆盖原名 `scaled_*.jpg`、服务器 `UUID-scaled_*.jpg`、空正文、不同路径和服务器
  重复 item ID 的组合，原有“先空 started、后补正文”兼容路径保持不变。

### 17.61 Codex 意外退出远端进程收口（2026-09-06）

- 应用版本：`1.8.100+230`。普通 Codex SSH stdio 启动命令增加远端父进程 watchdog：Codex 进程在独立
  进程组中运行，SSH exec 父进程消失后由 watchdog 终止该进程组，覆盖断网、SSH 连接异常和 Android
  强制停止来不及执行 Dart 清理的场景。
- `AgentConnectionManager.close()` 及 profile/lane 移除路径现在先清理 durable Codex 远端 Unix listener，
  再关闭本地客户端；清理失败也会继续关闭本地资源，不产生未处理异步异常。
- durable 模式仍保留“意外断线后继续运行并恢复 turn”的产品语义；只有显式断开、最近任务退出、引擎销毁
  或远端 watchdog 判断 SSH 父进程已消失时才终止远端任务。这样不会因为普通网络抖动误杀可恢复回合。
- 定向 Codex/Agent 管理器回归覆盖 watchdog 命令、shell 语法、durable manager close 顺序；完整 Android
  门禁还需在真实服务器验证断网后远端 Codex PID 是否在 SSH 会话收口后退出。

### 17.62 子 Agent 迟到中断状态保护（2026-09-06）

- 应用版本：`1.8.101+231`。同一子 Agent、同一父回合可能先收到 `completed`，随后在父回合继续处理或
  上下文压缩时收到迟到的 `interrupted` 活动；展示层和 reducer 现在按终态优先级合并，已完成不会被迟到
  的中断覆盖。
- 新父回合仍可复用同一个子 Agent thread 并重新进入工作态；仅同一回合的终态互相合并，避免把真实的新一轮
  中断错误保留为旧的完成状态。
- 回归覆盖时间线展示、同条目 reducer 合并和“先完成后中断”的状态序列。

### 17.63 子 Agent 完成通知覆盖中断（2026-09-06）

- 应用版本：`1.8.102+232`。子 Agent 的独立 `turn/completed` 现在可以把此前已写入父时间线或缓存的
  `interrupted` 条目升级为 `completed`；此前只更新活动态条目的限制会导致“文件已修改但显示中断”。
- 同一子 Agent、同一父回合的终态按 `completed > errored > interrupted > shutdown > notFound` 合并，迟到的
  活动态不会复活终态；后续新父回合仍可重新进入工作态。
- 回归覆盖 UI 多活动合并、Codex reducer 的协作状态、子 Agent 完成事件和缓存恢复。

### 17.64 Codex stdio 启动回退（2026-09-06）

- 应用版本：`1.8.103+233`。撤回上一版本为普通 Codex stdio 命令添加的 `setsid`/后台 watchdog 包装。
  部分 SSH shell 会把 `setsid` 启动器作为进程组 leader fork 后提前退出，导致 app-server 初始化前 stdout
  EOF，表现为所有服务器约 1 秒后统一显示“Codex 服务已退出”。
- 普通 stdio 恢复为前台 `exec remoteCommand`，保持 SSH exec channel 与 Codex stdin/stdout 的原有生命周期。
  durable 会话的显式 stop、manager close 和最近任务退出清理继续生效；强制停止无法执行 Dart 清理时，
  只能依赖远端 SSH/sshd 的会话回收策略，不能用有风险的 shell 包装破坏正常连接。
- 定向 Codex/Agent/控制器测试和真实 SSH 连接仍需验证；本轮先以最小回退恢复连接。

### 17.65 服务器长按拖动排序（2026-09-08）

- 应用版本：`1.8.104+234`。服务器列表使用单一滚动视口和 `SliverReorderableList`，长按行浮起后可上下
  拖动，接近视口边缘自动滚动；普通短按连接、设置和断开操作保持原有行为。
- 按服务器 ID 与目标相邻 ID 移动顺序，复用 `StoredProfiles.profiles` 和串行加密保存，不增加存储字段；
  本机 Linux/Windows 条目位置、当前选中服务器、配置内容、会话数据和活动连接保持不变。
- 定向回归覆盖双向长按拖动、重建恢复、普通滚动不排序、边缘自动滚动、无效目标、隐藏本机条目、
  活动连接保留及快速连续排序/编辑的串行保存。
- 本轮 Flutter 全量 `506` 项测试及 analyze 通过；按用户的小功能快速交付要求使用
  `publish --no-emulator`，不将 Widget 测试记作模拟器或真机拖动验收。

### 17.66 Codex 完整模型目录（2026-09-09）

- 应用版本：`1.8.105+235`。`model/list` 显式请求 `includeHidden: true`；返回的模型均进入共享目录，
  不因服务端 `hidden` 标志过滤 GPT-6 Astra 或其他模型。用户保存的隐藏列表仍由已有模型管理逻辑处理。
- 服务端返回的默认及可选思考强度保持原样；已手动添加的同 ID 自定义模型复用远端能力并保留用户名称、
  容量配置。没有声明思考档位的模型不凭名称猜测支持的档位，不修改远端 Codex、Provider 或认证配置。
- 回归通过模拟服务端按 `includeHidden` 返回不同目录，覆盖多个隐藏模型、旧版无 hidden 字段、
  同 ID 自定义模型的档位继承和用户手动隐藏。按小功能快速流程发布，本轮不要求模拟器验收。

### 17.67 删除自定义模型后恢复 Codex 远端模型（2026-09-09）

- 应用版本：`1.8.106+236`。删除与 Codex 远端模型同 ID 的自定义覆盖项后，立即恢复服务端模型及其
  显示名、默认思考强度和可选档位，不再把 OpenCode 模型同步用的删除标记套到 Codex 目录。
- 兼容旧版本已保存的 Codex `managedModelIds` 删除标记：它们不再过滤远端模型；用户通过眼睛按钮写入的
  `hiddenModelIds` 继续生效。OpenCode 删除自定义模型仍保留 tombstone 并同步远端，不改变原有行为。
- 控制器回归覆盖当前删除动作和旧数据恢复，确保误删的 `gpt-6-astra` 在下次连接后重新出现并保留
  `low/medium/high/xhigh/max/ultra` 思考档位。按小功能快速流程发布，本轮不要求模拟器验收。

### 17.68 远端模型容量编辑

- `1.8.107+237`：模型管理的远端模型增加编辑入口，可保存上下文和输出容量为当前服务器的自定义覆盖项。
- 首次编辑保留模型 ID，复用远端思考档位；删除覆盖项可恢复远端默认值。容量配置不扩大模型实际支持的上限。
- 使用现有模型目录合并及持久化链路，按小功能流程验证并发布。

### 17.69 Codex 提问弹窗

- `1.8.108+238`：将用户输入请求从底部审批面板改为独立弹窗，补齐选项说明、`isOther` 自定义回答、
  多问题校验和私密输入；不代选、不自动提交，跳过不发送空字符串答案。
- 按 thread 和原始数字/字符串 request id 处理 `serverRequest/resolved`；后台请求同样清理。
  断线、切换会话和服务器撤销只关闭对应问题弹窗，回复失败保留本次答案；连接代次变化后不复用旧写入。
- `integration_test/user_input_dialog_test.dart` 在 Android 模拟器使用生产 JSONL adapter、控制器和
  WorkScreen，验证填写、软键盘避让、提交后继续输出、跳过与撤销。协议对端为受控内存 fixture，
  不将该结果写成真实模型主动调用工具或真实 SSH 服务端端到端验收。
- 本轮不修改服务器 Codex 版本、全局功能开关或 MCP 配置；只适配实际到达客户端的用户输入请求。
- 验收：Flutter 全量 `515` 项和 analyze 通过；Android 14、`1220x2712` 模拟器完成提问设备测试，
  随后保留数据覆盖安装正常 Release 包并通过启动检查。内外网完整下载与构建包 SHA-256 一致：
  `714d96c0d33403ede47ff97e9b54238ccd4a2cf7c50dc2a372bc2de5d99e538e`，稳定证书未变化。
- 构建返工：首次 Release 误沿用 Debug 的测试插件注册表，已让 Release 保留 `--pub` 重新生成。
  工作流自测通过，真实 `check -> full` 分别耗时 `71.061s` / `140.762s`；full 复用 analyze、
  `515` 项测试和 Debug APK，只补 Release 编译 `113.623s`、安装检查 `22.100s`；本地发布命中缓存。

### 17.70 普通 Agent 模式提问

- `1.8.109+239`：根据真实日志的 `request_user_input is unavailable in Default mode`，在 Codex
  新建和恢复会话请求中启用会话级提问开关。原有服务器配置和 OpenCode 行为保持不变。
- `scripts/test-codex-user-input.cjs` 使用真实 Codex 程序、临时 HOME 和本地 Responses fixture，
  复现关闭开关时的拒绝，并验证新建/恢复会话开启后能提问和接收答案；不使用真实凭据或模型额度。
- `integration_test/codex_default_question_test.dart` 通过 adb reverse 连接上述真实 app-server，
  验证生产 adapter/controller/WorkScreen 的提问与回答。该测试包含真实 Codex 工具路由，但模型响应
  仍是本地受控数据，不等于用户手机、SSH 服务器或真实 Provider 已验收。
- 本轮真实 Codex `0.146.0`、`0.153.3`、`0.154.0` 的关闭/开启/恢复场景通过；Android 14、
  `1220x2712` 设备测试完成选择“茶”、提交与后续输出。全量 Flutter `517` 项和 analyze 通过，
  正常 Release 覆盖安装、稳定验签及内外网完整下载回验通过；APK SHA-256 为
  `706441acff5e5b406fc103f5db5aea679a706586e663c567852f3d86652435f1`。
- 发布门禁：测试 `47.984s`、Debug `22.627s`、Release `147.798s`、模拟器 `24.340s`、本地发布
  回验 `49.091s`；服务器/OpenCode/发布前 Release 校验命中缓存。定向返工仅涉及测试中的权限期望值、
  SDK 环境发现、持续转圈等待和 teardown 重复释放；没有云端构建或真实模型请求。

### 17.71 提问功能开发提示收敛

- `1.8.110+240`：在 App 新建和恢复 Codex 会话时使用官方提示开关，不再向对话底部追加英文开发功能说明。
  不修改服务器全局配置、不关闭提问功能，也不屏蔽其他错误或警告。
- 真实 Codex fixture 对比未关闭提示与关闭提示的请求，验证新建/恢复会话均能回答问题且没有开发提示；
  Android 设备回归同时检查最终时间线和可见页面。测试使用本地 Responses 数据，不调用真实模型。
- 验收：Codex `0.153.3` / `0.154.0` fixture、Android 14 提问设备回归、Flutter `517` 项测试和 analyze
  均通过；正常 Release 在 `1220x2712` 模拟器覆盖安装，稳定证书和内外网整包下载回验通过。
  本地发布门禁 `5m10.370s`，测试 `49.110s`、Debug `20.917s`、Release `146.967s`、安装检查
  `21.802s`、发布回验 `45.213s`；服务器/OpenCode 和发布前 Release 校验复用缓存，无失败返工或云端构建。

### 17.72 子 Agent 生命周期与导航专项

- `1.8.111+241`：补齐标准多 receiver 协作事件、真实 `subAgentActivity.completed`、失败创建与无目标
  wait；取消“父任务结束即子任务全部完成”的推断。新子回合可恢复运行，旧回合迟到事件保持隔离。
- 修复返回时父审批丢失、恢复覆盖草稿/模型/附件、返回中重连后返回栈卡住、恢复失败丢失后台输出，
  以及父子工作区 diff 串页。秒/毫秒时间戳统一后再排除继承的父历史。
- 新增生产 JSONL adapter/controller 的 UI 工作流测试和 Android integration 入口，覆盖并行、多层返回、
  子任务提问、同名身份、大字体、多回合累计；真实 API 事件归一化为无凭据 fixture，验证实时与恢复一致。
- `scripts/test-codex-subagents-live.cjs --live` 仅在明确授权时调用用户配置的 Provider；`--interrupt`
  额外验证子任务停止、继续与测试 app-server 重启后历史恢复。凭据仅复制到 0700 临时测试目录中的
  0600 文件，结束删除；输出与留存证据脱敏。测试只生成独立会话，不更改用户配置或工作区。
- 真实 Codex `0.154.0` 已验证两个子任务并行、孙级嵌套、等待、继续原子任务、停止子任务不影响父任务，
  中断后继续，以及重启测试进程后恢复父历史。创建失败、找不到子任务、关闭、迟到/重复事件、多服务器隔离
  等异常由可控协议回归验证；不把模拟结果写成真实 Provider 异常或真机厂商后台行为已验收。
- 验收：Flutter `546` 项、analyze、Android 14 模拟器 `4` 组交互及正常 Release 安装通过；稳定证书和
  内外网整包回验通过。测试矩阵、边界、返工、耗时和 APK 哈希见 [子 Agent 专项验收](SUBAGENT_VALIDATION.md)。

### 17.73 子 Agent 只读详情与历史边界

- `1.8.112+242`：活动行对齐用户截图；子页面只显示名称/图标及该线程内容，底部留空。控制器同步阻止子页发送、停止、审批和线程修改，不仅隐藏按钮。
- 子线程身份由来源、明确父线程关系和已确认导航维护。历史过滤结合已知父回合 ID、合法 UUIDv7 时间和已有时间戳；缓存初显、恢复合并、分页、后台与实时事件使用同一边界，普通 fork 保留历史。
- Codex 子页通过只读 metadata + 最近四回合分页读取，超大响应继续缩小页数/详情；仅旧版缺少分页接口时回退完整读取。不会因为未加载的 v2 子任务拒绝 resume 而恢复父任务或改写其配置。
- 实际 `0.154.0` 样本在重启前后只含子内容，没有复现 root 混入；缺时间戳、同秒父回合和缓存污染由受控回归复现。真实测试发现重启后直接 child resume 被拒绝，而 thread/read 成功。
- 发送给父线程的协作记录不进入子任务索引、不提供操作入口。普通父会话的输入、审批和返回后的草稿保持可用。
- Android 14 `1220x2712` 模拟器五组交互已通过；该设备测试使用生产 adapter/controller 和受控对端，真实 API 样本单独留作脱敏回放。详见 [本轮验收](SUBAGENT_READONLY_VALIDATION.md)。

### 17.74 模型 API 传输诊断

- `1.8.113+243`：模型 API WebSocket 回退提示改为中文并按线程/回合去重；原始详情保留在诊断日志，
  不误触 SSH 重连或将回合判为完成。HTTP 连接测试检查完整响应，不以 HTTP 200 代替模型调用成功。
- 本机 Codex `0.154.0` 对照证实旧 WebSocket feature 开关无效，内置 `openai` Provider 不允许覆盖；
  不自动更换 Provider 或破坏已有会话。自定义 Provider 的 `supports_websockets=false` 路径仍有效。
- 真实探测发现成功握手后 `1013 / no available account`，另有 HTTP 流不完整和超时；服务端账号调度
  尚未修复，不归结为网站完全不支持 WebSocket。范围和证据见 [传输验收](PROVIDER_TRANSPORT_VALIDATION.md)。

### 17.75 回合运行态与恢复一致性（2026-09-20）

- 应用版本：`1.8.114+244`。`agentMessage` 的 `final_answer` 仅更新时间线，不再提前清除
  `running`、`activeTurnId` 或计时；后续命令、工具结果和明确的 `turn/completed` 可以按顺序到达。
- 恢复详情页时，服务端明确的 active 回合优先于旧的普通完成计时，避免列表显示“运行中”而详情页显示
  “已完成”。用户主动停止产生的 `stopped=true` 计时仍保留本地停止语义。
- WebSocket 到 HTTPS 的内部回退只写入诊断日志，不再向对话时间线插入用户无法理解的内部提示；真实错误仍正常展示。
- 新增 reducer、恢复流程和 Widget 回归，覆盖最终答案后的迟到命令、过期计时、主动停止和隐藏回退提示。

### 17.76 跨端对话占用只读

- `1.8.115+245`：识别 Codex `-32600` 和准确线程 ID 的 `already has an active writer` /
  `already has a live local writer`，通过现有有界只读历史链路降级；其他恢复失败不伪装成占用。
- 已确认占用但历史读取失败时保留缓存和只读限制；重试/切页使用原导航代次隔离，迟到结果不能锁住其他会话。
  只读时关闭所属修改弹层和问题弹窗，不关闭图片/差异预览。子 Agent 仍使用空底部，不显示主会话占用条。
- 真实 Codex `0.154.0` 与插件版 `0.154.0-alpha.6.2` 的两个独立 app-server、共享临时 HOME
  已验证原生 writer 冲突、只读历史和退出测试 owner 后恢复；仅本地 shell 测试回合，无真实模型 API 消耗。
  `thread/unsubscribe` 不立即释放 writer；默认重试不调用它或终止进程来抢占对话，显式接管的破坏性范围见
  [跨端只读验收](THREAD_OWNERSHIP_VALIDATION.md)。

### 17.77 跨端会话显式接管与子 Agent 名称

- `1.8.116+246`：主 Codex 会话的占用提示增加“强制接管”。按钮只在用户二次确认后执行，先断开本 App
  的 Codex lane，再通过当前 SSH 用户运行带 `CODEX_TAKEOVER|terminated|N` 完成标记的清理脚本，匹配
  `app-server` 且命令行属于 Codex 的进程，并排除 OpenCode。脚本只发送 `TERM`，等待后再发送 `KILL`，
  不使用 `sudo`、不触碰 SSH 和其他 Unix 用户。它是用户主动的粗粒度接管，不能保证只终止占用当前线程的那个
  进程；确认文案明确提示可能中断同一 SSH 用户的其他 Codex 回合，找不到匹配进程时仍保持只读。
- 接管成功后通过新的导航代次重连并重新读取当前线程；失败保留只读页和草稿。OpenCode 和子 Agent 页不展示
  该按钮，子 Agent 继续只读且底部留空。
- 子 Agent 的协议 path、thread ID 和去重身份保持原样，用户可见的叶子名称在 presentation 层将连续下划线
  转为空格，例如 `force_takeover__design` 显示为 `force takeover design`。

### 17.78 已完成回合的迟到事件隔离

- `1.8.117+248`：`turn/completed` 或等价的 idle 状态已结算当前 `turnId` 后，后到的同回合 item、assistant
  delta、命令输出、文件差异、计划、思考和通知不再追加到当前时间线。这样不会出现页面先显示完成、随后又冒出
  一段命令失败或旧回答的瞬态内容。
- 该过滤只作用于当前可见线程和已确认完成的同一回合；新的 `turnId`、后台线程和重新进入时服务端返回的正式历史
  不受影响。恢复期间的迟到事件也会按同一规则丢弃，避免本地缓存与服务端快照分叉。

### 17.79 非阻塞提问折叠入口（2026-09-22）

- `1.8.119+250`：异步提问改为标题和“回答问题”按钮，选项及自定义回答在独立可关闭弹窗中显示。
  新实时问题自动提示一次，历史不自动提示；关闭保留草稿，跳过不发送请求。呈现记忆有界并按 profile、
  Agent、thread、turn、item 隔离。载荷改变时关闭旧表单，清除无效选项后可从入口重开。
- 回答使用结构化问题 ID 和标题，通过现有 start/steer 发送；主输入框草稿及附件保持不变。重连取消时
  精确删除未发送临时消息，发送结果不能复活已经结束的回合。同步阻塞提问保持原有 RPC 流程。
- Flutter 全量 `627` 项、analyze 和本地 check 通过。Android 14 模拟器协议 fixture 验证首次弹出、
  关闭、点击重开、真实键盘避让和跳过不发请求；不是付费模型或真机端到端测试。随后覆盖安装正常
  Release，稳定签名和两个下载地址的整包哈希均通过。
- check 用时 `2m27.534s`；设备测试编译 `49.2s`、执行 `12s`；publish 用时 `5m32.489s`，其中测试
  `1m01.794s`、Debug `24.334s`、Release `2m31.793s`、安装检查 `30.430s`、发布回验 `36.167s`。
  服务器/OpenCode 门禁和发布前 Release 校验复用缓存；设备测试替换 Debug APK，导致普通构建的 APK
  哈希 stamp 失效，publish 重新验证。首轮 analyze 有一处冗余空值判断，修正后通过。
- 从首次修改 `06:31 UTC` 至验证和文档收尾约 `1h54m`，包含会话中断及前期执行流程反复；这个时长
  不是编译耗时。全程没有触发云端流水线或调用真实付费模型。
- APK SHA-256：`4221cc54ba5d247849fd566ed5dd879a087db60b978d355338a4ed4b657c3e43`；
  稳定证书 SHA-256：`72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`。

### 17.80 终端触摸选区与历史恢复（2026-09-28）

- `1.8.125+257`：终端长按补齐选区手柄、复制/全选/取消；半透明底色不再盖住文字，只有明确复制才写
  剪贴板。覆盖行末字符、边缘触摸区、键盘、滚动、缩放、复制失败和断线清理，不改变 PTY 通道或快捷键。
- 最新有界页不再因正常 `updatedAt` 变化丢弃有共同回合的旧前缀；使用新游标时，重复分页保持已有
  消息顺序和实时内容。仅有用户提问的首屏后台补一页上下文；快速重进与重连用请求身份丢弃过期结果，
  新快照同时清理旧分页加载状态。回退删除的缓存尾部不保留，无重叠页面不盲目拼接。
- 定向恢复、分页、生命周期与终端测试通过；全量 Flutter 测试及 analyze 通过，Debug/Release 编译、
  原生运行库检查和正常 Release 覆盖安装启动通过。Android 14 `1220x2712` 受控协议测试验证终端真实
  软键盘和剪贴板，以及连续对话重进；已检查选区与正常 Release 截图。这不替代用户真机长时网络验收。
- 首轮门禁修正了一处测试覆盖接口及两处静态提示；设备测试修正了焦点提交与原生 IME 等待时序。
  发布门禁的构建阶段 `4m13.494s`、安装检查 `23.971s`；初次外网整包验证在 `180s` 超时，后续采用
  Range 分段取回并与本地发布包逐字节核对，不重复构建 APK。
- 内外网发布文件、完整外网分段回下载和构建 APK 的 SHA-256 一致：
  `0806ab535f7f4a037f882e0fa34df67e7629753bc1aa65bfef34bf0623593a69`；稳定证书未变化。
  分段补验约 `4m19s`，首次修改从 `14:41:56 UTC` 开始，含定位后的实现、测试返工与下载验证约 `53m`。

### 17.81 MCP 工具折叠与任务计时（2026-09-30）

- `1.8.126+258`：MCP 普通工具默认只显示名称、状态和展开箭头；展开后仍可选择复制，实时更新保留
  当前选择。9 项新增 Widget 回归和全量 713 项 Flutter 测试、analyze、Debug/Release 构建通过。
- 正常 Release 保留数据覆盖安装、Android 14 竖屏启动与截图检查、APK 原生运行库校验通过。
  MCP 交互由 Widget 测试验证，本轮未执行真机或真实 MCP 服务端端到端测试。
- 任务计时支持自动命令及跨工具人工阶段、并发、失败重试、缓存命中；工作流自测隔离活动任务，计时包装
  保留命令原有权限和环境。下载回验采用有界并行 Range 恢复，25 项本地 HTTP 异常回归通过。
- 首轮实测 `check=127.026s`、只补 Release 的 `full=153.983s`；流程改动后缓存衔接复验分别为
  `1.904s / 1.484s`，未重复编译 APK。最终工作流自测 `5.870s`；早期实现含会话中断且未完整计时，
  不推算净编码时间。首次外网回验超时与计时包装权限返工保留失败记录；后续阶段自动保存到
  `.workflow-cache/task-timings/`，不以失败日志估算成功耗时。

### 17.82 Agent 版本配置与 Gitee 构建文档（2026-10-17）

- 应用版本：`1.8.176+308`。OpenCode、Claude Code 与 Codex 共用版本选择交互，分别保存版本、刷新稳定
  目录并触发对应 lane 的探测和安装；安装中锁定目标，失败后可换版本重试，不重启 SSH 或其他 Agent。
- OpenCode 按版本隔离托管运行时；Claude Code 按用户要求直接升级或降级服务器现有 CLI，保留登录、配置
  和历史。Android 本机 Linux 刷新回环连接资料时保留三个 Agent 的版本选择。
- 最终 `full --reuse` 门禁通过：analyze 无问题、Flutter 全量 `802` 项、Claude bridge `36` 场景与真实 CLI
  的本地模拟接口集成、Debug/Release 编译、原生运行库校验及正常 Release 竖屏启动检查均通过。稳定签名未变。
  这不代表用户服务器上的真实 npm/原生 CLI 升降级、Windows 实机或真实模型请求已经验收。
- 最终主门禁用时 `4m05.858s`：服务器/OpenCode 门禁命中缓存；Claude bridge `11.208s`、Android 全门禁
  `3m29.903s`、Release 模拟器 `17.910s`，其余为暂停/释放资源、索引和调度。Android 内测试
  `1m28.460s`、Debug 编译 `39.362s`、Release 编译 `1m13.849s`，这些嵌套计时不能重复相加。
- 早期返工包括静态提示、旧 Claude 测试版本假设，以及本机 Gradle 单个 transform 元数据损坏/下载代理缺失；
  修正后复验通过，未执行 clean 或清空缓存，失败计时保留。最终本机 Linux 版本保留修复后重新执行完整门禁。
- Gitee 线上方案、HTTP 413/仓库/SDK/下载与取消问题、v1.8.174 → v1.8.175 的实测对照和诊断边界已整理至
  [Gitee 构建优化记录](GITEE_BUILD_OPTIMIZATION.md)，当时采用 `main` 自动发布；当前标签触发规则见第 12 节。
  按用户要求暂停后续性能优化。

### 17.83 多消息队列与附件延迟上传（2026-10-22）

- 应用版本：`1.8.182+314`。Codex、OpenCode、Claude Code 运行中普通发送进入同一套多条 FIFO 队列；
  文本、图片和文件均可排队，支持删除、三点编辑和显式“引导”。最终答案文本不是派发下一条的依据，
  只有匹配回合的明确成功终态才推进；停止、失败、断线和身份变更均保留队列等待用户处理。
- Composer 有文字或附件时显示发送，运行/上传中空输入时显示停止；移除上方的后台 Agent 数量面板，
  时间线协作活动、详情导航与实际等待状态不受影响。队列和附件正文仅在当前进程内保留。
- 选择、编辑和加入队列只创建有界本地不可变附件，不访问服务器；实际派发时才 SFTP 上传。
  部分文件或回合发送失败保留正文与附件，重试复用成功上传的文件；跨会话 picker 结果丢弃，未发消息删除不上传。
- Claude 显式引导复用同一 CLI 进程：原生 interrupt 后等旧 result 边界，再送入新文字/图片，保留后台任务。
  有界等待、重复引导、停止交错、迟到 result 和 stdin 写入失败由独立协议回归覆盖。
- 验证：核心定向 `136` 项、队列 Widget `9` 项及相关旧 UI `43` 项通过；最终 analyze 无问题、
  Flutter 全量 `861` 项、Claude bridge `47` 场景及真实 CLI 的隔离本地模拟 API 联调通过。
  Android 14 `1220x2712` 设备测试验证多条队列、编辑保存、主草稿保留和真实软键盘避让；
  不访问用户 SSH 或付费模型，也不替代真机相册/相机验收。随后保留数据覆盖安装正常 Release，启动检查通过。
- 本地发布主门禁成功轮 `5m56.929s`：Claude `28.099s`、Android 全门禁 `4m26.485s`、
  Release 安装检查 `30.247s`、索引同步 `4.617s`、发布与内网回验 `25.449s`；
  服务器/OpenCode 门禁及发布前 Release 校验命中缓存。Android 内测试 `1m28.546s`、Debug
  `21.602s`、Release `2m28.999s`，嵌套阶段不重复相加。
- 返工保留于任务计时：核心空值编译检查与两处测试同步、设备 IME 首帧覆盖测试输入、UI lint 及
  异步弹窗 mounted 检查；修正后复验通过，未清缓存或清除 App 数据。设备测试通过不代表真实服务器端到端。
- `dist/Agent-1.8.182.apk` 大小 `31,949,202` 字节，稳定证书未变；内网完整回下载与发布包 SHA-256
  均为 `b0063628b76e2e7868bc16f183874a1c5bdda6e71e04b8bfdbe8cb45ca6668f0`。
  外网 FRP 地址按用户要求仅提供、不回验；本轮不打版本标签、不触发云端出包。

### 17.84 消息队列版本云端发布（2026-10-23）

- 应用版本递增至 `1.8.183+315`，包含第 17.83 节的三种 Agent 多消息队列、队列编辑/删除/引导、
  输入按钮切换与附件延迟上传；本次只更新发布版本，不改变功能或稳定签名。
- 按用户明确的云端出包要求，直接同步 GitHub/Gitee 的 `main` 与匹配的 `v1.8.183` 标签，
  由现有标签流水线执行测试、构建与正式 Release 发布，不重复本地测试、构建或模拟器门禁。
  云端是否成功及产物校验以对应流水线和 Release 元数据为准，不能由本地旧包推断。
- 日常 `main` 推送继续仅同步代码；后续云端出包仍须用户明确要求，不移动已有版本标签。

### 17.85 更新弹窗紧凑双列布局（2026-10-23）

- 应用版本：`1.8.184+316`。修复四个按钮总宽度超出默认操作栏后被全部堆成一列的问题，显式划分
  提醒行与下载行，保留四个操作及原下载/安装状态机，不修改浏览器地址、忽略版本或后台继续语义。
- 更新日志独立滚动，操作区保持可见；按钮等宽、同排等高且点击区域至少 48 dp。覆盖 320/360/390 dp、
  2 倍字体、长日志，以及下载中、已下载、未知来源授权等待、安装重开和失败重试。
- 定向更新状态机与弹窗回归 `34` 项通过；Android 14 `1220x2712` 受控设备测试 `2` 项通过，
  已核对普通字体和 2 倍字体截图。测试使用内存下载/安装对端，不替代真机下载与系统安装器验收。
- 唯一一次本地 `publish --reuse` 主门禁通过：analyze 无问题、完整 Flutter 测试、Claude bridge `47` 场景
  及官方 CLI 的隔离本地模拟 API 联调、Debug/Release 编译、原生运行库校验均通过；随后保留数据覆盖安装
  正常 Release，竖屏启动与截图检查通过，模拟器没有遗留测试入口。
- 主门禁 `6m11.331s`：Claude `28.511s`、Android 全门禁 `4m37.469s`、Release 安装检查 `23.848s`、
  索引同步 `0.748s`、本地发布及内网回验 `25.318s`；服务器/OpenCode 门禁及发布前 Release 校验命中缓存。
  Android 内部 Release 编译 `2m32.187s`，属于嵌套计时，不与 Android 总阶段重复相加。
  旧布局的几何断言先按预期失败，修复后通过；首次截图错过设备测试停留窗口，重跑后完成截图核对。
  任务总耗时含文档重读和交付收尾，以 `.workflow-cache/task-timings/` 的任务记录为准，不当作编译耗时。
- `dist/Agent-1.8.184.apk` 大小 `31,950,302` 字节，构建包、两个本地发布别名和内网完整下载 SHA-256
  均为 `2bb38828c71b28a865662599fd1bf4d47b33bea68a571093e26a4bdede3ebd42`；包名为 `top.asdb.agent`，
  稳定证书 SHA-256 仍为 `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`。
  外网 FRP 地址按用户要求仅提供、不回验；只做本地出包，推送两端 `main`，不创建标签或触发云端发布。

### 17.86 历史压缩状态与即时发送反馈（2026-10-23）

- 应用版本：`1.8.185+317`。恢复历史中缺少状态的 `contextCompaction` 不再继承父回合状态，避免已经完成
  的压缩在页面重进时显示为“正在压缩”。条目明确状态及实时开始/完成仍按真实事件处理，不自动发起压缩。
- Codex、OpenCode、Claude Code 共用发送反馈：空闲立即发送不显示临时队列行，附件上传及等待发送确认
  期间按钮持续旋转且禁用。实时 `turn/started` 先到也不能提前解锁；确认后继续正常发送/排队，失败保留
  原正文和附件，新草稿不被覆盖，切换会话不串发送状态。
- 已补充官方历史形状、实时压缩生命周期、缓存校正和连续重进回归，以及三种 Agent 的文本/附件发送、
  重复点击、上传/RPC 失败恢复、草稿保留与跨会话状态回归；Android 受控队列设备入口也覆盖旋转按钮。
- 按用户本次明确授权，采用 `v1.8.185` 标签触发两端云端发布，不继续本地 analyze、测试或 APK 编译。
  门禁及正式 Release 的实际结果以对应流水线为准，不把新增测试或旧版本 APK 当成已通过/已包含修复。
  日常 main 推送规则不变，其他修改仍不自动打标签；本次不检查外网 FRP 下载。
- 发布结果：GitHub/Gitee 的 `main` 与 `v1.8.185` 标签均已同步至代码提交
  `177e60f68e63c82648b4af11abaa207cec9c50c1`。GitHub Actions `39961945988` 的标签检查、
  Android、iOS、Windows 编译和正式 Release 发布全部成功；Android/iOS job 包含全量 analyze/test。
  本轮新增 Android 设备测试入口未执行，不将云端单元/Widget 测试记作真机或模拟器交互验收。
- Gitee 正式 Release APK 已完整下载，包名 `top.asdb.agent`、版本 `1.8.185+317`、非调试标记和原稳定证书
  均通过校验。该云端 APK 直接更新本机 `codex.apk` / `agent.apk` 两个别名，未重新编译；内网完整下载
  与原产物一致，大小 `31,963,354` 字节，SHA-256 为
  `6cccc99bca168e7d275ebcfb2e29d5eab6f7b5d9410f51f276991e805a0fde8f`。
  稳定证书 SHA-256 仍为 `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`。
- GitHub 云端从启动到全部完成为 `12m18s`；本机下载 GitHub 资产遇到 `120s` 超时，改取 Gitee 同版本
  正式包用时 `16.130s`，内网整包回验 `115ms`。两端独立构建的 APK 哈希不同，固定地址采用上述 Gitee 包；
  失败和后续成功阶段均保留在任务计时记录中，外网 FRP 按用户要求未回验。

### 17.87 新会话异步智能标题（2026-10-24）

- Codex/OpenCode/Claude Code 在新会话首条文字成功发送后，以实际选择的模型异步摘要标题；失败保持原名。
  相关流程和 API 登录限制见 9.4.1；用户手动命名优先，不生成额外聊天或工具记录。
- 定向验证使用临时 HOME、假凭据和 loopback 协议，不访问真实模型。覆盖纯函数、私有 Shell 请求、
  OpenCode 所选 Provider/协议映射、Claude 独立 RPC 及活动 writer 改名、控制器和原队列回归。
- 验证结果：标题及相邻队列/adapter 定向 `126` 项通过；最终 analyze 无问题、Flutter 全量 `922` 项、
  Claude bridge `48` 场景及官方 CLI 的隔离本地模拟 API 联调、Debug/Release 编译、原生运行库校验均通过。
  Android 14 `1220x2712` 模拟器保留数据安装正常 Release 并通过启动与截图检查；该 smoke 不代表真实
  Provider 标题质量、真机长时行为或 Windows 实机已经验收。
- 最终 `full --reuse` 用时 `6m03.046s`：服务器/OpenCode 门禁命中缓存，Claude `28.658s`、Android
  全门禁 `5m07.741s`、释放 Gradle `0.576s`、Release 启动检查 `24.053s`、索引同步 `0.574s`、
  调度 `1.225s`。Android 内 analyze `4.906s`、全量测试 `1m30.635s`、Debug `43.685s`、Release
  `2m45.754s`，属于嵌套计时，不与总阶段重复相加。
- 返工保留在任务计时：Flutter SDK 版本检查联网等待后中止首轮门禁，一处 lint 缺少花括号及 bridge
  内容更新后的固定审核哈希断言分别修正并复验；未执行 clean 或清空 App 数据。任务从
  `2026-10-23T15:17:37Z` 开始，累计时长含跨轮等待、文档恢复和收尾，以任务 ledger 为准，不当作编译耗时。
- 本次不升级 APK 版本、不创建版本标签或云端出包；本地门禁构建不代表固定下载地址已更新。
  真实模型质量、OAuth 登录及 Windows 实机仍按上述能力边界验收。

### 17.88 智能标题本地 APK 交付（2026-10-24）

- 将第 17.87 节的智能标题功能纳入 `1.8.186+318` 安装包；同时递增可见版本与 versionCode，
  使用原稳定证书，支持保留用户数据覆盖安装。
- 本轮仅本地构建与发布，固定内外网下载地址随本地 APK 一起更新；内网回验包身份和完整哈希，
  外网 FRP 按用户要求只发布、不回验。不创建版本标签，不触发云端出包；代码同步两端 main。
- 本地 `publish --reuse` 一次通过，analyze 无问题、Flutter 全量 `922` 项、Claude bridge `48` 场景及
  官方 CLI 的隔离本地模拟 API 联调、Debug/Release 编译、原生运行库校验均通过。Android 14
  `1220x2712` 模拟器保留数据覆盖安装正常 Release，启动和截图检查通过，页面显示 `v1.8.186`。
  不调用真实付费模型，不将启动 smoke 记作真实 Provider 标题质量验收。
- 主门禁 `5m39.071s`：服务器/OpenCode 门禁复用缓存，Claude `28.747s`、暂停模拟器 `5.091s`、
  Android 全门禁 `4m15.594s`、释放 Gradle `0.612s`、Release 启动检查 `22.034s`、索引同步
  `0.491s`、本地发布及内网回验 `25.011s`、调度 `1.294s`。Android 内 analyze `7.739s`、
  测试 `1m31.310s`、Debug `36.233s`、Release `1m57.775s`，嵌套计时不重复相加；无失败返工。
  从首次版本修改到交付收尾的总耗时记录在 `.workflow-cache/task-timings/` 的
  `ai-title-apk-20261024` 任务，不与前一轮功能开发总耗时混算。
- `dist/Agent-1.8.186.apk` 大小 `31,993,462` 字节，包名 `top.asdb.agent`、版本 `1.8.186+318`；
  构建包、两个本机发布别名和内网完整下载 SHA-256 均为
  `3f5387840772d76f6b44131310e462dba028d46f9f1e5bd5694bc1e6ab6e996e`。
  稳定签名证书 SHA-256 仍为 `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`。

### 17.89 本机请求消耗统计（2026-10-28）

- 处理中尾行新增两行小图标/数值，显示当前会话最近单次请求的输入、输出、缓存命中和首字；完成后隐藏。
  整块点击和对话列表设置的“消耗统计”进入同一页，后者离线仍可使用；支持逐笔明细、范围汇总、
  今天/昨天/近 7 天/近 30 天及确认清空。协议口径、去重和持久化边界见 9.4.2。
- 定向回归 `133` 项通过；最终 analyze 无问题、Flutter 全量 `945` 项、Claude bridge `48` 场景及
  官方 CLI 的隔离本地模拟 API 联调、Debug/Release 构建均通过。正常 Release 在 Android 14
  `1220x2712` 模拟器保留数据覆盖安装，启动与截图检查通过；统计交互由 Widget 测试验证，
  不将启动 smoke 记作真实 Provider 或用户真机端到端验收，本轮不调用真实付费模型。
- 成功的 `full --reuse` 用时 `5m26.084s`：服务器/OpenCode 门禁命中缓存，Claude `28.319s`、
  Android 全门禁 `4m26.290s`、释放 Gradle `0.612s`、Release 启动检查 `26.310s`、索引同步
  `3.078s`、调度 `1.284s`。Android 内 analyze `5.881s`、测试 `1m36.022s`、Debug `1m15.996s`、
  Release `1m25.553s`，属于嵌套计时，不与 Android 总阶段重复相加。
- 返工包括合成零值测试数据、独立 isolate 的闭包捕获、Flutter 3.44 Tooltip 定位、窄屏大字体布局、
  bridge 固定哈希及四处静态检查提示；修正后上述回归全部通过，失败记录保留在
  `.workflow-cache/task-timings/` 的 `request-usage-20261028` 任务中，任务总时长不当作编译耗时。
- 版本保持 `1.8.186+318`，本轮仅同步两端 main，不创建标签或触发云端出包，也不更新固定下载地址。
  未上报的单次首字/耗时显示 `—`；仅记录本机收到的用量，不补算离线请求或冒充供应商账单。

### 17.90 请求消耗统计本地 APK 交付（2026-10-28）

- 将第 17.89 节的请求消耗统计功能纳入 `1.8.187+319` 安装包，同时递增可见版本及 versionCode，
  沿用原稳定证书，支持保留数据覆盖安装。仅本地发布，代码同步两端 main，不创建标签或触发云端出包。
- `publish --reuse` 主门禁一次通过：analyze 无问题、Flutter 全量 `945` 项、Claude bridge `48` 场景及
  官方 CLI 的隔离本地模拟 API 联调、Debug/Release 编译、原生运行库校验均通过。Android 14
  `1220x2712` 模拟器保留数据覆盖安装正常 Release，启动及截图检查通过，首页显示 `v1.8.187`。
  未调用真实付费模型；启动 smoke 不替代统计交互、真实 Provider 或用户真机端到端验收。
- 主门禁 `5m47.208s`：服务器/OpenCode 门禁命中缓存，Claude `28.741s`、暂停模拟器 `13.173s`、
  Android 全门禁 `4m15.026s`、释放 Gradle `0.597s`、Release 启动检查 `22.064s`、索引同步
  `0.511s`、本地发布及内网回验 `25.565s`、调度 `1.338s`。Android 内 analyze `8.047s`、
  测试 `1m35.072s`、Debug `36.593s`、Release `1m52.591s`，嵌套计时不重复相加；
  发布前 Release 校验复用缓存。准备阶段只读计划查询曾返回 `255` 且无输出，未重跑该查询，
  实际编译及发布主门禁全部通过，未清理缓存或 App 数据。任务总耗时记录于
  `.workflow-cache/task-timings/` 的 `request-usage-apk-20261028`，不与前一轮开发耗时混算。
- `dist/Agent-1.8.187.apk` 大小 `32,068,918` 字节，包名 `top.asdb.agent`、版本 `1.8.187+319`；
  构建包、两个本机发布别名和内网完整下载 SHA-256 均为
  `ded51a8d544866f0e4736f8f0d463fdee7557e3a852ceb1e5482f21106c0df4b`。
  稳定证书 SHA-256 仍为 `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`。
  `codex.apk` / `agent.apk` 已原子更新，内网完整下载及包身份回验通过；外网 FRP 按用户要求只提供地址、不回验。

### 17.91 历史顺序与服务端请求计时、单行用量（2026-10-28）

- 修复恢复合并只先输出已匹配项、再把服务端新增旧消息追加到尾部的错误：所有服务端行保持原相对顺序，
  缓存独有详情按已知锚点插入；稳定复合身份允许全页匹配，已错误落到尾部的缓存用户消息也可纠正。
  仍保留不同 turn/kind 隔离、附件身份、分页前缀和回滚规则，不重新发送旧消息。
- 处理中最近请求指标改为单行、32 dp 最小高度、10 sp 数字；支持系统字体缩放和横向滚动，点击仍进入统计。
  统计明细及汇总沿用同一紧凑 Token 格式化器，千位起使用 `k`，更大值使用 `M/G`。
- 请求计时来源与兼容边界见 9.4.2。普通 SSH Codex 启动仍是前台 stdio，不新增常驻 daemon、不抢占
  活跃 writer，不改变原 Provider/模型。遥测参数置于根命令作用域，避免某些 CLI 将子命令后的 `-c`
  覆盖原有根配置。新资源随 App 加载到远端进程，无需重新安装 Codex。
- `scripts/test-codex-request-metrics.cjs` 纳入服务器脚本门禁；真实原生内核的隔离回环验证由
  `CODEX_TEST_BIN=/absolute/path/to/codex node scripts/test-codex-request-metrics-live.cjs [--ws]` 显式运行，
  使用独立 HOME、假数据和拒绝外网的代理。暂停客户端读取 3 秒时，服务端仍测得约 350 ms 首字、650 ms
  请求耗时；SSE 与 WebSocket 均验证，不触发真实付费请求。旧消息恢复由生产 JSONL/控制器/Work UI 回归覆盖。
- 验证通过：953 项 Flutter 测试、analyze、11 项服务端计时场景、工作流脚本回归，以及隔离原生
  SSE/WebSocket 实测。主门禁仅运行一次 `full --reuse`，耗时 `4m52.864s`：服务器脚本 `0.130s`、
  OpenCode 缓存命中 `0.149s`、Claude `28.775s`、暂停模拟器 `4.100s`、Android 全门禁
  `3m50.933s`、释放 Gradle `0.641s`、保留数据的 Release 启动检查 `23.558s`、索引同步 `3.204s`、
  调度 `1.374s`。Android 内 analyze `8.510s`、测试 `1m35.319s`、Debug `42.367s`、Release
  `1m22.110s`，不与外层阶段重复累加。前期历史排序复现失败两次和旧 48 dp 布局断言失败已修复，
  后续定向及全量测试通过；失败记录保留于任务计时 `history-order-metrics-20261028`。
- 本轮不改变 `1.8.187+319`、不创建发布标签或更新固定下载文件；新功能须在后续新 APK 中安装。

### 17.92 历史顺序与单行指标修复包交付（2026-10-28）

- 将第 17.91 节的旧消息恢复顺序修复、服务端首字/请求耗时、单行指标及 Token 紧凑单位纳入
  `1.8.188+320` APK。包名 `top.asdb.agent`、原稳定签名不变，支持保留数据覆盖安装；APK 内的
  `codex-request-metrics.cjs` 已与当前源码逐字节摘要核对一致。未追加新业务改动。
- 按用户新增长期约定，今后每次应用修改完成默认本地出包并给出下载地址，不再仅推送代码后等待用户索要。
  已同步根 AGENTS、本地流程及第 12/14 节；本轮不打版本标签、不触发云端构建，代码同步两端 main。
- 唯一一次 `publish --reuse` 主门禁通过：analyze 无问题、Flutter 全量 `953` 项、Claude bridge `48`
  场景及官方 CLI 隔离回环集成、Debug/Release 编译、原生运行库检查通过。Android 14 竖屏模拟器保留
  数据覆盖安装正常 Release，启动和截图检查通过，首页显示 `v1.8.188`。本轮不调用真实付费模型，
  启动 smoke 不替代真实 Provider、手机后台行为或统计页面的真机端到端验收。
- 发布主门禁 `5m39.608s`：服务器 `0.046s`、OpenCode `0.151s` 均命中缓存，Claude `28.739s`、
  暂停模拟器 `6.100s`、Android 全门禁 `4m14.973s`、释放 Gradle `0.618s`、Release 启动检查
  `21.949s`、索引同步 `0.490s`、本地发布及内网回验 `25.196s`、调度 `1.346s`。Android 内 analyze
  `7.919s`、测试 `1m33.549s`、Debug `37.045s`、Release `1m53.490s`，属于嵌套计时，不重复相加。
  发布前 Release 校验复用缓存，无失败返工；本轮总耗时记录于 `history-metrics-apk-20261028` 任务 ledger。
- `dist/Agent-1.8.188.apk` 大小 `32,085,010` 字节，构建包、归档、两个本机发布别名及内网完整下载
  SHA-256 均为 `d71a1444b2b2f7c5a1993c288398003bb383af816159866d409232690cf1a74c`。
  稳定证书 SHA-256 为 `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`。
  内网下载用时 `126ms`，包名、版本和证书回验通过；外网 FRP 按用户要求仅提供地址、不回验。

### 17.93 请求首字采集启用修复、模型筛选与缓存命中率（2026-10-29）

- 修复真实启动链路中的判定遗漏：`AgentRuntimeInspection.compatibleCommand` 会给绝对路径加
  shell 引号，而旧 `supportsCodexMetricsRelay` 只匹配程序名后直接跟空白，导致正常发现的 Codex
  跳过服务器计时。现在识别首个可执行文件的普通、单引号、双引号形式（含空格路径），仍仅允许
  Codex/Codex Remote 的 stdio app-server；复合命令、自定义桥接及显式配置覆盖保持原有降级边界。
  首字与总耗时仍由服务器计算，手机后台积压不参与计时；此前没有采集的历史记录不补造耗时。
- 消耗统计增加“全部模型 / 指定模型 / 模型未上报”筛选，并补充“全部日期”。保留默认“今天”，
  请求数、输入、输出、缓存、总 Token 与命中率均按日期和模型的交集更新。选全部日期及全部模型
  可查看本机保留记录的整体统计。命中率为有效输入/缓存配对记录的缓存合计除以输入合计，
  不是逐笔百分比的平均值；缺失或缓存大于输入的记录不参与比率，分母为零显示 `—`，显示参与笔数。
- 处理页状态与时间组成一个不可换行的单行组，按自然宽度占位，指标使用剩余空间；移除指标固定
  占 65% 宽度造成的时间换行。极窄空间可横向查看指标，大字体和长耗时下状态组仅在必要时缩放。
- 版本递增为 `1.8.189+321`，沿用 `top.asdb.agent` 与稳定签名，按长期约定本地发布 APK、同步
  两端 main，不新增云端发布标签，外网 FRP 仅提供地址、不进行下载验证。
- 定向验证：旧代码在真实 `compatibleCommand → connect` 路径复现未启用采集，修复后通过；
  91 项 Flutter 定向测试通过，含真实内核 + 回环假 API 的 SSE/WebSocket 请求，两种模式在暂停
  客户端读取三秒后首字均落在 300–1200ms、总耗时 600–1600ms。未使用真实凭据或付费模型。
  模型/日期联合筛选、加权命中率、未知值及 320dp/两倍字体单行时间检查通过。
- Android 14 的 `1220×2712` 竖屏设备回归通过：真实 WorkScreen 初始滚动定位完成后，处理状态、
  时间和四项指标均可见且同一行；键盘弹出仍可查看指标；点击统计区进入页面，切换模型后请求数和
  命中率正确。截图保存在 `.workflow-cache/usage-strip-final-189.png` 与
  `.workflow-cache/usage-history-final-189.png`，使用内存假数据，不连接真实模型或改动用户服务器。
  设备测试中已修正测试环境 SDK/Gradle 缓存设置，以及等待初始定位渲染帧的测试夹具；曾发生的设备
  离线测试未计为通过，恢复设备后完整重跑页面、键盘与筛选场景通过。
- 最终发布检查通过：analyze 无问题、Flutter 全量 `956` 项通过（另两项可选原生回环测试已在定向
  测试启用并通过）、Claude bridge `48` 场景及官方 CLI 回环集成通过，Debug/Release 编译及原生
  运行库检查通过。模拟器已重新覆盖安装正常 Release 并检查启动截图，首页显示 `v1.8.189`。
  第一次主门禁仅因离线入口的旧空状态文案断言失败，修正断言后重新通过；未跳过失败测试。
- 成功发布耗时 `6m04.065s`：服务器 `0.054s`、OpenCode `0.139s`（均缓存命中），Claude `28.619s`，
  Android 全门禁 `4m37.100s`，释放 Gradle `0.638s`，Release 启动检查 `27.879s`，CodeGraph
  `2.466s`，本地发布 `25.844s`，调度 `1.326s`。Android 内依赖 `1.543s`、analyze `5.288s`、
  测试 `1m34.737s`、Debug `20.792s`、Release `2m33.362s` 为嵌套计时，不重复相加。
  前次失败主门禁耗时 `2m32.966s`；本任务含环境/夹具返工的完整计时见 `usage-metrics-189` ledger。
- `dist/Agent-1.8.189.apk` 大小 `32,090,598` 字节，与两个本机发布别名及内网完整下载的 SHA-256
  均为 `04575e785ab047cf71c626347370c5e9a623b829cf6601b99ab00c86bda7c79e`。
  稳定证书 SHA-256 为 `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`。
  内网完整下载 `120ms`，包名、版本、证书回验通过；外网 FRP 未请求。

### 17.94 OpenCode 安装参数越界与处理栏留白修复（2026-10-30）

- 修复 OpenCode 下载完成后 `node: Argument list too long`：随包桥接文件为 100,819 字节，
  Base64 后超过 Linux 单个进程参数的 128 KiB 上限。安装脚本改为 shell 内置 `printf` 经标准输入
  交给 Node 解码，不再将桥接正文作为 Node 参数。生成文件先在安装临时目录校验 SHA-256 和
  `node --check`，通过后才替换选中版本的运行文件及桥接/哈希；失败清理临时文件并保留原安装。
  不更改固定默认版本或用户选中的版本，不重装共享 Node，也不修改系统 OpenCode。
- 运行中的用量指标靠右对齐；普通字号状态行最小高度由 32dp 缩为 24dp，上一条内容到状态行的间距
  从 10dp 缩为 4dp，状态行后取消额外 10dp 列表间距，尾部占位从 6dp 缩为 2dp，与输入框边框共隔
  7dp。消息之间、已完成状态、短会话顶部定位维持原规则；大字体按内容增高，极窄指标区域仍可横滑。
- 回归使用真实随包桥接、真实 Node 和离线 npm fixture 跑完整生成脚本，覆盖用户选择的 `1.19.3`、
  超长 Base64、落盘内容/权限/哈希、探测与临时文件清理，以及内容损坏、语法错误不覆盖旧安装。
  布局测试直接测量状态栏高度、上下距离、右边界，并保留 320dp 两倍字体下时间不换行与统计入口检查。
- 本次版本为 `1.8.190+322`，沿用稳定签名，本地发布并同步两端 main；外网 FRP 仅提供地址、不回验。
- 验证完成：62 项定向测试、analyze、全量 961 项 Flutter 测试通过（2 项可选原生测试未启用）；
  Claude bridge 48 场景及真实 CLI 回环集成通过。Android 14 上完整检查长会话状态栏、键盘弹出、
  点击统计及模型筛选；右对齐和上下距离的实测断言通过，截图为 `.workflow-cache/usage-strip-190.png`。
  最终重新覆盖安装正常 Release，启动截图确认首页 `v1.8.190`。初次定向测试的紧凑高度及宽屏对齐
  断言调整后复验通过，无主门禁失败或重复全量构建。
- 发布主门禁耗时 `6m34.616s`：服务器 `0.088s`、OpenCode `0.166s`（缓存命中），Claude `29.576s`，
  暂停模拟器 `20.280s`，Android `4m45.942s`，释放 Gradle `0.798s`，Release 启动 `27.891s`，
  索引同步 `2.890s`，发布 `25.453s`，调度 `1.532s`。Android 内依赖 `1.668s`、静态检查 `10.634s`、
  测试 `1m37.118s`、Debug `24.521s`、Release `2m30.566s` 是嵌套计时，不重复相加。
  定向首轮 `22.690s`、复验 `18.080s`，Android 页面验证 `1m35.940s`；完整任务记录见
  `.workflow-cache/task-timings/opencode-layout-190.tsv`。
- `dist/Agent-1.8.190.apk` 为 `32,091,894` 字节；构建、归档、本地别名及内网完整下载 SHA-256
  均为 `2e43359a485aaa00ec9baa2830b255119a6a10ca57abdec0638e7d88d068974c`。
  稳定签名证书 SHA-256 为 `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`，
  内网下载回验耗时 `123ms`；外网 FRP 未请求。

### 17.95 连接与会话加载耗时诊断（2026-10-31）

- 应用版本 `1.8.192+324`。Debug 日志增加运行时探测、Agent 专用 SSH、channel 打开、握手、配置读取、
  会话/模型目录、磁盘缓存、恢复等待、元数据校验、完整/只读历史降级、合并和应用状态的分段耗时。
  开始/终态通过 operation 配对，保留服务器、Agent、线程和代次；失败、超时、过期、跳过独立记录。
  不记录正文、命令、配置或异常原文；不增加网络请求、不改变连接/缓存策略、并发及超时。
  该版本用于定位慢加载阶段，不代表已消除用户服务器上的性能问题，也不改服务端首字计时。
- 新增受控异步回归验证阶段配对、缓存、并行目录、切页过期、初始化/配置超时与清理、历史降级及
  Debug 开关。旧缓存测试夹具的三项失败在独立 HEAD 基线同样复现，修正夹具的 metadata 刷新模拟，
  保留原断言和生产缓存逻辑；控制器相邻 146 项及客户端定向 80 项通过。
- 最终 analyze 无问题、Flutter 全量 981 项通过，另两项可选原生回环测试未启用；Claude bridge 48 场景
  及真实 CLI 的隔离本地假 API 联调通过。Debug/Release 构建、稳定验签、原生库检查、Android 14
  竖屏保留数据覆盖安装与启动截图通过，首页显示 v1.8.192。不登录用户服务器、不调用付费模型，
  启动 smoke 不代替两台目标服务器的性能复测；验收后关闭模拟器释放资源。
- 成功发布门禁耗时 `6m28.002s`：服务器 `0.048s`、OpenCode `0.144s` 命中缓存，Claude `28.392s`，
  Android `5m01.452s`，释放 Gradle `0.591s`，Release 启动检查 `27.975s`，索引同步 `2.242s`，
  发布及内网回验 `25.827s`，调度 `1.331s`。发布阶段复用已验证 Release；首轮门禁在构造函数 lint
  提示处停止（`40.033s`），修正后全量通过。定向测试另有异步超时/历史回退夹具返工，完整任务耗时
  见 `.workflow-cache/task-timings/connection-timing-20261031.tsv`，不与嵌套门禁重复相加。
- `dist/Agent-1.8.192.apk` 为 `32,146,074` 字节，构建包、归档、本机两个别名及内网完整下载 SHA-256
  均为 `1f7501e68284a57459408ca4b5b7d928d1dcd66d249f64d9ee5558df7fb37ad9`。
  稳定签名证书 SHA-256 为 `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`。
  内网下载回验 `121ms`；外网 FRP 按约定只发布地址、不回验。本轮不打标签、不触发云端出包。

### 17.96 列表分页与会话读取优化（2026-10-31）

- 应用版本 `1.8.193+325`。原生 Codex 列表每页由 100 条改为 20 条，搜索、Provider、排序和游标保持
  不变；不在首屏自动拉完全部页。短页和过滤后空页提供“加载更多”，在途禁用、失败可重试。
- 外部 writer 会话成功恢复后直接使用刚读取的快照，首次只读刷新等待原有 2 秒周期，不再立即重复
  请求同一段历史；writer 校验、后续刷新周期、退出取消和历史内容保留原语义。
- 目标服务器隔离实测：旧列表约 75 KiB 的响应在服务器本机等待首批字节约 9.086 秒，剩余读取和解析
  约 3 毫秒；20 条页约 1.257 秒，100 条请求实际返回 76 条约 9.711 秒。不是 75 KiB 传输耗时。
- 最新“比价网站”首次打开 8.681 秒，其中 writer 冲突 2.334 秒、元数据 0.230 秒、完整最近回合
  6.114 秒；再次进入 0.814 秒。只读本机新进程返回约 4.6 KiB，首次 2.820 秒、后续 0.277 秒。
  历史文件约 102 MiB；另一个新进程首次 summary 仍需 3.798 秒，不能靠隐藏工具正文解决冷读。
  这些是当时观测值，服务端首次准备历史的开销仍存在，本版不宣称消除所有长会话冷启动延迟。
- 定向客户端 36 项、列表界面 23 项、控制器 97 项、恢复生命周期 49 项通过；静态检查、全量 Flutter
  测试、桥接门禁、Debug/Release 构建和保留数据覆盖安装启动检查通过。新增只读刷新断言在旧实现
  确认失败后通过。初轮分页测试修正终页空字符串预期及 const map 夹具后复验通过。
- 发布主门禁 `6m50.961s`：服务器 `0.066s`、OpenCode `0.183s` 命中缓存，Claude `28.911s`，暂停模拟器
  `8.123s`，Android `5m21.365s`，释放 Gradle `0.579s`，Release 启动 `24.152s`，索引 `0.407s`，
  发布 `25.730s`，调度 `1.445s`。构建后关闭模拟器；未请求外网 FRP 下载。
- `dist/Agent-1.8.193.apk` 为 `32,147,658` 字节，SHA-256
  `9c173cacbc50a84476c21ed067f425840f62dcedccb41800801c277f4ab67fc8`，内网完整下载回验 `123ms`。
  沿用稳定签名证书 SHA-256 `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`。

### 17.97 首次模型输出计时与处理中统计隔离（2026-11-01）

- 应用版本 `1.8.194+326`。远端 Codex 指标收集器继续以服务端 OTLP 请求边界和服务端 JSONL 时间为准；
  首字仍优先取当前 turn 的首个非空文字/推理增量。模型先发起工具而没有文字增量时，使用受控
  `item/started` 模型输出 item 的 `startedAtMs`，排除用户 Shell、启动命令、工具输出、未知 item 和历史回放，
  且只保留时间、turn、item ID。
- Work 页用 profile、Agent、Provider、thread 和当前 turn 精确选择统计记录；新 turn 尚未收到统计时显示未知值，
  不再复用上一轮请求。历史统计保留 turn ID 以支持逐笔记录和重启恢复，旧记录缺少 turn ID 时不会污染处理中摘要。
- 新增 Node 收集器的工具先行、用户 Shell 排除、服务端 `startedAtMs` 和未知 item 回归；Dart 控制器和 Work 布局
  覆盖当前 turn 隔离及迟到统计更新。analyze、Flutter 全量 `988` 项、Node 14 场景、Android Debug/Release、
  稳定验签和 Android 14 竖屏保留数据启动 smoke 通过（2 项需要本机 Codex 二进制的可选回环测试按门禁跳过）。
  发布门禁耗时 `6m24.685s`；`dist/Agent-1.8.194.apk` 为 `32,149,222` 字节，SHA-256
  `b8157468dca209afa4090bc1248bc65a9c3da650c5e272bd4b62f50fbe65aab3`，内网地址
  `http://192.168.8.107/codex.apk` 完整下载回验 `120ms`。稳定签名证书 SHA-256
  `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`；本轮不打标签、不请求外网 FRP。

### 17.98 旧版子代理历史兼容与失败发送恢复（2026-11-05）

- 应用版本 `1.8.195+327`。远端指标启动脚本组合加载 history compat、HTTP proxy、RPC relay 和原指标
  收集器。Relay 根据会话工作目录读取生效配置，在新建/恢复时仅将模型请求路由到同进程的随机令牌回环
  地址；保留供应商标识、认证、请求头及下载代理配置，不持久保存 Key 或请求正文。内部配置 RPC 响应不进入
  客户端聊天流；配置读取失败时保留原调用，不自动重复发送。
- 仅转换 Responses `input[]` 中 `agent_message.content[]` 的 `encrypted_content`：必须带
  `c2a-msg-v1:` 前缀，后缀为规范 URL-safe Base64 且能严格解码为 UTF-8，才转成 `input_text`。
  原 `agent_message` 元信息、普通正文、合法不透明加密内容及 `c2c:v1` 摘要原样保留；不改写、不删除
  磁盘历史。请求按原上游的路径、状态码和流式响应转发，取消时终止上游，HTTP 400 不重试。
- 只读审计表明异常消息经过子代理转发写入并被后续压缩复制；编码生成端尚未确定，不能据此归因于
  Android。当前兼容点在模型请求生成边界，覆盖恢复后的旧记录及新出现的同格式记录。
- 当前 turn 的不可重试错误清理发送/运行状态并展示错误；排队消息暂停，迟到的接收确认或 turn 通知
  不会复活失败任务，也不会自动反复提交无效历史。其他 turn 的旧错误不影响当前发送。
- 新增格式转换、代理、RPC relay 和 Dart 状态回归。服务器脚本门禁纳入三个确定性 Node 回归；真实
  Native 验收通过 `CODEX_TEST_BIN=/absolute/path/to/codex node scripts/test-codex-history-relay-live.cjs`
  单独运行，只使用临时 CODEX_HOME、合成历史及回环供应商。已在 Native `0.162.1` 验证：持久化旧
  `agent_message` 后重启、恢复同会话，一次 HTTP 400 明确结束且不重试，随后连续两轮正常回复，
  共三次模型请求，合法加密内容与原持久化记录保持完整。
- 此兼容入口面向显式配置 `openai_base_url` 或自定义 `model_providers.*.base_url` 的 Responses
  供应商。默认 ChatGPT/内建 OpenAI 无显式 URL、SOCKS 下载代理、非标准启动命令或命令行 `-c`
  覆盖等无法安全还原的配置保留原生路径，不猜测或改写其认证、协议及配置。

### 17.99 原生供应商配置与请求模型归属（2026-11-05）

- Agent 设置新增原生供应商列表和编辑页，可新增、修改、删除、应用 URL、Key、代理、模型及相关
  Agent 选项，不要求操作 Shell。配置以服务器、Agent、配置 ID 隔离，通过平台 Secure Storage
  的 `agent_provider_profiles_v1` 保存，最多 256 项；不把 Key 写入普通偏好或诊断日志。
  应用复用现有远端设置与重连流程，先核对当前服务器/Agent，加载代次丢弃过期结果，异步保存和
  应用期间禁用重复操作。该实现采用供应商配置管理思路，不引入 cc-switch 的终端界面或运行时依赖。
- 历史用量只使用实际消息上报的模型，不再用界面选中、线程偏好或服务器默认模型兜底。Claude
  按同一 message ID 保留已上报模型，OpenCode 从该条 assistant 消息的 providerID/modelID 取值；
  迟到快照不继承当前请求的模型。缺少模型时保持未知，同一请求后续有明确模型时补全。
  已存储的旧记录没有足够证据自动重标模型，保持原数据，不根据当前配置倒推历史。
- 新增安全存储隔离、供应商增删改/应用、窄屏/键盘和请求模型归属回归；OpenCode 模型快照回归纳入
  服务器门禁，Claude 协议测试覆盖同消息缺字段及跨请求不得继承模型。
- 本次合并交付通过 analyze、Flutter 全量 `1011` 项（2 项需要本机二进制的可选测试跳过）、服务器及
  OpenCode/Claude 桥接门禁、Debug/Release 构建、稳定验签和保留数据的 Release 模拟器安装启动检查。
  上述 Native 历史验收独立实跑通过，不属于跳过项，也未向真实供应商发送付费请求。
- 发布主门禁 `6m50.901s`：服务器 `0.065s`、OpenCode `0.135s` 命中缓存，Claude `28.408s`，Android
  `5m24.532s`（全量测试 `1m46.566s`、Debug `50.248s`、Release `2m39.958s`），释放 Gradle `0.579s`，
  模拟器 `28.693s`，索引 `1.316s`，发布及内网回验 `26.102s`，调度 `1.071s`。首轮失败、验收和总任务
  墙钟时间见 `.workflow-cache/task-timings/codex-history-compat.tsv`；中断阶段按中断状态记录，不计为通过。
  完成后关闭本轮模拟器以释放资源，保留 AVD 和应用数据。
- `dist/Agent-1.8.195.apk` 为 `32,293,153` 字节，构建归档与两个下载别名 SHA-256 均为
  `1f0d4060d627019b485f9ef0e21a1d7dda29d912681b1e69bced9c021ae4dac5`，内网完整下载回验 `114ms`。
  沿用稳定签名证书 SHA-256 `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`。
  本轮不打标签、不请求外网 FRP；固定内网和外网下载地址继续使用原路径。

### 17.100 子代理明文误标兼容与压缩请求保护（2026-11-07）

- 应用版本 `1.8.196+328`。用户对照验证确认：部分子代理回信直接将英文正文放进
  `agent_message.content[].encrypted_content`，没有 `c2a-msg-v1:` 前缀；原请求返回 400，保留文字
  改为 `input_text` 后正常。17.98 的已知前缀兼容未覆盖此形态。本版在相同请求边界补充保守识别：
  以至少三个英文单词开头、包含句子标点的正文可转换，保留原文的空白、换行及 Unicode。
  正文中提及不透明 token 不影响转换；以 token/版本封装开头、短文本、未知结构、非法字符仍原样保留。
- 同一转换同时覆盖 `POST /responses` 和 `POST /responses/compact`，包含 gzip JSON、尾斜杠及
  自定义 base path。只处理 `input[]` 下的 `agent_message` 内容块，保留作者/接收者、其他正文与
  工具调用配对；reasoning、compaction、正常密文及未知版本不作解码或改写。不修改磁盘历史、
  子代理调度或原生模型响应流，也不为 HTTP 400 增加重试。
- 原对话已由用户修复并验证恢复，本次仅交付请求层防护，不再远程改写。日志中的
  `OutputTextDelta without active item` 比已定位的坏消息更早出现，不能将两者直接归为同一原因；
  无 thread/turn 归属的 stderr 保留诊断用途，不能据此终止父任务。
- 新增回归验证原样请求 400、转换后 200、普通/压缩接口、密文保护及输入不变。真实 Native
  `0.162.1` 使用隔离临时目录和回环假供应商，验证持久化异常消息后重启恢复、400 终止且不重试、
  连续两轮成功和运行中新注入的异常子回信；检查原始历史仍完整。RPC 回归验证配置读取期间
  交错的子失败/父增量通知逐字节保留，不插入停止或重发。测试不访问用户会话、不调用付费模型。
- 兼容入口沿用 17.98 的显式供应商 URL 边界；不能把本次修复视为所有未知密文/上游流式故障均已解决。
- 验证通过：72 项代理/队列定向测试、42 项历史兼容/HTTP/RPC 场景、独立原生 Codex 回环、analyze、
  全量 1011 项 Flutter 测试（2 项可选测试未启用）、桥接门禁、Debug/Release 构建和 Android 14
  保留数据覆盖安装启动检查；截图显示 `v1.8.196`，APK 内三份兼容资产与验证过的源码逐字节一致。
- 发布主门禁 `6m06.751s`：服务器 `1.748s`、OpenCode 缓存 `0.140s`、Claude `28.389s`、Android
  `4m42.985s`（analyze `8.270s`、全量测试 `1m46.735s`、Debug `46.316s`、Release `1m58.836s`）、
  释放 Gradle `0.585s`、模拟器 `24.077s`、索引 `1.571s`、发布 `25.876s`、调度 `1.380s`。
  任务计时见 `.workflow-cache/task-timings/subagent-history-20261107.tsv`，嵌套阶段不重复累计。
- `dist/Agent-1.8.196.apk` 为 `32,293,501` 字节，归档、本机两个别名及内网完整下载 SHA-256 均为
  `0fd3409f947f3374f983c32a17798893c5dd371d7abaee686f33cc6dc18e2f0b`；内网回验 `123ms`。
  沿用稳定签名证书 SHA-256 `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`，
  外网 FRP 仅提供下载地址、未请求回验。本轮不创建版本标签或云端 Release。

### 17.101 Debug 日志保留与附件默认选择（2026-11-07）

- 应用版本 `1.8.197+329`。Flutter 与 Android 原生日志统一只保留最近 5 个文件，单文件约 100 KiB，
  合计约 500 KiB。每次写入继续按时间淘汰最旧文件，初始化也清理升级前的超额文件，Debug 关闭时
  同样执行；只清理诊断日志，不删除进程标记或其他文件，清理失败不阻断启动和崩溃记录。
- 工作页“添加崩溃 / Debug 日志”默认只勾选列表第一份最新日志，移除崩溃优先规则；保留手动多选、
  附件数量上限及仅加入草稿的行为。系统分享仍默认不选。日志列表按标题、按钮的实际剩余空间收缩，
  修复较矮屏幕上标题换行造成的底部溢出。
- 定向回归覆盖 105 个历史文件在 Debug 开/关两种状态下清理到 5 份、持续写入轮转与导出、无关文件
  保护、最新普通日志优先于较旧崩溃日志、多选、附件上限、分享不预选及 360×480 小屏滚动。
- 验证通过：13 项定向测试、analyze、全量 1012 项 Flutter 测试（另有 2 项可选测试未启用）、桥接
  门禁、Debug/Release 构建、保留数据的 Android 覆盖安装启动及稳定验签。首轮定向测试发现小屏溢出，
  修复后重跑通过；轮转样本改用分词日志避免超长单词造成脱敏测试超时。既有 Claude 配置并发门禁首次
  返回非预期拒绝码，单独复核和完整重跑均通过，该代码本轮未改。
- 发布主门禁 `6m43.277s`：服务器 `0.075s`、OpenCode `0.142s` 命中缓存，Claude `28.427s`，
  Android `5m21.678s`（analyze `8.103s`、全量测试 `1m46.991s`、Debug `48.513s`、Release
  `2m35.420s`），释放 Gradle `0.583s`、模拟器 `23.985s`、索引 `1.590s`、发布 `25.571s`，
  调度 `1.226s`。失败与返工保留在 `.workflow-cache/task-timings/debug-logs-20261107.tsv`，嵌套
  阶段不重复累加。完成后关闭模拟器，保留 AVD 和应用数据。
- `dist/Agent-1.8.197.apk` 为 `32,292,349` 字节，SHA-256 为
  `992c04bd3c8ea144d195ba88b46d9921d72d3ddfd43943e898b10fede6b9d25b`，内网完整下载回验 `119ms`。
  稳定签名证书 SHA-256 为 `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`；
  外网 FRP 仅提供下载地址，未回验。不创建版本标签或云端 Release。

### 17.102 图片预览缓存与长会话首屏（2026-11-09）

- 应用版本 `1.8.198+330`。主机连接管理器保留最近使用的 20 张远端图片，编码字节总量最多
  64 MiB；重复打开复用不可变字节和 Flutter 图片缓存，同一图片的并发读取共享下载及进度。
  按服务器、连接实例/代次、路径和读取限额隔离；断线、身份变更、删除服务器和退出清理。
  缓存只在内存中保留，单图仍遵守原有 20 MiB 上限。预览新增“重新加载图片”，供同路径图片
  被覆盖时主动更新；迟到下载不能覆盖刷新结果或重新填充已清理的缓存。
- Codex 主会话没有可见缓存时，先用原生只读接口读取最近完整回合，额外等待最多 2 秒，
  然后继续原有恢复流程。预览仅填充正文/分页/上下文信息，输入仍等待恢复和 writer 校验；
  不建立写入授权或有效订阅证明，不应用于子会话。连接代次变化、导航变化及正式内容已显示后，
  迟到预览丢弃；预览失败仍走原有恢复错误处理。增加 `thread_remote_preview` 计时。
- 目标长会话历史约 826 MiB。独立进程只读测量中，元数据约 2 ms、最近完整回合首次约 457 ms、
  重复约 54 ms，完整页约 360 KiB。以上是服务器本机协议耗时，不是手机端打开总时间；
  本版改善冷打开的正文可见时间，原生恢复与网络等待仍存在，不据文件体积断言唯一瓶颈。
  排查不恢复或接管用户会话，不调用真实模型，也不改写历史。
- 定向回归覆盖缓存淘汰、字节预算、共享进度、刷新/失效竞态、图片刷新交互，以及冷首屏显示时
  输入锁定、外部占用、快速切换和分页重进。既有分页测试更新冷首屏的读取次数，并继续断言
  后续重进不会额外补读旧页。
- 验证通过：analyze、全量 1024 项 Flutter 测试（2 项可选回环测试未启用）、桥接门禁、
  Debug/Release 构建、Android 保留数据覆盖安装启动、稳定验签及内网完整下载回验。
  首轮修正集合字面量与异步 context 检查；第二轮修正旧分页读取次数断言，定向复核后完整重跑通过。
- 发布主门禁 `6m34.893s`：服务器 `0.060s`、OpenCode `0.139s` 命中缓存，Claude `28.386s`，
  Android `5m09.255s`（analyze `5.012s`、全量测试 `1m42.422s`、Debug `44.681s`、Release
  `2m34.346s`），释放 Gradle `0.620s`、模拟器 `26.197s`、索引 `2.854s`、发布 `26.035s`，
  调度 `1.347s`。失败返工和总任务时间保留在 `.workflow-cache/task-timings/image-cache-20261109.tsv`，
  嵌套阶段不重复累计。完成后关闭模拟器，保留 AVD 和应用数据。
- `dist/Agent-1.8.198.apk` 为 `32,311,057` 字节，SHA-256 为
  `3d89dad28fd03e9264dec8bdee4b3233ca6bd8ae46f48641bd701192562a728e`，内网回验 `120ms`。
  稳定签名证书 SHA-256 为 `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`。
  外网 FRP 仅提供地址、未回验；不创建版本标签或云端 Release。

### 17.103 长会话按条目加载与后台返回（2026-11-09）

- 应用版本 `1.8.199+331`。支持当前历史接口的 Codex 会话首次打开只读取末尾最多 20 个原生
  item，不再按完整回合决定下载量。服务端 relay 新增 `codexRemote/history/open`、`page`、
  `item` 三个显示读取接口，并在 initialize 返回能力版本。底层使用原生 `thread/items/list`
  跨回合游标；不读取、裁剪或重写模型上下文，不介入子代理调度或更改历史持久化。
- 手机收到的单页预算 96 KiB、包含元数据的首屏预算 128 KiB。折叠命令只传 ID、状态和有界的单行预览，展开单条命令时
  按原生 turn/item ID 读取详情；其他超过 4 KiB 的条目显示短预览或详情入口。单条命令输出
  沿用 512 Ki 字符显示限额并明确提示截断，原始内容仍在服务器。游标绑定 thread ID，向上
  翻页仍可跨越同一超长回合；原生响应过大时只缩小当前读取页，不伪造偏移或跳过条目。
- 删除 1.8.198 的额外远端冷预览读取，避免先 read 再 resume 下载重复内容；已有磁盘和内存
  预览继续保留。返回会话时，有效订阅缓存只做元数据与 writer 校验；订阅失效、断线或修订
  变化后重新读取小页。App 单纯切前后台继续保留界面和连接，不因 Activity 恢复重复下载。
  服务器已被其他客户端占用时仍只读，不能以缓存跳过占用校验。
- 新页从回合中间开始时，只有相同 turn/item 的重叠才能证明旧缓存前缀连续；后台新增内容
  超过一页而无重叠时使用新页游标，保留后续补读入口。已加载完成的命令详情可复用；进行中
  条目的摘要不能覆盖完整结果，详情读取期间的实时事件按原有缓冲机制去重回放。详情请求
  也受导航和连接代次约束，迟到结果不能进入另一个会话。
- 原生 legacy 历史返回 `thread/items/list is not supported yet` 时，仅该会话回退原有回合
  读取；不让它关闭其他会话的条目分页。未声明能力的自定义/持久连接与其他 Agent 保留旧协议；
  普通读取错误和占用错误不伪装成成功。仅有摘要缓存不代表历史丢失或模型上下文已压缩。
- 定向覆盖 57 条记录（其中单回合 54 条、含 9 MiB 输出）、跨轮游标、详情定位、磁盘往返、展开重试、后台
  缓存复用、断线补页边界以及实时输出与详情并发。真实原生 Codex 在隔离的合成会话中验证
  25 条记录分页无重复/遗漏，20 条首屏约 7 KiB。目标“安卓 Codex APP (4)”持久索引只读
  采样：最新一轮 359 条 item JSON 共 1,310,667 字节；最近 20 条原始结果 21,704 字节，
  通过本次投影后 4,069 字节（测量用元数据，不含真实所有权恢复）。这些只说明数据量变化，
  不是手机端端到端速度测量。真实目标的原生隔离副本因分支链依赖未完成本轮耗时复测，
  不据此声称实际手机耗时或固定带宽瓶颈。
- analyze、全量 1034 项 Flutter 测试通过（2 项可选回环测试未启用），relay 16 项及隔离原生
  Codex 验证通过。首轮全量测试发现旧冷预览测试仍期待重复读取，更新请求次数断言后定向复核
  与第二轮全量均通过；内容顺序、重进不重复和占用保护断言保留。
- Debug/Release 构建、保留数据覆盖安装和模拟器启动、稳定签名及内网完整下载回验通过。
  成功发布门禁 `6m59.377s`：服务器 `0.081s`、OpenCode `0.136s`、Claude `28.521s`、
  Android `5m30.315s`（analyze `5.463s`、测试 `2m02.731s`、Debug `46.445s`、Release
  `2m32.874s`）、释放 Gradle `0.578s`、模拟器 `30.399s`、索引 `1.970s`、发布 `26.039s`、
  调度 `1.338s`。首轮失败与返工保留在 `.workflow-cache/task-timings/item-tail-loading-20261109.tsv`，
  嵌套阶段不重复相加。验证结束后关闭模拟器，保留 AVD 和数据。
- `dist/Agent-1.8.199.apk` 为 `32,343,881` 字节，SHA-256 为
  `8bf705fe50ed01a0448b65a3cdc30dec814078b4fe7e7161c1f4faf551d493e9`，内网下载回验 `119ms`。
  签名证书 SHA-256 为 `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`。
  已比对 APK 内 relay 资源与本次源码的哈希一致；外网 FRP 只提供地址、不回验。不创建标签或云端 Release。

### 17.104 会话列表首屏、总数和固定标题（2026-11-09）

- 应用版本 `1.8.200+332`。三种 Agent 列表每页 10 条；原生 Codex 协商索引列表能力后避免逐会话准备历史，
  总数后台独立统计；Claude/OpenCode 在已有筛选结果中返回总量，OpenCode 补齐稳定游标分页。
- 模型目录与首屏解耦，同连接代次共享请求；返回列表 10 秒内去重后台刷新，显式刷新不受限。
  已连接服务器选择不自动查询远程版本目录。标题/总数放在手势区域外，恢复对话的转圈没有修改。
- 异步总数按查询、刷新代次、连接代次隔离；旧分页即使返回相同游标也不能覆盖新列表和总数。
  Codex 计数有页数和时间上限，失败显示未知、不把部分计数作为完整总数；并发会话变更期间并非数据库原子快照。
- OpenCode 门禁改为验证当前 Flutter 随包 bridge，修正旧测试对 input/output inclusive token 语义的断言；
  token 生产逻辑未修改。定向覆盖每页 10 条、总数独立、搜索/断线/刷新迟到结果、慢模型和固定标题手势。
- 验证：全量 Flutter `1040 passed / 2 optional skipped`，analyze、工作流回归、OpenCode 完整集成、
  Claude 49 场景及真实 CLI mock API 验证通过。原生 Codex `0.162.1` 隔离实例验证索引/普通列表一致、
  搜索/Provider 计数及不调用模型，既有 25 条历史分页和错误恢复检查继续通过。
- 成功发布门禁 `6m34.335s`：服务器 `0.077s`、OpenCode `0.136s` 命中缓存，Claude `28.784s`，
  Android `5m07.970s`（全量测试 `1m43.975s`、Debug `43.972s`、Release `2m32.181s`），
  释放 Gradle `0.580s`、模拟器 `26.114s`、索引 `3.547s`、发布 `25.800s`、调度 `1.327s`。
  之前两次主门禁分别发现可空断言 lint 和旧 bridge 固定哈希，均修正并重新通过；搜索防抖 fixture 与旧
  OpenCode token 断言的定向返工也保留在任务计时中，未跳过失败检查。任务 ID 为 `thread-list-loading-20261109`。
- `dist/Agent-1.8.200.apk` 为 `32,359,785` 字节，SHA-256 为
  `5dd2bb00833c42abc0bef739bc6faf472ce28420772735596ab721c313bb1233`；证书继续使用
  `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`。
  三种 bridge 的 APK 资源逐一与源码比对一致；模拟器竖屏显示 `v1.8.200`，检查后关闭并保留数据。
  内网完整下载回验 `120ms`；外网 FRP 只提供地址，不回验。不创建标签或云端 Release。

### 17.105 会话列表排序与显示时间一致（2026-11-10）

- 应用版本 `1.8.201+333`。Codex `thread/list` 改按 `updated_at` 降序，避免服务器的 `recency_at`
  顺序与页面 `updatedAt` 标签不一致；首屏仍只请求 10 条，后续页使用同一排序及原生游标。
- 首屏、分页重复项更新和保留旧页的刷新合并均按更新时间重排；页面也为旧磁盘缓存和实时快照统一排序。
  公共比较器与时间标签使用相同的秒/毫秒转换，相同时间保留既有顺序；不修改原始时间或缓存修订语义。
- 定向回归覆盖“刚刚”位于“一小时前”之上、缓存输入不变、刷新后换位、搜索/断线和混合时间单位，
  以及分页重复项去重重排、返回列表后台刷新。原生 Codex 隔离实例检查两条会话按更新时间分页的游标及顺序。
- 验证：定向 Flutter `261 passed / 2 optional skipped`；全量 `1043 passed / 2 optional skipped`，
  analyze、服务端兼容脚本、Claude 49 场景和真实 CLI mock API 检查通过，OpenCode 完整门禁命中缓存。
  原生 Codex `0.162.1` 在隔离数据和本地 mock 下通过更新时间分页、既有历史分页及错误恢复检查。
- 单次发布门禁 `6m41.388s`：服务端 `2.723s`、OpenCode `0.138s`、Claude `28.379s`、
  Android `5m14.626s`（全量测试 `1m44.928s`、Debug `46.011s`、Release `2m32.405s`），
  释放 Gradle `0.756s`、模拟器 `24.239s`、索引同步 `3.403s`、发布 `25.821s`、调度 `1.303s`。
  本轮无失败返工；任务计时 ID 为 `thread-list-sort-20261110`。嵌套阶段不重复相加。
- `dist/Agent-1.8.201.apk` 为 `32,360,921` 字节，SHA-256 为
  `067c825a26ac5c68710455aea79a149e0c31140cb618078a143c7cca25018279`，签名证书继续使用
  `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`。
  已核对 APK 内 relay 与源码一致；模拟器竖屏显示 `v1.8.201`，检查后关闭并保留数据。
  内网完整下载回验 `117ms`；外网 FRP 只提供地址，不回验。不创建标签或云端 Release。

### 17.106 流式输出时保持历史阅读位置（2026-11-13）

- 应用版本 `1.8.202+334`。用户向上翻看消息后，下方流式文字、命令或新消息增长时，必须保持正在阅读
  的内容在屏幕上的位置；回到底部才继续跟随最新输出。不能只断言滚动数值不变，反向布局中相同数值
  不代表相同内容位置。
- `ReadingAnchorSliverList` 记录可见行的稳定渲染对象和顶部位置，在布局阶段通过
  `scrollOffsetCorrection` 同帧校正内容增长和视口高度变化，不在绘制后 `jumpTo`，不打断用户拖动。
  大段文字增减时暂留并测量既有锚点；批量追加条目按稳定 key 保留已知坐标，回到底部时按需重建原点。
  只处理已构建的可见/缓存窗口，不下载或构建全部历史，不依赖懒列表估算的总高度。
- 消息区顶部留白放到列表外层，避免补入更早历史时原首条消息移除留白导致阅读位置偏移。
  切换会话通过 thread key 重置锚点；短会话顶部对齐、长会话首次直接到底部及历史加载覆盖层保持可用。
- 回归逐帧检查文字坐标，覆盖连续文本、单条长消息、大块增减、批量新行、拖动中更新、视口变高/变矮、
  输出结束、回到底部和切换会话；复用连续历史分页、文本选择和懒构建回归。
- 验证：定向 `44` 项通过，Flutter 全量 `1047 passed / 2 optional skipped`、analyze、Claude bridge
  与 CLI mock 检查通过；服务器脚本与 OpenCode 门禁复用有效缓存。复现用例在修复前首帧偏移 `42px`，
  修复后逐帧位置误差不超过 `0.5px`。模拟器验证正常 Release 启动与 `v1.8.202` 版本显示；
  这是受控 Widget 回归和模拟器启动检查，不代替用户真机长时间运行验收。
- 开发阶段先保留失败复现，再修复历史顶部留白、超大输出的锚点回收和批量追加后的底部原点边界；
  定向回归及 lint 均已复验。发布过程中补充批量追加 WorkScreen 回归，导致发布校验指纹改变，
  自动重跑一次全量验证和增量 Release 构建；未清理缓存、应用数据或修改签名。
- 发布门禁 `9m57.346s`：服务器/OpenCode 缓存 `0.072s/0.140s`、Claude `28.830s`、Android
  `5m28.851s`（全量测试 `1m59.265s`、Debug `49.615s`、Release `2m32.060s`）、模拟器
  `32.404s`、索引 `2.323s`、发布 `3m22.662s`（复验测试 `1m49.418s`、增量 Release `58.631s`）。
  嵌套阶段不重复相加；任务计时 ID `transcript-reading-anchor`。
- `dist/Agent-1.8.202.apk` 大小 `32,369,845` 字节，SHA-256 为
  `5bf5189e7323d6c1aa6ac97d569149e65b0c55d098a97833ee34b95f9486bee9`，证书 SHA-256 为
  `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`。内网完整下载回验通过，
  外网 FRP 按要求只提供地址；模拟器检查后关闭并保存数据，不创建版本标签或云端 Release。

### 17.107 Markdown 代码选区可见性（2026-11-14）

- 应用版本 `1.8.203+335`。代码长按后不仅要显示菜单和手柄，所选文字范围也必须有可见高亮；
  复制应保留代码文字、换行与标点，不能把 Markdown 围栏带入剪贴板。
- `WorkScreen._MarkdownMessage` 将代码 TextStyle 的背景显式设为透明，避免 Flutter 先画选区后画
  字符背景时遮住高亮；显式透明也覆盖 Markdown 默认样式合并带来的代码底色。代码块的深色底、
  边框、内边距及横向滚动仍由外层装饰和原组件负责，行内代码保留等宽字体。
- `markdown_code_selection_test.dart` 通过实际绘制像素检查围栏代码、缩进代码和行内代码的选区，
  同时验证长按复制单词、全选复制多行、取消选区后高亮消失。测试不能只检查 selectionColor 属性，
  因为属性正确仍可能被文字背景遮挡。旧实现三类像素断言均失败，透明背景修复后通过。
- Android 专项入口 `integration_test/markdown_code_selection_test.dart` 复用相同生产界面，使用设备
  字体和系统剪贴板；普通 Widget 测试使用 420×840 竖屏。发布后仍需用户真机确认厂商菜单表现。
- 验证：44 项定向 Widget 测试与 3 项 Android 专项通过；已检查 1220×2712 竖屏代码全选截图，
  高亮与手柄可见，剪贴板保留两行 C 代码。开发中修正测试字体为实心字形、设备抗锯齿产生少量同色
  像素的采样假设，保留失败记录并复验；没有为测试放宽产品行为。
- 最终 analyze、全量 Flutter `1050 passed / 2 optional skipped`、Claude bridge/CLI mock、
  Debug/Release 构建与正式 APK 启动检查通过；服务器脚本和 OpenCode 门禁复用缓存。发布门禁
  `6m42.402s`：服务器/OpenCode `0.068s/0.156s`，Claude `29.382s`，Android `4m59.807s`，
  模拟器 `29.881s`，索引 `1.570s`，部署及下载回验 `26.306s`；任务计时 ID `markdown-code-selection`。
- `dist/Agent-1.8.203.apk` 为 `32,369,837` 字节；SHA-256 为
  `cf54d102bb1f46d721fa6dfdf8748367db0e8378e299cfc2f3c5c95fd9571184`，稳定证书 SHA-256 为
  `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`。
  内网完整下载回验通过，外网 FRP 只提供地址；模拟器覆盖安装正常 Release 后保存数据关闭。

### 17.108 Codex 0.169.0 兼容与净输入统计（2026-11-15）

- 应用版本 `1.8.204+336`。默认 Codex 从 `0.153.3` 更新到 `0.169.0`，Flutter 新建配置、
  缺少版本的旧配置、远端/本机安装入口和协议版本文件保持一致。已有配置明确保存的版本及自定义
  命令保留，旧服务器通过版本选择入口升级；不替换系统 Codex，不修改用户的历史、认证或供应商配置。
- 模型目录遵循原生进程生效的供应商，避免用全局配置覆盖工作区或启动参数；保留隐藏模型和实际
  模型 ID/思考强度，补齐原生游标分页并按 ID
  去重。所有页共用一个请求超时预算、最多 20 页，重复/非法游标、供应商拒绝和连接代次变化明确失败，
  不把部分目录当完整结果或静默切换供应商。OpenCode/Claude 不接收 Codex 专用供应商字段。
- 修复后台会话收到旧回合完成/中断/失败后清除新回合运行状态的问题；前后台均核对回合 ID。
  子代理调度继续由原生 Codex 管理，App 不新增调度器或改写历史。现有 20 条首屏、96 KiB 页预算、
  折叠详情按需读取、后台返回缓存与 writer 占用保护保持原流程。
- 新版空 `item/started` 早于正文到达，原计时把消息占位误算为首字。本版排除空消息、思考和计划
  占位，等首个有效增量；模型工具调用仍按原白名单计时。实际 SSE/WebSocket fixture 首轮复现错误，
  修复后原有首字阈值通过，暂停手机读取 3 秒不计入服务端耗时，不放宽测试阈值掩盖问题。
- 从实际 `0.169.0` 二进制生成普通及实验协议 schema，对照模型目录、恢复、条目分页和中断字段。
  隔离原生回归增加供应商模型目录、跨页分支历史、运行中读取、停止后新回合及迟到停止隔离，继续
  验证旧/新子代理误标正文、HTTP 400 不重试及连续恢复；提问开关/恢复专项也使用真实新版回环服务。
  测试仅使用合成会话和本地假供应商，不访问用户会话或调用付费模型。
- 消耗统计汇总、请求卡片和对话状态条统一展示扣除缓存命中的输入；缺失或无效配对显示未知，
  汇总逐条计算且说明有效笔数。总 Token 和加权缓存率使用原始计数，持久化格式保持兼容。
  回归覆盖高缓存命中、全命中、无命中、未知/非法计数、跨记录不可相减及模型/日期筛选。
- 验证：真实 `0.169.0` 的历史 relay、提问恢复及 SSE/WebSocket 首字计时专项通过，
  16 项请求计时脚本检查、72 项净输入与版本定向测试通过；最终 analyze 无问题，Flutter 全量
  `1063 passed / 2 optional skipped`，Claude bridge/真实 CLI 回环、Debug/Release 构建、
  Release 覆盖安装启动和 PRoot 随包校验通过。新版请求计时资源与 APK 内文件逐字节一致。
  版本目录旧测试将固定版本等同于旧 fixture 的假设已修正，保留旧版本并验证新默认版本排序。
- 按用户要求暂停过测试，恢复后使用单并发及低优先级执行；保留中断、旧版本断言失败与修复后的
  记录，不将跨暂停的任务墙钟时间当作 CPU 工作时间。最终发布门禁 `11m17.441s`：服务器/OpenCode
  缓存 `0.153s/0.297s`、Claude `37.565s`、Android `9m40.120s`（全量测试 `5m09.465s`、
  Debug `1m30.632s`、Release `2m45.962s`）、模拟器 `28.381s`、索引 `2.189s`、部署回验
  `26.172s`；嵌套阶段不重复相加，任务计时 ID `codex-0169-adaptation`。
- `dist/Agent-1.8.204.apk` 为 `32,373,745` 字节，SHA-256 为
  `fca4bb48ced2d65891b9aee80740dde78f8b6139f0b0341a735e1d4fdef7ee69`，稳定证书 SHA-256 为
  `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`。
  内网完整下载回验通过，外网 FRP 只提供地址；模拟器保留数据关闭，不创建版本标签或云端 Release。

### 17.109 诊断日志内存缓冲与压缩交付（2026-11-16）

- 应用版本 `1.8.205+337`。Dart 与 Android 普通日志改为有界内存缓冲，100 KiB 原文轮转，
  后台、退出、FATAL 和日志操作边界以临时文件加原子替换保存 `.log.gz`，共保留最近 5 份。
- Android 新增 `top.asdb.agent/diagnostics` 通道同步 flush/clear/开关，修正原生读取 Flutter
  SharedPreferences 开关的前缀。任务移除在关闭连接前后都等待日志落盘，再结束后台 Flutter 引擎。
- 日志列表显示压缩大小，旧 `.log` 自动迁移；单份分享及待发送附件复用压缩字节，附件不内联正文。
  保留默认勾选最新一份、选择不发送、清空不复活和脱敏。写失败保留脏缓冲，下次操作重试；无回调
  强杀仍可能丢失内存尾部，不能以 shutdown hook 保证 Android 所有退出都能保存。
- 定向回归覆盖普通事件不写盘、UTF-8 轮转、崩溃即时保存、迁移、失败重试、并发 flush、压缩附件
  原字节上传及损坏/超限解压。Android 设备用 `integration_test/diagnostic_logging_test.dart`
  验证生产生命周期观察者、任务移除回调、真实原生 gzip 通道和分享/附件边界；空配置、不连接服务器。
- 验证：日志单元专项 18 项、Android 设备集成通过；最终 analyze 无问题，Flutter 全量
  `1073 passed / 2 optional skipped`，Claude bridge/真实 CLI 回环、Debug/Release 构建、正式包覆盖
  安装启动和 PRoot 随包校验通过。设备测试先修正缺少模型类型导入，静态检查补齐两处条件块花括号；
  失败记录保留，未跳过门禁。清空并发专项验证新记录不会被异步清理重置活动段。
- 主发布门禁 `8m44.367s`：服务器/OpenCode 缓存命中 `0.104s/0.201s`，Claude `36.573s`，
  Android `7m01.205s`（analyze `8.872s`、单并发全量测试 `3m44.509s`、Debug `21.453s`、
  Release `2m41.549s`），模拟器 `33.855s`、索引 `3.370s`、部署回验 `26.394s`；嵌套阶段不重复
  相加。任务计时 ID `diagnostic-memory-gzip`，构建期间暂停模拟器以降低资源占用。
- `dist/Agent-1.8.205.apk` 为 `32,383,369` 字节，SHA-256 为
  `e763073525c4724e3a2b014e058d811806737333b832e90205ac1ac5ce36ef03`，稳定证书 SHA-256 为
  `72722218709a6d7fd0e80b944903ae2961b4cfa8abe03586f602acdc1ea0f52a`。
  内网完整下载回验通过，外网 FRP 只提供地址；正式入口截图已检查，模拟器保留数据关闭，未创建发布标签。

### 17.110 全项目审查与异步边界修复（2026-12-12）

- 应用版本 `1.8.226+358`。更新器以任务身份约束安装回调，旧安装失败不会覆盖新下载。
- SSH 连接和探测以连接条目身份、generation 双重校验，旧超时及已移除服务器的迟到结果不会修改新连接。
- OpenCode 调度允许交互回复解除等待，修复审批、提问与主请求相互等待；完成事件去重，保留一次终态。
- Claude 历史回放统一工具调用别名，工具结果可正确归并到原调用。
- Markdown 链接解析保留多种链接语法与原始格式，复制和资源打开使用一致的链接信息。
- 通知跳转和强制接管分别校验原导航上下文，异步返回后仅在原页面仍有效时继续导航。
- SFTP 复制只清理本次成功创建的目标，独占创建失败时保留并发创建的文件或目录。
- 回归覆盖更新器、SSH、桥接调度与回放、Markdown、导航竞争和 SFTP 创建/清理边界，统一发布门禁记录在
  `.workflow-cache/audit-226-publish.log`。

### 17.111 Codex 内置模型与 CLI 版本查询网络（2026-12-23）

- `1.8.235+367`。标准 SSH 启动命令通过中继调用同一可执行文件的 `debug models --bundled`，
  写入本次进程专用的临时目录，以 `-c model_catalog_json` 约束 app-server 的模型目录和回合解析。
  握手只附带 ID，退出时删除临时目录。保留原 Provider、模型请求地址、凭据和配置文件。
- 未使用中继、探测失败或不支持该参数时，按返回的实际模型 ID 与已核对的内置目录取交集，
  只补齐缺失的档位。新建会话、恢复偏好及派发消息时根据握手与当前服务器的手动定义校验模型，
  目录异步返回后恢复匹配的档位。排队后用户删除所选自定义模型时保留待发送消息并提示。
- 隔离回环实测 CLI `0.171.0` 未内置 GPT-6.3，`0.179.0` 和 `0.180.0` 的
  `gpt-6.3-astra` 支持六个普通档位及 `persistent`。旧版弹窗提示可选版本，应用不自动升级。

### 17.112 运行中长会话的历史分页（2026-12-24）

- `1.8.236+368` 区分已读到起点的缓存和只有后台消息的片段。已安装的旧版无游标缓存
  在重进时重新取得分页位置，无需清除数据。旧版按回合翻页和新版按条目翻页均保留可用入口。
- 受控 Android 回归覆盖同一回合内两次下拉、翻页时收到新回复、阅读位置和到达第一条消息的提示。
  `thread_reconcile` 和 `thread_open` 分别记录服务端及页面可见的 `hasMore`。
  `thread_older_page` 记录每页耗时、新增行数和是否还有历史，不写入游标或正文。

### 17.113 图片预览缓存修订验证（2026-12-30）

- `1.8.237+369` 每次打开预览都向远端读取文件大小与修改时间。元数据不变才复用图片字节；
  修改时间缺失时绕过字节缓存。SFTP v3 修改时间为秒级，无法识别同一秒内大小不变的覆盖，
  用户仍可点“重新加载图片”强制读取。该内存缓存不是断网持久缓存。
- `test/ssh/remote_image_cache_test.dart` 和 `test/ssh/server_connection_manager_test.dart`
  覆盖同路径元数据变化、无时间戳和强制刷新。

### 17.114 按需查看服务器状态和宽屏思考强度滑块（2026-12-30）

- `1.8.238+370` 从最近任务页进入服务器状态。点选概览卡可切换大图指标和 1 分钟、5 分钟窗口，
  点按或横滑查看历史读数。按需采集范围见 7.4 节。测试覆盖脚本解析、延迟回包、页面生命周期及图表手势。
- 思考强度白色滑块采用标签实际档宽，去除 72dp 上限。覆盖 360dp、608dp、有无持续按钮的首尾对齐。

### 17.115 服务器进程管理和状态明细（2026-12-31）

- `1.8.239+371` 增加进程列表、详情、搜索、排序、定时刷新及信号确认。采集与操作边界见 7.4 节。
- 概览支持四图对照、CPU 和内存构成、Swap、单盘和网卡曲线、挂载点读写、TCP 状态、温度探头、
  GPU 显存与状态卡分享。测试覆盖计数器差分、设备切换、断连与过期确认、前后台调度、窄屏和分享内容。

### 17.116 服务器状态实时读数与可点击的资源入口（2026-12-31）

- `1.8.240+372` 将 CPU 核心改成六列双行卡片，图表标签显示实时读数，百分比刻度随数据范围调整。
- 新增存储、定时任务、服务、用户与组四个入口，采集边界见 7.4 节。回归覆盖窄屏六列布局、
  非选中标签更新、计数与完整数据分离、切页暂停刷新、失败服务定位、筛选和受限主机。

### 17.117 服务器状态子页保持概览采集（2026-12-31）

- `1.8.241+373` 将概览采集范围扩展到服务器状态的全部子页与页内弹窗，子页清单仍独立刷新。
  回归覆盖返回后的连续读数、前后台切换、断连与重连、退出停采以及进程确认期间的清单保护。

### 17.118 CPU 核心卡片左对齐和逐核频率（2026-12-31）

- `1.8.242+374` 在原有采样中附带逐核频率，按卡片切换两行显示方式。回归覆盖不足六列、
  末行对齐、窄屏大字、非连续核心编号、数据源回退和频率缺失。

### 17.119 Codex 重连原因与会话恢复（2027-01-01）

- `1.8.243+375` 从首次重连开始显示原因。退回列表时继续更新该会话的提示，重进时与历史合并。
  回归覆盖首次与后续重试、历史分页和完整恢复、实时输出、停止、最终失败及缓存隔离。

### 17.120 在新会话修复失效的对话上下文（2027-01-01）

- `1.8.244+376` 新增修复确认框和明确的响应丢失错误提示。原生 0.171.0 配合隔离回环服务
  验证导入时无模型请求，直接继续与重启恢复后的首个新请求都能读到文字历史，不带旧响应 ID。
  自动回归覆盖入口、跨页和延迟正文、权限和导航变化、错误脱敏、新会话身份及手动发送。

### 17.121 原会话修复和备份恢复（2027-01-01）

- `1.8.245+377` 添加原会话重新连接、解除最近一次文字压缩与旧响应的关联、恢复备份。
  保留独立新建方案。原生 0.171.0 在隔离回环服务上验证压缩和 409 失败后的原会话恢复、
  历史一致性、写锁排斥、按字节还原、手动续发和新增历史后拒绝覆盖。

## 18. 文档维护规则

根目录 `AGENTS.md` 是所有 AI 协作的固定入口。任何新会话、任务恢复、上下文压缩或摘要恢复都必须从
仓库磁盘重新完整阅读 `AGENTS.md` 和本文；涉及本地构建、测试或发布时还必须完整阅读
`docs/LOCAL_WORKFLOW.md`。不得假设此前已经读过，也不得让聊天记忆或摘要成为唯一规则来源。

以下变化必须同一任务更新本文，并在合适处标明当前实现或迁移目标：

- Flutter 入口、模块、页面、状态字段、持久化格式或 MethodChannel 变化；
- Agent 协议、缓存、后台、通知、安装、终端或文件管理落地；
- Flutter/Android/Java/Gradle/AGP/Kotlin/SDK、版本源、签名或 APK 路径变化；
- 模拟器推荐画布、自动门禁、测试文件或发布地址变化；
- 用户确认新的长期产品约束或故障处理方式。

不要把旧 Compose 页面、Kotlin 测试名、旧 Gradle task 或旧 APK 路径复制为当前事实。README 保持简短，
本文件保留边界和决策，LOCAL_WORKFLOW 保留命令和缓存细节。源码修改时用 CodeGraph 先 explore、后
sync；纯文档修改只需 git diff --check 和链接/路径检查。
