#!/usr/bin/env bash
# Copyright (c) 2026 ByteDance Ltd. and/or its affiliates.
# SPDX-License-Identifier: Apache-2.0
#
# Licensed under the Apache License, Version 2.0; see LICENSE at the repository root.
# Third-party components and licenses: see THIRD-PARTY.md.

# build-tools_sign_apk.sh — 用平台托管 keystore 给 APK 签名:zipalign → apksigner(v1+v2+v3) → verify → 指纹比对。
#
# 用法:
#   KS_PASS=<密码> build-tools_sign_apk.sh --in <unsigned.apk> --keystore <ks.p12> --out <signed.apk> \
#       [--alias build-tools] [--expected-fp <SHA-256,冒号分隔或纯 hex 均可>] [--force]
#
# 约束:
#   zipalign 必须在签名之前(v2 起对整文件签名,签后再动布局即作废);apksigner 一次产出 v1+v2+v3,v4(.idsig)关闭;
#   禁用 jarsigner(只有 v1,targetSdk 30+ 装不上);密码只经 KS_PASS 环境变量注入(apksigner --ks-pass env:)。
#   签名与验签都在 --out 同目录的临时文件上完成,只有验签通过(且指纹比对通过)才落到 --out;任一步失败都不留产物。
#   无 --force 时用 ln 原子落位,--out 已存在即退出码 4,不覆盖;并发写同一路径最多一个成功。
#   --expected-fp 传服务端库中该创作者的证书指纹,不符即退出码 8 并丢弃产物(防取错钥匙 / 签名步骤被篡改)。
# 依赖: build-tools(zipalign / apksigner / aapt,PATH 或 ANDROID_HOME 自动发现)、jq。
# 输出:
#   stdout 一行 JSON(jq 序列化):产物绝对路径、大小、文件 SHA-256、实签证书 SHA-256(冒号大写 + hex)、签名者 DN、
#   v1/v2/v3 是否已写入、包名 / versionCode / versionName(aapt 可用时,否则 null)。诊断信息走 stderr。
# 退出码:
#   0 成功 | 2 参数错误 | 3 KS_PASS 未设置 | 4 输入不存在 / 输出已存在(无 --force)
#   5 工具缺失(zipalign / apksigner / jq) | 6 zipalign 或签名失败(含 keystore 密码错误) | 7 验签失败 | 8 指纹不符(产物已丢弃)
set -euo pipefail

IN=""; KS=""; OUT=""; ALIAS="build-tools"; EXPECTED=""; FORCE=0

log() { printf '[sign-apk] %s\n' "$*" >&2; }
die() { local code=$1; shift; log "$*"; exit "$code"; }
usage() {
  cat >&2 <<'USAGE'
用法: KS_PASS=<密码> build-tools_sign_apk.sh --in <unsigned.apk> --keystore <ks.p12> --out <signed.apk> [--alias build-tools] [--expected-fp <SHA-256>] [--force]
退出码: 0 成功 | 2 参数 | 3 KS_PASS | 4 输入/输出路径问题 | 5 工具缺失 | 6 签名失败 | 7 验签失败 | 8 指纹不符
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

while [[ $# -gt 0 ]]; do
  case "$1" in
    --in|--keystore|--out|--alias|--expected-fp)
      [[ $# -ge 2 ]] || die 2 "$1 缺少参数"
      case "$1" in
        --in) IN=$2 ;; --keystore) KS=$2 ;; --out) OUT=$2 ;; --alias) ALIAS=$2 ;; --expected-fp) EXPECTED=$2 ;;
      esac
      shift 2 ;;
    --force) FORCE=1; shift ;;
    -h|--help) usage ;;
    *) log "未知参数: $1"; usage ;;
  esac
done

[[ -n $IN && -n $KS && -n $OUT ]] || { log "--in / --keystore / --out 必填"; usage; }
for p in "$IN" "$KS" "$OUT"; do ! has_control_chars "$p" || die 2 "路径含控制字符,拒绝: $p"; done
[[ $ALIAS =~ ^[A-Za-z0-9_.-]+$ ]] || die 2 "alias 非法: $ALIAS"
exp_hex=""
if [[ -n $EXPECTED ]]; then
  exp_hex=$(printf '%s' "$EXPECTED" | tr -d ': ' | tr 'A-F' 'a-f')
  [[ $exp_hex =~ ^[0-9a-f]{64}$ ]] || die 2 "--expected-fp 不是合法的 SHA-256 指纹: $EXPECTED"
fi
[[ -f $IN ]] || die 4 "输入 APK 不存在: $IN"
[[ -f $KS ]] || die 4 "keystore 不存在: $KS"
[[ -n ${KS_PASS:-} ]] || die 3 "KS_PASS 未设置(密码只经环境变量注入)"

command -v jq >/dev/null 2>&1 || die 5 "找不到 jq(JSON 输出依赖)"
ZIPALIGN=$(find_tool zipalign) || die 5 "找不到 zipalign(设置 ANDROID_HOME 或把 build-tools 加入 PATH)"
APKSIGNER=$(find_tool apksigner) || die 5 "找不到 apksigner(设置 ANDROID_HOME 或把 build-tools 加入 PATH)"
AAPT=$(find_tool aapt 2>/dev/null || true)

out_dir=$(dirname "$OUT")
mkdir -p "$out_dir"
in_abs=$(cd "$(dirname "$IN")" && pwd -P)/$(basename "$IN")
out_abs=$(cd "$out_dir" && pwd -P)/$(basename "$OUT")
[[ $in_abs != "$out_abs" ]] || die 2 "--in 与 --out 不能是同一文件"
if [[ -e $OUT && $FORCE -ne 1 ]]; then die 4 "输出文件已存在(如需覆盖加 --force): $OUT"; fi

