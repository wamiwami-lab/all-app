// Kanaria v1.0 on-device inference: Kaldi fbank front-end + ONNX
// Runtime (C API) RNN-T greedy decoding. See ort_kanaria.h.
//
// The fbank is a transliteration of kaldi-native-fbank 1.23 with the
// options the K70 server uses (the same options sherpa-onnx uses for
// this model): sampling 16000, 80 mel bins, frame length 25 ms /
// shift 10 ms, povey window, dither 0.0, snip_edges false,
// remove_dc_offset true, preemphasis 0.97, low freq 20, high freq
// 7600, use log floor FLT_EPSILON, power spectrum.

#include "ort_kanaria.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <onnxruntime/onnxruntime_c_api.h>

#define SAMPLE_RATE 16000
#define FRAME_LENGTH 400   // 25 ms
#define FRAME_SHIFT 160    // 10 ms
#define FFT_SIZE 512
#define NUM_BINS 257       // FFT_SIZE / 2 + 1
#define NUM_MELS 80
#define PREEMPH 0.97f
#define LOG_FLOOR 1.1920928955078125e-07f  // FLT_EPSILON

// ---------------------------------------------------------------- fbank

int ort_kanaria_frame_count(int num_samples) {
  // kaldi-native-fbank with snip_edges=false: the window is centered
  // on multiples of the shift, so the frame count does not depend on
  // the frame length: (num_samples + shift/2) / shift.
  return (num_samples + FRAME_SHIFT / 2) / FRAME_SHIFT;
}

static double mel_scale(double freq) { return 1127.0 * log(1.0 + freq / 700.0); }

// Iterative radix-2 FFT (size must be a power of two), float32.
static void fft_inplace(float* re, float* im, int n) {
  // Bit reversal.
  for (int i = 1, j = 0; i < n; i++) {
    int bit = n >> 1;
    for (; j & bit; bit >>= 1) j ^= bit;
    j ^= bit;
    if (i < j) {
      float t;
      t = re[i]; re[i] = re[j]; re[j] = t;
      t = im[i]; im[i] = im[j]; im[j] = t;
    }
  }
  for (int len = 2; len <= n; len <<= 1) {
    double ang = -2.0 * M_PI / len;
    float wre = (float)cos(ang), wim = (float)sin(ang);
    int half = len >> 1;
    for (int i = 0; i < n; i += len) {
      float cwr = 1.0f, cwi = 0.0f;
      for (int k = 0; k < half; k++) {
        int a = i + k, b = i + k + half;
        float xr = re[b] * cwr - im[b] * cwi;
        float xi = re[b] * cwi + im[b] * cwr;
        re[b] = re[a] - xr;
        im[b] = im[a] - xi;
        re[a] += xr;
        im[a] += xi;
        float nwr = cwr * wre - cwi * wim;
        cwi = cwr * wim + cwi * wre;
        cwr = nwr;
      }
    }
  }
}

