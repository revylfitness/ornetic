#!/bin/zsh
# Quiet build: just diagnostics.
cd "${0:A:h}/.." && swift build "$@" 2>&1 | grep -E "^/.*(error|warning):|Build complete|error: Build" | grep -v "swift-frontend" | sed -E 's/\x1b\[[0-9;]*m//g' | sort -u | head -40
