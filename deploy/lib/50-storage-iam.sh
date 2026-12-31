#!/usr/bin/env bash
#
# Copyright (c) 2026 ByteDance Ltd. and/or its affiliates.
# SPDX-License-Identifier: Apache-2.0
#
# Licensed under the Apache License, Version 2.0; see LICENSE at the repository root.
# Third-party components and licenses: see THIRD-PARTY.md.

# 阶段 s3 + iam：
#   S3   staging / 生产桶，staging 只挂 30 天过期规则
#   IAM  Pod Identity 角色链（构建两级、交付两级、节点控制一级）+ 关联
#   注意：Pod Identity 注入的凭据自带 session tags，内层角色信任必须同时放 sts:AssumeRole 与 sts:TagSession

s3_phase() {
  step "6/10 S3 staging 与生产桶"
  ensure_bucket "$STAGING_BUCKET" "staging 中转桶"
  ensure_bucket "$PROD_BUCKET" "生产制品桶"
  ensure_lifecycle
}

ensure_bucket() { # name desc
  local b=$1 desc=$2
  if awsr s3api head-bucket --bucket "$b" >/dev/null 2>&1; then
    ok "$desc 已存在：$b"
  else
    if [ "$AWS_REGION" = "us-east-1" ]; then
      run awsr s3api create-bucket --bucket "$b"
    else
      run awsr s3api create-bucket --bucket "$b" \
        --create-bucket-configuration "LocationConstraint=$AWS_REGION"
    fi
    record_created "bucket $b"
    ok "$desc 已创建：$b"
  fi
  run awsr s3api put-public-access-block --bucket "$b" \
    --public-access-block-configuration \
    "BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true"
}

ensure_lifecycle() {
  local b="$STAGING_BUCKET" prefix="${STAGING_PREFIX:-staging/}" ttl="${STAGING_TTL_DAYS:-30}"
  local cur
  cur=$(awsr s3api get-bucket-lifecycle-configuration --bucket "$b" \
        --query "Rules[?ID=='expire-staging-${ttl}d'].ID" --output text 2>/dev/null || true)
  if [ -n "$cur" ] && [ "$cur" != "None" ]; then
    ok "生命周期规则已存在：expire-staging-${ttl}d"
    return 0
  fi
  local body
  body=$(cat <<JSON
{"Rules":[{"ID":"expire-staging-${ttl}d","Filter":{"Prefix":"${prefix}"},"Status":"Enabled",
"Expiration":{"Days":${ttl}},"NoncurrentVersionExpiration":{"NoncurrentDays":${ttl}}}]}
JSON
)
  runsh "aws --region $AWS_REGION s3api put-bucket-lifecycle-configuration --bucket $b --lifecycle-configuration '$body'"
  ok "写入生命周期规则 expire-staging-${ttl}d（前缀 ${prefix}，${ttl} 天）"
  hint "生产桶 $PROD_BUCKET 不加删除规则"
}

iam_phase() {
  step "7/10 IAM 角色链与 Pod Identity"
  ensure_account_id
  require_vars AWS_ACCOUNT_ID BUILD_NG_NAME
  ensure_role_podidentity "$STAGING_WRITER_ROLE"   || true
  ensure_role_crossrole    "$STAGING_UPLOAD_ROLE"  "$STAGING_WRITER_ROLE"
  ensure_role_podidentity "$DELIVERY_ROLE"         || true
  ensure_role_crossrole    "$DELIVERY_UPLOAD_ROLE" "$DELIVERY_ROLE"
  ensure_role_podidentity "$NODE_CONTROL_ROLE"     || true
  # EBS CSI 控制器必须有自己的凭据：Pod 内拿不到节点 IMDS（"no EC2 IMDS role found"），
  # 缺这条关联 ebs-csi-controller 会持续 liveness 失败、CrashLoopBackOff，
  # 所有依赖 gp3 StorageClass 的 PVC（Jenkins 等）永远 Pending。
  ensure_role_podidentity "$EBS_CSI_ROLE"          || true
  if ! aws iam list-attached-role-policies --role-name "$EBS_CSI_ROLE" 2>/dev/null \
       | grep -q AmazonEBSCSIDriverPolicy; then
    run aws iam attach-role-policy --role-name "$EBS_CSI_ROLE" \
      --policy-arn arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy
  fi

  put_inline_policy "$STAGING_WRITER_ROLE" "assume-staging-upload" "$(cat <<JSON
{"Version":"2012-10-17","Statement":[{"Effect":"Allow",
 "Action":["sts:AssumeRole","sts:TagSession"],
 "Resource":"arn:aws:iam::${AWS_ACCOUNT_ID}:role/${STAGING_UPLOAD_ROLE}"}]}
JSON
)"

  put_inline_policy "$STAGING_UPLOAD_ROLE" "staging-put" "$(cat <<JSON
{"Version":"2012-10-17","Statement":[{"Effect":"Allow",
 "Action":["s3:PutObject","s3:GetObject"],
 "Resource":"arn:aws:s3:::${STAGING_BUCKET}/${STAGING_PREFIX}android-builds/*"}]}
