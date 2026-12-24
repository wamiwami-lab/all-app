#ifndef ORT_KANARIA_H
#define ORT_KANARIA_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Minimal C API for running the Kanaria v1.0 speech-to-text model
// (Parakeet Inc., RNN-T) on-device with ONNX Runtime, plus the Kaldi
// fbank front-end the model was trained with. Written in C so the
// ONNX Runtime C API is used in its native form; Swift calls these
// three functions only.
//
// The inference mirrors the K70 server implementation
// (~/server/kanaria-stt/server.py): fbank features -> encoder ->
// greedy RNN-T decode with at most one symbol per encoder frame,
// initial decoder context [-1, 0] (blank, sos).

typedef struct OrtKanaria OrtKanaria;

// Creates an engine with the encoder/decoder/joiner sessions loaded
// from model_dir (which must contain encoder.q8.onnx, decoder.onnx,
// joiner.onnx). intra_threads <= 0 selects the default (4).
// Returns NULL on failure and writes a message into err.
OrtKanaria* ort_kanaria_create(const char* model_dir, int intra_threads,
                               char* err, int err_len);
void ort_kanaria_destroy(OrtKanaria* engine);

// Number of fbank frames for num_samples 16 kHz samples:
// (num_samples + 80) / 160. Exposed so callers can size buffers.
int ort_kanaria_frame_count(int num_samples);

// Computes 80-dim Kaldi fbank features (16 kHz, 25 ms window,
// 10 ms shift, povey window, dither 0, preemphasis 0.97,
// mel range 20..7600 Hz, log floor FLT_EPSILON), identical to the
// features the K70 server computes with kaldi-native-fbank.
// out must hold frame_count * 80 floats. Returns the frame count,
// or -1 if frames_capacity is too small.
int ort_kanaria_fbank(const float* samples, int num_samples,
                      float* out, int frames_capacity);

// Full transcription of 16 kHz mono float samples: fbank + encoder
// + greedy decode. Writes token ids into tokens_out (capacity
// max_tokens; one frame yields at most one token, so the frame
// count is a safe capacity). Returns the token count, or -1 on
// error (message in err). Audio must be 0.09..60 s like the server.
int ort_kanaria_transcribe(OrtKanaria* engine,
                           const float* samples, int num_samples,
                           int32_t* tokens_out, int max_tokens,
                           char* err, int err_len);

#ifdef __cplusplus
}
#endif

#endif  // ORT_KANARIA_H
