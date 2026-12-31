# Copyright (c) 2026 ByteDance Ltd. and/or its affiliates.
# SPDX-License-Identifier: Apache-2.0
#
# Licensed under the Apache License, Version 2.0; see LICENSE at the repository root.
# Third-party components and licenses: see THIRD-PARTY.md.

# 参考重建：build-tools/node-control-aws:1.0
#
# ⚠️ 本文件不是 ECR 中那份镜像的原始构建文件，而是按 SOP 5.1 的描述
#    （aws-cli 2.34.0 + kubectl 1.33.4 自建）复现的等价重建版，用于可重复构建。
#    原始 Dockerfile 未在本次整理范围内找到，取到原件后请用它替换本文件。
#
# 用途：Deliver 阶段 node-control 容器（readOnlyRootFilesystem=true），执行
#      05_脚本片段/aws_delete_build_node.sh 中的删节点与池租约逻辑，依赖：
#      bash / aws(cli v2 >= 2.34.0) / kubectl / jq / ca-certificates
#
# 构建与推送：
#   docker build -f 参考重建_node-control-aws-1.0.Dockerfile -t build-tools/node-control-aws:1.0 .
#   docker tag build-tools/node-control-aws:1.0 \
#     <AWS_ACCOUNT_ID>.dkr.ecr.<REGION>.amazonaws.com/buildtools/node-control-aws:1.0
#   docker push <AWS_ACCOUNT_ID>.dkr.ecr.<REGION>.amazonaws.com/buildtools/node-control-aws:1.0

FROM public.ecr.aws/aws-cli/aws-cli:2.34.0

USER root

# aws-cli 官方镜像极度精简（无 python3 / openssl / which，只有 sha256sum / stat / base64），
# 这里只补脚本真正用到的工具。基础镜像可能是 AL2023（dnf/microdnf）或 Alpine（apk）。
RUN set -eux; \
    if command -v apk >/dev/null 2>&1; then \
      apk add --no-cache bash curl jq ca-certificates; \
    elif command -v dnf >/dev/null 2>&1; then \
      dnf install -y bash curl jq ca-certificates tar gzip && dnf clean all; \
    elif command -v microdnf >/dev/null 2>&1; then \
      microdnf install -y bash curl jq ca-certificates tar gzip && microdnf clean all; \
    elif command -v yum >/dev/null 2>&1; then \
      yum install -y bash curl jq ca-certificates tar gzip && yum clean all; \
    else \
      echo "未知包管理器，需手工补 bash/curl/jq/ca-certificates" >&2; exit 1; \
    fi; \
    curl -fsSL -o /usr/local/bin/kubectl \
      https://dl.k8s.io/release/v1.33.4/bin/linux/amd64/kubectl; \
    chmod 0755 /usr/local/bin/kubectl; \
    kubectl version --client=true; \
    jq --version; \
    aws --version

# 容器根文件系统只读，一切临时文件必须写 /workspace（由 Pod 挂载的 emptyDir）
ENV HOME=/workspace
WORKDIR /workspace

# Pod 模板里 command: ["sleep"] / args: ["infinity"]，且 runAsUser=1000。
# 必须清掉 aws-cli 官方镜像的 ENTRYPOINT，否则 command 会被当成参数拼到 /usr/local/bin/aws 后面。
ENTRYPOINT []
CMD ["sleep", "infinity"]
