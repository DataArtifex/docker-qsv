#!/usr/bin/env bash
set -euo pipefail

# Default configuration
DEFAULT_REGISTRY="docker.io"  # Docker Hub
DEFAULT_NAMESPACE="dartfx"
IMAGE_NAME="qsv"
LOCAL_IMAGE="dartfx/qsv:latest"
DEFAULT_PLATFORM="linux/amd64,linux/arm64"

# Helper for showing usage
usage() {
  echo "Usage: $0 [options]"
  echo "Options:"
  echo "  -n, --namespace <name>  Docker Hub namespace/username (default: $DEFAULT_NAMESPACE)"
  echo "  -q, --qsv-version <ver> Explicit QSV version to compile (e.g. 27.0.1) (default: auto-detected)"
  echo "  -t, --tag <tag>          Additional custom tag to push"
  echo "  -r, --registry <url>     Target container registry (default: $DEFAULT_REGISTRY)"
  echo "  -p, --platform <plat>    Target platform (e.g. linux/amd64, linux/arm64) (default: $DEFAULT_PLATFORM)"
  echo "  -s, --skip-verification  Skip running verify_image.sh before pushing"
  echo "  --staging                Publish as staging tags ('staging' and '<version>-staging') instead of 'latest'"
  echo "  -f, --rebuild, --force   Force a clean rebuild with --no-cache"
  echo "  -h, --help               Show this help message"
  exit "${1:-1}"
}

# Parse arguments
NAMESPACE="$DEFAULT_NAMESPACE"
CUSTOM_TAG=""
REGISTRY="$DEFAULT_REGISTRY"
SKIP_VERIFICATION=false
REBUILD=false
STAGING=false
PLATFORM="$DEFAULT_PLATFORM"
QSV_VERSION="${QSV_VERSION:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|--namespace)
      NAMESPACE="$2"
      shift 2
      ;;
    -q|--qsv-version)
      QSV_VERSION="${2#v}"
      shift 2
      ;;
    --staging)
      STAGING=true
      shift
      ;;
    -t|--tag)
      CUSTOM_TAG="$2"
      shift 2
      ;;
    -r|--registry)
      REGISTRY="$2"
      shift 2
      ;;
    -p|--platform)
      PLATFORM="$2"
      shift 2
      ;;
    -s|--skip-verification)
      SKIP_VERIFICATION=true
      shift
      ;;
    -f|--rebuild|--force)
      REBUILD=true
      shift
      ;;
    -h|--help)
      usage 0
      ;;
    *)
      echo "Unknown option: $1"
      usage 1
      ;;
  esac
done

