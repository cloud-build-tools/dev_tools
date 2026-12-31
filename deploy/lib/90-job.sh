#!/usr/bin/env bash
#
# Copyright (c) 2026 ByteDance Ltd. and/or its affiliates.
# SPDX-License-Identifier: Apache-2.0
#
# Licensed under the Apache License, Version 2.0; see LICENSE at the repository root.
# Third-party components and licenses: see THIRD-PARTY.md.

# 阶段 job / job-script：创建 Jenkins Job、替换内联 Pipeline 脚本
# 为什么不用 POST config.xml 更新：该实例实测返回 500，还会连带冲掉参数定义，
# 正确路径是 /scriptText + CpsFlowDefinition（脚本用 base64 分片写入服务器临时文件）。

JENKINS_JAR=""

jenkins_url() { printf '%s' "${JENKINS_URL%/}"; }

jenkins_auth() { printf '%s:%s' "$JENKINS_ADMIN_USER" "$JENKINS_ADMIN_PASSWORD"; }

jenkins_prepare_session() {
  JENKINS_JAR="$STATE_DIR/jenkins.cookies"
  [ "$DRY_RUN" = "1" ] && return 0
  curl -sS -c "$JENKINS_JAR" -u "$(jenkins_auth)" "$(jenkins_url)/crumbIssuer/api/json" >/dev/null \
    || warn "取 crumb 失败（可能已关闭 CSRF 或地址不通）"
  crumb=$(curl -sS -b "$JENKINS_JAR" -u "$(jenkins_auth)" "$(jenkins_url)/crumbIssuer/api/json" \
          | sed -n 's/.*"crumb":"\([^"]*\)".*/\1/p')
  crumb_field=$(curl -sS -b "$JENKINS_JAR" -u "$(jenkins_auth)" "$(jenkins_url)/crumbIssuer/api/json" \
          | sed -n 's/.*"crumbRequestField":"\([^"]*\)".*/\1/p')
  [ -n "$crumb" ] && [ -n "$crumb_field" ] || { warn "无 crumb，后续 POST 可能 403"; crumb=""; crumb_field=""; }
}

jenkins_post() { # path data...
  local path=$1; shift
  local args=(-sS -b "$JENKINS_JAR" -c "$JENKINS_JAR" -u "$(jenkins_auth)")
  [ -n "${crumb:-}" ] && args+=(-H "$crumb_field: $crumb")
  curl "${args[@]}" "$@" "$(jenkins_url)$path"
}

job_phase() {
  step "创建 Jenkins Job"
  require_vars JENKINS_URL JENKINS_ADMIN_USER JENKINS_ADMIN_PASSWORD JOB_NAME
  local cfg="$SCRIPT_DIR/artifacts/job_config.xml"
  if [ ! -f "$cfg" ]; then
    # 仓库公开版本不带完整业务 Job 定义（内含回调地址与业务字段），退化到最小定义：
    # 只定义 7 个参数 + 占位脚本，job-script 阶段再把真正的 Jenkinsfile 推上去。
    cfg="$STATE_DIR/job_config.generated.xml"
    render "$SCRIPT_DIR/manifests/job_config.min.xml.tpl" > "$cfg"
    warn "未找到 artifacts/job_config.xml，改用最小 Job 定义（脚本需 job-script 阶段注入）"
  fi
  jenkins_prepare_session

  if curl -sS -o /dev/null -w '%{http_code}' -b "$JENKINS_JAR" -u "$(jenkins_auth)" \
       "$(jenkins_url)/job/$JOB_NAME/api/json" 2>/dev/null | grep -q '^200$'; then
    ok "Job 已存在 ${JOB_NAME}，跳过创建（脚本更新用 job-script 阶段）"
    return 0
  fi
  if [ "$DRY_RUN" = "1" ]; then
    printf '%s[dry-run] POST /createItem?name=%s with %s%s\n' "$C_DIM" "$JOB_NAME" "$cfg" "$C_OFF"
    return 0
  fi
  local code
  code=$(jenkins_post "/createItem?name=$JOB_NAME" \
         -H 'Content-Type: application/xml' --data-binary "@$cfg" -o /dev/null -w '%{http_code}')
  case "$code" in
    200|201) ok "Job 创建成功 $JOB_NAME" ;;
    *) die "Job 创建失败 HTTP ${code}（检查是否重名、crumb、权限）" ;;
  esac
  record_created "jenkins-job $JOB_NAME"
  hint "门禁：只创建不触发，回读 nextBuildNumber=1、builds 为空、参数个数正确后再跑"
}

