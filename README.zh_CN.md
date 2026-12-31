# Build Tools —— Android 构建打包体系

中文 | [English](README.md)

应用 APK 的构建与交付基础设施。一条 Jenkins 流水线把 Unity / 原生 Android 工程打成签名 APK，
推到对象存储，再登记到交付表；打包动作发生在 EKS 上的临时构建 Pod 里，镜像由本仓库的 `builder/` 构建。

本仓库以 **Apache-2.0** 授权发布（见 `LICENSE` 与 `NOTICE`）。AWS 平面的全部可执行代码都收在这里：
打包机镜像、流水线脚本、环境一键部署、构建节点控制镜像、失败告警。火山平面（`env/cn` 分支）不在本仓库。

## 1 组成部分

| 组件 | 目录 | 作用 |
| --- | --- | --- |
| 打包机镜像 | `builder/` | 构建上下文：主构建脚本、keystore 生成、APK 签名、Gradle 依赖预热。线上 `1.6` 由同源文件构建，本仓库版本加了声明头并改名，重建后 hash 不同 |
| Jenkins 流水线 | `jenkins/` | `build-tools-android-build` 的内联脚本存档，与线上逐字节一致（sha16 `027f8a0899f3abd4`） |
| AWS 一键部署 | `deploy/` | 把 SOP 里「网络 → EKS → 节点组 → ECR → S3 → IAM → K8s → Jenkins → 入口」收敛成一个幂等脚本 |
| 删节点镜像 | `node-control-aws/` | 构建结束后 cordon + drain + terminate 用过的节点，靠 ASG 补容 |
| 失败告警 | `monitor/` | 定时扫描 Jenkins 失败构建，推飞书卡片，按 job+build 去重 |

所有环境相关的值都来自 `deploy/build-tools.env`：账号、Region、VPC 与子网、集群与桶名。
代码里的默认值以 Region `ap-southeast-1`、集群名 `build-tools-eks` 为例，请按自己的账号覆盖；
凭据走 EKS Pod Identity，不涉及 token 服务。

## 2 仓库结构

```
builder/                 打包机镜像构建上下文（Dockerfile + 3 支脚本 + 2 个 init-script）
jenkins/                 Jenkinsfile.build-tools-android-build.groovy + 存档说明
deploy/                  部署入口 deploy-build-tools-aws.sh、参数模板、lib/ 13 个阶段脚本、manifests/ 模板
node-control-aws/        删节点镜像 Dockerfile + 从流水线抽出的执行脚本
monitor/                 monitor_aws.sh + 环境变量与凭据轮换说明
TEST-REPORT.md           v6 镜像在开发机上用线上脚本重放的结果
LICENSE / NOTICE / THIRD-PARTY.md  许可证全文、归属声明、第三方组件与许可证
SHA256SUMS               构建上下文校验和（12 项）
```

## 3 怎么用

### 3.1 只构建/更新打包机镜像

```bash
docker build -t build-tools/builder:<新版本号> -f builder/Dockerfile builder/
```

上下文必须是 `builder/`（`.dockerignore` 在里面），只支持 `linux/amd64`，ARM 上构建会直接失败。
镜像里被 `COPY` 的 5 个文件的 hash 记在 `builder/README.md` 的对照表里：旧镜像 `1.6` 比对左列，
本仓库重建的镜像比对右列。构建后跑一遍 `builder/README.md` 的自检命令（git 模板、Gradle 版本、NDK、
`build-tools_build_apk.sh` 的 sha256、只读依赖缓存），再推 ECR 换流水线 Pod 里的镜像 tag。

**流水线不要覆盖正在用的 tag。** Pod 拉取策略是 `IfNotPresent`，沿用旧版本号节点不会重新拉；
换新版本号、保留旧版本用于回滚。

### 3.2 在 AWS 上从零搭一套

脚本只在跳板机上跑（需要能访问 AWS API / EKS / ECR 的 Linux 机器），本机和构建 Pod 都不行。

```bash
cd deploy
cp build-tools.env.example build-tools.env
vi build-tools.env                     # 至少填 VPC_ID / NODE_SUBNETS / POD_SUBNETS / ADMIN_PASSWORD / NLB_SUBNET_ID
./deploy-build-tools-aws.sh preflight  # 体检 + 参数摘要，不创建任何资源
./deploy-build-tools-aws.sh all --dry-run   # 只读调用照常、写操作只打印
./deploy-build-tools-aws.sh all --yes       # 真部署
./deploy-build-tools-aws.sh verify          # 只读核验
```

