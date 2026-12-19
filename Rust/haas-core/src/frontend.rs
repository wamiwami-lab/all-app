use std::sync::Arc;

use rayon::prelude::*;
use rustfft::num_complex::Complex;
use rustfft::FftPlanner;

use crate::safetensors::{Int8Matrix, SafetensorsArchive};
use crate::ternary::{dot_f32, int8_linear};
use crate::HaasError;

pub struct Frontend {
    window512: [f32; 512],
    fb: Vec<f32>,      // [128, 257]
    conv0_w: Vec<f32>, // [256, 1, 3, 3]
    conv0_b: Vec<f32>,
    conv2_w: Vec<f32>, // [256, 1, 3, 3]
    conv2_b: Vec<f32>,
    conv3_w: Vec<f32>, // [256, 256]
    conv3_b: Vec<f32>,
    conv5_w: Vec<f32>, // [256, 1, 3, 3]
    conv5_b: Vec<f32>,
    conv6_w: Vec<f32>, // [256, 256]
    conv6_b: Vec<f32>,
    out_w: Int8Matrix, // [1024, 4096]
    out_b: Vec<f32>,   // [1024]
    fft: Arc<dyn rustfft::Fft<f32>>,
}

impl Frontend {
    pub fn load(ar: &SafetensorsArchive) -> Result<Self, HaasError> {
        let (win400, _) = ar.load_bf16_vec("preprocessor.featurizer.window")?;
        if win400.len() != 400 {
            return Err(HaasError::InvalidFormat("Unexpected window length".into()));
        }
        let mut window512 = [0.0f32; 512];
        window512[56..456].copy_from_slice(&win400);

        let (fb, _) = ar.load_bf16_vec("preprocessor.featurizer.fb")?;
        if fb.len() != 128 * 257 {
            return Err(HaasError::InvalidFormat(
                "Unexpected mel filterbank size".into(),
            ));
        }

        let (conv0_w, _) = ar.load_bf16_vec("encoder.pre_encode.conv.0.weight")?;
        let (conv0_b, _) = ar.load_bf16_vec("encoder.pre_encode.conv.0.bias")?;
        let (conv2_w, _) = ar.load_bf16_vec("encoder.pre_encode.conv.2.weight")?;
        let (conv2_b, _) = ar.load_bf16_vec("encoder.pre_encode.conv.2.bias")?;
        let (conv3_w, _) = ar.load_bf16_vec("encoder.pre_encode.conv.3.weight")?;
        let (conv3_b, _) = ar.load_bf16_vec("encoder.pre_encode.conv.3.bias")?;
        let (conv5_w, _) = ar.load_bf16_vec("encoder.pre_encode.conv.5.weight")?;
        let (conv5_b, _) = ar.load_bf16_vec("encoder.pre_encode.conv.5.bias")?;
        let (conv6_w, _) = ar.load_bf16_vec("encoder.pre_encode.conv.6.weight")?;
        let (conv6_b, _) = ar.load_bf16_vec("encoder.pre_encode.conv.6.bias")?;
        let out_w = ar.load_int8_matrix("encoder.pre_encode.out.weight")?;
        let (out_b, _) = ar.load_bf16_vec("encoder.pre_encode.out.bias")?;

        let mut planner = FftPlanner::<f32>::new();
        let fft = planner.plan_fft_forward(512);

        Ok(Self {
            window512,
            fb,
            conv0_w,
            conv0_b,
            conv2_w,
            conv2_b,
            conv3_w,
            conv3_b,
            conv5_w,
            conv5_b,
            conv6_w,
            conv6_b,
            out_w,
            out_b,
            fft,
        })
    }

