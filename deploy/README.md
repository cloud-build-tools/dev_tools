# Build Tools AWS(ROW) 一键部署

把《Build Tools AWS SOP rev53》里「网络 → EKS → 节点组 → ECR → S3 → IAM → K8s → Jenkins → 入口」这一串手工操作，收敛成**一个幂等脚本**。所有环境相关的值走参数文件，脚本本身不含账号、IP、子网。

代码与镜像来源：本仓库（`REPO_URL` 由 `build-tools.env` 提供，默认分支 `main`）——
`builder/`（打包机镜像构建上下文 + 预热工程）、`node-control-aws/`（删节点镜像）、`jenkins/`（线上 Pipeline 脚本）、`SHA256SUMS`（合规基线校验和）都由脚本直接消费，不复制、不改写。

## 1 执行位置与前置条件

**脚本只在跳板机上跑**（一台能访问 AWS API、EKS、ECR 的 Linux 机器），不在本机、也不在构建 Pod 里跑。

| 依赖 | 版本要求 | 用途 |
| --- | --- | --- |
| aws cli v2 | ≥ 2.15 | 全部 AWS 操作 |
| kubectl | 与集群 ±1（当前 1.33） | 集群内对象 |
| helm | 3.x | Jenkins Controller |
| docker | 任意较新版本 | 构建 builder / node-control 镜像、retag 官方镜像 |
| git | 任意 | 取仓库副本（可选） |
| curl / shasum | 系统自带 | Jenkins API、合规校验 |

权限：执行身份需要 VPC/EKS/EC2/ECR/S3/IAM/ELB/ASG 的创建与读权限（对应仓库所属组织的 bootstrap 策略）。**故意不给 `eks:TagResource`** —— 脚本里所有 `create-nodegroup` 都不带 `--tags`，加了会 AccessDenied。

磁盘：构建 builder 镜像需要 ≥ 30 GB 空闲（镜像约 7 GB，构建缓存另算）；CPU 构建时间 20–40 分钟（含 Gradle 依赖预热）。

把仓库副本放到跳板机（任选一种）：

```bash
git clone -b main "$REPO_URL" ~/build-tools
# 或从本地整目录 scp
```

## 2 快速开始

```bash
cd deploy
cp build-tools.env.example build-tools.env
vi build-tools.env            # 至少填 VPC_ID / NODE_SUBNETS / POD_SUBNETS / ADMIN_PASSWORD / NLB_SUBNET_ID

./deploy-build-tools-aws.sh preflight          # 体检 + 参数摘要，不创建任何资源
./deploy-build-tools-aws.sh network --dry-run  # 想看某阶段会做什么，加 --dry-run
./deploy-build-tools-aws.sh all --yes          # 全量部署（幂等，可反复跑）
./deploy-build-tools-aws.sh verify             # 只读核验，有 FAIL 返回非 0
```

单阶段重跑同样安全：每个资源都是「先查后建」，已存在的只回显现状。`all` 串完 `entry` 后会自动把 NLB 公网 IP 回填成 `JENKINS_URL`，不用手工回抄；`job` 之后自动跟 `job-script`，把 Pipeline 脚本换成仓库版本。

日志全部走 stderr，stdout 只留数据（各阶段函数用 stdout 回传资源 ID），所以 `./deploy-build-tools-aws.sh verify 2>/dev/null` 只拿结果。

## 3 阶段说明

| 阶段 | 做什么 | 关键点 |
| --- | --- | --- |
| `preflight` | 校验身份/账号/命令/参数 | 账号不一致直接退出，防止在错账号建资源 |
| `network` | 复用或新建 VPC 子网、NAT、S3 Gateway Endpoint | `reuse` 只校验；`create` 按 `NETWORK_AZS` 三 AZ 建 node/pod 子网 |
| `eks` | 集群角色、集群、6 个 add-on、kubeconfig | 6 个 add-on 缺一不可，`eks-pod-identity-agent` 是权限链前提 |
| `nodegroups` | 节点角色 + build/control/delivery（可选 sign） | Label/Taint 写在节点组参数里，新节点才自动继承 |
| `net-custom` | ENIConfig + vpc-cni custom networking | ENIConfig 名必须等于 AZ 名，否则静默回落 |
| `rebuild-nodes` | 缩到 0 再扩回，让 ENI 重建 | **破坏性**，会中断构建；custom networking 生效的必要条件 |
| `ecr` | 建仓库、构建/搬运 4 个镜像、打印 digest | 构建前先 `shasum -a 256 -c SHA256SUMS` |
| `s3` | 两个桶 + staging 30 天过期规则 | 生产桶不加删除规则；桶名不加账号后缀 |
| `iam` | 5 个角色 + 内联策略 + 3 个 Pod Identity 关联 | 内层角色信任必须含 `sts:TagSession` |
| `k8s` | 命名空间、SA、RBAC、StorageClass、Jenkins Service | `nodes:delete` 用于主动删 Node 对象 |
| `jenkins` | 长效 SA token、渲染 values、helm 安装 | token 用 Secret 方式，不用 `kubectl create token`（会被截断到 24h） |
| `entry` | EIP + NLB + 目标组 + 注册控制节点 | 只暴露一个固定公网 IP，无域名无证书 |
| `job` / `job-script` | 建 Job、替换内联脚本 | 更新走 `/scriptText`，整份 POST config.xml 会 500 |
| `verify` | 只读核验，输出 n/n 通过 | 适合接 CI 或上线前自检 |

