# Build Tools — Android Build & Packaging Infrastructure

English | [中文](README.zh_CN.md)

Build and delivery infrastructure for Android APKs. A single Jenkins pipeline turns Unity and native
Android projects into signed APKs, uploads them to object storage and registers them in the delivery
tracker. The build itself runs inside an ephemeral Pod on EKS, and the image it runs in is built from
`builder/` in this repository.

This repository is licensed under **Apache-2.0** (see `LICENSE` and `NOTICE`). It holds all executable
code for the AWS plane: builder image, pipeline script, one-shot environment provisioning, node-control
image and failure alerting. The Volcano Engine plane (`env/cn` branch of the original repository) is
not included here.

## 1 Components

| Component | Directory | Purpose |
| --- | --- | --- |
| Builder image | `builder/` | Build context: main build script, keystore generation, APK signing, Gradle dependency warmup. The image in production (`1.6`) was built from the same sources; this repository carries license headers and renamed identifiers, so a rebuild produces different hashes |
| Jenkins pipeline | `jenkins/` | Archived inline script of `build-tools-android-build`, byte-identical to production (sha16 `027f8a0899f3abd4`) |
| AWS provisioning | `deploy/` | Collapses the SOP sequence "network → EKS → node groups → ECR → S3 → IAM → K8s → Jenkins → entry point" into one idempotent script |
| Node control image | `node-control-aws/` | Cordons, drains and terminates the node used by a finished build; capacity is restored by the ASG |
| Failure alerting | `monitor/` | Scans failed Jenkins builds on a schedule, pushes Feishu cards, de-duplicates per job+build |

Everything environment-specific comes from `deploy/build-tools.env`: account, region, VPC and subnets,
cluster and bucket names. The defaults in the code use region `ap-southeast-1` and cluster name
`build-tools-eks` as examples; override them for your own account. Credentials are obtained through
EKS Pod Identity, so no token service is involved.

## 2 Repository layout

```
builder/                 build context for the builder image (Dockerfile + 3 scripts + 2 init scripts)
jenkins/                 Jenkinsfile.build-tools-android-build.groovy and its archive notes
deploy/                  entry script deploy-build-tools-aws.sh, env template, lib/ stage scripts, manifests/ templates
node-control-aws/        Dockerfile for the node-control image plus the script extracted from the pipeline
monitor/                 monitor_aws.sh and notes on environment variables and credential rotation
TEST-REPORT.md           replay of the v6 image against production scripts on a dev machine
LICENSE / NOTICE / THIRD-PARTY.md   license text, attribution, third-party components and licenses
SHA256SUMS               checksums for the 12 source files
```

## 3 Usage

### 3.1 Build or update the builder image

```bash
docker build -t build-tools/builder:<new-version> -f builder/Dockerfile builder/
```

The context must be `builder/` (`.dockerignore` lives there), and only `linux/amd64` is supported:
the build asserts on architecture and fails fast on ARM. Hashes of the five files copied into the
image are listed in `builder/README.md`; compare against the left column for the existing `1.6`
image and the right column for an image rebuilt from this repository. After building, run the
self-check commands in `builder/README.md` (git template, Gradle versions, NDK,
`build-tools_build_apk.sh` sha256, read-only dependency cache), then push to ECR and update the
image tag in the pipeline Pod definition.

**Never overwrite a tag that is in use.** The Pod pull policy is `IfNotPresent`, so reusing a tag
means nodes do not pull the new image. Bump the version and keep the old tag for rollback.

### 3.2 Provision an AWS environment from scratch

The scripts run only on a bastion host — a Linux machine with access to the AWS API, EKS and ECR —
not on a laptop and not inside a build Pod.

```bash
cd deploy
cp build-tools.env.example build-tools.env
vi build-tools.env                     # at minimum VPC_ID / NODE_SUBNETS / POD_SUBNETS / ADMIN_PASSWORD / NLB_SUBNET_ID
./deploy-build-tools-aws.sh preflight  # checks and parameter summary, creates nothing
./deploy-build-tools-aws.sh all --dry-run   # read-only calls still run, writes are printed only
./deploy-build-tools-aws.sh all --yes       # real provisioning
./deploy-build-tools-aws.sh verify          # read-only verification
```

