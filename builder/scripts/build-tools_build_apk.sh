#!/usr/bin/env bash
# Copyright (c) 2026 ByteDance Ltd. and/or its affiliates.
# SPDX-License-Identifier: Apache-2.0
#
# Licensed under the Apache License, Version 2.0; see LICENSE at the repository root.
# Third-party components and licenses: see THIRD-PARTY.md.

# build-tools_build_apk.sh — 在打包机内构建创作者 Android Gradle 工程,产出待签名 APK,并做 versionCode 门禁。
#
# 用法:
#   [VIBE_VERSION_CODE=<N>] build-tools_build_apk.sh --project <dir> [--module :app] [--task assembleRelease] \
#       [--version-code <N>] [--out-dir <dir>] [--init-script <file>] [--abi arm64-v8a] [-- <透传给 gradle 的参数>...]
#
# 流程:
#   工程有 gradlew 用 gradlew(自动 chmod +x),否则用镜像内系统 gradle;固定 --no-daemon --console=plain;
#   --module 映射的目录在工程里不存在时(如平台全局默认 :app 遇到 Unity 导出的 :launcher),不带模块构建,
#   按下述产物识别规则认定唯一 application 模块(Unity 导出工程例外,见下);目录存在时行为不变。
#   Unity 导出工程(unityLibrary/build.gradle 存在且 gradle.properties 含 unity.androidNdkPath)另做四件事,非 Unity 工程不触发:
#     - 要求已预编译 IL2CPP(无 unityLibrary/src/main/Il2CppOutputProject,有 .build-tools-prebuilt.json 与 libil2cpp.so),否则 4;
#     - 镜像须有工程声明的 NDK(工程启用 externalNativeBuild 时还须有声明的 CMake 与 ninja),否则 5;
#       再把工程里记录的本机 SDK / NDK / JDK 路径改写为镜像路径;
#     - 工程没有 gradlew 时按 gradle/wrapper/gradle-wrapper.properties 声明的版本选 Gradle(优先镜像预装的 /opt/gradle-<ver>),
#       取不到则 5;wrapper 未声明版本时仍用系统 gradle;
#     - 没有可用的 --module 且 --task 不带模块路径时,只构建 launcher 模块(:launcher:<task>),不从根目录构建,与 Unity 自身构建一致。
#   给了 versionCode 就挂 build-tools-versioncode.init.gradle 注入(打包器覆写、单调递增,不改创作者代码);
#   产物识别只认 AGP 写出的 build/outputs/apk/<variant>/output-metadata.json,且必须是本次构建新写出的:
#     - 本次没有新元数据 → 失败(不回退到旧产物;task 没产 APK、工作区脏都算失败);
#     - 多个 application 模块 / 多个变体同时出包 → 失败,要求用 --module / --task 精确到一个模块的一个变体;
#     - 单变体多输出(ABI split)按 --abi 选,选不到 → 失败;不按文件名猜应用身份。
#   aapt dump badging 反解包名 / versionCode / versionName(唯一事实源);注入值与反解值不一致即判失败、不输出产物;
#   元数据中的 applicationId / versionCode 与 aapt 反解不一致也判失败。
#   本脚本不签名:产物交给 build-tools_sign_apk.sh;构建阶段不接触 keystore / KS_PASS。每个任务使用干净工作区。
# 依赖: JDK 17、Android SDK(aapt)、jq;工程自带 gradlew 或镜像内 gradle。
# 输出:
#   stdout 一行 JSON(jq 序列化):apk 绝对路径、大小、文件 SHA-256、包名、versionCode、versionName、minSdk、targetSdk、
#   native-code、模块相对路径、变体名、元数据路径。Gradle 日志与诊断信息走 stderr。
# 退出码:
#   0 成功 | 2 参数错误 | 4 工程目录 / Gradle / init-script 不可用、Unity 工程未预编译
#   5 aapt 或 jq 缺失、镜像缺少 Unity 工程所需的 NDK / CMake / Gradle | 6 Gradle 构建失败
#   7 产物识别失败(无新产物 / 多候选 / 元数据与 APK 不一致) | 9 versionCode 门禁不通过
# 另:第一个参数为 --git-post-checkout 时,本脚本充当镜像 git 模板里的 post-checkout 钩子(见 Dockerfile),不做构建,恒返回 0。
set -euo pipefail

