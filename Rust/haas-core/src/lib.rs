pub mod audio;
pub mod decoder;
pub mod encoder;
pub mod frontend;
pub mod safetensors;
pub mod ternary;
pub mod tokenizer;

use std::path::Path;
use std::time::Instant;

use thiserror::Error;

use crate::audio::{read_wav_mono_16k, segments};
use crate::decoder::Decoder;
use crate::encoder::Encoder;
use crate::frontend::Frontend;
use crate::safetensors::SafetensorsArchive;
use crate::tokenizer::SentencePieceDecoder;

#[derive(Debug, Error)]
pub enum HaasError {
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("Invalid model archive: {0}")]
    InvalidFormat(String),
    #[error("Missing tensor: {0}")]
    MissingTensor(String),
    #[error("Invalid audio: {0}")]
    InvalidAudio(String),
}

#[derive(Debug, Clone)]
pub struct TranscribeResult {
    pub text: String,
    pub audio_seconds: f64,
    pub elapsed_ms: f64,
    pub rtf_x: f64,
}

pub struct HaasModel {
    frontend: Frontend,
    encoder: Encoder,
    decoder: Decoder,
    tokenizer: SentencePieceDecoder,
}

impl HaasModel {
    pub fn load(path: impl AsRef<Path>) -> Result<Self, HaasError> {
        let ar = SafetensorsArchive::open(path)?;
        let frontend = Frontend::load(&ar)?;
        let encoder = Encoder::load(&ar)?;
        let decoder = Decoder::load(&ar)?;
        let tokenizer = SentencePieceDecoder::from_model_proto(ar.vocab_bytes()?)?;
        Ok(Self {
            frontend,
            encoder,
            decoder,
            tokenizer,
        })
    }

    pub fn transcribe_pcm16k(&self, wave: &[f32]) -> Result<TranscribeResult, HaasError> {
        if wave.is_empty() || wave.iter().any(|v| !v.is_finite()) {
            return Err(HaasError::InvalidAudio(
                "Input audio is empty or non-finite".into(),
            ));
        }
        let start = Instant::now();
        let mut text = String::new();
        for seg in segments(wave) {
            let (features, t_sub, valid_sub) = self.frontend.forward(seg);
            let enc_out = self.encoder.forward(&features, t_sub, valid_sub);
            let ids = self.decoder.decode(&enc_out, valid_sub);
            text.push_str(&self.tokenizer.decode(&ids));
        }
        let elapsed_ms = start.elapsed().as_secs_f64() * 1000.0;
        let audio_seconds = (wave.len() as f64) / 16_000.0;
        let rtf_x = if elapsed_ms > 0.0 {
            audio_seconds / (elapsed_ms / 1000.0)
        } else {
            0.0
        };
        Ok(TranscribeResult {
            text,
            audio_seconds,
            elapsed_ms,
            rtf_x,
        })
    }

    pub fn transcribe_wav(&self, path: impl AsRef<Path>) -> Result<TranscribeResult, HaasError> {
        let wave = read_wav_mono_16k(path)?;
        self.transcribe_pcm16k(&wave)
    }
}
