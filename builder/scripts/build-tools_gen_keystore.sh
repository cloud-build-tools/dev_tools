#!/usr/bin/env bash
# Copyright (c) 2026 ByteDance Ltd. and/or its affiliates.
# SPDX-License-Identifier: Apache-2.0
#
# Licensed under the Apache License, Version 2.0; see LICENSE at the repository root.
# Third-party components and licenses: see THIRD-PARTY.md.

# build-tools_gen_keystore.sh — 为创作者账号生成平台托管的签名 keystore(PKCS12)。首签懒生成时由打包机调用。
#
# 用法:
#   KS_PASS=<服务端随机生成的密码> build-tools_gen_keystore.sh --github-name <name> --out <path.p12> \
#       [--alias build-tools] [--org Build Tools] [--validity-days 10000] [--key-size 2048]
#
# 约定(调研库 android-managed-signing 第五十四轮候选默认值):
#   PKCS12 / RSA 2048 / SHA256withRSA / 10000 天 / alias=build-tools / DN="CN=<github-name>, O=Build Tools"
#   密码只经环境变量 KS_PASS 注入(keytool -storepass:env),不出现在命令行,防 ps 泄露。
#   输出文件已存在时拒绝覆盖(退出码 4,ln 原子落位)——防止并发首签或误调用把已有钥匙盖掉;
#   「先查账号有无钥匙、账号→keystore 唯一约束」等状态逻辑由服务端实现,本脚本无状态。
# 依赖: JDK 17(keytool)、jq。
# 输出:
#   stdout 一行 JSON(jq 序列化):keystore 绝对路径、alias、证书 SHA-256 / SHA-1 指纹(冒号大写 + 纯 hex 小写)、DN、有效期,供服务端入库。
#   诊断信息全部走 stderr。
# 退出码:
#   0 成功 | 2 参数错误 | 3 KS_PASS 未设置或不足 8 位 | 4 输出文件已存在(拒绝覆盖)
#   5 keytool / jq 不可用 | 6 keytool 生成失败 | 7 证书指纹读取失败
set -euo pipefail

ALIAS="build-tools"
ORG="Build Tools"
VALIDITY_DAYS=10000
KEY_SIZE=2048
GITHUB_NAME=""
OUT=""

log() { printf '[gen-keystore] %s\n' "$*" >&2; }
die() { local code=$1; shift; log "$*"; exit "$code"; }
usage() {
  cat >&2 <<'USAGE'
用法: KS_PASS=<密码> build-tools_gen_keystore.sh --github-name <name> --out <path.p12> [--alias build-tools] [--org Build Tools] [--validity-days 10000] [--key-size 2048]
退出码: 0 成功 | 2 参数 | 3 KS_PASS | 4 输出已存在 | 5 无 keytool/jq | 6 生成失败 | 7 指纹读取失败
USAGE
  exit 2
}
has_control_chars() { [[ $1 == *[[:cntrl:]]* ]]; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --github-name|--out|--alias|--org|--validity-days|--key-size)
      [[ $# -ge 2 ]] || die 2 "$1 缺少参数"
      case "$1" in
        --github-name) GITHUB_NAME=$2 ;;
        --out) OUT=$2 ;;
        --alias) ALIAS=$2 ;;
        --org) ORG=$2 ;;
        --validity-days) VALIDITY_DAYS=$2 ;;
        --key-size) KEY_SIZE=$2 ;;
      esac
      shift 2 ;;
    -h|--help) usage ;;
    *) log "未知参数: $1"; usage ;;
  esac
done

[[ -n $GITHUB_NAME ]] || die 2 "--github-name 必填"
[[ $GITHUB_NAME =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,37}[A-Za-z0-9])?$ ]] \
  || die 2 "github name 非法(仅字母数字与中划线,首尾不能是中划线,至多 39 字符): $GITHUB_NAME"
