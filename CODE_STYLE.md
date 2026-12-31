# Code style

This repository is mostly shell, with a Dockerfile, a Jenkins pipeline, Gradle configuration and one
Kotlin source file. The rules below adapt the company-wide open-source guidance to that mix, and
`hack/lint.sh` enforces what can be automated.

## Language

- New code, comments, log output and commit messages are written in English.
- User documentation is bilingual: `README.md` (English, default) and `README.zh_CN.md`. Sub-directory
  READMEs are being translated incrementally; when you touch one, translate the part you change.
- No political or geopolitical wording in code, comments or documentation.

## Naming

| Element | Convention | Example |
| --- | --- | --- |
| Directories | lowercase, single word where possible | `builder`, `node-control-aws` |
| New shell files | `lower_snake_case` | `check_license_headers.sh` |
| Shell functions | `lower_snake_case`, verb first | `render_template`, `wait_for_node` |
| Shell locals | `lower_snake_case`, always declared `local` | `local subnet_id` |
| Shell config and exported variables | `UPPER_SNAKE_CASE` | `BUILD_TOOLS_GRADLE_MODULE` |
| Kotlin packages | lowercase, no hyphens | `com.buildtools.warmup` |
| Kotlin types | `PascalCase`; members `lowerCamelCase` | `MainActivity` |

Existing hyphenated names (`build-tools_build_apk.sh`, `10-network.sh`, `build-tools.env.example`)
stay as they are: they are referenced from the Dockerfile, the stage dispatcher and the pipeline, and
renaming them silently would break the image and the deployment. New files follow the table above.

## Formatting

- UTF-8, LF line endings, one trailing newline, no trailing whitespace outside Markdown.
- Two-space indentation for shell, YAML and XML; four spaces for Kotlin and Gradle Kotlin DSL.
- `.editorconfig` encodes these defaults for editors.
- `.shellcheckrc` sets the shell linter to `warning` severity with external source resolution on.

## Shell

- `#!/usr/bin/env bash`, then the license header, then a blank line.
- Use `set -euo pipefail` in new scripts. Scripts that intentionally tolerate failures document it.
- Quote every expansion: `"$var"`, `"${arr[@]}"`. Prefer `$(...)` over backticks.
- Put functions above the code that calls them, and keep one concern per function.
- Check before creating: every AWS call in `deploy/lib/` is written so a stage can be re-run.

## Logging

- Levels are `ok`, `info`, `warn`, `error` and `die` (fatal), matching the helpers in
  `deploy/lib/common.sh`. Do not print ad-hoc messages with `echo`.
- One line per event, prefixed with the stage name, and no stack of decorative separators.
- Logs must not contain secrets, credentials, tokens, personal names, internal URLs or Chinese
  characters.
- Do not log inside tight loops; report progress on state changes instead.

## Comments

- English, full sentences, starting with a capital letter.
- Explain why, not what. The code already says what it does.
- Wrap at 80 columns where practical.
- No commented-out code; delete it, git keeps the history.

## Documentation

- Markdown, one `#` heading per file, sentence-case headings.
- Enumerations go in tables; procedures go in numbered lists with the exact commands.
- Any change that affects build, deploy, configuration or release updates the matching README in the
  same merge request.

## Tests and checks

- `bash -n` on every touched script is the minimum bar.
- Behavioural changes in shell need a test, or a recorded manual verification (command, environment,
  observed output) when the behaviour cannot be exercised locally, as is the case for AWS stages.
- Target coverage for new code: 50% of lines, 60% of functions.
- `hack/lint.sh` runs shellcheck, shfmt (when installed) and the license-header check; CI is expected
  to run the same script.
