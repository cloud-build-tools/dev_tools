# AWS Jenkins 流水线脚本（job: build-tools-android-build）

| 文件 | 对应 job | 规模 | sha16 |
| --- | --- | --- | --- |
| `Jenkinsfile.build-tools-android-build.groovy` | `build-tools-android-build`（生产，唯一在跑的一版） | 88,121 B / 1,770 行 | `027f8a0899f3abd4` |

取自线上 job 的 `config.xml` 的 `<script>` 节点反转义，2026-12-03 19:34 与线上核对：覆盖脚本 sha256 后前 16 位为 `027f8a0899f3abd4`，**与线上逐字节一致**。要改先改测试 job，别直接动线上这份。

## 为什么只有一份

原来存了两份：`线上63890`（69,600 B / 1,390 行 / `7c1e47c6c3742a0b`，2026-11-23 16:36 的备份）和 `新版80273`。核对结果是在跑的只有 80,273 这一版，63,890 那份从未在线上生效，已删除，需要回溯从 git 历史取。

`build-tools-android-build-test` 的内联脚本与生产**完全相同**（同 sha16、参数同为 7 个），因此不单独存档。

## 与 `env/cn` 下火山脚本的差别

同批次、尺寸相近，但不是同一份东西：

- **Pod 容器改名**：`uploader`（镜像 `build-tools/awscli:2.34.0`）取代 cn 的 `tos-uploader`；`delivery` 也改用 awscli 镜像。
- **交付逻辑**：`aws sts assume-role` 取凭据后 `s3api put-object --if-none-match` 写生产桶，不再有 TSP。
- **删节点**：`node-control-aws:1.0` 镜像跑内联 bash（`kubectl drain` + `ec2 terminate-instances` + 删 Node 对象 + 三层轮询），见 `../node-control-aws/`。
- **无海外中转**：GitHub 拉取直连，私仓只用 deploy_key；LFS 私有仓库拿不到凭证时 exit 39。

## 已知瑕疵

第 1609 行 Build 阶段还留着一段 `container('tos-uploader')` 保护分支，而 AWS 的容器已经叫 `uploader`。正常路径不执行任何 step 所以没暴露，一旦条件成立会先报容器不存在。修法是改成 `container('uploader')`。

本文件刻意与线上保持一字不差，所以没在这里改；要改先在 `build-tools-android-build-test` 验证，再按下面的 script console 方式推线上。

## 改动方式

这是 job `config.xml` 里的 `<script>` 内联体（CpsFlowDefinition），不是 SCM 里的 Jenkinsfile。更新**不要整份 POST config.xml**：实测返回 500，且容易连带冲掉参数定义与描述。正确路径是 script console 只设 flow definition，再回读校验脚本长度、镜像 tag、参数个数、`nextBuildNumber` 与 `builds`。

若确实要写 `config.xml`，五个实体必须转义：`&` → `&amp;`、`<` → `&lt;`、`>` → `&gt;`、`"` → `&quot;`、`'` → `&apos;`，否则 `&` 与 `<` 会被 XML 吃掉。

回调侧已有环境标识：第 945 行 `customHeaders` 带 `x-use-ppe` / `x-tt-env`，值取 `BUILD_TOOLS_CALLBACK_USE_PPE_SAFE` 一族全局变量。