    pub fn forward(&self, raw_wave: &[f32]) -> (Vec<f32>, usize, usize) {
        let len_orig = raw_wave.len().max(480);
        let mut wave = vec![0.0f32; len_orig];
        let copy_len = raw_wave.len().min(len_orig);
        if copy_len > 0 {
            wave[0] = raw_wave[0];
            for i in 1..copy_len {
                wave[i] = raw_wave[i] - 0.97 * raw_wave[i - 1];
            }
            if copy_len < len_orig {
                wave[copy_len] = -0.97 * raw_wave[copy_len - 1];
            }
        }
        // Zero out any padding beyond original sample count to match masked_fill_.
        wave[raw_wave.len()..].fill(0.0);

        // Center-padded STFT (n_fft=512, hop=160, pad=256 zeros on each side)
        let mut padded = vec![0.0f32; len_orig + 512];
        padded[256..256 + len_orig].copy_from_slice(&wave);
        let n_frames = len_orig / 160 + 1;
        let valid_frames = len_orig / 160;

        let mut mel = vec![0.0f32; 128 * n_frames];
        let mut fft_buf = vec![Complex::new(0.0f32, 0.0f32); 512];
        let mut power = [0.0f32; 257];
        let eps = 2.0f32.powi(-24);

        for f in 0..n_frames {
            let off = f * 160;
            for k in 0..512 {
                fft_buf[k] = Complex::new(padded[off + k] * self.window512[k], 0.0);
            }
            self.fft.process(&mut fft_buf);
            for b in 0..257 {
                let c = fft_buf[b];
                power[b] = c.re * c.re + c.im * c.im;
            }
            for m in 0..128 {
                let fb_row = &self.fb[m * 257..(m + 1) * 257];
                let e = dot_f32(fb_row, &power) + eps;
                mel[m * n_frames + f] = e.ln();
            }
        }

        // Per-channel normalization across valid_frames, padded time to multiple of 16.
        let t_pad = n_frames + (16 - (n_frames % 16)) % 16;
        let mut x0 = vec![0.0f32; t_pad * 128];
        let inv_n = 1.0 / (valid_frames as f32);
        let inv_n_minus_1 = 1.0 / ((valid_frames.saturating_sub(1).max(1)) as f32);

        for m in 0..128 {
            let row = &mel[m * n_frames..m * n_frames + valid_frames];
            let avg: f32 = row.iter().sum::<f32>() * inv_n;
            let var_sum: f32 = row.iter().map(|&v| (v - avg) * (v - avg)).sum();
            let std = (var_sum * inv_n_minus_1).sqrt() + 1e-5;
            let inv_std = 1.0 / std;
            for f in 0..valid_frames {
                x0[f * 128 + m] = (row[f] - avg) * inv_std;
            }
        }

        // conv.0: [1 -> 256], 3x3, stride=2, pad=1, ReLU
        let t1 = t_pad.div_ceil(2);
        let f1 = 64usize;
        let mut x1 = vec![0.0f32; t1 * f1 * 256];
        x1.par_chunks_mut(f1 * 256)
            .enumerate()
            .for_each(|(ot, row_out)| {
                let it_base = (ot * 2) as isize - 1;
                for of in 0..f1 {
                    let if_base = (of * 2) as isize - 1;
                    let dst = &mut row_out[of * 256..(of + 1) * 256];
                    let mut patch = [0.0f32; 9];
                    for kh in 0..3 {
                        let it = it_base + kh as isize;
                        if it >= 0 && (it as usize) < t_pad {
                            let row = &x0[(it as usize) * 128..(it as usize + 1) * 128];
                            for kw in 0..3 {
                                let inf = if_base + kw as isize;
                                if inf >= 0 && (inf as usize) < 128 {
                                    patch[kh * 3 + kw] = row[inf as usize];
                                }
                            }
                        }
                    }
                    for oc in 0..256 {
                        let w = &self.conv0_w[oc * 9..(oc + 1) * 9];
                        let mut sum = self.conv0_b[oc];
                        for k in 0..9 {
                            sum += patch[k] * w[k];
                        }
                        dst[oc] = sum.max(0.0);
                    }
                }
            });

        // conv.2: depthwise [256], 3x3, stride=2, pad=1, no ReLU
        let t2 = t1.div_ceil(2);
        let f2 = 32usize;
        let mut x2 = vec![0.0f32; t2 * f2 * 256];
        depthwise_conv2d_s2(&x1, t1, f1, &self.conv2_w, &self.conv2_b, &mut x2, f2);
        drop(x1);

        // conv.3: 1x1 [256 -> 256], ReLU
        let mut x3 = vec![0.0f32; t2 * f2 * 256];
        pointwise_conv2d_relu(&x2, &self.conv3_w, &self.conv3_b, &mut x3);
        drop(x2);

        // conv.5: depthwise [256], 3x3, stride=2, pad=1, no ReLU
        let t4 = t2.div_ceil(2);
        let f4 = 16usize;
        let mut x4 = vec![0.0f32; t4 * f4 * 256];
        depthwise_conv2d_s2(&x3, t2, f2, &self.conv5_w, &self.conv5_b, &mut x4, f4);
        drop(x3);

        // conv.6: 1x1 [256 -> 256], ReLU
        let mut x5 = vec![0.0f32; t4 * f4 * 256];
        pointwise_conv2d_relu(&x4, &self.conv6_w, &self.conv6_b, &mut x5);
        drop(x4);

        // Reorder [T4, F4=16, C=256] -> [T4, C=256, F4=16] flattened to [T4, 4096]
        let mut flat = vec![0.0f32; t4 * 4096];
        for t in 0..t4 {
            let src_t = &x5[t * f4 * 256..(t + 1) * f4 * 256];
            let dst_t = &mut flat[t * 4096..(t + 1) * 4096];
            for f in 0..f4 {
                let src_f = &src_t[f * 256..(f + 1) * 256];
                for c in 0..256 {
                    dst_t[c * f4 + f] = src_f[c];
                }
            }
        }

        drop(x5);
        let mut features = vec![0.0f32; t4 * 1024];
        int8_linear(&self.out_w, Some(&self.out_b), &flat, t4, &mut features);
        for v in &mut features {
            *v *= 32.0;
        }

        let valid_sub = valid_frames.div_ceil(8);
        (features, t4, valid_sub)
    }
}

