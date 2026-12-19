use std::sync::Arc;

use memmap2::Mmap;
use rayon::prelude::*;

use crate::safetensors::{PackedTernaryRef, SafetensorsArchive};
use crate::ternary::{dot_f32, f32_linear, ternary_linear_into};
use crate::HaasError;

const D_MODEL: usize = 1024;
const HEADS: usize = 8;
const D_HEAD: usize = 128;
const NUM_LAYERS: usize = 24;

struct EncoderLayer {
    norm_ff1_w: Vec<f32>,
    norm_ff1_b: Vec<f32>,
    ff1_l1: PackedTernaryRef,
    ff1_l2: PackedTernaryRef,

    norm_attn_w: Vec<f32>,
    norm_attn_b: Vec<f32>,
    attn_q: PackedTernaryRef,
    attn_k: PackedTernaryRef,
    attn_v: PackedTernaryRef,
    attn_out: PackedTernaryRef,
    attn_pos: PackedTernaryRef,
    pos_bias_u: Vec<f32>,
    pos_bias_v: Vec<f32>,

    norm_conv_w: Vec<f32>,
    norm_conv_b: Vec<f32>,
    conv_pw1: PackedTernaryRef,
    conv_dw_t: Vec<f32>, // [9, 1024] transposed for SIMD channel sweep
    conv_bn_scale: Vec<f32>,
    conv_bn_bias: Vec<f32>,
    conv_pw2: PackedTernaryRef,

    norm_ff2_w: Vec<f32>,
    norm_ff2_b: Vec<f32>,
    ff2_l1: PackedTernaryRef,
    ff2_l2: PackedTernaryRef,

    norm_out_w: Vec<f32>,
    norm_out_b: Vec<f32>,
}

pub struct Encoder {
    mmap: Arc<Mmap>,
    layers: Vec<EncoderLayer>,
    joint_enc_w: Vec<f32>, // [640, 1024]
    joint_enc_b: Vec<f32>, // [640]
}

impl Encoder {
    pub fn load(ar: &SafetensorsArchive) -> Result<Self, HaasError> {
        let mut layers = Vec::with_capacity(NUM_LAYERS);
        for i in 0..NUM_LAYERS {
            let p = format!("encoder.layers.{i}");
            let (norm_ff1_w, _) = ar.load_bf16_vec(&format!("{p}.norm_feed_forward1.weight"))?;
            let (norm_ff1_b, _) = ar.load_bf16_vec(&format!("{p}.norm_feed_forward1.bias"))?;
            let ff1_l1 = ar.load_ternary_ref(&format!("{p}.feed_forward1.linear1.weight"))?;
            let ff1_l2 = ar.load_ternary_ref(&format!("{p}.feed_forward1.linear2.weight"))?;

            let (norm_attn_w, _) = ar.load_bf16_vec(&format!("{p}.norm_self_att.weight"))?;
            let (norm_attn_b, _) = ar.load_bf16_vec(&format!("{p}.norm_self_att.bias"))?;
            let attn_q = ar.load_ternary_ref(&format!("{p}.self_attn.linear_q.weight"))?;
            let attn_k = ar.load_ternary_ref(&format!("{p}.self_attn.linear_k.weight"))?;
            let attn_v = ar.load_ternary_ref(&format!("{p}.self_attn.linear_v.weight"))?;
            let attn_out = ar.load_ternary_ref(&format!("{p}.self_attn.linear_out.weight"))?;
            let attn_pos = ar.load_ternary_ref(&format!("{p}.self_attn.linear_pos.weight"))?;
            let (pos_bias_u, _) = ar.load_bf16_vec(&format!("{p}.self_attn.pos_bias_u"))?;
            let (pos_bias_v, _) = ar.load_bf16_vec(&format!("{p}.self_attn.pos_bias_v"))?;

            let (norm_conv_w, _) = ar.load_bf16_vec(&format!("{p}.norm_conv.weight"))?;
            let (norm_conv_b, _) = ar.load_bf16_vec(&format!("{p}.norm_conv.bias"))?;
            let conv_pw1 = ar.load_ternary_ref(&format!("{p}.conv.pointwise_conv1.weight"))?;
            let (conv_dw, _) = ar.load_bf16_vec(&format!("{p}.conv.depthwise_conv.weight"))?;
            let mut conv_dw_t = vec![0.0f32; 9 * D_MODEL];
            for c in 0..D_MODEL {
                for k in 0..9 {
                    conv_dw_t[k * D_MODEL + c] = conv_dw[c * 9 + k];
                }
            }

            let (bn_rm, _) = ar.load_bf16_vec(&format!("{p}.conv.batch_norm.running_mean"))?;
            let (bn_rv, _) = ar.load_bf16_vec(&format!("{p}.conv.batch_norm.running_var"))?;
            let (bn_w, _) = ar.load_bf16_vec(&format!("{p}.conv.batch_norm.weight"))?;
            let (bn_b, _) = ar.load_bf16_vec(&format!("{p}.conv.batch_norm.bias"))?;
            let mut conv_bn_scale = vec![0.0f32; D_MODEL];
            let mut conv_bn_bias = vec![0.0f32; D_MODEL];
            for c in 0..D_MODEL {
                let s = bn_w[c] / (bn_rv[c] + 1e-5).sqrt();
                conv_bn_scale[c] = s;
                conv_bn_bias[c] = bn_b[c] - bn_rm[c] * s;
            }
            let conv_pw2 = ar.load_ternary_ref(&format!("{p}.conv.pointwise_conv2.weight"))?;

            let (norm_ff2_w, _) = ar.load_bf16_vec(&format!("{p}.norm_feed_forward2.weight"))?;
            let (norm_ff2_b, _) = ar.load_bf16_vec(&format!("{p}.norm_feed_forward2.bias"))?;
            let ff2_l1 = ar.load_ternary_ref(&format!("{p}.feed_forward2.linear1.weight"))?;
            let ff2_l2 = ar.load_ternary_ref(&format!("{p}.feed_forward2.linear2.weight"))?;

            let (norm_out_w, _) = ar.load_bf16_vec(&format!("{p}.norm_out.weight"))?;
            let (norm_out_b, _) = ar.load_bf16_vec(&format!("{p}.norm_out.bias"))?;

            layers.push(EncoderLayer {
                norm_ff1_w,
                norm_ff1_b,
                ff1_l1,
                ff1_l2,
                norm_attn_w,
                norm_attn_b,
                attn_q,
                attn_k,
                attn_v,
                attn_out,
                attn_pos,
                pos_bias_u,
                pos_bias_v,
                norm_conv_w,
                norm_conv_b,
                conv_pw1,
                conv_dw_t,
                conv_bn_scale,
                conv_bn_bias,
                conv_pw2,
                norm_ff2_w,
                norm_ff2_b,
                ff2_l1,
                ff2_l2,
                norm_out_w,
                norm_out_b,
            });
        }

        let (joint_enc_w, _) = ar.load_bf16_vec("joint.enc.weight")?;
        let (joint_enc_b, _) = ar.load_bf16_vec("joint.enc.bias")?;

        Ok(Self {
            mmap: ar.mmap(),
            layers,
            joint_enc_w,
            joint_enc_b,
        })
    }

