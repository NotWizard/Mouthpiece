"""Frozen, app-bundled Qwen entry point. No system Python or runtime pip."""
import hashlib
import json
import os
from pathlib import Path
import sys


def download_model(repo, revision, cache):
    from huggingface_hub import HfApi, snapshot_download

    info = HfApi().model_info(repo, revision=revision, files_metadata=True)
    snapshot = Path(snapshot_download(repo_id=repo, revision=revision, cache_dir=cache))
    # Validate every pinned large-file blob, including all weight shards.
    for sibling in info.siblings:
        if sibling.lfs is None:
            continue
        path = snapshot / sibling.rfilename
        digest = hashlib.sha256()
        with path.open("rb") as stream:
            for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(chunk)
        if digest.hexdigest() != sibling.lfs.sha256:
            raise ValueError("Model checksum mismatch: " + sibling.rfilename)
    root = snapshot.parent.parent
    (root / "refs").mkdir(exist_ok=True)
    temporary = root / "refs" / "mouthpiece-pending"
    temporary.write_text(revision)
    os.replace(temporary, root / "refs" / "main")
    print(json.dumps({"downloaded": revision}))


if __name__ == "__main__":
    if len(sys.argv) == 5 and sys.argv[1] == "download":
        download_model(*sys.argv[2:])
    else:
        from mlx_qwen3_asr.cli import main

        main()
