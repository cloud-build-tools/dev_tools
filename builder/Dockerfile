# Copyright (c) 2026 ByteDance Ltd. and/or its affiliates.
# SPDX-License-Identifier: Apache-2.0
#
# Licensed under the Apache License, Version 2.0; see LICENSE at the repository root.
# Third-party components and licenses: see THIRD-PARTY.md.

# Build Tools 云端打包机工具链镜像:打包(Gradle + Android SDK) / 生成签名(keytool) / 应用签名(zipalign + apksigner)
#
# 平台:仅 linux/amd64(Google 不发布 linux/arm64 的 build-tools)。构建时显式 --platform linux/amd64。
# 不写 `# syntax=docker/dockerfile:x` 指令:不额外依赖拉取 docker/dockerfile 前端镜像;
# 本文件只用基础指令,传统 builder(DOCKER_BUILDKIT=0)与 BuildKit 内置前端都能构建。
#
# 两个构建目标(--target):
#   signer   最小签名镜像:JDK 17(keytool) + build-tools(zipalign/apksigner/aapt) + 生成/签名脚本。
#            不含 platforms、Gradle,不运行创作者源码,可单独作为可信签名环境部署。
#   builder  完整打包镜像(默认):signer + Android platforms + (可选)NDK/CMake + 系统 Gradle
#            + versionCode init-script + 打包脚本。Jenkins 打包机用这一个镜像跑通 打包 → 生成签名 → 签名。
#
# 构建示例:
#   docker build --platform linux/amd64 -t build-tools-packager:1.0 .
#   docker build --platform linux/amd64 --target signer -t build-tools-signer:1.0 .
#   docker build --platform linux/amd64 --build-arg ANDROID_NDK_VERSION="27.2.12479018 27.0.12077973" -t build-tools-packager:ndk .
#   换基础镜像 / 下载源时,必须同时给出对应文件的 SHA-256(校验失败即构建失败,不允许留空):
#   docker build --platform linux/amd64 \
#     --build-arg BASE_IMAGE=<其他 JDK17 镜像> \
#     --build-arg CMDLINE_TOOLS_URL=<镜像地址> --build-arg CMDLINE_TOOLS_SHA256=<sha256> \
#     --build-arg GRADLE_DIST_URL=<镜像地址>   --build-arg GRADLE_SHA256=<sha256> -t build-tools-packager:1.0 .
#
# 运行时约定:
#   非 root 用户 builder(uid 1000),工作目录 /work,GRADLE_USER_HOME=/home/builder/.gradle。
#   构建容器运行创作者源码,视为不可信:每个任务用全新容器 + 全新 workspace + 全新可写 Gradle 目录,
#   不得把 GRADLE_USER_HOME 跨任务/跨创作者共享(构建脚本可往 ~/.gradle/init.d 持久化脚本影响下一任务);
#   加速靠镜像内置的 Gradle 只读依赖缓存(GRADLE_RO_DEP_CACHE=/opt/build-tools/gradle-ro-cache,root 所有、builder 只读;
#   本仓库不内置预热工程,缓存初始为空,预热方式见 builder 段)。签名步骤在独立容器(signer target)执行,
#   不复用构建容器、workspace 或 Gradle 目录;进程/挂载/凭证隔离由调度方(Jenkins)执行。
#   签名密码只经环境变量 KS_PASS 注入(Jenkins withCredentials),不得写进命令行参数或镜像。
#   镜像内不含任何 keystore;keystore 由服务端按创作者账号托管,签名时以只读文件挂入签名容器。

ARG BASE_IMAGE=eclipse-temurin:17-jdk-jammy

############################ signer ############################
FROM ${BASE_IMAGE} AS signer

# Android SDK Command-line Tools 19.0(2025-03),SHA-256 为 dl.google.com 原始包实测值。
ARG CMDLINE_TOOLS_VERSION=13114758
ARG CMDLINE_TOOLS_URL=https://dl.google.com/android/repository/commandlinetools-linux-${CMDLINE_TOOLS_VERSION}_latest.zip
ARG CMDLINE_TOOLS_SHA256=7ec965280a073311c339e571cd5de778b9975026cfcbe79f2b1cdcb1e15317ee
# 空格分隔,可多版本;第一个作为默认版本进 PATH(zipalign / apksigner / aapt)。
ARG ANDROID_BUILD_TOOLS="36.0.0 35.0.0"
ARG BUILDER_UID=1000

