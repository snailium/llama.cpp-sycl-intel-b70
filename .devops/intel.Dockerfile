# Community-maintained Intel SYCL Docker for llama.cpp
# Focused on Intel Arc B-Series (Battlemage / BMG-G31) including B70 (32GB)
# Goal: Latest components, all features enabled (Flash Attention, MTP/spec-dec, etc.)
# Do NOT disable optimizations.

# ONEAPI_VERSION is the oneAPI *release train* that the SYCL toolchain comes
# from. It must match the IGC release train, because IGC, the SYCL runtime and
# dnnl are published per train and are not independently versioned. CI derives
# it from IGC_VERSION (see build-stable.yml / build-dev.yml); the default here
# is only a fallback for local builds.
#
# Leaving this at 2026.1.2 while CI pulled IGC v2.42.6 (a 2026.2-train compiler)
# put two compiler trees in the image -- see issue #39.
ARG ONEAPI_VERSION=2026.2.0-devel-ubuntu26.04
ARG BUILD_DATE=N/A
ARG APP_VERSION=N/A
ARG APP_REVISION=N/A

# === Dynamic Intel stack versions (passed from CI via --build-arg) ===
# Hoisted to top level so they are visible for FROM and every stage (build + base + server)
# Defaults track the latest intel/compute-runtime release + its documented paired
# IGC / level-zero versions. CI derives these from compute-runtime automatically
# (see .github/workflows) — keep them in sync with compute-runtime's release notes.
ARG LEVEL_ZERO_VERSION=1.32.0
# level-zero community builds ship only u22.04/u24.04 assets (no u26.04) for
# the current L0 version, so an ubuntu26.04 base pairs with the u24.04 L0 deb
# by design. The workflows derive this suffix from the base image tag at build
# time (LEVEL_ZERO_UBUNTU_VERSION mirrors the highest L0 asset available).
ARG LEVEL_ZERO_UBUNTU_VERSION=u24.04
ARG COMPUTE_RUNTIME_VERSION=26.35.39758.10
ARG COMPUTE_RUNTIME_VERSION_FULL=26.35.39758.10-0
ARG IGC_VERSION=v2.41.5
# IGC_VERSION_FULL is the DEB FILENAME fragment, not the dpkg version. It must match
# what intel-graphics-compiler publishes for that tag, e.g.
#   intel-igc-core-2_2.41.5+22716_amd64.deb  ->  IGC_VERSION_FULL=2_2.41.5+22716
# Taken from compute-runtime 26.35.39758.10's own install list. Comparing this field
# against `dpkg -l` (which reports 2.41.5) produces a false mismatch — compare
# IGC_VERSION instead.
ARG IGC_VERSION_FULL=2_2.41.5+22716
ARG IGDGMM_VERSION=22.10.0
## Build Image (web UI)

ARG NODE_VERSION=24
ARG BUILD_WEBUI=0

FROM docker.io/node:$NODE_VERSION AS web

ARG APP_VERSION
ARG BUILD_WEBUI

WORKDIR /app/tools/ui

