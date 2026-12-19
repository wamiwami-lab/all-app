//! C FFI wrapper around the vendored `haas-core` transcription engine.
//!
//! RingApp (Swift) links this crate as a static library
//! (`libhaas_ffi.a`, built for `aarch64-apple-ios` in CI) and calls the
//! four functions declared in `include/haas.h`:
//!
//! * `haas_load` — load a model file, returns an opaque handle.
//! * `haas_transcribe` — transcribe 16 kHz mono f32 PCM, returns a
//!   heap-allocated UTF-8 C string.
//! * `haas_free_string` — free a string returned by `haas_transcribe`.
//! * `haas_free` — free a handle returned by `haas_load`.
//!
//! Safety contract (mirrored in `include/haas.h`):
//!
//! * Every entry point is null-safe: null/invalid arguments return null
//!   (or do nothing, for the free functions) instead of crashing.
//! * Panics never cross the FFI boundary; they are caught with
//!   `catch_unwind` and reported as null. The workspace release profile
//!   therefore keeps `panic = "unwind"`.
//! * A handle must not be used concurrently from multiple threads, and
//!   must not be freed while a transcription on it is in flight. The
//!   Swift side serializes all calls on one dispatch queue.
//! * `haas_transcribe` is blocking and cannot be cancelled; it runs for
//!   roughly half the audio duration on the measured host (RTF ~2x).

use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_float};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::ptr;

use haas_core::HaasModel;

/// Upper bound on accepted PCM length: one hour of 16 kHz audio.
/// Anything longer is treated as a caller bug, not transcribed.
const MAX_SAMPLES: usize = 16_000 * 3_600;

/// Opaque handle handed to C. Owns the loaded model.
pub struct HaasHandle {
    model: HaasModel,
}

/// Load the model at `path` (UTF-8, NUL-terminated).
///
/// Returns an opaque handle on success, or null on any failure
/// (null/invalid path, unreadable or malformed model file, panic).
/// The caller owns the handle and must release it with `haas_free`.
///
/// # Safety
/// `path`, when non-null, must point to a valid NUL-terminated string
/// that stays alive for the duration of the call.
#[no_mangle]
pub unsafe extern "C" fn haas_load(path: *const c_char) -> *mut HaasHandle {
    if path.is_null() {
        return ptr::null_mut();
    }
    let result = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: caller guarantees a valid NUL-terminated string.
        let path_str = unsafe { CStr::from_ptr(path) }.to_str().ok()?;
        let model = HaasModel::load(path_str).ok()?;
        Some(Box::into_raw(Box::new(HaasHandle { model })))
    }));
    match result {
        Ok(Some(handle)) => handle,
        _ => ptr::null_mut(),
    }
}

/// Transcribe `len` samples of 16 kHz mono PCM (`pcm`, f32 in
/// roughly [-1, 1]) with a handle from `haas_load`.
///
/// Returns a heap-allocated NUL-terminated UTF-8 string with the
/// transcript (possibly empty when nothing was heard), or null on any
/// failure (null handle/buffer, empty or oversized input, non-finite
/// samples, engine error, panic). The caller owns the string and must
/// release it with `haas_free_string`.
///
/// Blocking: runs to completion on the calling thread and cannot be
/// cancelled. Do not call concurrently on the same handle.
///
/// # Safety
/// `handle`, when non-null, must come from `haas_load` and not have
/// been freed. `pcm`, when non-null, must point to `len` readable f32
/// samples that stay alive for the duration of the call.
#[no_mangle]
pub unsafe extern "C" fn haas_transcribe(
    handle: *mut HaasHandle,
    pcm: *const c_float,
    len: usize,
) -> *mut c_char {
    if handle.is_null() || pcm.is_null() || len == 0 || len > MAX_SAMPLES {
        return ptr::null_mut();
    }
    let result = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: caller guarantees a live handle and `len` samples.
        let handle_ref = unsafe { &*handle };
        let samples = unsafe { std::slice::from_raw_parts(pcm, len) };
        let transcript = handle_ref.model.transcribe_pcm16k(samples).ok()?;
        // Transcript text from the tokenizer should never contain NUL;
        // if it somehow does, fail rather than truncate silently.
        CString::new(transcript.text).ok().map(CString::into_raw)
    }));
    match result {
        Ok(Some(text)) => text,
        _ => ptr::null_mut(),
    }
}

/// Free a string returned by `haas_transcribe`. Null is a no-op.
///
/// # Safety
/// `text`, when non-null, must come from `haas_transcribe` and not
/// have been freed already.
#[no_mangle]
pub unsafe extern "C" fn haas_free_string(text: *mut c_char) {
    if text.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: caller guarantees the pointer came from CString::into_raw.
        drop(unsafe { CString::from_raw(text) });
    }));
}

/// Free a handle returned by `haas_load`. Null is a no-op.
///
/// # Safety
/// `handle`, when non-null, must come from `haas_load`, not have been
/// freed already, and have no transcription in flight.
#[no_mangle]
pub unsafe extern "C" fn haas_free(handle: *mut HaasHandle) {
    if handle.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: caller guarantees the pointer came from Box::into_raw.
        drop(unsafe { Box::from_raw(handle) });
    }));
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CString;

    #[test]
    fn null_arguments_are_safe() {
        unsafe {
            assert!(haas_load(ptr::null()).is_null());
            assert!(haas_transcribe(ptr::null_mut(), ptr::null(), 0).is_null());
            let samples = [0.0f32; 16];
            assert!(haas_transcribe(ptr::null_mut(), samples.as_ptr(), 16).is_null());
            haas_free_string(ptr::null_mut());
            haas_free(ptr::null_mut());
        }
    }

    #[test]
    fn missing_model_file_returns_null() {
        let path = CString::new("/nonexistent/haas-ja-ternary.safetensors").unwrap();
        unsafe {
            assert!(haas_load(path.as_ptr()).is_null());
        }
    }

    #[test]
    fn invalid_utf8_path_returns_null() {
        let path = CString::new(vec![0xFFu8, 0xFE]).unwrap();
        unsafe {
            assert!(haas_load(path.as_ptr()).is_null());
        }
    }
}