job_script_phase() {
  step "替换 Job 内联脚本（/scriptText + CpsFlowDefinition）"
  require_vars JENKINS_URL JENKINS_ADMIN_USER JENKINS_ADMIN_PASSWORD JOB_NAME
  local groovy="${JOB_SCRIPT_FILE:-}"
  if [ -z "$groovy" ]; then
    if [ -f "$REPO_DIR/jenkins/Jenkinsfile.build-tools-android-build.groovy" ]; then
      groovy="$REPO_DIR/jenkins/Jenkinsfile.build-tools-android-build.groovy"
      hint "脚本来源：仓库 ${REPO_REF} 的 jenkins/ 目录"
    else
      groovy="$SCRIPT_DIR/artifacts/Jenkinsfile.aws.groovy"
    fi
  fi
  [ -f "$groovy" ] || die "脚本不存在：$groovy
      仓库副本：$REPO_DIR/jenkins/Jenkinsfile.build-tools-android-build.groovy
      或设置 JOB_SCRIPT_FILE 指向本地文件"
  [ "$DRY_RUN" = "1" ] && { printf '%s[dry-run] push %s -> job %s%s\n' "$C_DIM" "$groovy" "$JOB_NAME" "$C_OFF"; return 0; }

  jenkins_prepare_session
  local remote=/tmp/build-tools-job-${JOB_NAME}.b64
  local sha b64 len
  sha=$(shasum -a 256 "$groovy" 2>/dev/null | awk '{print $1}' || sha256sum "$groovy" | awk '{print $1}')
  b64=$(base64 < "$groovy" | tr -d '\n')
  len=${#b64}

  # 1) 清空远端临时文件
  jenkins_post /scriptText --data-urlencode "script=new File('$remote').text = ''; println 'RESET'" >/dev/null

  # 2) 分片追加（每片 30000 字符，避免单请求过大）
  local off=0 chunk n=0
  while [ $off -lt $len ]; do
    chunk=${b64:$off:30000}
    off=$((off + 30000)); n=$((n + 1))
    local resp
    resp=$(jenkins_post /scriptText \
      --data-urlencode "script=new File('$remote') << '$chunk'; println 'CHUNK_OK'")
    echo "$resp" | grep -q CHUNK_OK || die "第 $n 片写入失败"
    printf '%s       写入分片 %s（%s 字符）%s\n' "$C_DIM" "$n" "${#chunk}" "$C_OFF"
  done

  # 3) 解码并替换 flow definition
  local groovy_script
  groovy_script=$(cat <<GROOVY
def f = new File('$remote')
def s = new String(Base64.decoder.decode(f.text), 'UTF-8')
def job = Jenkins.instance.getItem('$JOB_NAME')
if (job == null) { println 'ERR job not found'; return }
job.setDefinition(new org.jenkinsci.plugins.workflow.cps.CpsFlowDefinition(s, false))
job.save()
println 'SET_OK len=' + s.length()
GROOVY
)
  local resp
  resp=$(jenkins_post /scriptText --data-urlencode "script=$groovy_script")
  echo "$resp" | grep -q SET_OK || die "替换 flow definition 失败：$(echo "$resp" | head -c 300)"
  ok "脚本已替换（本地 ${#b64} base64 字符）"

  # 4) 回读校验长度：Jenkins 的 script.length() 是字符数，本地要用 wc -m 比，
  #    用 wc -c（字节）或 ${#变量}（那只是文件路径长度）都会误报
  local live_len local_chars local_bytes
  local_chars=$(wc -m < "$groovy" | tr -d ' ')
  local_bytes=$(wc -c < "$groovy" | tr -d ' ')
  live_len=$(jenkins_post /scriptText --data-urlencode \
    "script=println Jenkins.instance.getItem('$JOB_NAME').getDefinition().script.length()" \
    | grep -oE '[0-9]{4,}' | tail -1)
  if [ -n "$live_len" ] && [ "$live_len" = "$local_chars" ]; then
    ok "服务端脚本长度校验一致 ${live_len} 字符（本地 ${local_chars} 字符 / ${local_bytes} 字节，sha256 ${sha:0:16}）"
  else
    warn "服务端脚本长度 ${live_len:-未知}，本地 ${local_chars} 字符：分片写入可能不完整，重跑本阶段"
  fi
  hint "新脚本第一次执行会因 script-security 审批失败：推到 /script 的审批脚本批准一次即可（SOP 11.6 #2）"
}