fn depthwise_conv2d_s2(
    input: &[f32],
    in_t: usize,
    in_f: usize,
    w: &[f32],
    b: &[f32],
    output: &mut [f32],
    out_f: usize,
) {
    debug_assert_eq!(output.len(), in_t.div_ceil(2) * out_f * 256);
    output
        .par_chunks_mut(out_f * 256)
        .enumerate()
        .for_each(|(ot, row_out)| {
            let it_base = (ot * 2) as isize - 1;
            for of in 0..out_f {
                let if_base = (of * 2) as isize - 1;
                let dst = &mut row_out[of * 256..(of + 1) * 256];
                dst.copy_from_slice(b);
                for kh in 0..3 {
                    let it = it_base + kh as isize;
                    if it < 0 || (it as usize) >= in_t {
                        continue;
                    }
                    for kw in 0..3 {
                        let inf = if_base + kw as isize;
                        if inf < 0 || (inf as usize) >= in_f {
                            continue;
                        }
                        let src = &input[((it as usize) * in_f + (inf as usize)) * 256
                            ..((it as usize) * in_f + (inf as usize) + 1) * 256];
                        let k_off = kh * 3 + kw;
                        for c in 0..256 {
                            dst[c] += src[c] * w[c * 9 + k_off];
                        }
                    }
                }
            }
        });
}

fn pointwise_conv2d_relu(input: &[f32], w: &[f32], b: &[f32], output: &mut [f32]) {
    input
        .par_chunks_exact(256)
        .zip_eq(output.par_chunks_exact_mut(256))
        .for_each(|(src, dst)| {
            for oc in 0..256 {
                let wr = &w[oc * 256..(oc + 1) * 256];
                dst[oc] = (dot_f32(src, wr) + b[oc]).max(0.0);
            }
        });
}
