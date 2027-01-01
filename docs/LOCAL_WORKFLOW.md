# 本地高复用开发流程

本文是当前 Flutter/Android 工程的本地构建、测试、模拟器验收和 APK 发布唯一说明。它描述的是
仓库中的 `flutter_app/`，不是旧 `app/` Kotlin/Compose 工程。目标是复用依赖、构建输出、模拟器数据和
测试服务器，缩短反馈时间，同时不牺牲可重复性。

正式 Gitee 发布不信任本机成功缓存。Flutter 迁移已合并到 `main`；开发可在功能分支进行，
推送 `main` 到 GitHub 和 Gitee 只同步代码；两端仅在推送 `v<versionName>` 标签时自动构建并发布。
只有用户明确要求云端发布时才创建并推送标签，发布前必须递增 Pubspec 的版本和 build number。

每次应用修改完成后都默认交付包含本次修改的新 APK，不等待用户再次索要下载包。执行本地
`publish --reuse`、递增可见 patch 版本与 build number、沿用稳定签名、更新固定下载文件；
内网完整回验，外网 FRP 只提供地址、不回验。不能只推送源码或把未发布的本地构建当作交付完成。
只有用户明确暂缓出包时例外；纯文档更新不单独生成无功能变化的 APK，云端发布仍须明确授权。

