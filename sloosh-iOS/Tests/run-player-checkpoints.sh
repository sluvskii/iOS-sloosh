#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
echo 'import Foundation' > "$tmp/main.swift"
sed -n '/^enum PlayerCheckpoint:/,/^}/p' sloosh/Sources/App/AppDiagnostics.swift >> "$tmp/main.swift"
cat >> "$tmp/main.swift" <<'SWIFT'
let file = URL(fileURLWithPath: CommandLine.arguments[1])
try Data("123 2808 attachItem\n123 2808 https://example.invalid".utf8).write(to: file)
for event: PlayerCheckpoint in [.dismiss, .background, .launch, .launch, .launch] {
    try PlayerCheckpoint.append(event, build: 2809, to: file)
}
let saved = PlayerCheckpoint.read(file)
precondition(saved.count == 6 && saved.first == "123 2808 attachItem")
precondition(PlayerCheckpoint.read(file) == saved)
for _ in 0..<40 { try PlayerCheckpoint.append(.ready, build: 2809, to: file) }
let capped = PlayerCheckpoint.read(file)
precondition(capped.count == 32 && capped.allSatisfy { $0.hasSuffix(" ready") })
print("PASS legacy import, privacy, dismissal, background, repeated launches and bounded history")
SWIFT
swiftc "$tmp/main.swift" -o "$tmp/player-checkpoints"
"$tmp/player-checkpoints" "$tmp/events"

# Test the independent diagnostic privacy policy on inert fixtures.
swiftc -parse-as-library sloosh/Sources/App/DiagnosticLogPrivacy.swift \
  Tests/DiagnosticLogPrivacyTests.swift -o "$tmp/diagnostic-privacy"
"$tmp/diagnostic-privacy"
