#!/usr/bin/env bash
#
# Copyright (c) 2026 ByteDance Ltd. and/or its affiliates.
# SPDX-License-Identifier: Apache-2.0
#
# Licensed under the Apache License, Version 2.0; see LICENSE at the repository root.
# Third-party components and licenses: see THIRD-PARTY.md.

# 阶段 jenkins：Controller（Helm）+ JCasC 两朵 Kubernetes Cloud + NodePort Service
# 顺序很重要：先建 ns/SA/长效 token，再渲染 values，最后 helm 安装

jenkins_phase() {
  step "9/10 Jenkins Controller"
  kubeconfig_init
  jenkins_token_phase

  if ! have helm; then die "本机没有 helm，无法安装 Controller"; fi

  if [ "$DRY_RUN" != "1" ]; then
    helm repo add jenkins https://charts.jenkins.io >/dev/null 2>&1 || true
    helm repo update jenkins >/dev/null 2>&1 || warn "helm repo update 失败，使用本地缓存索引"
  fi

  local values="$STATE_DIR/jenkins-values.yaml"
  render "$SCRIPT_DIR/manifests/jenkins-values.yaml.tpl" > "$values.tmp"
  mv "$values.tmp" "$values"
  ok "values 已渲染：$values"

  local extra_opt=()
  if [ -n "${JENKINS_EXTRA_VALUES:-}" ] && [ -f "${JENKINS_EXTRA_VALUES}" ]; then
    extra_opt=(-f "$JENKINS_EXTRA_VALUES")
    hint "合并业务全局变量：$JENKINS_EXTRA_VALUES"
  fi

  # helm 必须带 --server-side=false（--force 与 server-side apply 互斥），
  # 但该 flag 只在较新的 helm 上存在；老版本会直接报 unknown flag，这里按能力探测
  local ss_opt=()
  if helm upgrade --help 2>/dev/null | grep -q -- '--server-side'; then
    ss_opt=(--server-side=false)
  else
    warn "当前 helm $(helm version --short 2>/dev/null) 不支持 --server-side，跳过该参数"
  fi
  run helm upgrade --install jenkins jenkins/jenkins \
    --namespace "$JENKINS_NAMESPACE" --create-namespace \
    --version "$CHART_VERSION" \
    -f "$values" ${extra_opt[@]+"${extra_opt[@]}"} \
    --atomic --wait --timeout 15m ${ss_opt[@]+"${ss_opt[@]}"}

  # NodePort 入口（NLB 目标组指向这个端口）
  render "$SCRIPT_DIR/manifests/jenkins-service.yaml.tpl" \
    | runsh "kubectl --context $KUBECTL_CONTEXT apply -f -"

  if [ "$DRY_RUN" = "1" ]; then return 0; fi
  wait_until "jenkins-0 Ready" 600 bash -c \
    "[ \"\$(kubectl --context $KUBECTL_CONTEXT -n $JENKINS_NAMESPACE get pod jenkins-0 -o jsonpath='{.status.containerStatuses[0].ready}' 2>/dev/null)\" = true ]"
  wait_until "PVC 已 Bound" 300 bash -c \
    "[ \"\$(kubectl --context $KUBECTL_CONTEXT -n $JENKINS_NAMESPACE get pvc jenkins -o jsonpath='{.status.phase}' 2>/dev/null)\" = Bound ]"
  ok "Controller 就绪"
  hint "helm 升级会把 admin 密码 secret 覆盖回 chart 旧值，升级后如 REST 触发 401，用 values 里的密码重新 patch 一次"
  hint "JCasC 以 subPath 挂在 jenkins-0，改配置不热更：kubectl -n $JENKINS_NAMESPACE delete pod jenkins-0 让 StatefulSet 重建"
}
