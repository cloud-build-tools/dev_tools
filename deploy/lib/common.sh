#!/usr/bin/env bash
#
# Copyright (c) 2026 ByteDance Ltd. and/or its affiliates.
# SPDX-License-Identifier: Apache-2.0
#
# Licensed under the Apache License, Version 2.0; see LICENSE at the repository root.
# Third-party components and licenses: see THIRD-PARTY.md.

# Build Tools AWS 部署脚本 —— 公共库
# 提供：日志、dry-run 执行封装、状态文件、模板渲染、轮询

DRY_RUN=${DRY_RUN:-0}
ASSUME_YES=${ASSUME_YES:-0}
STATE_DIR=${STATE_DIR:-}

if [ -t 1 ]; then
  C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'
  C_CYN=$'\033[36m'; C_DIM=$'\033[2m'; C_OFF=$'\033[0m'
else
  C_RED=; C_GRN=; C_YEL=; C_CYN=; C_DIM=; C_OFF=
fi

# 所有日志一律走 stderr：函数用 stdout 回传 ID（$(ensure_subnet ...)），
# 若 ok/run 写 stdout 会被一起捕获成脏值
log()  { printf '%s>>> %s%s\n' "$C_CYN" "$*" "$C_OFF" >&2; }
step() { printf '\n%s=== %s ===%s\n' "$C_CYN" "$*" "$C_OFF" >&2; }
ok()   { printf '%s[ok]%s %s\n' "$C_GRN" "$C_OFF" "$*" >&2; }
warn() { printf '%s[warn]%s %s\n' "$C_YEL" "$C_OFF" "$*" >&2; }
die()  { printf '%s[fail]%s %s\n' "$C_RED" "$C_OFF" "$*" >&2; exit 1; }
hint() { printf '%s       %s%s\n' "$C_DIM" "$*" "$C_OFF" >&2; }

have() { command -v "$1" >/dev/null 2>&1; }

# run <cmd...>：dry-run 时只打印
run() {
  if [ "$DRY_RUN" = "1" ]; then
    printf '%s[dry-run] %s%s\n' "$C_DIM" "$*" "$C_OFF" >&2
    return 0
  fi
  # 统一把被调命令的 stdout 转到 stderr：run 只用于“副作用类”调用，
  # 返回值由调用方用 $(awsr ...) 单独取；否则 JSON/ID 会污染上层 $(...) 捕获结果
  "$@" >&2
}

# runsh "<shell string>"：需要管道/重定向时用
runsh() {
  if [ "$DRY_RUN" = "1" ]; then
    cat >/dev/null 2>&1 || true   # 必须吞掉管道输入，否则上游 render 收到 SIGPIPE
    printf '%s[dry-run] %s%s\n' "$C_DIM" "$1" "$C_OFF" >&2
    return 0
  fi
  bash -c "$1"
}

confirm() {
  [ "$ASSUME_YES" = "1" ] && return 0
  local ans
  read -r -p "$1 [y/N] " ans </dev/tty || return 1
  [ "$ans" = "y" ] || [ "$ans" = "Y" ]
}

awsr() { aws --region "$AWS_REGION" "$@"; }

# 读状态：各阶段把新建资源的 ID 写进 state.env，供后续阶段复用
state_init() {
  [ -n "$STATE_DIR" ] || STATE_DIR="$SCRIPT_DIR/.state"
  mkdir -p "$STATE_DIR"
  if [ -f "$STATE_DIR/state.env" ]; then
    set -a; . "$STATE_DIR/state.env"; set +a
  fi
}