# Make web UI optional. In this community repo the source may live under llama.cpp/tools/ui
# or be absent (server-only image). Create a stub dist when not building the UI.
RUN mkdir -p dist &&     if [ "$BUILD_WEBUI" = "1" ]; then       for src in /tmp/src/tools/ui /context/tools/ui tools/ui llama.cpp/tools/ui; do         if [ -f "$src/package.json" ]; then           echo "Found web UI source at $src";           cp "$src"/package*.json ./ 2>/dev/null || true;           cp -r "$src"/* ./ 2>/dev/null || true;           npm ci --prefer-offline || true;           LLAMA_BUILD_NUMBER="$APP_VERSION" npm run build || true;           break;         fi;       done;     fi &&     if [ ! -f dist/index.html ]; then       echo '<!doctype html><html><head><meta charset="utf-8"><title>llama.cpp</title></head><body><h1>Web UI not built</h1><p>This image was built with BUILD_WEBUI=0 (server-only). Rebuild with --build-arg BUILD_WEBUI=1 if you have the tools/ui sources.</p></body></html>' > dist/index.html;     fi

FROM docker.io/intel/deep-learning-essentials:$ONEAPI_VERSION AS build

# Re-declare dynamic Intel versions so build-args from CI are visible in this stage
ARG LEVEL_ZERO_VERSION
ARG LEVEL_ZERO_UBUNTU_VERSION
ARG COMPUTE_RUNTIME_VERSION
ARG COMPUTE_RUNTIME_VERSION_FULL
ARG IGC_VERSION
ARG IGC_VERSION_FULL
ARG IGDGMM_VERSION

# Feature toggles - KEEP ENABLED for best perf on B70
# PRE-v1.3 TREE: GGML_SYCL_F16 is still a compile-time option here (the vendored
# tree is v1.2.0-dev). Upstream v1.3.0 removed it and switched to the runtime
# GGML_SYCL_OPT_BY_F16 (default 0); the base stage below bakes it to 1 so the
# next dev sync forward keeps fp16/XMX enabled.
ARG GGML_SYCL_F16=ON
ARG GGML_SYCL_DEVICE_ARCH=bmg-g31   # Critical for Battlemage AOT kernels, avoids JIT SIGSEGV

# Install tools needed for AOT (ocloc + IGC + level-zero) using versions from build-args
# NOTE: level-zero >= 1.29 renamed its .deb packages from level-zero/level-zero-devel
#       to libze1/libze-dev. Try the new names first, fall back to the old names so
#       both pin generations build.
# Must install ocloc AND a matching IGC together: ocloc loads libigc at AOT time and
# will fail with "Incompatible interface in IGC: IGC_OCL_DEVC" if the only IGC present
# is the older one bundled in the oneAPI base image.
RUN apt-get update && \
    apt-get install -y git libssl-dev wget ca-certificates intel-oneapi-dnnl-devel && \
    cd /tmp && \
    (wget -q "https://github.com/oneapi-src/level-zero/releases/download/v${LEVEL_ZERO_VERSION}/libze1_${LEVEL_ZERO_VERSION}%2B${LEVEL_ZERO_UBUNTU_VERSION}_amd64.deb" -O level-zero.deb \
      || wget -q "https://github.com/oneapi-src/level-zero/releases/download/v${LEVEL_ZERO_VERSION}/level-zero_${LEVEL_ZERO_VERSION}%2B${LEVEL_ZERO_UBUNTU_VERSION}_amd64.deb" -O level-zero.deb) && \
    (wget -q "https://github.com/oneapi-src/level-zero/releases/download/v${LEVEL_ZERO_VERSION}/libze-dev_${LEVEL_ZERO_VERSION}%2B${LEVEL_ZERO_UBUNTU_VERSION}_amd64.deb" -O level-zero-devel.deb \
      || wget -q "https://github.com/oneapi-src/level-zero/releases/download/v${LEVEL_ZERO_VERSION}/level-zero-devel_${LEVEL_ZERO_VERSION}%2B${LEVEL_ZERO_UBUNTU_VERSION}_amd64.deb" -O level-zero-devel.deb) && \
    apt-get -o Dpkg::Options::="--force-overwrite" install -y ./level-zero.deb ./level-zero-devel.deb && \
    rm -f /tmp/level-zero.deb /tmp/level-zero-devel.deb && \
    wget -q "https://github.com/intel/intel-graphics-compiler/releases/download/${IGC_VERSION}/intel-igc-core-${IGC_VERSION_FULL}_amd64.deb" -O igc-core.deb && \
    wget -q "https://github.com/intel/intel-graphics-compiler/releases/download/${IGC_VERSION}/intel-igc-opencl-${IGC_VERSION_FULL}_amd64.deb" -O igc-opencl.deb && \
    (wget -q "https://github.com/intel/compute-runtime/releases/download/${COMPUTE_RUNTIME_VERSION}/intel-ocloc_${COMPUTE_RUNTIME_VERSION_FULL}_amd64.deb" -O /tmp/ocloc.deb \
      || wget -q "https://github.com/intel/compute-runtime/releases/download/${COMPUTE_RUNTIME_VERSION}/intel-ocloc_${COMPUTE_RUNTIME_VERSION}_amd64.deb" -O /tmp/ocloc.deb) && \
    apt-get -o Dpkg::Options::="--force-overwrite" install -y ./igc-core.deb ./igc-opencl.deb /tmp/ocloc.deb && \
    rm -f /tmp/ocloc.deb ./igc-core.deb ./igc-opencl.deb && \
    # Remove the oneAPI base image's bundled *older* IGC (libigc so 2.36.3)
    # from /usr/lib so ocloc loads the matching IGC we just installed
    # (/usr/local/lib). Otherwise ocloc resolves the shadowing lib and fails
    # every AOT compile with "Incompatible interface in IGC: IGC_OCL_DEVC".
    rm -f /usr/lib/x86_64-linux-gnu/libigc.so.2* /usr/lib/x86_64-linux-gnu/libiga64.so.2* && \
    ldconfig

WORKDIR /app

COPY . .

RUN mkdir -p tools/ui/dist
COPY --from=web /app/tools/ui/dist/ tools/ui/dist/

# Optional build-time patches for the vendored llama.cpp tree, whitespace
# separated, repo-relative. Empty for every normal build. Exists so an A/B image
# can carry a local change without editing the subtree, where a sync would
# silently drop it (that happened on 2026-11-26: issues #46/#47).
# Patches are applied with -p1 inside /app/llama.cpp, i.e. against the tree root.
ARG EXTRA_PATCHES=""
RUN if [ -n "$EXTRA_PATCHES" ]; then \
      set -eux; \
      command -v patch >/dev/null || (apt-get update && apt-get install -y --no-install-recommends patch); \
      for p in $EXTRA_PATCHES; do \
        test -f "/app/$p" || { echo "ERROR: patch not found: /app/$p" >&2; exit 1; }; \
        echo "== applying $p"; \
        patch -p1 -d /app/llama.cpp --batch --forward < "/app/$p"; \
      done; \
    fi

# Build with SYCL + dynamic backends + all CPU variants.
# NO GGML_SYCL_DISABLE_OPT (that hurts plain llama.cpp SYCL perf)
# Explicit device arch for B70/Battlemage pre-compilation (AOT)
RUN if [ "${GGML_SYCL_F16}" = "ON" ]; then \
        echo "GGML_SYCL_F16 is set" \
        && export OPT_SYCL_F16="-DGGML_SYCL_F16=ON"; \
    fi && \
    echo "Building with dynamic libs + Battlemage AOT (bmg-g31)" && \
    cmake -S llama.cpp -B build \
      -DGGML_NATIVE=OFF \
      -DGGML_SYCL=ON \
      -DCMAKE_C_COMPILER=icx \
      -DCMAKE_CXX_COMPILER=icpx \
      -DGGML_BACKEND_DL=ON \
      -DGGML_CPU_ALL_VARIANTS=ON \
      -DLLAMA_BUILD_TESTS=OFF \
      -DGGML_SYCL_DEVICE_ARCH=${GGML_SYCL_DEVICE_ARCH} \
      -DGGML_SYCL_DNN=ON \
      -DDNNL_ROOT=/opt/intel/oneapi/dnnl/latest \
      ${OPT_SYCL_F16} && \
    cmake --build build --config Release -j$(nproc)

RUN mkdir -p /app/lib && \
    find build -name "*.so*" -exec cp -P {} /app/lib \;

# Best-effort packaging of optional Python helper tools (conversion scripts,
# gguf-py, requirements). llama.cpp's layout varies by version, so each copy
# is intentionally tolerant of a missing source (|| true) — the server binary
# itself is the required artifact, these are conveniences.
RUN mkdir -p /app/full \
    && cp build/bin/* /app/full \
    && cp llama.cpp/*.py /app/full || true \
    && cp -r llama.cpp/conversion /app/full || true \
    && cp -r llama.cpp/gguf-py /app/full || true \
    && cp -r llama.cpp/requirements /app/full || true \
    && cp llama.cpp/requirements.txt /app/full || true \
    && cp llama.cpp/.devops/tools.sh /app/full/tools.sh || true

FROM docker.io/intel/deep-learning-essentials:$ONEAPI_VERSION AS base

# Re-declare for the base stage (neo package downloads)
ARG IGC_VERSION
ARG IGC_VERSION_FULL
ARG COMPUTE_RUNTIME_VERSION
ARG COMPUTE_RUNTIME_VERSION_FULL
ARG IGDGMM_VERSION
ARG LEVEL_ZERO_VERSION
ARG LEVEL_ZERO_UBUNTU_VERSION
ARG GGML_SYCL_OPT_BY_F16=1

ARG BUILD_DATE=N/A
ARG APP_VERSION=N/A
ARG APP_REVISION=N/A
ARG IMAGE_URL=https://github.com/ggml-org/llama.cpp
ARG IMAGE_SOURCE=https://github.com/ggml-org/llama.cpp
LABEL org.opencontainers.image.created=$BUILD_DATE \
      org.opencontainers.image.version=$APP_VERSION \
      org.opencontainers.image.revision=$APP_REVISION \
      org.opencontainers.image.title="llama.cpp (community SYCL for Intel Arc B70)" \
      org.opencontainers.image.description="LLM inference in C/C++ - updated SYCL stack for Battlemage B70" \
      org.opencontainers.image.url=$IMAGE_URL \
      org.opencontainers.image.source=$IMAGE_SOURCE

# v1.3.0+ runtime fp16/XMX gate (ignored by the current v1.2 tree; kept as the
# default for the next sync). Replaces the removed GGML_SYCL_F16 compile option.
ENV GGML_SYCL_OPT_BY_F16=${GGML_SYCL_OPT_BY_F16}


# Install the driver stack. apt-get (not raw dpkg) tolerates packages the base
# image already ships at the same version (e.g. libigdgmm12 22.10.0) and
# resolves dependency order (libze1 before libze-intel-gpu1). Failures now
# fail the build loudly instead of being swallowed by a bare `|| true`.
RUN apt-get update && mkdir /tmp/neo/ && cd /tmp/neo/ \
  && wget https://github.com/intel/intel-graphics-compiler/releases/download/$IGC_VERSION/intel-igc-core-${IGC_VERSION_FULL}_amd64.deb \
  && wget https://github.com/intel/intel-graphics-compiler/releases/download/$IGC_VERSION/intel-igc-opencl-${IGC_VERSION_FULL}_amd64.deb \
  && wget https://github.com/intel/compute-runtime/releases/download/$COMPUTE_RUNTIME_VERSION/intel-ocloc-dbgsym_${COMPUTE_RUNTIME_VERSION_FULL}_amd64.ddeb \
  && wget https://github.com/intel/compute-runtime/releases/download/$COMPUTE_RUNTIME_VERSION/intel-ocloc_${COMPUTE_RUNTIME_VERSION_FULL}_amd64.deb \
  && wget https://github.com/intel/compute-runtime/releases/download/$COMPUTE_RUNTIME_VERSION/intel-opencl-icd-dbgsym_${COMPUTE_RUNTIME_VERSION_FULL}_amd64.ddeb \
  && wget https://github.com/intel/compute-runtime/releases/download/$COMPUTE_RUNTIME_VERSION/intel-opencl-icd_${COMPUTE_RUNTIME_VERSION_FULL}_amd64.deb \
  && wget https://github.com/intel/compute-runtime/releases/download/$COMPUTE_RUNTIME_VERSION/libigdgmm12_${IGDGMM_VERSION}_amd64.deb \
  && wget https://github.com/intel/compute-runtime/releases/download/$COMPUTE_RUNTIME_VERSION/libze-intel-gpu1-dbgsym_${COMPUTE_RUNTIME_VERSION_FULL}_amd64.ddeb \
  && wget https://github.com/intel/compute-runtime/releases/download/$COMPUTE_RUNTIME_VERSION/libze-intel-gpu1_${COMPUTE_RUNTIME_VERSION_FULL}_amd64.deb \
  && apt-get -o Dpkg::Options::="--force-overwrite" --allow-downgrades install -y ./*.deb \
  && rm -f /usr/lib/x86_64-linux-gnu/libigc.so.2* /usr/lib/x86_64-linux-gnu/libiga64.so.2* \
  && ldconfig

# oneDNN is installed by extracting the deb, NOT with `apt-get install`.
#
# Intel publishes `intel-oneapi-dnnl` with a hard Depends on the compiler
# runtime of the *newest* train. `apt-get install intel-oneapi-dnnl` therefore
# resolved `intel-oneapi-compiler-dpcpp-cpp-runtime-2026.2` (+ shared-runtime,
# openmp, common-vars) and dropped a SECOND 1.5 GB compiler tree next to the
# base image's own. Nothing in this image ever linked into it (verified with
# ldd on libggml-sycl, libdnnl and libmkl_sycl_blas: 0 references), but its
# presence made oneAPI symbol resolution ambiguous -- a pip-installed oneAPI
# consumer failed with `undefined symbol: urGraphGetIdExp` because the two trees
# each export a different half of the loader API. See issue #39.
#
# Extracting the payload gives us libdnnl.so.3 with no dependency resolution,
# which is the same approach already used for IGC / ocloc / level-zero above.
#
# NOTE: `intel-oneapi-dnnl` is a META package whose only payload entry is `./`;
# the library lives in the versioned package (`intel-oneapi-dnnl-2026.1`). The
# real package name is resolved at build time because the version suffix moves
# with each Intel release, and extracting the meta name silently yields nothing.
# Also note no 2026.2 dnnl exists at all -- dnnl is published as 2026.1 and
# declares the 2026.2 compiler runtime as its dependency, which is exactly the
# dependency edge that used to drag in the second compiler tree.
RUN set -eux; \
    apt-get update; \
    apt-get install -y libgomp1 curl ffmpeg; \
    if [ ! -f /opt/intel/oneapi/dnnl/latest/lib/libdnnl.so.3 ]; then \
        cd /tmp; \
        DNNL_PKG=$(apt-cache pkgnames intel-oneapi-dnnl | grep -E '^intel-oneapi-dnnl-[0-9]' | sort -V | tail -1); \
        [ -n "$DNNL_PKG" ] || { echo "ERROR: no versioned intel-oneapi-dnnl package in the repo" >&2; exit 1; }; \
        echo "installing oneDNN from ${DNNL_PKG} (the meta package has no payload)"; \
        apt-get download "$DNNL_PKG"; \
        dpkg -x "${DNNL_PKG}"_*.deb /; \
        rm -f "${DNNL_PKG}"_*.deb; \
        DNNL_VER=$(ls -d /opt/intel/oneapi/dnnl/[0-9]* | sort -V | tail -1); \
        [ -n "$DNNL_VER" ] || { echo "ERROR: ${DNNL_PKG} extracted no version dir" >&2; exit 1; }; \
        rm -rf /opt/intel/oneapi/dnnl/latest; \
        ln -s "$DNNL_VER" /opt/intel/oneapi/dnnl/latest; \
        [ -f /opt/intel/oneapi/dnnl/latest/lib/libdnnl.so.3 ] || { echo "ERROR: libdnnl.so.3 absent after extraction" >&2; exit 1; }; \
    fi; \
    ls -d /opt/intel/oneapi/dnnl/[0-9]*; \
    echo '/opt/intel/oneapi/dnnl/latest/lib' > /etc/ld.so.conf.d/onednn.conf; \
    ldconfig; \
    apt autoremove -y; \
    apt clean -y; \
    rm -rf /tmp/* /var/tmp/*; \
    find /var/cache/apt/archives /var/lib/apt/lists -not -name lock -type f -delete; \
    find /var/cache -type f -delete

# ---------------------------------------------------------------------------
# Post-install dependency-pairing reconciliation.
#
# Every install above (driver debs, IGC, ocloc, and especially the oneAPI
# `intel-oneapi-dnnl` chain) can silently leave a component at a DIFFERENT
# version than the compute-runtime release paired it with. compute-runtime is
# the single source of truth for the Intel stack: each of its releases lists the
# exact IGC / level-zero / gmmlib revisions it was built against, and those
# components do not version independently.
#
# Two distinct failure modes are handled here:
#   1. A component is MISSING at the paired version because an earlier apt
#      operation resolved a dependency against the base image's older copy.
#   2. A stage simply never installed the paired version at all (this is what
#      actually happened: the base stage had no level-zero install step, so the
#      image shipped the oneAPI base image's bundled 1.28.6 while CI reported
#      1.32.0 from the build stage's pin).
#
# Rather than relying on install ORDER (fragile: any later apt run can undo it),
# verify at the end and repair what drifted. `--allow-downgrades` is required
# because the paired version may be older than what the base image ships.
# See docs/LEVEL-ZERO-VERSION-DISCREPANCY.md.
RUN set -eux; \
    L0_DIR=/usr/lib/x86_64-linux-gnu; \
    NEEDED=0; \
    echo "--- reconciling paired dependency versions ---"; \
    if [ ! -e "${L0_DIR}/libze_loader.so.${LEVEL_ZERO_VERSION}" ]; then \
      echo "level-zero loader ${LEVEL_ZERO_VERSION} absent (have: $(readlink -f ${L0_DIR}/libze_loader.so.1 | xargs -r basename)); will install the paired version"; \
      NEEDED=1; \
    else \
      echo "level-zero loader ${LEVEL_ZERO_VERSION} already present"; \
    fi; \
    if [ "$NEEDED" = "1" ]; then \
      cd /tmp; \
      (wget -q "https://github.com/oneapi-src/level-zero/releases/download/v${LEVEL_ZERO_VERSION}/libze1_${LEVEL_ZERO_VERSION}%2B${LEVEL_ZERO_UBUNTU_VERSION}_amd64.deb" -O l0-runtime.deb \
        || wget -q "https://github.com/oneapi-src/level-zero/releases/download/v${LEVEL_ZERO_VERSION}/level-zero_${LEVEL_ZERO_VERSION}%2B${LEVEL_ZERO_UBUNTU_VERSION}_amd64.deb" -O l0-runtime.deb); \
      (wget -q "https://github.com/oneapi-src/level-zero/releases/download/v${LEVEL_ZERO_VERSION}/libze-dev_${LEVEL_ZERO_VERSION}%2B${LEVEL_ZERO_UBUNTU_VERSION}_amd64.deb" -O l0-devel.deb \
        || wget -q "https://github.com/oneapi-src/level-zero/releases/download/v${LEVEL_ZERO_VERSION}/level-zero-devel_${LEVEL_ZERO_VERSION}%2B${LEVEL_ZERO_UBUNTU_VERSION}_amd64.deb" -O l0-devel.deb); \
      apt-get -o Dpkg::Options::="--force-overwrite" --allow-downgrades install -y ./l0-runtime.deb ./l0-devel.deb; \
      rm -f /tmp/l0-runtime.deb /tmp/l0-devel.deb; \
      ldconfig; \
    fi; \
    if [ ! -e "${L0_DIR}/libze_loader.so.${LEVEL_ZERO_VERSION}" ]; then \
      echo "ERROR: paired level-zero loader NOT satisfied after reconciliation." >&2; \
      echo "  expected: ${L0_DIR}/libze_loader.so.${LEVEL_ZERO_VERSION}" >&2; \
      echo "  libze1:   $(dpkg-query -W -f='${Version}' libze1 2>/dev/null || echo '<not installed>')" >&2; \
      ls -l ${L0_DIR}/libze_loader.so* >&2; \
      exit 1; \
    fi; \
    echo "OK: level-zero loader ${LEVEL_ZERO_VERSION} present"

# Verify the other paired components too. These are installed by the driver-deb
# step above and have not been observed to drift, so this is a CHECK, not a
# repair: if one ever drifts, fail the build loudly rather than ship a stack the
# upstream pairing does not describe.
#
# Note on version strings: IGC_VERSION_FULL is the *asset filename* fragment
# (e.g. "2_2.41.5+22716" for intel-igc-core-2_2.41.5+22716_amd64.deb), which is
# not the installed package version. IGC_VERSION is the upstream tag (v2.41.5);
# the package reports the bare "2.41.5". Compare against the version, not the
# filename fragment.
RUN set -eux; \
    echo "--- verifying paired components ---"; \
    IGC_EXPECTED=$(echo "${IGC_VERSION}" | sed -e 's/^v//'); \
    GOT_IGC=$(dpkg-query -W -f='${Version}' intel-igc-core-2 2>/dev/null || echo MISSING); \
    GOT_GMM=$(dpkg-query -W -f='${Version}' libigdgmm12 2>/dev/null || echo MISSING); \
    GOT_GPU=$(dpkg-query -W -f='${Version}' libze-intel-gpu1 2>/dev/null || echo MISSING); \
    echo "compute-runtime : ${GOT_GPU}  (paired: ${COMPUTE_RUNTIME_VERSION})"; \
    echo "IGC             : ${GOT_IGC}  (paired: ${IGC_EXPECTED})"; \
    echo "gmmlib          : ${GOT_GMM}  (paired: ${IGDGMM_VERSION})"; \
    case "$GOT_IGC" in \
      "${IGC_EXPECTED}"*) ;; \
      *) echo "ERROR: IGC ${IGC_EXPECTED} expected, found ${GOT_IGC}" >&2; exit 1 ;; \
    esac; \
    case "$GOT_GMM" in \
      "${IGDGMM_VERSION}"*) ;; \
      *) echo "ERROR: gmmlib ${IGDGMM_VERSION} expected, found ${GOT_GMM}" >&2; exit 1 ;; \
    esac; \
    case "$GOT_GPU" in \
      "${COMPUTE_RUNTIME_VERSION}"*) ;; \
      *) echo "ERROR: compute-runtime ${COMPUTE_RUNTIME_VERSION} expected, found ${GOT_GPU}" >&2; exit 1 ;; \
    esac; \
    echo "OK: all paired components verified"

# Record what the image actually contains, so build logs and issue bodies can be
# compared against reality rather than against what CI intended to install.
RUN { \
      echo "PAIRED_COMPUTE_RUNTIME=$(dpkg-query -W -f='${Version}' libze-intel-gpu1 2>/dev/null || echo unknown)"; \
      echo "PAIRED_IGC=$(dpkg-query -W -f='${Version}' intel-igc-core-2 2>/dev/null || echo unknown)"; \
      echo "PAIRED_GMMLIB=$(dpkg-query -W -f='${Version}' libigdgmm12 2>/dev/null || echo unknown)"; \
      echo "PAIRED_LIBZE1=$(dpkg-query -W -f='${Version}' libze1 2>/dev/null || echo unknown)"; \
      echo "PAIRED_LIBZE_LOADER=$(readlink -f /usr/lib/x86_64-linux-gnu/libze_loader.so.1 2>/dev/null | xargs -r basename)"; \
    } > /etc/intel-stack-versions; \
    cat /etc/intel-stack-versions

# ---------------------------------------------------------------------------
# Assert exactly ONE oneAPI compiler train is present.
#
# The base image contributes its train; every apt install afterwards is a
# chance to drag in a second one. Two trees mean ambiguous symbol resolution on
# every shared-library lookup, which fails silently at runtime rather than at
# build time -- so fail here instead. See issue #39.
RUN set -eux; \
    # Glob on digits: `compiler/latest` is a symlink to the real version dir and
    # must not be counted as a second train.
    TREES=$(ls -d /opt/intel/oneapi/compiler/[0-9]*/ 2>/dev/null | wc -l); \
    if [ "$TREES" -ne 1 ]; then \
        echo "ERROR: $TREES oneAPI compiler trees present, expected 1:" >&2; \
        ls -d /opt/intel/oneapi/compiler/[0-9]*/ >&2; \
        echo "The base image train (ARG ONEAPI_VERSION) and the installed" >&2; \
        echo "IGC/dnnl train must match. See issue #39." >&2; \
        exit 1; \
    fi; \
    echo "oneAPI compiler tree: $(ls -d /opt/intel/oneapi/compiler/[0-9]*/)"