顺序不是随便排的：`nodegroups` 必须在 `net-custom` 之前（ENIConfig 要用真实节点验证）、`k8s` 必须在 `jenkins` 之前（SA 与 RBAC 先就位）、`entry` 在 `jenkins` 之后（目标组要注册已存在的控制节点）。

## 4 参数说明

完整清单在 `build-tools.env.example`，这里只讲**必须人工确认**的那几个。

### 4.1 网络（必须手工填）

| 参数 | 怎么取 |
| --- | --- |
| `VPC_ID` | `aws ec2 describe-vpcs --filters Name=is-default,Values=false --query 'Vpcs[].VpcId'` |
| `NODE_SUBNETS` | 现有节点所在子网，按 AZ 顺序，**≥2 个 AZ**：`aws ec2 describe-subnets --filters Name=vpc-id,Values=$VPC_ID --query 'Subnets[].[SubnetId,AvailabilityZone,CidrBlock]' --output text` |
| `POD_SUBNETS` | 与 `NODE_SUBNETS` 一一对应；没有就先用 `NETWORK_MODE=create` 建（/20 起步） |
| `EKS_SG_ID` | 集群安全组；`create` 模式留空会自动建 |
| `NLB_SUBNET_ID` | 一个**公有**子网（NLB 单 AZ 即可），要和 control 节点尽量同 AZ |

判据：node 子网只放节点主 IP，pod 子网给 Pod 用；两者不能是同一批，否则构建 Pod 很快把节点子网 IP 吃光。

### 4.2 镜像（两个选择）

| 方式 | 配置 | 适用 |
| --- | --- | --- |
| 仓库现场构建 | `IMAGE_SOURCE=repo`、`IMAGE_PUSH=1`、`REPO_DIR=~/build-tools` | 首次搭建、需要与合规基线一致（含版权声明头） |
| 跨云搬运 | `IMAGE_SOURCE=retag` | 不想重建 7 GB 镜像，且跳板机能拉火山 CR |

注意 `BUILDER_TAG=v6`：仓库分支的 builder 加了合规声明头，**digest 与线上 `1.6` 不同**，所以用新 tag，不要覆盖 `1.6`（回滚要用）。流水线里引用的 tag 必须与本参数一致，否则 `verify` 会提示镜像不存在。

### 4.3 Jenkins 业务变量

`jenkins-values.yaml` 只渲染**平台类**变量（集群名、节点组、Region、角色 ARN、桶、删除开关）。业务变量（Gradle 版本、ABI、回调地址、escrow、仓库白名单等）不在仓库里，必须从现网导一份填进 `JENKINS_EXTRA_VALUES`：

```bash
# 现网导出（script console），把输出粘到 build-tools-extra-values.yaml 的 env 列表
Jenkins.instance.getGlobalNodeProperties()[0].env.each { e -> println e.key + "=" + e.value }
```

### 4.4 首次上线必须保持关闭

`NODE_CONTROL_ENABLED=false`。等「删一台 → ASG 补一台 → 新节点 Ready 且 Label/Taint 正确」实测通过后再置 `true` 重新 helm upgrade。

## 5 必须人工介入的 5 处

脚本不替你做这 5 件事，每件都有明确判据：

1. **重建节点让 custom networking 生效**：`./deploy-build-tools-aws.sh rebuild-nodes --yes`。不做的话 Pod 仍拿 node 子网 IP。
2. **镜像 tag 回写流水线**：仓库 `jenkins/` 里的脚本引用 `build-tools/builder:1.6`；若你用 `BUILDER_TAG=v6` 重建，先改 tag 再推 Job。
3. **Job 首次审批**：新脚本第一次执行会 `UnapprovedUsageException`，需要用 script console 批准一次（SOP 11.6）。
4. **NLB 目标重注册**：控制节点被 ASG 替换后入口会断，必须重新 `register-targets`。这是单 AZ 入口的固定运维成本。
5. **打开节点删除开关**：见 4.4。

