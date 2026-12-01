#!/bin/bash
set -euo pipefail

VERSION=$1
ASSETS=${2:-release-assets}
TAG="v$VERSION"
test -d "$ASSETS" || { echo "Release assets directory is missing." >&2; exit 1; }
for architecture in arm64 x64; do
  for filename in "Mouthpiece-$VERSION-$architecture.dmg" "Mouthpiece-$VERSION-$architecture-mac.zip" "appcast-$architecture.xml"; do
    test -s "$ASSETS/$filename" || { echo "Missing required release asset: $filename" >&2; exit 1; }
  done
done
test -s "$ASSETS/latest-mac.yml" || { echo "Missing legacy update feed." >&2; exit 1; }
NOTES="docs/releases/$TAG.md"
TITLE=$(sed -n '1s/^# //p' "$NOTES")
test -n "$TITLE" || { echo "Release notes must start with a title." >&2; exit 1; }
test "$(git rev-parse "$TAG^{commit}")" = "${GITHUB_SHA:-$(git rev-parse HEAD)}" || {
  echo "Tag does not point to the candidate commit." >&2; exit 1;
}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
tail -n +2 "$NOTES" > "$WORK/body.md"
if gh release view "$TAG" --json isDraft,assets > "$WORK/release.json" 2>/dev/null; then
  DRAFT=$(python3 -c 'import json,sys; print(str(json.load(open(sys.argv[1]))["isDraft"]).lower())' "$WORK/release.json")
else
  gh release create "$TAG" --verify-tag --draft --title "$TITLE" --notes-file "$WORK/body.md"
  gh release view "$TAG" --json isDraft,assets > "$WORK/release.json"
  DRAFT=true
fi
python3 - "$WORK/release.json" > "$WORK/names" <<'PY'
import json, sys
for asset in json.load(open(sys.argv[1]))["assets"]:
    print(asset["name"])
PY
for asset in "$ASSETS"/*; do
  test -f "$asset" || continue
  name=$(basename "$asset")
  if grep -Fxq "$name" "$WORK/names"; then
    gh release download "$TAG" --pattern "$name" --dir "$WORK"
    cmp -s "$asset" "$WORK/$name" || {
      echo "Immutable asset differs: $name. Create a higher patch release." >&2; exit 1;
    }
  else
    test "$DRAFT" = true || { echo "Published release is missing $name; refusing to modify it." >&2; exit 1; }
    gh release upload "$TAG" "$asset"
    gh release download "$TAG" --pattern "$name" --dir "$WORK"
    cmp "$asset" "$WORK/$name"
  fi
done
if [ "$DRAFT" = true ]; then
  gh release edit "$TAG" --title "$TITLE" --notes-file "$WORK/body.md" --draft=false --latest
fi
gh release view "$TAG" --json url,isDraft,tagName
