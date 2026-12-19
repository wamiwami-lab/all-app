use std::fs::File;
use std::io::Read;
use std::path::Path;

use crate::HaasError;

const TARGET_SR: u32 = 16_000;

pub fn read_wav_mono_16k(path: impl AsRef<Path>) -> Result<Vec<f32>, HaasError> {
    let mut bytes = Vec::new();
    File::open(path.as_ref())?.read_to_end(&mut bytes)?;
    decode_wav(&bytes)
}

fn decode_wav(bytes: &[u8]) -> Result<Vec<f32>, HaasError> {
    if bytes.len() < 12 || &bytes[0..4] != b"RIFF" || &bytes[8..12] != b"WAVE" {
        return Err(HaasError::InvalidAudio("Not a valid RIFF/WAVE file".into()));
    }

    let mut audio_format: Option<u16> = None;
    let mut channels: Option<u16> = None;
    let mut sample_rate: Option<u32> = None;
    let mut bits_per_sample: Option<u16> = None;
    let mut data_slice: Option<&[u8]> = None;

    let mut pos = 12usize;
    while pos + 8 <= bytes.len() {
        let chunk_id = &bytes[pos..pos + 4];
        let chunk_size = u32::from_le_bytes(bytes[pos + 4..pos + 8].try_into().unwrap()) as usize;
        pos += 8;
        let payload_end = pos.saturating_add(chunk_size).min(bytes.len());
        let payload = &bytes[pos..payload_end];

        if chunk_id == b"fmt " && payload.len() >= 16 {
            let mut fmt = u16::from_le_bytes([payload[0], payload[1]]);
            let ch = u16::from_le_bytes([payload[2], payload[3]]);
            let sr = u32::from_le_bytes(payload[4..8].try_into().unwrap());
            let bps = u16::from_le_bytes([payload[14], payload[15]]);
            // WAVE_FORMAT_EXTENSIBLE (0xFFFE) stores actual subformat GUID at offset 24..26.
            if fmt == 0xFFFE && payload.len() >= 26 {
                fmt = u16::from_le_bytes([payload[24], payload[25]]);
            }
            audio_format = Some(fmt);
            channels = Some(ch);
            sample_rate = Some(sr);
            bits_per_sample = Some(bps);
        } else if chunk_id == b"data" {
            data_slice = Some(payload);
        }

        pos = payload_end + (chunk_size & 1);
    }

    let fmt =
        audio_format.ok_or_else(|| HaasError::InvalidAudio("Missing WAV fmt chunk".into()))?;
    let ch = channels.unwrap_or(1) as usize;
    let sr = sample_rate.unwrap_or(TARGET_SR);
    let bps = bits_per_sample.unwrap_or(16);
    let data =
        data_slice.ok_or_else(|| HaasError::InvalidAudio("Missing WAV data chunk".into()))?;
    if ch == 0 {
        return Err(HaasError::InvalidAudio("WAV has 0 channels".into()));
    }
    if sr == 0 {
        return Err(HaasError::InvalidAudio("WAV has 0 sample rate".into()));
    }

    let mut mono = match (fmt, bps) {
        (1, 16) => {
            let frame_bytes = 2 * ch;
            let n_frames = data.len() / frame_bytes;
            let mut out = Vec::with_capacity(n_frames);
            for frame in data[..n_frames * frame_bytes].chunks_exact(frame_bytes) {
                let mut sum = 0.0f32;
                for c in 0..ch {
                    let s = i16::from_le_bytes([frame[2 * c], frame[2 * c + 1]]);
                    sum += (s as f32) / 32768.0;
                }
                out.push(sum / (ch as f32));
            }
            out
        }
        (1, 24) => {
            let frame_bytes = 3 * ch;
            let n_frames = data.len() / frame_bytes;
            let mut out = Vec::with_capacity(n_frames);
            for frame in data[..n_frames * frame_bytes].chunks_exact(frame_bytes) {
                let mut sum = 0.0f32;
                for c in 0..ch {
                    let b = &frame[3 * c..3 * c + 3];
                    let raw = ((b[2] as i8 as i32) << 16) | ((b[1] as i32) << 8) | (b[0] as i32);
                    sum += (raw as f32) / 8_388_608.0;
                }
                out.push(sum / (ch as f32));
            }
            out
        }
        (3, 32) => {
            let frame_bytes = 4 * ch;
            let n_frames = data.len() / frame_bytes;
            let mut out = Vec::with_capacity(n_frames);
            for frame in data[..n_frames * frame_bytes].chunks_exact(frame_bytes) {
                let mut sum = 0.0f32;
                for c in 0..ch {
                    let b: [u8; 4] = frame[4 * c..4 * c + 4].try_into().unwrap();
                    sum += f32::from_le_bytes(b);
                }
                out.push(sum / (ch as f32));
            }
            out
        }
        _ => {
            return Err(HaasError::InvalidAudio(format!(
                "Unsupported WAV format={fmt}, bits={bps}"
            )))
        }
    };

    if mono.is_empty() || mono.iter().any(|v| !v.is_finite()) {
        return Err(HaasError::InvalidAudio(
            "Input audio is empty or non-finite".into(),
        ));
    }

    if sr != TARGET_SR {
        mono = resample_linear(&mono, sr, TARGET_SR);
    }
    Ok(mono)
}