Gitee 环境准备由 `scripts/publish-tag-release.sh` 执行，流水线只自动响应 `v` 前缀版本标签推送。
`.workflow/` 只保留 `流水线-flutter-refactor-编译.yml`。历史 `流水线-202608021802.yml` 必须从对应
分支删除，并在 Gitee Go 核对旧“构建”入口已关闭；不要对同一提交同时手动重跑和推送。
发布预检核对 `pubspec.yaml`、`v<version>` 标签与 HEAD 一致，不自动创建或移动标签。
正式发布还要求对版本标签构建可用的密文变量 `CODEX_RELEASE_TOKEN`，具备目标仓库写权限；不得在日志或聊天中提供令牌。
缺失时在环境下载前失败，编译前通过 Node 发布预检检查身份与仓库访问。构建并验签后，
`publish-gitee-artifact.cjs` 为已有标签创建非预览 Release、上传同一 `Agent-<version>.apk`，并公开下载核对
大小与 SHA-256。只有回验成功才输出 Published and verified；`dist/release-publication.json` 留存非敏感发布结果。
注册的标签流水线不创建缺失标签，也不移动已有标签。上传不再次编译，同名附件必须回验且不能覆盖。
`dist/` 暂存下载与正式 Release 同时保留。
发布回归/预检各限 120 秒，发布整体限 900 秒（API 单次 30 秒，上传/回验各 300 秒），继续受总发布预算约束。
`test-gitee-release.cjs` 仅使用 loopback 和假令牌，在云端检查幂等、失败、公开附件哈希、令牌隔离和超时。
YAML 只执行 `bash scripts/run-gitee-release.sh`，通过严格 Shell 串行调用回归与发布，失败或超时
不能继续下一阶段。入口拒绝旧 `main` 参数及 `CODEX_RELEASE_BRANCH`，避免旧平台注册项自动创建标签。
手动运行须使用已有匹配版本标签；本地缺失时限时 60 秒获取 origin 的精确标签并校验提交。
Gitee YAML 使用 `caches: []` 关闭跨构建缓存传输，避免整个 SDK/Gradle 等目录上传 HTTP 413 后
阻断 APK 产出暂存；`dist/` 构件上传保持开启。作业内磁盘缓存、预装 SDK 复用及本机缓存不受影响，
但全新 runner 不再从平台恢复这些缓存。云端回归锁定空缓存配置和发布构件配置，恢复缓存前必须验证体积上限。
Gradle 回归只依赖已跟踪的根 Wrapper JAR，不依赖本机生成的 Flutter Android Wrapper 文件。
标签与旧分支入口共用 `scripts/prepare-ci-environment.sh`，不能跳过 Flutter/Android/Gradle 环境准备。
`1.8.175+307`：隔离 home、Node 与托管 Maven 后，最多两路并行准备 Flutter SDK 和 Android→Gradle；
两路完成才运行原有仓库预检和 Flutter Android precache。共享 Linux 单调时钟的 3600 秒预算，各阶段
仍取自身上限与剩余预算的较小值；任一路失败立即返回，外层监督器清理同组子进程，不允许吞掉错误继续。
CI 的 APK 阶段临时包装生成的 Gradle launcher，向原 launcher 增加 `--profile`，正常退出/失败后恢复；
首次构建使用已验证 Flutter SDK 中的 Wrapper 模板。原生 APK 模式仍为 Release，保留 `--pub` 与全部测试。
不用 init 动态开启 profile（Gradle 建立 profiling 服务后再设置已经太晚），不修改 SDK 或上传 Build Scan。
摘要位于 `dist/build-diagnostics/release.json`，诊断双变体时另有 `debug.json`，随原 dist 构件一起保留。
日志输出 Gradle 启动、settings、配置、依赖解析、变换、任务耗时与最慢任务；只收集本轮新报告中的白名单
字段，不复制含命令/URL 的原 HTML。采集最多 8 份、每份 4 MiB；普通失败保留构建退出码，KILL 可能无报告。
摘要同时记录六类缓存目录未压缩字节数（每类最多 2 秒，null 表示不可用），供下一轮评估有界缓存。
保持 `caches: []`，没有恢复曾造成 HTTP 413 的整目录上传。不能把未压缩目录大小当作上传限制或实际传输大小。
比较基线为用户提供的 v1.8.174：全程 924 秒，Flutter SDK 123 秒，Android 64 秒，Gradle 准备 7 秒，
Release 编译约 478 秒。v1.8.175 线上全程为 817 秒，SDK 并行准备 122 秒、Release 编译约 450 秒；
两轮全程缩短 107 秒（约 11.6%），不是受控性能实验，不能全归因于并行。完整修复、缓存策略和诊断解释见
[Gitee 线上编译优化记录](GITEE_BUILD_OPTIMIZATION.md)。当前方案先保持，暂不继续优化。
Gradle 的操作计时可能重叠，不可简单求和；依赖解析同时包括本地工作，不能全部归为下载。
新增并行与诊断 fixture 同时接入 GitHub Android job（300/120 秒上限）；Gitee 仍在原预检阶段执行，
真实 profile 格式由既有离线 Gradle 调用验证；v1.8.175 线上回归、770 项 Flutter 测试、Release 构建和公开下载校验已通过。
`prepare-ci-gradle.sh` 固定 Gradle 9.1.0-all 与官方 SHA-256，国内镜像失败可回退官方，最多六次限时
续传；校验后的 ZIP 预填原 URL 对应的 Wrapper 缓存，缓存挂载根目录与已解压发行版保持不变。
CI 通过 `prepare-ci-gradle-home.sh` 创建独立的 Gradle 用户目录（准备上限 60 秒），只链接原
`GRADLE_USER_HOME` 的 `caches`/`wrapper`。用户级 init 脚本和 `gradle.properties` 不继承，原文件
不删除；隔离目录在工作区忽略的 `.workflow-cache/gradle-user-homes/` 下，不作为全局配置缓存。
发行包准备后运行 `test-ci-gradle-repositories.sh`（上限 240 秒），使用真实 Gradle、离线临时
工程验证受污染目录和隔离后的严格 included-build 插件加载，失败时立即停止后续测试及出包。
不放宽 Flutter SDK 的 `FAIL_ON_PROJECT_REPOS`，不通过 init 向 included build 注入项目仓库。
CI 通过 `CODEX_CI_MAVEN_MIRRORS=1` 为应用插件解析、子项目 buildscript 和依赖启用阿里云镜像。
`1.8.174+306`：Gitee 同时启用 `CODEX_CI_HOSTED_DEPENDENCIES=1`。`ci-dependencies.tsv` 固定
每个小组件的标签、提交、路径、原包 SHA-256 和大小；`fetch-ci-package.sh` 共用有界 Git 下载器。
`ci-deps` 原包总计 344,937,827 字节，单文件最多 40 MB；不超过用户 400 MB 依赖预算，并遵守
免费仓库 500 MB / 单文件 50 MB 限制。40 MB 分片按序合并、校验原包，不另存完整重复包。
独立不可变标签只含一个组件，与 ci-deps 分支共享 Git blob；下载单个组件不拉整个分支。
托管 CMake、Node Linux x64、Android Platform 34/35/36、Build Tools 36.0.0、Platform Tools 和
AndroidX 测试依赖小包；保留全部上游许可证/来源摘要。NDK、Flutter SDK、Gradle 与命令行工具不纳入。
后续更新必须计算所有保留版本及历史对象的容量，达到预算即停止增加，不自动改写历史。
Gitee 预装和有效缓存仍优先，自定义 Android 仓库不会被托管下载覆盖。
Node 后新增最多 420 秒的 Maven 准备阶段，取剩余环境预算；重新从校验后的 ZIP 解压并验证逐文件摘要，
将私有目录通过 `CODEX_CI_MAVEN_REPOSITORY` 传给 Gradle。仅 `runner`、`rules`、`espresso-core`
独占本地模块元数据，覆盖 Flutter 的 `1.2+` / `3.3+` 声明及插件后来追加的 Google 仓库；
传递依赖只限定归档内具体版本，其他版本仍走普通镜像，不降低应用已有依赖版本。
离线 Gradle 仓库预检用较新的错误远端版本验证动态范围没有逃逸，并确认未托管版本仍可用。
Kotlin 和 `org.ow2.asm` 只使用 Central 镜像/官方源，Flutter `io.flutter` 只使用
`$FLUTTER_STORAGE_BASE_URL/download.flutter.io`，避免从 Google Maven 查找这些依赖导致长时间超时。
Central 仓库必须保留所有 group 的解析能力：不能把它放进仅匹配 Kotlin 的 `exclusiveContent`，
该 API 同时收窄目标仓库，会把 ASM、Guava、Gson 等 AGP 传递依赖排除在 Central 镜像之外。
Kotlin/ASM 改为在其他仓库上排除，规则也覆盖插件后续追加的 Google 仓库；Flutter 专用仓库仍可独占。
私有 home 的 `init.d` 仅安装仓库审核的 `ci-flutter-repositories.init.gradle`，匹配当前 SDK 精确路径，
仅在 Settings 层为 Flutter included build 补齐插件/依赖镜像；其他 included build 和本机构建不受影响。
离线仓库预检实际解析 Kotlin、Flutter 三 ABI/embedding、Android 和 Central 依赖，并覆盖
`gradle-api:8.11.1 -> asm:9.7.1`、ASM Commons、Guava、Gson 在 included-build compileClasspath、
app buildscript 和普通依赖中的传递解析。Google 错误包及官方回退对照包用于确保 Central 镜像没有被收窄，
不能只靠官方回退通过检查。继续验证原 init 隔离与严格仓库策略；私有目录清理最多重试 5 次。
已有 Gitee JDK、匹配 Android SDK 组件与 Gradle 依赖/Wrapper 缓存继续复用；不会为了镜像配置重新下载
全部 SDK，也不恢复已导致 HTTP 413 的整目录缓存上传。
Gitee 必须设置明确超时：环境、Android SDK 与 Gradle 隔离回归上限 300/300/600 秒，发布总任务上限 5400 秒；
环境准备总预算 3600 秒，各 SDK/Gradle/引擎阶段均取自身上限与剩余预算的较小值。
其中 Node 准备上限 900 秒，复用已有 Node 18+，否则固定下载并校验 Node 22.17.0，缓存于
`~/.cache/codex/node`。其 bin 路径必须导出给 Flutter 测试；Gitee Android 镜像不保证带 Node，
缺失时不得跳过 Claude 安装集成测试或对空路径创建符号链接。
统一由 `run-ci-stage.sh` 执行，超时 TERM 后最多 30 秒 KILL，保留阶段名和非零退出码，不无限重试。
嵌套阶段使用同一受校验的工作进程组；sdkmanager/Pub 的阶段超时终止任务，不继续叠加重试，
临时网络响应错误仍可有限回退。CI 显式禁用 Gradle 常驻 daemon。
Gradle HTTP 连接/读取各限 30 秒；Debug 和 Release 的整次 Flutter 编译各限 1200 秒，
包含 Flutter 内部 Gradle 重试，重试不重置预算。到期停止整组编译进程并报告失败。
强制 KILL 无法执行退出清理；失败重跑必须使用干净 checkout，不能直接发布残留临时锁文件映射的工作区。
下载连接上限 20 秒、单次传输最多 300 秒，准备锁与 Wrapper 锁分别最多等待 300/120 秒。
对应离线 fixture 为 `scripts/test-ci-environment.sh` 与 `scripts/test-ci-gradle.sh`，正式发布前在 Gitee 执行。
GitHub 的跨平台出包由 `.github/workflows/flutter-refactor-ios.yml` 响应 `v*` 标签推送，保留手动入口；
手动运行必须选已有且与 Pubspec 匹配的版本标签，选择 main 会在预检失败，不进入编译。
两个平台都只保留各自一个自动入口，流水线不再自动创建标签，不能对同一标签同时推送和手动重跑。
GitHub 先核对触发标签、Pubspec 与远端标签提交一致，各平台 job 限时 60 分钟，发布限时 15 分钟；
附件先上传到 draft 并下载比对，再转成正式 Release，不使用 prerelease，也不覆盖已有同名附件。
Android 的 Ubuntu job 和 iOS 的 macOS job 都执行完整 analyze/test；Claude Linux SSH 安装脚本的
集成测试只在 Linux 执行，由 Android job 把关，其他 adapter、协议及 API 测试仍在两端执行。
iOS 使用 macOS 15 并显式选择 Xcode 16.4，三个平台全部成功后才发布统一 Release。
Flutter 缓存路径为挂载点时保留根目录，从 `storage.flutter-io.cn` 下载固定版本 SDK 压缩包，验证固定
SHA-256 与 revision 后在子目录复用。下载有三次限时尝试，保留断点文件；不从 GitHub 克隆 Flutter。
`FLUTTER_STORAGE_BASE_URL` 和 `PUB_HOSTED_URL` 默认使用 Flutter 中国社区镜像，允许流水线变量覆盖。
Gitee 依赖阶段启用 `CODEX_CI_PUB=1`：`prepare-ci-pub.sh` 对国内默认 Pub 源的临时网络错误
最多重试两次，再回退 `pub.dev` 两次，每次上限 300 秒。全程强制锁定依赖版本和哈希；
只临时映射公共源 URL，退出后恢复原 `pubspec.lock`。自定义源不自动回退，版本/哈希/鉴权错误直接失败。
网络错误分类先排除 `[CI]` 监督器日志，避免把每次启动的 `timeout 300s` 误当下载错误；
超时、取消和终止退出码立即返回，不对哈希/版本冲突或鉴权错误重复四次请求。
首次安装、HTTP 中断/续传、错误哈希、失败重试及旧缓存兼容由 `bash scripts/test-ci-flutter.sh` 验证，
并纳入 `scripts/test-workflow.sh`。
Android SDK 由 `scripts/prepare-ci-android.sh` 在 Gitee 入口中准备。它先探测现有 `sdkmanager`，
缺少时从 `googledownloads.cn` 下载并校验固定 Android Command-line Tools 12.0，再用国内仓库
安装所需 platform、Build Tools 和 NDK；CMake 3.22.1 单独准备，完整 SDK 缓存位于 `~/.cache/codex/android-sdk`。
platform 清单包含 API 34/35/36：应用使用 36，锁定的 `jni`/`jni_flutter` 使用 35，
`package_info_plus`/`share_plus` 使用 34。每个版本核对 `android.jar` 与 API 元数据，优先复用有效缓存
或复制 Gitee 预装，只补缺失/损坏项，不能等 AGP 在 APK 编译阶段临时下载。插件升级时复核清单，
不靠修改插件 compileSdk 或延长 1200 秒编译超时解决缺包。
默认仓库的包安装失败后，剩余尝试回退 Google 官方仓库，总计最多三次；显式设置
`CODEX_ANDROID_REPOSITORY_URL` 时保持自定义源。超时或取消立即停止，不换源重试，
SDK 总阶段 1800 秒和共享环境剩余预算继续生效，下载校验仍由 sdkmanager 执行。
应用固定 CMake 3.22.1，准备阶段检查 CMake 与随包 Ninja 可执行，并将其 bin 目录放到 PATH 首位。
优先复用完整 SDK/预装包，也探测 PATH 中匹配的 CMake 和 Ninja；系统安装仅复制对应二进制及
`share/cmake-3.22`，不复制整个 `/usr`，不改变其他版本或系统安装。国内仓库的 CMake ZIP 返回 404，
且 Gitee runner 连接 Google 超时，因此默认缺包从本仓库 Gitee 的独立 `ci-deps` 分支托管归档获取。
`fetch-ci-dependency.sh` 浅取 `refs/tags/ci-deps-cmake-3.22.1-linux-x86_64`，严格核对提交
`598abbd92d9711f953613ee51987bd5c71b23b4f` 和归档 SHA-256
`9196644852a978012caf7a4067ba1898debf6cc204c3341562771e31080d6869`。
仅复制 22,308,647 字节的官方原样 ZIP，包含随包 Ninja、模块、版权和许可证，不包含完整 SDK。
通过无凭据公共 HTTPS 获取，不读取发布令牌，不 checkout、不执行 hooks，不改变应用 Git 工作区。
浅取最多两次、每次 180 秒、低速保护 30 秒；超时/取消立即终止、不重置阶段预算。
有效 ZIP 缓存不联网，失败保留原归档和安装；哈希/版本/工具校验通过才替换对应 CMake 目录。
该分支为独立历史，不合并 main、不移动标签、不使用 LFS、不包含工作流；其 `ci-deps-*` 标签不触发版本出包。
其他 SDK 包仍走原国内仓库，不因 CMake 失败触发全仓库回退，也不依赖 GitHub 或 Google 下载。
自定义 `CODEX_ANDROID_CMAKE_URL` 必须同时提供 `CODEX_ANDROID_CMAKE_SHA256`；显式指定
`CODEX_ANDROID_REPOSITORY_URL` 时 CMake 仍完全交由该源的 sdkmanager 安装，不自动访问依赖分支。
自定义静态 URL 保留连接 20 秒、传输 180 秒、低速 30 秒、两次续传限制；HTTP 400/401/403/404 直接失败。
`test-ci-dependency.sh` 随 Android SDK 回归在云端执行，用本地 Git fixture 验证固定提交、哈希、离线缓存、
失败保留原文件和有界退出；SDK 回归同时锁定默认 Gitee 参数并确认获取失败后不继续安装。
工具缺失或 CMake 版本错误必须在编译前修复，不能仅检查 SDK 目录存在。
匹配完整版本首行，接受 `3.22.1` 和官方 Android 包的十六进制构建后缀（如
`3.22.1-g37088a8`）；其他补丁版本、预发布后缀和非零退出仍需修复，不把成功安装误判为缺包。
`scripts/test-ci-android.sh` 会隔离模拟无预装 SDK、旧命令行工具目录、损坏/缺失包、许可证和
并发缓存；本地工作流测试由 `scripts/test-workflow.sh` 一并调用。Gitee 预装目录只读时，
通过实际写入探测自动切换到独立缓存；后续 Flutter/Gradle 使用回传的可写 SDK 路径。
切换后优先保留有效缓存，并按包元数据与必要工具检查预装版本，将匹配的 platform、Build Tools、
NDK、CMake/Ninja 复制到缓存；只补装缺失或不兼容的组件。预装命令行工具经限时检查后连目录复用，
许可证复制后保持可写。复制支持 reflink、单次限时 300 秒，不链接回只读挂载、不修改原 SDK。
普通 Gitee 回归无需挂载权限即可覆盖完整/部分预装复用、错误版本拒绝和独立缓存；完整预装不联网下载。
SDK 回归使用构建已有的 JDK 17 生成保留 Unix 可执行权限的测试 ZIP，文本断言使用 grep，
无需额外安装 Python 或 ripgrep；脚本入口明确检查依赖，300 秒阶段上限保持不变。
定向修复会先确认许可证再安装单个包；默认源的 CMake 修复仅用 sdkmanager 确认许可证，随后复用
经过校验的 ZIP。回归覆盖系统工具复用、独立下载、错误哈希、不完整包、有界失败和自定义源隔离；完整缓存不触发安装。
断言失败会输出失败行号和隔离 SDK/入口日志的最后 60 行，保留原退出码并清理临时目录。
有挂载权限的 Linux 会额外自动执行真实只读挂载测试，也可显式运行：

