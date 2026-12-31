#!/usr/bin/env bash
#
# Copyright (c) 2026 ByteDance Ltd. and/or its affiliates.
# SPDX-License-Identifier: Apache-2.0
#
# Licensed under the Apache License, Version 2.0; see LICENSE at the repository root.
# Third-party components and licenses: see THIRD-PARTY.md.

# ============================================================================
# Build Tools AWS(ROW) 一键部署
#
#   用法：
#     cp build-tools.env.example build-tools.env && vi build-tools.env     # 填参数
#     ./deploy-build-tools-aws.sh preflight                        # 先体检
#     ./deploy-build-tools-aws.sh all --yes                        # 全量部署
#     ./deploy-build-tools-aws.sh verify                           # 只读核验
#
#   分阶段（可单独重跑，全部幂等）：
#     preflight network eks nodegroups net-custom rebuild-nodes
#     ecr s3 iam k8s jenkins entry job job-script verify
#
#   常用开关：
#     --dry-run    只读调用照常执行，写操作只打印
#     --yes        跳过交互确认（CI/无人值守）
#     --env-file   指定参数文件（默认 ./build-tools.env）
# ============================================================================
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# ---- 公共库（先加载，保证 die/log 可用） -----------------------------------
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

ENV_FILE="$SCRIPT_DIR/build-tools.env"
PHASE=""
DRY_RUN=0
ASSUME_YES=0

ALL_PHASES="preflight network eks nodegroups net-custom ecr s3 iam k8s jenkins entry job job-script verify"
SINGLE_PHASES="$ALL_PHASES rebuild-nodes"

usage() {
  cat <<USAGE
============================================================================
Build Tools AWS(ROW) 一键部署

  用法：
    cp build-tools.env.example build-tools.env && vi build-tools.env     # 填参数
    ./deploy-build-tools-aws.sh preflight                        # 先体检
    ./deploy-build-tools-aws.sh all --yes                        # 全量部署
    ./deploy-build-tools-aws.sh verify                           # 只读核验

  分阶段（可单独重跑，全部幂等）：
    preflight network eks nodegroups net-custom rebuild-nodes
    ecr s3 iam k8s jenkins entry job job-script verify

  常用开关：
    --dry-run    只读调用照常执行，写操作只打印
    --yes        跳过交互确认（CI/无人值守）
    --env-file   指定参数文件（默认 ./build-tools.env）
============================================================================
USAGE
  printf '\n可用阶段：\n  %s\n' "$(echo $SINGLE_PHASES)"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)  DRY_RUN=1 ;;
    --yes|-y)   ASSUME_YES=1 ;;
    --env-file) ENV_FILE=${2:?--env-file 需要一个路径}; shift ;;
    --phase)    PHASE=${2:?--phase 需要一个阶段名}; shift ;;
    --list)     echo $SINGLE_PHASES; exit 0 ;;
    -h|--help)  usage; exit 0 ;;
    -*)         die "未知开关：$1（--help 查看用法）" ;;
    *)          PHASE=$1 ;;
  esac
  shift
done

[ -n "$PHASE" ] || { usage; exit 1; }

# ---- 参数文件 --------------------------------------------------------------
if [ -f "$ENV_FILE" ]; then
  log "加载参数：$ENV_FILE"
  set -a
  # shellcheck disable=SC1090
  . "$ENV_FILE"
  set +a
elif [ "$PHASE" != "help" ]; then
  die "找不到参数文件 $ENV_FILE
      先执行：cp $SCRIPT_DIR/build-tools.env.example $ENV_FILE
      再按 README「参数说明」逐项填写（标 [必填] 的不能空）"
fi