int ort_kanaria_fbank(const float* samples, int num_samples,
                      float* out, int frames_capacity) {
  int num_frames = ort_kanaria_frame_count(num_samples);
  if (num_frames > frames_capacity) return -1;
  if (num_samples <= 0) return 0;

  // Mel filterbank: triangular filters in the mel domain over FFT
  // power bins 0..255, matching kaldi-native-fbank MelBanks with
  // htk_mode=false, use_power=true.
  static float mel_bank[NUM_MELS][NUM_BINS];
  static int mel_ready = 0;
  if (!mel_ready) {
    double mel_low = mel_scale(20.0);
    double mel_high = mel_scale(7600.0);
    double mel_delta = (mel_high - mel_low) / (NUM_MELS + 1);
    for (int i = 0; i < NUM_MELS; i++) {
      double left = mel_low + i * mel_delta;
      double center = mel_low + (i + 1) * mel_delta;
      double right = mel_low + (i + 2) * mel_delta;
      for (int b = 0; b < NUM_BINS; b++) {
        double mel = mel_scale(b * (SAMPLE_RATE / 2.0) / (NUM_BINS - 1));
        double w = 0.0;
        if (mel > left && mel <= center) w = (mel - left) / (center - left);
        else if (mel > center && mel < right) w = (right - mel) / (right - center);
        mel_bank[i][b] = (float)w;
      }
    }
    mel_ready = 1;
  }

  // Povey window: (0.5 - 0.5*cos(2*pi*i/(L-1)))^0.85, in double.
  static float window[FRAME_LENGTH];
  static int window_ready = 0;
  if (!window_ready) {
    for (int i = 0; i < FRAME_LENGTH; i++) {
      double a = 2.0 * M_PI * i / (FRAME_LENGTH - 1);
      window[i] = (float)pow(0.5 - 0.5 * cos(a), 0.85);
    }
    window_ready = 1;
  }

  float frame[FRAME_LENGTH];
  float re[FFT_SIZE], im[FFT_SIZE];
  float power[NUM_BINS];
  for (int f = 0; f < num_frames; f++) {
    // Gather with reflection padding (centered window, snip_edges
    // false): frame f starts at sample f*160 - 120.
    int start = f * FRAME_SHIFT - 120;
    for (int i = 0; i < FRAME_LENGTH; i++) {
      int idx = start + i;
      if (idx < 0) idx = -idx - 1;
      else if (idx >= num_samples) idx = 2 * num_samples - 1 - idx;
      frame[i] = samples[idx];
    }
    // DC offset removal.
    double mean = 0.0;
    for (int i = 0; i < FRAME_LENGTH; i++) mean += frame[i];
    mean /= FRAME_LENGTH;
    for (int i = 0; i < FRAME_LENGTH; i++) frame[i] -= (float)mean;
    // Preemphasis, descending so d[i-1] is still the original value.
    for (int i = FRAME_LENGTH - 1; i >= 1; i--) frame[i] -= PREEMPH * frame[i - 1];
    frame[0] *= (1.0f - PREEMPH);
    // Window.
    for (int i = 0; i < FRAME_LENGTH; i++) frame[i] *= window[i];
    // FFT.
    for (int i = 0; i < FFT_SIZE; i++) {
      re[i] = i < FRAME_LENGTH ? frame[i] : 0.0f;
      im[i] = 0.0f;
    }
    fft_inplace(re, im, FFT_SIZE);
    for (int b = 0; b < NUM_BINS; b++) power[b] = re[b] * re[b] + im[b] * im[b];
    // Mel energies + log floor.
    float* dst = out + (size_t)f * NUM_MELS;
    for (int m = 0; m < NUM_MELS; m++) {
      double e = 0.0;
      const float* w = mel_bank[m];
      for (int b = 0; b < NUM_BINS - 1; b++) e += (double)w[b] * power[b];
      dst[m] = logf(e > LOG_FLOOR ? (float)e : LOG_FLOOR);
    }
  }
  return num_frames;
}

// ---------------------------------------------------------------- ORT

struct OrtKanaria {
  const OrtApi* api;
  OrtEnv* env;
  OrtSession* encoder;
  OrtSession* decoder;
  OrtSession* joiner;
  OrtMemoryInfo* mem_info;
};

static int fail_status(const OrtApi* api, OrtStatus* status,
                       char* err, int err_len) {
  if (status == NULL) return 0;
  if (err != NULL && err_len > 0) {
    const char* msg = api->GetErrorMessage(status);
    snprintf(err, (size_t)err_len, "%s", msg != NULL ? msg : "onnxruntime error");
  }
  api->ReleaseStatus(status);
  return -1;
}

static void set_err(char* err, int err_len, const char* msg) {
  if (err != NULL && err_len > 0) snprintf(err, (size_t)err_len, "%s", msg);
}

static OrtSession* load_session(OrtKanaria* k, OrtSessionOptions* opts,
                                const char* dir, const char* name,
                                char* err, int err_len) {
  char path[1024];
  snprintf(path, sizeof(path), "%s/%s", dir, name);
  OrtSession* session = NULL;
  OrtStatus* st = k->api->CreateSession(k->env, path, opts, &session);
  if (st != NULL) {
    // Prefix the failing file for diagnosability.
    char detail[1024];
    const char* msg = k->api->GetErrorMessage(st);
    snprintf(detail, sizeof(detail), "%s: %s", name, msg != NULL ? msg : "?");
    set_err(err, err_len, detail);
    k->api->ReleaseStatus(st);
    return NULL;
  }
  return session;
}