```bash
unshare --mount --propagation private bash scripts/test-ci-android.sh --read-only-mounts
```

每次开始工作以及任何新会话、任务恢复、上下文压缩或摘要恢复后，都必须从仓库磁盘重新完整阅读根目录
`AGENTS.md` 和 `docs/ARCHITECTURE.md`；涉及构建、测试或发布时还必须完整重读本文。聊天记录、记忆和
压缩摘要不能替代这些原始文档。

用户明确要求“推送到远端并出包”或同义指令时，表示本地验收已经由用户完成。该场景跳过本地单元测试、
全量测试、analyze、本地构建和模拟器门禁，直接提交并推送，只跟踪云端流水线与 Release 结果。

## 1. 每次代码修改的固定流程

### 1.1 执行顺序

1. **定位但不改动**：运行 `git status --short --branch`；仓库有 `.codegraph/` 时先用
   `codegraph explore` 查调用链、现有测试和影响范围。此阶段不计入“开始修改到完成”的耗时。
2. **开始修改计时**：第一次写文件前用 `task-timing.sh start` 建立任务，`begin/end` 记录人工修改阶段，
   `run` 自动记录测试、构建及提交推送（示例见第 3 节）；明确本轮受影响文件、最近的定向测试和最终风险门禁。
3. **最小实现与最近测试**：同步修改源码和相邻测试，不顺带重构无关模块。优先执行：

   ```bash
   ./scripts/flutter-tool.sh dart format <相对 flutter_app/ 的本轮 Dart 文件>
   ./scripts/flutter-tool.sh test --no-pub <相对 flutter_app/ 的直接相关测试文件...>
   ```

   修改 Pubspec 后先执行一次 `./scripts/flutter-tool.sh pub get`。Shell 修改先运行
   `bash -n <修改的脚本...>`；工作流脚本还要运行 `./scripts/test-workflow.sh`。
4. **只运行一个主门禁**：应用修改的最终交付默认选择 `publish --reuse`，同时完成风险门禁和 APK 发布。
   `quick`、`check`、`full` 用于开发反馈或用户明确暂缓出包时；不要机械串行执行全部四种模式。
5. **失败就地恢复**：格式、lint 或单测失败时只修复并重跑失败的最小阶段；只有怀疑 stamp、工具链或
   产物损坏时才使用 `--force`，不得用 `flutter clean`、Gradle clean 或删除整个缓存处理普通失败。
6. **收尾与报告**：源码修改后 `codegraph sync`，再运行 `git diff --check`。报告功能结果、测试范围、
   APK 信息（如有）、从第一次写文件到最终检查的总耗时，以及工作流计时文件中的阶段耗时。
7. **提交与推送**：代码修改通过对应门禁后必须创建 Git 提交，提交信息必须使用中文；提交成功后必须
   立即将当前分支分别推送到 Gitee `origin` 和 GitHub `github`，两个远端均成功才算完成，不能只执行
   不带远端名的 `git push`。只有用户明确要求暂缓提交或推送时才例外。

### 1.2 风险与门禁

| 修改类型 | 必跑 | 主门禁 |
| --- | --- | --- |
| 纯文档 | `git diff --check`、链接/路径检查 | 不跑 Android 门禁 |
| Shell/工作流 | `bash -n`、`scripts/test-workflow.sh` | 普通脚本用 `quick`；构建/发布脚本真实跑一次 `check -> full` |
| 纯函数、局部 UI、文案 | 最近单元/Widget 测试、格式化 | `quick`；用户可见行为交付前用 `check` |
| 普通功能或跨多个 Dart 模块 | 最近测试、格式化 | `check` |
| SSH、Agent、状态恢复、持久化、依赖、Android 宿主、签名/更新 | 最近测试、格式化 | `full` |
| 要交付 APK | 上述对应测试 | 直接 `publish`；此前跑过 `check/full` 时自动复用 |

`check` 后执行 `full/publish` 时，同一源码指纹的 Debug stamp 同时作为 analyze 和全量测试已通过的
证明；后续只构建缺失的 Release APK。反向也相同。可在执行前只读查看计划：

```bash
./scripts/build-android.sh all --reuse --plan
```

### 1.3 常用入口

```bash
./scripts/dev-workflow.sh quick
./scripts/dev-workflow.sh check
./scripts/dev-workflow.sh full
./scripts/dev-workflow.sh publish
./scripts/dev-workflow.sh status
```

| 模式 | 适用场景 | 实际执行 |
| --- | --- | --- |
| `quick` | 频繁编码反馈 | 服务器脚本门禁、OpenCode bridge quick 门禁、Claude bridge 门禁、Flutter `analyze` |
| `check` | 一个功能完成 | 服务器脚本门禁、OpenCode bridge full 门禁、Claude bridge 门禁、Flutter analyze/test、Debug APK、Debug 模拟器冒烟 |
| `full` | 提交前或高风险改动 | 上述门禁、Debug/Release APK、Release 模拟器冒烟 |
| `publish` | 交付本机下载包 | `full` 的缓存结果、稳定签名校验、本机 HTTP 部署、内网下载哈希校验；外网地址只发布，不默认回验 |
| `status` | 查看环境 | Git、AVD、OpenCode 运行时、门禁 stamp 和 APK SHA-256 |

`quick` 不构建可安装 APK；需要 APK 时至少执行 `check`。`full/publish` 会复用同一输入下已经通过的
Debug 或 Release 门禁。只有明确要求从头验证或怀疑缓存时才强制重跑：

```bash
./scripts/dev-workflow.sh full --force
```

可用 `--no-emulator` 只跳过模拟器阶段；它不跳过 analyze、test 或 APK 构建。依赖下载确实需要联网
时追加 `--online`。

## 2. Flutter 构建入口

底层脚本支持：

```bash
./scripts/build-android.sh fast --reuse
./scripts/build-android.sh debug --reuse
./scripts/build-android.sh release --reuse
./scripts/build-android.sh all --force
./scripts/build-android.sh all --cache-status
./scripts/build-android.sh all --reuse --plan
```

执行顺序如下：

1. 解析 Android SDK、Flutter CLI、Gradle cache 和 Pub cache。
2. 在 `flutter_app/` 执行离线 `flutter pub get --offline`；离线缺包且 `127.0.0.1:7890` 正在监听时，
   自动切换到在线下载并设置该代理。
3. 没有同指纹 Debug/Release 成功 stamp 时，执行 `flutter analyze --no-pub` 和全量
   `flutter test --no-pub`。
4. 已有同指纹 Debug 或 Release stamp 时复用该验证结果，不重复 analyze/test。
5. 只构建当前缺失的 Debug/Release APK；`all` 不再无条件重建两种 APK。

定向格式化和测试统一通过 `scripts/flutter-tool.sh` 调用。它与 Android 门禁使用完全相同的 Flutter
探测顺序和 Pub cache，不要再硬编码 `.toolchains` 相对路径：

```bash
./scripts/flutter-tool.sh dart format lib/src/ui/example.dart
./scripts/flutter-tool.sh test --no-pub test/ui/example_test.dart
```

当前没有独立的 Kotlin `compileDebugKotlin`、`testDebugUnitTest` 或 Compose Lint 门禁；Flutter 的
`analyze` 是当前静态检查入口，文档和脚本不得把旧 Gradle task 写成当前构建步骤。

默认目录：

```text
Flutter 工程：flutter_app/
Pub cache：    ../.pub-cache（不可写时回退到 $HOME/.pub-cache）
Gradle cache： ../.gradle-cache（不可写时回退到 $HOME/.gradle）
```

Flutter CLI 的探测顺序是 `CODEX_FLUTTER_BIN`、`PATH`、仓库同级
`.toolchains/flutter-root/bin/flutter`、仓库内 `.toolchains/flutter-root/bin/flutter`，最后才回退到旧的
`.toolchains/flutter/bin/flutter`。同级目录可能由其他用户创建，若出现 Git `dubious ownership`，应优先使用
`flutter-root` 或显式设置 `CODEX_FLUTTER_BIN`，不要修改工具链目录归属。

