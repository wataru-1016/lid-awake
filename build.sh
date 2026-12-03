#!/bin/zsh
# LidAwake.app をこのフォルダの build/ に作る。
set -euo pipefail

cd "$(dirname "$0")"
APP="build/LidAwake.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp Info.plist "$APP/Contents/Info.plist"
swiftc -O -swift-version 6 -o "$APP/Contents/MacOS/LidAwake" Sources/*.swift
codesign --force --sign - "$APP"
echo "作成しました: $PWD/$APP"
