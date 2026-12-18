#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
swiftc -parse-as-library sloosh/Sources/UI/Details/PersonProfilePolicy.swift Tests/PersonProfileTests.swift -o "$temp/person-tests"
"$temp/person-tests"
