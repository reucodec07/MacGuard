#!/bin/bash
# Compile + test the *portable* (Foundation-only) part of MacGuard.
#
# The app itself needs macOS (SwiftUI/AppKit), but the parsing / safety / process-running logic is
# deliberately kept in files that only need Foundation. This script copies exactly those files
# into a scratch SwiftPM package and runs their unit tests, so the logic can be verified on Linux
# (e.g. in a container) as well as on a Mac.
#
#   scripts/portable_check.sh            # build + test
#   SWIFT=/path/to/swift scripts/portable_check.sh
set -euo pipefail
shopt -s nullglob

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${TMPDIR:-/tmp}/macguard-portable-check"
SWIFT="${SWIFT:-swift}"

rm -rf "$WORK"
mkdir -p "$WORK/Sources/MacGuard" "$WORK/Tests/MacGuardTests"

# Every file in Sources/MacGuard/Logic is portable by contract, plus these:
PORTABLE_SOURCES=(
  ProcessRunner.swift
  ConcurrentLimiter.swift
  String+Escaping.swift
  SystemDomainStateCache.swift
)
cp "$ROOT"/Sources/MacGuard/Logic/*.swift "$WORK/Sources/MacGuard/"
for f in "${PORTABLE_SOURCES[@]}"; do cp "$ROOT/Sources/MacGuard/$f" "$WORK/Sources/MacGuard/"; done

# Tests that only touch portable code:
PORTABLE_TESTS=(
  ProcessRunnerTests.swift
  StringEscapingTests.swift
  SystemDomainStateCacheTests.swift
)
for f in "$ROOT"/Tests/MacGuardTests/Portable/*.swift; do cp "$f" "$WORK/Tests/MacGuardTests/"; done
for f in "${PORTABLE_TESTS[@]}"; do cp "$ROOT/Tests/MacGuardTests/$f" "$WORK/Tests/MacGuardTests/"; done

cat > "$WORK/Package.swift" <<'PKG'
// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "MacGuardPortable",
    targets: [
        .target(name: "MacGuard", path: "Sources/MacGuard"),
        .testTarget(name: "MacGuardTests", dependencies: ["MacGuard"], path: "Tests/MacGuardTests"),
    ]
)
PKG

cd "$WORK"
"$SWIFT" test "$@"