可用环境变量覆盖：`CODEX_FLUTTER_BIN`、`PUB_CACHE`、`GRADLE_USER_HOME`、`ANDROID_HOME` 或
`ANDROID_SDK_ROOT`。Android SDK 会按 `ANDROID_HOME`、`ANDROID_SDK_ROOT`、仓库同级 `android-sdk`、
`/tmp/android-sdk`、`/var/lib/docker/volumes/android-sdk/_data` 的顺序自动发现。

## 3. 缓存和资源策略

缓存目录是被 Git 忽略的 `.workflow-cache/`。Android stamp 的指纹包含：

- `flutter_app/lib`、`flutter_app/test`、`flutter_app/android`、Pubspec 和分析配置；
- `keystore` 与相关构建脚本；
- 文件内容、路径和权限（未提交但未被忽略的相关文件也会参与）；
- Java、Flutter、Android SDK 和 Build Tools 身份；
- 门禁模式及 APK SHA-256。

所以未提交源码也会使对应阶段失效；只修改文档通常不会使 Android stamp 失效。命中缓存时不会
再次执行 Flutter、Gradle 或 APK 安装。`--cache-status` 只判断命中与否，不启动构建。

`dev-workflow.sh` 每次结束都会打印毫秒级阶段汇总，并保存：

```text
.workflow-cache/latest-workflow-timing.tsv
.workflow-cache/workflow-timings/<UTC时间>-<模式>-<PID>.tsv
```

历史记录最多保留 100 份。`orchestrationMs` 是缓存查询、状态判断和脚本调度耗时；具体 Flutter
依赖解析、analyze、测试及 Debug/Release 构建耗时会由 `build-android.sh` 单独打印。

跨越编码、评审、定向测试、门禁、打包、验签、下载回验和提交推送的任务级耗时使用
`scripts/task-timing.sh`。它只记录阶段标签、状态、UTC 时间和毫秒数，不保存被执行命令的参数或输出；
标签使用固定阶段名，不放入 URL、密钥、对话正文。失败返工会追加记录，不覆盖原失败：

```bash
task_id="mcp-collapse-$(date -u +%Y%m%dT%H%M%SZ)"
task_id="$(./scripts/task-timing.sh start "$task_id")"
edit_phase="$(./scripts/task-timing.sh begin "$task_id" 修改与评审)"
# 完成当前源码修改和评审后结束这个阶段；暂停工作前也应结束，恢复后另开阶段。
./scripts/task-timing.sh end "$task_id" "$edit_phase" 0
./scripts/task-timing.sh run "$task_id" 定向测试 -- \
  ./scripts/flutter-tool.sh test --no-pub test/ui/mcp_tool_card_test.dart
CODEX_TASK_TIMING_ID="$task_id" ./scripts/dev-workflow.sh publish --reuse
# 通过验证后，提交和两个远端推送也分别用 run 包装，保留实际退出码。
./scripts/task-timing.sh finish "$task_id"
```

记录写入 `.workflow-cache/task-timings/`，活动任务可用 `./scripts/task-timing.sh status` 查看。自动门禁的
`.workflow-cache/latest-workflow-timing.tsv` 仍是工作流分段记录。设置 `CODEX_TASK_TIMING_ID` 后，各工作流
阶段自动追加到同一任务；Android 缓存命中单列并记录实际查询耗时，不重复运行已有成功 stamp。
`run` 自动保留命令退出码，`begin/end` 用于跨工具的人工阶段；存在未结束阶段时禁止 `finish`。
`phase TASK LABEL ELAPSED_MS STATUS` 仅导入已有日志的实测数值，标为 `imported`，起止时间标为
`unknown`；没有证据的时长必须注明未测量，不填估计数或用零代替。重试分别保留，不把嵌套阶段重复相加。
任务总时长含暂停和等待，阶段可并行，因此总时长与阶段求和不同。自测使用独立临时目录，不能清理活动任务。

保持以下内容长期存在以换空间换时间：

- `../.pub-cache` 和 `../.gradle-cache`；
- Flutter 的 `.dart_tool/`、`flutter_app/build/`；
- `asdb_api34` AVD、Quick Boot 状态和 App 数据；
- 已准备的 SSH 测试账号及远端 Agent 依赖。

不要运行 `flutter clean`、`./gradlew clean`，不要删除上述缓存、AVD、App 数据或远端 Agent 来追求
“干净测试”。要绕过错误 stamp 用 `--force`；只有明确验证首次安装/数据迁移才使用
`emulator-smoke.sh --reset-data`。

`dev-workflow.sh` 会在确有构建任务时停止 AVD，并在模拟器验收前释放本轮 Gradle daemon。
构建缓存命中时跳过构建，冒烟仍按需启动设备，结束后默认关机。不要同时用 `/root/.gradle` 和共享
cache 启动两套大型 daemon。
`scripts/test-workflow.sh` 在本机有 `gnutimeout` 且默认 `timeout` 不是 GNU 版时，临时选用 GNU 版，
确保 Gradle 超时用例能回收整个测试进程组。缺少 `unzip` 时可复用 BusyBox。以上仅影响本次脚本回归。

## 4. 服务器脚本与 Agent bridge 门禁

它们验证服务器脚本及当前 Flutter 随包 bridge。OpenCode 测试和缓存指纹使用
`flutter_app/assets/opencode-bridge.cjs`，不再读取历史 Kotlin 资源；仍不能替代手机端实际验收：

```bash
./scripts/test-server.sh
./scripts/test-server.sh --force
./scripts/test-opencode.sh quick
./scripts/test-opencode.sh full
./scripts/test-claude-code.sh
```

`test-server.sh` 检查 Bash 语法和 `server/smoke-test.mjs` 的 Node 语法，不登录或修改真实服务器。
Linux 下还用 Python 3 在隔离目录验证文字压缩记录、原生写锁、备份、并发冲突和回滚。
修改原会话修复逻辑后，用 `CODEX_TEST_BIN=/absolute/path/to/codex node scripts/test-codex-thread-repair-live.cjs`
运行本地原生验证。使用临时 HOME 和回环模拟上游，覆盖正常压缩、409 失败、保留原 ID 和历史、
完整还原和再次修复后手动续发。禁止用真实用户记录试写，模拟上游恢复不代表已验证真实路由。
`test-opencode.sh` 验证本地 bridge、调度和隔离的假 OpenAI 兼容服务；需要安装固定 npm 运行时时才下载。
两类脚本都使用内容 stamp，`--force` 才无条件重跑。

`test-claude-code.sh` 检查打包 bridge/settings 语法、隔离的配置读写/测试和 CLI 协议 fixture；本机安装了 Claude 时还执行
真实 CLI 集成，可用 `CLAUDE_CODE_TEST_BIN=/absolute/path/to/claude` 指定。真实 CLI 测试使用临时
HOME/配置和 loopback Anthropic fixture，覆盖工具授权/拒绝、停止、图片、去重、重启与恢复，不读取真实
认证、不调用付费 API。没有 CLI 时会明确报告该部分跳过，不得称为真实 CLI 验证通过。该门禁在
quick/check/full/publish 中执行，当前不复用其结果缓存。新增 Claude 能力还应运行 adapter、控制器和
UI 回归；Linux fixture 不替代用户手机与已认证服务器的端到端验收。

Claude Code 首次安装改动要覆盖未装 CLI 时的只读探测、取消/确认、指定版本、可选代理、
缺 Node 的共享运行时准备、失败重试和安装后复检。默认用临时 HOME、隔离 PATH 与受控下载器；
不要为运行回归在用户服务器安装 CLI 或替用户登录。

子 Agent 模型相关的改动必须用真实 CLI 手工复核，fixture 只能证明 bridge 传了什么，不能证明 CLI
采用了它。复核方式：用独立 `CLAUDE_CONFIG_DIR` 复制当前配置，分别以「会话级指定具体模型」「会话级
跟随主模型」「未设而跟随设置页默认」三种输入各派一个子代理，再读
`$CLAUDE_CONFIG_DIR/projects/*/<session-id>/subagents/*.jsonl` 里 `message.model` 的实际取值。
子 Agent 模型在 CLI 2.1.293 上依赖 `CLAUDE_CODE_SUBAGENT_MODEL_FORCE=1`，且 settings.json 的 env
优先于进程环境变量、命令行 `--settings` 优先于 settings.json；改动前先按上述三种输入重新确认优先级，
不要依据旧版本或文档推断。复核使用的临时目录和会话文件必须删除，不得留下探针会话。

只有获得用户明确授权且服务器已有 Claude 配置时，才可单独运行
`node scripts/test-claude-code-live.cjs --live`。它使用一次性 HOME、配置目录和工作区，最多两轮
真实付费请求，测试 Opus 5.5/effort/用量、bridge 重启和续聊；拒绝工具并禁用 MCP、技能与自动更新。
该脚本不属于 quick/check/full/publish 自动门禁，不能把真实请求当作默认回归；不要输出配置中的 URL、Key、
响应正文或临时文件。真实 Provider 的上下文窗口只按返回的 usage/元数据展示，不从环境上限推断。

下载 OpenCode/npm 依赖时优先使用 `127.0.0.1:7890`。这是宿主机构建代理；将来远程服务器上的
Codex/OpenCode 安装代理必须由用户按服务器单独配置，不能把 7890 写死进 App 业务网络。

## 5. 模拟器按需启动与关闭

```bash
./scripts/android-emulator.sh start
./scripts/android-emulator.sh status
./scripts/android-emulator.sh stop
./scripts/android-emulator.sh log

./scripts/emulator-smoke.sh debug
./scripts/emulator-smoke.sh release
```

