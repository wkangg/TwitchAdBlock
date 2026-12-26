#!/bin/sh
# Builds the playlist tests against the tweak's own sources and runs them. Needs macOS and Xcode's clang
set -e
cd "$(dirname "$0")/.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
clang -fobjc-arc -Wall -g -fsanitize=address,undefined -Isrc -framework Foundation \
  tests/main.m src/AdBlock/TWAdBlockPlaylist.m src/AdBlock/TWAdBlockBackups.m src/Log/TWAdBlockLog.m \
  -o "$out/tests"
"$out/tests"
