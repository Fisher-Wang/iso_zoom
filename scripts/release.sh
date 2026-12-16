#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 ]]; then
  echo "Usage: ./scripts/release.sh <version> [build_number]" >&2
  echo "Example: ./scripts/release.sh 1.0.1" >&2
  exit 1
fi

RAW_VER="$1"
VERSION="${RAW_VER#v}"
TAG="v${VERSION}"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_NUMBER="${2:-$((10 + $(git -C "$ROOT_DIR" rev-list --count HEAD)))}"
TAP_REPO="${TAP_REPO:-Fisher-Wang/homebrew-tap}"
MAIN_REPO="${MAIN_REPO:-Fisher-Wang/iso_zoom}"

echo "==> [1/4] Building and packaging IsoZoom ${VERSION} (build ${BUILD_NUMBER})..."
"$ROOT_DIR/build.sh" --package "--version=${VERSION}" "--build=${BUILD_NUMBER}"

ZIP_PATH="$ROOT_DIR/dist/IsoZoom-${VERSION}-arm64.zip"
SHA256="$(shasum -a 256 "$ZIP_PATH" | awk '{print $1}')"

echo "==> [2/4] Tagging and pushing ${TAG} to ${MAIN_REPO}..."
if ! git -C "$ROOT_DIR" rev-parse "$TAG" >/dev/null 2>&1; then
  git -C "$ROOT_DIR" tag -a "$TAG" -m "Release ${TAG}"
fi
git -C "$ROOT_DIR" push origin main --tags

echo "==> [3/4] Publishing GitHub Release ${TAG}..."
if gh release view "$TAG" --repo "$MAIN_REPO" >/dev/null 2>&1; then
  gh release upload "$TAG" "$ZIP_PATH" "${ZIP_PATH}.sha256" --clobber --repo "$MAIN_REPO"
else
  gh release create "$TAG" "$ZIP_PATH" "${ZIP_PATH}.sha256" \
    --repo "$MAIN_REPO" \
    --title "IsoZoom ${TAG}" \
    --generate-notes
fi

echo "==> [4/4] Updating Homebrew Tap (${TAP_REPO})..."
TMP_TAP="$(mktemp -d)"
trap 'rm -rf "$TMP_TAP"' EXIT
gh repo clone "$TAP_REPO" "$TMP_TAP" -- --depth=1

CASK_FILE="$TMP_TAP/Casks/iso-zoom.rb"
python3 - "$CASK_FILE" "$VERSION" "$SHA256" <<'PY'
import pathlib, re, sys

cask_path = pathlib.Path(sys.argv[1])
version, sha256 = sys.argv[2], sys.argv[3]
text = cask_path.read_text(encoding="utf-8")
text = re.sub(r'version\s+"[^"]+"', f'version "{version}"', text, count=1)
text = re.sub(r'sha256\s+"[^"]+"', f'sha256 "{sha256}"', text, count=1)
cask_path.write_text(text, encoding="utf-8")
PY

git -C "$TMP_TAP" add Casks/iso-zoom.rb
if ! git -C "$TMP_TAP" diff --cached --quiet; then
  git -C "$TMP_TAP" commit -m "iso-zoom ${VERSION}"
  git -C "$TMP_TAP" push origin HEAD
  echo "✅ Updated ${TAP_REPO} to ${VERSION} (sha256: ${SHA256})"
else
  echo "ℹ️ ${TAP_REPO} is already at ${VERSION} (${SHA256})"
fi

echo "🎉 Release complete! Users can now install or upgrade with:"
echo "   brew install --cask Fisher-Wang/tap/iso-zoom"
echo "   brew upgrade --cask iso-zoom"
