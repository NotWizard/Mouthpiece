#!/usr/bin/env python3
"""Exercise the actual packaged runtimes with public pinned models and synthetic speech.

The release verifier performs certificate checks before invoking this script.
No cloud ASR account, microphone, clipboard, or user transcription is accessed.
"""
import argparse
import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import platform
import select
import socket
import struct
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.request
import uuid
import wave

WHISPER_SHA = "be07e048e1e599ad46341c8d2a135645097a538221678b7acdd1b1919c6e1b21"
PARAKEET_SHA = "45894326b0394a80b928be7f80dad937e94275acd0ebbd8de356c95f4d539f9d"
QWEN_REVISION = "5eb144179a02acc5e5ba31e748d22b0cf3e303b0"

# Cache keys and verification must use exactly the same pins.
if sys.argv[1:] == ["--cache-keys"]:
    print(f"shared=smoke-shared-v2-{WHISPER_SHA}-{PARAKEET_SHA}")
    print(f"qwen=smoke-qwen-0.6b-v2-{QWEN_REVISION}")
    sys.exit(0)

parser = argparse.ArgumentParser()
if sys.version_info < (3, 12):
    raise SystemExit("Runtime smoke tests require Python 3.12 or newer for safe archive extraction.")
parser.add_argument("binaries", type=Path)
parser.add_argument("--prefetch", action="store_true", help="Warm verified model caches in the upstream smoke job")
parser.add_argument("--arch", choices=["arm64", "x64", "x86_64"], default=platform.machine())
parser.add_argument("--cache", type=Path, default=Path(os.environ.get("MOUTHPIECE_SMOKE_MODEL_CACHE", ".build/runtime-smoke-models")))
args = parser.parse_args()
binaries = args.binaries.resolve()
cache = args.cache.resolve()
cache.mkdir(parents=True, exist_ok=True)
arch = "x64" if args.arch == "x86_64" else args.arch
sentence = "This is a local speech recognition test. The project name is Mouthpiece."


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def asset(url, name, digest):
    destination = cache / name
    if destination.exists():
        if sha256(destination) != digest:
            raise RuntimeError("Cached fixture model checksum mismatch: " + name)
        print("Verified cached fixture:", name, flush=True)
        return destination
    temporary = destination.with_suffix(destination.suffix + ".partial")
    try:
        print("Downloading fixture:", name, flush=True)
        subprocess.run([str(Path(__file__).with_name("download-ci-asset.sh")), url, str(temporary), "300"], check=True)
        if sha256(temporary) != digest:
            raise RuntimeError("Fixture model checksum mismatch: " + name)
        temporary.replace(destination)
    finally:
        temporary.unlink(missing_ok=True)
    return destination


def free_port():
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        return listener.getsockname()[1]


def request(url, key=None, data=None, headers=None, method=None):
    fields = dict(headers or {})
    if key:
        fields["Authorization"] = "Bearer " + key
    req = urllib.request.Request(url, data=data, headers=fields, method=method)
    try:
        with urllib.request.urlopen(req, timeout=180 if data else 2) as response:
            return response.status, response.read(1024 * 1024)
    except urllib.error.HTTPError as error:
        return error.code, error.read(4096)


@contextlib.contextmanager
def child(command, work, extra_environment=None):
    environment = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": str(work), **(extra_environment or {})}
    with tempfile.TemporaryFile() as log:
        process = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log, env=environment)
        try:
            yield process
        except Exception:
            log.seek(0, io.SEEK_END)
            size = log.tell()
            log.seek(max(0, size - 4000))
            print(log.read().decode(errors="replace"), flush=True)
            raise
        finally:
            if process.poll() is None:
                process.terminate()
            try:
                process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=3)


def ready(process, url, key):
    deadline = time.monotonic() + 180
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise RuntimeError("Runtime exited before readiness: " + str(process.returncode))
        try:
            status, body = request(url, key)
            if status == 200 and isinstance(json.loads(body), dict):
                return
        except (OSError, ValueError):
            pass
        time.sleep(0.2)
    raise RuntimeError("Runtime startup did not finish within 180 seconds")


def transcript(url, key, audio):
    boundary = "MouthpieceSmoke"
    body = (f'--{boundary}\r\nContent-Disposition: form-data; name="file"; filename="fixture.wav"\r\nContent-Type: audio/wav\r\n\r\n'.encode()
            + audio + f'\r\n--{boundary}--\r\n'.encode())
    status, response = request(url, key, body, {"Content-Type": "multipart/form-data; boundary=" + boundary})
    if status != 200:
        raise RuntimeError("Synthetic transcription HTTP status " + str(status))
    text = json.loads(response).get("text", "")
    check_text(text)
    return text


def check_text(text):
    if not all(word in text.lower() for word in ("local", "speech", "test")):
        raise RuntimeError("Runtime failed the synthetic speech fixture: " + repr(text[:200]))


