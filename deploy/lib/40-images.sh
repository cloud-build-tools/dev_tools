#!/usr/bin/env bash
#
# Copyright (c) 2026 ByteDance Ltd. and/or its affiliates.
# SPDX-License-Identifier: Apache-2.0
#
# Licensed under the Apache License, Version 2.0; see LICENSE at the repository root.
# Third-party components and licenses: see THIRD-PARTY.md.

# 阶段 ecr：镜像仓库 + 镜像构建/搬运 + digest 固化
#
# 镜像来源（IMAGE_SOURCE）：
#   repo   —— 用 build-tools 仓库的 Dockerfile 现场构建（默认）
#             builder:          $REPO_DIR/builder           （docker build -f builder/Dockerfile builder/）
#             node-control-aws: $REPO_DIR/node-control-aws  （awscli 2.34.0 + kubectl 1.33.4）
#   retag  —— 从上游/火山 CR 原样搬运（builder 与火山 1.6 字节级同一份）
#   none   —— 只建仓库，镜像由 CI 推送
# jnlp / awscli 始终是从官方镜像 retag（没有 Dockerfile，也不需要）。

ecr_phase() {
  step "5/10 ECR 镜像仓库与镜像"
  ensure_account_id
  require_vars AWS_ACCOUNT_ID
  ECR_REGISTRY="${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"
  export ECR_REGISTRY

  local repo
  for repo in $ECR_REPOS; do
    if awsr ecr describe-repositories --repository-names "$repo" >/dev/null 2>&1; then
      ok "仓库已存在 $repo"
    else
      run awsr ecr create-repository --repository-name "$repo" \
        --image-scanning-configuration scanOnPush=true \
        --encryption-configuration encryptionType=AES256
      record_created "ecr-repo $repo"
      ok "创建仓库 $repo"
    fi
  done

  case "${IMAGE_SOURCE:-repo}" in
    repo)  images_from_repo ;;
    retag) images_from_upstream ;;
    none)  hint "IMAGE_SOURCE=none：只准备仓库，镜像由 CI 推送" ;;
    *)     die "IMAGE_SOURCE 只能是 repo / retag / none" ;;
  esac

  ecr_digests
}

# ---------------------------------------------------------------- 仓库构建
images_from_repo() {
  [ "${IMAGE_PUSH:-1}" = "1" ] || { hint "IMAGE_PUSH=0，跳过构建推送（仓库已就绪）"; return 0; }
  prepare_repo
  verify_repo_checksums
  ecr_login

  require_vars BUILDX_PLATFORM_ARCH
  if [ "$BUILDX_PLATFORM_ARCH" != "x86_64" ]; then
    die "builder 镜像只支持 linux/amd64（Dockerfile 第一个 RUN 有 uname -m 断言）；当前 $BUILDX_PLATFORM_ARCH"
  fi

  # builder：上下文必须是 builder/（.dockerignore 与 gradle/warmup 都在里面）
  log "构建 builder（约 7 GB，首次含 Gradle 依赖预热，20–40 分钟）"
  run docker build -t "build-tools/builder:${BUILDER_TAG}" \
    -f "$REPO_DIR/builder/Dockerfile" "$REPO_DIR/builder"
  run docker tag "build-tools/builder:${BUILDER_TAG}" "$ECR_REGISTRY/$ECR_REPO_PREFIX/builder:${BUILDER_TAG}"
  run docker push "$ECR_REGISTRY/$ECR_REPO_PREFIX/builder:${BUILDER_TAG}"
  ok "builder -> $ECR_REPO_PREFIX/builder:${BUILDER_TAG}"

  # node-control-aws
  log "构建 node-control-aws"
  run docker build -t "build-tools/node-control-aws:${NODECONTROL_TAG}" \
    -f "$REPO_DIR/node-control-aws/Dockerfile" "$REPO_DIR/node-control-aws"
  run docker tag "build-tools/node-control-aws:${NODECONTROL_TAG}" \
    "$ECR_REGISTRY/$ECR_REPO_PREFIX/node-control-aws:${NODECONTROL_TAG}"
  run docker push "$ECR_REGISTRY/$ECR_REPO_PREFIX/node-control-aws:${NODECONTROL_TAG}"
  ok "node-control-aws -> $ECR_REPO_PREFIX/node-control-aws:${NODECONTROL_TAG}"

  # jnlp / awscli 直接取官方镜像 retag
  push_public "jenkins/inbound-agent:${JNLP_TAG}" "$ECR_REPO_PREFIX/jnlp:${JNLP_TAG}"
  push_public "public.ecr.aws/aws-cli/aws-cli:${AWSCLI_TAG}" "$ECR_REPO_PREFIX/awscli:${AWSCLI_TAG}"

  builder_selfcheck
}

prepare_repo() {
  REPO_DIR="${REPO_DIR:-$SCRIPT_DIR/../build-tools}"
  if [ -f "$REPO_DIR/builder/Dockerfile" ]; then
    ok "使用本地仓库副本 $REPO_DIR"
    return 0
  fi
  [ "${GIT_CLONE:-0}" = "1" ] || {
    if [ "$DRY_RUN" = "1" ]; then
      warn "dry-run：仓库副本 $REPO_DIR 不存在，跳过构建演示（真实执行会直接失败）"
      return 0
    fi
    die "找不到仓库副本 $REPO_DIR
      把仓库放到跳板机上（任选其一）：
        git clone -b ${REPO_REF:-main} ${REPO_URL:?REPO_URL 未设置} $REPO_DIR
        scp -r <本地clone> <跳板机>:$REPO_DIR
      或在 build-tools.env 设 REPO_DIR / GIT_CLONE=1"
  }
  run git clone -b "${REPO_REF:-main}" \
    "${REPO_URL:?REPO_URL 未设置}" "$REPO_DIR"
}