PROJECT=""; MODULE=""; TASK="assembleRelease"; VC="${VIBE_VERSION_CODE:-}"; OUT_DIR=""; INIT=""; ABI="arm64-v8a"
EXTRA=()

log() { printf '[build-apk] %s\n' "$*" >&2; }
die() { local code=$1; shift; log "$*"; exit "$code"; }
usage() {
  cat >&2 <<'USAGE'
用法: [VIBE_VERSION_CODE=<N>] build-tools_build_apk.sh --project <dir> [--module :app] [--task assembleRelease] [--version-code <N>] [--out-dir <dir>] [--init-script <file>] [--abi arm64-v8a] [-- <gradle 参数>...]
退出码: 0 成功 | 2 参数 | 4 工程/Gradle/init-script 不可用或 Unity 工程未预编译 | 5 aapt/jq 或 Unity 所需 NDK/CMake/Gradle 缺失 | 6 构建失败 | 7 产物识别失败 | 9 versionCode 门禁不通过
USAGE
  exit 2
}
has_control_chars() { [[ $1 == *[[:cntrl:]]* ]]; }
file_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'; else shasum -a 256 "$1" | awk '{print $1}'; fi
}
latest_build_tools_dir() {
  local root=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}
  [[ -n $root && -d $root/build-tools ]] || return 1
  local v
  v=$(ls -1 "$root/build-tools" | grep -E '^[0-9]+\.[0-9]+\.[0-9]+' | sort -t. -k1,1n -k2,2n -k3,3n | tail -1)
  [[ -n $v ]] || return 1
  printf '%s/build-tools/%s' "$root" "$v"
}
find_tool() {
  local name=$1 p d
  if p=$(command -v "$name" 2>/dev/null); then printf '%s' "$p"; return 0; fi
  d=$(latest_build_tools_dir) || return 1
  [[ -x $d/$name ]] || return 1
  printf '%s' "$d/$name"
}

# git post-checkout 钩子。流水线「拉取代码」阶段读取 gradle-wrapper.properties 的 while read 会丢掉没有末尾换行的最后一行,
# 而 Unity 导出的该文件只有一行且没有末尾换行(Jenkins #95 报「缺少 distributionUrl」)。流水线不改,由镜像在检出后补换行。
# 只在流水线首次检出目标 Commit 时生效:新仓库(旧 HEAD 全零)、分支检出(第 3 个参数为 1)、环境里有流水线注入的
# BUILD_TOOLS_SOURCE_COMMIT 且新 HEAD 以它开头(与流水线自身的校验一致);构建过程中其他 git 操作一概不碰。
# 只改仓库根的 gradle/wrapper/gradle-wrapper.properties,且要求它是 git 跟踪的普通文件、路径上没有符号链接、非空、缺末尾换行。
git_post_checkout() {
  local old=${1:-} new=${2:-} flag=${3:-} f=gradle/wrapper/gradle-wrapper.properties real
  [[ -n $old && $old != *[!0]* && $flag == 1 ]] || return 0
  [[ -n ${BUILD_TOOLS_SOURCE_COMMIT:-} && $new == "$BUILD_TOOLS_SOURCE_COMMIT"* ]] || return 0
  [[ -f $f && ! -L $f && -s $f ]] || return 0
  real=$(realpath -e -- "$f" 2>/dev/null) || return 0
  [[ $real == "$(pwd -P)/$f" ]] || return 0
  git ls-files --error-unmatch -- "$f" >/dev/null 2>&1 || return 0
  [[ -n $(tail -c 1 "$f") ]] || return 0
  printf '\n' >> "$f" && printf '[build-tools] 已为 %s 补上末尾换行\n' "$f" >&2
  return 0
}
if [[ ${1:-} == --git-post-checkout ]]; then
  shift
  git_post_checkout "$@" || true
  exit 0
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --project|--module|--task|--version-code|--out-dir|--init-script|--abi)
      [[ $# -ge 2 ]] || die 2 "$1 缺少参数"
      case "$1" in
        --project) PROJECT=$2 ;; --module) MODULE=$2 ;; --task) TASK=$2 ;; --version-code) VC=$2 ;;
        --out-dir) OUT_DIR=$2 ;; --init-script) INIT=$2 ;; --abi) ABI=$2 ;;
      esac
      shift 2 ;;
    --) shift; EXTRA=("$@"); break ;;
    -h|--help) usage ;;
    *) log "未知参数: $1"; usage ;;
  esac
