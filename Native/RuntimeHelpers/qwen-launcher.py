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


def reject_browser_origins():
    from mlx_qwen3_asr import server
    from starlette.responses import JSONResponse

    upstream_create_app = server.create_app

    def create_local_app(config):
        app = upstream_create_app(config)

        @app.middleware("http")
        async def reject_origin(request, call_next):
            if "origin" in request.headers:
                return JSONResponse({"detail": "Browser-origin requests are not supported"}, status_code=401)
            return await call_next(request)

        return app

    # Defense in depth for the local app service, preserving upstream CLI validation.
    server.create_app = create_local_app


if __name__ == "__main__":
    if len(sys.argv) == 5 and sys.argv[1] == "download":
        download_model(*sys.argv[2:])
    else:
        from mlx_qwen3_asr.cli import main

        if len(sys.argv) > 1 and sys.argv[1] == "serve":
            reject_browser_origins()
        main()
