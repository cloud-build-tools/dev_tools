# node-control-aws —— AWS 侧删构建节点控制镜像

容器名 `node-control`，只在 Deliver Pod 里出现（`readOnlyRootFilesystem=true`，非 root，`runAsUser=1000`，`command: ["sleep","infinity"]`）。职责两件：

1. 构建池互斥：用 ServiceAccount token 拼 kubeconfig，对 `build-tools` 命名空间的 Lease 对象加锁 / 续租 / 释放。
2. 删除本次构建用的节点：`aws_delete_build_node.sh` 里的完整流程。

## 文件

| 文件 | 说明 |
| --- | --- |
| `Dockerfile` | **重建版**，不是 ECR 中那份的原始构建文件。按 SOP 5.1 描述（awscli 2.34.0 底包 + kubectl 1.33.4 + bash/jq）复现，取到原件后请替换 |
| `aws_delete_build_node.sh` | 从 `jenkins/Jenkinsfile.build-tools-android-build.groovy` 第 1293–1397 行逐字抽出的容器执行体，未改任何逻辑，`bash -n` 通过 |

## 删节点流程（脚本做的事）

1. **四重校验**：目标节点不能是 node-control 自身所在节点（`MY_NODE_NAME`）；节点的 `eks.amazonaws.com/nodegroup` 必须等于配置的构建节点组；从 `providerID` 解析实例 ID 必须是 `i-*`；节点必须带构建组标签。
2. **cordon + drain**：`drain --ignore-daemonsets --delete-emptydir-data --force --timeout=600s`，失败只 uncordon 不 terminate。
3. **terminate**：`aws ec2 terminate-instances`，容量由 ASG 自动补，脚本**不写** `set-desired-capacity`。
4. **主动删 Node 对象**：最多重删 3 次，避免等 node-monitor-grace-period（实测要 63–91 秒）。
5. **三层轮询**（默认 1800s 超时）：L1 K8s Node 对象消失、L2 EC2 状态 `terminated`、L3 Ready 节点数达 target。**L3 必须排除被删节点**——cordon 后它仍是 Ready=True，不排除会在删除瞬间就误判达成（第一次实测就这样"通过"了）。
6. 超时转人工，不写容量，返回非零。

退出码：22 删到自己 / 23 节点组不符 / 24 providerID 解析失败 / 25 describe-nodegroup 失败 / 26 cordon 失败 / 27 drain 失败 / 28 terminate 失败 / 29 轮询超时。

## 构建

```bash
docker build -f Dockerfile -t build-tools/node-control-aws:1.0 .
docker tag  build-tools/node-control-aws:1.0 \
  <AWS_ACCOUNT_ID>.dkr.ecr.<REGION>.amazonaws.com/buildtools/node-control-aws:1.0
docker push <AWS_ACCOUNT_ID>.dkr.ecr.<REGION>.amazonaws.com/buildtools/node-control-aws:1.0
```