fn resample_linear(input: &[f32], src_sr: u32, dst_sr: u32) -> Vec<f32> {
    if input.len() <= 1 {
        return input.to_vec();
    }
    let out_len = ((input.len() as u64) * (dst_sr as u64) / (src_sr as u64)).max(1) as usize;
    let ratio = (src_sr as f64) / (dst_sr as f64);
    let mut out = Vec::with_capacity(out_len);
    for i in 0..out_len {
        let pos = (i as f64) * ratio;
        let idx = (pos.floor() as usize).min(input.len() - 1);
        let frac = (pos - (idx as f64)) as f32;
        let a = input[idx];
        let b = input[(idx + 1).min(input.len() - 1)];
        out.push(a + (b - a) * frac);
    }
    out
}

/// Split waveforms longer than 30 seconds at the quietest 40 ms window in [22s, min(30s, len-1s)].
pub fn segments(mut wave: &[f32]) -> Vec<&[f32]> {
    let mut out = Vec::new();
    while wave.len() > 30 * 16_000 {
        let stop = (30 * 16_000).min(wave.len() - 16_000);
        let start = 22 * 16_000;
        let end_aligned = stop - (stop % 640);
        if end_aligned <= start + 640 {
            out.push(&wave[..stop]);
            wave = &wave[stop..];
            continue;
        }
        let mut best_idx = 0usize;
        let mut best_energy = f32::INFINITY;
        for (idx, win) in wave[start..end_aligned]
            .as_chunks::<640>()
            .0
            .iter()
            .enumerate()
        {
            let e: f32 = win.iter().map(|v| v * v).sum::<f32>() / 640.0;
            if e < best_energy {
                best_energy = e;
                best_idx = idx;
            }
        }
        let cut = start + best_idx * 640 + 320;
        out.push(&wave[..cut]);
        wave = &wave[cut..];
    }
    out.push(wave);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_zero_rate_before_resampling() {
        let mut wav = b"RIFF\x28\0\0\0WAVEfmt \x10\0\0\0\x01\0\x01\0\0\0\0\0\0\x7d\0\0\x02\0\x10\0data\x04\0\0\0\0\0\0\x40".to_vec();
        assert!(matches!(decode_wav(&wav), Err(HaasError::InvalidAudio(_))));
        wav[24..28].copy_from_slice(&TARGET_SR.to_le_bytes());
        assert_eq!(decode_wav(&wav).unwrap(), [0.0, 0.5]);
    }
}