def pipe_line(process, timeout):
    deadline = time.monotonic() + timeout
    data = bytearray()
    while time.monotonic() < deadline:
        readable, _, _ = select.select([process.stdout], [], [], max(0, deadline - time.monotonic()))
        if not readable:
            break
        byte = os.read(process.stdout.fileno(), 1)
        if not byte:
            raise RuntimeError("Private IPC closed unexpectedly")
        if byte == b"\n":
            return json.loads(data)
        data.extend(byte)
        if len(data) > 1024 * 1024:
            raise RuntimeError("Private IPC response exceeded its limit")
    raise RuntimeError("Private IPC timed out")


with tempfile.TemporaryDirectory(prefix="mouthpiece-runtime-smoke-") as temporary:
    work = Path(temporary)
    whisper_model = asset(
        "https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-tiny.bin",
        "ggml-tiny.bin", WHISPER_SHA)
    archive = asset(
        "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8.tar.bz2",
        "parakeet-model.tar.bz2", PARAKEET_SHA)
    if arch == "arm64":
        qwen = binaries / "qwen" / "mlx-qwen3-asr"
        hub = cache / "qwen"
        environment = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": str(work), "HF_HUB_DISABLE_IMPLICIT_TOKEN": "1"}
        subprocess.run([str(qwen), "download", "Qwen/Qwen3-ASR-0.6B", QWEN_REVISION, str(hub)], env=environment, check=True, timeout=1800)
        qwen_model = hub / "models--Qwen--Qwen3-ASR-0.6B" / "snapshots" / QWEN_REVISION
        if not qwen_model.is_dir():
            raise RuntimeError("Missing verified Qwen model snapshot")
    if args.prefetch:
        print("Prepared verified smoke models for", arch)
        sys.exit(0)

    subprocess.run(["/usr/bin/say", "-o", str(work / "speech.aiff"), sentence], check=True, timeout=30)
    subprocess.run(["/usr/bin/afconvert", str(work / "speech.aiff"), str(work / "speech.wav"), "-f", "WAVE", "-d", "LEI16@16000", "-c", "1"], check=True, timeout=30)
    audio = (work / "speech.wav").read_bytes()
    key, port = uuid.uuid4().hex, free_port()
    with child([str(binaries / "whisper" / f"whisper-server-darwin-{arch}"), "--model", str(whisper_model), "--host", "127.0.0.1", "--port", str(port)], work, {"MOUTHPIECE_LOCAL_API_KEY": key}) as process:
        base = f"http://127.0.0.1:{port}"
        ready(process, base + "/health", key)
        assert request(base + "/health")[0] == 401
        assert request(base + "/health", key, headers={"Origin": "https://example.invalid"})[0] == 401
        print("Whisper authenticated speech:", transcript(base + "/inference", key, audio), flush=True)

    with tarfile.open(archive) as bundle:
        bundle.extractall(work / "parakeet", filter="data")
    model = next((work / "parakeet").glob("*/tokens.txt")).parent
    command = [str(binaries / "parakeet" / f"sherpa-onnx-ipc-darwin-{arch}")]
    command += [str(model / name) for name in ("tokens.txt", "encoder.int8.onnx", "decoder.int8.onnx", "joiner.int8.onnx")] + ["4"]
    with child(command, work) as process:
        assert pipe_line(process, 180).get("ready") is True
        with wave.open(io.BytesIO(audio)) as source:
            pcm = source.readframes(source.getnframes())
        process.stdin.write(struct.pack("<I", len(pcm)) + pcm)
        process.stdin.flush()
        text = pipe_line(process, 180).get("text", "")
        check_text(text)
        sockets = subprocess.run(["/usr/sbin/lsof", "-nP", "-a", "-p", str(process.pid), "-i"], capture_output=True)
        assert not sockets.stdout, "Parakeet unexpectedly opened a network descriptor"
        print("Parakeet private IPC speech:", text, flush=True)

    if arch == "arm64":
        key, port = uuid.uuid4().hex, free_port()
        with child([str(qwen), "serve", "--host", "127.0.0.1", "--port", str(port), "--model", str(qwen_model)], work,
                   {"MLX_ASR_API_KEY": key, "HF_HUB_OFFLINE": "1", "HF_HUB_DISABLE_IMPLICIT_TOKEN": "1"}) as process:
            base = f"http://127.0.0.1:{port}"
            ready(process, base + "/v1/models", key)
            assert request(base + "/v1/models")[0] == 401
            assert request(base + "/v1/models", headers={"Origin": "https://example.invalid"})[0] == 401
            for origin in ("https://example.invalid", "null", ""):
                assert request(base + "/v1/models", key, headers={"Origin": origin})[0] == 401
            assert request(base + "/v1/audio/transcriptions", key, data=b"rejected", headers={"Origin": "https://example.invalid"})[0] == 401
            assert request(base + "/v1/audio/transcriptions", headers={"Origin": "https://example.invalid", "Access-Control-Request-Method": "POST"}, method="OPTIONS")[0] == 401
            print("Qwen offline authenticated speech:", transcript(base + "/v1/audio/transcriptions", key, audio), flush=True)
print("PASS: packaged runtime authorization, offline inference, private IPC and synthetic speech.")
