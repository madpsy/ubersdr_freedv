#!/usr/bin/env bash
# build.sh - Build freedv-ka9q from the repo root
# Usage: ./src/integrations/ka9q/build.sh [build_dir]
#
# Applies all required fixes for GCC 13 / hamlib 4.5 on Ubuntu 24.04,
# then configures and builds only the freedv-ka9q target.
#
# The resulting binary will be at:
#   <build_dir>/src/integrations/ka9q/freedv-ka9q
# The required RADE shared library will be at:
#   <build_dir>/rade_build/src/librade.so.0.1

set -euo pipefail

# ---------------------------------------------------------------------------
# Install build dependencies (Debian/Ubuntu only, skipped on other distros)
# ---------------------------------------------------------------------------
if command -v apt-get &>/dev/null; then
    APT_DEPS=(
        build-essential
        cmake
        git
        zip
        autoconf          # required by opus build inside RADE (autoreconf)
        automake          # required by opus build inside RADE
        libtool           # required by opus build inside RADE
        libgtk-3-dev      # required by wxWidgets (GUI) during cmake configure
        libpulse-dev      # PulseAudio audio backend
        libdbus-1-dev     # D-Bus / rtkit real-time threading
        libspeexdsp-dev   # SpeexDSP (optional but avoids static build)
        libsamplerate0-dev # libsamplerate (optional but avoids static build)
    )
    MISSING=()
    for pkg in "${APT_DEPS[@]%%#*}"; do
        pkg="${pkg// /}"  # trim whitespace
        [[ -z "$pkg" ]] && continue
        if ! dpkg -s "$pkg" &>/dev/null 2>&1; then
            MISSING+=("$pkg")
        fi
    done
    if [[ ${#MISSING[@]} -gt 0 ]]; then
        echo "==> Installing missing dependencies: ${MISSING[*]}"
        sudo apt-get install -y "${MISSING[@]}"
    else
        echo "==> All build dependencies already installed."
    fi
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
BUILD_DIR="${1:-${REPO_ROOT}/build_linux}"

echo "==> Repo root:  ${REPO_ROOT}"
echo "==> Build dir:  ${BUILD_DIR}"

# ---------------------------------------------------------------------------
# Fix 1: hamlib rigerror2 version gate (4.5 -> 4.6)
# ---------------------------------------------------------------------------
CMAKELISTS="${REPO_ROOT}/CMakeLists.txt"
if grep -q '"Hamlib 4.5"' "${CMAKELISTS}"; then
    echo "==> Patching CMakeLists.txt: hamlib rigerror2 gate 4.5 -> 4.6"
    sed -i 's/STRLESS "Hamlib 4\.5"/STRLESS "Hamlib 4.6"/g' "${CMAKELISTS}"
fi

# ---------------------------------------------------------------------------
# Fix 2: -Wno-null-pointer-subtraction is Clang-only (GCC 13 rejects it)
# ---------------------------------------------------------------------------
SRC_CMAKELISTS="${REPO_ROOT}/src/CMakeLists.txt"
if grep -q 'Wno-null-pointer-subtraction' "${SRC_CMAKELISTS}" && \
   ! grep -q 'CMAKE_CXX_COMPILER_ID' "${SRC_CMAKELISTS}"; then
    echo "==> Patching src/CMakeLists.txt: making -Wno-null-pointer-subtraction Clang-only"
    sed -i 's/^set(WARNINGS_AS_ERRORS_FLAGS -Wall -Wextra -Werror -Wno-null-pointer-subtraction)/if(CMAKE_CXX_COMPILER_ID MATCHES "Clang")\n    set(WARNINGS_AS_ERRORS_FLAGS -Wall -Wextra -Werror -Wno-null-pointer-subtraction)\nelse()\n    set(WARNINGS_AS_ERRORS_FLAGS -Wall -Wextra -Werror)\nendif()/' "${SRC_CMAKELISTS}"
fi

# ---------------------------------------------------------------------------
# Fix 3: fargan_config.h.in - push/pop PACKAGE_* macros to avoid redefinition
# ---------------------------------------------------------------------------
FARGAN_CONFIG="${REPO_ROOT}/fargan_config.h.in"
if ! grep -q 'push_macro' "${FARGAN_CONFIG}"; then
    echo "==> Patching fargan_config.h.in: adding PACKAGE_* macro guards"
    cat > "${FARGAN_CONFIG}" << 'EOF'
#ifndef FARGAN_CONFIG_H
#define FARGAN_CONFIG_H

// Include Opus config.h to suppress warnings.
// Save and restore any PACKAGE_* macros that may already be defined
// (e.g. from hamlib/config.h) to avoid -Werror=builtin-macro-redefined.
#pragma push_macro("PACKAGE_BUGREPORT")
#pragma push_macro("PACKAGE_NAME")
#pragma push_macro("PACKAGE_STRING")
#pragma push_macro("PACKAGE_TARNAME")
#pragma push_macro("PACKAGE_URL")
#pragma push_macro("PACKAGE_VERSION")
#undef PACKAGE_BUGREPORT
#undef PACKAGE_NAME
#undef PACKAGE_STRING
#undef PACKAGE_TARNAME
#undef PACKAGE_URL
#undef PACKAGE_VERSION

#ifdef __APPLE__
#ifdef __aarch64__
#include "@FARGAN_ARM_CONFIG_H_FILE@"
#else
#include "@FARGAN_X86_CONFIG_H_FILE@"
#endif // __aarch64__
#else
#include "@FARGAN_CONFIG_H_FILE@"
#endif // __APPLE__

#pragma pop_macro("PACKAGE_BUGREPORT")
#pragma pop_macro("PACKAGE_NAME")
#pragma pop_macro("PACKAGE_STRING")
#pragma pop_macro("PACKAGE_TARNAME")
#pragma pop_macro("PACKAGE_URL")
#pragma pop_macro("PACKAGE_VERSION")

#endif // FARGAN_CONFIG_H
EOF
fi

# ---------------------------------------------------------------------------
# Fix 4: suppress #warning-as-error in RADE's nnet.h
# ---------------------------------------------------------------------------
INTEG_CMAKELISTS="${REPO_ROOT}/src/integrations/common/CMakeLists.txt"
if ! grep -q 'Wno-cpp' "${INTEG_CMAKELISTS}"; then
    echo "==> Patching src/integrations/common/CMakeLists.txt: adding -Wno-cpp"
    sed -i 's/target_compile_options(fdv_integ_audio_pipeline PRIVATE \${WARNINGS_AS_ERRORS_FLAGS})/target_compile_options(fdv_integ_audio_pipeline PRIVATE ${WARNINGS_AS_ERRORS_FLAGS} -Wno-cpp -Wno-error=cpp)/' "${INTEG_CMAKELISTS}"
fi

# ---------------------------------------------------------------------------
# Configure
# ---------------------------------------------------------------------------
mkdir -p "${BUILD_DIR}"
echo "==> Configuring..."
cmake -S "${REPO_ROOT}" -B "${BUILD_DIR}" \
    -DUNITTEST=FALSE \
    -DUSE_STATIC_DEPS=TRUE

# ---------------------------------------------------------------------------
# Build
# ---------------------------------------------------------------------------
echo "==> Building freedv-ka9q..."
cmake --build "${BUILD_DIR}" --target freedv-ka9q -- -j"$(nproc)"

BINARY="${BUILD_DIR}/src/integrations/ka9q/freedv-ka9q"
LIBRADE="${BUILD_DIR}/rade_build/src/librade.so.0.1"

# ---------------------------------------------------------------------------
# Package into freedv_<arch>.zip
# ---------------------------------------------------------------------------
ARCH="$(dpkg --print-architecture 2>/dev/null || uname -m)"
VERSION="$(${BINARY} --version 2>&1 | grep -oP '[\d]+\.[\d]+\.[\d]+' | head -1 || echo "unknown")"
ZIP_NAME="freedv_${ARCH}.zip"
ZIP_PATH="${REPO_ROOT}/${ZIP_NAME}"

echo "==> Creating ${ZIP_NAME}..."
STAGING_DIR="$(mktemp -d)"
cp "${BINARY}" "${STAGING_DIR}/freedv-ka9q"
cp "${LIBRADE}" "${STAGING_DIR}/librade.so.0.1"
(cd "${STAGING_DIR}" && zip -j "${ZIP_PATH}" freedv-ka9q librade.so.0.1)
rm -rf "${STAGING_DIR}"

echo ""
echo "==> Build complete!"
echo "    Binary:  ${BINARY}"
echo "    librade: ${LIBRADE}"
echo "    Package: ${ZIP_PATH}"
echo ""
echo "    To deploy to /opt/freedv:"
echo "      unzip -o '${ZIP_PATH}' -d /opt/freedv/"
echo "      # Run with: LD_LIBRARY_PATH=/opt/freedv /opt/freedv/freedv-ka9q ..."