默认 AVD 为 `asdb_api34`，设备通常是 `emulator-5554`；实际序列号以 `adb devices -l` 为准。
直接运行 `emulator-smoke.sh` 或执行 `check`、`full`、`publish` 时无需提前开机。
同一缓存目录下的冒烟测试串行使用设备。默认退出时调用 `android-emulator.sh stop`，保留 AVD、
Quick Boot 和 App 数据。关机耗时计入冒烟阶段，共享 ADB 与 10888 下载服务继续运行。
如要在本轮冒烟后继续手工调试，可用 `CODEX_KEEP_EMULATOR=1 ./scripts/emulator-smoke.sh release`。
单独执行 `android-emulator.sh start` 也会保留设备。手工调试结束后执行 `./scripts/android-emulator.sh stop`。

UI 验收推荐使用约 1.5K 画布：

- 推荐竖屏：`1220x2712`；
- 后续 UI 验收只覆盖竖屏，横屏不再作为门禁；
- 推荐尺寸不是必须精确匹配的硬限制；
- 自动冒烟最低要求：短边 `1080`、长边 `2400`。可用 `CODEX_EMULATOR_MIN_SHORT_EDGE` 和
  `CODEX_EMULATOR_MIN_LONG_EDGE` 调整门禁阈值。

`android-emulator.sh` 默认用 `wm size 1220x2712` 设置逻辑画布。`emulator-smoke.sh` 会：

1. 保留 App 数据和 Keystore，按 APK SHA-256 决定是否 `adb install -r`；
2. 启动 `top.asdb.agent/.MainActivity`，等待进程稳定；
3. 采集竖屏截图、UIAutomator XML 与 logcat；
4. 核对竖屏最低画布尺寸和前台包名；
5. 检查本应用崩溃、ANR 及覆盖页面的系统错误弹窗；
6. 正常完成、命中缓存、失败或收到可处理的中断信号时默认关闭项目模拟器。测试失败保留原退出码，
   测试成功但关机失败则返回失败。用 `./scripts/android-emulator.sh status` 确认 `is stopped`。

首次启动或迁移专项才清理数据：

```bash
./scripts/emulator-smoke.sh release --reset-data
```

每次做响应式或键盘回归至少覆盖一次推荐竖屏和软键盘弹出场景，并核对截图实际 PNG 尺寸；
不要把推荐尺寸误写成“必须精确 1220x2712”。

`integration_test/remote_setup_proxy_test.dart` 在 Android 的真实软键盘下检查代理输入区的位置、
可点击性和重试提交的地址，使用内存回调模拟远程安装。

提问弹窗的设备回归：在 SDK/Gradle 缓存环境已设置后执行
`./scripts/flutter-tool.sh --no-version-check test integration_test/user_input_dialog_test.dart -d emulator-5554`。
非阻塞提问另由 `test/ui/async_question_dialog_test.dart` 覆盖折叠入口、首次弹出、关闭/跳过、历史恢复、
只读和切换会话；回答需保留主输入草稿及附件，关闭和跳过不得发起请求或停止回合。
设备入口为 `integration_test/async_question_dialog_test.dart`，覆盖自动弹出、收起后点击重开、
真实软键盘避让和跳过不发请求；同样使用内存协议 fixture，结束后覆盖安装正常 APK。
它使用真实 JSONL adapter、AppController 和 WorkScreen，但协议对端与 Profile 存储均为内存 fixture，
不登录真实 SSH、不调用模型、不消耗云端额度。测试包会替换模拟器 APK；结束后必须安装正常发布包，
保留既有 App 数据，不把测试包交付给用户。main 和功能分支推送均不触发发布，只有版本标签推送自动出包。
Flutter 3.44 的 Android Release 构建须保留 `--pub`，以按 Release 模式重新生成原生插件注册表，
剔除仅测试使用的 `integration_test`；直接沿用 Debug 注册表并使用 `--no-pub` 会编译失败。
已解析依赖仍由 Pub 的 up-to-date 检查复用，不清理缓存。
CI 的 `prepare-ci-pub.sh` 成功后恢复锁文件原内容和权限，但刷新时间戳，避免 checkout 时锁文件早于
`pubspec.yaml` 触发第二次无锁解析；失败恢复原时间戳。版本和包哈希仍由 `--enforce-lockfile` 校验。
Gitee 的 `run-gitee-release.sh` 默认只构建 Release APK，保留 analyze、全量 Flutter tests、验签和超时；
不再编未交付的 Debug APK。仅需要诊断双变体时设置 `CODEX_RELEASE_BUILD_MODE=all`；本机入口不变。
该优化不会消除首次 Release 的依赖下载/Gradle 冷启动成本，不能把旧日志整段 Debug 耗时当作确定节省量。
设备测试入口同样保留默认 Pub 步骤，以在 Release 后重新生成含测试插件的 Debug 注册表。

日志压缩设备回归运行 `./scripts/flutter-tool.sh --no-version-check test
integration_test/diagnostic_logging_test.dart -d emulator-5554`。使用临时 Dart 目录与空 Profile，验证
生产生命周期观察者、任务移除回调和真实 Android gzip 通道；原生 Debug 开关测试后恢复，不清空应用数据。
测试结束以正常 `publish --reuse` 覆盖安装正式入口，避免设备停留在 integration-test 入口。

智能标题定向回归使用 `test/app/thread_title_test.dart`、`test/agent/thread_title_test.dart` 及
`codex_global_settings_test.dart`、`opencode_agent_client_test.dart`、`claude_code_agent_client_test.dart`。
Node bridge/settings 回归验证实际协议与活动 writer 改名；均使用假凭据、临时 HOME 或 loopback，
不消耗模型额度。新会话仅首次成功发送尝试一次，失败原名保留；旧会话、纯附件和手动标题不得被改写。
该能力需要可用的 Provider API key，不以真实 OAuth/CLI 登录测试代替离线门禁；一次标题请求可能产生 token 费用。

请求统计定向回归使用 `test/app/request_usage_controller_test.dart`、
`test/persistence/request_usage_store_test.dart`、`test/ui/usage_history_screen_test.dart`，并运行
`test/app/resume_lifecycle_test.dart`、`test/ui/work_screen_layout_test.dart`、
`test/ui/thread_list_and_lifecycle_test.dart` 与 `test/agent/open_code_bootstrap_test.dart` 验证生产接线。
均用合成用量/本地存储，不读取用户日志或调用付费模型。检查重复通知/历史重放不多计、后台隔离、
处理中显示/完成隐藏、整块点击和离线设置入口；四种自然日筛选、确认清空与重启防重放必须覆盖。
未知首字/单次耗时显示 `—`，不得把整轮计时填入；处理中指标必须精确绑定当前 turn，不得显示上一轮缓存。
持久化/Agent 修改由最终 `publish --reuse`
覆盖 `full` 风险门禁并发布新 APK；默认递增版本、更新固定下载包，不自动创建云端发布标签。
服务端计时由 `scripts/test-codex-request-metrics.cjs` 随服务器脚本门禁验证，涵盖延迟遥测、
多请求/工具间隔、WebSocket 预热、重试、重放和缺失时间戳；手机接收时钟不得作为计时来源。
需要原生内核验证时，显式运行
`CODEX_TEST_BIN=/absolute/path/to/codex node scripts/test-codex-request-metrics-live.cjs [--ws]`：
该入口只连接隔离回环假 API，分别验证 SSE/WebSocket 和客户端暂停读取，不使用真实凭据或计费接口。
布局回归同时检查四项同一行、窄屏/大字体无溢出、Token 明细及汇总统一 `k/M/G` 缩写。
`CODEX_TEST_BIN=/absolute/path/to/codex ./scripts/flutter-tool.sh test --no-pub test/agent/codex_agent_client_test.dart`
还会运行两项可选回环用例：使用客户端 `connect` 真正生成的启动命令（包括带引号的可执行文件路径），
验证 SSE/WebSocket 首字、总耗时以及暂停读取三秒；不再仅绕过启动判定直接运行计时脚本。
模型筛选、全部日期及加权缓存命中率由 `test/ui/usage_history_screen_test.dart` 和
`test/app/request_usage_controller_test.dart` 覆盖，包含空数据、缺失计数、零输入和无效缓存计数。
设备入口 `integration_test/request_usage_workflow_test.dart` 使用内存记录，验证单行处理时间、
点击指标进入统计页、模型筛选与命中率，保留截图窗口；完成后主发布门禁覆盖安装正常 Release。

多消息队列的定向回归使用 `test/app/message_queue_test.dart` 和 `test/ui/message_queue_ui_test.dart`。
设备入口为 `integration_test/message_queue_workflow_test.dart`，通过相同 Flutter 命令在模拟器执行，
验证多条队列、编辑弹窗和 Android 真实软键盘避让；Host/Agent 使用内存对端，不上传到真实服务器、
不消耗模型额度。附件选择/排队应为零上传，真正派发才上传，部分失败后成功文件不重传。
空闲立即发送不显示临时队列；上传及发送确认期间按钮应持续旋转且禁用，包含先收到 `turn/started`
但 RPC 尚未返回的情况。此时可编辑下一条草稿，确认后才能再发送；失败应恢复按钮与原内容且不覆盖新草稿。
设备测试结束仍须保留数据覆盖安装正常 Release，不将测试包交付。

更新弹窗布局设备回归使用 `integration_test/app_update_dialog_layout_test.dart`，通过相同命令执行。
它复用生产弹窗和内存下载/安装对端，验证普通字体和 2 倍字体的紧凑两行双列、长日志滚动及安装操作；
不访问线上 Release、不下载真实 APK 或打开系统安装器。结束后覆盖安装正常 Release，保留 App 数据。

