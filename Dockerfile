# ==============================================================================
# Dockerfile: Data Artifex Full QSV Distribution Image
# ==============================================================================
# Builds a comprehensive, static musl release of the QSV data-wrangling toolkit
# with full feature support across both linux/amd64 and linux/arm64:
#   - Polars SQL and vector engine (sqlp, joinp, pivotp, scoresql)
#   - Luau embedded scripting engine (luau)
#   - Format conversions (to: Parquet/XLSX/ODS/SQLite, readstat/writestat: SAS/SPSS/Stata)
#   - Geocoding and spatial conversions (geocode, geoconvert)
#   - Profiling, synthesis, and all streaming operations (78 commands)
#
# Published as: dartfx/qsv:<tag>
# Consumed by:
#   - dartfx/base (COPY --from=dartfx/qsv /usr/local/bin/qsv /usr/local/bin/qsv)
#   - dartfx/n8n         (COPY --from=dartfx/qsv /usr/local/bin/qsv /usr/local/bin/qsv)
#   - Standalone CLI container (docker run --rm -it dartfx/qsv --help)
# ==============================================================================

ARG RUST_VERSION="alpine"
ARG QSV_VERSION="29.0.0"

# --- Stage 1: Build full multi-arch QSV from source ---
FROM rust:${RUST_VERSION} AS builder

ARG TARGETARCH

# Install compilation toolchains and build dependencies BEFORE QSV_VERSION
# so this ~874 MiB layer stays cached across QSV version upgrades
RUN apk add --no-cache \
    musl-dev \
    gcc \
    g++ \
    make \
    cmake \
    git \
    clang-dev \
    llvm-dev \
    pkgconf \
    zlib-dev \
    zstd-dev \
    libstdc++

ARG QSV_VERSION
ENV QSV_VERSION=${QSV_VERSION}

WORKDIR /build

# Clone exact release tag from GitHub
RUN git clone --depth 1 --branch "${QSV_VERSION#v}" https://github.com/dathere/qsv.git /build/qsv

WORKDIR /build/qsv

# Dynamically ensure the Rust compiler satisfies qsv's MSRV specified in Cargo.toml
RUN REQUIRED_MSRV=$(sed -n 's/^[[:space:]]*rust-version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' Cargo.toml) && \
    if [ -n "$REQUIRED_MSRV" ]; then \
        CURRENT_RUST=$(rustc --version | awk '{print $2}' | cut -d'-' -f1); \
        if [ "$(printf '%s\n%s' "$REQUIRED_MSRV" "$CURRENT_RUST" | sort -V | head -n1)" != "$REQUIRED_MSRV" ]; then \
            echo "Compiler (${CURRENT_RUST}) is below required MSRV (${REQUIRED_MSRV}). Updating Rust toolchain to stable via rustup..."; \
            rustup default stable; \
        else \
            echo "Compiler (${CURRENT_RUST}) satisfies required MSRV (${REQUIRED_MSRV})."; \
        fi; \
    fi

# Disable LTO to avoid massive 2,000+ unit thin-LTO cross-crate expansion on Polars
# Link with -lgcc so that aarch64 musl resolves __clear_cache from Luau JIT CodeAllocator
ENV RUSTFLAGS="-C link-arg=-lgcc" \
    CARGO_PROFILE_RELEASE_LTO="off" \
    CARGO_PROFILE_RELEASE_CODEGEN_UNITS="16" \
    CARGO_PROFILE_RELEASE_LUAU_LTO="off" \
    CARGO_PROFILE_RELEASE_LUAU_CODEGEN_UNITS="16"

# Compile full-featured QSV using release-luau profile with architecture-isolated BuildKit cache mounts
RUN --mount=type=cache,id=cargo-registry-${TARGETARCH:-native},target=/usr/local/cargo/registry \
    --mount=type=cache,id=cargo-git-${TARGETARCH:-native},target=/usr/local/cargo/git \
    --mount=type=cache,id=cargo-target-${TARGETARCH:-native},target=/build/qsv/target \
    cargo build --profile release-luau --locked --bin qsv \
    --no-default-features \
    --features feature_capable,apply,fetch,foreach,geocode,get,luau,mcp,polars,profile,readstat,synthesize,to,viz \
    && install -m 0755 target/release-luau/qsv /usr/local/bin/qsv \
    && /usr/local/bin/qsv --version

# --- Stage 2: Minimal Published Image ---
FROM alpine:3.21

LABEL maintainer="Data Artifex <support@dataartifex.org>"
LABEL org.opencontainers.image.authors="Data Artifex <support@dataartifex.org>"
LABEL description="Full-featured, multi-architecture distribution of the QSV tabular data-wrangling toolkit"

RUN apk add --no-cache ca-certificates libstdc++ tzdata

COPY --from=builder /usr/local/bin/qsv /usr/local/bin/qsv
COPY --from=builder /build/qsv/LICENSE-MIT /usr/share/licenses/qsv/LICENSE-MIT
COPY --from=builder /build/qsv/README.md /usr/share/doc/qsv/README.md

# Verify execution on target platform
RUN /usr/local/bin/qsv --version

# Metadata labels placed after build/verify layers so fingerprint updates never invalidate compilation cache
ARG QSV_VERSION="29.0.0"
ARG BUILD_FINGERPRINT="local"
LABEL org.opencontainers.image.version="${QSV_VERSION}"
LABEL org.dartfx.build.fingerprint="${BUILD_FINGERPRINT}"

WORKDIR /data

ENTRYPOINT ["/usr/local/bin/qsv"]
CMD ["--help"]
