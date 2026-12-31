// Copyright (c) 2026 ByteDance Ltd. and/or its affiliates.
// SPDX-License-Identifier: Apache-2.0
//
// Licensed under the Apache License, Version 2.0; see LICENSE at the repository root.
// Third-party components and licenses: see THIRD-PARTY.md.

import java.util.UUID
import com.cloudbees.groovy.cps.NonCPS

/**
 * Build Tools Android 构建与交付流水线（一个 Job、两个 Stage、两个 Pod Template）
 * ==========================================================================
 * 本文件由两份历史版本融合而成：
 *   A. 线上在跑的 pipeline（单个 pipeline 级 kubernetes Agent，jnlp/builder/tos-uploader 三容器，
 *      9 个构建 stage，post.always 做字节云回调）
 *       → 原样保留：7 个业务参数、Git 代理链与失败分类、双签名路径（provided / generated）、
 *         构建签名验签脚本、staging 上传、字节云回调的地址/请求头/字段/成功判定。
 *   B. 早期解耦设计稿（agent none + 两个 Pod + Delivery Worker 编排）
 *       → 保留：agent none、stage 级两 Pod Template、node-control 容器与「删节点」契约、
 *         OIDC/IRSA 与 RBAC 最小权限写法、finally 删节点。
 *       → 删除：交付任务队列、Delivery Worker、NodeDelete Worker、Callbacker，
 *         以及 BUILD_TOOLS_TASK_PUBLISH_URL / BUILD_TOOLS_TASK_STATUS_URL / 幂等键投递 / 状态轮询。
 *
 * 改造结果：
 *   stage Build   → 构建 Pod（jnlp + builder + tos-uploader），写 staging，结束时记录构建节点名
 *   stage Deliver → 交付 Pod（jnlp + delivery + node-control），始终执行：
 *                   成功：下载 staging → 复验 SHA-256/大小/签名指纹 → 上传生产 TOS →
 *                         HeadObject/内容长度校验 → 回调 status=2
 *                   失败/取消/超时：跳过制品链路，直接回调 status=3 并带 failReason
 *                   两条路径都在 finally 里调 deleteBuildNode 删除构建节点
 *
 * 外部业务参数（7 个，沿用线上，不新增）
 *   task_id, github_url, commit_id, version_code, password, keystore, deploy_key
 *
 * 两个 Pod Template（AWS 版）
 *   构建 Pod：SA build-tools（EKS Pod Identity 注入 S3 权限，无 imagePullSecret、无 IRSA token），
 *             workload.domain=build-tools，taint dedicated=build-tools:NoSchedule，
 *             容器 jnlp/builder/uploader（uploader = ECR build-tools/awscli:2.34.0）
 *   交付 Pod：SA build-tools-delivery，workload.domain=build-tools-delivery，
 *             taint dedicated=build-tools-delivery:NoSchedule，容器 jnlp/delivery/node-control，
 *             delivery = aws-cli（s3api get-object / put-object / head-object），挂 K8s API token
 *
 * Jenkins 全局变量（构建侧）
 * - BUILD_TOOLS_STAGING_S3_BUCKET 必填；BUILD_TOOLS_STAGING_S3_REGION 默认 ap-southeast-1
 * - BUILD_TOOLS_STAGING_S3_PREFIX 默认 staging/android-builds
 * - BUILD_TOOLS_STAGING_UPLOAD_ROLE_ARN 必填（内层角色，写权限限当前 staging key）
 * - BUILD_TOOLS_SIGNING_ESCROW_URL 可选；留空时 generated 签名材料仅通过构建结果回调回传业务侧
 * - BUILD_TOOLS_GRADLE_TASK / BUILD_TOOLS_TARGET_ABI / BUILD_TOOLS_GRADLE_MODULE
 * - BUILD_TOOLS_GRADLE_MIRROR_ORIGIN / BUILD_TOOLS_GITHUB_PROXIES / BUILD_TOOLS_GITHUB_DIRECT_FALLBACK
 * - BUILD_TOOLS_GIT_MIN_SPEED_BPS / BUILD_TOOLS_GIT_LOW_SPEED_SECONDS / BUILD_TOOLS_GIT_FETCH_TIMEOUT_SECONDS
 *
 * Jenkins 全局变量（交付侧）
 * - BUILD_TOOLS_PROD_S3_BUCKET 必填；BUILD_TOOLS_PROD_S3_REGION 默认 ap-southeast-1
 * - BUILD_TOOLS_PROD_S3_DEST_PATH 默认 builds
 * - BUILD_TOOLS_PROD_S3_DOWNLOAD_ORIGIN 必填（生产分发域名，未定前禁止发送交付回调）
 * - BUILD_TOOLS_DELIVERY_UPLOAD_ROLE_ARN 必填（内层角色，写权限限生产 key）
 * - BUILD_TOOLS_CALLBACK_URL / BUILD_TOOLS_CALLBACK_USE_PPE / BUILD_TOOLS_CALLBACK_TT_ENV
 * - BUILD_TOOLS_EKS_CLUSTER_NAME / BUILD_TOOLS_EKS_BUILD_NODEGROUP / BUILD_TOOLS_AWS_REGION 默认 ap-southeast-1
 * - BUILD_TOOLS_NODE_CONTROL_ROLE_ARN 默认已审批的 Build ToolsNodeControlRole
 * - BUILD_TOOLS_NODE_CONTROL_ENABLED 默认 false；AWS 版删除实现完成前不得开启
 * - BUILD_TOOLS_NODE_CONTROL_DRAIN 必须 true
 * - BUILD_TOOLS_NODE_CONTROL_DELETE_TIMEOUT_SECONDS 默认 1800 / BUILD_TOOLS_BUILD_NODE_TARGET_TOTAL 默认 3
 *
 * 生产对象与回调契约（与火山版一致，仅存储层换 S3）
 * - 生产对象 key：PROD_S3_DEST_PATH / task_id / version_code / app_task_id_vversion_code.apk
 * - 构建结果回调：POST BUILD_TOOLS_CALLBACK_URL，APPLICATION_JSON，x-use-ppe + x-tt-env，
 *   超时 30s，validResponseCodes 100:599，不打印响应体
 *   payload 驼峰字段：taskId(Long) buildNumber(Long) status(1|2|3) password keystore
 *                     packageName versionCode packageUrl apkSize(Long) | failReason(<=2048)
 *   status：BUILDING=1 SUCCESS=2 FAILED=3；成功必须带完整签名材料，缺失则中止不发送
 *   判定：HTTP 非 2xx 或响应 code != '0' -> 记录失败；构建成功时置 UNSTABLE，不阻断节点删除
 *
 * 与火山版的差异（本文件已落实）
 * 1) 上传/交付从 TSP 动态凭据 + tos-uploader 二进制改为 aws-cli + sts assume-role + s3api
 * 2) staging 与生产写入统一 --if-none-match "*"：重复写返回 PreconditionFailed，天然幂等
 * 3) irsa-oidc-token（audience sts.volcengine.com）整块删除；权限由 EKS Pod Identity 注入
 * 4) 节点删除：AWS 需 kubectl drain + EC2 terminate + ASG 轮询（SOP 第 11 章），尚未实现，
 *    BUILD_TOOLS_NODE_CONTROL_ENABLED=true 时显式失败，不允许退化到火山 DeleteNodes CLI
 */

@NonCPS
String sanitizeError(Object raw, int limit = 2048) {
    String value = raw == null ? '' : raw.toString()
    value = value.replaceAll(/(?is)-----BEGIN[^-]*PRIVATE KEY-----.*?-----END[^-]*PRIVATE KEY-----/, '<redacted-private-key>')
    value = value.replaceAll(/(?i)(authorization\s*[:=]\s*bearer\s+)[^\s,;]+/, '$1<redacted>')
    value = value.replaceAll(/(?i)((?:password|keystore|token|secret|signature)\s*[:=]\s*)[^\s,;]+/, '$1<redacted>')
    value = value.replaceAll(/https:\/\/[^\s]+\?[^\s]+/, '<redacted-signed-url>')
    value = value.replaceAll(/[A-Za-z0-9+\/_=-]{256,}/, '<redacted-long-value>')
    value = value.replaceAll(/[\u0000-\u0008\u000B\u000C\u000E-\u001F]/, '')
    return value.trim().take(limit)
}

@NonCPS
Map<String, String> analyzeGitFetchFailure(String rawLog, int status, String sourceUrl) {
    String log = rawLog ?: ''
    if (log.length() > 4000) log = log.substring(log.length() - 4000)
    if (sourceUrl) log = log.replace(sourceUrl, '<source_url>')
    String reason = "git_exit_${status}"
    if (log =~ /(?i)(operation too slow|less than.*bytes\/sec|low speed)/) reason = 'low_speed'
    else if (status == 124) reason = 'timeout'
    else if (log =~ /(?i)(permission denied|publickey|authentication failed|invalid key|load key)/) reason = 'auth'
    else if (log =~ /(?i)(repository not found|could not read from remote|access denied)/) reason = 'repository_access'
    else if (log =~ /(?i)(not our ref|couldn.t find remote ref|unadvertised object)/) reason = 'commit_not_found'
    else if (log =~ /(?i)(429|rate limit)/) reason = 'rate_limit'
    else if (log =~ /(?i)(resolve hostname|timed out|connection refused|network is unreachable|reset|early eof|tls|ssl)/) reason = 'network'
    return [reason: reason, diagnosticLog: sanitizeError(log, 4000)]
}

@NonCPS
boolean validHttpsUrl(String value) {
    return value != null && value ==~ /^https:\/\/[^\s]+$/
}

@NonCPS
String classifyInterruption(Throwable failure) {
    // error() 抛的是 hudson.AbortException：若把异常类名也参与匹配，所有构建失败都会被
    // 误判成人工中断（结果变 ABORTED）。因此这里只匹配异常消息文本。
    String message = (failure?.message ?: '').toLowerCase()
    if (message.contains('timeout') || message.contains('exceededtimeout')) return 'TIMEOUT'
    if (message.contains('flowinterrupted') || message.contains('was aborted') || message.contains('aborted by') || message.contains('cancelled')) return 'CANCELLED'
    return 'FAILED'
}

// 分阶段计时：把“排队之外的各段”写进日志与构建描述，弥补没有 Stage View 的空白。
void markStage(String name, long startMillis) {
    long costMs = System.currentTimeMillis() - startMillis
    env.STAGE_TIMINGS = ((env.STAGE_TIMINGS ?: '') + "${name}=${costMs}ms;")
    echo ">>> [timing] ${name}=${costMs}ms"
}

void validateParameters() {
    env.CURRENT_STAGE = 'PARAMETER_VALIDATION'
    List<String> missing = ['task_id', 'github_url', 'commit_id', 'version_code'].findAll { !params[it]?.toString()?.trim() }
    if (missing) error("缺少必填参数: ${missing.join(', ')}")
    if (!(params.task_id ==~ /^\d+$/) || !(params.version_code ==~ /^\d+$/)) {
        error('task_id 和 version_code 必须是 Int64 范围内的非负整数')
    }
    try {
        params.task_id.toLong()
        params.version_code.toLong()
    } catch (NumberFormatException ignored) {
        error('task_id 或 version_code 超出 Int64 范围')
    }
    if (!(params.commit_id.trim() ==~ /^[0-9a-fA-F]{7,64}$/)) error('commit_id 必须是 7～64 位十六进制 Commit Hash')
    if (params.github_url =~ /\s/) error('github_url 不能包含空白字符')

    String normalizedKeystore = params.keystore?.toString()?.replaceAll(/\s+/, '') ?: ''
    boolean suppliedPassword = (env.password ?: '').length() > 0
    if (normalizedKeystore && !suppliedPassword) error('传入 keystore 时必须同时传入 password')
    env.SIGNING_SOURCE = normalizedKeystore ? 'provided' : 'generated'

    String stagingBucket = env.BUILD_TOOLS_STAGING_S3_BUCKET?.trim() ?: ''
    if (!(stagingBucket ==~ /^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$/)) {
        error('BUILD_TOOLS_STAGING_S3_BUCKET 必须是 3～63 位合法 S3 Bucket 名称')
    }
    env.STAGING_S3_BUCKET_SAFE = stagingBucket

    String stagingRegion = env.BUILD_TOOLS_STAGING_S3_REGION?.trim() ?: 'ap-southeast-1'
    if (!(stagingRegion ==~ /^[a-z]{2}-[a-z]+-[0-9]{1,2}$/)) error('BUILD_TOOLS_STAGING_S3_REGION 必须是形如 ap-southeast-1 的 Region')
    env.STAGING_S3_REGION_SAFE = stagingRegion

    String stagingPrefix = env.BUILD_TOOLS_STAGING_S3_PREFIX?.trim() ?: 'staging/android-builds'
    stagingPrefix = stagingPrefix.replaceAll(/^\/+|\/+$/, '')
    if (!stagingPrefix || stagingPrefix.contains('..') || !(stagingPrefix ==~ /^[A-Za-z0-9._\/-]{1,256}$/)) {
        error('BUILD_TOOLS_STAGING_S3_PREFIX 格式非法')
    }
    env.STAGING_S3_PREFIX_SAFE = stagingPrefix

    String stagingUploadRoleArn = env.BUILD_TOOLS_STAGING_UPLOAD_ROLE_ARN?.trim() ?: ''
    if (!(stagingUploadRoleArn ==~ /^arn:aws:iam::[0-9]{12}:role\/[A-Za-z0-9+=,.@_\/-]{1,64}$/)) {
        error('BUILD_TOOLS_STAGING_UPLOAD_ROLE_ARN 未配置或不是合法 IAM Role ARN')
    }
    env.STAGING_UPLOAD_ROLE_ARN_SAFE = stagingUploadRoleArn

    if (env.SIGNING_SOURCE == 'generated') {
        // 签名托管为可选双保险：配置了 HTTPS URL 才走 escrow；
        // 留空时 generated 签名材料仅通过构建结果回调回传业务侧保存。
        String escrowUrl = env.BUILD_TOOLS_SIGNING_ESCROW_URL?.trim() ?: ''
        if (escrowUrl) {
            if (!validHttpsUrl(escrowUrl)) error('BUILD_TOOLS_SIGNING_ESCROW_URL 已配置但不是无空白字符的 HTTPS 地址')
            env.SIGNING_ESCROW_URL_SAFE = escrowUrl.replaceFirst(/\/+$/, '')
        } else {
            env.SIGNING_ESCROW_URL_SAFE = ''
        }
    }

    env.STAGING_OBJECT_KEY = "${env.STAGING_S3_PREFIX_SAFE}/${params.task_id}/${env.ATTEMPT_ID}/artifact.apk"
    env.GIT_COMMIT_ID = params.commit_id.trim()
    echo "参数校验完成: task_id=${params.task_id}, attempt_id=${env.ATTEMPT_ID}, signing_source=${env.SIGNING_SOURCE}"
}

