#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="/Applications/QQ发票下载器.app"
# 用证书指纹而不是名字：钥匙串里有同名证书时按名字签名会报 ambiguous。
SIGN_IDENTITY="${CODE_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk '/Apple Development:/ { print $2; exit }')}"

if [[ -z "$SIGN_IDENTITY" ]]; then
  echo "未找到可用的 Apple Development 签名证书" >&2
  exit 1
fi

"$ROOT/scripts/build_app.sh"

rm -rf "$DEST"
cp -R "$ROOT/.build/QQInvoiceDownloader.app" "$DEST"
codesign --force --deep --sign "$SIGN_IDENTITY" "$DEST"

/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST"
touch "$DEST"
killall Dock >/dev/null 2>&1 || true

echo "$DEST"
