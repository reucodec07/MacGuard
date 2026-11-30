#!/bin/bash
set -e

echo "🚀 Starting MacGuard CI Gate..."

# 1. Build
echo "📦 Building project..."
swift build

# 2. Test (full suite — needs macOS)
echo "🧪 Running unit tests..."
swift test --parallel

# 3. Make sure the app bundle can actually be assembled
echo "📦 Assembling MacGuard.app..."
CONFIG=debug APP_DIR=build/ci/MacGuard.app scripts/build_app.sh

echo "✅ CI Gate Passed!"
