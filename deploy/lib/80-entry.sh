#!/usr/bin/env bash
#
# Copyright (c) 2026 ByteDance Ltd. and/or its affiliates.
# SPDX-License-Identifier: Apache-2.0
#
# Licensed under the Apache License, Version 2.0; see LICENSE at the repository root.
# Third-party components and licenses: see THIRD-PARTY.md.

# 阶段 entry：NLB + 弹性 IP + 目标组 + NodePort 放通 + 注册控制节点
# 为什么不用 ALB：ALB 没有固定公网 IP、HTTPS 依赖 ACM 与域名；
# NLB 每个 AZ 一个 EIP，IP 永久不变，正好满足「只要一个固定 IP」。

entry_phase() {
  step "10/10 公网入口 NLB"
  require_vars NLB_SUBNET_ID JENKINS_NODEPORT
  kubeconfig_init

  # 1) 弹性 IP
  local alloc="${NLB_EIP_ALLOC_ID:-}" eip
  if [ -z "$alloc" ]; then
    eip=$(awsr ec2 describe-addresses --filters "Name=tag:Name,Values=build-tools-jenkins-eip" \
          --query 'Addresses[0].AllocationId' --output text 2>/dev/null)
    if [ -n "$eip" ] && [ "$eip" != "None" ]; then
      alloc=$eip; ok "复用弹性 IP 分配 $alloc"
    else
      if [ "$DRY_RUN" = "1" ]; then
        printf '%s[dry-run] allocate-address domain=vpc%s\n' "$C_DIM" "$C_OFF"
      else
        alloc=$(awsr ec2 allocate-address --domain vpc \
                --tag-specifications 'ResourceType=elastic-ip,Tags=[{Key=Name,Value=build-tools-jenkins-eip}]' \
                --query 'AllocationId' --output text) || die "申请 EIP 失败"
        record_created "eip $alloc"
        ok "申请弹性 IP $alloc"
      fi
    fi
  fi
  state_set NLB_EIP_ALLOC_ID "$alloc"

  # 2) 安全组：NLB 默认保留客户端源 IP，所以两侧都要对 0.0.0.0/0 放开
  #    - 节点 SG（EKS 托管节点组实际用的是 eks-cluster-sg-<集群名>，不是脚本自建的 EKS SG）
  #    - Pod ENI 的 SG（ENIConfig 指定的那个），NodePort 被 DNAT 后回落在这里
  #    只开在 EKS_SG_ID 上会出现“目标组健康检查全红 / 入口 TCP 能连但没有响应”。
  local node_sg=""
  node_sg=$(awsr ec2 describe-instances \
             --filters "Name=tag:eks:nodegroup-name,Values=build-tools-*" "Name=instance-state-name,Values=running" \
             --query 'Reservations[].Instances[].SecurityGroups[0].GroupId' --output text 2>/dev/null | awk '{print $1}')
  [ -n "$node_sg" ] || node_sg="${EKS_SG_ID:-}"
  if [ -n "$node_sg" ]; then
    awsr ec2 authorize-security-group-ingress --group-id "$node_sg" \
      --protocol tcp --port "$JENKINS_NODEPORT" --cidr 0.0.0.0/0 >/dev/null 2>&1 \
      && ok "节点安全组已放通 $JENKINS_NODEPORT（$node_sg）" \
      || hint "节点安全组 $JENKINS_NODEPORT 规则已存在（$node_sg）"
  fi
  if [ -n "${EKS_SG_ID:-}" ]; then
    awsr ec2 authorize-security-group-ingress --group-id "$EKS_SG_ID" \
      --protocol tcp --port 8080 --cidr 0.0.0.0/0 >/dev/null 2>&1 \
      && ok "Pod 安全组已放通 8080（$EKS_SG_ID）" \
      || hint "Pod 安全组 8080 规则已存在（$EKS_SG_ID）"
  fi

  # 3) NLB
  local nlb_arn
  nlb_arn=$(awsr elbv2 describe-load-balancers --names "$NLB_NAME" \
            --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null || true)
  if [ -n "$nlb_arn" ] && [ "$nlb_arn" != "None" ]; then
    ok "NLB 已存在 $NLB_NAME"
  else
    run awsr elbv2 create-load-balancer --name "$NLB_NAME" --type network --scheme internet-facing \
      --subnet-mappings "SubnetId=${NLB_SUBNET_ID},AllocationId=${alloc}" \
      --query 'LoadBalancers[0].LoadBalancerArn'
    [ "$DRY_RUN" = "1" ] && return 0
    nlb_arn=$(awsr elbv2 describe-load-balancers --names "$NLB_NAME" \
              --query 'LoadBalancers[0].LoadBalancerArn' --output text)
    record_created "nlb $nlb_arn"
    wait_until "NLB active" 600 bash -c \
      "[ \"\$(aws --region $AWS_REGION elbv2 describe-load-balancers --names $NLB_NAME --query 'LoadBalancers[0].State.Code' --output text)\" = active ]"
  fi
  state_set NLB_ARN "$nlb_arn"

  # 4) 目标组
  local tg_arn
  tg_arn=$(awsr elbv2 describe-target-groups --names "$TG_NAME" \
           --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null || true)
  if [ -n "$tg_arn" ] && [ "$tg_arn" != "None" ]; then
    ok "目标组已存在 $TG_NAME"
  else
    run awsr elbv2 create-target-group --name "$TG_NAME" --protocol TCP \
      --port "$JENKINS_NODEPORT" --target-type instance --vpc-id "$VPC_ID" \
      --health-check-protocol HTTP --health-check-path /login \
      --health-check-interval-seconds 15 --health-check-timeout-seconds 6 \
      --healthy-threshold-count 2 --unhealthy-threshold-count 3 \
      --matcher HttpCode=200
    [ "$DRY_RUN" = "1" ] && return 0
    tg_arn=$(awsr elbv2 describe-target-groups --names "$TG_NAME" \
             --query 'TargetGroups[0].TargetGroupArn' --output text)
    record_created "target-group $tg_arn"
  fi
  state_set TG_ARN "$tg_arn"

  # 5) 监听器 TCP:80
  local lsn
  lsn=$(awsr elbv2 describe-listeners --load-balancer-arn "$nlb_arn" \
        --query 'Listeners[0].ListenerArn' --output text 2>/dev/null || true)
  if [ -n "$lsn" ] && [ "$lsn" != "None" ]; then
    ok "监听器已存在"
  else
    run awsr elbv2 create-listener --load-balancer-arn "$nlb_arn" \
      --protocol TCP --port 80 --default-actions "Type=forward,TargetGroupArn=$tg_arn"
  fi

  # 6) 注册控制节点（NodePort 在所有节点监听，但必须和 NLB 在同一个 AZ：
  #    NLB 只建在一个公有子网里，跨 AZ 的目标会一直是 unused/NotInUse）
  local inst nlb_az
  nlb_az=$(awsr ec2 describe-subnets --subnet-ids "$NLB_SUBNET_ID" \
           --query 'Subnets[0].AvailabilityZone' --output text 2>/dev/null || true)
  inst=$(resolve_instance_id_of_node)
  if [ -n "$inst" ] && [ -n "$nlb_az" ]; then
    local inst_az
    inst_az=$(awsr ec2 describe-instances --instance-ids "$inst" \
              --query 'Reservations[0].Instances[0].Placement.AvailabilityZone' --output text 2>/dev/null || true)
    if [ "$inst_az" != "$nlb_az" ]; then
      local alt
      alt=$(awsr ec2 describe-instances \
            --filters "Name=availability-zone,Values=$nlb_az" \
                      "Name=tag:eks:nodegroup-name,Values=build-tools-*" \
                      "Name=instance-state-name,Values=running" \
            --query 'Reservations[].Instances[0].InstanceId' --output text 2>/dev/null | awk '{print $1}')
      if [ -n "$alt" ]; then
        hint "控制节点在 $inst_az，NLB 在 $nlb_az，改注册同 AZ 节点 $alt"
        inst=$alt
      else
        warn "NLB($nlb_az) 与所有节点都不在同一个 AZ，需开启跨区或把 NLB_SUBNET_ID 换到节点所在 AZ"
      fi
    fi
  fi
  if [ -n "$inst" ]; then
    run awsr elbv2 register-targets --target-group-arn "$tg_arn" --targets "Id=$inst,Port=$JENKINS_NODEPORT"
    ok "注册目标 $inst:$JENKINS_NODEPORT"
    state_set NLB_TARGET_INSTANCE "$inst"
  else
    warn "未能解析控制节点实例 ID，稍后手动注册：aws elbv2 register-targets --target-group-arn $tg_arn --targets Id=i-xxxx,Port=$JENKINS_NODEPORT"
  fi

  # 7) 健康检查（可能缺 DescribeTargetHealth 权限，失败不阻塞）
  if [ "$DRY_RUN" = "1" ]; then
    [ -n "${JENKINS_URL:-}" ] || export JENKINS_URL="http://<NLB-EIP>"
    return 0
  fi
  local ip
  ip=$(awsr ec2 describe-addresses --allocation-ids "$alloc" --query 'Addresses[0].PublicIp' --output text 2>/dev/null)
  state_set NLB_PUBLIC_IP "$ip"
  # 入口 IP 就是 job 阶段要用的地址：参数留空时自动回填，避免手动回抄
  if [ -z "${JENKINS_URL:-}" ]; then
    JENKINS_URL="http://${ip}"
    export JENKINS_URL
    # 后续 job / job-script 阶段都要用 JENKINS_URL，只 export 不落盘的话
    # 下一条命令又得手工补，一键部署就断在这里。这里直接写回参数文件。
    if [ -f "${ENV_FILE:-}" ] && ! grep -q '^JENKINS_URL=' "$ENV_FILE"; then
      printf 'JENKINS_URL=%s\n' "$JENKINS_URL" >> "$ENV_FILE"
      ok "已自动设定 JENKINS_URL=${JENKINS_URL}（已写回 $(basename "$ENV_FILE")）"
    else
      ok "已自动设定 JENKINS_URL=${JENKINS_URL}（参数文件里已有同名项，未覆盖）"
    fi
  fi
  ok "入口就绪：http://${ip}/login"
  hint "控制节点被替换后必须重新 register-targets，这是这套单 AZ 入口的主要运维成本"
}

resolve_instance_id_of_node() {
  local node provider
  node=$(kw get nodes -l "workload.domain=${CONTROL_DOMAIN:-build-tools-control}" \
         -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
  [ -n "$node" ] || return 1
  provider=$(kw get node "$node" -o jsonpath='{.spec.providerID}' 2>/dev/null || true)
  printf '%s\n' "${provider##*/}"
}
