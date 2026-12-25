#!/bin/bash
# Offline fixtures. All generated files and commands stay in a disposable tree.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cd "$WORK"
mkdir -p scripts bin tools xcodegen/bin Native/Binaries/whisper
cp "$ROOT"/scripts/{install-ci-tools.sh,download-ci-asset.sh,smoke-native-runtimes.py,build-native-release.sh} scripts/
export RUNNER_TEMP="$WORK/tools" GITHUB_PATH="$WORK/path" PATH="$WORK/bin:$PATH"
export REQUEST_LOG="$WORK/requests"
: > "$GITHUB_PATH"
: > "$REQUEST_LOG"

expect_failure() {
  if "$@" >failure.log 2>&1; then
    echo "Unexpected success: $*" >&2
    exit 1
  fi
}

cat > bin/curl <<'STUB'
#!/bin/bash
set -eu
while [[ "$1" != --output ]]; do shift; done
echo "$3" >> "$REQUEST_LOG"
case "$MODE" in
  transient) exit 35 ;;
  missing) printf 404; exit 22 ;;
  corrupt) echo corrupt > "$2" ;;
  fixture) cp xcodegen.zip "$2" ;;
  *) exit 1 ;;
esac
STUB
printf '#!/bin/bash\necho "cmake version 4.4.3"\necho "CMake suite"\n' > bin/cmake
printf '#!/bin/bash\necho "Version: 2.49.1"\n' > bin/xcodegen
printf '#!/bin/bash\nexit 0\n' > bin/sleep
chmod +x bin/*
export MODE=corrupt
scripts/install-ci-tools.sh xcodegen cmake
test ! -s "$REQUEST_LOG"

mv bin/xcodegen xcodegen/bin/
printf '#!/bin/bash\necho "Version: 2.49.10"\n' > bin/xcodegen
chmod +x bin/xcodegen
expect_failure scripts/install-ci-tools.sh xcodegen
test "$(wc -l < "$REQUEST_LOG")" -eq 1
test ! -s "$GITHUB_PATH"
export MODE=missing
expect_failure scripts/install-ci-tools.sh xcodegen
test "$(wc -l < "$REQUEST_LOG")" -eq 2
export MODE=transient
expect_failure scripts/install-ci-tools.sh xcodegen
test "$(wc -l < "$REQUEST_LOG")" -eq 5

# A tiny archive exercises real checksum, extraction and version checks.
zip -qr xcodegen.zip xcodegen
digest=$(shasum -a 256 xcodegen.zip | awk '{print $1}')
sed -E "s/digest=[0-9a-f]{64}/digest=$digest/" "$ROOT/scripts/install-ci-tools.sh" > scripts/install-ci-tools.sh
export MODE=fixture
scripts/install-ci-tools.sh xcodegen
test -x "$(cat "$GITHUB_PATH")/xcodegen"

# Model cache keys follow the pins, not the host, branch or release tag.
python3 scripts/smoke-native-runtimes.py --cache-keys > keys
grep -Eq '^shared=smoke-shared-v2-[0-9a-f]{64}-[0-9a-f]{64}$' keys
grep -Eq '^qwen=smoke-qwen-0.6b-v2-[0-9a-f]{40}$' keys
parakeet_sha=$(sed -n 's/^shared=.*-//p' keys)
grep -Fq "\"$parakeet_sha\"" "$ROOT/Native/Sources/Integrations/LocalModels/LocalModelCatalog.swift" || {
  echo "Parakeet smoke model checksum must match the app catalog" >&2
  exit 1
}
mkdir models
cp xcodegen.zip models/ggml-tiny.bin
cp xcodegen.zip models/parakeet-model.tar.bz2
sed -E "s/_SHA = \"[0-9a-f]{64}\"/_SHA = \"$digest\"/" "$ROOT/scripts/smoke-native-runtimes.py" > scripts/smoke-native-runtimes.py
export MODE=corrupt
python3 scripts/smoke-native-runtimes.py Native/Binaries --arch x64 --cache models --prefetch
test ! -e models/qwen
mkdir -p Native/Binaries/qwen
cat > Native/Binaries/qwen/mlx-qwen3-asr <<'STUB'
#!/bin/bash
set -eu
[[ $1 == download && $2 == Qwen/Qwen3-ASR-0.6B && $HF_HUB_DISABLE_IMPLICIT_TOKEN == 1 ]]
mkdir -p "$4/models--Qwen--Qwen3-ASR-0.6B/snapshots/$3"
STUB
chmod +x Native/Binaries/qwen/mlx-qwen3-asr
python3 scripts/smoke-native-runtimes.py Native/Binaries --arch arm64 --cache models --prefetch
revision=$(sed -n 's/^qwen=smoke-qwen-0.6b-v2-//p' keys)
test -d "models/qwen/models--Qwen--Qwen3-ASR-0.6B/snapshots/$revision"
rm models/ggml-tiny.bin
expect_failure python3 scripts/smoke-native-runtimes.py Native/Binaries --arch x64 --cache models --prefetch
grep -q 'Fixture model checksum mismatch' failure.log
test ! -e models/ggml-tiny.bin
test ! -e models/ggml-tiny.bin.partial

# Package-only must reject absent and mismatched runtimes before generation.
cp bin/sleep scripts/validate-release-version.sh
expect_failure scripts/build-native-release.sh --package-only 1.0.0 x64
grep -q 'Missing prepared runtime' failure.log
cp bin/sleep Native/Binaries/whisper/whisper-server-darwin-x64
printf '#!/bin/bash\necho "architecture mismatch: $*" >&2\nexit 1\n' > bin/lipo
chmod +x bin/lipo
expect_failure scripts/build-native-release.sh --package-only 1.0.0 x64
grep -q 'architecture mismatch: .* -verify_arch x86_64' failure.log
echo "PASS: pinned tools, bounded downloads, verified model cache and package prerequisites"