verify_repo_checksums() {
  [ "${SKIP_CHECKSUM:-0}" = "1" ] && { warn "SKIP_CHECKSUM=1，跳过 SHA256SUMS 校验"; return 0; }
  if [ ! -f "$REPO_DIR/SHA256SUMS" ]; then warn "仓库缺 SHA256SUMS，跳过校验"; return 0; fi
  if [ "$DRY_RUN" = "1" ]; then
    printf '%s[dry-run] (cd %s && shasum -a 256 -c SHA256SUMS)%s\n' "$C_DIM" "$REPO_DIR" "$C_OFF"; return 0
  fi
  local out
  if out=$(cd "$REPO_DIR" && shasum -a 256 -c SHA256SUMS 2>&1); then
    ok "SHA256SUMS 校验通过（$(echo "$out" | wc -l | tr -d ' ') 个文件）"
  else
    echo "$out" | grep -v ': OK$' | head -20 >&2
    die "SHA256SUMS 校验失败：构建上下文与合规基线不一致，拒绝构建"
  fi
}

builder_selfcheck() {
  [ "$DRY_RUN" = "1" ] && return 0
  log "builder 自检（构建脚本 hash / gradle / NDK / 只读缓存）"
  docker run --rm --entrypoint bash "$ECR_REGISTRY/$ECR_REPO_PREFIX/builder:${BUILDER_TAG}" -c '
    set -e
    echo "build_apk.sh  $(sha256sum /opt/build-tools/bin/build-tools_build_apk.sh | cut -d" " -f1)"
    echo "gradle utils $(readlink -f /opt/gradle)"
    for v in 8.13 9.1.0 9.3.1; do /opt/gradle-$v/bin/gradle --version | grep -m1 "^Gradle "; done
    ls /opt/android-sdk/ndk
    echo "RO cache     $GRADLE_RO_DEP_CACHE"
    du -sh "$GRADLE_RO_DEP_CACHE" 2>/dev/null || true
  ' 2>&1 | sed 's/^/       /' || warn "自检未通过，检查镜像内容"
  hint "expect build_apk.sh = b1d0378f…f82621（改名+合规声明头版本；改名前 1.6 旧 hash 为 71659c45…72ba01）"
}

# ---------------------------------------------------------------- 上游搬运
images_from_upstream() {
  [ "${IMAGE_PUSH:-1}" = "1" ] || { hint "IMAGE_PUSH=0，跳过搬运"; return 0; }
  ecr_login
  push_public "jenkins/inbound-agent:${JNLP_TAG}" "$ECR_REPO_PREFIX/jnlp:${JNLP_TAG}"
  push_public "public.ecr.aws/aws-cli/aws-cli:${AWSCLI_TAG}" "$ECR_REPO_PREFIX/awscli:${AWSCLI_TAG}"
  # builder 只在仓库内构建（IMAGE_SOURCE=repo），不从上游搬运，避免引入外部镜像来源
}

push_public() { # src dst
  local src=$1 dst=$2
  run docker pull "$src"
  run docker tag "$src" "$ECR_REGISTRY/$dst"
  run docker push "$ECR_REGISTRY/$dst"
  ok "推送 $dst"
}

ecr_login() {
  runsh "aws ecr get-login-password --region $AWS_REGION | docker login --username AWS --password-stdin $ECR_REGISTRY"
}

# ---------------------------------------------------------------- digest 固化
ecr_digests() {
  [ "$DRY_RUN" = "1" ] && return 0
  step "镜像 digest（Jenkinsfile 里应写 repo@sha256:... 或至少核对 tag 与 digest 对应）"
  printf '%-56s %-12s %s\n' "IMAGE" "TAG" "DIGEST"
  local pair repo tag digest
  for pair in "$ECR_REPO_PREFIX/jnlp:${JNLP_TAG}" \
              "$ECR_REPO_PREFIX/builder:${BUILDER_TAG}" \
              "$ECR_REPO_PREFIX/awscli:${AWSCLI_TAG}" \
              "$ECR_REPO_PREFIX/node-control-aws:${NODECONTROL_TAG}"; do
    repo=${pair%%:*}; tag=${pair##*:}
    digest=$(awsr ecr describe-images --repository-name "$repo" --image-ids "imageTag=$tag" \
             --query 'imageDetails[0].imageDigest' --output text 2>/dev/null || echo "-")
    printf '%-56s %-12s %s\n' "$repo" "$tag" "$digest"
  done
  aws_cli_ifnone_match_check
}

# aws-cli 2.15.30 不支持条件写：上线前的硬门槛
aws_cli_ifnone_match_check() {
  local img="$ECR_REGISTRY/$ECR_REPO_PREFIX/awscli:${AWSCLI_TAG}" n
  if ! have docker; then
    hint "本机无 docker，跳过门槛检查；在节点内执行：aws s3api put-object help | grep -c none-match（必须 ≥1）"
    return 0
  fi
  n=$(docker run --rm --entrypoint sh "$img" -c 'aws s3api put-object help 2>&1 | grep -c none-match' 2>/dev/null || echo 0)
  if [ "${n:-0}" -ge 1 ]; then ok "aws-cli 支持 --if-none-match（${img}）"
  else warn "aws-cli 不支持 --if-none-match，staging 上传必然失败，请换 2.34.0+"; fi
}
