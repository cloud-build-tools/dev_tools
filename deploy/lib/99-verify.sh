#!/usr/bin/env bash
#
# Copyright (c) 2026 ByteDance Ltd. and/or its affiliates.
# SPDX-License-Identifier: Apache-2.0
#
# Licensed under the Apache License, Version 2.0; see LICENSE at the repository root.
# Third-party components and licenses: see THIRD-PARTY.md.

# 阶段 verify：只读核验，不创建任何资源。输出一张对照表 + 结论
# 设计原则：每个 check 返回 0/1，最后汇总；有 FAIL 时退出码 1（可用于 CI）

verify_phase() {
  step "部署核验（只读）"
  local fails=0 total=0

  check() { # check "<描述>" <cmd...>
    local desc=$1; shift
    total=$((total + 1))
    if "$@" >/dev/null 2>&1; then ok "$desc"; else
      printf '%s[fail]%s %s\n' "$C_RED" "$C_OFF" "$desc"; fails=$((fails + 1))
    fi
  }

  check "集群 $CLUSTER_NAME ACTIVE" bash -c \
    "[ \"\$(aws --region $AWS_REGION eks describe-cluster --name $CLUSTER_NAME --query 'cluster.status' --output text)\" = ACTIVE ]"

  local a
  for a in vpc-cni coredns kube-proxy eks-pod-identity-agent aws-ebs-csi-driver snapshot-controller; do
    check "add-on $a ACTIVE" bash -c \
      "[ \"\$(aws --region $AWS_REGION eks describe-addon --cluster-name $CLUSTER_NAME --addon-name $a --query 'addon.status' --output text)\" = ACTIVE ]"
  done

  local ng
  for ng in "$BUILD_NG_NAME" "$CONTROL_NG_NAME" "$DELIVERY_NG_NAME"; do
    check "节点组 $ng ACTIVE" bash -c \
      "[ \"\$(aws --region $AWS_REGION eks describe-nodegroup --cluster-name $CLUSTER_NAME --nodegroup-name $ng --query 'nodegroup.status' --output text)\" = ACTIVE ]"
  done
  [ "${CREATE_SIGN_NG:-0}" = "1" ] && check "节点组 $SIGN_NG_NAME ACTIVE" bash -c \
    "[ \"\$(aws --region $AWS_REGION eks describe-nodegroup --cluster-name $CLUSTER_NAME --nodegroup-name $SIGN_NG_NAME --query 'nodegroup.status' --output text)\" = ACTIVE ]"

  check "构建节点带 workload.domain=build-tools" bash -c \
    "kubectl --context $KUBECTL_CONTEXT get nodes -l workload.domain=build-tools --no-headers | grep -q ."
  check "构建节点带 dedicated 污点" bash -c \
    "kubectl --context $KUBECTL_CONTEXT get nodes -l workload.domain=build-tools -o jsonpath='{.items[0].spec.taints[*].key}' | grep -q dedicated"

  check "ENIConfig 数量 ≥ 2" bash -c \
    "[ \"\$(kubectl --context $KUBECTL_CONTEXT get eniconfigs -o name | wc -l | tr -d ' ')\" -ge 2 ]"

  local sa
  for sa in "build-tools:$BUILD_NAMESPACE" "build-tools-delivery:$DELIVERY_NAMESPACE" "build-tools-node-control:$CONTROL_NAMESPACE"; do
    check "SA ${sa%%:*} 存在" bash -c \
      "kubectl --context $KUBECTL_CONTEXT -n ${sa##*:} get sa ${sa%%:*} >/dev/null"
  done

  check "StorageClass $STORAGE_CLASS 存在" bash -c \
    "kubectl --context $KUBECTL_CONTEXT get sc $STORAGE_CLASS >/dev/null"

  check "S3 桶 $STAGING_BUCKET 可访问" bash -c "aws --region $AWS_REGION s3api head-bucket --bucket $STAGING_BUCKET"
  check "S3 桶 $PROD_BUCKET 可访问" bash -c "aws --region $AWS_REGION s3api head-bucket --bucket $PROD_BUCKET"
  check "staging 生命周期规则存在" bash -c \
    "aws --region $AWS_REGION s3api get-bucket-lifecycle-configuration --bucket $STAGING_BUCKET --query 'Rules[0].ID' --output text | grep -q expire"

  local r
  for r in "$STAGING_WRITER_ROLE" "$STAGING_UPLOAD_ROLE" "$DELIVERY_ROLE" "$DELIVERY_UPLOAD_ROLE" "$NODE_CONTROL_ROLE"; do
    check "IAM 角色 $r 存在" aws iam get-role --role-name "$r"
  done
  check "Pod Identity: build -> staging writer" bash -c \
    "aws --region $AWS_REGION eks list-pod-identity-associations --cluster-name $CLUSTER_NAME --namespace $BUILD_NAMESPACE --service-account build-tools --query 'associations[0].associationId' --output text | grep -q '^a-'"
  check "Pod Identity: delivery" bash -c \
    "aws --region $AWS_REGION eks list-pod-identity-associations --cluster-name $CLUSTER_NAME --namespace $DELIVERY_NAMESPACE --service-account build-tools-delivery --query 'associations[0].associationId' --output text | grep -q '^a-'"

  local repo
  for repo in $ECR_REPOS; do
    check "ECR 仓库 $repo 存在" bash -c \
      "aws --region $AWS_REGION ecr describe-repositories --repository-names $repo >/dev/null"
  done

  check "Jenkins Pod 就绪" bash -c \
    "kubectl --context $KUBECTL_CONTEXT -n $JENKINS_NAMESPACE get pod jenkins-0 -o jsonpath='{.status.containerStatuses[0].ready}' | grep -q true"
  check "Jenkins PVC Bound" bash -c \
    "kubectl --context $KUBECTL_CONTEXT -n $JENKINS_NAMESPACE get pvc jenkins -o jsonpath='{.status.phase}' | grep -q Bound"
  check "Jenkins NodePort Service 存在" bash -c \
    "kubectl --context $KUBECTL_CONTEXT -n $JENKINS_NAMESPACE get svc jenkins-np >/dev/null"

  if [ -n "${NLB_NAME:-}" ]; then
    check "NLB $NLB_NAME active" bash -c \
      "aws --region $AWS_REGION elbv2 describe-load-balancers --names $NLB_NAME --query 'LoadBalancers[0].State.Code' --output text | grep -q active"
  fi

  step "核验结果：$((total - fails))/$total 通过"
  if [ "$fails" -gt 0 ]; then
    warn "$fails 项未通过，按上面 fail 行逐项排查（顺序：网络 → 角色 → 节点 → 控制器 → 入口）"
    return 1
  fi
  ok "全部通过"
}