Twelve stages can be re-run individually and are all idempotent:
`network eks nodegroups net-custom rebuild-nodes ecr s3 iam k8s jenkins entry job job-script`.
Every stage checks before creating; use `--dry-run` to inspect a single stage. Images are built
locally by default (`IMAGE_SOURCE=repo`), and `SHA256SUMS` is verified before the build. Details,
pitfalls and the directory breakdown are in `deploy/README.md`.

The scripts consume `builder/`, `node-control-aws/`, `jenkins/` and `SHA256SUMS` from this repository
without copying or rewriting them, so `REPO_REF` must point at a commit that contains them (it
defaults to `feat/initial-import`; switch it to `main` after the merge).

### 3.3 Day-to-day operations

- **Changing the pipeline**: `jenkins/Jenkinsfile.build-tools-android-build.groovy` is the production
  archive. Validate changes in `build-tools-android-build-test` first, then promote following
  `jenkins/README.md`; never edit the production copy in place.
- **Changing build behaviour**: edit `builder/scripts/build-tools_build_apk.sh` or `Dockerfile` and
  rebuild the image. The signing and keystore scripts are used by the "prepare signing material"
  and "sign" stages, so the `COPY` line for them must stay.
- **Deleting a node**: the `build-tools/node-control-aws:1.0` image runs
  `node-control-aws/aws_delete_build_node.sh`, which is the same code as the inline copy at lines
  1293–1397 of the Jenkinsfile — change both or neither.
- **Alerting**: `monitor/monitor_aws.sh` takes every credential from the environment and exits
  immediately when one is missing (exit code 2). Production injects them through a Kubernetes
  Secret; the variable list is in `monitor/README.md`.

### 3.4 Verifying integrity

```bash
shasum -a 256 -c SHA256SUMS    # run at the repository root; covers the 20 build-context files
```

`deploy/` is deliberately excluded: it consumes `SHA256SUMS` to verify the build context and must
not reference itself.

## 4 Naming and current environment state

Resource names throughout the code are `build-tools`: cluster `build-tools-eks`, namespaces
`build-tools` / `build-tools-delivery`, buckets `build-tools-staging` / `build-tools-online`,
ECR repositories `.../build-tools/{jnlp,builder,awscli,node-control-aws}`,
job `build-tools-android-build`, Jenkins global property `BUILD_TOOLS_GRADLE_MODULE`.

**Resources that exist on the AWS side still use the old names.** Running `deploy` as-is creates a
new stack rather than renaming the existing one. To reuse the current infrastructure, align the
EKS cluster, namespaces, service accounts, buckets, ECR repositories, Jenkins global properties and
Cloud configuration with the names above, or point the env file back at the old names. The global
property is the easiest one to miss: with the wrong name the build script cannot read the module
argument.

## 5 Documentation index

| Topic | File |
| --- | --- |
| What is inside the image, how to rebuild, how hashes line up | `builder/README.md` |
| Deployment script usage, stage dependencies, pitfalls | `deploy/README.md` |
| Provenance of the pipeline archive and how to promote it | `jenkins/README.md` |
| Node deletion flow and exit codes | `node-control-aws/README.md` |
| Alert script environment variables and rotation | `monitor/README.md` |
| Measured results for the v6 image | `TEST-REPORT.md` |

Architecture and operational procedures follow the build/delivery separation design described in the
documentation of each directory; this repository only carries executable code and image definitions.

## Contribution

Please read [CONTRIBUTING.md](CONTRIBUTING.md) before opening an issue or a merge request. It covers
branch naming, commit message format, the review checklist and the local style checks
(`hack/lint.sh`, `hack/check-license-headers.sh`).

## Code of Conduct

This project follows [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md). Report unacceptable behaviour to
the maintainers listed in that document.

## Security

If you discover a potential security issue, please do not open a public issue. Report it through
the ByteDance security center at <https://security.bytedance.com/src> or by email to
<sec@bytedance.com>.

## License

This project is licensed under the [Apache-2.0 License](LICENSE). See [NOTICE](NOTICE) for
attribution and for the third-party components listed in [THIRD-PARTY.md](THIRD-PARTY.md).