umask 022
tmpdir=$(mktemp -d "$out_dir/.build-tools-sign.XXXXXX")
trap 'rm -rf "$tmpdir"' EXIT
aligned=$tmpdir/aligned.apk
signed=$tmpdir/signed.apk

log "zipalign: $ZIPALIGN"
"$ZIPALIGN" -p -f 4 "$IN" "$aligned" >&2 || die 6 "zipalign 失败"

log "apksigner sign: $APKSIGNER (alias=$ALIAS)"
export KS_PASS
if ! "$APKSIGNER" sign \
      --ks "$KS" --ks-key-alias "$ALIAS" --ks-pass env:KS_PASS --key-pass env:KS_PASS \
      --v1-signing-enabled true --v2-signing-enabled true --v3-signing-enabled true --v4-signing-enabled false \
      --out "$signed" "$aligned" >&2; then
  die 6 "apksigner 签名失败(检查 keystore / alias / KS_PASS)"
fi

verify_out=$("$APKSIGNER" verify --verbose --print-certs "$signed" 2>&1) \
  || { printf '%s\n' "$verify_out" >&2; die 7 "验签失败,已丢弃产物"; }
grep -q '^Verifies' <<<"$verify_out" || { printf '%s\n' "$verify_out" >&2; die 7 "验签未通过,已丢弃产物"; }
actual_hex=$(awk '/certificate SHA-256 digest:/{print tolower($NF); exit}' <<<"$verify_out")
[[ $actual_hex =~ ^[0-9a-f]{64}$ ]] || { printf '%s\n' "$verify_out" >&2; die 7 "无法解析实签证书指纹,已丢弃产物"; }
signer_dn=$(sed -n 's/^Signer #1 certificate DN: //p' <<<"$verify_out" | head -1)
# 默认 verify 只报告对该 APK minSdk 有效的方案(minSdk>=28 时只报 v3、v1/v2 显示 false);
# 用 --min-sdk-version 21 再查一次,如实报告 v1/v2/v3 是否都已写入。
schemes_out=$("$APKSIGNER" verify --verbose --min-sdk-version 21 "$signed" 2>/dev/null || true)
[[ -n $schemes_out ]] || schemes_out=$verify_out
v1=$(sed -n 's/^Verified using v1 scheme.*: //p' <<<"$schemes_out" | head -1)
v2=$(sed -n 's/^Verified using v2 scheme.*: //p' <<<"$schemes_out" | head -1)
v3=$(sed -n 's/^Verified using v3 scheme (APK Signature Scheme v3): //p' <<<"$schemes_out" | head -1)
[[ $v1 == true ]] || v1=false; [[ $v2 == true ]] || v2=false; [[ $v3 == true ]] || v3=false
[[ $v2 == true || $v3 == true ]] || { printf '%s\n' "$schemes_out" >&2; die 7 "v2/v3 签名均未生效(v1=$v1 v2=$v2 v3=$v3),已丢弃产物"; }

if [[ -n $exp_hex && $actual_hex != "$exp_hex" ]]; then
  die 8 "实签证书指纹与预期不符,已丢弃产物 (expected=$exp_hex actual=$actual_hex)"
fi
"$ZIPALIGN" -c 4 "$signed" >/dev/null 2>&1 || die 7 "签名后对齐校验失败,已丢弃产物"

# 发布:无 --force 时用 ln 原子落位(临时目录与 --out 同目录),目标已存在即失败,不会覆盖别的任务的产物。
if [[ $FORCE -eq 1 ]]; then
  mv -f "$signed" "$OUT"
else
  ln "$signed" "$OUT" 2>/dev/null || die 4 "输出文件已存在(并发写入?),拒绝覆盖: $OUT"
  rm -f "$signed"
fi
actual_colon=$(printf '%s' "$actual_hex" | tr 'a-f' 'A-F' | sed 's/../&:/g; s/:$//')

pkg=""; vc=""; vn=""
if [[ -n $AAPT ]]; then
  badging=$("$AAPT" dump badging "$OUT" 2>/dev/null || true)
  pkg=$(sed -n "s/^package: name='\([^']*\)'.*/\1/p" <<<"$badging" | head -1)
  vc=$(sed -n "s/^package:.* versionCode='\([^']*\)'.*/\1/p" <<<"$badging" | head -1)
  vn=$(sed -n "s/^package:.* versionName='\([^']*\)'.*/\1/p" <<<"$badging" | head -1)
fi
apk_size=$(wc -c <"$OUT" | tr -d ' ')
apk_sha=$(file_sha256 "$OUT")
log "签名完成: $out_abs (cert SHA-256=$actual_colon, v1=$v1 v2=$v2 v3=$v3)"
jq -cn \
  --arg apk "$out_abs" --argjson apk_size "$apk_size" --arg apk_sha256 "$apk_sha" \
  --arg cert "$actual_colon" --arg cert_hex "$actual_hex" --arg signer_dn "$signer_dn" \
  --argjson v1 "$v1" --argjson v2 "$v2" --argjson v3 "$v3" \
  --arg pkg "$pkg" --arg vc "$vc" --arg vn "$vn" \
  '{apk:$apk, apk_size:$apk_size, apk_sha256:$apk_sha256, cert_sha256:$cert, cert_sha256_hex:$cert_hex,
    signer_dn:(if $signer_dn=="" then null else $signer_dn end), v1:$v1, v2:$v2, v3:$v3,
    package:(if $pkg=="" then null else $pkg end), version_code:($vc|tonumber? // null),
    version_name:(if $vn=="" then null else $vn end)}'