JSON
)"

  put_inline_policy "$DELIVERY_ROLE" "read-staging-assume-upload" "$(cat <<JSON
{"Version":"2012-10-17","Statement":[
 {"Effect":"Allow","Action":["s3:GetObject"],
  "Resource":"arn:aws:s3:::${STAGING_BUCKET}/${STAGING_PREFIX}android-builds/*"},
 {"Effect":"Allow","Action":["sts:AssumeRole","sts:TagSession"],
  "Resource":"arn:aws:iam::${AWS_ACCOUNT_ID}:role/${DELIVERY_UPLOAD_ROLE}"}]}
JSON
)"

  # deliver Pod 同时承担 delete-node：eks/ec2/asg 只读 + 终止构建组实例
  put_inline_policy "$DELIVERY_ROLE" "node-control-ops" "$(cat <<JSON
{"Version":"2012-10-17","Statement":[
 {"Effect":"Allow","Action":["eks:DescribeNodegroup","ec2:DescribeInstances","autoscaling:DescribeAutoScalingGroups"],"Resource":"*"},
 {"Effect":"Allow","Action":["ec2:TerminateInstances"],
  "Resource":"arn:aws:ec2:${AWS_REGION}:${AWS_ACCOUNT_ID}:instance/*",
  "Condition":{"StringEquals":{"ec2:ResourceTag/eks:nodegroup-name":"${BUILD_NG_NAME}"}}}]}
JSON
)"

  put_inline_policy "$DELIVERY_UPLOAD_ROLE" "prod-put" "$(cat <<JSON
{"Version":"2012-10-17","Statement":[{"Effect":"Allow",
 "Action":["s3:PutObject","s3:GetObject","s3:GetObjectAttributes"],
 "Resource":"arn:aws:s3:::${PROD_BUCKET}/${PROD_PREFIX}*"}]}
JSON
)"

  put_inline_policy "$NODE_CONTROL_ROLE" "node-control" "$(cat <<JSON
{"Version":"2012-10-17","Statement":[
 {"Effect":"Allow","Action":["eks:DescribeNodegroup","ec2:DescribeInstances","autoscaling:DescribeAutoScalingGroups"],"Resource":"*"},
 {"Effect":"Allow","Action":["ec2:TerminateInstances"],
  "Resource":"arn:aws:ec2:${AWS_REGION}:${AWS_ACCOUNT_ID}:instance/*",
  "Condition":{"StringEquals":{"ec2:ResourceTag/eks:nodegroup-name":"${BUILD_NG_NAME}"}}}]}
JSON
)"

  ensure_pod_identity "$BUILD_NAMESPACE"    "build-tools"       "$STAGING_WRITER_ROLE"
  ensure_pod_identity "$DELIVERY_NAMESPACE" "build-tools-delivery"    "$DELIVERY_ROLE"
  ensure_pod_identity "$CONTROL_NAMESPACE"  "build-tools-node-control" "$NODE_CONTROL_ROLE"
  ensure_pod_identity "kube-system" "ebs-csi-controller-sa" "$EBS_CSI_ROLE"
}

ensure_role_podidentity() { # role
  local role=$1 arn="arn:aws:iam::${AWS_ACCOUNT_ID}:role/$1"
  local trust='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"pods.eks.amazonaws.com"},"Action":["sts:AssumeRole","sts:TagSession"]}]}'
  if aws iam get-role --role-name "$role" >/dev/null 2>&1; then
    ok "角色已存在 $role"
    run aws iam update-assume-role-policy --role-name "$role" --policy-document "$trust"
  else
    run aws iam create-role --role-name "$role" --assume-role-policy-document "$trust" \
      --description "Build Tools $(echo "$role" | sed 's/BuildTools//;s/Role//') via EKS Pod Identity"
    record_created "role $arn"
    ok "创建角色 $role"
  fi
}