void captureBuildNode() {
    env.BUILD_NODE_NAME = sh(script: 'set +x; printf %s "$BUILD_NODE_NAME"', returnStdout: true).trim()
    if (!env.BUILD_NODE_NAME || !(env.BUILD_NODE_NAME ==~ /^[A-Za-z0-9._-]{1,253}$/)) {
        error('Downward API 未注入合法 BUILD_NODE_NAME')
    }
    echo "构建节点已记录: ${env.BUILD_NODE_NAME}"
}

void checkoutSource() {
    env.CURRENT_STAGE = 'SOURCE_CHECKOUT'
    String sourceUrl = params.github_url.trim().replaceFirst(/\/+$/, '')
    String sourceCommit = params.commit_id.trim()
    String deployKey = env.deploy_key ?: ''
    boolean privateRepo = deployKey.trim().length() > 0
    // LFS Batch API 需要 owner/repo；解析失败则置空，LFS 检查据此拒绝交付指针文件
    String repoSlug = sourceUrl
    for (String prefix : ['https://github.com/', 'git@github.com:', 'ssh://git@github.com/', 'ssh://git@ssh.github.com:443/']) {
        if (repoSlug.startsWith(prefix)) { repoSlug = repoSlug.substring(prefix.length()); break }
    }
    repoSlug = repoSlug.replaceFirst(/\.git$/, '').replaceFirst(/\/+$/, '')
    if (!(repoSlug ==~ /^[A-Za-z0-9._-]+\/[A-Za-z0-9._-]+$/)) repoSlug = ''
    List<Map<String, String>> candidates = []
    List<String> checkoutEnv = ["BUILD_TOOLS_SOURCE_COMMIT=${sourceCommit}", 'GIT_TERMINAL_PROMPT=0']

    if (privateRepo) {
        String path
        if (sourceUrl.startsWith('https://github.com/')) path = sourceUrl.substring('https://github.com/'.length())
        else if (sourceUrl.startsWith('git@github.com:')) path = sourceUrl.substring('git@github.com:'.length())
        else if (sourceUrl.startsWith('ssh://git@github.com/')) path = sourceUrl.substring('ssh://git@github.com/'.length())
        else if (sourceUrl.startsWith('ssh://git@ssh.github.com:443/')) path = sourceUrl.substring('ssh://git@ssh.github.com:443/'.length())
        else error('传入 deploy_key 时 github_url 必须是 GitHub HTTPS/SSH 地址')
        if (!path || path =~ /\s/ || !path.contains('/')) error('无法从 github_url 提取有效仓库路径')

        sh 'rm -rf .build-tools-ssh; mkdir -p .build-tools-ssh; chmod 700 .build-tools-ssh'
        writeFile(file: '.build-tools-ssh/deploy_key', text: deployKey.replace('\r\n', '\n').replace('\r', '\n').trim() + '\n')
        env.deploy_key = ''
        deployKey = ''
        int keyStatus = sh(returnStatus: true, script: '''#!/usr/bin/env bash
set -euo pipefail
set +x
chmod 600 .build-tools-ssh/deploy_key
command -v ssh-keygen >/dev/null && command -v ssh-keyscan >/dev/null
timeout 10s ssh-keygen -y -f .build-tools-ssh/deploy_key >/dev/null 2>&1
timeout 30s ssh-keyscan -p 443 -t rsa,ecdsa,ed25519 ssh.github.com >.build-tools-ssh/known_hosts 2>/dev/null
test -s .build-tools-ssh/known_hosts
chmod 600 .build-tools-ssh/known_hosts
''')
        if (keyStatus != 0) error("准备 GitHub Deploy Key 失败(exit=${keyStatus})")
        String sshDir = "${pwd()}/.build-tools-ssh"
        checkoutEnv << "GIT_SSH_COMMAND=ssh -i '${sshDir}/deploy_key' -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile='${sshDir}/known_hosts' -o ConnectTimeout=30"
        candidates << [name: 'github_ssh_443', url: "ssh://git@ssh.github.com:443/${path}"]
    } else {
        if (!sourceUrl.startsWith('https://github.com/')) error('未传 deploy_key 时 github_url 必须为 https://github.com/...')
        String configured = env.BUILD_TOOLS_GITHUB_PROXIES?.trim() ?: env.BUILD_TOOLS_GITHUB_PROXY?.trim() ?: 'https://gh-proxy.com/'
        List<String> proxies = configured.split(/[\r\n,]+/).collect { it.trim() }.findAll { it }.unique()
        if (proxies.size() > 3) error('BUILD_TOOLS_GITHUB_PROXIES 最多允许 3 个代理源')
        proxies.eachWithIndex { String proxy, int index ->
            if (!validHttpsUrl(proxy)) error("GitHub 代理源必须为 HTTPS: proxy_${index + 1}")
            candidates << [name: "proxy_${index + 1}", url: "${proxy.endsWith('/') ? proxy : proxy + '/'}${sourceUrl}"]
        }
        String direct = env.BUILD_TOOLS_GITHUB_DIRECT_FALLBACK?.trim()?.toLowerCase() ?: 'true'
        if (!(direct in ['true', 'false'])) error('BUILD_TOOLS_GITHUB_DIRECT_FALLBACK 只能为 true/false')
        if (direct == 'true') candidates << [name: 'github_direct', url: sourceUrl]
        if (!candidates) error('没有可用的公开仓库下载源')
    }

    int minSpeed
    int lowSpeed
    int fetchTimeout
    try {
        minSpeed = (env.BUILD_TOOLS_GIT_MIN_SPEED_BPS?.trim() ?: '262144').toInteger()
        lowSpeed = (env.BUILD_TOOLS_GIT_LOW_SPEED_SECONDS?.trim() ?: '180').toInteger()
        fetchTimeout = (env.BUILD_TOOLS_GIT_FETCH_TIMEOUT_SECONDS?.trim() ?: '1200').toInteger()
    } catch (NumberFormatException ignored) {
        error('Git 下载参数必须是整数')
    }
    if (minSpeed < 1024 || minSpeed > 104857600 || lowSpeed < 10 || lowSpeed > 300 || fetchTimeout < 60 || fetchTimeout > 1200) {
        error('Git 下载参数超出允许范围')
    }

    sh 'rm -rf .git .build-tools-git-logs; mkdir -p .build-tools-git-logs; git init .'
    int status = 1
    String selected = ''
    String lastReason = 'none'
    int switches = 0
    long started = System.currentTimeMillis()
    try {
        for (int i = 0; i < candidates.size(); i++) {
            Map candidate = candidates[i]
            String logFile = ".build-tools-git-logs/fetch-${i + 1}.log"
            echo "尝试源码下载源 ${i + 1}/${candidates.size()}: ${candidate.name}"
            status = withEnv(checkoutEnv + [
                "BUILD_TOOLS_SOURCE_URL=${candidate.url}", "BUILD_TOOLS_FETCH_LOG=${logFile}",
                "BUILD_TOOLS_GIT_MIN_SPEED_BPS=${minSpeed}", "BUILD_TOOLS_GIT_LOW_SPEED_SECONDS=${lowSpeed}",
                "BUILD_TOOLS_GIT_FETCH_TIMEOUT_SECONDS=${fetchTimeout}"
            ]) {
                sh(returnStatus: true, script: '''#!/usr/bin/env bash
set -uo pipefail
set +x
git remote remove origin >/dev/null 2>&1 || true
git remote add origin "$BUILD_TOOLS_SOURCE_URL"
rm -f .git/FETCH_HEAD "$BUILD_TOOLS_FETCH_LOG"
timeout "${BUILD_TOOLS_GIT_FETCH_TIMEOUT_SECONDS}s" git -c protocol.version=2 -c http.version=HTTP/1.1 \
  -c http.lowSpeedLimit="$BUILD_TOOLS_GIT_MIN_SPEED_BPS" -c http.lowSpeedTime="$BUILD_TOOLS_GIT_LOW_SPEED_SECONDS" \
  -c http.keepAliveIdle=30 -c http.keepAliveInterval=15 -c http.keepAliveCount=10 \
  fetch --progress --no-tags --depth=1 origin "$BUILD_TOOLS_SOURCE_COMMIT" >"$BUILD_TOOLS_FETCH_LOG" 2>&1
''')
            }
            if (status == 0) {
                selected = candidate.name
                break
            }
            Map analysis = analyzeGitFetchFailure(fileExists(logFile) ? readFile(logFile) : '', status, candidate.url)
            lastReason = analysis.reason
            echo "下载源 ${candidate.name} 失败: exit=${status}, reason=${lastReason}"
            if (analysis.diagnosticLog) echo "Git Fetch 脱敏摘要（最多 4000 字符）:\n${analysis.diagnosticLog}"
            if (i < candidates.size() - 1) switches++
        }
        if (status != 0 || !selected) error("所有 GitHub 下载源均失败: exit=${status}, reason=${lastReason}")
        int commitStatus = withEnv(checkoutEnv + ["BUILD_TOOLS_REPO_SLUG=${repoSlug}", "BUILD_TOOLS_LFS_PRIVATE=${privateRepo ? '1' : '0'}"]) {
            sh(returnStatus: true, script: '''#!/usr/bin/env bash
set -euo pipefail
git checkout --detach FETCH_HEAD
actual="$(git rev-parse HEAD)"
case "$actual" in "$BUILD_TOOLS_SOURCE_COMMIT"*) ;; *) exit 6 ;; esac

# ===== LFS 指针还原（AWS 构建镜像无 git-lfs，直连 GitHub LFS Batch API 取真实对象）=====
# 与火山版差异：AWS 不用香港中转，LFS 对象只能由 GitHub 直接提供。私有仓库仅凭
# deploy_key 换不到 LFS 下载凭证，遇到指针文件直接失败，绝不把指针当成品交付。
git grep -l -F "git-lfs.github.com/spec/v1" -- . 2>/dev/null > /workspace/.build-tools-lfs-files || true
LFS_TOTAL=$(wc -l < /workspace/.build-tools-lfs-files | tr -d ' ')
if [ "$LFS_TOTAL" -eq 0 ]; then
  echo "lfs: 未检测到 LFS 指针文件，跳过"
else
  echo "lfs: 检测到 LFS 指针文件 total=$LFS_TOTAL"
  SLUG="${BUILD_TOOLS_REPO_SLUG:-}"
  if [ -z "$SLUG" ]; then echo "lfs: 无法解析仓库 owner/repo，拒绝交付 LFS 指针"; exit 39; fi
  if [ "${BUILD_TOOLS_LFS_PRIVATE:-0}" = "1" ]; then
    echo "lfs: 私有仓库仅提供 deploy_key，无法换取 LFS 下载凭证（需要 HTTPS token）；拒绝交付指针"
    exit 39
  fi
  rm -rf /workspace/.build-tools-lfs-obj-*
  : > /workspace/.build-tools-lfs-map.tsv
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    oid=$(awk '/^oid sha256:/{sub("^oid sha256:","");print;exit}' "$f")
    size=$(awk '/^size /{print $2;exit}' "$f")
    case "$oid" in
      [0-9a-f][0-9a-f]*) : ;;
      *) echo "lfs: 指针缺少合法 oid: $f"; exit 39 ;;
    esac
    case "$size" in
      ''|*[!0-9]*) echo "lfs: 指针缺少合法 size: $f"; exit 39 ;;
    esac
    printf '%s\t%s\t%s\n' "$oid" "$size" "$f" >> /workspace/.build-tools-lfs-map.tsv
  done < /workspace/.build-tools-lfs-files
  jq -R -s 'split("\n") | map(select(length > 0) | split("\t") | {oid: .[0], size: (.[1] | tonumber)}) | {operation: "download", transfers: ["basic"], objects: .}' /workspace/.build-tools-lfs-map.tsv > /workspace/.build-tools-lfs-req.json
  LFS_HTTP="$(curl -sS -L --max-time 90 -o /workspace/.build-tools-lfs-resp.json -w '%{http_code}' \
    -H 'Accept: application/vnd.git-lfs+json' -H 'Content-Type: application/vnd.git-lfs+json' \
    -X POST --data @/workspace/.build-tools-lfs-req.json "https://github.com/${SLUG}.git/info/lfs/objects/batch")" || LFS_HTTP=000
  if [ "$LFS_HTTP" != "200" ]; then
    echo "lfs: batch 请求失败 http=$LFS_HTTP body=$(head -c 200 /workspace/.build-tools-lfs-resp.json)"
    exit 39
  fi
  jq -r '.objects[] | select(.actions != null) | [.oid, (.size | tostring), .actions.download.href] | @tsv' /workspace/.build-tools-lfs-resp.json > /workspace/.build-tools-lfs-hrefs.tsv
  LFS_OK=0; LFS_MISS=0
  TAB="$(printf '\t')"
  while IFS="$TAB" read -r oid size href; do
    [ -n "$oid" ] || continue
    obj="/workspace/.build-tools-lfs-obj-${oid}"
    got=0
    for t in 1 2; do
      if curl -sS -L --max-time 900 -o "$obj" "$href"; then got=1; break; fi
      echo "lfs: 下载失败(第 $t 次) oid=$oid"; sleep 3
    done
    if [ "$got" != 1 ]; then LFS_MISS=$((LFS_MISS + 1)); continue; fi
    sum="$(sha256sum "$obj" | cut -d' ' -f1)"
    sz="$(stat -c%s "$obj" 2>/dev/null || stat -f%z "$obj" 2>/dev/null)"
    if [ "$sum" != "$oid" ] || [ "$sz" != "$size" ]; then
      echo "lfs: 对象校验失败 oid=$oid sum=$sum size=$sz/$size"
      LFS_MISS=$((LFS_MISS + 1)); continue
    fi
    while IFS="$TAB" read -r moid msize mpath; do
      [ "$moid" = "$oid" ] && cp "$obj" "$mpath"
    done < /workspace/.build-tools-lfs-map.tsv
    LFS_OK=$((LFS_OK + 1))
  done < /workspace/.build-tools-lfs-hrefs.tsv
  echo "lfs: 指针还原 total=$LFS_TOTAL restored=$LFS_OK missing=$LFS_MISS"
  rm -f /workspace/.build-tools-lfs-obj-*
  [ "$LFS_MISS" -eq 0 ] || exit 39
fi
''')
        }
        if (commitStatus != 0) error("Commit 检出或一致性校验失败(exit=${commitStatus})")
    } finally {
        if (privateRepo) sh 'rm -rf .build-tools-ssh || true'
    }
    env.SOURCE_SELECTED = selected
    env.SOURCE_PROXY_SWITCH_COUNT = switches.toString()
    env.SOURCE_CHECKOUT_DURATION_SECONDS = ((System.currentTimeMillis() - started) / 1000L).toString()
    echo "代码检出完成: commit=${sourceCommit}, source=${selected}, switches=${switches}, duration=${env.SOURCE_CHECKOUT_DURATION_SECONDS}s"
}

