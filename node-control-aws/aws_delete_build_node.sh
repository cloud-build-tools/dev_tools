#!/usr/bin/env bash
# Copyright (c) 2026 ByteDance Ltd. and/or its affiliates.
# SPDX-License-Identifier: Apache-2.0
#
# Licensed under the Apache License, Version 2.0; see LICENSE at the repository root.
# Third-party components and licenses: see THIRD-PARTY.md.

# 来源：Jenkinsfile.aws（新版 80273）第 1293-1397 行，deleteBuildNode() 内 node-control 容器执行体。
# 用途：AWS 环境下删除构建节点（drain → ec2 terminate → 主动删 Node 对象 → 三层轮询 → 等 ASG 补容）。
# 说明：逻辑与 Jenkinsfile 内联版本一致，此处只补了文件头声明，未改动任何执行逻辑。
# ⚠️ 同一段逻辑在 jenkins/Jenkinsfile.build-tools-android-build.groovy 的 deleteBuildNode() 里仍有一份，
#    改这里必须同步改那边（后续应改为 Jenkinsfile 直接调用本文件，去掉内联副本）。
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
