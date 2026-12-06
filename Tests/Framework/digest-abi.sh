#!/bin/bash
# Copyright 2026 ALTESSA SOLUTIONS INC.
# SPDX-License-Identifier: MIT
set -euo pipefail

# Clients built against the original actor reference its dispatch thunks and
# method descriptors. Recompiling a SwiftPM test would hide missing exports.
methods=(
  '11handwriting2of10onProgress10Foundation3URLVSgAA0B0V_ys5Int64V_ANtYbctYaKF'
  '17uploadHandwriting10contentsOf5namedAA0bE0V10Foundation3URLV_SSSgtYaKF'
  '4tagsSayAA0B3TagVGyYaKF'
  '9createTag5namedAA0B2IDVSS_tYaKF'
  '9deleteTagyyAA0B2IDVYaKF'
  '9renameTag_2toyAA0B2IDV_SStYaKF'
)

for binary in "${1:?pass SNCloud.xcframework}"/*/SNCloud.framework/SNCloud; do
  archs=$(lipo -archs "$binary")
  for arch in $archs; do
    exports=$(xcrun nm -arch "$arch" -gjU "$binary")
    for method in "${methods[@]}"; do
      for suffix in Tj TjTu Tq; do
        symbol='_$s7SNCloud14SNDigestClientC'"${method}${suffix}"
        if ! grep -Fxq "$symbol" <<< "$exports"; then
          echo "Missing $symbol in $binary ($arch)" >&2
          exit 1
        fi
      done
    done
  done
done
echo "All slices export the 18 handwriting and tag ABI symbols."
