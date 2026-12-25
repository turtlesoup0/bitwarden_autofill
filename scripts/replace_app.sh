#!/bin/bash
# 앱 번들 교체. 새 앱을 완전히 복사한 뒤에만 기존 앱과 바꾸고, 실패하면 기존 앱을 되돌림
# Usage: replace_app.sh <new-app> <target-app>
# 이전 앱 하나를 같은 폴더의 ".<이름>.previous" 로 보관 (.app 이 아니라 Launchpad 에 중복 표시되지 않음)
set -e

NEW_APP="$1"
TARGET_APP="$2"
if [ ! -d "$NEW_APP" ] || [[ "$TARGET_APP" != *.app ]]; then
    echo "Usage: $0 <new-app> <target-app>"
    exit 1
fi

TARGET_DIR="$(dirname "$TARGET_APP")"
NAME="$(basename "$TARGET_APP" .app)"
STAGED="$TARGET_DIR/.$NAME.new"
PREVIOUS="$TARGET_DIR/.$NAME.previous"

mkdir -p "$TARGET_DIR"
rm -rf "$STAGED"
if ! ditto "$NEW_APP" "$STAGED"; then
    rm -rf "$STAGED"
    echo "❌ 새 앱을 복사하지 못했습니다. 기존 앱은 그대로입니다."
    exit 1
fi

if [ -d "$TARGET_APP" ]; then
    rm -rf "$PREVIOUS"
    mv "$TARGET_APP" "$PREVIOUS"
fi
if ! mv "$STAGED" "$TARGET_APP"; then
    [ -d "$PREVIOUS" ] && mv "$PREVIOUS" "$TARGET_APP"
    echo "❌ 앱을 교체하지 못해 기존 앱으로 되돌렸습니다."
    exit 1
fi