普通 Agent 模式的真实 Codex 工具路由回归使用已安装二进制，不下载/升级、不读取真实认证：

```bash
CODEX_USER_INPUT_TEST_BIN=/absolute/path/to/codex node scripts/test-codex-user-input.cjs
```

脚本以临时 HOME 和本地 Responses 服务测试开关关闭、新建开启和恢复开启，并对比开发提示的显示/关闭。设备测试先使用
同一命令追加 `--serve`，读取输出端口，执行 `adb -s emulator-5554 reverse tcp:<port> tcp:<port>`，再运行
`./scripts/flutter-tool.sh --no-version-check test integration_test/codex_default_question_test.dart --dart-define=CODEX_QUESTION_WS_PORT=<port> -d emulator-5554`。
必须设置正确的 `ANDROID_HOME` / `ANDROID_SDK_ROOT` 和共享 `GRADLE_USER_HOME`；结束后终止本轮 fixture、
移除本轮 adb reverse 并覆盖安装正常 Release 包。fixture 最长运行 15 分钟，仅绑定 loopback。

子 Agent 专项使用 `test/agent/sub_agent_protocol_lifecycle_test.dart`、
`test/agent/sub_agent_live_replay_test.dart`、`test/ui/sub_agent_workflow_test.dart`，以及控制器的导航/恢复测试。
设备入口为 `integration_test/sub_agent_workflow_test.dart`，复用生产 JSONL adapter/controller，协议对端是
受控模拟数据；完成后仍须覆盖安装正常 Release。已捕获的真实协作事件使用归一化 ID 的 fixture 回放，
不含 API 地址或凭据。

子 Agent 详情现在只读：设备测试验证底部无输入/停止/模型/审批入口、名称和身份图标、父向消息仅作记录，
以及子历史排除父回合、返回重进和多层导航。子页使用 `thread/read` + 有界分页，不能用直接恢复子线程替代读取。

跨端主会话占用回归使用 `test/ui/thread_ownership_workflow_test.dart` 及
`integration_test/thread_ownership_workflow_test.dart`。覆盖手机与 VS Code/另一手机使用的同一原生 writer
冲突协议、只读读取、历史失败仍锁定、重试解锁和草稿恢复。设备对端为受控 JSONL，不消耗模型额度；
真正的 writer 互斥通过两个独立 Codex app-server 共享临时 HOME 验证，不能用普通 active 状态伪造占用。
默认回归不得为了释放占用终止用户的 app-server、调用 interrupt 或清理会话文件；产品中的“强制接管”是
单独的破坏性用户操作，仅允许在二次确认后按当前 SSH 用户匹配 Codex app-server，且必须验证脚本完成标记，
不能声称只终止某一个线程。返回列表不保证立即释放 writer。

只有用户授权真实 API 消耗后才运行：

```bash
CODEX_SUBAGENT_TEST_BIN=/absolute/path/to/codex \
CODEX_SUBAGENT_CONFIG_DIR=/path/to/existing/codex-home \
node scripts/test-codex-subagents-live.cjs --live
```

追加 `--interrupt` 验证子任务停止与继续、父任务独立性，以及测试 app-server 重启后的历史恢复。
追加 `--history` 只创建一个带上下文的子任务，在四分钟上限内验证重启前后只读历史；同样需要真实 API 授权。
已有脱敏样本足以回归解析时应优先回放 `subagent_child_history_live.json`，避免重复消耗模型额度。
脚本使用独立私有目录、低思考强度和短任务，最长 8 分钟，不修改原用户配置，不读取或操作用户现有会话。
只复制 Provider 配置和认证到临时目录，禁止把 URL/Key 加进命令参数或测试 APK。测试结束销毁临时目录，
只在 `.workflow-cache/subagent-live-*.json` 留存脱敏的测试事件与可用 token 统计；该统计不等于账单金额。

模型 API 传输配置的离线对照（已安装 Codex `0.154.0`，不调用真实模型）：

```bash
CODEX_PROVIDER_TRANSPORT_TEST_BIN=/absolute/path/to/codex \
node scripts/test-codex-provider-transport.cjs
```

脚本隔离 HOME/认证，验证内置 Provider、旧 feature 开关、被拒绝的内置 Provider 覆盖和自定义 Provider
的 HTTP-only 路径。真实接口探测不能只看 HTTP 200 或 WebSocket 握手，必须确认完整响应；失败重试
会消耗模型额度，优先使用本地 fixture。已知诊断与未解决的服务端边界见 `PROVIDER_TRANSPORT_VALIDATION.md`。

## 6. SSH 测试主机

Codex 默认版本升级时先将匹配版本安装到仓库忽略的独立测试目录，生成包含 `--experimental` 的
app-server schema；不要升级正在使用的系统 Codex 或操作用户会话。使用该二进制运行
`CODEX_TEST_BIN=/absolute/path/to/codex node scripts/test-codex-history-relay-live.cjs`，覆盖历史兼容、
分支分页、供应商模型目录、停止后继续及迟到停止；提问与 writer 占用另用本节相关原生入口验证。
子 Agent 派工专项使用同一 `CODEX_TEST_BIN` 运行 `node scripts/test-codex-subagent-relay.cjs`。
它在临时 HOME 启动父、子 Agent，通过回环模拟供应商核对模型实际收到的中文任务正文。
Flutter 模型分页回归覆盖隐藏模型、供应商、游标异常、分页上限、断线和失败不发布部分结果；
事件 reducer 回归同时覆盖前台及后台旧回合通知隔离。默认版本变更保留已有 Profile 的明确版本选择。

修改 Codex 模型目录时，运行 `node scripts/test-codex-history-relay.cjs` 验证目录权限、握手及清理，
再用隔离的 CLI 与回环供应商对照 `debug models --bundled`、`model/list` 和实际请求的模型 ID。
修改版本网络或模型选择界面时，可在已启动的项目模拟器上运行
`./scripts/flutter-tool.sh test integration_test/version_network_test.dart -d emulator-5554`。
该测试使用内存配置和模拟列表，验证真实键盘、临时代理、Ultra 及手动添加模型，无需连接用户服务器。

历史恢复专项：`test/app/resumed_timeline_reconciliation_test.dart`、
`test/app/older_timeline_merge_test.dart` 和 `test/app/resume_lifecycle_test.dart` 覆盖有界页重叠、
回退、重复分页顺序、自动补读一页、失败重试及快速重进的迟到结果；
`integration_test/history_reopen_workflow_test.dart` 使用生产 JSONL adapter/controller/WorkScreen
与受控分页对端验证旧回答不会被最新提问覆盖。运行中长回合先收到 49 条后台消息，打开后连续
下拉两次，翻页期间新增一条回复。核对 61 条记录的顺序、阅读位置和到顶提示。测试不调用真实模型或操作用户会话。
终端专项 `integration_test/terminal_selection_test.dart` 使用受控 PTY、真实 Android 软键盘和剪贴板，
验证长按、跨行手柄拖动、显式复制及取消后继续输入；与历史专项可通过
`integration_test/terminal_and_history_test.dart` 一次设备构建执行。测试结束须覆盖安装正常 Release，
不能将测试包交付为正式安装包。

缓存专项：`test/persistence/thread_snapshot_store_test.dart` 验证压缩加密、限额、损坏及删除竞态；
`test/app/resume_lifecycle_test.dart` 验证快速重进、磁盘预览与网络响应竞争、只读及连接失效。
同一恢复测试还覆盖无缓存时的远端只读首屏、恢复完成前输入锁定、占用与迟到预览隔离。
图片专项：`test/ssh/remote_image_cache_test.dart` 覆盖最近 20 张淘汰、64 MiB 字节预算（小限额 fixture）、
跨服务器/连接代隔离、共享下载进度、刷新竞态、失败重试与清理；`server_connection_manager_test.dart`
验证真实缓存入口的刷新与身份失效，`work_screen_layout_test.dart` 验证刷新按钮和预览交互。
`integration_test/thread_snapshot_store_test.dart` 在 Android 使用真实安全存储插件和缓存目录，
以 140 条合成历史做跨实例读写；结束仅删除该测试作用域，再按发布流程覆盖安装正常 APK。
原生 Codex 无模型消耗回归可运行
`CODEX_CACHED_RESUME_TEST_BIN=/absolute/path/to/codex node scripts/test-codex-cached-resume.cjs`，
它用临时 HOME 验证 `excludeTurns` 响应大小和另一 app-server 的 writer 冲突，不读取真实认证。

长期测试主机只准备一次：

```bash
./scripts/reusable-test-host.sh prepare
./scripts/reusable-test-host.sh status
```

默认用户 `codexemu`、工作目录 `/home/codexemu/workspace`，模拟器访问宿主机使用 `10.0.2.2:22`。
 profile、指纹、工作目录和远端依赖应保留，以便后续 APK 更新后继续测试。需要改账号或密码时用
`CODEX_TEST_HOST_USER`、`CODEX_TEST_HOST_PASSWORD` 覆盖并重新执行 `prepare`。

当前 Flutter 版只实现 SSH 主机连接；不要把测试主机已安装的 Codex/OpenCode 误当作 App 已接入。
真实 Agent 回归必须明确授权，避免删除用户会话、工作目录或登录状态。

后台驻留专项回归应验证“回到前台之前”已经恢复，而不是只看打开 App 后的状态：连接服务器后将
Activity 放到 Home，记录当前 PID 和 `dumpsys activity services` 中的
`ConnectionForegroundService`，再用 `adb shell am kill top.asdb.agent` 模拟系统回收（不要用
`am force-stop`，后者按 Android 规则会阻止粘性 Service 重启）。Service 重建后应在日志中先看到
`service_start`、`sticky_service_restored_flutter_engine`、`background_restore_requested`，随后看到
`SSH reconnect_success`；整个过程 Launcher 保持前台即可。用户主动断开后应看到 Service 停止且不再重连。

