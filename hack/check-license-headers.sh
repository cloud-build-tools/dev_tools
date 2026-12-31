#!/usr/bin/env bash
#
# Copyright (c) 2026 ByteDance Ltd. and/or its affiliates.
# SPDX-License-Identifier: Apache-2.0
#
# Licensed under the Apache License, Version 2.0; see LICENSE at the repository root.
# Third-party components and licenses: see THIRD-PARTY.md.

# 检查每个源代码文件的头部是否带 Apache-2.0 许可证声明。
# 用法: hack/check-license-headers.sh   （在仓库任意位置执行，返回非零表示有文件缺失）

set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

files=$(git ls-files | grep -E '\.(sh|groovy|gradle|kts|kt|properties|toml)$|(^|/)Dockerfile$|AndroidManifest\.xml$' || true)

missing=0
count=0
for f in $files; do
  count=$((count + 1))
  if ! grep -q 'SPDX-License-Identifier: Apache-2.0' "$f"; then
    echo "missing license header: $f"
    missing=$((missing + 1))
  fi
done

if [ "$missing" -ne 0 ]; then
  echo "license header check failed: $missing of $count files"
  exit 1
fi

echo "license header check passed: $count files"