[[ -n $OUT ]] || die 2 "--out 必填"
! has_control_chars "$OUT" || die 2 "--out 路径含控制字符,拒绝"
[[ $ALIAS =~ ^[A-Za-z0-9_.-]+$ ]] || die 2 "alias 非法: $ALIAS"
[[ $ORG =~ ^[A-Za-z0-9][A-Za-z0-9\ ._-]*$ ]] || die 2 "org 非法(不接受逗号等 DN 分隔符): $ORG"
[[ $VALIDITY_DAYS =~ ^[0-9]+$ && $VALIDITY_DAYS -ge 1 ]] || die 2 "validity-days 必须是正整数"
[[ $KEY_SIZE =~ ^(2048|3072|4096)$ ]] || die 2 "key-size 只接受 2048/3072/4096"
[[ -n ${KS_PASS:-} ]] || die 3 "KS_PASS 未设置(密码只经环境变量注入)"
[[ ${#KS_PASS} -ge 8 ]] || die 3 "KS_PASS 至少 8 位"
[[ ! -e $OUT ]] || die 4 "输出文件已存在,拒绝覆盖: $OUT"

command -v jq >/dev/null 2>&1 || die 5 "找不到 jq(JSON 输出依赖)"
KEYTOOL=$(command -v keytool 2>/dev/null || true)
if [[ -z $KEYTOOL && -n ${JAVA_HOME:-} && -x ${JAVA_HOME}/bin/keytool ]]; then KEYTOOL=${JAVA_HOME}/bin/keytool; fi
[[ -n $KEYTOOL ]] || die 5 "找不到 keytool(需要 JDK 17)"
# 强制英文输出,保证后面的指纹/有效期解析不受 locale 影响。
KT=("$KEYTOOL" -J-Duser.language=en -J-Duser.country=US)

out_dir=$(dirname "$OUT")
mkdir -p "$out_dir"
umask 077
export KS_PASS

# 先生成到同目录临时文件,再用 ln 原子落位:目标已存在则 ln 失败,不会覆盖已有钥匙。
tmp=$(mktemp "$out_dir/.build-tools-ks.XXXXXX")
trap 'rm -f "$tmp"' EXIT
rm -f "$tmp"
if ! "${KT[@]}" -genkeypair -storetype PKCS12 -keystore "$tmp" \
      -storepass:env KS_PASS -keypass:env KS_PASS \
      -alias "$ALIAS" -keyalg RSA -keysize "$KEY_SIZE" -sigalg SHA256withRSA \
      -validity "$VALIDITY_DAYS" -dname "CN=${GITHUB_NAME}, O=${ORG}" >&2; then
  die 6 "keytool 生成失败"
fi
ln "$tmp" "$OUT" 2>/dev/null || die 4 "输出文件已存在(并发生成?),拒绝覆盖: $OUT"
rm -f "$tmp"
trap - EXIT

listing=$("${KT[@]}" -list -v -keystore "$OUT" -storepass:env KS_PASS -alias "$ALIAS" 2>/dev/null) \
  || { rm -f "$OUT"; die 7 "读取证书失败,已删除产物"; }
sha256=$(awk -F': ' '/^[[:space:]]*SHA256:/{print $2; exit}' <<<"$listing")
sha1=$(awk -F': ' '/^[[:space:]]*SHA1:/{print $2; exit}' <<<"$listing")
valid_until=$(sed -n 's/^Valid from: .* until: //p' <<<"$listing" | head -1)
owner=$(sed -n 's/^Owner: //p' <<<"$listing" | head -1)
[[ $sha256 =~ ^([0-9A-F]{2}:){31}[0-9A-F]{2}$ ]] || { rm -f "$OUT"; die 7 "无法解析 SHA-256 指纹,已删除产物"; }
sha256_hex=$(printf '%s' "$sha256" | tr -d ':' | tr 'A-F' 'a-f')

abs=$(cd "$out_dir" && pwd -P)/$(basename "$OUT")
log "keystore 已生成: $abs (alias=$ALIAS, SHA-256=$sha256)"
jq -cn \
  --arg keystore "$abs" --arg alias "$ALIAS" --argjson key_size "$KEY_SIZE" --arg dname "$owner" \
  --arg valid_until "$valid_until" --arg sha256 "$sha256" --arg sha256_hex "$sha256_hex" --arg sha1 "$sha1" \
  '{keystore:$keystore, store_type:"PKCS12", alias:$alias, key_alg:"RSA", key_size:$key_size, sig_alg:"SHA256withRSA",
    dname:$dname, valid_until:$valid_until, sha256:$sha256, sha256_hex:$sha256_hex, sha1:$sha1}'
