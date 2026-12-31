#!/usr/bin/env bash
#
# Copyright (c) 2026 ByteDance Ltd. and/or its affiliates.
# SPDX-License-Identifier: Apache-2.0
#
# Licensed under the Apache License, Version 2.0; see LICENSE at the repository root.
# Third-party components and licenses: see THIRD-PARTY.md.

# 阶段 eks：集群角色、EKS 集群、六个 add-on、kubeconfig

eks_phase() {
  step "2/10 EKS 集群"
  ensure_account_id
  ensure_cluster_role
  ensure_cluster
  ensure_addons
  kubeconfig_init
}

ensure_cluster_role() {
  local role="$CLUSTER_ROLE_NAME" arn trust
  arn="arn:aws:iam::${AWS_ACCOUNT_ID}:role/${role}"
  if aws iam get-role --role-name "$role" >/dev/null 2>&1; then
    ok "集群角色已存在 $role"
  else
    trust='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"eks.amazonaws.com"},"Action":"sts:AssumeRole"}]}'
    if [ "$DRY_RUN" = "1" ]; then
      printf '%s[dry-run] create-role %s (eks.amazonaws.com)%s\n' "$C_DIM" "$role" "$C_OFF"
    else
      aws iam create-role --role-name "$role" --assume-role-policy-document "$trust" >/dev/null \
        || die "创建集群角色失败"
      record_created "role $arn"
      ok "创建集群角色 $role"
    fi
  fi
  run aws iam attach-role-policy --role-name "$role" \
    --policy-arn arn:aws:iam::aws:policy/AmazonEKSClusterPolicy
  CLUSTER_ROLE_ARN="$arn"
  state_set CLUSTER_ROLE_ARN "$arn"
}

ensure_cluster() {
  local status
  status=$(awsr eks describe-cluster --name "$CLUSTER_NAME" \
           --query 'cluster.status' --output text 2>/dev/null || true)
  if [ -n "$status" ] && [ "$status" != "None" ]; then
    ok "集群已存在 ${CLUSTER_NAME}（status=${status}），跳过创建"
  else
    require_vars NODE_SUBNETS
    local subnets
    subnets="$NODE_SUBNETS"
    [ -n "${POD_SUBNETS:-}" ] || warn "POD_SUBNETS 为空，节点与 Pod 将共用子网（不推荐，IP 消耗快）"
    local vpc_cfg="subnetIds=${subnets// /,}"
    vpc_cfg="$vpc_cfg,securityGroupIds=${EKS_SG_ID:-}"
    [ -n "${EKS_SG_ID:-}" ] || vpc_cfg="${vpc_cfg%,*}"
    vpc_cfg="$vpc_cfg,endpointPublicAccess=${EKS_ENDPOINT_PUBLIC:-true},endpointPrivateAccess=${EKS_ENDPOINT_PRIVATE:-true}"
    run awsr eks create-cluster \
      --name "$CLUSTER_NAME" \
      --role-arn "$CLUSTER_ROLE_ARN" \
      --resources-vpc-config "$vpc_cfg" \
      --kubernetes-version "$K8S_VERSION"
    record_created "eks-cluster $CLUSTER_NAME"
    wait_until "集群 $CLUSTER_NAME ACTIVE（约 10–15 分钟）" 1800 bash -c \
      "[ \"\$(aws --region $AWS_REGION eks describe-cluster --name $CLUSTER_NAME --query 'cluster.status' --output text)\" = ACTIVE ]"
  fi
  # 补全 k8s 版本与 OIDC 信息
  local ver
  ver=$(awsr eks describe-cluster --name "$CLUSTER_NAME" \
    --query 'cluster.version' --output text 2>/dev/null || true)
  [ -n "$ver" ] && [ "$ver" != "None" ] || ver="$K8S_VERSION"
  state_set CLUSTER_VERSION "$ver"
  ok "集群版本 ${ver}（期望 ${K8S_VERSION}）"
}

ensure_addons() {
  local addon installed
  local addons="vpc-cni coredns kube-proxy eks-pod-identity-agent aws-ebs-csi-driver snapshot-controller"
  # aws cli 的 text 输出以制表符/换行分隔，必须先压成空格，否则 grep " $addon " 永远不命中，
  # 会对已存在的 add-on 反复 create-addon 并拿到 ResourceInUseException
  installed=$(awsr eks list-addons --cluster-name "$CLUSTER_NAME" \
              --query 'addons' --output text 2>/dev/null | tr '\t\n' '  ' || true)
  for addon in $addons; do
    if echo " $installed " | grep -q " $addon "; then
      ok "add-on 已存在 $addon"
      continue
    fi
    run awsr eks create-addon --cluster-name "$CLUSTER_NAME" --addon-name "$addon" \
      --resolve-conflicts OVERWRITE
    record_created "addon $addon"
    # 注意：coredns / kube-proxy / ebs-csi 都是工作负载型 add-on，节点组还没建时
    # 必然 DEGRADED（no nodes available）。这里只等“创建流程结束”，DEGRADED 交给
    # nodegroups 之后复核，否则本阶段会稳定超时失败。
    wait_until "add-on $addon 创建流程结束" 900 bash -c \
      "[ \"\$(aws --region $AWS_REGION eks describe-addon --cluster-name $CLUSTER_NAME --addon-name $addon --query 'addon.status' --output text 2>/dev/null)\" != CREATING ]"
    local st
    st=$(awsr eks describe-addon --cluster-name "$CLUSTER_NAME" --addon-name "$addon" --query 'addon.status' --output text 2>/dev/null)
    if [ "$st" = "ACTIVE" ]; then
      ok "add-on $addon ACTIVE"
    else
      warn "add-on $addon 状态 $st（节点组未就绪时属预期，nodegroups 之后复核）"
    fi
  done
  # EBS CSI 依赖的节点角色权限（IRSA/Pod Identity 之外，节点角色需能建卷）
  # 节点角色在 nodegroups 阶段才创建，单独跑 eks 阶段时它还不存在，这里只做“存在才挂”
  if ! awsr iam get-role --role-name "$NODE_ROLE_NAME" >/dev/null 2>&1; then
    warn "节点角色 $NODE_ROLE_NAME 尚未创建，跳过 AmazonEBSCSIDriverPolicy（nodegroups 阶段会补）"
  elif ! aws iam list-attached-role-policies --role-name "$NODE_ROLE_NAME" 2>/dev/null \
       | grep -q AmazonEBSCSIDriverPolicy; then
    run aws iam attach-role-policy --role-name "$NODE_ROLE_NAME" \
      --policy-arn arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy
  fi
}