    pub fn forward(&self, x_in: &[f32], t_sub: usize, valid_sub: usize) -> Vec<f32> {
        let mmap = &self.mmap[..];
        let pos = build_positions(t_sub);
        let pos_len = 2 * t_sub - 1;

        let mut x = x_in.to_vec();
        let mut norm_buf = vec![0.0f32; t_sub * D_MODEL];
        let mut ff_hidden = vec![0.0f32; t_sub * 4096];
        let mut ff_out = vec![0.0f32; t_sub * D_MODEL];
        let mut q = vec![0.0f32; t_sub * D_MODEL];
        let mut k = vec![0.0f32; t_sub * D_MODEL];
        let mut v = vec![0.0f32; t_sub * D_MODEL];
        let mut p_proj = vec![0.0f32; pos_len * D_MODEL];
        let mut attn_ctx = vec![0.0f32; t_sub * D_MODEL];
        let mut conv_pw = vec![0.0f32; t_sub * 2048];
        let mut conv_glu = vec![0.0f32; t_sub * D_MODEL];
        let mut conv_dw_out = vec![0.0f32; t_sub * D_MODEL];
        let mut scratch_t = vec![0.0f32; 4096 * pos_len.max(t_sub)];

        let inv_sqrt_d = 1.0f32 / (D_HEAD as f32).sqrt();

        for layer in &self.layers {
            // FF1
            layer_norm_seq(
                &x,
                t_sub,
                &layer.norm_ff1_w,
                &layer.norm_ff1_b,
                &mut norm_buf,
            );
            ternary_linear_into(
                mmap,
                &layer.ff1_l1,
                &norm_buf,
                t_sub,
                &mut scratch_t[..4096 * t_sub],
                &mut ff_hidden,
            );
            silu_inplace(&mut ff_hidden);
            ternary_linear_into(
                mmap,
                &layer.ff1_l2,
                &ff_hidden,
                t_sub,
                &mut scratch_t[..D_MODEL * t_sub],
                &mut ff_out,
            );
            for (dst, &val) in x.iter_mut().zip(ff_out.iter()) {
                *dst += 0.5 * val;
            }

            // Self-Attention with Relative Positional Encoding
            layer_norm_seq(
                &x,
                t_sub,
                &layer.norm_attn_w,
                &layer.norm_attn_b,
                &mut norm_buf,
            );
            ternary_linear_into(
                mmap,
                &layer.attn_q,
                &norm_buf,
                t_sub,
                &mut scratch_t[..D_MODEL * t_sub],
                &mut q,
            );
            ternary_linear_into(
                mmap,
                &layer.attn_k,
                &norm_buf,
                t_sub,
                &mut scratch_t[..D_MODEL * t_sub],
                &mut k,
            );
            ternary_linear_into(
                mmap,
                &layer.attn_v,
                &norm_buf,
                t_sub,
                &mut scratch_t[..D_MODEL * t_sub],
                &mut v,
            );
            ternary_linear_into(
                mmap,
                &layer.attn_pos,
                &pos,
                pos_len,
                &mut scratch_t[..D_MODEL * pos_len],
                &mut p_proj,
            );

            // Compute attention output per frame & head in parallel.
            attn_ctx
                .par_chunks_mut(D_MODEL)
                .enumerate()
                .for_each(|(i, out_frame)| {
                    let q_i = &q[i * D_MODEL..(i + 1) * D_MODEL];
                    let mut u_buf = [0.0f32; D_HEAD];
                    let mut r_buf = [0.0f32; D_HEAD];
                    let mut scores = vec![0.0f32; valid_sub];

                    for h in 0..HEADS {
                        let h_off = h * D_HEAD;
                        let q_hi = &q_i[h_off..h_off + D_HEAD];
                        let bu = &layer.pos_bias_u[h_off..h_off + D_HEAD];
                        let bv = &layer.pos_bias_v[h_off..h_off + D_HEAD];
                        for d in 0..D_HEAD {
                            u_buf[d] = q_hi[d] + bu[d];
                            r_buf[d] = q_hi[d] + bv[d];
                        }

                        let mut max_s = f32::NEG_INFINITY;
                        for j in 0..valid_sub {
                            let k_hj = &k[j * D_MODEL + h_off..j * D_MODEL + h_off + D_HEAD];
                            let p_idx = (t_sub - 1) + j - i;
                            let p_hp =
                                &p_proj[p_idx * D_MODEL + h_off..p_idx * D_MODEL + h_off + D_HEAD];
                            let s = (dot_f32(&u_buf, k_hj) + dot_f32(&r_buf, p_hp)) * inv_sqrt_d;
                            scores[j] = s;
                            if s > max_s {
                                max_s = s;
                            }
                        }

                        let mut denom = 0.0f32;
                        for s in &mut scores {
                            let e = (*s - max_s).exp();
                            *s = e;
                            denom += e;
                        }
                        let inv_denom = if denom > 0.0 { 1.0 / denom } else { 0.0 };

                        let out_h = &mut out_frame[h_off..h_off + D_HEAD];
                        out_h.fill(0.0);
                        for j in 0..valid_sub {
                            let prob = scores[j] * inv_denom;
                            let v_hj = &v[j * D_MODEL + h_off..j * D_MODEL + h_off + D_HEAD];
                            for d in 0..D_HEAD {
                                out_h[d] += prob * v_hj[d];
                            }
                        }
                    }
                });

            ternary_linear_into(
                mmap,
                &layer.attn_out,
                &attn_ctx,
                t_sub,
                &mut scratch_t[..D_MODEL * t_sub],
                &mut ff_out,
            );
            for (dst, &val) in x.iter_mut().zip(ff_out.iter()) {
                *dst += val;
            }

            // Convolution module: LN -> PW1 -> GLU -> Mask -> DWConv1D -> BN -> SiLU -> PW2
            layer_norm_seq(
                &x,
                t_sub,
                &layer.norm_conv_w,
                &layer.norm_conv_b,
                &mut norm_buf,
            );
            ternary_linear_into(
                mmap,
                &layer.conv_pw1,
                &norm_buf,
                t_sub,
                &mut scratch_t[..2048 * t_sub],
                &mut conv_pw,
            );

            for ti in 0..t_sub {
                let dst = &mut conv_glu[ti * D_MODEL..(ti + 1) * D_MODEL];
                if ti >= valid_sub {
                    dst.fill(0.0);
                    continue;
                }
                let src = &conv_pw[ti * 2048..(ti + 1) * 2048];
                for c in 0..D_MODEL {
                    let a = src[c];
                    let b = src[D_MODEL + c];
                    dst[c] = a * (1.0 / (1.0 + (-b).exp()));
                }
            }

            for ti in 0..t_sub {
                let dst = &mut conv_dw_out[ti * D_MODEL..(ti + 1) * D_MODEL];
                dst.fill(0.0);
                for tap in 0..9usize {
                    let src_t = (ti as isize) + (tap as isize) - 4;
                    if src_t < 0 || (src_t as usize) >= t_sub {
                        continue;
                    }
                    let src = &conv_glu[(src_t as usize) * D_MODEL..(src_t as usize + 1) * D_MODEL];
                    let w_tap = &layer.conv_dw_t[tap * D_MODEL..(tap + 1) * D_MODEL];
                    for c in 0..D_MODEL {
                        dst[c] += src[c] * w_tap[c];
                    }
                }
                for c in 0..D_MODEL {
                    let v = dst[c] * layer.conv_bn_scale[c] + layer.conv_bn_bias[c];
                    dst[c] = v / (1.0 + (-v).exp());
                }
            }

            ternary_linear_into(
                mmap,
                &layer.conv_pw2,
                &conv_dw_out,
                t_sub,
                &mut scratch_t[..D_MODEL * t_sub],
                &mut ff_out,
            );
            for (dst, &val) in x.iter_mut().zip(ff_out.iter()) {
                *dst += val;
            }

            // FF2 + norm_out
            layer_norm_seq(
                &x,
                t_sub,
                &layer.norm_ff2_w,
                &layer.norm_ff2_b,
                &mut norm_buf,
            );
            ternary_linear_into(
                mmap,
                &layer.ff2_l1,
                &norm_buf,
                t_sub,
                &mut scratch_t[..4096 * t_sub],
                &mut ff_hidden,
            );
            silu_inplace(&mut ff_hidden);
            ternary_linear_into(
                mmap,
                &layer.ff2_l2,
                &ff_hidden,
                t_sub,
                &mut scratch_t[..D_MODEL * t_sub],
                &mut ff_out,
            );
            for (dst, &val) in x.iter_mut().zip(ff_out.iter()) {
                *dst += 0.5 * val;
            }

            layer_norm_seq(
                &x,
                t_sub,
                &layer.norm_out_w,
                &layer.norm_out_b,
                &mut norm_buf,
            );
            std::mem::swap(&mut x, &mut norm_buf);
        }

        let mut enc_out = vec![0.0f32; t_sub * 640];
        f32_linear(
            &self.joint_enc_w,
            Some(&self.joint_enc_b),
            640,
            D_MODEL,
            &x,
            t_sub,
            &mut enc_out,
        );
        enc_out
    }
}

