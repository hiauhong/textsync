#!/bin/sh
# 离线跑提交策略的轨迹测试：不需要 Xcode 工程、不需要真机、不需要说话。
# 直接编译纯逻辑文件 + 轨迹测试（两者都不依赖 UIKit）。
set -eu

here=$(cd "$(dirname "$0")" && pwd)
policy="$here/../textsync-ios/CommitPolicy.swift"

if [ ! -f "$policy" ]; then
    echo "找不到策略文件：$policy" >&2
    exit 1
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

swiftc -O "$policy" "$here/main.swift" -o "$work/commit-policy-tests"
"$work/commit-policy-tests"
