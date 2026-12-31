#!/usr/bin/env bash
#
# Copyright (c) 2026 ByteDance Ltd. and/or its affiliates.
# SPDX-License-Identifier: Apache-2.0
#
# Licensed under the Apache License, Version 2.0; see LICENSE at the repository root.
# Third-party components and licenses: see THIRD-PARTY.md.

# 代码风格检查入口:shellcheck + shfmt(可选) + 许可证头。
# 用法: hack/lint.sh [文件...];不带参数时检查仓库内全部 shell 脚本。
# 退出码: 0 通过; 1 有问题; 2 缺少工具。

set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

if [ "$#" -gt 0 ]; then
  files="$*"
else
  files=$(git ls-files '*.sh')
fi

status=0

if command -v shellcheck >/dev/null 2>&1; then
  # shellcheck disable=SC2086
  if shellcheck $files; then
    echo "shellcheck: ok"
  else
    echo "shellcheck: failed"
    status=1
  fi
else
  echo "shellcheck: not installed (brew install shellcheck) — required"
  exit 2
fi

if command -v shfmt >/dev/null 2>&1; then
  # shellcheck disable=SC2086
  if shfmt -d -i 2 -ln bash $files; then
    echo "shfmt: ok"
  else
    echo "shfmt: formatting differences above"
    status=1
  fi
else
  echo "shfmt: not installed (brew install shfmt) — skipped"
fi

if ./hack/check-license-headers.sh; then :; else status=1; fi

exit "$status"
