#!/usr/bin/env bash
#
# Copyright (c) 2026 ByteDance Ltd. and/or its affiliates.
# SPDX-License-Identifier: Apache-2.0
#
# Licensed under the Apache License, Version 2.0; see LICENSE at the repository root.
# Third-party components and licenses: see THIRD-PARTY.md.

# 阶段 net-custom：ENIConfig + vpc-cni Custom Networking + （必须）节点重建
# 关键：ENIConfig 的 metadata.name 必须等于节点的 topology.kubernetes.io/zone 值，
#       否则 CNI 静默回落到 node 子网；配置改完必须把节点组缩到 0 再扩回，旧 secondary ENI 才会重建。

netcustom_phase() {
  step "4/10 Pod 子网隔离（Custom Networking）"
  require_vars POD_SUBNETS NODE_SUBNETS
  [ "${ENABLE_CUSTOM_NETWORKING:-1}" = "1" ] || { hint "ENABLE_CUSTOM_NETWORKING=0，跳过"; return 0; }

  local -a nodes pods azs
  read -r -a nodes <<< "$NODE_SUBNETS"
  read -r -a pods  <<< "$POD_SUBNETS"
  [ ${#pods[@]} -eq ${#nodes[@]} ] || die "POD_SUBNETS 与 NODE_SUBNETS 数量必须一一对应（按 AZ 顺序）"

  local i az
  for i in "${!nodes[@]}"; do
    az=$(awsr ec2 describe-subnets --subnet-ids "${nodes[$i]}" \
         --query 'Subnets[0].AvailabilityZone' --output text 2>/dev/null)
    [ -n "$az" ] && [ "$az" != "None" ] || die "取可用区失败：${nodes[$i]}"
    render "$SCRIPT_DIR/manifests/eniconfig.yaml.tpl" \
      | sed -e "s|__AZ__|$az|g" -e "s|__POD_SUBNET__|${pods[$i]}|g" \
            -e "s|__SG__|${EKS_SG_ID}|g" \
      | runsh "kubectl --context $KUBECTL_CONTEXT apply -f -"
    ok "ENIConfig $az -> ${pods[$i]}"
  done

  run awsr eks update-addon --cluster-name "$CLUSTER_NAME" --addon-name vpc-cni \
    --configuration-values '{"env":{"AWS_VPC_K8S_CNI_CUSTOM_NETWORK_CFG":"true","ENI_CONFIG_LABEL_DEF":"topology.kubernetes.io/zone"}}' \
    --resolve-conflicts OVERWRITE
  ok "vpc-cni 已开启 custom networking"

  cat <<'NOTE'

  ┌────────────────────────────────────────────────────────────────────────┐
  │ 下一步必须重建节点（否则新 Pod 仍拿 node 子网 IP）：                    │
  │   顺序：缩到 0 → 等节点真正消失 → 扩回目标容量                          │
  │ 这是破坏性动作，脚本不会自动做。确认无构建在跑后执行：                  │
  │   ./deploy-build-tools-aws.sh rebuild-nodes --yes                           │
  └────────────────────────────────────────────────────────────────────────┘
NOTE
}

rebuild_nodes_phase() {
  step "重建节点组（custom networking 生效）"
  [ "${ENABLE_CUSTOM_NETWORKING:-1}" = "1" ] || { hint "未启用 custom networking，无需重建"; return 0; }
  require_vars BUILD_NG_NAME
  confirm "将把 $BUILD_NG_NAME 缩到 0 再扩回，期间构建全部中断。继续？" || die "已取消"
  local ng
  for ng in "$BUILD_NG_NAME" "$DELIVERY_NG_NAME" "$CONTROL_NG_NAME"; do
    local min max desired
    read -r min max desired < <(awsr eks describe-nodegroup --cluster-name "$CLUSTER_NAME" \
      --nodegroup-name "$ng" --query 'nodegroup.scalingConfig.[minSize,maxSize,desiredSize]' --output text)
    log "重建 ${ng}（min=$min max=$max desired=${desired}）"
    run awsr eks update-nodegroup-config --cluster-name "$CLUSTER_NAME" --nodegroup-name "$ng" \
      --scaling-config "minSize=0,maxSize=$max,desiredSize=0"
    wait_until "$ng 节点数归零" 1200 bash -c \
      "[ \"\$(kubectl --context $KUBECTL_CONTEXT get nodes -l eks.amazonaws.com/nodegroup=$ng --no-headers 2>/dev/null | wc -l | tr -d ' ')\" = 0 ]"
    wait_until "$ng 节点组回到 ACTIVE" 1800 bash -c \
      "[ \"\$(aws --region $AWS_REGION eks describe-nodegroup --cluster-name $CLUSTER_NAME --nodegroup-name $ng --query 'nodegroup.status' --output text)\" = ACTIVE ]"
    run awsr eks update-nodegroup-config --cluster-name "$CLUSTER_NAME" --nodegroup-name "$ng" \
      --scaling-config "minSize=$min,maxSize=$max,desiredSize=$desired"
    wait_until "$ng 恢复到 $desired 台 Ready" 1800 bash -c \
      "[ \"\$(kubectl --context $KUBECTL_CONTEXT get nodes -l eks.amazonaws.com/nodegroup=$ng --no-headers 2>/dev/null | grep -c ' Ready ')\" -ge $desired ]"
  done
  ok "节点重建完成"
}