OrtKanaria* ort_kanaria_create(const char* model_dir, int intra_threads,
                                char* err, int err_len) {
  OrtKanaria* k = (OrtKanaria*)calloc(1, sizeof(OrtKanaria));
  if (k == NULL) { set_err(err, err_len, "out of memory"); return NULL; }
  const OrtApiBase* base = OrtGetApiBase();
  k->api = base->GetApi(ORT_API_VERSION);
  const OrtApi* api = k->api;

  OrtStatus* st = api->CreateEnv(ORT_LOGGING_LEVEL_WARNING, "ort_kanaria", &k->env);
  if (fail_status(api, st, err, err_len)) goto fail;

  OrtSessionOptions* opts = NULL;
  st = api->CreateSessionOptions(&opts);
  if (fail_status(api, st, err, err_len)) goto fail;
  st = api->SetIntraOpNumThreads(opts, intra_threads > 0 ? intra_threads : 4);
  if (fail_status(api, st, err, err_len)) { api->ReleaseSessionOptions(opts); goto fail; }
  st = api->SetInterOpNumThreads(opts, 1);
  if (fail_status(api, st, err, err_len)) { api->ReleaseSessionOptions(opts); goto fail; }
  st = api->SetSessionGraphOptimizationLevel(opts, ORT_ENABLE_ALL);
  if (fail_status(api, st, err, err_len)) { api->ReleaseSessionOptions(opts); goto fail; }

  k->encoder = load_session(k, opts, model_dir, "encoder.q8.onnx", err, err_len);
  if (k->encoder == NULL) { api->ReleaseSessionOptions(opts); goto fail; }
  k->decoder = load_session(k, opts, model_dir, "decoder.onnx", err, err_len);
  if (k->decoder == NULL) { api->ReleaseSessionOptions(opts); goto fail; }
  k->joiner = load_session(k, opts, model_dir, "joiner.onnx", err, err_len);
  if (k->joiner == NULL) { api->ReleaseSessionOptions(opts); goto fail; }
  api->ReleaseSessionOptions(opts);

  st = api->CreateCpuMemoryInfo(OrtDeviceAllocator, OrtMemTypeDefault, &k->mem_info);
  if (fail_status(api, st, err, err_len)) goto fail;
  return k;

fail:
  ort_kanaria_destroy(k);
  return NULL;
}

void ort_kanaria_destroy(OrtKanaria* k) {
  if (k == NULL) return;
  const OrtApi* api = k->api;
  if (api != NULL) {
    if (k->mem_info) api->ReleaseMemoryInfo(k->mem_info);
    if (k->joiner) api->ReleaseSession(k->joiner);
    if (k->decoder) api->ReleaseSession(k->decoder);
    if (k->encoder) api->ReleaseSession(k->encoder);
    if (k->env) api->ReleaseEnv(k->env);
  }
  free(k);
}

static OrtValue* tensor_f32(OrtKanaria* k, void* data, size_t bytes,
                            const int64_t* shape, size_t dims,
                            char* err, int err_len) {
  OrtValue* v = NULL;
  OrtStatus* st = k->api->CreateTensorWithDataAsOrtValue(
      k->mem_info, data, bytes, shape, dims,
      ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &v);
  if (fail_status(k->api, st, err, err_len)) return NULL;
  return v;
}

static OrtValue* tensor_i64(OrtKanaria* k, void* data, size_t bytes,
                            const int64_t* shape, size_t dims,
                            char* err, int err_len) {
  OrtValue* v = NULL;
  OrtStatus* st = k->api->CreateTensorWithDataAsOrtValue(
      k->mem_info, data, bytes, shape, dims,
      ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &v);
  if (fail_status(k->api, st, err, err_len)) return NULL;
  return v;
}

static int run(OrtKanaria* k, OrtSession* session,
               const char* const* in_names, OrtValue** inputs, size_t n_in,
               const char* const* out_names, OrtValue** outputs, size_t n_out,
               char* err, int err_len) {
  OrtStatus* st = k->api->Run(session, NULL, in_names,
                              (const OrtValue* const*)inputs, n_in,
                              out_names, n_out, outputs);
  return fail_status(k->api, st, err, err_len);
}

// Runs the decoder once for context [prev, cur]; writes 512 floats.
static int decode_step(OrtKanaria* k, const int64_t context[2],
                       float* dec_out, char* err, int err_len) {
  int64_t ctx[2] = {context[0], context[1]};
  int64_t shape[2] = {1, 2};
  OrtValue* in = tensor_i64(k, ctx, sizeof(ctx), shape, 2, err, err_len);
  if (in == NULL) return -1;
  const char* in_names[1] = {"y"};
  const char* out_names[1] = {"decoder_out"};
  OrtValue* out = NULL;
  int rc = run(k, k->decoder, in_names, &in, 1, out_names, &out, 1, err, err_len);
  k->api->ReleaseValue(in);
  if (rc != 0) return -1;
  void* data = NULL;
  OrtStatus* st = k->api->GetTensorMutableData(out, &data);
  if (fail_status(k->api, st, err, err_len)) { k->api->ReleaseValue(out); return -1; }
  memcpy(dec_out, data, 512 * sizeof(float));
  k->api->ReleaseValue(out);
  return 0;
}