# ---- 默认值（对应当前线上环境，可在 build-tools.env 覆盖） ---------------------
: "${CLUSTER_NAME:=${EKS_CLUSTER_NAME:-build-tools-eks}}"
: "${AWS_REGION:=ap-southeast-1}"
: "${K8S_VERSION:=1.33}"
: "${KUBECTL_CONTEXT:=build-tools-eks}"
: "${NETWORK_MODE:=reuse}"
: "${ENABLE_CUSTOM_NETWORKING:=1}"
: "${CREATE_ECR_ENDPOINTS:=0}"
: "${EKS_ENDPOINT_PUBLIC:=true}"
: "${EKS_ENDPOINT_PRIVATE:=true}"

: "${CLUSTER_ROLE_NAME:=BuildToolsEKSClusterRole}"
: "${NODE_ROLE_NAME:=BuildToolsBuildNodeRole}"
: "${NODE_DISK_GIB:=200}"
: "${NODE_AMI_TYPE:=AL2023_x86_64_STANDARD}"

: "${BUILD_NG_NAME:=build-tools-c6i}"
: "${BUILD_INSTANCE:=m6i.xlarge}"
: "${BUILD_MIN:=0}"; : "${BUILD_MAX:=5}"; : "${BUILD_DESIRED:=4}"
: "${CONTROL_NG_NAME:=build-tools-control}"
: "${CONTROL_INSTANCE:=m6i.large}"
: "${CONTROL_MIN:=1}"; : "${CONTROL_MAX:=2}"; : "${CONTROL_DESIRED:=1}"
: "${DELIVERY_NG_NAME:=build-tools-delivery}"
: "${DELIVERY_INSTANCE:=m6i.large}"
: "${DELIVERY_MIN:=1}"; : "${DELIVERY_MAX:=2}"; : "${DELIVERY_DESIRED:=1}"
: "${CREATE_SIGN_NG:=0}"
: "${SIGN_NG_NAME:=build-tools-sign}"
: "${SIGN_INSTANCE:=c6i.4xlarge}"
: "${SIGN_MIN:=2}"; : "${SIGN_MAX:=2}"; : "${SIGN_DESIRED:=2}"

: "${BUILD_NAMESPACE:=build-tools}"
: "${DELIVERY_NAMESPACE:=build-tools-delivery}"
: "${CONTROL_NAMESPACE:=build-tools-control}"
: "${JENKINS_NAMESPACE:=jenkins}"
: "${CONTROL_DOMAIN:=build-tools-control}"
: "${STORAGE_CLASS:=build-tools-gp3}"

: "${STAGING_BUCKET:=build-tools-staging}"
: "${PROD_BUCKET:=build-tools-online}"
: "${STAGING_PREFIX:=staging/}"
: "${PROD_PREFIX:=builds/}"
: "${STAGING_TTL_DAYS:=30}"

: "${STAGING_WRITER_ROLE:=BuildToolsStagingWriterRole}"
: "${STAGING_UPLOAD_ROLE:=BuildToolsStagingUploadRole}"
: "${DELIVERY_ROLE:=BuildToolsDeliveryRole}"
: "${DELIVERY_UPLOAD_ROLE:=BuildToolsDeliveryUploadRole}"
: "${NODE_CONTROL_ROLE:=BuildToolsNodeControlRole}"
: "${EBS_CSI_ROLE:=BuildToolsEbsCsiRole}"

: "${ECR_REPO_PREFIX:=build-tools}"
: "${ECR_REPOS:=build-tools/jnlp build-tools/builder build-tools/awscli build-tools/node-control-aws}"
: "${JNLP_TAG:=3383.vc8881d4b_0e76-1-jdk25}"
: "${BUILDER_TAG:=v6}"
: "${AWSCLI_TAG:=2.34.0}"
: "${NODECONTROL_TAG:=1.0}"
: "${IMAGE_SOURCE:=repo}"
: "${IMAGE_PUSH:=0}"
: "${REPO_DIR:=$SCRIPT_DIR/../build-tools}"
: "${REPO_URL:=}"
: "${REPO_REF:=main}"
: "${BUILDX_PLATFORM_ARCH:=$(uname -m)}"
: "${GIT_CLONE:=0}"
: "${SKIP_CHECKSUM:=0}"