# Auto-detect QSV version if not provided
if [ -z "$QSV_VERSION" ]; then
  if command -v qsv >/dev/null 2>&1; then
    QSV_VERSION=$(qsv --version | awk '{print $2}' | cut -d'-' -f1 | sed 's/^v//')
    echo "Auto-detected QSV version from local binary: ${QSV_VERSION}"
  else
    QSV_VERSION=$(curl -fsSL https://api.github.com/repos/dathere/qsv/releases/latest | grep -o '"tag_name": *"[^"]*"' | head -n1 | cut -d'"' -f4 | sed 's/^v//')
    echo "Fetched latest official QSV release from GitHub: ${QSV_VERSION}"
  fi
fi
export EXPECTED_QSV_VERSION="${EXPECTED_QSV_VERSION:-${QSV_VERSION}}"

# Auto-detect minimum Rust version (MSRV) for target QSV version
RUST_VERSION="${RUST_VERSION:-}"
if [ -z "$RUST_VERSION" ]; then
  LOCAL_CARGO_TOML="${HOME}/git-hub/qsv/Cargo.toml"
  if [ -f "$LOCAL_CARGO_TOML" ] && grep -q "version.*=.*\"${QSV_VERSION}\"" "$LOCAL_CARGO_TOML" 2>/dev/null; then
    MSRV=$(sed -n 's/^[[:space:]]*rust-version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$LOCAL_CARGO_TOML" | head -n1)
  else
    MSRV=$(curl -fsSL "https://raw.githubusercontent.com/dathere/qsv/${QSV_VERSION}/Cargo.toml" 2>/dev/null | sed -n 's/^[[:space:]]*rust-version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1 || true)
  fi
  if [ -n "$MSRV" ]; then
    RUST_VERSION="${MSRV}-alpine"
    echo "Auto-detected QSV MSRV from Cargo.toml: Rust ${MSRV} (target base image: rust:${RUST_VERSION})"
  else
    RUST_VERSION="alpine"
  fi
fi

EXTRA_BUILD_ARGS=(--build-arg "QSV_VERSION=${QSV_VERSION}" --build-arg "RUST_VERSION=${RUST_VERSION}")

# Helper: portable SHA-256
calc_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | awk '{print $1}'
  else
    shasum -a 256 | awk '{print $1}'
  fi
}

# Helper: select unified BuildKit builder (shares cache across local --load and multi-arch --push)
select_buildx_builder() {
  if docker info --format '{{.DriverStatus}}' 2>/dev/null | grep -q 'containerd.snapshotter'; then
    BUILDX_BUILDER=$(docker context show 2>/dev/null || echo "default")
  else
    BUILDX_BUILDER="multi-builder"
    if ! docker buildx inspect "$BUILDX_BUILDER" >/dev/null 2>&1; then
      echo "Creating a new buildx builder '${BUILDX_BUILDER}' for multi-platform support..."
      docker buildx create --name "$BUILDX_BUILDER" --use >/dev/null 2>&1 || true
    fi
    docker buildx inspect "$BUILDX_BUILDER" --bootstrap >/dev/null 2>&1 || true
  fi
}

# Helper: verify remote image covers all requested platforms and matches BUILD_FINGERPRINT
can_promote_image() {
  local src_image="$1"
  local expected_fp="$2"
  local platforms_csv="$3"

  if [ -z "$expected_fp" ] || ! command -v jq >/dev/null 2>&1; then
    return 1
  fi

  local inspect_json
  inspect_json=$(docker buildx imagetools inspect "$src_image" --format '{{json .Image}}' 2>/dev/null || true)
  if [ -z "$inspect_json" ]; then
    return 1
  fi

  local plat
  IFS=',' read -ra PLATS <<< "$platforms_csv"
  for plat in "${PLATS[@]}"; do
    local remote_fp
    remote_fp=$(echo "$inspect_json" | jq -r --arg p "$plat" '
      (.[$p].config.Labels["org.dartfx.build.fingerprint"] //
      (if ((.os // "") + "/" + (.architecture // "")) == $p then .config.Labels["org.dartfx.build.fingerprint"] else empty end)) // empty
    ' 2>/dev/null || true)
    if [ "$remote_fp" != "$expected_fp" ]; then
      return 1
    fi
  done
  return 0
}

# Compute deterministic build fingerprint from Dockerfile + QSV_VERSION + RUST_VERSION
DOCKERFILE_SHA=$(calc_sha256 < Dockerfile)
BUILD_FINGERPRINT=$(printf "qsv:%s|rust:%s|dockerfile:%s" "${QSV_VERSION}" "${RUST_VERSION}" "${DOCKERFILE_SHA}" | calc_sha256)
EXTRA_BUILD_ARGS+=(--build-arg "BUILD_FINGERPRINT=${BUILD_FINGERPRINT}")

echo "Targeting QSV Version: ${QSV_VERSION} (Rust base: rust:${RUST_VERSION})"
echo "Build Fingerprint:     ${BUILD_FINGERPRINT:0:16}"

# Determine tags to push
if [ "$STAGING" = true ]; then
  TAGS=("staging" "${QSV_VERSION}-staging")
else
  TAGS=("latest" "${QSV_VERSION}")
fi
if [ -n "$CUSTOM_TAG" ]; then
  TAGS+=("$CUSTOM_TAG")
fi

if [ "$REGISTRY" = "docker.io" ]; then
  REMOTE_PREFIX="${NAMESPACE}/${IMAGE_NAME}"
else
  REMOTE_PREFIX="${REGISTRY}/${NAMESPACE}/${IMAGE_NAME}"
fi

BUILDX_TAGS=()
for tag in "${TAGS[@]}"; do
  BUILDX_TAGS+=("-t" "${REMOTE_PREFIX}:${tag}")
done

# 0. Instant Registry Promotion / Idempotency Check (when not forcing --rebuild/--no-cache)
if [ "$REBUILD" = false ]; then
  PROMOTE_CANDIDATES=()
  if [ "$STAGING" = true ]; then
    PROMOTE_CANDIDATES=("${REMOTE_PREFIX}:${QSV_VERSION}-staging")
  else
    PROMOTE_CANDIDATES=("${REMOTE_PREFIX}:${QSV_VERSION}" "${REMOTE_PREFIX}:${QSV_VERSION}-staging")
  fi

  for candidate in "${PROMOTE_CANDIDATES[@]}"; do
    if can_promote_image "$candidate" "$BUILD_FINGERPRINT" "$PLATFORM"; then
      echo "=== Instant Registry Promotion: ${candidate} matches build fingerprint (${BUILD_FINGERPRINT:0:16}) ==="
      for tag in "${TAGS[@]}"; do
        echo "Target remote tag: ${REMOTE_PREFIX}:${tag}"
      done
      docker buildx imagetools create "${BUILDX_TAGS[@]}" "$candidate"

      if [ "$SKIP_VERIFICATION" = false ]; then
        PRIMARY_TAG="${TAGS[0]}"
        echo "=== Verifying promoted image locally (${REMOTE_PREFIX}:${PRIMARY_TAG}) ==="
        docker pull "${REMOTE_PREFIX}:${PRIMARY_TAG}" >/dev/null
        docker tag "${REMOTE_PREFIX}:${PRIMARY_TAG}" "${LOCAL_IMAGE}"
        if [ -f "./verify_image.sh" ]; then
          ./verify_image.sh "${LOCAL_IMAGE}"
        else
          echo "Warning: verify_image.sh not found. Skipping verification."
        fi
      fi

      echo "=== Successfully promoted all tags (zero recompilation)! ==="
      exit 0
    fi
  done
fi

select_buildx_builder
echo "Using BuildKit builder: ${BUILDX_BUILDER}"

# 1. Build local native image for verification (using the same unified builder to warm cache)
if [ "$SKIP_VERIFICATION" = false ]; then
  LOCAL_BUILD_FLAGS=(--builder "${BUILDX_BUILDER}" --pull --load "${EXTRA_BUILD_ARGS[@]}" -t "${LOCAL_IMAGE}")
  if [ "$REBUILD" = true ]; then
    echo "=== Rebuilding the local image for verification (native host platform, --no-cache) ==="
    LOCAL_BUILD_FLAGS+=(--no-cache)
  else
    echo "=== Ensuring the local image is built for verification (native host platform, cached) ==="
  fi
  docker buildx build "${LOCAL_BUILD_FLAGS[@]}" .

  # 2. Verify image first
  echo "=== Step 1: Verifying the image locally ==="
  if [ -f "./verify_image.sh" ]; then
    ./verify_image.sh "${LOCAL_IMAGE}"
  else
    echo "Warning: verify_image.sh not found. Skipping verification."
  fi
  echo ""
else
  echo "=== Skipping local verification ==="
fi

# 3. Target Registry Information
echo "=== Step 2: Target Registry Information ==="
echo "Preparing to push to registry: ${REGISTRY}/${NAMESPACE}"
echo "Make sure you are logged in to the target registry."
echo "E.g.: docker login ${REGISTRY}"
echo ""

# 4. Build and push multi-platform images using buildx
echo "=== Step 3: Building and pushing multi-platform images ==="
for tag in "${TAGS[@]}"; do
  echo "Target remote tag: ${REMOTE_PREFIX}:${tag}"
done

echo "Building and pushing for platform(s): ${PLATFORM}..."

MULTI_BUILD_FLAGS=(--builder "${BUILDX_BUILDER}" --platform "${PLATFORM}" "${EXTRA_BUILD_ARGS[@]}" --pull "${BUILDX_TAGS[@]}" --push)
if [ "$REBUILD" = true ]; then
  MULTI_BUILD_FLAGS+=(--no-cache)
fi
docker buildx build "${MULTI_BUILD_FLAGS[@]}" .

echo "=== Successfully published all tags! ==="
