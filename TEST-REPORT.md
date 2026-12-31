# 打包机部署包 v6 测试报告（2026-10-19）

## 环境与方法

- 开发机 devbox（veLinux 2 / x86_64 / Docker 20.10.24），不是线上打包机。
- 每个场景一个全新容器，按线上流水线原版脚本（拉代码、生成签名、编译、签名四段，逐字取自线上 Jenkinsfile）重放，参数与线上一致：全局 `BUILD_TOOLS_GRADLE_MODULE=:app`、`assembleRelease`、`arm64-v8a`。脚本与 v5 测试相同。
- 开发机访问 Maven Central 会被重定向到 GitHub 而不可达，各场景都加了仅测试用的腾讯 Maven 镜像源；不影响 NDK 下载（走 dl.google.com）。
- 被测镜像 `build-tools-packager:issue45-v6-launcher`（`9fcb8e942e57`，6.44 GB），由本包 `docker/` 构建。
  对照镜像：`issue45-ndk`（`f11e00b659f3`，同一个 v6 Dockerfile 加 v5 脚本，只差脚本）；v5 镜像 `issue21-cc-2f`（4.08 GB）。

## 镜像自检

按 README 第 3、3b 步执行，结果与期望一致：

- `init.templateDir` 为 `/opt/build-tools/git-template`，`core.hooksPath` 未设置，post-checkout 钩子为一行转调；
- `/opt/gradle` → `/opt/gradle-8.11.1`；`/opt/gradle-8.13`、`/opt/gradle-9.1.0`、`/opt/gradle-9.3.1` 分别报 Gradle 8.13、9.1.0、9.3.1；
- NDK `27.0.12077973`、`27.2.12479018`，CMake `3.22.1`；`build-tools_build_apk.sh` sha256 为 `71659c45…`；
- 钩子自检输出「已为 gradle/wrapper/gradle-wrapper.properties 补上末尾换行」，退出码 0。

## 测试工程

| 工程 | 说明 |
| --- | --- |
| T2 | 官方 Unity Spatial 模板（示例 A），Unity 6000.3.25f1 导出（wrapper 声明 Gradle 9.3.1），启用自定义主清单，按导出 prompt v1.5 预编译 IL2CPP |
| T1 | 官方 CLI 0.6.0 内置模板（示例 B），Unity 6000.0.73f1 导出（Gradle 8.13，无 CMake 链路），按导出 prompt v1.5 预编译 |
| skybridge | v5 批测里带 CMake 链路的 Unity 6000.5 导出工程（Gradle 9.1.0），已预编译 |
| ndk-default / ndk-27-2 / ndk-28-2 | 官方 CLI 0.6.0 planar 模板（示例 C）（AGP 8.13.2）加一个最小 JNI C++ 库（返回编译时的 NDK 版本），三个变体只差 `ndkVersion`：不写 / `27.2.12479018` / `28.2.13676358` |

## 结果

| 场景 | 镜像 | 工程 | 结果 | 实际构建命令 | 编译秒数 | 说明 |
| --- | --- | --- | --- | --- | --- | --- |
| T2-old | 对照 `issue45-ndk`（v5 脚本） | T2 | 按预期失败（退出码 6） | 根目录 `assembleRelease`（Gradle 9.3.1） | 55 | `:unityLibrary:verifyReleaseResources FAILED`：AAPT 在 `unityLibrary` 清单里找不到 `mipmap/app_icon`、`string/app_name` |
| T2 | v6 | T2 | PASS | `:launcher:assembleRelease`（Gradle 9.3.1） | 64 | 同一个提交；签名包 18 个 so，`libil2cpp.so` 与清单一致 |
| U1b | v6 | T1 | PASS | `:launcher:assembleRelease`（Gradle 8.13） | 90 | 对照镜像上同一工程根目录构建 176 秒 |
| S5b | v6 | skybridge | PASS | `:launcher:assembleRelease`（Gradle 9.1.0） | 72 | `unityLibrary` 两个 CMake 任务执行；对照镜像 95 秒 |
| S1b | v6 | ndk-default | PASS | `:app:assembleRelease` | 320 | 未下载 NDK；C++ 库由 r27 12077973 编译 |
| S2b | v6 | ndk-27-2 | PASS | `:app:assembleRelease` | 259 | 未下载 NDK；r27c 12479018 |
| S3b | v6 | ndk-28-2 | PASS | `:app:assembleRelease` | 320 | AGP 自动安装 28.2.13676358 后继续；r28c 13676358 |
| S4（10-18） | v5 | ndk-default | PASS | `:app:assembleRelease` | 320 | 对照：v5 每次现场下载 27.0.12077973 |

每个 PASS 都满足：拉取到指定提交、编译成功、`build-result.json` 的模块与 versionCode 正确、签名成功、`apksigner verify` 通过、`zipalign -c -P 16` 通过。另外：

- Unity 场景：识别为 Unity 工程、改写本机路径、按 wrapper 选用 `/opt/gradle-<版本>`、日志有 `Unity 导出工程只构建 launcher 模块: :launcher:assembleRelease`、`buildIl2Cpp` SKIPPED、APK 内 `libil2cpp.so` 与工程清单哈希一致、18 个 so；日志里没有任何 `:unityLibrary:verifyReleaseResources` / `bundleReleaseAar` / `:unityLibrary:assembleRelease` 任务（对照镜像上 T1、skybridge 各有这 3 个，T2 在第一个就失败）。
- 原生场景：构建命令仍是 `:app:assembleRelease`，日志里没有 launcher 那一行，行为与 v5 一致；APK 内有 `libbuild-toolsprobe.so` 与 `libandroidx.graphics.path.so`，`:app:configureCMake*` / `:app:buildCMake*` 两个任务执行，C++ 库里的 NDK 版本标记与预期一致。