state_set() { # state_set KEY VALUE
  local k=$1 v=$2
  export "$k=$v"
  touch "$STATE_DIR/state.env"
  # %q 保证值里的空格/制表符/引号在回读时不被 shell 拆开
  if grep -q "^$k=" "$STATE_DIR/state.env" 2>/dev/null; then
    grep -v "^$k=" "$STATE_DIR/state.env" > "$STATE_DIR/state.env.tmp" || true
    printf '%s=%q\n' "$k" "$v" >> "$STATE_DIR/state.env.tmp"
    mv "$STATE_DIR/state.env.tmp" "$STATE_DIR/state.env"
  else
    printf '%s=%q\n' "$k" "$v" >> "$STATE_DIR/state.env"
  fi
}

record_created() { # 记录本次部署创建的资源，便于回滚核对
  printf '%s\t%s\n' "$(date '+%F %T')" "$*" >> "$STATE_DIR/created.log"
}

ensure_account_id() {
  [ -n "${AWS_ACCOUNT_ID:-}" ] && return 0
  AWS_ACCOUNT_ID=$(awsr sts get-caller-identity --query Account --output text 2>/dev/null || true)
  if [ -z "$AWS_ACCOUNT_ID" ]; then
    if [ "$DRY_RUN" = "1" ]; then
      AWS_ACCOUNT_ID=000000000000
      warn "dry-run：账号未取到，用占位 000000000000 演示 ARN 拼接"
    else
      die "无法取到 AWS 账号（检查凭据）：aws sts get-caller-identity"
    fi
  fi
  export AWS_ACCOUNT_ID
}

require_vars() {
  local missing=() v val
  for v in "$@"; do
    eval "val=\${$v:-}"
    [ -n "$val" ] || missing+=("$v")
  done
  if [ ${#missing[@]} -gt 0 ]; then
    die "缺少必填参数：${missing[*]}（在 build-tools.env 里补齐，或参考 README 参数表）"
  fi
}

# 模板渲染：把 @@VAR@@ 替换为环境变量值
render() { # render file
  # 以“模板里出现的占位符”为准替换，而不是拿环境变量去撞白名单前缀：
  # 白名单一旦漏了某个变量（历史上漏了 STORAGE_CLASS），占位符会原样进 YAML，
  # `@@STORAGE_CLASS@@` 以 @ 开头会让 kubectl 直接报 yaml: line 4 解析失败。
  local f=$1 out ph var val
  [ -f "$f" ] || die "模板不存在：$f"
  out=$(cat "$f")
  for ph in $(grep -o '@@[A-Z0-9_]\+@@' "$f" | sort -u); do
    var=${ph#@@}; var=${var%@@}
    val=${!var:-}
    [ -n "$val" ] || warn "模板 $(basename "$f") 的占位符 $ph 没有对应变量，将渲染为空"
    out=${out//$ph/$val}
  done
  printf '%s\n' "$out"
}

# wait_until "<描述>" <超时秒> <检查命令...>
wait_until() {
  local desc=$1 timeout=$2; shift 2
  local waited=0 interval=5
  if [ "$DRY_RUN" = "1" ]; then
    printf '%s[dry-run] wait_until "%s" (<=%ss)%s\n' "$C_DIM" "$desc" "$timeout" "$C_OFF" >&2
    return 0
  fi
  while true; do
    if "$@" >/dev/null 2>&1; then ok "$desc"; return 0; fi
    [ "$waited" -ge "$timeout" ] && die "等待超时（${timeout}s）：$desc"
    sleep "$interval"
    waited=$((waited + interval))
    printf '%s       ... %ss / %ss  %s%s\n' "$C_DIM" "$waited" "$timeout" "$desc" "$C_OFF" >&2
  done
}

kw() { kubectl --context "$KUBECTL_CONTEXT" "$@"; }

kubeconfig_init() {
  if [ "$DRY_RUN" = "1" ]; then return 0; fi
  awsr eks update-kubeconfig --name "$CLUSTER_NAME" --alias "$KUBECTL_CONTEXT" >/dev/null \
    || die "取 kubeconfig 失败，检查 IAM 权限与集群是否存在"
  ok "kubeconfig -> context $KUBECTL_CONTEXT"
}