ENV ANDROID_HOME=/opt/android-sdk \
    ANDROID_SDK_ROOT=/opt/android-sdk \
    BUILD_TOOLS_HOME=/opt/build-tools \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    DEBIAN_FRONTEND=noninteractive

RUN set -eux; \
    [ "$(uname -m)" = "x86_64" ] || { echo "本镜像只支持 linux/amd64,请加 --platform linux/amd64" >&2; exit 1; }; \
    apt-get update; \
    apt-get install -y --no-install-recommends ca-certificates curl unzip zip git openssh-client jq file; \
    rm -rf /var/lib/apt/lists/*

# cmdline-tools + build-tools。build-tools 同时提供 zipalign / apksigner / aapt。
RUN set -eux; \
    [ -n "${CMDLINE_TOOLS_SHA256}" ] || { echo "CMDLINE_TOOLS_SHA256 不能为空" >&2; exit 1; }; \
    mkdir -p "${ANDROID_HOME}/cmdline-tools"; \
    curl -fsSL "${CMDLINE_TOOLS_URL}" -o /tmp/cmdline-tools.zip; \
    echo "${CMDLINE_TOOLS_SHA256}  /tmp/cmdline-tools.zip" | sha256sum -c -; \
    unzip -q /tmp/cmdline-tools.zip -d /tmp/cmdline-tools; \
    mv /tmp/cmdline-tools/cmdline-tools "${ANDROID_HOME}/cmdline-tools/latest"; \
    rm -rf /tmp/cmdline-tools /tmp/cmdline-tools.zip; \
    SDKMANAGER="${ANDROID_HOME}/cmdline-tools/latest/bin/sdkmanager"; \
    yes | "${SDKMANAGER}" --sdk_root="${ANDROID_HOME}" --licenses > /dev/null; \
    pkgs=""; for v in ${ANDROID_BUILD_TOOLS}; do pkgs="${pkgs} build-tools;${v}"; done; \
    "${SDKMANAGER}" --sdk_root="${ANDROID_HOME}" ${pkgs}; \
    first="${ANDROID_BUILD_TOOLS%% *}"; \
    mkdir -p "${BUILD_TOOLS_HOME}"; \
    ln -s "${ANDROID_HOME}/build-tools/${first}" "${BUILD_TOOLS_HOME}/build-tools"; \
    rm -rf "${ANDROID_HOME}/.temp" /root/.android

# 默认 build-tools 的软链放在 SDK 树外(/opt/build-tools/build-tools):放在 build-tools/ 里会被 sdkmanager 当成重复包告警。
ENV PATH="${BUILD_TOOLS_HOME}/bin:${BUILD_TOOLS_HOME}/build-tools:${ANDROID_HOME}/cmdline-tools/latest/bin:${PATH}"

COPY scripts/build-tools_gen_keystore.sh scripts/build-tools_sign_apk.sh ${BUILD_TOOLS_HOME}/bin/
RUN chmod 0755 ${BUILD_TOOLS_HOME}/bin/*.sh \
    && groupadd -g ${BUILDER_UID} builder \
    && useradd -m -u ${BUILDER_UID} -g builder -s /bin/bash builder \
    && mkdir -p /work && chown builder:builder /work

USER builder
WORKDIR /work
CMD ["bash"]

############################ builder ############################
FROM signer AS builder

# 空格分隔的 API level 列表;打包器 Target API 白名单目前是 35/36。
ARG ANDROID_PLATFORMS="35 36"
# 预装的 NDK,空格分隔,可多版本:
#   27.2.12479018  Unity 6 导出工程固定使用(6000.0.38f1 起);原生工程显式声明时也用它。
#   27.0.12077973  AGP 8.6~8.13 的默认 NDK:原生工程含 C/C++ 但不声明 ndkVersion 时用它,免得构建时现场下载。
# 其他版本不预装:原生工程声明了其他 ndkVersion 时由 AGP 构建时自动下载(SDK 树已授权给 builder);
# Unity 工程缺声明的 NDK 时 build-tools_build_apk.sh 以退出码 5 明确报缺,不下载。
# GameActivity / Optimized Frame Pacing 的 Unity 工程与原生 CMake 工程另需 CMake 3.22.1(含 ninja,也是 AGP 默认版本)。
ARG ANDROID_NDK_VERSION="27.2.12479018 27.0.12077973"
ARG ANDROID_CMAKE_VERSION="3.22.1"
# 额外 sdkmanager 包,空格分隔,例如 "extras;google;m2repository"。
ARG ANDROID_EXTRA_PACKAGES=""
# 系统级 Gradle,只给没有 gradlew 的工程兜底;有 gradlew 的工程按其 wrapper 版本自行下载。
# SHA-256 取自 https://services.gradle.org/distributions/gradle-8.11.1-bin.zip.sha256。
ARG GRADLE_VERSION=8.11.1
ARG GRADLE_DIST_URL=https://mirrors.cloud.tencent.com/gradle/gradle-${GRADLE_VERSION}-bin.zip
ARG GRADLE_SHA256=f397b287023acdba1e9f6fc5ea72d22dd63669d59ed4a289a29b1a76eee151c6
# 预装的额外 Gradle,供没有 gradlew 的 Unity 导出工程按 wrapper 版本使用(各 Unity 版本自带的 Gradle):
#   9.1.0  Unity 6000.5 导出(AGP 9.0.0 要求 Gradle >= 9.1.0)
#   9.3.1  Unity 6000.3.25f1 导出
#   8.13   Unity 6000.0.73f1 导出
# 不改 /opt/gradle 软链,系统默认仍是上面的版本;build-tools_build_apk.sh 只对 Unity 导出工程按 wrapper 版本选用 /opt/gradle-<ver>,
# 未预装的版本仍按 wrapper 现场下载。格式「版本=SHA-256」,空格分隔;SHA-256 取自
# https://services.gradle.org/distributions/gradle-<版本>-bin.zip.sha256。置空 EXTRA_GRADLE_DISTS 可跳过。
ARG EXTRA_GRADLE_DISTS="9.1.0=a17ddd85a26b6a7f5ddb71ff8b05fc5104c0202c6e64782429790c933686c806 9.3.1=b266d5ff6b90eada6dc3b20cb090e3731302e553a27c5d3e4df1f0d76beaff06 8.13=20f1b1176237254a6fc204d8434196fa11a4cfb387567519c61556e8710aed78"
ARG EXTRA_GRADLE_DIST_BASE=https://mirrors.cloud.tencent.com/gradle

USER root
# builder 用户需在运行时按项目声明动态安装缺失的 SDK / Build Tools，安装完成后将 SDK 树授权给 builder。
RUN set -eux; \
    [ -n "${GRADLE_SHA256}" ] || { echo "GRADLE_SHA256 不能为空" >&2; exit 1; }; \
    pkgs="platform-tools"; \
    for v in ${ANDROID_PLATFORMS}; do pkgs="${pkgs} platforms;android-${v}"; done; \
    for v in ${ANDROID_NDK_VERSION}; do pkgs="${pkgs} ndk;${v}"; done; \
    if [ -n "${ANDROID_CMAKE_VERSION}" ]; then pkgs="${pkgs} cmake;${ANDROID_CMAKE_VERSION}"; fi; \
    if [ -n "${ANDROID_EXTRA_PACKAGES}" ]; then pkgs="${pkgs} ${ANDROID_EXTRA_PACKAGES}"; fi; \
    sdkmanager --sdk_root="${ANDROID_HOME}" ${pkgs}; \
    rm -rf "${ANDROID_HOME}/.temp" /root/.android; \
    chown -R builder:builder "${ANDROID_HOME}"; \
    chmod -R u+rwX "${ANDROID_HOME}"; \
    curl -fsSL "${GRADLE_DIST_URL}" -o /tmp/gradle.zip; \
    echo "${GRADLE_SHA256}  /tmp/gradle.zip" | sha256sum -c -; \
    unzip -q /tmp/gradle.zip -d /opt; \
    ln -s "/opt/gradle-${GRADLE_VERSION}" /opt/gradle; \
    rm -f /tmp/gradle.zip; \
    for d in ${EXTRA_GRADLE_DISTS}; do \
      v="${d%%=*}"; s="${d#*=}"; \
      [ "${v}" != "${d}" ] && [ -n "${v}" ] && [ -n "${s}" ] || { echo "EXTRA_GRADLE_DISTS 每项应为 版本=SHA-256: ${d}" >&2; exit 1; }; \
      curl -fsSL "${EXTRA_GRADLE_DIST_BASE}/gradle-${v}-bin.zip" -o /tmp/gradle-extra.zip; \
      echo "${s}  /tmp/gradle-extra.zip" | sha256sum -c -; \
      unzip -q /tmp/gradle-extra.zip -d /opt; \
      rm -f /tmp/gradle-extra.zip; \
    done

# Gradle 只读依赖缓存目录:root 所有、builder 只读,GRADLE_RO_DEP_CACHE 指向它。
# 本仓库不内置预热工程,目录初始为空,依赖由每个任务联网解析;命中缓存只是加速,不影响构建结果。
# 预热方式:把代表性工程放进 gradle/warmup/,构建时编一遍并把 caches/modules-2 拷进该目录,
# 再 chmod 成只读(参考上游内部版本的实现)。
RUN set -eux; \
    ro="${BUILD_TOOLS_HOME}/gradle-ro-cache"; \
    mkdir -p "${ro}/modules-2"; \
    chmod -R a+rX,go-w "${ro}"

COPY scripts/build-tools_build_apk.sh ${BUILD_TOOLS_HOME}/bin/
COPY gradle/build-tools-versioncode.init.gradle ${BUILD_TOOLS_HOME}/gradle/
RUN chmod 0755 ${BUILD_TOOLS_HOME}/bin/build-tools_build_apk.sh
# git 模板里放一个 post-checkout 钩子,转交 build-tools_build_apk.sh --git-post-checkout(生效条件与动作见该脚本):
# 流水线拉取目标 Commit 后,给缺末尾换行的 gradle/wrapper/gradle-wrapper.properties 补换行,规避流水线读取该文件时丢行(#95)。
# 用 init.templateDir 只影响镜像内新建的仓库;不设 core.hooksPath,不屏蔽仓库自己的 hooks;钩子出错也不影响 git 命令结果。
RUN set -eux; \
    tpl="${BUILD_TOOLS_HOME}/git-template"; \
    mkdir -p "${tpl}/hooks"; \
    if [ -d /usr/share/git-core/templates ]; then cp -a /usr/share/git-core/templates/. "${tpl}/"; fi; \
    printf '#!/bin/sh\n"%s/bin/build-tools_build_apk.sh" --git-post-checkout "$@" || true\nexit 0\n' "${BUILD_TOOLS_HOME}" \
        > "${tpl}/hooks/post-checkout"; \
    chmod 0755 "${tpl}/hooks/post-checkout"; \
    git config --system init.templateDir "${tpl}"

ENV GRADLE_HOME=/opt/gradle \
    GRADLE_USER_HOME=/home/builder/.gradle \
    GRADLE_OPTS="-Dorg.gradle.daemon=false -Dfile.encoding=UTF-8" \
    GRADLE_RO_DEP_CACHE=${BUILD_TOOLS_HOME}/gradle-ro-cache \
    ANDROID_NDK_VERSION="${ANDROID_NDK_VERSION}" \
    PATH="/opt/gradle/bin:${PATH}"

USER builder
# 不声明 VOLUME:可写 Gradle 目录必须每任务全新,不鼓励跨任务挂卷共享(见文件头运行时约定)。
# init.d 下的脚本每次构建自动加载:线上构建也走国内 Maven 镜像。
RUN mkdir -p "${GRADLE_USER_HOME}/init.d" \
    && cp "${BUILD_TOOLS_HOME}/gradle/build-tools-maven-mirrors.init.gradle" "${GRADLE_USER_HOME}/init.d/"
WORKDIR /work
CMD ["bash"]