## 7. APK 发布和验签

产物路径：

```text
Debug:   flutter_app/build/app/outputs/flutter-apk/app-debug.apk
Release: flutter_app/build/app/outputs/flutter-apk/app-release.apk
```

原生库打包契约：

- `flutter_app/android/app/build.gradle.kts` 必须保持
  `packaging.jniLibs.useLegacyPackaging = true`，从而设置 `extractNativeLibs=true`；
- Flutter 和 App 的 `.so` 在 APK 中压缩，Android 安装时再解压到 `nativeLibraryDir`。因此当前 Release
  APK 约 29 MB、未压缩内容约 66 MB 是正常结果，不应用旧版约 64 MB 的 APK 文件大小判断漏包；
- 该模式会略微增加 Release 打包和安装耗时，但减少下载与传输体积，并且是从 `nativeLibraryDir` 执行
  PRoot 的前提；
- APK 继续交付 `armeabi-v7a`、`arm64-v8a`、`x86_64` 三种 Flutter ABI；仅 PRoot 本机 Linux 运行时只
  提供 `arm64-v8a`。发布前用 `scripts/test-local-linux-runtime.sh <release-apk>` 校验 PRoot 文件和
  `extractNativeLibs`，不得为追求构建速度改回未压缩 native library。

本机发布：

```bash
./scripts/publish-local-apk.sh
./scripts/publish-local-apk.sh --force
```

脚本读取 `flutter_app/pubspec.yaml` 的版本，使用
`keystore/codex-remote-stable.keystore` 验签，复制到 `/var/www/html/codex.apk`（同时保留
`agent.apk` 兼容别名），然后用独立的 Node HTTP(S) 下载器直接连接（不经过环境代理）校验内网地址：

```text
内网：http://192.168.8.107/codex.apk
外网：http://frp.asdb.top:18080/codex.apk
```

内网地址返回的 SHA-256 必须与 Release APK 相同。外网地址是同一份本机文件的 FRP 映射，仍须随发布报告
提供，但按当前约束不作为本地出包门禁，默认不发起外网下载；报告应明确外网未回验。需要单独检查外网时，
显式设置 `CODEX_LOCAL_VERIFY_URLS`（或兼容的 `CODEX_LOCAL_VERIFY_URL`）覆盖默认地址列表。

若显式启用外网回验，下载器先完整下载，默认 30 秒超时；仅临时网络错误或连接中断才改用最多 4 个并行
Range 分段。
分段探测及每段必须返回准确的 `206`、范围、总大小和一致的强 ETag（若服务端提供）；最终拼接后仍核对
整包大小、SHA-256、包名、版本和稳定证书。错误哈希、错误范围、鉴权失败或不支持 Range 会直接失败。
Range 阶段默认共用 300 秒总时限，每段最多重试一次；不会按每段重置总时限。超时配置
`CODEX_LOCAL_VERIFY_TIMEOUT` / `CODEX_LOCAL_RANGE_TIMEOUT` 的单位是秒，单项上限 900；
`CODEX_LOCAL_RANGE_FALLBACK=0` 可关闭分段恢复。下载器输出模式及实际耗时，失败不留下未校验的输出文件。
下载失败后的重试使用 `publish --reuse`，保留已验证 APK 和失败计时，不重新编译。下载器本地 HTTP
fixture 随 `scripts/test-workflow.sh` 检查中断、超时、坏段、错误响应和取消，不依赖外网。

稳定签名契约：

- Debug/Release 共用 `keystore/codex-remote-stable.keystore`；
- 不删除、重生成、替换 keystore 或 alias；
- 每次交付包含代码修改的新 APK，都必须将 `flutter_app/pubspec.yaml` 的可见语义版本至少递增一个
  patch 版本，并同时增加 build number；不得只增加 build number，导致安装后页面版本文字不变；
- 覆盖安装失败先检查 applicationId、build number 和证书，不得通过换签名或卸载数据解决。

## 8. 手工回归最小集

当前 Flutter 功能的最低回归范围：

| 场景 | 预期 |
| --- | --- |
| 空配置冷启动 | 进入服务器列表，无异常白框或崩溃 |
| 原会话修复 | 空闲主会话打开修复选项。重新连接不改磁盘，原地修复和恢复备份要求确认。检查草稿、消息、附件引用及会话 ID 不变；有其他活动任务、待审批、写锁、历史变化或格式不匹配时拒绝写入。无自动重发，切走不跳回，新增历史后不能恢复旧备份。 |
| Codex 重连 | 用回环模拟上游返回 HTTP 503 或提前断流，首次重试即显示进度及原因。退回列表再进入只显示当前回合最新一次重试。恢复输出和手动停止清除提示，最终失败后重进仍显示一条错误。 |
| 新建对话恢复 | 用合成的 `previous_response_not_found` 失败回合检查错误下的快捷入口。普通 502 从右上角菜单进入。选择新建对话恢复，取消保持原状，确认后同目录独立新建，首条新消息发送前没有模型请求。原对话和草稿保留，新会话预填失败提问，检查旧附件、受限正文和工具输出未导入。 |
| 服务器状态连续采样 | 在存储、进程等子页停留 16 秒后返回，检查概览有期间的 CPU、内存、磁盘和网络读数。子页切后台、断连或退出状态页时停止概览采集，回前台或重连后重新采样。 |
| CPU 核心卡片 | 双核与多行末尾均从第一列排起。能读到频率时上行显示 GHz、下行显示编号和占用率。没有频率时上行编号、下行占用率。 |
| CLI 版本查询 | 已连接服务器默认直连。可切换服务器代理或手机直连，临时代理不写回，键盘不遮挡查询按钮。切换服务器或网络后旧结果不能覆盖新请求。 |
| Codex 内置与手动模型 | 默认列表不混入上游额外模型。同 ID 的手动覆盖保留内置档位。手动新增的其他 ID 仅在保存后出现，删除后消失。 |
| 思考强度和持续模式 | 在会话与设置页拖动白色滑块，确认连续跟手、松手吸附、从条外或普通标签上起拖不换档。Ultra 文字居中。支持持续的 Codex 模型右侧单独显示 ∞，点按后合成深紫条，气泡在条内往返，∞ 保持固定，再点退出。 |
| 持续回合计时 | 耗时和 Token 之间的 ∞ 有一段淡紫高光沿双环移动，图标位置固定。切换下一条的档位不改变当前标记，回合结束标记消失，系统停用动画时显示静态 ∞。 |
| MCP 调用 | 单条、分组标题与展开子项均显示四个空心圈，仅左下和右上相连。展开仍可查看文本或截图。 |
| 命令三层折叠 | 一级为圆角描边卡片，点标题、右侧箭头或中间空白均可展开和收起。组标题和运行中的单条命令从左到右播放流光，结束时组标题恢复「运行了命令」，结果在单条显示。读取、搜索和列目录的图标和摘要在历史恢复后可见，编辑行用铅笔。展开单条才加载 Shell 输出，窄屏省略长命令，实时更新保持当前展开选择。 |
| Debug 日志保留与附件 | 普通事件先写有界内存；后台/退出/异常/日志按钮触发 gzip 保存。Flutter/Android 磁盘合计最近 5 份，每份原文 1 MiB、压缩包上限 1025 KiB；列表显示压缩大小，旧文件自动迁移。添加崩溃 / Debug 日志默认只勾选最新一份，确认只加入压缩文件草稿、发送时上传原字节；系统分享默认不选。强杀无回调时内存尾部可能丢失 |
| 首页推广入口 | 紧凑框显示 ai2api.vip 并由系统浏览器打开；窄屏或大字体改为图标，Agent 标题完整；版本长短、检查中和有更新状态切换不改变按钮位置，无溢出 |
| 更新弹窗布局与手动下载 | 提醒和下载分成紧凑两行双列，不因窄屏变成四行按钮；长日志独立滚动，大字体操作完整可点。弹窗打开、下载中和失败时均可经浏览器手动下载对应版本 APK；不创建或取消应用内任务，浏览器失败可重试 |
| 多消息队列 | Codex/OpenCode/Claude Code 运行中可连续发送文字或图片/文件，按序等待明确回合完成；可删除、三点编辑、引导立即发送；编辑不覆盖主草稿，切换服务器/Agent/会话不串队列 |
| 历史消息编辑 | 空闲 Codex 主会话上翻至带图的早期用户消息，点铅笔仅编辑文字，取消保留对话。发送后核对原图顺序、旧回复及后续回合移除、重进一致。原图缺失时不回退，回退后重发失败时保留图文供重试。原生隔离验证使用 `scripts/test-codex-history-relay-live.cjs`。 |
| 发送按钮 | 有正文或附件时为发送，只有运行且输入为空才为停止；上传/发送确认期间为禁用的旋转刷新图标，空闲立即发送不闪入队列；确认/失败恢复，停止确认仍保留，Composer 上方不再出现后台 Agent 数量框 |
| 附件延迟上传 | 添加/编辑/入队不执行 SFTP；空闲发送、队列轮到或引导才上传，删除未发送项不上传；上传失败保留正文/附件，部分成功文件重试不重传，上传/确认中只可编辑下一条草稿与附件，不可重复发送 |
| 历史压缩状态 | 官方历史条目仅有 id/type 时显示历史已完成，不继承父回合运行状态；连续重进不制造新压缩提示，真正的实时开始/完成仍正确显示 |
| 请求统计 | 仅处理中显示最近单次请求的单行图标/数值，指标靠右；普通字号行高 24dp、前隔 4dp、到输入框边框 7dp；大字体不裁切、时间不换行。整块点击及离线设置进入同页，日期/模型筛选、总命中率与确认清空正确；历史恢复不多计、不串服务器/Agent/会话，未上报指标显示 — |
| OpenCode 安装 | `open_code_bootstrap_test.dart` 使用真实 Node 和随包桥接执行完整脚本，npm 由离线 fixture 供包；Base64 超过 128 KiB 仍可安装，SHA/语法校验失败保留旧版本，安装成功后探测版本/桥接哈希正确。不要为本地验证重装固定 OpenCode 或共享运行时 |
| 队列恢复边界 | 最终答案文本不提前发送下一条；停止、失败、断线后队列暂停待确认，迟到 RPC 不复活已完成回合；队列仅在当前进程内保留，不承诺杀进程恢复 |
| 新建/编辑/删除 Profile | 默认用户 `root`；校验地址/端口；删除只删本地配置 |
| 密码/私钥连接 | 指纹首次确认；变化时显示旧/新指纹；取消保留旧值；确认替换后重连；失败不影响其他服务器 |
| 多服务器 | A、B 可同时保持独立连接，切换不串状态 |
| 会话列表分页与总数 | 三种 Agent 每页请求 10 条，总数按当前搜索独立显示，未知显示 —；慢模型不阻塞首屏。搜索/刷新/断线后迟到计数和旧分页不得覆盖新结果，同游标也要核对刷新代次 |
| 列表下拉与返回 | “最近任务/搜索结果”和数量固定，只有列表参与下拉；同 lane 10 秒内返回复用列表，显式刷新仍请求服务器。版本目录仅在版本弹窗按需查询，恢复对话转圈保留 |
| 会话打开 | 列表刷新期间可打开已显示的会话；重复点击去重，快速切换只显示最后目标，旧列表加载不解锁正在恢复的输入框；首屏只取最近完整回合，旧历史游标可连续下拉 |
| 会话内下拉 | 在运行中的长会话顶部下拉，出现“松开加载更多”后松手。能连续翻到第一条，阅读位置稳定，实时回复不重复或丢失。再次下拉显示“暂无更早消息”。退出重进后仍可继续翻页 |
| 会话缓存 | 快速重进共享在途恢复；同代有效订阅以小型 metadata 请求校验 writer 后使用内存历史；冷启动压缩加密预览保持输入锁定；过期、损坏、断线、占用、Provider/身份变化和子会话不能误用授权 |
| 冷会话首屏 | Codex 无可见缓存时只读加载最近一轮，额外等待最多 2 秒；先显示内容但不提前解锁输入；失败回退正式恢复，切换或断线后旧预览不能串页 |
| 图片预览缓存 | 最近 20 张、原始字节最多 64 MiB；每次预览前校验远端大小和修改时间，同路径覆盖后更新，缺少修改时间时重新读取；“重新加载图片”强制获取；不同服务器同路径隔离，断线/退出清理；长按保存与加载进度保持可用 |
| 连接遮罩 | 连接/指纹阶段半透明阻塞；连接弹窗只有圆环和下方“取消连接”按钮，无服务器名或状态文字；取消可退出，完成后直接进入占位会话页 |
| 返回和竖屏适配 | 页面动画可用；目标竖屏、大字体无溢出；IME 不遮挡表单 |
| 文件管理导航 | 系统返回逐层向上，连按不重复请求，根目录停留；刷新右侧白色 × 须确认才退出，取消保持原目录和 SSH 连接 |
| 终端关闭 | 右上白色 × 须确认才结束当前终端；取消保留终端，隐藏或系统返回后可重新进入原 shell |
| Codex 回合分叉 | 滚动到旧页，从已完成回合左下的双箭头创建新对话；确认仅继承截至该轮的历史，分支可继续发送，原对话保留后续消息。窄屏右侧长消息不得侵占左侧按钮区域 |
| 分支编号与复制 | 原对话不改名；新分支从 `(1)` 起避开已有编号，重新打开仍保留名字。复制与分叉靠左，与紧邻的下一条用户消息同排且不重叠；两者均操作上一轮。遇到其他条目仍独立显示。复制保留原文空行、链接、列表、代码围栏与缩进；切换对话后旧请求不得覆盖剪贴板 |
| 进程重建 | 加密 Profile 可恢复；断线状态不伪装成已连接 |

