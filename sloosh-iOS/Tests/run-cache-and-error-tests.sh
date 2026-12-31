#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
swiftc -parse-as-library -target "$(uname -m)-apple-macosx15.0" \
  sloosh/Sources/Data/Repositories/SlooshDiskCache.swift \
  sloosh/Sources/Data/Network/UserFacingError.swift \
  sloosh/Sources/Data/Network/MoviesApiHostPolicy.swift \
  sloosh/Sources/UI/Shared/PosterShimmerPolicy.swift \
  Tests/SlooshCacheAndErrorTests.swift \
  -o "$test_dir/cache-and-error-tests"
"$test_dir/cache-and-error-tests"

# Authenticated gateway URL and redirect policy; inert request tests only.
swiftc -parse-as-library -target "$(uname -m)-apple-macosx15.0" \
  sloosh/Sources/Data/Network/MoviesApiHostPolicy.swift \
  sloosh/Sources/Data/Network/SlooshRealtimePolicy.swift \
  Tests/AuthenticatedGatewayOriginTests.swift \
  -o "$test_dir/authenticated-gateway-origin-tests"
"$test_dir/authenticated-gateway-origin-tests"