: "${CHART_VERSION:=5.11.0}"
: "${ADMIN_USER:=admin}"
: "${JENKINS_NODEPORT:=30080}"
: "${NODE_CONTROL_ENABLED:=false}"
: "${NODE_CONTROL_TIMEOUT:=1800}"
: "${BUILD_TARGET_TOTAL:=3}"

: "${NLB_NAME:=build-tools-jenkins-nlb}"
: "${TG_NAME:=build-tools-jenkins-tg}"
: "${REBUILD_NODES_ON_DEPLOY:=0}"

# ---- kubeconfig 统一到一处 -------------------------------------------------
# 某些非登录环境（SSM RunCommand、systemd、CI 容器）HOME 为空，kubectl 会退化为
# 读取 /.kube/config，导致 update-kubeconfig 写入了 /root/.kube/config 而 kubectl
# 仍报 context 不存在。这里显式钉住 KUBECONFIG。
: "${HOME:=/root}"
: "${KUBECONFIG:=$HOME/.kube/config}"
export HOME KUBECONFIG

# ---- 环境变量导出（供 render 模板替换） ------------------------------------
export AWS_REGION CLUSTER_NAME K8S_VERSION KUBECTL_CONTEXT NETWORK_MODE
export VPC_ID NODE_SUBNETS POD_SUBNETS EKS_SG_ID NETWORK_AZS NODE_SUBNET_CIDRS POD_SUBNET_CIDRS
export BUILD_NG_NAME CONTROL_NG_NAME DELIVERY_NG_NAME SIGN_NG_NAME
export BUILD_NAMESPACE DELIVERY_NAMESPACE CONTROL_NAMESPACE JENKINS_NAMESPACE
export BUILD_TARGET_TOTAL CONTROL_DOMAIN STORAGE_CLASS
export STAGING_BUCKET PROD_BUCKET STAGING_PREFIX PROD_PREFIX STAGING_TTL_DAYS
export STAGING_WRITER_ROLE STAGING_UPLOAD_ROLE DELIVERY_ROLE DELIVERY_UPLOAD_ROLE NODE_CONTROL_ROLE EBS_CSI_ROLE
export ECR_REGISTRY ECR_REPO_PREFIX JNLP_TAG BUILDER_TAG AWSCLI_TAG NODECONTROL_TAG
export IMAGE_SOURCE IMAGE_PUSH REPO_DIR REPO_URL REPO_REF BUILDX_PLATFORM_ARCH
export ADMIN_USER JENKINS_NODEPORT NODE_CONTROL_ENABLED NODE_CONTROL_TIMEOUT
export NLB_NAME TG_NAME NLB_SUBNET_ID
export AWS_ACCOUNT_ID

# ---- 加载阶段模块 ----------------------------------------------------------
for m in "$SCRIPT_DIR"/lib/[0-9]*.sh; do
  # shellcheck disable=SC1090
  . "$m"
done
state_init