ensure_role_crossrole() { # role trusted-role
  local role=$1 trusted=$2 arn="arn:aws:iam::${AWS_ACCOUNT_ID}:role/$1"
  local trust="{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Principal\":{\"AWS\":\"arn:aws:iam::${AWS_ACCOUNT_ID}:role/${trusted}\"},\"Action\":[\"sts:AssumeRole\",\"sts:TagSession\"]}]}"
  if aws iam get-role --role-name "$role" >/dev/null 2>&1; then
    ok "角色已存在 $role"
    run aws iam update-assume-role-policy --role-name "$role" --policy-document "$trust"
  else
    # 被信任的角色刚创建时，IAM 可能还没把它认成合法 principal，
    # create-role 会报 "Invalid principal in policy"（同账号跨角色信任的最终一致性问题），
    # 因此这里必须重试，不能一次失败就退出。
    local i out rc=1
    for i in 1 2 3 4 5 6 7 8 9 10; do
      out=$(aws iam create-role --role-name "$role" --assume-role-policy-document "$trust" \
        --description "Build Tools inner upload role, trusted by $trusted" 2>&1) && { rc=0; break; }
      case "$out" in
        *"Invalid principal in policy"*) warn "信任主体尚未生效，${i}/10 次后重试 $role"; sleep 6 ;;
        *) printf '%s\n' "$out" >&2; die "创建角色失败 $role" ;;
      esac
    done
    [ "$rc" = "0" ] || die "创建角色失败 $role：信任主体 $trusted 一直未生效"
    record_created "role $arn"
    ok "创建角色 ${role}（信任 ${trusted}）"
  fi
  hint "内层角色改信任策略需要 iam:UpdateAssumeRolePolicy，搭建账号默认没有，需提前申请"
}

put_inline_policy() { # role name json
  local role=$1 name=$2 json=$3
  if [ "$DRY_RUN" = "1" ]; then
    printf '%s[dry-run] put-role-policy %s/%s%s\n' "$C_DIM" "$role" "$name" "$C_OFF"
    return 0
  fi
  aws iam put-role-policy --role-name "$role" --policy-name "$name" --policy-document "$json" \
    || die "写入内联策略失败 $role/$name"
  ok "内联策略 $role/$name"
}

ensure_pod_identity() { # namespace sa role
  local ns=$1 sa=$2 role=$3 arn="arn:aws:iam::${AWS_ACCOUNT_ID}:role/$3" id
  id=$(awsr eks list-pod-identity-associations --cluster-name "$CLUSTER_NAME" \
       --namespace "$ns" --service-account "$sa" \
       --query 'associations[0].associationId' --output text 2>/dev/null || true)
  if [ -n "$id" ] && [ "$id" != "None" ]; then
    ok "Pod Identity 关联已存在 $ns/$sa -> $role"
    return 0
  fi
  # iam:PassRole 策略刚更新时会有几十秒的传播延迟，这段时间 CreatePodIdentityAssociation
  # 会报 AccessDenied（不是权限写错），必须原地重试，否则每次重跑只能推进一步。
  local i out rc=1
  for i in 1 2 3 4 5 6 7 8 9 10; do
    out=$(awsr eks create-pod-identity-association --cluster-name "$CLUSTER_NAME" \
      --namespace "$ns" --service-account "$sa" --role-arn "$arn" 2>&1) && { rc=0; break; }
    case "$out" in
      *"iam:PassRole"*|*"AccessDenied"*) warn "PassRole 尚未生效，${i}/10 次后重试 $ns/$sa"; sleep 10 ;;
      *) printf '%s\n' "$out" >&2; die "创建 Pod Identity 关联失败 $ns/$sa" ;;
    esac
  done
  [ "$rc" = "0" ] || die "创建 Pod Identity 关联失败 $ns/$sa：iam:PassRole 一直未生效"
  record_created "pod-identity $ns/$sa"
  ok "创建 Pod Identity 关联 $ns/$sa -> $role"
}
