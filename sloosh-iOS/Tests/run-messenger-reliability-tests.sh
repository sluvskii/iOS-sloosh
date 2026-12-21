#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
swiftc -parse-as-library sloosh/Sources/UI/Messenger/MessengerReliability.swift Tests/MessengerReliabilityTests.swift -o "$tmp/reliability"
"$tmp/reliability"
