/* C FFI for the vendored haas-core transcription engine.
 *
 * Implemented by the haas-ffi Rust crate (staticlib libhaas_ffi.a,
 * built for aarch64-apple-ios in CI; see Rust/CI-UPDATE.md).
 * haas-core is vendored from Haas-Voice
 * (github.com/yebisu0529-ship-it/Haas-Voice, commit da19dd1,
 * Apache-2.0). See Rust/README.md for provenance.
 *
 * Contract:
 * - All functions are null-safe; failures return NULL (the free
 *   functions treat NULL as a no-op). Panics never cross the boundary.
 * - A handle must not be used concurrently from multiple threads and
 *   must not be freed while a transcription on it is in flight.
 * - haas_transcribe is blocking and cannot be cancelled.
 */
#ifndef HAAS_FFI_H
#define HAAS_FFI_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Opaque model handle. */
typedef struct HaasHandle HaasHandle;

/* Load the model file at `path` (UTF-8, NUL-terminated).
 * Returns a handle owned by the caller, or NULL on failure.
 * Release with haas_free. */
HaasHandle *haas_load(const char *path);

/* Transcribe `len` samples of 16 kHz mono PCM (float, roughly
 * [-1, 1]). Returns a heap-allocated NUL-terminated UTF-8 transcript
 * (possibly empty), or NULL on failure. Release with
 * haas_free_string. Blocking; not cancellable. */
char *haas_transcribe(HaasHandle *handle, const float *pcm, size_t len);

/* Free a string returned by haas_transcribe. NULL is a no-op. */
void haas_free_string(char *text);

/* Free a handle returned by haas_load. NULL is a no-op. */
void haas_free(HaasHandle *handle);

#ifdef __cplusplus
}
#endif

#endif /* HAAS_FFI_H */