fn build_positions(n: usize) -> Vec<f32> {
    let rows = 2 * n - 1;
    let mut freqs = [0.0f32; 512];
    let step = -(10000.0f32.ln()) / 1024.0;
    for (k, freq) in freqs.iter_mut().enumerate() {
        *freq = ((2 * k) as f32 * step).exp();
    }
    let mut pos = vec![0.0f32; rows * D_MODEL];
    for r in 0..rows {
        let p = (n as isize - 1 - r as isize) as f32;
        let dst = &mut pos[r * D_MODEL..(r + 1) * D_MODEL];
        for k in 0..512 {
            let a = p * freqs[k];
            dst[2 * k] = a.sin();
            dst[2 * k + 1] = a.cos();
        }
    }
    pos
}

#[inline]
pub fn layer_norm_1d(src: &[f32], w: &[f32], b: &[f32], dst: &mut [f32]) {
    let n = src.len();
    let inv_n = 1.0 / (n as f32);
    let mean: f32 = src.iter().sum::<f32>() * inv_n;
    let var: f32 = src.iter().map(|&v| (v - mean) * (v - mean)).sum::<f32>() * inv_n;
    let inv_std = 1.0 / (var + 1e-5).sqrt();
    for i in 0..n {
        dst[i] = (src[i] - mean) * inv_std * w[i] + b[i];
    }
}

fn layer_norm_seq(src: &[f32], t: usize, w: &[f32], b: &[f32], dst: &mut [f32]) {
    let d = w.len();
    dst.par_chunks_mut(d).enumerate().for_each(|(ti, out)| {
        let s = &src[ti * d..(ti + 1) * d];
        layer_norm_1d(s, w, b, out);
    });
    let _ = t;
}

#[inline]
fn silu_inplace(buf: &mut [f32]) {
    buf.par_chunks_mut(4096).for_each(|chunk| {
        for v in chunk {
            let x = *v;
            *v = x / (1.0 + (-x).exp());
        }
    });
}
