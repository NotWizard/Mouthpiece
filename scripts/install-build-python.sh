#!/bin/bash
# Fixed, isolated build interpreter; no Homebrew, pyenv, or system Python changes.
set -euo pipefail
if [[ $# -lt 1 || $# -gt 2 ]]; then
  echo "Usage: $0 PREFIX [arm64|x64|x86_64]" >&2
  exit 1
fi
PREFIX=$1
ARCH=${2:-$(uname -m)}
case "$ARCH" in
  arm64)
    TARGET=aarch64
    SHA256=36a3944fac60849b70a557f7b3ae6bbe71ffd8776a903b836e9517067de83f65
    ;;
  x64|x86_64)
    ARCH=x86_64
    TARGET=x86_64
    SHA256=67787e702e1deee0e5b718668371b122ae3df669298890c47a5a1b03874b1607
    ;;
  *) echo "Unsupported build Python architecture: $ARCH" >&2; exit 1 ;;
esac
# Digests from the immutable upstream release's GitHub asset metadata.
RELEASE=20261201
COMMIT=f629dd15aab2fc16cfaf0ac089b620702e08d379
URL="https://github.com/astral-sh/python-build-standalone/releases/download/$RELEASE/cpython-3.12.16%2B$RELEASE-$TARGET-apple-darwin-install_only_stripped.tar.gz"
SOURCE_URL="https://codeload.github.com/astral-sh/python-build-standalone/tar.gz/$COMMIT"
SOURCE_SHA256=dc643a45ece505079eed54dcb805ec6c7e23e41f3a1a7dd11595b12cdf9f75d7
verify_python() {
  env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin "$1/bin/python3.12" -I - "$ARCH" <<'PY'
import platform, sys
assert sys.version_info[:3] == (3, 12, 16), "Expected Python 3.12.16"
assert platform.machine() == sys.argv[1], "Build Python architecture mismatch"
PY
}
mkdir -p "$(dirname "$PREFIX")"
PREFIX="$(cd "$(dirname "$PREFIX")" && pwd)/$(basename "$PREFIX")"
if [[ -e "$PREFIX" || -L "$PREFIX" ]]; then
  RECORD="$PREFIX/licenses/python-build-standalone/SOURCE.txt"
  if [[ ! -L "$PREFIX" && -f "$RECORD" ]] && \
    grep -Fxq "SHA256: $SHA256" "$RECORD" && \
    grep -Fxq "Source SHA256: $SOURCE_SHA256" "$RECORD" && verify_python "$PREFIX"; then
    printf '%s\n' "$PREFIX/bin/python3.12"
    exit 0
  fi
  echo "Refusing to replace an existing or unrecognized Python prefix: $PREFIX" >&2
  exit 1
fi
WORK=$(mktemp -d "$(dirname "$PREFIX")/.build-python.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
download() {
  curl --disable --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
    --connect-timeout 20 --max-time 300 --retry 2 --retry-max-time 600 \
    --output "$2" "$1"
  printf '%s  %s\n' "$3" "$2" | shasum -a 256 -c - >&2
}
download "$URL" "$WORK/python.tar.gz" "$SHA256"
download "$SOURCE_URL" "$WORK/source.tar.gz" "$SOURCE_SHA256"
mkdir "$WORK/python" "$WORK/source"
tar -xzf "$WORK/python.tar.gz" -C "$WORK/python" --strip-components=1
tar -xzf "$WORK/source.tar.gz" -C "$WORK/source" --strip-components=1

# install_only archives omit the upstream native-library license inventory.
LICENSES="$WORK/python/licenses/python-build-standalone"
mkdir -p "$LICENSES"
cp "$WORK/source/LICENSE" "$WORK/source"/LICENSE.*.txt "$LICENSES/"
printf 'CPython 3.12.16; python-build-standalone %s\nBinary: %s\nSHA256: %s\nSource: %s\nSource SHA256: %s\nLicense files are the upstream inventory; not every component is bundled.\n' \
  "$RELEASE" "$URL" "$SHA256" "$SOURCE_URL" "$SOURCE_SHA256" > "$LICENSES/SOURCE.txt"
verify_python "$WORK/python"
mv "$WORK/python" "$PREFIX"
printf '%s\n' "$PREFIX/bin/python3.12"
