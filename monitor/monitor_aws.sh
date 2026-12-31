#!/usr/bin/env bash
# Copyright (c) 2026 ByteDance Ltd. and/or its affiliates.
# SPDX-License-Identifier: Apache-2.0
#
# Licensed under the Apache License, Version 2.0; see LICENSE at the repository root.
# Third-party components and licenses: see THIRD-PARTY.md.

# Jenkins 失败构建扫描 + 飞书告警（按完成时间窗口 + state 辅助去重）
# 依赖: curl, jq, openssl(仅飞书签名模式需要)
#
# 必填环境变量:
#   JENKINS_URL      Jenkins 地址（https://...，不要带结尾斜杠）
#   JENKINS_USER     Jenkins 用户名，建议只读专用账号
#   JENKINS_TOKEN    该账号的 API Token
#   FEISHU_WEBHOOK   飞书机器人 webhook 完整地址（含 hook token）
# 可选环境变量:
#   FEISHU_SECRET    机器人签名校验 secret，未开启签名则不设
#   JOB_FILTER       逗号分隔的 job 列表，留空表示扫描全部 job
#   LOOKBACK_MINUTES 扫描最近 N 分钟完成的构建，默认 6
#   STATE_FILE       已告警记录文件，默认 /tmp/jenkins_fail_alerts.state
#
# 安全约定: 以上凭据只允许通过 K8s Secret / CI 凭据注入，禁止硬编码进仓库；
#          任何值一旦进过 Git 历史，视为已泄露，需要先轮换再改代码。
set -uo pipefail


# ========== 配置区 ==========
# 凭据一律从环境变量读取，禁止写进仓库、命令行参数或日志。
# 生产环境用 K8s Secret（envFrom / secretKeyRef）或 CI 凭据注入；本地调试自行 export。
require_env() {
    local name="$1" hint="$2" val="${!name-}"
    if [ -n "$val" ]; then
        return 0
    fi
    printf '[config] 缺少环境变量 %s：%s\n' "$name" "$hint" >&2
    exit 2
}

require_env JENKINS_URL    "Jenkins 地址，例如 https://build-tools-jenkins.example.com"
require_env JENKINS_USER   "Jenkins 用户名（建议用只读专用账号，不要用 admin）"
require_env JENKINS_TOKEN  "Jenkins API Token（用户 → 设置 → API Token 生成）"
require_env FEISHU_WEBHOOK "飞书机器人 webhook 完整地址"

JENKINS_URL="${JENKINS_URL%/}"
FEISHU_SECRET="${FEISHU_SECRET:-}"                          # 机器人签名校验 secret，未开启签名则留空
JOB_FILTER="${JOB_FILTER:-}"                                # 逗号分隔的 job 列表，留空 = 扫描全部
LOOKBACK_MINUTES="${LOOKBACK_MINUTES:-6}"                  # 扫描最近 N 分钟内的失败构建
STATE_FILE="${STATE_FILE:-/tmp/jenkins_fail_alerts.state}"  # 已告警记录（防止重复推送）
# ============================

