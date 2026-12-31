# 第三方组件与许可证清单

本文件是 `NOTICE` 的附表，用于代码开源合规扫描与人工审核时核对本仓库引入的第三方组件。
仓库自有代码的授权声明见 `NOTICE`；本文件只登记第三方内容。

> 许可证列按各组件的官方声明归纳，最终以组件随附的 LICENSE / NOTICE 原文为准。
> 标「待确认」的条目需要法务或组件 owner 复核后再对外交付。

## 1. 容器基础镜像

| 组件 | 版本 / 标识 | 引入位置 | 许可证 | 备注 |
| --- | --- | --- | --- | --- |
| Eclipse Temurin JDK | `eclipse-temurin:17-jdk-jammy`（tag，未固定 digest） | `builder/Dockerfile` `BASE_IMAGE` | GPLv2 + Classpath Exception | 对外分发镜像会触发源码提供义务；建议改用 `@sha256` 固定 |
| AWS CLI v2 官方镜像 | `public.ecr.aws/aws-cli/aws-cli:2.34.0` | `node-control-aws/Dockerfile` `FROM` | aws-cli 本体 Apache-2.0；基础镜像可能为 AL2023 或 Alpine，条款随基础镜像 | 基础镜像具体发行版需在构建时确认 |

## 2. 镜像构建阶段下载或安装的组件

| 组件 | 版本 | 引入位置 | 许可证 | 备注 |
| --- | --- | --- | --- | --- |
| Android Command-line Tools | 19.0（build 13114758） | `builder/Dockerfile` `CMDLINE_TOOLS_URL` | Android SDK License Agreement | 下载包已做 SHA-256 校验（`CMDLINE_TOOLS_SHA256`） |
| Android Build Tools | 36.0.0 / 35.0.0 | `builder/Dockerfile` `ANDROID_BUILD_TOOLS` | Android SDK License Agreement（内含 Apache-2.0 组件） | 提供 zipalign / apksigner / aapt |
| Android Platforms | android-35 / android-36 | `builder/Dockerfile` `ANDROID_PLATFORMS` | Android SDK License Agreement | 打包器 Target API 白名单 |
| Android NDK | 27.2.12479018 / 27.0.12077973 | `builder/Dockerfile` `ANDROID_NDK_VERSION` | Android SDK License Agreement（内含 LLVM 等第三方） | 见 NDK 自带 NOTICE |
| CMake | 3.22.1（含 ninja） | `builder/Dockerfile` `ANDROID_CMAKE_VERSION` | CMake BSD-3-Clause；ninja Apache-2.0 | AGP 默认版本 |
| Gradle | 8.11.1 / 8.13 / 9.1.0 / 9.3.1 | `builder/Dockerfile` `GRADLE_VERSION`、`EXTRA_GRADLE_DISTS` | Apache-2.0 | 每个发行包均按固定 SHA-256 校验 |
| kubectl | 1.33.4 | `node-control-aws/Dockerfile` | Apache-2.0 | 从 dl.k8s.io 下载，未做校验 |
| Debian 系统包 | ca-certificates / curl / unzip / zip / git / openssh-client / jq / file | `builder/Dockerfile` `apt-get install` | 分别为 MPL-2.0 等 / curl / Info-ZIP / Info-ZIP / GPLv2 / BSD / MIT / BSD | 随基础镜像分发 |
| Alpine / Amazon Linux 系统包 | bash / curl / jq / ca-certificates / tar / gzip | `node-control-aws/Dockerfile` | GPLv3+ / curl / MIT / MPL-2.0 等 / GPL / GPL | 按基础镜像的包管理器安装 |

## 3. 构建期解析的 Maven / Gradle 依赖

本仓库不内置预热工程，构建时不解析任何 Maven / Gradle 依赖；镜像内 `gradle-ro-cache` 初始为空。
若使用方自行添加预热工程，其依赖由使用方自行登记与评估。

## 4. 衍生与参考关系

- `node-control-aws/aws_delete_build_node.sh` 从 `jenkins/Jenkinsfile.build-tools-android-build.groovy` 的内联脚本抽出，
  属同一份自有代码，不涉及第三方来源。
- 其余脚本、Groovy、Dockerfile 均为本项目自有实现，没有引入外部项目源码。

## 5. 待办

1. `BASE_IMAGE` 由 tag 改为 `@sha256` 固定，保证基础镜像可追溯。
2. `sdkmanager` 安装的 build-tools / platforms / NDK / CMake 目前只有包名、没有版本清单，
   建议在镜像构建完成后把实际版本写入本文件或构建日志留存。
3. `kubectl` 下载未做 SHA-256 校验，建议补上与官方 `checksum` 比对。
4. Android SDK 的镜像再分发限制、JDK 的源码提供义务，对外分发镜像前需自行评估。
