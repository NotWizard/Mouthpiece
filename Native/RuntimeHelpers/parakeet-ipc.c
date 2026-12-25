// Private inherited pipes only. Audio and transcripts never enter a TCP socket.
#include "sherpa-onnx/c-api/c-api.h"
#include <libgen.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
  if (argc == 2 && strcmp(argv[1], "--version") == 0) {
    puts("mouthpiece-parakeet-ipc 1 sherpa-onnx 1.12.23");
    return 0;
  }
  if (argc != 6 && !(argc == 7 && strcmp(argv[6], "--validate") == 0)) return 2;
  // Sherpa loads the encoder from memory. ONNX Runtime resolves external
  // weights relative to this helper's working directory in that case.
  char paths[4][PATH_MAX], model_dir[PATH_MAX];
  for (int i = 0; i < 4; ++i) {
    if (!realpath(argv[i + 1], paths[i])) return 3;
  }
  if (!dirname_r(paths[1], model_dir) || chdir(model_dir) != 0) return 3;
  SherpaOnnxOfflineRecognizerConfig config = {0};
  config.feat_config.sample_rate = 16000;
  config.feat_config.feature_dim = 80;
  config.model_config.tokens = paths[0];
  config.model_config.transducer.encoder = paths[1];
  config.model_config.transducer.decoder = paths[2];
  config.model_config.transducer.joiner = paths[3];
  config.model_config.num_threads = atoi(argv[5]);
  config.model_config.provider = "cpu";
  config.decoding_method = "greedy_search";
  const SherpaOnnxOfflineRecognizer *recognizer = SherpaOnnxCreateOfflineRecognizer(&config);
  if (!recognizer) return 3;
  puts("{\"ready\":true}");
  fflush(stdout);
  if (argc == 7) { SherpaOnnxDestroyOfflineRecognizer(recognizer); return 0; }
  uint32_t length;
  // One frame: little-endian UInt32 byte count, then 16 kHz mono PCM16.
  while (fread(&length, sizeof(length), 1, stdin) == 1) {
    if (length == 0 || length > 16000 * 2 * 60 || length % 2) break;
    int16_t *pcm = malloc(length);
    float *samples = malloc(length / 2 * sizeof(float));
    if (!pcm || !samples) { free(pcm); free(samples); break; }
    if (fread(pcm, 1, length, stdin) != length) { free(pcm); free(samples); break; }
    for (uint32_t i = 0; i < length / 2; ++i) samples[i] = pcm[i] / 32768.0f;
    const SherpaOnnxOfflineStream *stream = SherpaOnnxCreateOfflineStream(recognizer);
    if (!stream) { free(pcm); free(samples); break; }
    SherpaOnnxAcceptWaveformOffline(stream, 16000, samples, length / 2);
    SherpaOnnxDecodeOfflineStream(recognizer, stream);
    const char *json = SherpaOnnxGetOfflineStreamResultAsJson(stream);
    if (json) { puts(json); SherpaOnnxDestroyOfflineStreamResultJson(json); }
    else puts("{\"error\":\"No recognition result\"}");
    fflush(stdout);
    SherpaOnnxDestroyOfflineStream(stream);
    free(pcm);
    free(samples);
  }
  SherpaOnnxDestroyOfflineRecognizer(recognizer);
  return 0;
}
