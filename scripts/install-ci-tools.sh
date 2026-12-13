#!/bin/bash
# Install only the tools requested by this job. GitHub adds GITHUB_PATH
# entries to subsequent steps; never replace a system or Homebrew install.
set -euo pipefail
: "${RUNNER_TEMP:?}" "${GITHUB_PATH:?}"
[[ $# -gt 0 ]] || { echo "Usage: $0 cmake|xcodegen [...]" >&2; exit 1; }

matches_version() {
  local output
  output=$("$1" --version 2>/dev/null) || return 1
  [[ "${output%%$'\n'*}" == "$2" ]]
}

for tool in "$@"; do
  case "$tool" in
    cmake)
      version=4.4.3
      expected="cmake version $version"
      url="https://github.com/Kitware/CMake/releases/download/v$version/cmake-$version-macos-universal.tar.gz"
      digest=0c5d65251c14cc884bfa16bdbed3c263ce5bffe2e21c0d0d00962cb0610464fa
      bin=CMake.app/Contents/bin
      ;;
    xcodegen)
      version=2.49.1
      expected="Version: $version"
      url="https://github.com/yonaskolb/XcodeGen/releases/download/$version/xcodegen.zip"
      digest=85a9fc411a8d0c1679093b9cd56f6cc4d6b360758eb8a0819cc730e10730f63b
      bin=xcodegen/bin
      ;;
    *) echo "Unknown CI tool: $tool" >&2; exit 1 ;;
  esac
  if matches_version "$tool" "$expected"; then
    echo "Using preinstalled $tool $version: $(command -v "$tool")"
    continue
  fi
  echo "Downloading pinned $tool $version"
  work=$(mktemp -d "$RUNNER_TEMP/mouthpiece-$tool.XXXXXX")
  "$(dirname "$0")/download-ci-asset.sh" "$url" "$work/archive" 90
  printf '%s  %s\n' "$digest" "$work/archive" | shasum -a 256 -c -
  if [[ "$tool" == cmake ]]; then
    tar -xzf "$work/archive" -C "$work" --strip-components=1
  else
    unzip -q "$work/archive" -d "$work"
  fi
  rm -f "$work/archive"
  matches_version "$work/$bin/$tool" "$expected" || { echo "Expected $tool $version" >&2; exit 1; }
  echo "Using verified $tool $version: $work/$bin/$tool"
  printf '%s\n' "$work/$bin" >> "$GITHUB_PATH"
done