done

[[ -n $PROJECT ]] || { log "--project 必填"; usage; }
for p in "$PROJECT" "$OUT_DIR" "$INIT"; do ! has_control_chars "$p" || die 2 "路径含控制字符,拒绝: $p"; done
[[ -d $PROJECT ]] || die 4 "工程目录不存在: $PROJECT"
PROJECT=$(cd "$PROJECT" && pwd -P)
[[ $TASK =~ ^[A-Za-z0-9_:.-]+$ ]] || die 2 "task 非法: $TASK"
[[ $ABI =~ ^[A-Za-z0-9_-]+$ ]] || die 2 "abi 非法: $ABI"
search_root=$PROJECT
if [[ -n $MODULE ]]; then
  [[ $MODULE =~ ^:[A-Za-z0-9_.-]+(:[A-Za-z0-9_.-]+)*$ ]] || die 2 "--module 须是 Gradle 路径,如 :app 或 :feature:launcher: $MODULE"
  rel=${MODULE#:}; rel=${rel//:/\/}
  if [[ -d $PROJECT/$rel ]]; then
    search_root=$PROJECT/$rel
    if [[ $TASK != :* ]]; then TASK="$MODULE:$TASK"; fi
  else
    log "模块 $MODULE 在工程中不存在(按 Gradle 路径映射为 $PROJECT/$rel),改为不带模块构建,由产物识别认定唯一 application 模块"
    MODULE=""
  fi
fi
if [[ -n $VC ]]; then
  [[ $VC =~ ^[0-9]+$ ]] && (( VC >= 1 && VC <= 2147483647 )) || die 2 "versionCode 必须是 1..2147483647 的整数: $VC"
fi
if [[ -z $INIT ]]; then
  for c in "${BUILD_TOOLS_HOME:-/opt/build-tools}/gradle/build-tools-versioncode.init.gradle" \
           "$(cd "$(dirname "$0")/.." && pwd -P)/gradle/build-tools-versioncode.init.gradle"; do
    if [[ -f $c ]]; then INIT=$c; break; fi
  done
fi
if [[ -n $VC ]]; then
  [[ -n $INIT && -f $INIT ]] || die 4 "找不到 versionCode init-script(用 --init-script 指定): ${INIT:-<空>}"
fi

command -v jq >/dev/null 2>&1 || die 5 "找不到 jq(元数据解析与 JSON 输出依赖)"
if AAPT=$(find_tool aapt); then BADGING=("$AAPT" dump badging)
elif AAPT=$(find_tool aapt2); then BADGING=("$AAPT" dump badging)
else die 5 "找不到 aapt / aapt2(设置 ANDROID_HOME 或把 build-tools 加入 PATH)"; fi

# Unity 导出工程:放在全部参数与工具校验之后,校验通过才改写工程文件。
IS_UNITY=0
if [[ -f $PROJECT/unityLibrary/build.gradle && -f $PROJECT/gradle.properties ]] \
   && grep -q '^unity\.androidNdkPath=' "$PROJECT/gradle.properties"; then
  IS_UNITY=1
  log "识别为 Unity 导出工程"
  [[ ! -d $PROJECT/unityLibrary/src/main/Il2CppOutputProject ]] \
    || die 4 "Unity 工程未预编译(存在 unityLibrary/src/main/Il2CppOutputProject/),打包机不编译 IL2CPP,请按开发要求先预编译再提交"
  [[ -f $PROJECT/.build-tools-prebuilt.json && -f $PROJECT/unityLibrary/src/main/jniLibs/arm64-v8a/libil2cpp.so ]] \
    || die 4 "Unity 工程缺少 .build-tools-prebuilt.json 或 unityLibrary/src/main/jniLibs/arm64-v8a/libil2cpp.so"
  sdk=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}
  ndk_ver=$(sed -n 's/^unity\.androidNdkVersion=//p' "$PROJECT/gradle.properties" | tr -d '\r' | awk 'NR==1')
  ndk_dir=$sdk/ndk/$ndk_ver
  [[ -n $sdk && -n $ndk_ver && -f $ndk_dir/source.properties ]] \
    || die 5 "镜像缺少工程声明的 NDK ${ndk_ver:-<未声明>}(期望 $ndk_dir)"
  # 按行判断是否启用了 externalNativeBuild(GameActivity 入口的工程才有):去掉行首空白后以它开头的行才算,
  # // 行注释里提到的不算;多行 /* */ 注释里独占一行的 externalNativeBuild 仍会被当作启用(Unity 导出的 build.gradle 不这样写)。
  if grep -qE '^[[:space:]]*externalNativeBuild([[:space:]{]|$)' "$PROJECT/unityLibrary/build.gradle"; then
    cmake_ver=$(sed -nE 's/^[[:space:]]*version[[:space:]]+"([0-9.]+)".*/\1/p' "$PROJECT/unityLibrary/build.gradle" | awk 'NR==1')
    [[ -n $cmake_ver && -x $sdk/cmake/$cmake_ver/bin/cmake && -x $sdk/cmake/$cmake_ver/bin/ninja ]] \
      || die 5 "镜像缺少工程声明的 CMake ${cmake_ver:-<未声明>}(含 ninja)"
  fi
  # 两个模块的 ndkPath 会被 AGP 校验,必须改;三条 unity.* 路径只被已禁用的 buildIl2Cpp 读取,一并改齐。
  sed -i -E "s#^(unity\.androidSdkPath=).*#\1$sdk#; s#^(unity\.androidNdkPath=).*#\1$ndk_dir#; s#^(unity\.jdkPath=).*#\1${JAVA_HOME:-}#" \
    "$PROJECT/gradle.properties"
  for f in "$PROJECT"/*/build.gradle; do
    if [[ -f $f ]]; then sed -i -E "s#^([[:space:]]*ndkPath[[:space:]]+)\"[^\"]*\"#\1\"$ndk_dir\"#" "$f"; fi
  done
  log "已把 Unity 工程内的本机路径改写为镜像路径: NDK=$ndk_dir SDK=$sdk JDK=${JAVA_HOME:-<未设置>}"
  # 没有指定可用模块时只构建 launcher 模块(与 Unity 自身构建一致)。从根目录构建会把 unityLibrary 单独打成 AAR,
  # 其资源校验(verifyReleaseResources)会因自定义主清单引用 launcher 专有资源而失败,如 Unity Spatial 模板的 app_name / app_icon。
  if [[ -z $MODULE && $TASK != :* && -f $PROJECT/launcher/build.gradle ]]; then
    MODULE=":launcher"; search_root=$PROJECT/launcher; TASK="$MODULE:$TASK"
    log "Unity 导出工程只构建 launcher 模块: $TASK"
  fi
fi

# 读 gradle-wrapper.properties 的键值:按行首匹配(不依赖末尾换行),去 CR、首尾空白与 Properties 的 \: 转义。
wrapper_prop() {
  local line
  line=$(grep -m1 -E "^[[:space:]]*$1[[:space:]]*=" "$PROJECT/gradle/wrapper/gradle-wrapper.properties" 2>/dev/null | tr -d '\r') || return 1
  sed -E 's/^[^=]*=[[:space:]]*//; s/[[:space:]]+$//; s/\\:/:/g' <<<"$line"
}
# Unity 导出工程没有 gradlew:按 wrapper 声明的版本定位 Gradle,结果放进 WRAPPER_GRADLE。
# 依次找镜像预装的 /opt/gradle-<ver>、下载缓存;都没有就从 distributionUrl 下载(流水线已把它换成镜像站),
# wrapper 声明了 distributionSha256Sum 时校验。wrapper 未声明版本返回 1(退回系统 gradle);其余失败以 5 退出。
# 信任范围:distributionSha256Sum 只在本次新下载时校验;镜像预装版本已在镜像构建时按固定 SHA-256 校验,
# 下载缓存里只有本函数下载(声明了校验和时已校验)后解压的版本,命中这两处时不再重复校验。
resolve_wrapper_gradle() {
  local url file ver home cache sum
  url=$(wrapper_prop distributionUrl) && [[ -n $url ]] || return 1
  file=${url##*/}
  [[ $file =~ ^gradle-([0-9]+(\.[0-9]+)+(-rc-[0-9]+)?)-(bin|all)\.zip$ ]] || die 5 "无法从 distributionUrl 识别 Gradle 版本: $url"
  ver=${BASH_REMATCH[1]}
  cache=${BUILD_TOOLS_GRADLE_DIST_CACHE:-$HOME/.build-tools-gradle}
  for home in "/opt/gradle-$ver" "$cache/gradle-$ver"; do
    if [[ -x $home/bin/gradle ]]; then WRAPPER_GRADLE=$home/bin/gradle; return 0; fi
  done
  mkdir -p "$cache" || die 5 "无法创建 Gradle 下载缓存目录: $cache"
  log "镜像未预装 Gradle $ver,下载: $url"
  curl -fsSL --retry 3 --connect-timeout 30 --max-time 900 "$url" -o "$cache/$file" \
    || { rm -f "$cache/$file"; die 5 "Gradle $ver 下载失败: $url"; }
  sum=$(wrapper_prop distributionSha256Sum || true)
  if [[ -n $sum && $(file_sha256 "$cache/$file") != "$sum" ]]; then
    rm -f "$cache/$file"; die 5 "Gradle $ver 与 wrapper 声明的 distributionSha256Sum 不一致: $url"
  fi
  unzip -q -o "$cache/$file" -d "$cache" || { rm -f "$cache/$file"; die 5 "Gradle $ver 解压失败: $cache/$file"; }
  rm -f "$cache/$file"
  [[ -x $cache/gradle-$ver/bin/gradle ]] || die 5 "Gradle $ver 解压后缺少 bin/gradle: $cache/gradle-$ver"
  WRAPPER_GRADLE=$cache/gradle-$ver/bin/gradle
}

if [[ -f $PROJECT/gradlew ]]; then
  chmod +x "$PROJECT/gradlew" 2>/dev/null || true
  GRADLE=("$PROJECT/gradlew")
elif [[ $IS_UNITY == 1 ]] && resolve_wrapper_gradle; then
  GRADLE=("$WRAPPER_GRADLE")
  log "Unity 导出工程无 gradlew,按 wrapper 使用 Gradle: $WRAPPER_GRADLE"
elif command -v gradle >/dev/null 2>&1; then
  GRADLE=(gradle)
  log "工程无 gradlew,使用系统 gradle: $(command -v gradle)"
else
  die 4 "工程无 gradlew 且系统无 gradle"
fi

args=(--no-daemon --console=plain)
if [[ -n $VC ]]; then args+=(--init-script "$INIT"); fi
args+=("$TASK")
args+=(${EXTRA[@]+"${EXTRA[@]}"})

marker=$(mktemp)
trap 'rm -f "$marker"' EXIT
sleep 1   # 保证本次产物 mtime 严格晚于 marker(文件系统秒级 mtime 也能区分)
if [[ -n $VC ]]; then export VIBE_VERSION_CODE=$VC; log "注入 versionCode=$VC (init-script: $INIT)"; else unset VIBE_VERSION_CODE; fi
log "构建: (cd $PROJECT && ${GRADLE[*]} ${args[*]})"
( cd "$PROJECT" && "${GRADLE[@]}" "${args[@]}" ) >&2 || die 6 "Gradle 构建失败"

# 只认本次构建新写出的 AGP 输出元数据。
metas=()
while IFS= read -r f; do metas+=("$f"); done < <(
  find "$search_root" -type f -name output-metadata.json -path '*/build/outputs/apk/*' ! -path '*/androidTest/*' -newer "$marker" | sort)
[[ ${#metas[@]} -gt 0 ]] \
  || die 7 "本次构建没有新写出 APK 元数据(build/outputs/apk/**/output-metadata.json):确认 task 是 assemble<Variant>、工作区干净、模块是 application"
if [[ ${#metas[@]} -gt 1 ]]; then
  printf '  %s\n' "${metas[@]}" >&2
  die 7 "本次构建同时产出 ${#metas[@]} 个 APK 变体/模块,不自动选择;用 --module / --task 精确到一个 application 模块的一个变体"
fi
meta=${metas[0]}
meta_dir=$(dirname "$meta")
art_type=$(jq -r '.artifactType.type // empty' "$meta")
[[ $art_type == APK ]] || die 7 "元数据 artifactType 不是 APK($art_type): $meta"
n=$(jq '.elements | length' "$meta")
(( n >= 1 )) || die 7 "元数据没有输出元素: $meta"
if (( n == 1 )); then
  idx=0
else
  # split 输出:按 ABI 过滤后必须恰好 1 个(ABI×density 等复合 split 会让同一 ABI 匹配多个,不再取第一个)。
  matches=$(jq -c --arg abi "$ABI" \
    '[.elements | to_entries[] | select(any(.value.filters[]?; .filterType=="ABI" and .value==$abi)) | .key]' "$meta")
  cnt=$(jq 'length' <<<"$matches")
  (( cnt == 1 )) || die 7 "单变体产出 $n 个 APK(split),ABI=$ABI 匹配 $cnt 个输出(要求恰好 1 个),不自动选择: $meta"
  idx=$(jq '.[0]' <<<"$matches")
  log "split 输出:选用 ABI=$ABI 的输出(elements[$idx])"
fi
rel_file=$(jq -r ".elements[$idx].outputFile // empty" "$meta")
[[ -n $rel_file ]] || die 7 "元数据未给出 outputFile: $meta"
pick=$meta_dir/$rel_file
[[ -f $pick ]] || die 7 "元数据指向的 APK 不存在: $pick"
[[ $pick -nt $marker ]] || die 7 "元数据指向的 APK 不是本次构建写出的: $pick"
meta_appid=$(jq -r '.applicationId // empty' "$meta")
meta_vc=$(jq -r ".elements[$idx].versionCode // empty" "$meta")
variant=$(jq -r '.variantName // empty' "$meta")
module_rel=${meta_dir%%/build/outputs/apk/*}; module_rel=${module_rel#"$PROJECT"}; module_rel=${module_rel#/}; module_rel=${module_rel:-.}

badging=$("${BADGING[@]}" "$pick" 2>/dev/null) || die 7 "aapt 无法解析 APK: $pick"
pkg=$(sed -n "s/^package: name='\([^']*\)'.*/\1/p" <<<"$badging" | head -1)
vc_actual=$(sed -n "s/^package:.* versionCode='\([^']*\)'.*/\1/p" <<<"$badging" | head -1)
vn=$(sed -n "s/^package:.* versionName='\([^']*\)'.*/\1/p" <<<"$badging" | head -1)
minsdk=$(sed -n "s/^sdkVersion:'\([^']*\)'.*/\1/p" <<<"$badging" | head -1)
targetsdk=$(sed -n "s/^targetSdkVersion:'\([^']*\)'.*/\1/p" <<<"$badging" | head -1)
abis=$(sed -n "s/^native-code: //p" <<<"$badging" | head -1 | tr -d "'" | tr ' ' ',')
[[ -n $pkg ]] || die 7 "aapt 未解析出包名: $pick"
[[ -z $meta_appid || $meta_appid == "$pkg" ]] || die 7 "元数据 applicationId($meta_appid)与 APK 包名($pkg)不一致: $pick"
[[ -z $meta_vc || $meta_vc == "$vc_actual" ]] || die 7 "元数据 versionCode($meta_vc)与 APK 实际值(${vc_actual:-<空>})不一致: $pick"

if [[ -n $VC && $vc_actual != "$VC" ]]; then
  die 9 "versionCode 门禁不通过: 注入 $VC,APK 实际 '${vc_actual:-<空>}' ($pick)"
fi

final=$pick
if [[ -n $OUT_DIR ]]; then
  mkdir -p "$OUT_DIR"
  cp -f "$pick" "$OUT_DIR/"
  final=$(cd "$OUT_DIR" && pwd -P)/$(basename "$pick")
fi
apk_size=$(wc -c <"$final" | tr -d ' ')
apk_sha=$(file_sha256 "$final")

log "产物: $final (module=$module_rel variant=${variant:-?} package=$pkg versionCode=${vc_actual:-<空>} versionName=${vn:-<空>} abi=${abis:-<无>})"
jq -cn \
  --arg apk "$final" --argjson apk_size "$apk_size" --arg apk_sha256 "$apk_sha" --arg pkg "$pkg" \
  --arg vc "$vc_actual" --arg vn "$vn" --arg minsdk "$minsdk" --arg targetsdk "$targetsdk" --arg abis "$abis" \
  --arg mod "$module_rel" --arg variant "$variant" --arg meta "$meta" \
  '{apk:$apk, apk_size:$apk_size, apk_sha256:$apk_sha256, package:$pkg,
    version_code:($vc|tonumber? // null), version_name:(if $vn=="" then null else $vn end),
    min_sdk:($minsdk|tonumber? // null), target_sdk:($targetsdk|tonumber? // null),
    native_code:(if $abis=="" then null else $abis end), "module":$mod, variant:(if $variant=="" then null else $variant end),
    output_metadata:$meta}'