## 6 核验与回滚

```bash
./deploy-build-tools-aws.sh verify     # 集群/add-on/节点组/SA/桶/角色/关联/ECR/Controller/入口
curl -sS -o /dev/null -w '%{http_code}\n' http://<EIP>/login   # 期望 200
```

回滚优先级：镜像 Digest → Jenkinsfile → 全局变量与节点组参数 → Controller 快照。脚本创建的每个资源都记在 `.state/created.log`，按时间核对，不要凭记忆删。

删除顺序（人工，脚本不提供 destroy）：`job` → `entry`（NLB/TG/EIP）→ `jenkins`（helm uninstall）→ `nodegroups` → `eks add-ons/cluster` → `iam` → `s3`（先清空）→ `network`。

## 7 已知坑（都实测过）

| 坑 | 表现 | 处置 |
| --- | --- | --- |
| `sts:TagSession` 漏配 | 内层 assume 直接 AccessDenied | 内层信任策略与外层权限都要含该动作 |
| 会话策略只放 PutObject | PUT 成功、紧接着 HEAD 403 | 会话策略写 `["s3:PutObject","s3:GetObject"]` |
| `--if-none-match` 版本 | 2.15.30 报 Unknown options | 用 2.34.0+，`ecr` 阶段会自动检查 |
| ENIConfig 名字不对 | 配置改了但 Pod 仍拿 node 子网 IP | 名字必须等于 `topology.kubernetes.io/zone`；改完重建节点 |
| 节点组 `--tags` | `eks:TagResource` AccessDenied | 脚本从不传 `--tags` |
| `kubectl create token` | 24h 后被截断 | 用 `kubernetes.io/service-account-token` Secret |
| config.xml POST | 500，且冲掉参数定义 | 更新脚本走 `/scriptText`（`job-script` 阶段） |
| helm 升级 | admin secret 被覆盖回旧值 → REST 401 | 用 values 里的密码重新 patch |
| helm 参数 | `--force` 与 server-side apply 互斥 | 固定 `--server-side=false` |
| PodTemplate 写 tolerations | JCasC reload 失败 | 用 `yaml:` 字段注入，不用 PodTemplate 字段 |
| awscli 只有 amd64 | Graviton 节点 `exec format error` | 节点组只用 x86_64 机型 |

## 8 目录结构

```
deploy/
├── deploy-build-tools-aws.sh        # 入口：阶段分发、参数加载、默认值
├── build-tools.env.example          # 参数模板（带注释）
├── lib/
│   ├── common.sh                # 日志 / dry-run / 状态 / 模板渲染 / 轮询
│   ├── 10-network.sh            # VPC、子网、NAT、Endpoint
│   ├── 20-eks.sh                # 集群、add-on
│   ├── 30-nodegroups.sh         # 节点角色、三个节点组
│   ├── 35-customnet.sh          # ENIConfig、节点重建
│   ├── 40-images.sh             # ECR、仓库构建、digest、aws-cli 门槛检查
│   ├── 50-storage-iam.sh        # S3、IAM 角色链、Pod Identity
│   ├── 60-k8s.sh                # SA、RBAC、StorageClass、长效 token
│   ├── 70-jenkins.sh            # helm + JCasC
│   ├── 80-entry.sh              # NLB + EIP + 目标组
│   ├── 90-job.sh                # Job 创建 / 脚本替换
│   └── 99-verify.sh             # 只读核验
├── manifests/                   # SA / RBAC / ENIConfig / StorageClass / values 模板
└── artifacts/
    └── job_config.xml           # Job 参数定义基线（从线上 63890 备份导出）
```

`artifacts/` 只放 Job 配置基线；Pipeline 脚本永远优先取 `jenkins/Jenkinsfile.build-tools-android-build.groovy`（仓库原件），只有仓库不可达时才回落到本地离线包里的 `artifacts/Jenkinsfile.aws.groovy`。

运行期状态写在 `.state/`：`state.env`（跨阶段传递新建资源的 ID，值用 `%q` 转义，制表符/空格不会破坏回读）和 `created.log`（本次创建的每条资源，回滚核对用）。换环境时把 `.state/` 一起清掉。

注：仓库 `jenkins/README.md` 记的 sha16 `027f8a0899f3abd4` 是**加版权头之前**的值；分支上的文件多了 6 行 SPDX 声明（+313 字节），实际 sha256 为 `3907af79…3d3c17c5`。脚本按文件字节推送，不按 README 的 hash 断言。
