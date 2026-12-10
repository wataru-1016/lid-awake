#!/bin/zsh
# 自動の判断と読み取りの判定を確かめる。macOS の設定は読みも書きもしない。
set -euo pipefail

cd "$(dirname "$0")"
mkdir -p build
swiftc -swift-version 6 -o build/rules-check Sources/AutoRules.swift Sources/PowerControl.swift Tests/main.swift
./build/rules-check
