#!/usr/bin/env bash
#
# Copyright (c) 2026 ByteDance Ltd. and/or its affiliates.
# SPDX-License-Identifier: Apache-2.0
#
# Licensed under the Apache License, Version 2.0; see LICENSE at the repository root.
# Third-party components and licenses: see THIRD-PARTY.md.

# 阶段 network：VPC / 子网 / 出口 / Endpoint
# 两种模式：
#   NETWORK_MODE=reuse  复用已有 VPC 与子网（默认，VPC_ID 与子网 ID 在 env 文件里填）
#   NETWORK_MODE=create 按 NETWORK_AZS + CIDR 新建 node/pod 子网、每 AZ NAT、S3 Gateway Endpoint

network_phase() {
  step "1/10 网络"
  case "${NETWORK_MODE}" in
    reuse)  network_verify_existing ;;
    create) network_create ;;
    *) die "NETWORK_MODE 只能是 reuse 或 create" ;;
  esac
}

network_verify_existing() {
  require_vars VPC_ID NODE_SUBNETS POD_SUBNETS
  local v state
  v=$(awsr ec2 describe-vpcs --vpc-ids "$VPC_ID" \
        --query 'Vpcs[0].[VpcId,CidrBlock,State]' --output text 2>/dev/null) \
    || die "VPC $VPC_ID 不存在或无权访问"
  state=$(echo "$v" | awk '{print $3}')
  [ "$state" = "available" ] || die "VPC 状态异常：$state"
  ok "VPC $(echo "$v" | awk '{print $1" " $2" " $3}')"

  local s az; local -a azs=()
  for s in $NODE_SUBNETS $POD_SUBNETS; do
    az=$(awsr ec2 describe-subnets --subnet-ids "$s" \
          --query 'Subnets[0].[SubnetId,AvailabilityZone,CidrBlock]' --output text 2>/dev/null) \
      || die "子网 $s 不存在"
    printf '     子网 %s\n' "$az"
    azs+=("$(echo "$az" | awk '{print $2}')")
  done
  # node 子网至少覆盖 2 个 AZ
  local node_az_count
  node_az_count=$(echo $NODE_SUBNETS | tr ' ' '\n' | while read -r s; do
    awsr ec2 describe-subnets --subnet-ids "$s" --query 'Subnets[0].AvailabilityZone' --output text 2>/dev/null; echo; done | sort -u | grep -c .)
  [ "${node_az_count:-0}" -ge 2 ] || warn "NODE_SUBNETS 只覆盖 ${node_az_count} 个可用区，建议至少 2 个"

  [ -n "${EKS_SG_ID:-}" ] || warn "EKS_SG_ID 未设置，集群将使用 VPC 默认安全组"
  ok "网络复用检查通过"
}