int ort_kanaria_transcribe(OrtKanaria* engine,
                           const float* samples, int num_samples,
                           int32_t* tokens_out, int max_tokens,
                           char* err, int err_len) {
  OrtKanaria* k = engine;
  int frames = ort_kanaria_frame_count(num_samples);
  // Same length validation as the K70 server.
  if (frames < 9 || frames > 6000) {
    set_err(err, err_len, "audio length out of range (0.09-60 s)");
    return -1;
  }
  float* feats = (float*)malloc((size_t)frames * NUM_MELS * sizeof(float));
  if (feats == NULL) { set_err(err, err_len, "out of memory"); return -1; }
  int got = ort_kanaria_fbank(samples, num_samples, feats, frames);
  if (got != frames) { free(feats); set_err(err, err_len, "fbank failed"); return -1; }

  // Encoder.
  int64_t x_shape[3] = {1, frames, NUM_MELS};
  int64_t x_lens[1] = {frames};
  int64_t lens_shape[1] = {1};
  OrtValue* x = tensor_f32(k, feats, (size_t)frames * NUM_MELS * sizeof(float),
                           x_shape, 3, err, err_len);
  OrtValue* xl = NULL;
  if (x != NULL) xl = tensor_i64(k, x_lens, sizeof(x_lens), lens_shape, 1, err, err_len);
  if (x == NULL || xl == NULL) {
    if (x) k->api->ReleaseValue(x);
    if (xl) k->api->ReleaseValue(xl);
    free(feats);
    return -1;
  }
  const char* enc_in_names[2] = {"x", "x_lens"};
  OrtValue* enc_inputs[2] = {x, xl};
  const char* enc_out_names[2] = {"encoder_out", "encoder_out_lens"};
  OrtValue* enc_outputs[2] = {NULL, NULL};
  int rc = run(k, k->encoder, enc_in_names, enc_inputs, 2,
               enc_out_names, enc_outputs, 2, err, err_len);
  k->api->ReleaseValue(x);
  k->api->ReleaseValue(xl);
  free(feats);
  if (rc != 0) return -1;

  void* lens_data = NULL;
  OrtStatus* st = k->api->GetTensorMutableData(enc_outputs[1], &lens_data);
  if (fail_status(k->api, st, err, err_len)) {
    k->api->ReleaseValue(enc_outputs[0]);
    k->api->ReleaseValue(enc_outputs[1]);
    return -1;
  }
  int enc_frames = (int)((int64_t*)lens_data)[0];
  void* enc_data = NULL;
  st = k->api->GetTensorMutableData(enc_outputs[0], &enc_data);
  if (fail_status(k->api, st, err, err_len)) {
    k->api->ReleaseValue(enc_outputs[0]);
    k->api->ReleaseValue(enc_outputs[1]);
    return -1;
  }
  const float* enc = (const float*)enc_data;

  // Greedy RNN-T decode: at most one symbol per encoder frame,
  // exactly like the server's transcribe().
  int result = -1;
  int count = 0;
  float dec_out[512];
  int64_t context[2] = {-1, 0};
  if (decode_step(k, context, dec_out, err, err_len) != 0) goto done;
  {
    int64_t frame_shape[2] = {1, 512};
    for (int t = 0; t < enc_frames; t++) {
      OrtValue* ev = tensor_f32(k, (void*)(enc + (size_t)t * 512),
                                512 * sizeof(float), frame_shape, 2, err, err_len);
      OrtValue* dv = tensor_f32(k, dec_out, 512 * sizeof(float),
                                frame_shape, 2, err, err_len);
      if (ev == NULL || dv == NULL) {
        if (ev) k->api->ReleaseValue(ev);
        if (dv) k->api->ReleaseValue(dv);
        goto done;
      }
      const char* j_in_names[2] = {"encoder_out", "decoder_out"};
      OrtValue* j_inputs[2] = {ev, dv};
      const char* j_out_names[1] = {"logit"};
      OrtValue* logit = NULL;
      rc = run(k, k->joiner, j_in_names, j_inputs, 2, j_out_names, &logit, 1,
               err, err_len);
      k->api->ReleaseValue(ev);
      k->api->ReleaseValue(dv);
      if (rc != 0) { if (logit) k->api->ReleaseValue(logit); goto done; }
      void* logit_data = NULL;
      st = k->api->GetTensorMutableData(logit, &logit_data);
      if (fail_status(k->api, st, err, err_len)) {
        k->api->ReleaseValue(logit);
        goto done;
      }
      const float* logits = (const float*)logit_data;
      int best = 0;
      float best_v = logits[0];
      for (int i = 1; i < 5238; i++) {
        if (logits[i] > best_v) { best_v = logits[i]; best = i; }
      }
      k->api->ReleaseValue(logit);
      if (best != 0) {  // 0 is blank
        if (count >= max_tokens) { result = count; goto done; }
        tokens_out[count++] = best;
        context[0] = context[1];
        context[1] = best;
        if (decode_step(k, context, dec_out, err, err_len) != 0) goto done;
      }
    }
  }
  result = count;

done:
  k->api->ReleaseValue(enc_outputs[0]);
  k->api->ReleaseValue(enc_outputs[1]);
  return result;
}
