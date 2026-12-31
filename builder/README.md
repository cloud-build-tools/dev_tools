# builder

Build image for Android APK packaging: JDK, Android SDK, Gradle, the build script, keystore generation
and APK signing. It is the container the Jenkins pipeline runs the build in, and its signer stage is
reused for signing.

**`linux/amd64` only.** The first `RUN` in the Dockerfile asserts `[ "$(uname -m)" = "x86_64" ]`, so
building on ARM fails immediately instead of producing a plausible-looking image for the wrong
architecture.

## Build

```bash
docker build -t build-tools/builder:1.6 -f builder/Dockerfile builder/
```

The context must be `builder/`; `.dockerignore` lives there. Everything tunable is a build argument:

| build-arg | default | Notes |
| --- | --- | --- |
| `BASE_IMAGE` | `eclipse-temurin:17-jdk-jammy` | JDK 17 base image |
| `CMDLINE_TOOLS_VERSION` / `_SHA256` | `13114758` / `7ec965…17ee` | cmdline-tools 19.0, checksum verified, empty value fails |
| `ANDROID_BUILD_TOOLS` | `36.0.0 35.0.0` | the first entry goes into `PATH` (zipalign / apksigner / aapt) |
| `ANDROID_PLATFORMS` | `35 36` | target API allowlist |
| `ANDROID_NDK_VERSION` | `27.2.12479018 27.0.12077973` | first is what Unity 6 ships, second is the AGP 8.6–8.13 default |
| `ANDROID_CMAKE_VERSION` | `3.22.1` | includes ninja |
| `GRADLE_VERSION` / `_SHA256` | `8.11.1` / `f397b2…151c6` | system Gradle, a fallback for projects without a wrapper |
| `EXTRA_GRADLE_DISTS` | `9.1.0=… 9.3.1=… 8.13=…` | extra distributions installed as `/opt/gradle-<ver>`, default symlink untouched |
| `BUILDER_UID` | `1000` | uid of the `builder` user, must match the Pod `runAsUser` |

## Contents

```
Dockerfile                                   two stages: signer → builder
.dockerignore
scripts/build-tools_build_apk.sh             main build script, invoked by the pipeline
scripts/build-tools_gen_keystore.sh          keystore generation, used by the signing stage
scripts/build-tools_sign_apk.sh              APK signing, used by the signing stage
gradle/build-tools-versioncode.init.gradle   versionCode injection
gradle/build-tools-maven-mirrors.init.gradle swaps official Maven repositories for mirrors
```

Hashes of the files copied into the image:

| File | Current |
| --- | --- |
| `Dockerfile` | `89b70f98…0ac3649c` |
| `scripts/build-tools_build_apk.sh` | `b1d0378f…1ff82621` |
| `scripts/build-tools_gen_keystore.sh` | `1b65df4a…3e51f5db` |
| `scripts/build-tools_sign_apk.sh` | `dacc860f…a3331252` |
| `gradle/build-tools-versioncode.init.gradle` | `26bb30d9…008aac3e` |
| `gradle/build-tools-maven-mirrors.init.gradle` | `3ae09151…af816cd2` |

These move whenever comments change, and the license-header work already moved them several times, so
compare against the image you actually built rather than a number remembered from an earlier release.
`SHA256SUMS` at the repository root is the machine-checkable version of the same statement.

## Where things land inside the image

| Content | Path |
| --- | --- |
| three scripts | `/opt/build-tools/bin/`, prepended to `PATH` |
| init scripts | `/opt/build-tools/gradle/` |
| Maven mirror init | copied to `$GRADLE_USER_HOME/init.d/`, loaded automatically |
| Android SDK | `/opt/android-sdk`, with `build-tools` symlinked at `/opt/build-tools/build-tools` |
| read-only dependency cache | `/opt/build-tools/gradle-ro-cache`, `GRADLE_RO_DEP_CACHE` points at it, root-owned and read-only for `builder` |
| git template hook | `init.templateDir` carries a `post-checkout` hook forwarding to `build-tools_build_apk.sh --git-post-checkout`, which fixes wrapper files lacking a trailing newline |

## Dependency warmup (optional)

The cache directory starts empty. Dependencies are resolved over the network on first use; a cache hit
is pure speedup and never changes build output.

To pre-warm it, add a representative Android project under `gradle/warmup/`, compile it while building
the image and copy `caches/modules-2` into the cache directory before making it read-only. Warmup needs
network access to `dl.google.com`, `repo.maven.apache.org` and `plugins.gradle.org`, and takes tens of
minutes per combination. It is a separate layer: changing only the scripts does not re-run it.

## Self-check after building

```bash
docker run --rm --entrypoint bash <image> -c '
  git config --system --get init.templateDir
  git config --get core.hooksPath || echo unset
  readlink -f /opt/gradle
  for v in 8.13 9.1.0 9.3.1; do /opt/gradle-$v/bin/gradle --version | grep -m1 "^Gradle "; done
  ls /opt/android-sdk/ndk /opt/android-sdk/cmake
  sha256sum /opt/build-tools/bin/build-tools_build_apk.sh
  echo $GRADLE_RO_DEP_CACHE
  touch $GRADLE_RO_DEP_CACHE/x
'
```

Expected: the git template directory under `/opt/build-tools/git-template`, `core.hooksPath` unset,
`/opt/gradle` resolving to the default distribution, the three extra Gradle versions reporting
versions, both NDKs and CMake present, `build-tools_build_apk.sh` matching the hash above, and the
`touch` failing with permission denied.

## Reproducibility boundaries

A rebuild is not guaranteed to be byte-identical with any previous image:

1. `BASE_IMAGE` is a tag, not a digest; pin it with `@sha256:…` when strict reproducibility matters.
2. `sdkmanager` resolves build-tools, platforms, NDK and CMake by package name at build time; only
   cmdline-tools and Gradle are checksum-verified.
3. Any pre-warmed dependency cache depends on the repository state of the day.

Licensing for everything inside the image is listed in `THIRD-PARTY.md` at the repository root.
