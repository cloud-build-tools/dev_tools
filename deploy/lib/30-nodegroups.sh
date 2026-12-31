#!/usr/bin/env bash
#
# Copyright (c) 2026 ByteDance Ltd. and/or its affiliates.
# SPDX-License-Identifier: Apache-2.0
#
# Licensed under the Apache License, Version 2.0; see LICENSE at the repository root.
# Third-party components and licenses: see THIRD-PARTY.md.

# 阶段 nodegroups：节点角色 + 三个执行域节点组（build / control / delivery），可选 sign 池
# 说明：EKS 托管节点组由 ASG 维持 desiredSize，删除节点后自动补容——这一点与火山 VKE 相反

nodegroups_phase() {
  step "3/10 节点组"
  ensure_account_id
  ensure_node_role
  nodegroup_ensure "$BUILD_NG_NAME"    "$BUILD_INSTANCE"    "$BUILD_MIN"    "$BUILD_MAX"    "$BUILD_DESIRED"    "build-tools"    1 "$NODE_SUBNETS"
  nodegroup_ensure "$CONTROL_NG_NAME"  "$CONTROL_INSTANCE"  "$CONTROL_MIN"  "$CONTROL_MAX"  "$CONTROL_DESIRED"  "build-tools-control"  0 "$NODE_SUBNETS"
  nodegroup_ensure "$DELIVERY_NG_NAME" "$DELIVERY_INSTANCE" "$DELIVERY_MIN" "$DELIVERY_MAX" "$DELIVERY_DESIRED" "build-tools-delivery" 1 "$NODE_SUBNETS"
  if [ "${CREATE_SIGN_NG:-0}" = "1" ]; then
    nodegroup_ensure "$SIGN_NG_NAME" "$SIGN_INSTANCE" "$SIGN_MIN" "$SIGN_MAX" "$SIGN_DESIRED" "build-tools-sign" 1 "$NODE_SUBNETS"
  fi
  kubectl_init_if_possible
}

ensure_node_role() {
  local role="$NODE_ROLE_NAME" arn trust
  arn="arn:aws:iam::${AWS_ACCOUNT_ID}:role/${role}"
  if aws iam get-role --role-name "$role" >/dev/null 2>&1; then
    ok "节点角色已存在 $role"
  else
    trust='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}'
    if [ "$DRY_RUN" = "1" ]; then
      printf '%s[dry-run] create-role %s (ec2.amazonaws.com)%s\n' "$C_DIM" "$role" "$C_OFF"
    else
      aws iam create-role --role-name "$role" --assume-role-policy-document "$trust" >/dev/null \
        || die "创建节点角色失败"
      record_created "role $arn"
      ok "创建节点角色 $role"
    fi
  fi
  local p
  for p in AmazonEKSWorkerNodePolicy AmazonEKS_CNI_Policy AmazonEC2ContainerRegistryReadOnly; do
    run aws iam attach-role-policy --role-name "$role" --policy-arn "arn:aws:iam::aws:policy/$p"
  done
  # EBS CSI 需要能建卷/挂卷。eks 阶段建 add-on 时节点角色还不存在，那一步会跳过；
  # 必须在这里补上，否则 ebs-csi-controller 起来后立刻 liveness 失败、CrashLoopBackOff，
  # Jenkins 的 PVC 永远 Pending，jenkins 阶段 helm --wait 超时。
  if ! aws iam list-attached-role-policies --role-name "$role" 2>/dev/null | grep -q AmazonEBSCSIDriverPolicy; then
    run aws iam attach-role-policy --role-name "$role" \
      --policy-arn arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy
  fi
  # 托管节点组要求角色挂在实例配置里
  if ! aws iam get-instance-profile --instance-profile-name "$role" >/dev/null 2>&1; then
    if [ "$DRY_RUN" = "1" ]; then
      printf '%s[dry-run] create-instance-profile %s & add-role%s\n' "$C_DIM" "$role" "$C_OFF"
    else
      aws iam create-instance-profile --instance-profile-name "$role" >/dev/null 2>&1 || true
      aws iam add-role-to-instance-profile --instance-profile-name "$role" --role-name "$role" >/dev/null 2>&1 || true
      ok "创建实例配置 $role"
    fi
  fi
  NODE_ROLE_ARN="$arn"
  state_set NODE_ROLE_ARN "$arn"
}

nodegroup_ensure() { # name instance min max desired domain taint subnets
  local name=$1 inst=$2 min=$3 max=$4 desired=$5 domain=$6 taint=$7 subnets=$8
  local status
  status=$(awsr eks describe-nodegroup --cluster-name "$CLUSTER_NAME" --nodegroup-name "$name" \
           --query 'nodegroup.status' --output text 2>/dev/null || true)
  if [ -n "$status" ] && [ "$status" != "None" ]; then
    ok "节点组已存在 ${name}（status=$status, domain=${domain}），跳过创建"
    return 0
  fi
  local args=(--cluster-name "$CLUSTER_NAME" --nodegroup-name "$name"
              --node-role "$NODE_ROLE_ARN" --subnets $subnets
              --instance-types "$inst" --capacity-type ON_DEMAND
              --disk-size "${NODE_DISK_GIB:-200}"
              --ami-type "${NODE_AMI_TYPE:-AL2023_x86_64_STANDARD}"
              --scaling-config "minSize=$min,maxSize=$max,desiredSize=$desired"
              --labels "workload.domain=$domain")
  if [ "$taint" = "1" ]; then
    args+=(--taints "key=dedicated,value=$domain,effect=NO_SCHEDULE")
  fi
  # 注意：不要加 --tags，执行身份通常没有 eks:TagResource 权限，加了会 AccessDenied
  run awsr eks create-nodegroup "${args[@]}"
  record_created "nodegroup $name $inst min=$min max=$max desired=$desired"
  wait_until "节点组 $name ACTIVE（约 4–8 分钟）" 1800 bash -c \
    "[ \"\$(aws --region $AWS_REGION eks describe-nodegroup --cluster-name $CLUSTER_NAME --nodegroup-name $name --query 'nodegroup.status' --output text 2>/dev/null)\" = ACTIVE ]"
  ok "节点组 $name 就绪（$inst × ${desired}）"
}

kubectl_init_if_possible() {
  [ "$DRY_RUN" = "1" ] && return 0
  kubeconfig_init
  local n
  for n in "$BUILD_NG_NAME" "$CONTROL_NG_NAME" "$DELIVERY_NG_NAME"; do
    local cnt
    cnt=$(kw get nodes -l "eks.amazonaws.com/nodegroup=$n" --no-headers 2>/dev/null | wc -l | tr -d ' ')
    ok "节点组 $n 当前节点数 $cnt"
  done
  if [ "${CREATE_SIGN_NG:-0}" = "1" ]; then
    local cnt
    cnt=$(kw get nodes -l "eks.amazonaws.com/nodegroup=$SIGN_NG_NAME" --no-headers 2>/dev/null | wc -l | tr -d ' ')
    ok "节点组 $SIGN_NG_NAME 当前节点数 $cnt"
  fi
}
