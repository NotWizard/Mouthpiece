# Provider and local runtime repair evidence · 2026-12-02

Verified using isolated synthetic fixtures on Apple Silicon; no user's microphone,
clipboard, transcription database, or cloud provider account was used.

## Completed runtime checks

- The actual provider/runtime XCTest bundle passed 70 tests with zero failures. It was compiled against the full production module using the Command Line Tools and run with an isolated environment/data root. Xcode build-tool license acceptance was not needed for this independent XCTest execution.
- `scripts/download-native-binaries.sh arm64` builds all three runtimes and the media adapter. Final bundle dependency verifier checked 40 Mach-O files, including Python `.so` modules. Every non-system dependency resolves inside the bundle and every binary declares a minimum deployment target no higher than macOS 15.0; runtime execution on macOS 15 is a separate release gate. This also caught and fixed MediaRemote/Whisper accidentally inheriting macOS 27.2 as their minimum deployment target.
- Qwen: frozen Python 3.12.13, mlx-qwen3-asr 0.4.4, hash-locked dependencies. A pinned 0.6B snapshot was downloaded and every upstream LFS SHA-256 verified. Offline server returned HTTP 401 without its per-session key, 200 with the key, and transcribed a synthetic English sentence exactly in 0.68 seconds. No user-installed Python or ffmpeg was needed for the app's PCM WAV format.
- Parakeet: the bundled C API helper loaded the hash-pinned model in 2.86 seconds, accepted framed PCM over inherited pipes and returned valid JSON. `lsof -a -p CHILD -i` found no network descriptors. Synthetic speech matched the sentence, with lower-case “mouthpiece”.
- Whisper: a real copied binary initially failed to launch because CMake embedded temporary build-directory rpaths. Build now uses `@loader_path`; the relocated binary loaded Tiny and transcribed the synthetic sentence in 0.57 seconds. Bearer authorization is mandatory and browser Origin requests are rejected. The upstream error handler was patched to preserve HTTP 401.
- `scripts/smoke-native-runtimes.py` exercises the same three speech paths against the packaged runtime directory, verifies authorization and private IPC, and passed locally. The DMG verifier invokes it after certificate verification. Public pinned model downloads may be reused through `MOUTHPIECE_SMOKE_MODEL_CACHE`.
- A hardened ad-hoc Whisper copy reproduced dyld's “different Team IDs” failure; giving only the executable `disable-library-validation` restored loading. The release signer grants that entitlement only to the three model helpers. Child environments allow only necessary paths/locale/configuration; unrelated API credentials, DYLD and Python injection variables are not inherited.
- The complete 40-file runtime copy was subsequently hardened/ad-hoc signed, with only those three helper entitlements, and the complete packaged smoke passed again. This demonstrates the entitlement requirement and compatible inference behavior; it is not a substitute for the stable release-certificate check.

These timings are single synthetic observations, not latency benchmarks or evidence
that a user's live microphone workflow has passed. Intel binary packaging and
signed Release app launch are delegated to the release matrix.

## Implemented contracts

- Incomplete realtime finalization throws instead of returning partial text. Soniox ends with an empty **text** frame and waits for `finished`; utterance `<fin>` is not stream completion. Deepgram requires final metadata or a normal protocol closure after CloseStream.
- AssemblyAI merges by `turn_order`, keeping real repeated utterances and replacing only formatting updates for the same turn.
- Bounded personal vocabulary reaches supported provider fields. AssemblyAI batch maps realtime models to the current `assemblyai-stt-3-7` batch model plus Universal-2 language fallback; explicit custom model values remain intact.
- LLM system instructions and transcript data occupy separate roles. Anthropic/Gemini truncation is rejected; SSE events and HTTP bodies have byte budgets. Replacement rules inspect the original text once, with ASCII word boundaries.
- Error bodies are not displayed; only stable status categories are exposed. Runtime diagnostic output is bounded in memory and is not silently written to disk.
- FunASR vocabulary synchronization is off the recording critical path and uses only an installation-owned resource ID. Remote transcription/file cleanup retains only IDs and account fingerprints for retries; active jobs cannot be deleted by a concurrent retry.
- Local operations retain process ownership across suspension, invalidate stale startup, release other engines and idle servers, and verify actual signatures/real paths in Release. Process reaping checks executable and process start identity. Qwen inference uses a pinned offline snapshot.
- Download progress reports actual native URLSession byte progress. Cancellation waits for saved resume data; later attempts resume from that offset. A slow loopback HTTP fixture verified resumption from byte 524288 and exact final 8 MiB contents, plus corrupt resume-state restart. Whisper/Parakeet blobs have pinned SHA-256 checks; Parakeet has safe archive validation, a loading probe and atomic replacement. Qwen validates every weight shard and tokenizer assets.

## Primary contracts checked

- [Soniox WebSocket termination](https://docs.soniox.com/api-reference/stt/websocket-api)
- [Deepgram closure semantics](https://developers.deepgram.com/docs/stt-troubleshooting-websocket-data-and-net-errors)
- [AssemblyAI batch models](https://www.assemblyai.com/docs/pre-recorded-audio/select-the-speech-model)
- [AssemblyAI streaming models](https://www.assemblyai.com/docs/streaming/select-the-speech-model)
- [OpenAI context fields](https://developers.openai.com/api/docs/guides/speech-to-text)
- [Volcengine context](https://docs.volcengine.com/docs/doubao-voice/hot-words-and-context?lang=zh)
- [Pinned sherpa C API](https://github.com/k2-fsa/sherpa-onnx/blob/v1.12.23/sherpa-onnx/c-api/c-api.h)
- [Qwen runtime package](https://pypi.org/project/mlx-qwen3-asr/0.4.4/)

## Remaining acceptance boundaries

Real provider-account calls were intentionally replaced by protocol fixtures.
Recognition quality improvement, Chinese speech, long-recording acoustic seams,
multi-device FunASR convergence and memory p95 remain empirical checks. Native
download resume was tested against a controlled Range server; real CDN outage and
expired redirect behavior still need operational observation. Qwen's Hub cache
can resume partial files. Qwen aggregate byte progress remains indeterminate.
Legacy process records without a start identity are not signalled automatically,
because killing a reused PID would be unsafe. The code never treats these gaps
as proof that accuracy or all end-user workflows have passed.

The macOS-15-compatible MLX lock is 0.29.3. It predates the upstream headless
GPU detection fixes and the Qwen package does not choose a CPU fallback.
Standard hosted macOS VM Metal availability must be established by the actual
candidate job. The [newer MLX 0.31.2 macOS wheels](https://pypi.org/project/mlx/0.31.2/)
require macOS 26, so upgrading the dependency without a compatible build would
silently break the promised minimum OS. A failed no-GPU candidate job must remain
a release blocker until a real supported hardware or CPU-backend verification
path is provided; skipping inference does not establish Qwen availability.