### Full (conversion + server + cli)

FROM base AS full

COPY --from=build /app/lib/ /app
COPY --from=build /app/full /app

WORKDIR /app

RUN apt-get update && \
    apt-get install -y \
        git \
        python3 \
        python3-pip \
        python3-venv && \
    python3 -m venv /opt/venv && \
    . /opt/venv/bin/activate && \
    pip install --upgrade pip setuptools wheel && \
    pip install -r requirements.txt && \
    apt autoremove -y && \
    apt clean -y && \
    rm -rf /tmp/* /var/tmp/* && \
    find /var/cache/apt/archives /var/lib/apt/lists -not -name lock -type f -delete && \
    find /var/cache -type f -delete

ENV PATH="/opt/venv/bin:$PATH"

ENTRYPOINT ["/app/tools.sh"]

### Light (cli only)
FROM base AS light

COPY --from=build /app/lib/ /app
COPY --from=build /app/full/llama /app/full/llama-cli /app/full/llama-completion /app/

WORKDIR /app

ENTRYPOINT [ "/app/llama-cli" ]

### Server (recommended for B70)
FROM base AS server

ENV LLAMA_ARG_HOST=0.0.0.0

# ---------------------------------------------------------------------------
# DEBUG_FLAG -- why this exists instead of a plain `ENV LLAMA_ARG_VERBOSE`
#
# `-v / --verbose / --log-verbose` is the ONE llama.cpp argument with no
# `.set_env(...)` mapping (common/arg.cpp, the sole `add_opt` in that block that
# omits it). There is therefore NO environment variable upstream will read:
# `ENV LLAMA_ARG_VERBOSE=1` is silently ignored, and `LLAMA_ARG_LOG_VERBOSITY`
# sets a numeric threshold rather than enabling the per-request `print_timing`
# lines that `-v` turns on. So verbosity has to reach the binary as argv.
#
# This wrapper word-splits DEBUG_FLAG into the argument list. Empty (the default)
# contributes NO argument at all -- verified, not assumed:
#     DEBUG_FLAG=""    -> argc excludes it entirely
#     DEBUG_FLAG="-v"  -> -v is inserted before the user's own arguments
# Because it is unquoted, a caller can pass more than one flag if ever needed
# (e.g. DEBUG_FLAG="-v --log-colors off"), which a quoted "$DEBUG_FLAG" could not.
#
# WHY IT MATTERS: without `-v` the server log is ~13 lines and agent-task draft
# acceptance is unrecoverable -- those rates exist ONLY in the server's
# `print_timing` output, since the dsh harness is the client and never sees the
# response-body `timings` block. One B70 run lost three rows permanently this way.
#
# Usage:  -e DEBUG_FLAG=-v
#
# ⚠️ The `--` argument name after the command string is REQUIRED, and is NOT a
# Docker `--` separator. `sh -c 'cmd' name arg1 arg2` sets $0=name and $@=arg1..,
# so `--` is what lands in $0 (a harmless placeholder). Without it, $0 would take
# the caller's first real argument and $@ would silently drop it.
#
# Do NOT add a `--` to the `docker run` command line itself: that `--` is passed
# through as a genuine argument and llama-server then reads it as an option name
# ("error while handling argument \"-c\": stoi"). Verified against the released
# v0.5.0 image -- the container exited 1 with exactly that error.
# ---------------------------------------------------------------------------
ENV DEBUG_FLAG=""

COPY --from=build /app/lib/ /app
COPY --from=build /app/full/llama /app/full/llama-server /app/

# Every oneAPI dependency of the shipped SYCL backend must resolve into the
# single compiler train asserted in the base stage. If it does not, the image
# will look fine here and misbehave at runtime. See issue #39.
RUN set -eux; \
    TREE=$(ls -d /opt/intel/oneapi/compiler/[0-9]*/ | head -1); \
    ldd /app/libggml-sycl.so > /tmp/ldd.txt; \
    grep -q "oneapi/compiler/" /tmp/ldd.txt || { echo "ERROR: libggml-sycl has no oneAPI compiler dependency" >&2; exit 1; }; \
    grep "oneapi/compiler/" /tmp/ldd.txt | grep -v "$TREE" && { \
        echo "ERROR: libggml-sycl resolves outside $TREE:" >&2; \
        grep "oneapi/compiler/" /tmp/ldd.txt >&2; exit 1; }; \
    rm -f /tmp/ldd.txt

WORKDIR /app

# Pin the listening port to 8080 rather than inheriting llama.cpp's compiled-in
# default. Upstream changed that default from 8080 to 9931 (common/common.h,
# PR #30159), and because the vendored subtree now advances automatically that
# change arrives without anyone editing this file. Everything around it still
# assumes 8080: the HEALTHCHECK below, and the deployed port mapping 18080:8080.
# Left unpinned, an image run without an explicit --port would listen on 9931
# while its own healthcheck probed 8080, so the container would report
# unhealthy while serving fine. Upstream's own .devops/intel.Dockerfile pins it
# the same way (ENV LLAMA_ARG_PORT=8080).
ENV LLAMA_ARG_PORT=8080

HEALTHCHECK CMD [ "curl", "-f", "http://localhost:8080/health" ]

ENTRYPOINT [ "/bin/sh", "-c", "exec /app/llama-server $DEBUG_FLAG \"$@\"", "--" ]
