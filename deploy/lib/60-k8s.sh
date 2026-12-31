#!/usr/bin/env bash
#
# Copyright (c) 2026 ByteDance Ltd. and/or its affiliates.
# SPDX-License-Identifier: Apache-2.0
#
# Licensed under the Apache License, Version 2.0; see LICENSE at the repository root.
# Third-party components and licenses: see THIRD-PARTY.md.

# 阶段 k8s：命名空间、ServiceAccount、RBAC、StorageClass、Jenkins Service
# 所有对象都用 create-if-absent 语义（kubectl apply 天然幂等）

k8s_phase() {
  step "8/10 Kubernetes 基础对象"
  kubeconfig_init

  local ns
  for ns in "$BUILD_NAMESPACE" "$DELIVERY_NAMESPACE" "$CONTROL_NAMESPACE" "$JENKINS_NAMESPACE"; do
    if kw get ns "$ns" >/dev/null 2>&1; then ok "命名空间已存在 $ns"; else
      run kw create namespace "$ns"; ok "创建命名空间 $ns"
    fi
  done

  render "$SCRIPT_DIR/manifests/serviceaccounts.yaml.tpl" \
    | runsh "kubectl --context $KUBECTL_CONTEXT apply -f -"
  render "$SCRIPT_DIR/manifests/rbac-node-control.yaml.tpl" \
    | runsh "kubectl --context $KUBECTL_CONTEXT apply -f -"
  render "$SCRIPT_DIR/manifests/rbac-cordon-lease.yaml.tpl" \
    | runsh "kubectl --context $KUBECTL_CONTEXT apply -f -"
  render "$SCRIPT_DIR/manifests/storageclass.yaml.tpl" \
    | runsh "kubectl --context $KUBECTL_CONTEXT apply -f -"
  render "$SCRIPT_DIR/manifests/jenkins-rbac.yaml.tpl" \
    | runsh "kubectl --context $KUBECTL_CONTEXT apply -f -"

  ok "SA / RBAC / StorageClass 已应用"
  hint "ClusterRole build-tools-node-control 含 nodes:delete（主动删 Node 对象，把补容判定从 90s 压到 40s）"
}

# Jenkins 的长效 SA token：kubectl create token 会被 EKS 截断到 24h，必须用 Secret 方式
jenkins_token_phase() {
  step "Jenkins ServiceAccount 长效 token"
  kubeconfig_init
  kw get sa jenkins -n "$JENKINS_NAMESPACE" >/dev/null 2>&1 || {
    run kw create serviceaccount jenkins -n "$JENKINS_NAMESPACE"
  }
  # 这个 SA 是脚本先建的（为了挂长效 token），Helm 默认拒绝接管没有归属标记的对象，
  # 必须补上 Helm 的 managed-by / release 元数据，否则 jenkins 阶段 helm install 报
  # "exists and cannot be imported into the current release"
  run kw -n "$JENKINS_NAMESPACE" label sa jenkins app.kubernetes.io/managed-by=Helm --overwrite
  run kw -n "$JENKINS_NAMESPACE" annotate sa jenkins \
    "meta.helm.sh/release-name=jenkins" "meta.helm.sh/release-namespace=$JENKINS_NAMESPACE" --overwrite
  if kw get secret jenkins-sa-token -n "$JENKINS_NAMESPACE" >/dev/null 2>&1; then
    ok "token secret 已存在 jenkins-sa-token"
  else
    cat <<YAML | runsh "kubectl --context $KUBECTL_CONTEXT apply -f -"
apiVersion: v1
kind: Secret
metadata:
  name: jenkins-sa-token
  namespace: $JENKINS_NAMESPACE
  annotations:
    kubernetes.io/service-account.name: jenkins
type: kubernetes.io/service-account-token
YAML
  fi
  if [ "$DRY_RUN" = "1" ]; then
    printf '%s[dry-run] wait token populated & print%s\n' "$C_DIM" "$C_OFF"
    return 0
  fi
  wait_until "token 已签发" 180 bash -c \
    "[ -n \"\$(kubectl --context $KUBECTL_CONTEXT get secret jenkins-sa-token -n $JENKINS_NAMESPACE -o jsonpath='{.data.token}' 2>/dev/null)\" ]"
  JENKINS_SA_TOKEN=$(kw get secret jenkins-sa-token -n "$JENKINS_NAMESPACE" -o jsonpath='{.data.token}' | base64 -d)
  [ -n "$JENKINS_SA_TOKEN" ] || die "token 为空"
  state_set JENKINS_SA_TOKEN "$JENKINS_SA_TOKEN"
  ok "已取到长效 token（长度 ${#JENKINS_SA_TOKEN}）"
}