Agent、会话、后台通知、终端、文件管理等产品回归必须等对应 Flutter 模块落地后补 integration
测试；在此之前只能把旧 `app/` 或服务器 smoke test 当作历史参考。

## 9. 故障定位

```bash
./scripts/dev-workflow.sh status
./scripts/android-emulator.sh log
sed -n '1,120p' .workflow-cache/emulator/latest-logcat.txt
cat .workflow-cache/emulator/latest-smoke.txt
```

处理顺序：先看对应阶段的 stamp 和输入哈希，再用该阶段 `--force` 重跑；不要一开始删除全部缓存。
Flutter 依赖错误先检查 `PUB_CACHE` 和 7890 代理，APK 安装错误检查稳定证书和 build number，模拟器
问题检查 `adb devices -l`、服务状态和竖屏截图。

会话列表启动时优先显示本地持久化的有界快照，远端 `thread/list` 在后台刷新；会话打开时优先显示内存或
加密磁盘快照，连接恢复和历史加载分离。Codex 只对已有游标或已确认起点的内存快照尝试元数据校验。
只有后台通知的片段、无游标且未确认起点的旧快照、Provider 或更新时间变化以及校验失败时重新获取最近一页。
排查翻页时对照 `thread_reconcile` 的服务端 `hasMore` 和 `thread_open` 的可见 `hasMore`，
再看 `thread_older_page` 的耗时、新增行数和下一页状态。手动下拉遇到空页或重叠页最多连读四页，
自动补读只查一页。列表刷新不会覆盖正在恢复的对话状态。
三种 Agent 列表每页请求 10 条，滚动接近底部或点击“加载更多”才取下一页。支持本版 relay 的原生
Codex 使用索引列表，服务端后台按相同筛选统计总数；失败显示未知，不能把已加载条数当总数。
模型目录和总数不阻塞列表显示，`thread_count` 计时单独记录。定向检查
`test/agent/codex_agent_client_test.dart` 与 `test/ui/thread_list_and_lifecycle_test.dart`，覆盖搜索/Provider/
游标保留、短页及过滤空页仍可继续、在途去重、失败重试和终页按钮消失；不把当前加载数量当作全量总数。
外部 writer 的快照读取完成后不立即重复请求，仍按 2 秒定时刷新；
`test/app/resume_lifecycle_test.dart` 验证首轮等待、周期继续以及离开后取消。

连接/列表/长会话耗时通过 Debug 日志中的 `Performance timing` 与 AgentTransport 的 `timing`
定位。每阶段先记录 `status=started`，结束记录同一 `operation` 的状态与 `elapsedMs`；并发及嵌套
阶段不相加。保留 `profile/agent/thread/generation` 与数量，不记录命令、配置或响应正文。
计时是客户端观察到的操作等待，不改变首字等服务端请求计时。定向回归包含
`test/platform/diagnostic_timing_test.dart`、`test/agent/client_startup_timing_test.dart`、
`test/agent/codex_agent_client_test.dart` 及
`test/app/resume_lifecycle_test.dart`；
使用受控异步对端验证卡点、失败/超时、过期和 Debug 关闭，不登录用户服务器。

流式输出的滚动回归见 `test/ui/reading_anchor_sliver_test.dart` 和
`test/ui/work_screen_layout_test.dart`。向上阅读时逐帧核对可见文字的屏幕坐标，不能用滚动数值不变代替；
覆盖大块输出、追加条目、拖动、完成态、视口高度变化、返回底部和切换会话，同时保持历史分页与懒加载。

代码选择回归见 `test/ui/markdown_code_selection_test.dart`：通过绘制像素验证选区底色未被代码背景
遮住，并验证单词与多行复制。Android 专项 `integration_test/markdown_code_selection_test.dart`
使用相同生产界面、设备字体和系统剪贴板，不连接服务器；打印 `CODE_SELECTION_SCREENSHOT_READY`
后保留 8 秒截图窗口。完成后覆盖安装正常 Release，保留模拟器数据，不能交付测试包。

## 10. 每次修改的收尾

1. 确认最近的定向测试与 1.2 指定的单个主门禁都通过，不补跑低价值的重复门禁。
2. 源码修改且存在 `.codegraph/` 时运行 `codegraph sync`；纯文档修改不必重建索引。
3. `git diff --check` 并再次检查 `git status --short --branch`，不得覆盖共享工作区里的其他改动。
4. 从第一次写文件到最终检查停止总计时；同时读取 `.workflow-cache/latest-workflow-timing.tsv`，报告
   主门禁各阶段耗时、缓存命中和失败返工。
5. 每次应用修改完成后默认发布包含本次修改的新 APK，无需用户再次索要；必须同时给出完整的内网和
   外网下载地址、版本、SHA-256 和签名证书信息。内网回验通过才报告，外网 FRP 不回验；用户明确暂缓时例外。
6. 代码修改必须创建中文 Git 提交，并在提交成功后立即分别执行当前分支到 Gitee `origin` 和 GitHub
   `github` 的推送；两个远端均成功才算完成，只有用户明确要求暂缓时才不推送。

用户新增或变更长期注意事项时，必须同步写入 `docs/ARCHITECTURE.md` 的产品约束和本文对应流程，
避免只留在聊天记录中。