## Gradle 只读依赖缓存（10-19 追加）

- 被测镜像 `build-tools-packager:triage-v6ro`（`49f722ee7e79`，6.95 GB）：本包 `docker/`（含依赖缓存）构建，其余层与 `issue45-v6-launcher` 相同（Docker 层缓存命中）。对照镜像 `issue45-v6-launcher`（`9fcb8e942e57`，6.44 GB，不带缓存）。
- 镜像构建：5 个预热组合全部 `BUILD SUCCESSFUL`（11m33s / 1m25s / 2m43s / 1m27s / 10m15s，开发机网络），整步约 28 分钟；缓存 502 MB，root 所有，builder 写入报 Permission denied；`/tmp`、`/home/builder/.gradle` 不留预热残留；SDK 目录没有新增包。
- 方法：每个场景一个全新容器，镜像默认用户 builder、镜像自带 ENV（`GRADLE_USER_HOME=/home/builder/.gradle`），wrapper 地址按流水线换成腾讯源，调用 `build-tools_build_apk.sh --module :app --task assembleRelease --version-code 1 --abi arm64-v8a`。**不加 Maven 镜像源**（与线上一致）。6 个场景同时跑，冷下载的场景互相抢带宽，耗时只看量级。
- 「新增下载」= 构建后 `$GRADLE_USER_HOME/caches/modules-2` 的大小，即缓存没覆盖、现场下载的量。

| 工程 | 版本 | 镜像 | 结果 | 编译秒数 | Gradle 启动→首个 Task | 新增下载 |
| --- | --- | --- | --- | --- | --- | --- |
| 参考模板工程（线上 #303） | AGP 8.13.2 / Kotlin 2.1.20 / BOM 6.0.0 | 对照 | PASS | 1752 | 17.5 分钟 | 364 MB |
| 同上 | 同上 | 新 | PASS | 194 | 69 秒 | 1 MB |
| memory-palace-2d（线上 #296） | AGP 8.13.2 / Kotlin 2.0.0 / BOM 0.13.3，无排除项 | 新 | PASS | 169 | 42 秒 | 1 MB |
| public-android-hello（线上 #305） | AGP 8.7.3 / Kotlin 2.0.21 / Gradle 8.11.1 | 新 | PASS | 1291 | — | 285 MB（未命中，照常下载） |
| UnityToAndroidTest2（线上 #304） | AGP 9.0.0 / Gradle 9.1.0 | 新 | PASS | 849 | — | 194 MB（未命中） |
| FlowLine（线上 #298，Unity 导出） | AGP 9.0.0 / Gradle 9.3.1，`:launcher:assembleRelease` | 新 | PASS | 610 | — | 226 MB（未命中） |

- 模板工程在新旧镜像上产出的未签名 APK sha256 相同（`66c2a105…`），缓存不改变产物。
- 同一工程此前在开发机单独冷编（不并发）为 812 秒，其中 Gradle 启动→首个 Task 247 秒；挂同样的只读缓存为 191 秒。
- 未命中缓存的 3 个工程都构建成功，说明缓存对其他 AGP / Gradle 版本无副作用；它们的耗时受并发冷下载影响，不能和线上比。

## 模拟器

T2 场景产出的签名包装到 模拟器（SpaceOS，API 36）：安装成功，冷启动 636 ms，启动 Activity `SpatialAdapterPlayerActivity` 在前台，进程 4 分钟内持续存活，没有 FATAL / ANR。模拟器没有头显、手和手柄追踪，模板内容是否正确渲染要在真机上确认；应用日志里的追踪启动失败以及 SDK 自身的提示都与打包无关。

## 结论

- 同一个 Unity Spatial 模板导出工程：v5 脚本在 `:unityLibrary:verifyReleaseResources` 失败，v6 脚本只构建 launcher 模块后构建、签名成功，模拟器可启动。
- T1、skybridge 在 v6 上的结果与 v5 脚本一致，且少打一个用不上的 AAR、编译更快；原生工程不受影响。
- 预装的 Gradle 8.13、9.3.1 分别被 Unity 6000.0、6000.3 的真实导出工程用上。
- 预装 27.0.12077973 后，原生工程含 C/C++ 且不写 `ndkVersion` 时不再现场下载；写镜像里没有的 NDK 版本时，AGP 会在构建时自动下载并构建成功（开发机网络下）。
- 内置依赖缓存后，Spatial 模板工程（Kotlin 2.1.20 与 2.0.0 两种）几乎不再现场下载依赖，开发机编译从 812 秒降到 170～194 秒，产物不变；其他版本的工程照常下载、构建成功。

## 未覆盖

- 线上打包机与线上网络（NDK 与 Gradle 现场下载在线上的可达性与耗时；依赖缓存在线上的实际提速）。
- 真机运行（T1、T2 只上了模拟器；原生工程的 C++ 库没有在设备上运行）。

## 证据

- Build Tools 侧本机：`artifacts/2026-10-19-packager-v6b/`（各场景 `status.txt`、`compile.log`、`checkout.log`、构建与签名结果 JSON、镜像构建日志、NDK 核对结果；不含 APK）；10-18 的首轮测试在 `artifacts/2026-10-18-ndk-v6/`。
- Build Tools 侧开发机：`~/issue45-ndk-verify/`（含 APK、测试仓库、构建上下文副本）；依赖缓存的镜像构建日志与各场景日志在 `/tmp/triage-v6ro/`。