12 个阶段可以单独重跑、全部幂等：`network eks nodegroups net-custom rebuild-nodes ecr s3 iam k8s jenkins entry job job-script`。
每步先查后建，`--dry-run` 看单步行为。镜像默认 `IMAGE_SOURCE=repo` 现场构建，构建前先校验 `SHA256SUMS`。
细节、踩坑表和目录说明见 `deploy/README.md`。

脚本消费的是本仓库里的 `builder/`、`node-control-aws/`、`jenkins/`、`SHA256SUMS`，不复制、不改写，
所以 `REPO_REF` 必须指向包含这些内容的提交（当前默认 `feat/initial-import`，合入 `main` 后改 `main`）。

### 3.3 日常运维

- **改流水线**：`jenkins/Jenkinsfile.build-tools-android-build.groovy` 是线上存档，改先在
  `build-tools-android-build-test` 验证，再按 `jenkins/README.md` 的方式推线上，别直接动线上那份。
- **调构建行为**：改 `builder/scripts/build-tools_build_apk.sh` 或 `Dockerfile`，重新打镜像；
  签名与 keystore 脚本走「准备签名材料」「签名」两个阶段，`COPY` 那行不能注释掉。
- **删节点**：镜像 `build-tools/node-control-aws:1.0` 用 `node-control-aws/aws_delete_build_node.sh`，
  它与 Jenkinsfile 第 1293–1397 行的内联副本同源，改一处要同步另一处。
- **告警**：`monitor/monitor_aws.sh` 的凭据全部环境变量注入，缺参直接退出（退出码 2）；
  生产用 K8s Secret 注入，变量清单见 `monitor/README.md`。

### 3.4 校验完整性

```bash
shasum -a 256 -c SHA256SUMS    # 仓库根执行，覆盖 builder 包 12 个文件
```

`deploy/` 不在校验和里：它消费 `SHA256SUMS` 去校验构建上下文，自己不参与，避免自引用。

## 4 命名与环境现状

代码里的资源名统一是 `build-tools`：集群 `build-tools-eks`、命名空间 `build-tools` / `build-tools-delivery`、
S3 `build-tools-staging` / `build-tools-online`、ECR `.../build-tools/{jnlp,builder,awscli,node-control-aws}`、
job `build-tools-android-build`、Jenkins 全局属性 `BUILD_TOOLS_GRADLE_MODULE`。

**AWS 侧现存资源仍是旧名。** 按本仓库直接跑 `deploy` 会是新建一套，不是原地改名；要复用现有资源，
先把 EKS 集群、命名空间、SA、S3 桶、ECR 仓库、Jenkins 全局属性与 Cloud 配置对齐到上面的名字，
或者反向把参数文件改成旧名。全局属性尤其容易漏：名字不对，打包脚本读不到模块参数。

## 5 文档索引

| 想了解 | 看这里 |
| --- | --- |
| 镜像里装了什么、怎么重建、hash 怎么对 | `builder/README.md` |
| 部署脚本的用法、阶段依赖、踩坑 | `deploy/README.md` |
| 流水线存档的来历与推线上方式 | `jenkins/README.md` |
| 删节点流程与退出码 | `node-control-aws/README.md` |
| 告警脚本的环境变量与轮换 | `monitor/README.md` |
| v6 镜像的实测数据 | `TEST-REPORT.md` |

架构与操作流程见各目录的说明文档，本仓库只放可执行代码与镜像定义。

## Contribution

贡献流程、分支与提交信息规范、评审清单、本地风格检查见 [CONTRIBUTING.md](CONTRIBUTING.md)。

## Code of Conduct

本项目遵循 [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)。

## Security

发现安全问题请勿提交公开 issue，通过 <https://security.bytedance.com/src> 或 <sec@bytedance.com> 反馈。

## License

本项目以 [Apache-2.0](LICENSE) 授权；归属声明与第三方组件见 [NOTICE](NOTICE) 与
[THIRD-PARTY.md](THIRD-PARTY.md)。