# ---- preflight -------------------------------------------------------------
preflight_phase() {
  step "0/10 环境体检"
  local miss=()
  have aws      || miss+=("aws")
  have kubectl  || miss+=("kubectl")
  have curl     || miss+=("curl")
  [ ${#miss[@]} -eq 0 ] || die "缺少命令：${miss[*]}（在跳板机/构建机上执行）"
  hint "helm 只在 jenkins 阶段必需"

  if [ "$DRY_RUN" != "1" ]; then
    local arn
    arn=$(aws sts get-caller-identity --query 'Arn' --output text 2>/dev/null) || die "AWS 凭据不可用（aws configure / 实例角色）"
    ok "身份 $arn"
    local acct
    acct=$(aws sts get-caller-identity --query 'Account' --output text)
    if [ -n "${AWS_ACCOUNT_ID:-}" ] && [ "$AWS_ACCOUNT_ID" != "$acct" ]; then
      die "账号不匹配：参数 AWS_ACCOUNT_ID=${AWS_ACCOUNT_ID}，实际 ${acct}（防止在错误账号上建资源）"
    fi
    AWS_ACCOUNT_ID=$acct
    state_set AWS_ACCOUNT_ID "$AWS_ACCOUNT_ID"
    ECR_REGISTRY="${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"

    local r
    r=$(aws configure get region 2>/dev/null || true)
    [ "$r" = "$AWS_REGION" ] || warn "aws cli 默认 region=${r}，与参数 AWS_REGION=$AWS_REGION 不一致；脚本内已显式 --region，无需修改"

    if awsr eks describe-cluster --name "$CLUSTER_NAME" >/dev/null 2>&1; then
      ok "集群已存在 ${CLUSTER_NAME}（将走增量/核对路径）"
    else
      hint "集群 $CLUSTER_NAME 不存在，eks 阶段会创建"
    fi
  fi

  cat <<SUMMARY

  部署参数摘要
  ├─ 账号 / Region      ${AWS_ACCOUNT_ID:-(dry-run 未取)} / ${AWS_REGION}
  ├─ 集群 / 版本        ${CLUSTER_NAME} / ${K8S_VERSION}
  ├─ 网络模式           ${NETWORK_MODE}$([ "$NETWORK_MODE" = reuse ] && echo "  VPC=${VPC_ID:-未填}")
  ├─ 节点组             ${BUILD_NG_NAME}(${BUILD_INSTANCE} ×${BUILD_DESIRED}) ${CONTROL_NG_NAME}(${CONTROL_INSTANCE} ×${CONTROL_DESIRED}) ${DELIVERY_NG_NAME}(${DELIVERY_INSTANCE} ×${DELIVERY_DESIRED})$([ "$CREATE_SIGN_NG" = 1 ] && echo " ${SIGN_NG_NAME}(${SIGN_INSTANCE} ×${SIGN_DESIRED})")
  ├─ 桶                 ${STAGING_BUCKET} / ${PROD_BUCKET}（TTL ${STAGING_TTL_DAYS}d）
  ├─ Jenkins            chart ${CHART_VERSION}，NodePort ${JENKINS_NODEPORT}，admin=${ADMIN_USER}
  └─ 入口               NLB ${NLB_NAME} / TG ${TG_NAME}

SUMMARY
}

run_phase() {
  case "$1" in
    preflight)     preflight_phase ;;
    network)       network_phase ;;
    eks)           eks_phase ;;
    nodegroups)    nodegroups_phase ;;
    net-custom)    netcustom_phase ;;
    rebuild-nodes) rebuild_nodes_phase ;;
    ecr)           ecr_phase ;;
    s3)            s3_phase ;;
    iam)           iam_phase ;;
    k8s)           k8s_phase ;;
    jenkins)       jenkins_phase ;;
    entry)         entry_phase ;;
    job)           job_phase ;;
    job-script)    job_script_phase ;;
    verify)        verify_phase ;;
    *) die "未知阶段：$1（--list 查看）" ;;
  esac
}

case "$PHASE" in
  all)
    for p in $ALL_PHASES; do run_phase "$p"; done
    step "收尾"
    if [ "${ENABLE_CUSTOM_NETWORKING:-1}" = "1" ] && [ "${REBUILD_NODES_ON_DEPLOY:-0}" != "1" ]; then
      warn "custom networking 已配置，但节点未重建：新 Pod 仍可能拿到 node 子网 IP。"
      hint "无构建在跑时执行：$0 rebuild-nodes --yes"
    fi
    hint "手工项：镜像 retag（火山 CR 只能在跳板机拉）→ Job 首次审批 → 打开 BUILD_TOOLS_NODE_CONTROL_ENABLED"
    ;;
  *)
    run_phase "$PHASE"
    ;;
esac
