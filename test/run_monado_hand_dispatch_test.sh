#!/usr/bin/env bash
# Runs monado_hand_dispatch_test.cpp in the XR build image, against the pinned
# Monado source (.build-cache/meteor-xr/monado), with Monado's own math code.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SOURCE="$(cd "$ROOT/.build-cache/meteor-xr/monado" && pwd -P)"
"${NIGHTFALL_CONTAINER_ENGINE:-docker}" run --rm --network none --user "$(id -u):$(id -g)" \
    -v "$SOURCE:/source:ro" -v "$ROOT/test:/tests:ro" nightfall-meteor-xr-build:ubuntu22.04 bash -euo pipefail -c '
mkdir -p /tmp/gen/xrt && printf "#pragma once\n" > /tmp/gen/xrt/xrt_config_have.h
printf "#pragma once\n#define XRT_OS_LINUX\n#define XRT_OS_UNIX\n" > /tmp/gen/xrt/xrt_config_os.h
for name in xrt_config_build xrt_config_drivers xrt_config_vulkan; do printf "#pragma once\n" > /tmp/gen/xrt/$name.h; done
c++ -std=c++17 -O1 -Wall -Wextra -Werror -Wno-missing-field-initializers -Wno-unused-function \
    -I/tmp/gen -I/source/src/xrt/include -I/source/src/xrt/auxiliary -I/tests -I/usr/include/eigen3 \
    /tests/monado_hand_dispatch_test.cpp /source/src/xrt/auxiliary/math/m_base.cpp -o /tmp/hand-test
/tmp/hand-test'