feishu_send() {
    local job="$1" num="$2" result="$3" url="$4" reason="$5" task_id="$6"
    local ts sign sign_key
    ts=$(date +%s)

    local task_id_md="无"
    [ -n "$task_id" ] && [ "$task_id" != "null" ] && task_id_md="$task_id"

    local card
    card=$(jq -n \
        --arg job "$job" --arg num "$num" --arg result "$result" \
        --arg time "$(date '+%m-%d %H:%M:%S')" --arg reason "$reason" \
        --arg url "$url" --arg tid "$task_id_md" --arg dc "ROW" '{
            msg_type: "interactive",
            card: {
                header: {title: {tag: "plain_text", content: "❌ Jenkins 构建失败"}, template: "red"},
                elements: [
                    {tag: "div", fields: [
                        {is_short: true, text: {tag: "lark_md", content: ("**任务**\n" + $job)}},
                        {is_short: true, text: {tag: "lark_md", content: ("**构建号**\n" + $num)}},
                        {is_short: true, text: {tag: "lark_md", content: ("**task_id**\n" + $tid)}},
                        {is_short: true, text: {tag: "lark_md", content: ("**结果**\n" + $result)}},
                        {is_short: true, text: {tag: "lark_md", content: ("**机房**\n" + $dc)}}
                    ]},
                    {tag: "hr"},
                    {tag: "div", text: {tag: "lark_md", content: ("**失败原因**\n" + $reason)}},
                    {tag: "action", actions: [
                        {tag: "button", text: {tag: "plain_text", content: "查看构建"}, url: $url, type: "primary"}
                    ]}
                ]
            }
        }')

    if [ -n "$FEISHU_SECRET" ]; then
        sign_key=$(printf '%s\n%s' "$ts" "$FEISHU_SECRET")
        sign=$(printf '' | openssl dgst -sha256 -mac HMAC -macopt "key:${sign_key}" -binary \
            | base64 | tr -d '\n')
        card=$(echo "$card" | jq --arg ts "$ts" --arg sign "$sign" '. + {timestamp: $ts, sign: $sign}')
    fi

    local resp
    resp=$(curl -s -X POST -H 'Content-Type: application/json' -d "$card" "$FEISHU_WEBHOOK")
    echo "[$(date '+%F %T')] 推送 job=$job build=$num task_id=$task_id -> ${resp:0:200}"
    echo "$resp" | jq -e '.code == 0' >/dev/null 2>&1
}

if [ -n "$JOB_FILTER" ]; then
    jobs=$(echo "$JOB_FILTER" | tr ',' '\n')
else
    jobs=$(curl -sg -u "${JENKINS_USER}:${JENKINS_TOKEN}" \
        "${JENKINS_URL}/api/json?tree=jobs[name]" | jq -r '.jobs[].name')
fi
[ -z "$jobs" ] && { echo "未获取到 job 列表，检查 Jenkins 地址/凭证"; exit 1; }

# 完成时间窗口（毫秒）：now - LOOKBACK_MINUTES
cutoff_ms=$(( $(date +%s) * 1000 - LOOKBACK_MINUTES * 60 * 1000 ))
echo "[$(date '+%F %T')] 开始扫描（窗口=最近${LOOKBACK_MINUTES}分钟完成的构建）..."

for job in $jobs; do
    job_enc="${job// /%20}"
    echo "== 扫描 job: $job"

    # 拉 builds：number/result/timestamp(开始)/duration(时长)；完成时间 = timestamp + duration
    builds=$(curl -sg -u "${JENKINS_USER}:${JENKINS_TOKEN}" \
        "${JENKINS_URL}/job/${job_enc}/api/json?tree=builds[number,result,timestamp,duration]")

    echo "$builds" | jq -r --argjson cutoff "$cutoff_ms" '
        .builds[]
        | select(.result == "FAILURE")
        | select((.timestamp + .duration) >= $cutoff)
        | .number' |
    while read -r num; do
        key="${job} ${num}"
        if grep -qxF "$key" "$STATE_FILE" 2>/dev/null; then
            continue
        fi
        build_url="${JENKINS_URL}/job/${job_enc}/${num}/"
        detail=$(curl -sg -u "${JENKINS_USER}:${JENKINS_TOKEN}" \
            "${JENKINS_URL}/job/${job_enc}/${num}/api/json?tree=description,actions[parameters[name,value]]")
        reason=$(echo "$detail" | jq -r '.description // "详见构建日志"')
        task_id=$(echo "$detail" | jq -r '.actions[]?.parameters[]? | select(.name=="task_id") | .value' | head -n1)
        task_id="${task_id:-}"
        if feishu_send "$job" "$num" "FAILURE" "$build_url" "$reason" "$task_id"; then
            echo "$key" >> "$STATE_FILE"
        else
            echo "  推送失败，不记录，下轮重试: $key"
        fi
    done
done

echo "[$(date '+%F %T')] 扫描完成"