void prepareSigningMaterial() {
    env.CURRENT_STAGE = 'SIGNING_PREPARATION'
    sh 'rm -rf .build-tools-signing; mkdir -p .build-tools-signing; chmod 700 .build-tools-signing'
    if (env.SIGNING_SOURCE == 'provided') {
        writeFile(file: '.build-tools-signing/keystore.b64', text: params.keystore.toString().trim())
        int status = sh(returnStatus: true, script: '''#!/usr/bin/env bash
set -eu
set +x
tr -d '\r\n ' <.build-tools-signing/keystore.b64 | base64 -d >.build-tools-signing/signing.keystore
rm -f .build-tools-signing/keystore.b64
chmod 600 .build-tools-signing/signing.keystore
test -s .build-tools-signing/signing.keystore
''')
        if (status != 0) error('外部 keystore 不是有效的非空 Base64 内容')
        // 外部 keystore 路径此前不设置 SIGNING_CERT_SHA256，下游 withEnv 会传空值，
        // 签名脚本在 set -u 下会因 EXPECTED_CERT_SAFE unbound 直接退出。这里补上指纹提取。
        int fpStatus = sh(returnStatus: true, script: '''#!/usr/bin/env bash
set -eu
set +x
command -v openssl >/dev/null
openssl pkcs12 -in .build-tools-signing/signing.keystore -nokeys -nodes -passin "pass:${password:-}" 2>/dev/null >.build-tools-signing/cert.pem
fp="$(openssl x509 -in .build-tools-signing/cert.pem -noout -fingerprint -sha256 | sed 's/^.*=//' | tr -d ':' | tr 'A-F' 'a-f')"
rm -f .build-tools-signing/cert.pem
[[ "$fp" =~ ^[0-9a-f]{64}$ ]] || exit 3
printf '%s' "$fp" >.build-tools-signing/cert-sha256
''')
        if (fpStatus == 0) {
            env.SIGNING_CERT_SHA256 = readFile('.build-tools-signing/cert-sha256').trim()
            echo "外部 keystore 证书指纹: ${env.SIGNING_CERT_SHA256}"
        } else {
            echo 'WARN: 无法从外部 keystore 提取证书指纹，跳过指纹校验（不影响签名）'
        }
        env.keystore = ''
        echo '外部签名材料已在 builder 内加载'
        return
    }

    String repoPath = params.github_url.trim().replaceFirst(/^[a-zA-Z]+:\/\/(?:[^@]+@)?[^\/]+\//, '').replaceFirst(/^[^@]+@[^:]+:/, '')
    String owner = repoPath.tokenize('/') ? repoPath.tokenize('/')[0] : ''
    if (!(owner ==~ /^[A-Za-z0-9]([A-Za-z0-9-]{0,37}[A-Za-z0-9])?$/)) error('无法从 github_url 提取合法 GitHub owner')
    int generateStatus = withEnv(["SIGNING_GITHUB_NAME=${owner}"]) {
        sh(returnStatus: true, script: '''#!/usr/bin/env bash
set -euo pipefail
set +x
command -v openssl >/dev/null
command -v build-tools_gen_keystore.sh >/dev/null
umask 077
openssl rand -hex 32 >.build-tools-signing/password
KS_PASS="$(<.build-tools-signing/password)" build-tools_gen_keystore.sh \
  --github-name "$SIGNING_GITHUB_NAME" --out .build-tools-signing/signing.keystore \
  >.build-tools-signing/generate-result.json 2>.build-tools-signing/generate-error.log
chmod 600 .build-tools-signing/password .build-tools-signing/signing.keystore
''')
    }
    if (generateStatus != 0) {
        String summary = sanitizeError(fileExists('.build-tools-signing/generate-error.log') ? readFile('.build-tools-signing/generate-error.log') : '', 1000)
        error("生成签名材料失败(exit=${generateStatus}): ${summary ?: '无安全错误摘要'}")
    }
    Map metadata = readJSON(file: '.build-tools-signing/generate-result.json', returnPojo: true)
    String certSha = (metadata.sha256_hex ?: metadata.sha256 ?: '').toString().replaceAll(':', '').toLowerCase()
    if (metadata.store_type != 'PKCS12' || !(certSha ==~ /^[0-9a-f]{64}$/)) {
        error('签名脚本未返回有效 PKCS12 类型或证书 SHA-256')
    }
    env.SIGNING_CERT_SHA256 = certSha
    if (env.SIGNING_ESCROW_URL_SAFE) {
        escrowGeneratedSigning()
        echo "generated 签名材料已安全托管: signing_ref=${env.SIGNING_REF}, certificate_sha256=${env.SIGNING_CERT_SHA256}"
    } else {
        echo '未配置 BUILD_TOOLS_SIGNING_ESCROW_URL，跳过签名托管；generated 签名材料将通过构建结果回调回传业务侧保存'
    }
}

void escrowGeneratedSigning() {
    int status = withEnv([
        "ESCROW_URL=${env.SIGNING_ESCROW_URL_SAFE}", "TASK_ID_SAFE=${params.task_id}",
        "ATTEMPT_ID_SAFE=${env.ATTEMPT_ID}", "CERT_SHA256_SAFE=${env.SIGNING_CERT_SHA256}"
    ]) {
        sh(returnStatus: true, script: '''#!/usr/bin/env bash
set -euo pipefail
set +x
command -v curl >/dev/null && command -v jq >/dev/null
token_file=/var/run/secrets/build-tools/signing-escrow/token
test -r "$token_file" && test -s .build-tools-signing/password && test -s .build-tools-signing/signing.keystore
token="$(<"$token_file")"
http_code="$(curl --silent --location --connect-timeout 10 --max-time 60 \
  --output .build-tools-signing/escrow-response.json --write-out '%{http_code}' \
  -H "Authorization: Bearer $token" -H "Idempotency-Key: signing:${TASK_ID_SAFE}:${ATTEMPT_ID_SAFE}" \
  -F "task_id=$TASK_ID_SAFE" -F "attempt_id=$ATTEMPT_ID_SAFE" -F 'store_type=PKCS12' \
  -F "certificate_sha256=$CERT_SHA256_SAFE" -F 'password=<.build-tools-signing/password' \
  -F 'keystore=@.build-tools-signing/signing.keystore;type=application/x-pkcs12' \
  "$ESCROW_URL/v1/signing-materials" 2>.build-tools-signing/escrow-curl.err || true)"
unset token
[[ "$http_code" =~ ^2[0-9][0-9]$ ]] || exit 20
jq -e '.code == 0 and (.signing_ref | type == "string") and (.signing_ref | length > 0)' \
  .build-tools-signing/escrow-response.json >/dev/null
jq -r '.signing_ref' .build-tools-signing/escrow-response.json >.build-tools-signing/signing-ref
''')
    }
    if (status != 0) error("generated 签名材料托管失败(exit=${status})；不会继续构建以免材料丢失")
    String ref = readFile('.build-tools-signing/signing-ref').trim()
    if (!(ref ==~ /^[A-Za-z0-9._:\/-]{1,256}$/)) error('托管服务返回的 signing_ref 格式非法')
    env.SIGNING_REF = ref
    sh 'rm -f .build-tools-signing/escrow-response.json .build-tools-signing/escrow-curl.err .build-tools-signing/signing-ref'
}

void compileSignAndVerify() {
    env.CURRENT_STAGE = 'BUILD_SIGN_VERIFY'
    String gradleTask = env.BUILD_TOOLS_GRADLE_TASK?.trim() ?: 'assembleRelease'
    String targetAbi = env.BUILD_TOOLS_TARGET_ABI?.trim() ?: 'arm64-v8a'
    String gradleModule = env.BUILD_TOOLS_GRADLE_MODULE?.trim() ?: ':app'
    String mirror = (env.BUILD_TOOLS_GRADLE_MIRROR_ORIGIN?.trim() ?: 'https://mirrors.cloud.tencent.com').replaceFirst(/\/+$/, '')
    if (!(mirror ==~ /^https:\/\/[^\/\s]+$/)) error('BUILD_TOOLS_GRADLE_MIRROR_ORIGIN 必须是无路径 HTTPS 域名')
    int status = withEnv([
        "BUILD_TOOLS_VERSION_CODE=${params.version_code}", "BUILD_TOOLS_PROJECT_DIR=${pwd()}",
        "BUILD_TOOLS_GRADLE_TASK=${gradleTask}", "BUILD_TOOLS_TARGET_ABI=${targetAbi}",
        "BUILD_TOOLS_GRADLE_MODULE=${gradleModule}",
        "BUILD_TOOLS_GRADLE_MIRROR_ORIGIN=${mirror}", "SIGNING_MODE_SAFE=${env.SIGNING_SOURCE}",
        "EXPECTED_CERT_SAFE=${env.SIGNING_CERT_SHA256 ?: ''}"
    ]) {
        sh(returnStatus: true, script: '''#!/usr/bin/env bash
set -euo pipefail
set +x
rm -rf .build-tools-artifacts
mkdir -p .build-tools-artifacts/unsigned
wrapper="$BUILD_TOOLS_PROJECT_DIR/gradle/wrapper/gradle-wrapper.properties"
if [[ -f "$wrapper" ]]; then
  original="$(sed -n 's/^[[:space:]]*distributionUrl[[:space:]]*=[[:space:]]*//p' "$wrapper" | head -n 1 | tr -d '\r' | tr -d '\134' | tr -d '[:space:]')"
  case "$original" in http://*|https://*) ;; *) echo 'Gradle Wrapper URL 非法' >&2; exit 4;; esac
  file="${original##*/}"; [[ -n "$file" ]] || exit 4
  mirror_url="$BUILD_TOOLS_GRADLE_MIRROR_ORIGIN/gradle/$file"
  tmp="$wrapper.tmp"; found=false; timeout_found=false; : >"$tmp"
  while IFS= read -r line || [[ -n "$line" ]]; do
    case "$line" in
      distributionUrl=*) printf 'distributionUrl=%s\n' "$mirror_url" >>"$tmp"; found=true;;
      networkTimeout=*) printf 'networkTimeout=120000\n' >>"$tmp"; timeout_found=true;;
      *) printf '%s\n' "$line" >>"$tmp";;
    esac
  done <"$wrapper"
  [[ "$found" == true ]] || exit 4
  [[ "$timeout_found" == true ]] || printf 'networkTimeout=120000\n' >>"$tmp"
  mv "$tmp" "$wrapper"
fi
command -v build-tools_build_apk.sh >/dev/null
echo ">>> [build] 开始 Gradle 编译: task=$BUILD_TOOLS_GRADLE_TASK module=${BUILD_TOOLS_GRADLE_MODULE:-:app} abi=$BUILD_TOOLS_TARGET_ABI"
build_rc=0
# stderr（Gradle 全过程）同时写 console 与 build-error.log；stdout 保持纯 JSON 供 Groovy 解析
build-tools_build_apk.sh --project "$BUILD_TOOLS_PROJECT_DIR" --task "$BUILD_TOOLS_GRADLE_TASK" \
  --version-code "$BUILD_TOOLS_VERSION_CODE" --out-dir "$BUILD_TOOLS_PROJECT_DIR/.build-tools-artifacts/unsigned" \
  --abi "$BUILD_TOOLS_TARGET_ABI" -- --stacktrace >.build-tools-artifacts/build-result.json \
  2> >(tee .build-tools-artifacts/build-error.log >&2) || build_rc=$?
echo ">>> [build] Gradle 编译结束(exit=${build_rc})"
exit "$build_rc"
''')
    }
    if (status != 0) {
        String summary = sanitizeError(fileExists('.build-tools-artifacts/build-error.log') ? readFile('.build-tools-artifacts/build-error.log') : '', 2000)
        error("APK 编译失败(exit=${status}): ${summary ?: '无安全错误摘要'}")
    }
    Map build = readJSON(file: '.build-tools-artifacts/build-result.json', returnPojo: true)
    String unsignedApk = build.apk?.toString() ?: ''
    if (!unsignedApk || !fileExists(unsignedApk) || build.version_code?.toString() != params.version_code) {
        error('编译脚本未返回有效 APK，或 versionCode 不一致')
    }

    status = withEnv([
        "UNSIGNED_APK_SAFE=${unsignedApk}", "SIGNING_MODE_SAFE=${env.SIGNING_SOURCE}",
        "EXPECTED_CERT_SAFE=${env.SIGNING_CERT_SHA256 ?: ''}"
    ]) {
        sh(returnStatus: true, script: '''#!/usr/bin/env bash
set -euo pipefail
set +x
command -v build-tools_sign_apk.sh >/dev/null
if [[ "$SIGNING_MODE_SAFE" == generated ]]; then effective_password="$(<.build-tools-signing/password)"; else effective_password="${password:-}"; fi
[[ -n "$effective_password" ]] || exit 7
export KS_PASS="$effective_password" BUILD_TOOLS_KEYSTORE_PASSWORD="$effective_password"
args=(--in "$UNSIGNED_APK_SAFE" --keystore .build-tools-signing/signing.keystore --out .build-tools-artifacts/package.apk)
[[ -z "${EXPECTED_CERT_SAFE:-}" ]] || args+=(--expected-fp "${EXPECTED_CERT_SAFE:-}")
build-tools_sign_apk.sh "${args[@]}" >.build-tools-artifacts/sign-result.json 2>.build-tools-artifacts/sign-error.log
unset KS_PASS BUILD_TOOLS_KEYSTORE_PASSWORD effective_password
command -v apksigner >/dev/null
apksigner verify --verbose --print-certs .build-tools-artifacts/package.apk \
  >.build-tools-artifacts/verify-result.log 2>.build-tools-artifacts/verify-error.log
test -s .build-tools-artifacts/package.apk
''')
    }
    if (status != 0) {
        String signError = ''
        if (fileExists('.build-tools-artifacts/sign-error.log')) signError += readFile('.build-tools-artifacts/sign-error.log')
        if (fileExists('.build-tools-artifacts/verify-error.log')) signError += '\n' + readFile('.build-tools-artifacts/verify-error.log')
        error("APK 签名或验签失败(exit=${status}): ${sanitizeError(signError, 2000) ?: '无安全错误摘要'}")
    }
    Map signed = readJSON(file: '.build-tools-artifacts/sign-result.json', returnPojo: true)
    env.PACKAGE_NAME = signed.package?.toString() ?: build.package?.toString() ?: ''
    env.ARTIFACT_SIZE = signed.apk_size?.toString() ?: ''
    env.ARTIFACT_SHA256 = signed.apk_sha256?.toString()?.toLowerCase() ?: ''
    env.SIGNING_CERT_SHA256 = signed.cert_sha256?.toString()?.replaceAll(':', '')?.toLowerCase() ?: env.SIGNING_CERT_SHA256
    env.ARTIFACT_MEDIA_TYPE = 'application/vnd.android.package-archive'
    if (!env.PACKAGE_NAME || !(env.ARTIFACT_SIZE ==~ /^\d+$/) || !(env.ARTIFACT_SHA256 ==~ /^[0-9a-f]{64}$/)) {
        error('签名产物元数据不完整')
    }
    if (signed.version_code?.toString() != params.version_code) error('签名 APK versionCode 与请求不一致')
    echo "编译、签名、验签完成: package=${env.PACKAGE_NAME}, size=${env.ARTIFACT_SIZE}, sha256=${env.ARTIFACT_SHA256}"
}

void captureCallbackSigningMaterial() {
    // 回调需要把签名材料回传业务侧：generated 模式这是唯一可取到的时机。
    // 先暂存到构建环境变量（不打印、不落 workspace），由 post.always 统一清空。
    if (env.SIGNING_SOURCE == 'provided') {
        env.CALLBACK_PASSWORD = env.password ?: ''
        env.CALLBACK_KEYSTORE = params.keystore?.toString()?.trim() ?: ''
    } else {
        if (!fileExists('.build-tools-signing/password') || !fileExists('.build-tools-signing/signing.keystore')) {
            error('generated 签名材料缺失，无法回传业务侧')
        }
        env.CALLBACK_PASSWORD = readFile('.build-tools-signing/password').trim()
        env.CALLBACK_KEYSTORE = sh(returnStdout: true, script: 'set +x; base64 -w0 .build-tools-signing/signing.keystore').trim()
    }
    if (!env.CALLBACK_PASSWORD || !env.CALLBACK_KEYSTORE) error('签名材料暂存失败，构建成功后将无法完成回调')
    echo '签名材料已暂存用于构建结果回调（内容不打印）'
}

void clearSigningMaterialBeforeUpload() {
    // tos-uploader 只应看到最终 APK；签名材料、构建元数据和敏感参数先在 builder 内销毁。
    sh '''#!/usr/bin/env bash
set +x
rm -rf .build-tools-signing
rm -f .build-tools-artifacts/build-result.json .build-tools-artifacts/sign-result.json \
  .build-tools-artifacts/build-error.log .build-tools-artifacts/sign-error.log \
  .build-tools-artifacts/verify-result.log .build-tools-artifacts/verify-error.log
unset password keystore deploy_key KS_PASS BUILD_TOOLS_KEYSTORE_PASSWORD
'''
    env.password = ''
    env.keystore = ''
    env.deploy_key = ''
}

void uploadStagingArtifact() {
    env.CURRENT_STAGE = 'STAGING_UPLOAD'
    int status = container('uploader') {
        withEnv([
            "S3_BUCKET=${env.STAGING_S3_BUCKET_SAFE}",
            "S3_REGION=${env.STAGING_S3_REGION_SAFE}",
            "S3_OBJECT_KEY=${env.STAGING_OBJECT_KEY}",
            "S3_FILE_PATH=${pwd()}/.build-tools-artifacts/package.apk",
            "S3_PREFIX_SAFE=${env.STAGING_S3_PREFIX_SAFE}",
            "TASK_ID_SAFE=${params.task_id}",
            "ATTEMPT_ID_SAFE=${env.ATTEMPT_ID}",
            "CONTENT_LENGTH_SAFE=${env.ARTIFACT_SIZE}",
            "SHA256_SAFE=${env.ARTIFACT_SHA256}",
            "UPLOAD_ROLE_ARN=${env.STAGING_UPLOAD_ROLE_ARN_SAFE}",
            'UPLOAD_TIMEOUT=14m'
        ]) {
            sh(returnStatus: true, script: '''#!/usr/bin/env bash
set -euo pipefail
set +x
export AWS_EC2_METADATA_DISABLED=true
export HOME=/tmp
export AWS_DEFAULT_REGION="$S3_REGION"
artifact="$S3_FILE_PATH"
test -s "$artifact"
[[ "$S3_OBJECT_KEY" == "$S3_PREFIX_SAFE/$TASK_ID_SAFE/$ATTEMPT_ID_SAFE/artifact.apk" ]]
[[ "$(sha256sum "$artifact" | cut -d' ' -f1)" == "$SHA256_SAFE" ]]
[[ "$(stat -c %s "$artifact")" == "$CONTENT_LENGTH_SAFE" ]]

# 两级身份：Pod Identity 给外层凭据，这里换成只允许写当前 key 的内层角色
SESSION_POLICY=$(printf '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:PutObject","s3:GetObject"],"Resource":["arn:aws:s3:::%s/%s"]}]}' "$S3_BUCKET" "$S3_OBJECT_KEY")
CREDS=$(timeout 60s aws sts assume-role \
  --role-arn "$UPLOAD_ROLE_ARN" \
  --role-session-name "build-tools-${TASK_ID_SAFE}-${ATTEMPT_ID_SAFE}" \
  --duration-seconds 900 \
  --policy "$SESSION_POLICY" \
  --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text)
read -r AK SK ST <<< "$CREDS"
export AWS_ACCESS_KEY_ID="$AK" AWS_SECRET_ACCESS_KEY="$SK" AWS_SESSION_TOKEN="$ST"

timeout "$UPLOAD_TIMEOUT" aws s3api put-object \
  --bucket "$S3_BUCKET" --key "$S3_OBJECT_KEY" --body "$artifact" \
  --checksum-algorithm SHA256 \
  --if-none-match "*" \
  --query '{etag:ETag,sha:ChecksumSHA256}' --output json
aws s3api head-object --bucket "$S3_BUCKET" --key "$S3_OBJECT_KEY" \
  --query '{size:ContentLength,sha:ChecksumSHA256}' --output json
''')
        }
    }
    if (status != 0) error("通过 S3 上传 staging APK 失败(exit=${status})")
    env.STAGING_UPLOAD_COMPLETED = 'true'
    echo "staging 上传完成: key=${env.STAGING_OBJECT_KEY}（未上传元数据文件）"
}

void cleanupBuildSecrets() {
    sh '''#!/usr/bin/env bash
set +x
rm -rf .build-tools-signing .build-tools-ssh .build-tools-git-logs || true
rm -f .build-tools-artifacts/*-error.log .build-tools-artifacts/verify-result.log || true
unset password keystore deploy_key KS_PASS BUILD_TOOLS_KEYSTORE_PASSWORD
'''
    env.password = ''
    env.keystore = ''
    env.deploy_key = ''
}

void runBuildFlow() {
    long t0
    t0 = System.currentTimeMillis(); captureBuildNode();    markStage('build.capture-node', t0)
    t0 = System.currentTimeMillis(); validateParameters(); markStage('build.validate', t0)
    t0 = System.currentTimeMillis(); checkoutSource();     markStage('build.checkout', t0)
    t0 = System.currentTimeMillis(); prepareSigningMaterial(); markStage('build.sign-prepare', t0)
    t0 = System.currentTimeMillis(); compileSignAndVerify();   markStage('build.compile-sign-verify', t0)
    t0 = System.currentTimeMillis(); captureCallbackSigningMaterial(); markStage('build.callback-signing-material', t0)
    t0 = System.currentTimeMillis(); clearSigningMaterialBeforeUpload(); markStage('build.clear-secrets', t0)
    t0 = System.currentTimeMillis(); uploadStagingArtifact(); markStage('build.staging-upload', t0)
}

void runBuildGuarded() {
    // 在任何参数校验/构建步骤前生成，保证每次 Jenkins Build 都有唯一 attempt_id。
    env.ATTEMPT_ID = UUID.randomUUID().toString()
    env.BUILD_OUTCOME = 'FAILED'
    env.ERROR_MESSAGE = ''
    try {
        timeout(time: 110, unit: 'MINUTES') {
            runBuildFlow()
        }
        env.BUILD_OUTCOME = 'SUCCESS'
        // 构建成功后立刻 cordon 本节点，缩短「Pod 已释放、节点未删除」的可复用窗口
        cordonBuildNode()
    } catch (Throwable failure) {
        env.BUILD_OUTCOME = classifyInterruption(failure)
        env.ERROR_MESSAGE = sanitizeError(failure.message ?: failure.toString(), 2048)
        echo "构建流程结束: outcome=${env.BUILD_OUTCOME}, stage=${env.CURRENT_STAGE ?: 'UNKNOWN'}, error=${env.ERROR_MESSAGE ?: '无安全错误摘要'}"
    } finally {
        try {
            cleanupBuildSecrets()
        } catch (Throwable cleanupFailure) {
            echo "敏感文件清理异常（已脱敏）: ${sanitizeError(cleanupFailure.message, 500)}"
            if (env.BUILD_OUTCOME == 'SUCCESS') {
                env.BUILD_OUTCOME = 'FAILED'
                env.ERROR_MESSAGE = '构建后敏感文件清理失败'
            }
        }
    }
}

void validateDeliveryConfiguration() {
    env.CURRENT_STAGE = 'DELIVERY_CONFIG'

    String prodBucket = env.BUILD_TOOLS_PROD_S3_BUCKET?.trim() ?: ''
    if (!(prodBucket ==~ /^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$/)) {
        error('BUILD_TOOLS_PROD_S3_BUCKET 必须是 3～63 位合法生产 S3 Bucket 名称')
    }
    env.PROD_S3_BUCKET_SAFE = prodBucket

    String prodRegion = env.BUILD_TOOLS_PROD_S3_REGION?.trim() ?: 'ap-southeast-1'
    if (!(prodRegion ==~ /^[a-z]{2}-[a-z]+-[0-9]{1,2}$/)) error('BUILD_TOOLS_PROD_S3_REGION 必须是形如 ap-southeast-1 的 Region')
    env.PROD_S3_REGION_SAFE = prodRegion

    String destPath = env.BUILD_TOOLS_PROD_S3_DEST_PATH?.trim() ?: 'builds'
    destPath = destPath.replaceAll(/^\/+|\/+$/, '')
    if (!destPath || destPath.contains('..') || !(destPath ==~ /^[A-Za-z0-9._\/-]{1,256}$/)) {
        error('BUILD_TOOLS_PROD_S3_DEST_PATH 格式非法')
    }
    env.PROD_S3_DEST_PATH_SAFE = destPath

    String downloadOrigin = env.BUILD_TOOLS_PROD_S3_DOWNLOAD_ORIGIN?.trim() ?: ''
    if (!downloadOrigin) error('BUILD_TOOLS_PROD_S3_DOWNLOAD_ORIGIN 未配置：生产分发域名确定前不允许发送交付回调')
    if (!validHttpsUrl(downloadOrigin)) error('BUILD_TOOLS_PROD_S3_DOWNLOAD_ORIGIN 必须是无空白字符的 HTTPS 地址')
    env.PROD_S3_DOWNLOAD_ORIGIN_SAFE = downloadOrigin.replaceFirst(/\/+$/, '')

    String deliveryRoleArn = env.BUILD_TOOLS_DELIVERY_UPLOAD_ROLE_ARN?.trim() ?: ''
    if (!(deliveryRoleArn ==~ /^arn:aws:iam::[0-9]{12}:role\/[A-Za-z0-9+=,.@_\/-]{1,64}$/)) {
        error('BUILD_TOOLS_DELIVERY_UPLOAD_ROLE_ARN 未配置或不是合法 IAM Role ARN')
    }
    env.DELIVERY_UPLOAD_ROLE_ARN_SAFE = deliveryRoleArn

    String callbackUrl = env.BUILD_TOOLS_CALLBACK_URL?.trim() ?: ''
    if (!validHttpsUrl(callbackUrl)) error('BUILD_TOOLS_CALLBACK_URL 必填，且必须是无空白字符的 HTTPS 地址')
    env.CALLBACK_URL_SAFE = callbackUrl

    String usePpe = env.BUILD_TOOLS_CALLBACK_USE_PPE?.trim() ?: '1'
    if (!(usePpe ==~ /^[01]$/)) error('BUILD_TOOLS_CALLBACK_USE_PPE 只能为 0 或 1')
    env.CALLBACK_USE_PPE_SAFE = usePpe

    String ttEnv = env.BUILD_TOOLS_CALLBACK_TT_ENV?.trim() ?: 'ppe_build-tools_test'
    if (!(ttEnv ==~ /^[A-Za-z0-9._-]{1,64}$/)) error('BUILD_TOOLS_CALLBACK_TT_ENV 格式非法')
    env.CALLBACK_TT_ENV_SAFE = ttEnv

    env.PROD_OBJECT_KEY = "${env.PROD_S3_DEST_PATH_SAFE}/${params.task_id}/${params.version_code}/app_${params.task_id}_v${params.version_code}.apk"
    env.PROD_OBJECT_URL = "${env.PROD_S3_DOWNLOAD_ORIGIN_SAFE}/${env.PROD_OBJECT_KEY}"
    echo "交付配置校验完成: bucket=${env.PROD_S3_BUCKET_SAFE}, key=${env.PROD_OBJECT_KEY}, callback=${env.CALLBACK_URL_SAFE}"
}

void validateNodeControlConfiguration() {
    // 逐项显式取值；env[name] 的动态下标会触发 sandbox 的 getAt 拦截
    String clusterName = env.BUILD_TOOLS_EKS_CLUSTER_NAME?.trim()
    if (!(clusterName ==~ /^[A-Za-z0-9][A-Za-z0-9-]{0,99}$/)) error('BUILD_TOOLS_EKS_CLUSTER_NAME 未配置或格式非法')
    String buildNodegroup = env.BUILD_TOOLS_EKS_BUILD_NODEGROUP?.trim()
    if (!(buildNodegroup ==~ /^[A-Za-z0-9][A-Za-z0-9-]{0,62}$/)) error('BUILD_TOOLS_EKS_BUILD_NODEGROUP 未配置或格式非法')

    String region = env.BUILD_TOOLS_AWS_REGION?.trim() ?: 'ap-southeast-1'
    if (!(region ==~ /^[a-z]{2}-[a-z]+-[0-9]{1,2}$/)) error('BUILD_TOOLS_AWS_REGION 格式非法')
    env.AWS_REGION_SAFE = region

    String roleArn = env.BUILD_TOOLS_NODE_CONTROL_ROLE_ARN?.trim() ?: ''
    if (!(roleArn ==~ /^arn:aws:iam::[0-9]{12}:role\/[A-Za-z0-9+=,.@_\/-]{1,64}$/)) {
        error('BUILD_TOOLS_NODE_CONTROL_ROLE_ARN 未配置或格式非法')
    }
    env.NODE_CONTROL_ROLE_ARN_SAFE = roleArn

    String enabled = env.BUILD_TOOLS_NODE_CONTROL_ENABLED?.trim()?.toLowerCase() ?: 'false'
    String drain = env.BUILD_TOOLS_NODE_CONTROL_DRAIN?.trim()?.toLowerCase() ?: 'true'
    if (!(enabled in ['true', 'false'])) error('BUILD_TOOLS_NODE_CONTROL_ENABLED 只能为 true/false')
    if (drain != 'true') error('BUILD_TOOLS_NODE_CONTROL_DRAIN 必须为 true')
    env.NODE_CONTROL_ENABLED_SAFE = enabled
    env.NODE_CONTROL_DRAIN_SAFE = drain

    int deleteTimeout
    int targetTotal
    try {
        deleteTimeout = (env.BUILD_TOOLS_NODE_CONTROL_DELETE_TIMEOUT_SECONDS?.trim() ?: '1800').toInteger()
        targetTotal = (env.BUILD_TOOLS_BUILD_NODE_TARGET_TOTAL?.trim() ?: '3').toInteger()
    } catch (NumberFormatException ignored) {
        error('节点删除超时与目标容量配置必须为整数')
    }
    if (deleteTimeout < 60 || deleteTimeout > 3600) error('BUILD_TOOLS_NODE_CONTROL_DELETE_TIMEOUT_SECONDS 必须在 60..3600 范围内')
    if (targetTotal < 1 || targetTotal > 2000) error('BUILD_TOOLS_BUILD_NODE_TARGET_TOTAL 必须在 1..2000 范围内；实际值还必须位于节点组 min/max 之间')
    env.NODE_CONTROL_DELETE_TIMEOUT_SAFE = deleteTimeout.toString()
    env.BUILD_NODE_TARGET_TOTAL_SAFE = targetTotal.toString()
}

boolean transferArtifactToProduction() {
    env.CURRENT_STAGE = 'DELIVERY_TRANSFER'
    int status = container('delivery') {
        withEnv([
            "STAGING_BUCKET_D=${env.STAGING_S3_BUCKET_SAFE}",
            "STAGING_REGION_D=${env.STAGING_S3_REGION_SAFE}",
            "STAGING_OBJECT_KEY_D=${env.STAGING_OBJECT_KEY}",
            "PROD_BUCKET_D=${env.PROD_S3_BUCKET_SAFE}",
            "PROD_REGION_D=${env.PROD_S3_REGION_SAFE}",
            "PROD_OBJECT_KEY_D=${env.PROD_OBJECT_KEY}",
            "PROD_DOWNLOAD_URL_D=${env.PROD_OBJECT_URL}",
            "EXPECTED_SHA256_D=${env.ARTIFACT_SHA256}",
            "EXPECTED_SIZE_D=${env.ARTIFACT_SIZE}",
            "EXPECTED_CERT_D=${env.SIGNING_CERT_SHA256 ?: ''}",
            "DELIVERY_ROLE_ARN_D=${env.DELIVERY_UPLOAD_ROLE_ARN_SAFE}",
            "TASK_ID_D=${params.task_id}",
            "BUILD_NUMBER_D=${env.BUILD_NUMBER}"
        ]) {
            sh(returnStatus: true, script: '''#!/usr/bin/env bash
set -euo pipefail
set +x
umask 077
export AWS_EC2_METADATA_DISABLED=true
export HOME=/tmp
rm -rf .build-tools-delivery; mkdir -p .build-tools-delivery
artifact=".build-tools-delivery/artifact.apk"

# 1) 从 staging 固定前缀读取（外层 delivery 凭据）
AWS_DEFAULT_REGION="$STAGING_REGION_D" timeout 10m aws s3api get-object \
  --bucket "$STAGING_BUCKET_D" --key "$STAGING_OBJECT_KEY_D" "$artifact" >/dev/null
test -s "$artifact"

# 2) 复验：大小 + SHA-256（交付镜像无 apksigner，证书指纹降级）
actual_size="$(stat -c %s "$artifact")"
actual_sha="$(sha256sum "$artifact" | cut -d' ' -f1)"
[[ "$actual_size" == "$EXPECTED_SIZE_D" ]] || { echo "staging 制品大小不符: $actual_size != $EXPECTED_SIZE_D" >&2; exit 33; }
[[ "$actual_sha" == "$EXPECTED_SHA256_D" ]] || { echo "staging 制品 SHA-256 不符: $actual_sha" >&2; exit 34; }
if [[ -n "${EXPECTED_CERT_D:-}" ]]; then
  echo 'WARN: 交付容器无 apksigner，签名指纹复验降级为 SHA-256 + 大小校验'
fi

# 3) 两级身份：换成只允许写生产 key 的内层角色
SESSION_POLICY=$(printf '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:PutObject","s3:GetObject"],"Resource":["arn:aws:s3:::%s/%s"]}]}' "$PROD_BUCKET_D" "$PROD_OBJECT_KEY_D")
CREDS=$(AWS_DEFAULT_REGION="$STAGING_REGION_D" timeout 60s aws sts assume-role \
  --role-arn "$DELIVERY_ROLE_ARN_D" \
  --role-session-name "build-tools-deliver-${TASK_ID_D}-${BUILD_NUMBER_D}" \
  --duration-seconds 900 \
  --policy "$SESSION_POLICY" \
  --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text)
read -r AK SK ST <<< "$CREDS"
export AWS_ACCESS_KEY_ID="$AK" AWS_SECRET_ACCESS_KEY="$SK" AWS_SESSION_TOKEN="$ST"

# 4) 写生产固定前缀（条件写，重复任务不覆盖既有产物）
AWS_DEFAULT_REGION="$PROD_REGION_D" timeout 10m aws s3api put-object \
  --bucket "$PROD_BUCKET_D" --key "$PROD_OBJECT_KEY_D" --body "$artifact" \
  --checksum-algorithm SHA256 --if-none-match "*" \
  --query '{etag:ETag,sha:ChecksumSHA256}' --output json >.build-tools-delivery/put.json

# 5) HeadObject 校验对象存在且大小一致
SIZE=$(AWS_DEFAULT_REGION="$PROD_REGION_D" aws s3api head-object \
  --bucket "$PROD_BUCKET_D" --key "$PROD_OBJECT_KEY_D" --query 'ContentLength' --output text)
[[ "$SIZE" == "$EXPECTED_SIZE_D" ]] || { echo "生产对象大小不符: $SIZE != $EXPECTED_SIZE_D" >&2; exit 36; }

# 6) 下载域名可达时复核 Content-Length（不可达不阻断）
if command -v curl >/dev/null 2>&1; then
  len="$(curl -fsS -I --connect-timeout 10 --max-time 20 "$PROD_DOWNLOAD_URL_D" 2>/dev/null \
    | awk 'tolower($1)=="content-length:"{print $2}' | tr -d '\\r' | tail -1 || true)"
  if [[ -n "$len" && "$len" != "$EXPECTED_SIZE_D" ]]; then
    echo "下载地址 Content-Length 不符: $len != $EXPECTED_SIZE_D" >&2; exit 37
  fi
fi
rm -f "$artifact"
echo "交付完成: key=$PROD_OBJECT_KEY_D"
''')
        }
    }
    if (status != 0) error("staging 下载、复验或生产上传失败(exit=${status})")
    env.DELIVERY_COMPLETED = 'true'
    echo "生产 S3 写入完成: key=${env.PROD_OBJECT_KEY}, url=${env.PROD_OBJECT_URL}"
    return true
}

void notifyBytecloud(boolean buildSucceeded) {
    env.CURRENT_STAGE = 'DELIVERY_CALLBACK'
    Map payload = [:]
    payload.taskId = params.task_id.toLong()
    payload.buildNumber = env.BUILD_NUMBER.toLong()
    payload.status = buildSucceeded ? 2 : 3

    String callbackPassword = env.CALLBACK_PASSWORD ?: ''
    String callbackKeystore = env.CALLBACK_KEYSTORE ?: ''
    if (buildSucceeded) {
        // 与线上 post.always 一致：构建成功但签名材料缺失时不允许发送半成品回调
        if (!callbackPassword || !callbackKeystore) {
            error('构建成功但签名材料未留存，拒绝发送不完整回调')
        }
        payload.password = callbackPassword
        payload.keystore = callbackKeystore
        payload.packageName = env.PACKAGE_NAME
        payload.versionCode = params.version_code.toLong()
        payload.packageUrl = env.PROD_OBJECT_URL
        payload.apkSize = env.ARTIFACT_SIZE.toLong()
    } else {
        if (callbackPassword && callbackKeystore) {
            payload.password = callbackPassword
            payload.keystore = callbackKeystore
        }
        payload.failReason = sanitizeError(env.ERROR_MESSAGE ?: '构建未完成', 2048)
    }

    String requestBody = writeJSON(returnText: true, json: payload, pretty: 0)
    // 502/504 是网关类瞬时错误，做有限重试（退避 5s、15s，最多 3 次尝试）；
    // 其他非 2xx（400/401/404…）与业务码非 0 属调用方/业务问题，重试无意义，直接判定失败。
    // 重试只发生在回调链路，不影响已经完成的制品交付与节点删除。
    int maxAttempts = 3
    int httpStatus = 0
    String responseBody = ''
    String lastError = ''

    for (int attempt = 1; attempt <= maxAttempts; attempt++) {
        httpStatus = 0
        responseBody = ''
        try {
            def response = httpRequest(
                url: env.CALLBACK_URL_SAFE,
                httpMode: 'POST',
                contentType: 'APPLICATION_JSON',
                customHeaders: [
                    [name: 'x-use-ppe', value: env.CALLBACK_USE_PPE_SAFE],
                    [name: 'x-tt-env', value: env.CALLBACK_TT_ENV_SAFE]
                ],
                requestBody: requestBody,
                validResponseCodes: '100:599',
                timeout: 30,
                quiet: true,
                consoleLogResponseBody: false
            )
            httpStatus = response.status as int
            responseBody = response.content ?: ''
        } catch (Throwable callbackFailure) {
            lastError = sanitizeError(callbackFailure.message ?: callbackFailure.toString(), 1000)
            if (attempt < maxAttempts) {
                int waitSec = (attempt == 1) ? 5 : 15
                echo "业务回调请求异常(第 ${attempt}/${maxAttempts} 次): ${lastError}；${waitSec}s 后重试"
                sleep(waitSec)
                continue
            }
            env.CALLBACK_ERROR = lastError
            echo "业务回调请求异常(第 ${attempt}/${maxAttempts} 次): ${lastError}；重试已耗尽，不回滚已经完成的交付动作"
            return
        }

        boolean gatewayError = (httpStatus == 502 || httpStatus == 504)
        if (gatewayError && attempt < maxAttempts) {
            int waitSec = (attempt == 1) ? 5 : 15
            echo "业务回调返回 HTTP ${httpStatus}（网关类错误），${waitSec}s 后重试（第 ${attempt + 1}/${maxAttempts} 次）"
            sleep(waitSec)
            continue
        }

        if (httpStatus < 200 || httpStatus >= 300) {
            String callbackResponseSnippet = sanitizeError(responseBody ?: '', 800)
            env.CALLBACK_ERROR = "HTTP ${httpStatus}"
            echo "业务回调返回非 2xx: HTTP ${httpStatus}（共尝试 ${attempt}/${maxAttempts} 次）；不回滚已经完成的交付动作"
            if (callbackResponseSnippet) {
                echo "业务回调响应体(脱敏, 最多800字符): ${callbackResponseSnippet}"
            } else {
                echo '业务回调响应体为空'
            }
            return
        }
        if (responseBody) {
            Map parsed = readJSON(text: responseBody, returnPojo: true)
            if (parsed.code?.toString() != '0') {
                env.CALLBACK_ERROR = "code=${parsed.code}"
                echo "业务回调业务码非 0: code=${parsed.code}；不回滚已经完成的交付动作"
                return
            }
        }
        env.CALLBACK_SUCCEEDED = 'true'
        echo "业务回调成功: task_id=${params.task_id}, build_number=${env.BUILD_NUMBER}, status=${payload.status}（第 ${attempt}/${maxAttempts} 次）"
        return
    }
}

// ===== 构建成功后立即 cordon 构建节点（AWS 版）=====
// 目的：堵住「构建 Pod 已释放、交付阶段尚未 terminate 该节点」这段窗口被其他构建 Pod 抢占
//       （节点盘上残留 keystore/deploy key/源码，复用即事故）。
// 容器：builder（构建 stage 的执行容器，自带 curl）。构建 Pod 的 SA token 默认不挂载，
//       这里通过 volume node-cordon 显式挂载一段短期 projected token。
// 权限：ClusterRole build-tools-cordon 仅授予 nodes get/patch（不带 delete）。
// 只在构建成功时调用：失败路径没有交付阶段去删节点，提前 cordon 会长期占住池容量。
void cordonBuildNode() {
    String node = (env.BUILD_NODE_NAME ?: '').trim()
    if (!(node ==~ /^[A-Za-z0-9._-]{1,253}$/)) {
        echo "cordon: 构建节点名缺失或非法(${node})，跳过 cordon（交付阶段仍会执行删除）"
        return
    }
    env.CURRENT_STAGE = 'BUILD_NODE_CORDON'
    long t0 = System.currentTimeMillis()
    int status = withEnv(["CORDON_NODE_SAFE=${node}"]) {
        sh(returnStatus: true, script: '''#!/usr/bin/env bash
set -uo pipefail
NODE="${CORDON_NODE_SAFE:?}"
TOK=/var/run/secrets/build-tools/node-cordon
test -r "$TOK/token" || { echo "cordon: 缺少 node-cordon token 挂载，跳过"; exit 3; }
TOKEN="$(cat "$TOK/token")"
API="https://kubernetes.default.svc/api/v1/nodes/${NODE}"
code="$(curl -sS --max-time 10 --cacert "$TOK/ca.crt" -X PATCH -H "Authorization: Bearer ${TOKEN}" \
  -H 'Content-Type: application/merge-patch+json' --data '{"spec":{"unschedulable":true}}' \
  -o /workspace/cordon_resp.json -w '%{http_code}' "$API")"
rc=$?
echo "cordon: node=${NODE} rc=${rc} http=${code}"
if [ "$rc" -ne 0 ]; then exit 4; fi
if [ "$code" != "200" ]; then echo "cordon: 响应=$(head -c 200 /workspace/cordon_resp.json)"; exit 5; fi
''')
    }
    if (status == 0) {
        markStage('build.cordon', t0)
    } else {
        echo "cordon 未生效(exit=${status})：节点在删除前仍可能被其他构建 Pod 抢占；交付阶段会照常删除该节点"
    }
}

// ===== EKS 构建节点组容量变更串行（coordination.k8s.io/v1 Lease）=====
// AWS 没有 VKE 的 NodePoolStatus(Updating) 互斥语义，但并发 terminate 会让 ASG 同时补多台，
// 造成容量震荡与瞬时超配。这里以节点组名为粒度，把「删除构建节点」这一动作串行化。
// 容器：node-control（readOnlyRootFilesystem=true），所有临时文件写 /workspace；
//       不用 curl 直连 API，统一走 kubectl（该镜像只保证有 kubectl + jq）。
// 权限：Role build-tools-eks-nodegroup-lease(ns=build-tools) → delivery SA leases get/create/update/patch。

String poolLeaseName() {
    String pool = (env.BUILD_TOOLS_EKS_BUILD_NODEGROUP ?: '').trim().toLowerCase()
    pool = pool.replaceAll(/[^a-z0-9-]/, '-').replaceAll(/-+/, '-').replaceAll(/^-+|-+$/, '')
    if (!(pool ==~ /^[a-z0-9][a-z0-9-]{0,40}$/)) return ''
    return ("eks-nodegroup-${pool}").take(63)
}

String poolLeaseHolder() {
    String attemptShort = (env.ATTEMPT_ID ?: '').take(8)
    return ("build-${env.BUILD_NUMBER}-${attemptShort}").take(128)
}

// 返回 true 表示已持有节点组变更锁（节点组名非法时退化为不锁的放行）。
boolean acquirePoolLease() {
    String lease = poolLeaseName()
    if (!lease) {
        echo 'pool-lock: 节点组名非法，无法构造 Lease 名，跳过加锁（退化为无锁行为）'
        return true
    }
    env.POOL_LEASE_HELD = 'false'
    env.CURRENT_STAGE = 'DELIVERY_POOL_LOCK'
    int status = 1
    withEnv([
        "LEASE_NAMESPACE=build-tools",
        "LEASE_NAME=${lease}",
        "LEASE_HOLDER=${poolLeaseHolder()}",
        "LEASE_TTL=360",
        "LEASE_WAIT=240"
    ]) {
        container('node-control') {
            status = sh(returnStatus: true, script: '''#!/usr/bin/env bash
set -uo pipefail
NS="${LEASE_NAMESPACE:?}"; NAME="${LEASE_NAME:?}"; HOLDER="${LEASE_HOLDER:?}"
TTL="${LEASE_TTL:?}"; WAIT="${LEASE_WAIT:?}"
export HOME=/workspace
export KUBECONFIG=/workspace/.kube/config
SA_DIR=/var/run/secrets/kubernetes.io/serviceaccount
test -r "$SA_DIR/token" || { echo "pool-lock: 缺少 SA token，无法加锁"; exit 3; }
mkdir -p /workspace/.kube
kubectl config set-cluster eks --server=https://kubernetes.default.svc.cluster.local --certificate-authority="$SA_DIR/ca.crt" >/dev/null 2>&1
kubectl config set-credentials sa --token="$(cat "$SA_DIR/token")" >/dev/null 2>&1
kubectl config set-context eks --cluster=eks --user=sa >/dev/null 2>&1
kubectl config use-context eks >/dev/null 2>&1
T="$(date -u +%Y-%m-%dT%H:%M:%S.000000Z)"
started=$(date +%s); DEADLINE=$(( started + WAIT )); try=0
while :; do
  try=$((try + 1))
  exist="$(kubectl get lease "$NAME" -n "$NS" -o json 2>/dev/null || true)"
  if [ -z "$exist" ]; then
    cat > /workspace/lease_body.json <<JSON
{"apiVersion":"coordination.k8s.io/v1","kind":"Lease","metadata":{"name":"${NAME}","namespace":"${NS}"},"spec":{"holderIdentity":"${HOLDER}","leaseDurationSeconds":${TTL},"acquireTime":"${T}","renewTime":"${T}"}}
JSON
    err="$(kubectl create -f /workspace/lease_body.json -n "$NS" 2>&1)"; rc=$?
    if [ "$rc" -eq 0 ]; then
      echo "pool-lock: acquired lease=${NAME} holder=${HOLDER} waited=$(( $(date +%s) - started ))s try=${try}"
      exit 0
    fi
    echo "pool-lock: create 未成功 err=${err:0:200} try=${try}"
  else
    holder="$(echo "$exist" | jq -r '.spec.holderIdentity // ""')"
    renew="$(echo "$exist" | jq -r '.spec.renewTime // ""')"
    ttl="$(echo "$exist" | jq -r '.spec.leaseDurationSeconds // 60')"
    rv="$(echo "$exist" | jq -r '.metadata.resourceVersion // ""')"
    free=0; how=none; e=0
    if [ -z "$holder" ]; then
      free=1; how=reuse
    elif [ -n "$renew" ]; then
      e="$(echo "$renew" | jq -r 'try (sub("\\.[0-9]+Z$";"Z") | fromdateiso8601) catch 0' 2>/dev/null || echo 0)"
      if [ "$e" -gt 0 ] && [ $(( e + ttl )) -le "$(date +%s)" ]; then free=1; how=steal; fi
    else
      echo "pool-lock: 解析不到 renewTime(holder=${holder})，保守等待"
    fi
    if [ "$free" = 1 ]; then
      echo "$exist" | jq --arg h "$HOLDER" --arg t "$T" --argjson ttl "$TTL" --arg rv "$rv" \
        '.spec.holderIdentity=$h | .spec.leaseDurationSeconds=$ttl | .spec.acquireTime=$t | .spec.renewTime=$t | .metadata.resourceVersion=$rv' > /workspace/lease_take.json
      err="$(kubectl replace -f /workspace/lease_take.json 2>&1)"; rc=$?
      if [ "$rc" -eq 0 ]; then
        echo "pool-lock: acquired(${how}) lease=${NAME} holder=${HOLDER} prev=${holder:-none} waited=$(( $(date +%s) - started ))s try=${try}"
        exit 0
      fi
      echo "pool-lock: 抢占未成功 err=${err:0:200} try=${try}"
    else
      echo "pool-lock: waiting holder=${holder} expired_in=$(( e + ttl - $(date +%s) ))s"
    fi
  fi
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then
    echo "pool-lock: 等待 ${WAIT}s 仍未取得锁，放弃本次加锁"
    exit 5
  fi
  sleep $(( 15 + RANDOM % 10 ))
done
''')
        }
    }
    if (status == 0) {
        env.POOL_LEASE_HELD = 'true'
        startPoolLeaseRenew()
        return true
    }
    echo "pool-lock: 未取得节点组变更锁(exit=${status})"
    return false
}

// 释放：清空 holderIdentity 让等待方立刻可抢，而不是干等 TTL 到期。
void releasePoolLease() {
    stopPoolLeaseRenew()
    if (env.POOL_LEASE_HELD != 'true') return
    env.POOL_LEASE_HELD = 'false'
    String lease = poolLeaseName()
    if (!lease) return
    withEnv([
        "LEASE_NAMESPACE=build-tools",
        "LEASE_NAME=${lease}",
        "LEASE_HOLDER=${poolLeaseHolder()}",
        "LEASE_TTL=360"
    ]) {
        container('node-control') {
            sh(returnStatus: true, script: '''#!/usr/bin/env bash
set -uo pipefail
NS="${LEASE_NAMESPACE:?}"; NAME="${LEASE_NAME:?}"; HOLDER="${LEASE_HOLDER:?}"; TTL="${LEASE_TTL:?}"
export HOME=/workspace
export KUBECONFIG=/workspace/.kube/config
exist="$(kubectl get lease "$NAME" -n "$NS" -o json 2>/dev/null || true)"
if [ -z "$exist" ]; then echo "pool-lock: Lease 不存在，跳过释放"; exit 0; fi
cur="$(echo "$exist" | jq -r '.spec.holderIdentity // ""')"
if [ "$cur" != "$HOLDER" ]; then echo "pool-lock: 锁已不属于本构建(cur=${cur:-none} me=${HOLDER})，跳过释放"; exit 0; fi
rv="$(echo "$exist" | jq -r '.metadata.resourceVersion')"
echo "$exist" | jq --argjson ttl "$TTL" --arg rv "$rv" '.spec={"leaseDurationSeconds":$ttl} | .metadata.resourceVersion=$rv' > /workspace/lease_rel.json
if kubectl replace -f /workspace/lease_rel.json >/dev/null 2>&1; then echo "pool-lock: released lease=${NAME}"; else echo "pool-lock: 释放未成功（锁将由 TTL 到期回收）"; fi
''')
        }
    }
}

// ===== 锁续期 =====
// 单次删除硬上限 1800s，而锁 TTL 只有 360s；不续期会在删除进行中过期并被别人抢走。
// 续期只在仍是自己持锁时 patch renewTime；进程异常消失则回落到 TTL 自然过期。
void startPoolLeaseRenew() {
    String lease = poolLeaseName()
    if (!lease) return
    int status = withEnv([
        "LEASE_NAMESPACE=build-tools",
        "LEASE_NAME=${lease}",
        "LEASE_HOLDER=${poolLeaseHolder()}",
        "LEASE_RENEW_EVERY=120"
    ]) {
        container('node-control') {
            sh(returnStatus: true, script: '''#!/usr/bin/env bash
set -uo pipefail
export NS="${LEASE_NAMESPACE:?}" NAME="${LEASE_NAME:?}" HOLDER="${LEASE_HOLDER:?}" EVERY="${LEASE_RENEW_EVERY:?}"
export HOME=/workspace
export KUBECONFIG=/workspace/.kube/config
test -r /var/run/secrets/kubernetes.io/serviceaccount/token || { echo "pool-lock: renew 缺少 SA token，跳过续期"; exit 3; }
cat > /workspace/pool_renew.sh <<'RENEW_EOF'
#!/usr/bin/env bash
set -uo pipefail
echo $$ > /workspace/pool_renew.pid
while :; do
  sleep "$EVERY"
  exist="$(kubectl get lease "$NAME" -n "$NS" -o json 2>/dev/null || true)"
  if [ -z "$exist" ]; then echo "renew: Lease 不存在，停止续期"; exit 0; fi
  cur="$(echo "$exist" | jq -r '.spec.holderIdentity // ""')"
  if [ "$cur" != "$HOLDER" ]; then echo "renew: 锁已易主(cur=${cur:-none})，停止续期"; exit 0; fi
  T="$(date -u +%Y-%m-%dT%H:%M:%S.000000Z)"
  if kubectl patch lease "$NAME" -n "$NS" --type=merge -p '{"spec":{"renewTime":"'"$T"'"}}' >/dev/null 2>&1; then
    echo "renew: holder=${HOLDER} patched at=${T}"
  else
    echo "renew: patch 失败，跳过本轮"
  fi
done
RENEW_EOF
chmod 700 /workspace/pool_renew.sh
rm -f /workspace/pool_renew.log /workspace/pool_renew.pid
nohup bash /workspace/pool_renew.sh > /workspace/pool_renew.log 2>&1 < /dev/null &
sleep 2
if [ -f /workspace/pool_renew.pid ] && kill -0 "$(cat /workspace/pool_renew.pid)" 2>/dev/null; then
  echo "pool-lock: renew 已启动 pid=$(cat /workspace/pool_renew.pid) every=${EVERY}s"
  exit 0
fi
echo "pool-lock: renew 启动失败，退化为按 TTL 过期"
exit 5
''')
        }
    }
    if (status == 0) env.POOL_LEASE_RENEW_ACTIVE = 'true'
}

// 释放前必须先停续期：否则释放后新持锁者会被本进程继续刷新 renewTime。
void stopPoolLeaseRenew() {
    if (env.POOL_LEASE_RENEW_ACTIVE != 'true') return
    env.POOL_LEASE_RENEW_ACTIVE = 'false'
    container('node-control') {
        sh(returnStatus: true, script: '''#!/usr/bin/env bash
if [ ! -f /workspace/pool_renew.pid ]; then echo "pool-lock: 无续期进程"; exit 0; fi
pid="$(cat /workspace/pool_renew.pid)"
if kill -0 "$pid" 2>/dev/null; then echo "pool-lock: renew 进程存活 pid=${pid}"; else echo "pool-lock: renew 进程已不在 pid=${pid}（异常退出，锁将按 TTL 过期）"; fi
kill "$pid" 2>/dev/null || true
sleep 1
kill -9 "$pid" 2>/dev/null || true
rm -f /workspace/pool_renew.pid
echo "pool-lock: renew 已停止 pid=${pid}"
echo "pool-lock: 续期记录(最近 3 条):"
tail -3 /workspace/pool_renew.log 2>/dev/null || echo "  (无续期记录)"
''')
    }
}

void deleteBuildNode() {
    env.CURRENT_STAGE = 'DELIVERY_NODE_DELETE'
    if ((env.NODE_CONTROL_ENABLED_SAFE ?: 'false') != 'true') {
        echo 'node-control 自动删除保持关闭（BUILD_TOOLS_NODE_CONTROL_ENABLED=false）；跳过节点删除'
        return
    }
    if (!(env.BUILD_NODE_NAME ==~ /^[A-Za-z0-9._-]{1,253}$/)) error('BUILD_NODE_NAME 缺失或非法，拒绝执行不确定目标的节点删除')
    String safeTaskId = (params.task_id ==~ /^\d+$/) ? params.task_id : 'invalid'
    String safeAttemptId = (env.ATTEMPT_ID ==~ /^[0-9a-f-]{36}$/) ? env.ATTEMPT_ID : 'missing'
    // AWS 版实现：kubectl cordon/drain + ec2 terminate + 三层轮询（Node 消失 / 实例 terminated / Ready 数达标）。
    // 只观察不写容量：禁止调用 autoscaling set-desired-capacity，补容交给 ASG。
    // 删除本身幂等（重复 cordon 安全、重复 terminate 为 no-op），对竞态失败重试一次。
    int status = 1
    for (int attempt = 1; attempt <= 2; attempt++) {
        // 节点组变更串行：抢不到锁就不提交 terminate，避免并发缩容被 ASG 同时补容放大
        if (!acquirePoolLease()) {
            if (attempt < 2) {
                int waitSec = 30 + attempt * 15
                echo "节点组变更锁未取得，${waitSec}s 后重试"
                sleep(waitSec)
            }
            continue
        }
        try {
        echo ">>> [node-control] attempt=${attempt}/2 node=${env.BUILD_NODE_NAME} region=${env.AWS_REGION_SAFE} cluster=${env.BUILD_TOOLS_EKS_CLUSTER_NAME?.trim()} nodegroup=${env.BUILD_TOOLS_EKS_BUILD_NODEGROUP?.trim()} drain=${env.NODE_CONTROL_DRAIN_SAFE} timeout=${env.NODE_CONTROL_DELETE_TIMEOUT_SAFE}s target_total=${env.BUILD_NODE_TARGET_TOTAL_SAFE}"
        status = withEnv([
            "TASK_ID_SAFE=${safeTaskId}", "ATTEMPT_ID_SAFE=${safeAttemptId}",
            "BUILD_NODE_SAFE=${env.BUILD_NODE_NAME}",
            "REGION_SAFE=${env.AWS_REGION_SAFE}",
            "CLUSTER_SAFE=${env.BUILD_TOOLS_EKS_CLUSTER_NAME.trim()}",
            "NODE_POOL_SAFE=${env.BUILD_TOOLS_EKS_BUILD_NODEGROUP.trim()}",
            "ROLE_TRN_SAFE=${env.NODE_CONTROL_ROLE_ARN_SAFE}",
            "DRAIN_SAFE=${env.NODE_CONTROL_DRAIN_SAFE}",
            "DELETE_TIMEOUT_SAFE=${env.NODE_CONTROL_DELETE_TIMEOUT_SAFE}",
            "TARGET_TOTAL_SAFE=${env.BUILD_NODE_TARGET_TOTAL_SAFE}"
        ]) {
            container('node-control') {
                sh(returnStatus: true, script: '''#!/usr/bin/env bash
set -uo pipefail
export HOME=/workspace
export KUBECONFIG=/workspace/.kube/config
SA_DIR=/var/run/secrets/kubernetes.io/serviceaccount
mkdir -p /workspace/.kube

echo "[nc] task=${TASK_ID_SAFE} attempt=${ATTEMPT_ID_SAFE} role=${ROLE_TRN_SAFE}"
echo "[nc] target node=${BUILD_NODE_SAFE} group=${NODE_POOL_SAFE} cluster=${CLUSTER_SAFE} region=${REGION_SAFE}"

# --- 校验 1：不得删自己所在节点 ---
if [ "$BUILD_NODE_SAFE" = "${MY_NODE_NAME:-__none__}" ]; then
  echo "[nc][fail] 目标节点就是 node-control 自身所在节点，拒绝删除"; exit 22
fi

# --- kubeconfig（用 projected SA token + 集群内地址）---
kubectl config set-cluster eks --server=https://kubernetes.default.svc.cluster.local \
  --certificate-authority="$SA_DIR/ca.crt" >/dev/null 2>&1
kubectl config set-credentials sa --token="$(cat "$SA_DIR/token")" >/dev/null 2>&1
kubectl config set-context eks --cluster=eks --user=sa >/dev/null 2>&1
kubectl config use-context eks >/dev/null 2>&1

# --- 校验 2：目标必须属于既定构建节点组 ---
GROUP_ON_NODE="$(kubectl get node "$BUILD_NODE_SAFE" -o jsonpath='{.metadata.labels.eks\\.amazonaws\\.com/nodegroup}' 2>/dev/null)"
if [ "$GROUP_ON_NODE" != "$NODE_POOL_SAFE" ]; then
  echo "[nc][fail] 节点所属节点组为 '$GROUP_ON_NODE'，期望 '$NODE_POOL_SAFE'，拒绝删除"; exit 23
fi

# --- 校验 3：从 providerID 解析实例 ID（唯一可信来源）---
PROVIDER="$(kubectl get node "$BUILD_NODE_SAFE" -o jsonpath='{.spec.providerID}' 2>/dev/null)"
INSTANCE_ID="${PROVIDER##*/}"
case "$INSTANCE_ID" in
  i-*) : ;;
  *) echo "[nc][fail] 无法从 providerID '$PROVIDER' 解析实例 ID"; exit 24 ;;
esac
echo "[nc] node=$BUILD_NODE_SAFE instance=$INSTANCE_ID"

# --- 删除前基线 ---
DESIRED_BEFORE="$(aws eks describe-nodegroup --region "$REGION_SAFE" --cluster-name "$CLUSTER_SAFE" \
  --nodegroup-name "$NODE_POOL_SAFE" --query 'nodegroup.scalingConfig.desiredSize' --output text 2>&1)" || {
  echo "[nc][fail] describe-nodegroup 失败: $DESIRED_BEFORE"; exit 25; }
ready_count() {
  # 必须排除被删节点：cordon 后它仍是 Ready=True，否则 L3 会在删除瞬间就误判达成
  kubectl get nodes -l "eks.amazonaws.com/nodegroup=$NODE_POOL_SAFE" -o json 2>/dev/null \
    | jq --arg del "$BUILD_NODE_SAFE" '[.items[] | select(.metadata.name != $del) | select(any(.status.conditions[]; .type=="Ready" and .status=="True"))] | length' 2>/dev/null || echo 0
}
READY_BEFORE="$(ready_count)"
echo "[nc] baseline desired=$DESIRED_BEFORE ready=$READY_BEFORE target=${TARGET_TOTAL_SAFE}"

# --- cordon + drain（drain 失败不得强杀）---
if [ "${DRAIN_SAFE:-true}" = "true" ]; then
  kubectl cordon "$BUILD_NODE_SAFE" || { echo "[nc][fail] cordon 失败"; exit 26; }
  if ! kubectl drain "$BUILD_NODE_SAFE" --ignore-daemonsets --delete-emptydir-data --force --timeout=600s; then
    echo "[nc][fail] drain 失败：检查 PDB / DaemonSet / 本地盘；不执行 terminate"
    kubectl uncordon "$BUILD_NODE_SAFE" >/dev/null 2>&1 || true
    exit 27
  fi
  echo "[nc] drained"
fi

# --- terminate（ASG 会自动补足 desired）---
TERM_STATE="$(aws ec2 terminate-instances --region "$REGION_SAFE" --instance-ids "$INSTANCE_ID" \
  --query 'TerminatingInstances[0].CurrentState.Name' --output text 2>&1)" || {
  echo "[nc][fail] terminate 失败: $TERM_STATE"; exit 28; }
echo "[nc] terminate accepted state=$TERM_STATE"

# --- 主动删除 Node 对象 ---
# 实例已进入 shutting-down，kubelet 即将停止。不主动删的话要等 node-monitor-grace-period
# 再加驱逐，实测 Node 对象要 63-91s 才从 K8s 消失，白白拖长阶段耗时。
# 实例尚未真正停止时 kubelet 可能短暂重新注册 Node，因此最多重删 3 次。
for i in 1 2 3; do
  kubectl delete node "$BUILD_NODE_SAFE" --ignore-not-found >/dev/null 2>&1 || true
  sleep 2
  if ! kubectl get node "$BUILD_NODE_SAFE" >/dev/null 2>&1; then
    echo "[nc] node object deleted (try=$i)"
    break
  fi
done

# --- 三层轮询 ---
DEADLINE=$(( $(date +%s) + ${DELETE_TIMEOUT_SAFE:-1800} ))
INTERVAL=5
L1=0; L2=0; L3=0
while [ "$(date +%s)" -lt "$DEADLINE" ]; do
  if ! kubectl get node "$BUILD_NODE_SAFE" >/dev/null 2>&1; then L1=1; fi
  STATE="$(aws ec2 describe-instances --region "$REGION_SAFE" --instance-ids "$INSTANCE_ID" \
    --query 'Reservations[0].Instances[0].State.Name' --output text 2>/dev/null || echo unknown)"
  if [ "$STATE" = "terminated" ]; then L2=1; fi
  READY_NOW="$(ready_count)"
  if [ "${READY_NOW:-0}" -ge "${TARGET_TOTAL_SAFE:-3}" ]; then L3=1; fi
  echo "[nc] poll l1_k8s_gone=$L1 l2_ec2_terminated=$L2 l3_ready=$L3 state=$STATE ready=$READY_NOW"
  if [ "$L1" = 1 ] && [ "$L2" = 1 ] && [ "$L3" = 1 ]; then break; fi
  sleep "$INTERVAL"
  INTERVAL=$(( INTERVAL < 30 ? INTERVAL * 2 : 30 ))
done

if [ "$L1" != 1 ] || [ "$L2" != 1 ] || [ "$L3" != 1 ]; then
  echo "[nc][fail] 超时：l1=$L1 l2=$L2 l3=$L3；转人工核查，本脚本未做任何容量写入"; exit 29
fi

READY_AFTER="$(ready_count)"
echo "[nc][ok] removed node=$BUILD_NODE_SAFE instance=$INSTANCE_ID ready $READY_BEFORE->$READY_AFTER desired_before=$DESIRED_BEFORE"
echo "[nc][note] 容量由 ASG 自动补足，未调用 set-desired-capacity"
exit 0
''')
            }
        }
        } finally {
            releasePoolLease()
        }
        if (status == 0) { break }
        if (attempt < 2) {
            echo "节点删除首次失败(exit=${status})，20s 后重试一次（构建 Pod 可能仍在释放中）"
            sleep 20
        }
    }
    if (status != 0) error("节点删除失败(exit=${status})；详见上方 [nc] 日志（超时转人工，未做容量写入）")
    echo "构建节点删除流程完成: node=${env.BUILD_NODE_NAME}"
}

void runDeliveryGuarded() {
    List<String> failures = []
    boolean buildOk = (env.BUILD_OUTCOME == 'SUCCESS' && env.STAGING_UPLOAD_COMPLETED == 'true')
    long t0
    try {
        t0 = System.currentTimeMillis(); validateDeliveryConfiguration(); markStage('deliver.config', t0)
        t0 = System.currentTimeMillis(); validateNodeControlConfiguration(); markStage('deliver.node-control-config', t0)
        if (buildOk) {
            t0 = System.currentTimeMillis(); transferArtifactToProduction(); markStage('deliver.transfer-to-prod', t0)
            t0 = System.currentTimeMillis(); notifyBytecloud(true); markStage('deliver.callback', t0)
        } else {
            echo "构建未成功(outcome=${env.BUILD_OUTCOME ?: 'UNKNOWN'})，跳过制品链路，仅回传失败结果"
            t0 = System.currentTimeMillis(); notifyBytecloud(false); markStage('deliver.callback', t0)
        }
    } catch (Throwable failure) {
        String summary = sanitizeError(failure.message ?: failure.toString(), 1500)
        failures << "交付失败: ${summary}"
        echo failures[-1]
        if (!env.CALLBACK_SUCCEEDED) {
            try {
                notifyBytecloud(false)
            } catch (Throwable callbackFailure) {
                failures << "失败回调异常: ${sanitizeError(callbackFailure.message ?: callbackFailure.toString(), 1000)}"
                echo failures[-1]
            }
        }
    } finally {
        try {
            t0 = System.currentTimeMillis()
            deleteBuildNode()
        } catch (Throwable deleteFailure) {
            String summary = sanitizeError(deleteFailure.message ?: deleteFailure.toString(), 1500)
            failures << "节点删除失败: ${summary}"
            echo failures[-1]
        } finally {
            markStage('deliver.delete-node', t0)
        }
        sh 'rm -rf .build-tools-delivery || true'
    }

    // 结果收敛：构建或交付任一失败 → FAILURE；制品已交付但业务回调失败 → UNSTABLE（不阻断删节点）
    if (failures) {
        env.CONTROL_ERROR_MESSAGE = failures.join(' | ').take(2048)
        currentBuild.result = (env.BUILD_OUTCOME == 'CANCELLED') ? 'ABORTED' : 'FAILURE'
    } else if (env.BUILD_OUTCOME == 'CANCELLED') {
        currentBuild.result = 'ABORTED'
    } else if (env.BUILD_OUTCOME != 'SUCCESS') {
        currentBuild.result = 'FAILURE'
    } else if (env.CALLBACK_ERROR) {
        currentBuild.result = 'UNSTABLE'
        echo "制品已交付但业务回调失败(${env.CALLBACK_ERROR})，置 UNSTABLE 并等待补偿重发"
    } else {
        currentBuild.result = 'SUCCESS'
    }
    echo "流水线最终结果: build_outcome=${env.BUILD_OUTCOME}, delivered=${env.DELIVERY_COMPLETED ?: 'false'}, callback=${env.CALLBACK_SUCCEEDED ?: 'false'}, result=${currentBuild.result}"
}

pipeline {
    agent none

    options {
        timestamps()
        skipDefaultCheckout(true)
    }

    parameters {
        string(name: 'task_id', defaultValue: '', description: '打包任务唯一标识 ID（Int64，必填）', trim: true)
        string(name: 'github_url', defaultValue: '', description: 'GitHub 克隆地址（公仓 HTTPS；私仓配合 deploy_key 使用 SSH over 443）', trim: true)
        string(name: 'commit_id', defaultValue: '', description: '目标 Commit Hash（必填）', trim: true)
        string(name: 'version_code', defaultValue: '', description: '业务版本号（Int64，必填）', trim: true)
        password(name: 'password', defaultValue: '', description: '外部签名密钥库密码（与 keystore 成对；不进入交付消息）')
        text(name: 'keystore', defaultValue: '', description: 'Base64 PKCS12 密钥库（可选；不进入交付消息）')
        password(name: 'deploy_key', defaultValue: '', description: 'GitHub 私仓 SSH Deploy Key（可选；仅拉取阶段临时落盘）')
    }

    stages {
        stage('构建 Pod：校验、拉取、签名、验签与 staging 上传') {
            agent {
                kubernetes {
                    cloud 'build-tools'
                    namespace 'build-tools'
                    slaveConnectTimeout 300
                    idleMinutes 0
                    activeDeadlineSeconds 7200
                    podRetention never()
                    yaml '''
apiVersion: v1
kind: Pod
metadata:
  labels:
    jenkins: build-tools-slave
    workload: build-tools
spec:
  serviceAccountName: build-tools
  automountServiceAccountToken: false
  restartPolicy: Never
  securityContext:
    fsGroup: 1000
    fsGroupChangePolicy: OnRootMismatch
  tolerations:
  - key: dedicated
    operator: Equal
    value: build-tools
    effect: NoSchedule
  affinity:
    nodeAffinity:
      requiredDuringSchedulingIgnoredDuringExecution:
        nodeSelectorTerms:
        - matchExpressions:
          - key: workload.domain
            operator: In
            values: [build-tools]
    podAntiAffinity:
      requiredDuringSchedulingIgnoredDuringExecution:
      - labelSelector:
          matchLabels:
            workload: build-tools
        topologyKey: kubernetes.io/hostname
  containers:
  - name: jnlp
    image: <AWS_ACCOUNT_ID>.dkr.ecr.<REGION>.amazonaws.com/buildtools/jnlp:3383.vc8881d4b_0e76-1-jdk25
    imagePullPolicy: IfNotPresent
    resources:
      requests: {cpu: "100m", memory: "256Mi"}
      limits: {cpu: "500m", memory: "512Mi"}
    volumeMounts:
    - {name: workspace, mountPath: /workspace}
  - name: builder
    image: <AWS_ACCOUNT_ID>.dkr.ecr.<REGION>.amazonaws.com/buildtools/builder:1.6
    imagePullPolicy: IfNotPresent
    command: ["sleep"]
    args: ["infinity"]
    resources:
      requests: {cpu: "3", memory: "5Gi"}
      limits: {cpu: "4", memory: "7Gi"}
    env:
    - name: BUILD_NODE_NAME
      valueFrom:
        fieldRef: {fieldPath: spec.nodeName}
    volumeMounts:
    - {name: workspace, mountPath: /workspace}
    - {name: signing-escrow-token, mountPath: /var/run/secrets/build-tools/signing-escrow, readOnly: true}
    - {name: node-cordon, mountPath: /var/run/secrets/build-tools/node-cordon, readOnly: true}
  - name: uploader
    image: <AWS_ACCOUNT_ID>.dkr.ecr.<REGION>.amazonaws.com/buildtools/awscli:2.34.0
    imagePullPolicy: IfNotPresent
    command: ["sleep"]
    args: ["infinity"]
    securityContext:
      runAsNonRoot: true
      runAsUser: 1000
      runAsGroup: 1000
      allowPrivilegeEscalation: false
      capabilities: {drop: ["ALL"]}
      seccompProfile: {type: RuntimeDefault}
    resources:
      requests: {cpu: "100m", memory: "128Mi"}
      limits: {cpu: "500m", memory: "512Mi"}
    env:
    - name: BUILD_NODE_NAME
      valueFrom:
        fieldRef: {fieldPath: spec.nodeName}
    volumeMounts:
    - {name: workspace, mountPath: /workspace}
  volumes:
  - name: workspace
    emptyDir: {}
  - name: node-cordon
    projected:
      defaultMode: 292
      sources:
      - serviceAccountToken:
          expirationSeconds: 3600
          path: token
      - configMap:
          name: kube-root-ca.crt
          items:
          - key: ca.crt
            path: ca.crt
  - name: signing-escrow-token
    projected:
      defaultMode: 256
      sources:
      - serviceAccountToken:
          audience: build-tools-signing-escrow
          expirationSeconds: 3600
          path: token
'''
                }
            }
            steps {
                container('builder') {
                    script {
                        runBuildGuarded()
                    }
                }
                container('tos-uploader') {
                    script {
                        if (env.BUILD_OUTCOME == 'SUCCESS' && env.STAGING_UPLOAD_COMPLETED != 'true') {
                            // 正常路径的上传在 helper 内显式切换容器；此保护分支不应触发。
                            error('内部状态异常：构建成功但 staging 上传未完成')
                        }
                    }
                }
            }
        }

        stage('Deliver：下载 staging、复验、生产上传、回调与删除构建节点') {
            options {
                // node-control 单次删除最长 1800s（BUILD_TOOLS_NODE_CONTROL_DELETE_TIMEOUT_SECONDS），
                // stage 预算必须大于“下载+复验+上传+回调+删节点”之和，否则 stage 先被掐断、finally 来不及执行
                timeout(time: 45, unit: 'MINUTES')
            }
            agent {
                kubernetes {
                    cloud 'build-tools-delivery'
                    namespace 'build-tools-delivery'
                    slaveConnectTimeout 300
                    idleMinutes 0
                    activeDeadlineSeconds 5400
                    podRetention never()
                    yaml '''
apiVersion: v1
kind: Pod
metadata:
  labels:
    jenkins: build-tools-delivery-slave
    workload: build-tools-delivery
spec:
  serviceAccountName: build-tools-delivery
  automountServiceAccountToken: false
  restartPolicy: Never
  securityContext:
    fsGroup: 1000
    fsGroupChangePolicy: OnRootMismatch
  tolerations:
  - key: dedicated
    operator: Equal
    value: build-tools-delivery
    effect: NoSchedule
  affinity:
    nodeAffinity:
      requiredDuringSchedulingIgnoredDuringExecution:
        nodeSelectorTerms:
        - matchExpressions:
          - key: workload.domain
            operator: In
            values: [build-tools-delivery]
    podAntiAffinity:
      requiredDuringSchedulingIgnoredDuringExecution:
      - labelSelector:
          matchLabels:
            workload: build-tools-delivery
        topologyKey: kubernetes.io/hostname
  containers:
  - name: jnlp
    image: <AWS_ACCOUNT_ID>.dkr.ecr.<REGION>.amazonaws.com/buildtools/jnlp:3383.vc8881d4b_0e76-1-jdk25
    imagePullPolicy: IfNotPresent
    resources:
      requests: {cpu: "100m", memory: "256Mi"}
      limits: {cpu: "500m", memory: "512Mi"}
    volumeMounts:
    - {name: workspace, mountPath: /workspace}
  - name: delivery
    image: <AWS_ACCOUNT_ID>.dkr.ecr.<REGION>.amazonaws.com/buildtools/awscli:2.34.0
    imagePullPolicy: IfNotPresent
    command: ["sleep"]
    args: ["infinity"]
    securityContext:
      runAsNonRoot: true
      runAsUser: 1000
      runAsGroup: 1000
      allowPrivilegeEscalation: false
      capabilities: {drop: ["ALL"]}
      seccompProfile: {type: RuntimeDefault}
    resources:
      requests: {cpu: "500m", memory: "512Mi"}
      limits: {cpu: "1", memory: "1Gi"}
    volumeMounts:
    - {name: workspace, mountPath: /workspace}
  - name: node-control
    image: <AWS_ACCOUNT_ID>.dkr.ecr.<REGION>.amazonaws.com/buildtools/node-control-aws:1.0
    imagePullPolicy: IfNotPresent
    command: ["sleep"]
    args: ["infinity"]
    securityContext:
      runAsNonRoot: true
      runAsUser: 1000
      runAsGroup: 1000
      allowPrivilegeEscalation: false
      readOnlyRootFilesystem: true
      capabilities: {drop: ["ALL"]}
      seccompProfile: {type: RuntimeDefault}
    resources:
      requests: {cpu: "100m", memory: "128Mi"}
      limits: {cpu: "500m", memory: "512Mi"}
    env:
    # MY_NODE_NAME 用于拒绝删除 node-control 自身所在节点
    - name: MY_NODE_NAME
      valueFrom:
        fieldRef:
          fieldPath: spec.nodeName
    # readOnlyRootFilesystem=true，aws-cli 与 kubectl 需要可写 HOME/KUBECONFIG
    - name: HOME
      value: /workspace
    volumeMounts:
    - {name: workspace, mountPath: /workspace}
    - {name: kubernetes-api-token, mountPath: /var/run/secrets/kubernetes.io/serviceaccount, readOnly: true}
  volumes:
  - name: workspace
    emptyDir: {}
  - name: kubernetes-api-token
    projected:
      # 0444：node-control 以 runAsUser 1000 运行，0400(root) 会 Permission denied 读不到 token
      defaultMode: 292
      sources:
      - serviceAccountToken:
          expirationSeconds: 3600
          path: token
      - configMap:
          name: kube-root-ca.crt
          items:
          - key: ca.crt
            path: ca.crt
      - downwardAPI:
          items:
          - path: namespace
            fieldRef:
              fieldPath: metadata.namespace
'''
                }
            }
            steps {
                script {
                    runDeliveryGuarded()
                }
            }
        }
    }

    post {
        always {
            script {
                env.CALLBACK_PASSWORD = ''
                env.CALLBACK_KEYSTORE = ''
                env.password = ''
                env.keystore = ''
                env.deploy_key = ''
                env.SIGNING_ESCROW_URL_SAFE = ''
                if (env.STAGE_TIMINGS) {
                    echo "阶段耗时汇总(ms): ${env.STAGE_TIMINGS}"
                    currentBuild.description = "timings(ms): ${env.STAGE_TIMINGS}".take(1024)
                }
            }
        }
    }
}
