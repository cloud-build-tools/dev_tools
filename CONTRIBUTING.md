# Contributing to Build Tools

Thanks for your interest. This document covers how to propose changes, the conventions this
repository follows, and the checks your change must pass before review.

## Before you start

- Search existing issues and merge requests first; duplicate work is the most common cause of a
  declined MR.
- For anything larger than a bug fix or a documentation typo, open an issue describing the problem
  and the intended approach before writing code. Maintainers will confirm direction there.
- Security issues must not be filed publicly; see the Security section of [README.md](README.md).

## Workflow

1. Open an issue that describes the problem, the expected behaviour and any relevant environment
   details (which plane: AWS or Volcano Engine, which stage, which image tag).
2. Fork the repository and create a branch from `main`. Name it after the issue: `issue-123`.
3. Keep commits small and focused. One commit should do one thing, so reviewers can follow it.
4. Open a merge request against `main` and fill in the template: what the state was before the
   change, what changed, and what the effect is after the change.
5. Respond to review comments on the same branch; there is no need to open a new MR.

## Commit messages

Follow the Conventional Commits format. The subject line is imperative, capitalised, has no trailing
period, and stays within 50 characters where practical.

```
fix: Handle empty NDK version in build script
feat: Add node group tag validation
docs: Clarify SHA256SUMS scope
chore: Bump shellcheck severity
test: Cover keystore generation failure path
refactor: Extract retry helper from EC2 polling
```

Body text explains the before state, the change and the effect. Reference the issue at the end of
the body (`Refs #123`).

## Review checklist

A merge request is expected to satisfy all of the following, and reviewers will check them:

- **Single purpose.** One MR does one thing.
- **Tests.** Behavioural changes come with a test, or with a recorded manual verification when the
  behaviour cannot be tested automatically (for example AWS provisioning stages). Record the command,
  the environment and the observed output.
- **Compatibility.** Existing callers, image tags and stage names keep working, or the break is
  described explicitly in the MR body.
- **Style.** The change passes `hack/lint.sh` and `hack/check-license-headers.sh`.
- **Documentation.** Changes that affect build, deploy, configuration or release update the relevant
  README in the same MR.
- **Performance.** Changes that touch image build time, Gradle warmup or stage runtime include before
  and after measurements.

## Local checks

```bash
hack/check-license-headers.sh   # every source file carries the Apache-2.0 header
hack/lint.sh                    # shellcheck, shfmt and the header check together
```

Both scripts are meant to run in CI as well. Until the CI job is enabled, run them locally before
pushing; reviewers will ask for the output.

## Style

The conventions are written down in [CODE_STYLE.md](CODE_STYLE.md). The short version: two-space
indentation in shell and YAML, four spaces in Kotlin, `lower_snake_case` for new file names,
English in new comments and log output, no secrets in code, and no Chinese or personal data in logs.

## License headers

Every source file starts with:

```
# Copyright (c) 2026 ByteDance Ltd. and/or its affiliates.
# SPDX-License-Identifier: Apache-2.0
```

Place it immediately after the shebang in shell scripts and after the XML declaration in manifests.
Documentation, configuration templates and build artefacts do not carry the header.

## Contributor License Agreement

External contributions require a signed Contributor License Agreement. The MR cannot be merged until
the CLA check passes.
