#!/bin/bash
set -euo pipefail
# PyInstaller starts Python children without inheriting the parent's -I flag.
for BUILD_PYTHON_ENV in "${!PYTHON@}"; do unset "$BUILD_PYTHON_ENV"; done
ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUTPUT=${1:-"$ROOT/Native/Binaries/qwen"}
PYTHON=${QWEN_BUILD_PYTHON:-python3.12}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
"$PYTHON" -I -c 'import platform,sys; from pathlib import Path; assert sys.version_info[:3] == (3,12,16) and platform.machine() == "arm64", "Qwen packaging requires arm64 Python 3.12.16"; assert (Path(sys.base_prefix) / "licenses/python-build-standalone/SOURCE.txt").is_file(), "Install the pinned interpreter with scripts/install-build-python.sh"'
"$PYTHON" -I -m venv "$WORK/venv"
"$WORK/venv/bin/python" -I -m pip --isolated install --disable-pip-version-check --no-cache-dir --require-hashes -r "$ROOT/Native/RuntimeHelpers/qwen-requirements.lock"
"$WORK/venv/bin/python" -I "$ROOT/scripts/verify-qwen-http.py"
export PYINSTALLER_CONFIG_DIR="$WORK/pyinstaller-cache"
"$WORK/venv/bin/python" -I -m PyInstaller --noconfirm --clean --onedir \
  --name mlx-qwen3-asr --distpath "$WORK/dist" --workpath "$WORK/build" --specpath "$WORK" \
  --collect-all mlx --collect-all mlx_qwen3_asr --collect-all uvicorn \
  --collect-all huggingface_hub --collect-all numpy --copy-metadata mlx-qwen3-asr \
  "$ROOT/Native/RuntimeHelpers/qwen-launcher.py"
"$WORK/venv/bin/python" -I - "$WORK/dist/mlx-qwen3-asr" <<'PY'
import importlib.metadata as metadata
from pathlib import Path
import shutil, sys, sysconfig
output = Path(sys.argv[1]) / "licenses"
output.mkdir()
notices = ["Qwen runtime: pinned dependencies and their upstream license files.\n"]
shutil.copy2(Path(sysconfig.get_path("stdlib")) / "LICENSE.txt", output / "CPython-3.12.16-LICENSE.txt")
shutil.copytree(Path(sys.base_prefix) / "licenses/python-build-standalone", output / "python-build-standalone")
notices.append("CPython 3.12.16: Python Software Foundation License (see CPython-3.12.16-LICENSE.txt)\n")
notices.append("python-build-standalone 20261201: native-library license inventory and pinned sources in python-build-standalone/\n")
for dist in sorted(metadata.distributions(), key=lambda item: item.metadata["Name"].lower()):
    name = dist.metadata["Name"]
    notices.append(f"{name} {dist.version}: {dist.metadata.get('License-Expression') or dist.metadata.get('License') or 'See packaged license files'}\n")
    for relative in dist.files or []:
        if any(part.lower().startswith(('license', 'copying', 'notice')) for part in relative.parts):
            source = Path(dist.locate_file(relative))
            if source.is_file():
                destination = output / name / relative
                destination.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(source, destination)
(output / "THIRD_PARTY_NOTICES.txt").write_text("\n".join(notices))
PY
"$WORK/dist/mlx-qwen3-asr/mlx-qwen3-asr" --help >/dev/null
"$WORK/dist/mlx-qwen3-asr/mlx-qwen3-asr" serve --help >/dev/null
mkdir -p "$(dirname "$OUTPUT")"
rm -rf "$OUTPUT"
mv "$WORK/dist/mlx-qwen3-asr" "$OUTPUT"
echo "Packaged pinned Qwen runtime: $OUTPUT"