network_create() {
  require_vars VPC_ID NETWORK_AZS NODE_SUBNET_CIDRS POD_SUBNET_CIDRS
  local -a azs cidrs_node cidrs_pod
  read -r -a azs        <<< "$NETWORK_AZS"
  read -r -a cidrs_node <<< "$NODE_SUBNET_CIDRS"
  read -r -a cidrs_pod  <<< "$POD_SUBNET_CIDRS"
  [ ${#azs[@]} -eq ${#cidrs_node[@]} ] || die "NETWORK_AZS 与 NODE_SUBNET_CIDRS 数量不一致"
  [ ${#azs[@]} -eq ${#cidrs_pod[@]} ]  || die "NETWORK_AZS 与 POD_SUBNET_CIDRS 数量不一致"

  local igw id
  igw=$(awsr ec2 describe-internet-gateways \
        --filters "Name=attachment.vpc-id,Values=$VPC_ID" \
        --query 'InternetGateways[0].InternetGatewayId' --output text 2>/dev/null)
  [ -n "$igw" ] && [ "$igw" != "None" ] || die "VPC $VPC_ID 没有 IGW，无法为 NAT 提供出口"

  local -a node_ids=() pod_ids=() rt_ids=()
  local i az node_cidr pod_cidr node_id pod_id rt_id nat_id
  for i in "${!azs[@]}"; do
    az=${azs[$i]}; node_cidr=${cidrs_node[$i]}; pod_cidr=${cidrs_pod[$i]}
    step "AZ $az  node=$node_cidr  pod=$pod_cidr"

    node_id=$(ensure_subnet "$node_cidr" "$az" "build-tools-node-$az" 1)
    pod_id=$(ensure_subnet  "$pod_cidr"  "$az" "build-tools-pod-$az"  0)
    node_ids+=("$node_id"); pod_ids+=("$pod_id")

    nat_id=$(ensure_nat "$az")
    rt_id=$(ensure_private_rt "$az" "$nat_id" "$node_id" "$pod_id")
    rt_ids+=("$rt_id")
  done

  ensure_s3_endpoint "${rt_ids[@]}"
  ensure_ecr_endpoints

  state_set NODE_SUBNETS "${node_ids[*]}"
  state_set POD_SUBNETS "${pod_ids[*]}"
  state_set NETWORK_AZS "${azs[*]}"

  if [ -z "${EKS_SG_ID:-}" ]; then
    EKS_SG_ID=$(ensure_eks_sg)
    state_set EKS_SG_ID "$EKS_SG_ID"
  fi
  ok "网络创建/核对完成：node 子网 ${node_ids[*]}"
}

ensure_subnet() { # ensure_subnet CIDR AZ NAME mark_internal_elb
  local cidr=$1 az=$2 name=$3 elb=$4 id
  id=$(awsr ec2 describe-subnets \
        --filters "Name=vpc-id,Values=$VPC_ID" "Name=cidr-block,Values=$cidr" \
        --query 'Subnets[0].SubnetId' --output text 2>/dev/null)
  if [ -n "$id" ] && [ "$id" != "None" ]; then
    ok "子网已存在 $name $cidr -> $id"
  else
    if [ "$DRY_RUN" = "1" ]; then
      printf '%s[dry-run] create-subnet %s %s %s%s\n' "$C_DIM" "$cidr" "$az" "$name" "$C_OFF"
      return 0
    fi
    id=$(awsr ec2 create-subnet --vpc-id "$VPC_ID" --cidr-block "$cidr" \
          --availability-zone "$az" \
          --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=$name},{Key=kubernetes.io/cluster/$CLUSTER_NAME,Value=shared}]" \
          --query 'Subnet.SubnetId' --output text) || die "创建子网失败 $cidr"
    record_created "subnet $id $cidr $az $name"
    ok "创建子网 $name $cidr -> $id"
  fi
  if [ "$elb" = "1" ]; then
    run awsr ec2 create-tags --resources "$id" \
      --tags "Key=kubernetes.io/role/internal-elb,Value=1" 2>/dev/null || true
  fi
  printf '%s\n' "$id"
}

ensure_nat() { # ensure_nat AZ -> nat-id
  local az=$1 pub nat
  nat=$(awsr ec2 describe-nat-gateways \
        --filter "Name=tag:Name,Values=build-tools-nat-$az" "Name=state,Values=available,pending" \
        --query 'NatGateways[0].NatGatewayId' --output text 2>/dev/null)
  if [ -n "$nat" ] && [ "$nat" != "None" ]; then
    ok "NAT 已存在 $az -> $nat"; printf '%s\n' "$nat"; return 0
  fi
  pub=$(find_public_subnet "$az") || die "AZ $az 没有指向 IGW 的公有子网，无法放置 NAT；请先准备公有子网或用 NETWORK_MODE=reuse"
  if [ "$DRY_RUN" = "1" ]; then
    printf '%s[dry-run] create-nat %s in %s%s\n' "$C_DIM" "$az" "$pub" "$C_OFF"; return 0
  fi
  local eip
  eip=$(awsr ec2 allocate-address --domain vpc --query 'AllocationId' --output text) || die "申请 EIP 失败"
  nat=$(awsr ec2 create-nat-gateway --subnet-id "$pub" --allocation-id "$eip" \
        --tag-specifications "ResourceType=natgateway,Tags=[{Key=Name,Value=build-tools-nat-$az}]" \
        --query 'NatGateway.NatGatewayId' --output text) || die "创建 NAT 失败 $az"
  record_created "nat $nat $az $eip"
  wait_until "NAT $az available" 300 bash -c \
    "[ \"\$(aws --region $AWS_REGION ec2 describe-nat-gateways --nat-gateway-ids $nat --query 'NatGateways[0].State' --output text)\" = available ]"
  ok "创建 NAT $az -> $nat"
  printf '%s\n' "$nat"
}

find_public_subnet() { # find_public_subnet AZ
  local az=$1 rt sub
  # 注意：`--filters Name=association.subnet-id`（空值）在 aws-cli 2.x 上不表示“存在显式关联”，
  # 会直接返回 0 条，导致找不到公有子网。改为遍历 VPC 内所有路由表，再展开全部子网关联
  # （一张路由表可关联多个子网，只看 Associations[0] 会漏掉其它 AZ）。
  for rt in $(awsr ec2 describe-route-tables \
              --filters "Name=vpc-id,Values=$VPC_ID" \
              --query 'RouteTables[].RouteTableId' --output text 2>/dev/null); do
    if awsr ec2 describe-route-tables --route-table-ids "$rt" \
         --query 'RouteTables[0].Routes[?DestinationCidrBlock==`0.0.0.0/0`].GatewayId' --output text 2>/dev/null | grep -q '^igw-'; then
      for sub in $(awsr ec2 describe-route-tables --route-table-ids "$rt" \
                   --query 'RouteTables[0].Associations[].SubnetId' --output text 2>/dev/null); do
        [ -n "$sub" ] && [ "$sub" != "None" ] || continue
        if [ "$(awsr ec2 describe-subnets --subnet-ids "$sub" --query 'Subnets[0].AvailabilityZone' --output text)" = "$az" ]; then
          printf '%s\n' "$sub"; return 0
        fi
      done
    fi
  done
  return 1
}

ensure_private_rt() { # ensure_private_rt AZ NAT SUBNET... -> rt-id
  local az=$1 nat=$2; shift 2
  local rt
  rt=$(awsr ec2 describe-route-tables \
       --filters "Name=tag:Name,Values=build-tools-rt-$az" \
       --query 'RouteTables[0].RouteTableId' --output text 2>/dev/null)
  if [ -z "$rt" ] || [ "$rt" = "None" ]; then
    if [ "$DRY_RUN" = "1" ]; then
      printf '%s[dry-run] create-rt build-tools-rt-%s -> %s%s\n' "$C_DIM" "$az" "$nat" "$C_OFF"; return 0
    fi
    rt=$(awsr ec2 create-route-table --vpc-id "$VPC_ID" \
         --tag-specifications "ResourceType=route-table,Tags=[{Key=Name,Value=build-tools-rt-$az}]" \
         --query 'RouteTable.RouteTableId' --output text) || die "创建路由表失败 $az"
    record_created "routetable $rt $az"
  fi
  # 默认路由必须独立于“路由表是否新建”来保证：上一次执行可能在建完路由表后就失败，
  # 重跑时路由表已存在而默认路由缺失，节点将没有出网能力（bootstrap 直接卡死）
  if [ "$DRY_RUN" != "1" ] \
     && ! awsr ec2 describe-route-tables --route-table-ids "$rt" \
          --query 'RouteTables[0].Routes[?DestinationCidrBlock==`0.0.0.0/0`].NatGatewayId' --output text 2>/dev/null | grep -q '^nat-'; then
    awsr ec2 create-route --route-table-id "$rt" --destination-cidr-block 0.0.0.0/0 \
      --nat-gateway-id "$nat" >/dev/null || die "为 $az 私有路由表创建默认路由失败（NAT=$nat）"
    ok "私有路由表默认路由已补 $az -> $nat"
  fi
  local s
  for s in "$@"; do
    [ -n "$s" ] || continue
    if ! awsr ec2 describe-route-tables --route-table-ids "$rt" \
         --query "RouteTables[0].Associations[?SubnetId==\`$s\`].SubnetId" --output text 2>/dev/null | grep -q "$s"; then
      run awsr ec2 associate-route-table --route-table-id "$rt" --subnet-id "$s"
    fi
  done
  printf '%s\n' "$rt"
}

ensure_s3_endpoint() { # ensure_s3_endpoint RT...
  local ep
  ep=$(awsr ec2 describe-vpc-endpoints \
       --filters "Name=vpc-id,Values=$VPC_ID" "Name=service-name,Values=com.amazonaws.$AWS_REGION.s3" \
       --query 'VpcEndpoints[0].VpcEndpointId' --output text 2>/dev/null)
  if [ -n "$ep" ] && [ "$ep" != "None" ]; then
    ok "S3 Gateway Endpoint 已存在 $ep"
    run awsr ec2 modify-vpc-endpoint --vpc-endpoint-id "$ep" \
      --add-route-table-ids "$@" 2>/dev/null || true
    return 0
  fi
  run awsr ec2 create-vpc-endpoint --vpc-id "$VPC_ID" --vpc-endpoint-type Gateway \
    --service-name "com.amazonaws.$AWS_REGION.s3" --route-table-ids "$@"
  ok "S3 Gateway Endpoint 已创建"
}

ensure_ecr_endpoints() {
  [ "${CREATE_ECR_ENDPOINTS:-0}" = "1" ] || { hint "跳过 ECR Interface Endpoint（CREATE_ECR_ENDPOINTS=0）"; return 0; }
  require_vars EKS_SG_ID
  local svc ep subs
  subs=$(echo "${NODE_SUBNETS:-} ${POD_SUBNETS:-}" | tr ' ' '\n' | grep . | tr '\n' ' ')
  for svc in ecr.api ecr.dkr eks-auth; do
    ep=$(awsr ec2 describe-vpc-endpoints \
         --filters "Name=vpc-id,Values=$VPC_ID" "Name=service-name,Values=com.amazonaws.$AWS_REGION.$svc" \
         --query 'VpcEndpoints[0].VpcEndpointId' --output text 2>/dev/null)
    [ -n "$ep" ] && [ "$ep" != "None" ] && { ok "Endpoint 已存在 $svc"; continue; }
    run awsr ec2 create-vpc-endpoint --vpc-id "$VPC_ID" --vpc-endpoint-type Interface \
      --service-name "com.amazonaws.$AWS_REGION.$svc" \
      --subnet-ids $subs --security-group-ids "$EKS_SG_ID" \
      --private-dns-enabled
  done
}

ensure_eks_sg() { # -> sg-id
  local sg
  sg=$(awsr ec2 describe-security-groups \
       --filters "Name=vpc-id,Values=$VPC_ID" "Name=group-name,Values=build-tools-eks-node-sg" \
       --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null)
  if [ -n "$sg" ] && [ "$sg" != "None" ]; then
    ok "安全组已存在 $sg"; printf '%s\n' "$sg"; return 0
  fi
  if [ "$DRY_RUN" = "1" ]; then
    printf '%s[dry-run] create-sg build-tools-eks-node-sg%s\n' "$C_DIM" "$C_OFF"; return 0
  fi
  sg=$(awsr ec2 create-security-group --vpc-id "$VPC_ID" --group-name build-tools-eks-node-sg \
       --description "Build Tools EKS node/pod SG" --query 'GroupId' --output text) || die "创建安全组失败"
  record_created "sg $sg"
  awsr ec2 authorize-security-group-ingress --group-id "$sg" --protocol -1 --source-group "$sg" >/dev/null || true
  # 私有端点一旦开启，VPC 内解析 cluster endpoint 会得到私网地址，而 SG 只有自引用规则时
  # 跳板机/管理机的 kubectl 会直接超时（拿不到 K8s 对象，后续阶段全部卡住）
  local vpccidr
  vpccidr=$(awsr ec2 describe-vpcs --vpc-ids "$VPC_ID" --query 'Vpcs[0].CidrBlock' --output text 2>/dev/null)
  if [ -n "$vpccidr" ] && [ "$vpccidr" != "None" ]; then
    awsr ec2 authorize-security-group-ingress --group-id "$sg" \
      --ip-permissions "IpProtocol=tcp,FromPort=443,ToPort=443,IpRanges=[{CidrIp=$vpccidr,Description=deploy-host kubectl to cluster endpoint}]" \
      >/dev/null 2>&1 || true
  fi
  awsr ec2 authorize-security-group-egress  --group-id "$sg" --protocol -1 --cidr 0.0.0.0/0 >/dev/null || true
  ok "创建安全组 $sg"
  printf '%s\n' "$sg"
}
