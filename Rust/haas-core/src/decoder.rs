use crate::encoder::layer_norm_1d;
use crate::safetensors::{Int8Matrix, SafetensorsArchive};
use crate::ternary::{dot_f32, f32_linear, int8_linear};
use crate::HaasError;

pub const BLANK: u32 = 3072;
const PRED_DIM: usize = 640;
const KDA_HEADS: usize = 5;
const KDA_HEAD_DIM: usize = 64;
const KDA_DIM: usize = KDA_HEADS * KDA_HEAD_DIM; // 320

struct KdaLayer {
    norm_w: Vec<f32>,
    norm_b: Vec<f32>,
    qkv_w: Vec<f32>,  // [960, 640]
    conv_w: Vec<f32>, // [960, 4]
    f0_w: Vec<f32>,   // [64, 640]
    f1_w: Vec<f32>,   // [320, 64]
    a_log: Vec<f32>,  // [5]
    dt_bias: Vec<f32>,
    b_proj_w: Vec<f32>, // [5, 640]
    o_norm_w: Vec<f32>, // [64]
    g0_w: Vec<f32>,     // [64, 640]
    g1_w: Vec<f32>,     // [320, 64]
    g1_b: Vec<f32>,     // [320]
    o_proj_w: Vec<f32>, // [640, 320]
}

struct KdaState {
    hist: Vec<[f32; 960 * 3]>,
    memory: Vec<Vec<f32>>, // per layer: [5 * 64 * 64 = 20480]
}

impl KdaState {
    fn new() -> Self {
        Self {
            hist: vec![[0.0f32; 960 * 3]; 2],
            memory: vec![vec![0.0f32; KDA_HEADS * KDA_HEAD_DIM * KDA_HEAD_DIM]; 2],
        }
    }
}

pub struct Decoder {
    embed: Int8Matrix, // [3073, 640]
    kda: Vec<KdaLayer>,
    final_norm_w: Vec<f32>,
    final_norm_b: Vec<f32>,
    joint_pred_w: Vec<f32>,  // [640, 640]
    joint_pred_b: Vec<f32>,  // [640]
    joint_net_w: Int8Matrix, // [3078, 640]
    joint_net_b: Vec<f32>,   // [3078]
}

impl Decoder {
    pub fn load(ar: &SafetensorsArchive) -> Result<Self, HaasError> {
        let embed = ar.load_int8_matrix("decoder.prediction.embed.weight")?;
        let mut kda = Vec::with_capacity(2);
        for i in 0..2 {
            let p = format!("decoder.prediction.dec_rnn.layers.{i}");
            let (norm_w, _) =
                ar.load_bf16_vec(&format!("decoder.prediction.dec_rnn.norms.{i}.weight"))?;
            let (norm_b, _) =
                ar.load_bf16_vec(&format!("decoder.prediction.dec_rnn.norms.{i}.bias"))?;

            let (qw, _) = ar.load_bf16_vec(&format!("{p}.q_proj.weight"))?;
            let (kw, _) = ar.load_bf16_vec(&format!("{p}.k_proj.weight"))?;
            let (vw, _) = ar.load_bf16_vec(&format!("{p}.v_proj.weight"))?;
            let mut qkv_w = Vec::with_capacity(960 * PRED_DIM);
            qkv_w.extend_from_slice(&qw);
            qkv_w.extend_from_slice(&kw);
            qkv_w.extend_from_slice(&vw);

            let (qc, _) = ar.load_bf16_vec(&format!("{p}.q_conv1d.weight"))?;
            let (kc, _) = ar.load_bf16_vec(&format!("{p}.k_conv1d.weight"))?;
            let (vc, _) = ar.load_bf16_vec(&format!("{p}.v_conv1d.weight"))?;
            let mut conv_w = Vec::with_capacity(960 * 4);
            conv_w.extend_from_slice(&qc);
            conv_w.extend_from_slice(&kc);
            conv_w.extend_from_slice(&vc);

            let (f0_w, _) = ar.load_bf16_vec(&format!("{p}.f_proj.0.weight"))?;
            let (f1_w, _) = ar.load_bf16_vec(&format!("{p}.f_proj.1.weight"))?;
            let (a_log, _) = ar.load_bf16_vec(&format!("{p}.A_log"))?;
            let (dt_bias, _) = ar.load_bf16_vec(&format!("{p}.dt_bias"))?;
            let (b_proj_w, _) = ar.load_bf16_vec(&format!("{p}.b_proj.weight"))?;
            let (o_norm_w, _) = ar.load_bf16_vec(&format!("{p}.o_norm.weight"))?;
            let (g0_w, _) = ar.load_bf16_vec(&format!("{p}.g_proj.0.weight"))?;
            let (g1_w, _) = ar.load_bf16_vec(&format!("{p}.g_proj.1.weight"))?;
            let (g1_b, _) = ar.load_bf16_vec(&format!("{p}.g_proj.1.bias"))?;
            let (o_proj_w, _) = ar.load_bf16_vec(&format!("{p}.o_proj.weight"))?;

            kda.push(KdaLayer {
                norm_w,
                norm_b,
                qkv_w,
                conv_w,
                f0_w,
                f1_w,
                a_log,
                dt_bias,
                b_proj_w,
                o_norm_w,
                g0_w,
                g1_w,
                g1_b,
                o_proj_w,
            });
        }

        let (final_norm_w, _) = ar.load_bf16_vec("decoder.prediction.dec_rnn.final_norm.weight")?;
        let (final_norm_b, _) = ar.load_bf16_vec("decoder.prediction.dec_rnn.final_norm.bias")?;
        let (joint_pred_w, _) = ar.load_bf16_vec("joint.pred.weight")?;
        let (joint_pred_b, _) = ar.load_bf16_vec("joint.pred.bias")?;
        let joint_net_w = ar.load_int8_matrix("joint.joint_net.2.weight")?;
        let (joint_net_b, _) = ar.load_bf16_vec("joint.joint_net.2.bias")?;

        Ok(Self {
            embed,
            kda,
            final_norm_w,
            final_norm_b,
            joint_pred_w,
            joint_pred_b,
            joint_net_w,
            joint_net_b,
        })
    }

    fn predict(&self, label: usize, state: &mut KdaState, pred_out: &mut [f32; PRED_DIM]) {
        let mut x = [0.0f32; PRED_DIM];
        let row = &self.embed.data[label * PRED_DIM..(label + 1) * PRED_DIM];
        let scale = self.embed.scales[label];
        for i in 0..PRED_DIM {
            x[i] = (row[i] as f32) * scale;
        }

        let mut h = [0.0f32; PRED_DIM];
        let mut qkv_proj = [0.0f32; 960];
        let mut qkv_conv = [0.0f32; 960];
        let mut f_mid = [0.0f32; 64];
        let mut f_val = [0.0f32; KDA_DIM];
        let mut beta = [0.0f32; KDA_HEADS];
        let mut g_mid = [0.0f32; 64];
        let mut gate = [0.0f32; KDA_DIM];
        let mut y_flat = [0.0f32; KDA_DIM];
        let mut delta_x = [0.0f32; PRED_DIM];

        for (li, layer) in self.kda.iter().enumerate() {
            layer_norm_1d(&x, &layer.norm_w, &layer.norm_b, &mut h);
            f32_linear(&layer.qkv_w, None, 960, PRED_DIM, &h, 1, &mut qkv_proj);

            let hist = &mut state.hist[li];
            for c in 0..960 {
                let h0 = hist[c * 3];
                let h1 = hist[c * 3 + 1];
                let h2 = hist[c * 3 + 2];
                let h3 = qkv_proj[c];
                hist[c * 3] = h1;
                hist[c * 3 + 1] = h2;
                hist[c * 3 + 2] = h3;

                let cw = &layer.conv_w[c * 4..(c + 1) * 4];
                let s = h0 * cw[0] + h1 * cw[1] + h2 * cw[2] + h3 * cw[3];
                qkv_conv[c] = s / (1.0 + (-s).exp());
            }

            let (q_all, rest) = qkv_conv.split_at_mut(KDA_DIM);
            let (k_all, v_all) = rest.split_at_mut(KDA_DIM);

            f32_linear(&layer.f0_w, None, 64, PRED_DIM, &h, 1, &mut f_mid);
            f32_linear(&layer.f1_w, None, KDA_DIM, 64, &f_mid, 1, &mut f_val);
            f32_linear(&layer.b_proj_w, None, KDA_HEADS, PRED_DIM, &h, 1, &mut beta);
            for b in &mut beta {
                *b = 1.0 / (1.0 + (-*b).exp());
            }

            let mem = &mut state.memory[li];
            for head in 0..KDA_HEADS {
                let off = head * KDA_HEAD_DIM;
                let q = &mut q_all[off..off + KDA_HEAD_DIM];
                let k = &mut k_all[off..off + KDA_HEAD_DIM];
                let v = &v_all[off..off + KDA_HEAD_DIM];

                let q_inv = 1.0 / (dot_f32(q, q) + 1e-6).sqrt();
                let k_inv = 1.0 / (dot_f32(k, k) + 1e-6).sqrt();
                for d in 0..KDA_HEAD_DIM {
                    q[d] *= q_inv;
                    k[d] *= k_inv;
                }

                let a_exp = layer.a_log[head].exp();
                let hm = &mut mem
                    [head * KDA_HEAD_DIM * KDA_HEAD_DIM..(head + 1) * KDA_HEAD_DIM * KDA_HEAD_DIM];
                for r in 0..KDA_HEAD_DIM {
                    let z = f_val[off + r] + layer.dt_bias[off + r];
                    let sp = if z > 20.0 { z } else { (1.0 + z.exp()).ln() };
                    let dec = (-a_exp * sp).exp();
                    let row_m = &mut hm[r * KDA_HEAD_DIM..(r + 1) * KDA_HEAD_DIM];
                    for value in row_m {
                        *value *= dec;
                    }
                }

                let mut err = [0.0f32; KDA_HEAD_DIM];
                err.copy_from_slice(v);
                for r in 0..KDA_HEAD_DIM {
                    let kr = k[r];
                    let row_m = &hm[r * KDA_HEAD_DIM..(r + 1) * KDA_HEAD_DIM];
                    for c in 0..KDA_HEAD_DIM {
                        err[c] -= row_m[c] * kr;
                    }
                }

                let bh = beta[head];
                for r in 0..KDA_HEAD_DIM {
                    let bk = bh * k[r];
                    let row_m = &mut hm[r * KDA_HEAD_DIM..(r + 1) * KDA_HEAD_DIM];
                    for c in 0..KDA_HEAD_DIM {
                        row_m[c] += bk * err[c];
                    }
                }

                let mut y_h = [0.0f32; KDA_HEAD_DIM];
                for r in 0..KDA_HEAD_DIM {
                    let qs = q[r] * 0.125;
                    let row_m = &hm[r * KDA_HEAD_DIM..(r + 1) * KDA_HEAD_DIM];
                    for c in 0..KDA_HEAD_DIM {
                        y_h[c] += row_m[c] * qs;
                    }
                }

                let sq_mean = dot_f32(&y_h, &y_h) / (KDA_HEAD_DIM as f32);
                let rms_inv = 1.0 / (sq_mean + 1e-5).sqrt();
                for c in 0..KDA_HEAD_DIM {
                    y_flat[off + c] = y_h[c] * rms_inv * layer.o_norm_w[c];
                }
            }

            f32_linear(&layer.g0_w, None, 64, PRED_DIM, &h, 1, &mut g_mid);
            f32_linear(
                &layer.g1_w,
                Some(&layer.g1_b),
                KDA_DIM,
                64,
                &g_mid,
                1,
                &mut gate,
            );
            for c in 0..KDA_DIM {
                y_flat[c] *= 1.0 / (1.0 + (-gate[c]).exp());
            }

            f32_linear(
                &layer.o_proj_w,
                None,
                PRED_DIM,
                KDA_DIM,
                &y_flat,
                1,
                &mut delta_x,
            );
            for c in 0..PRED_DIM {
                x[c] += delta_x[c];
            }
        }

        layer_norm_1d(&x, &self.final_norm_w, &self.final_norm_b, &mut h);
        f32_linear(
            &self.joint_pred_w,
            Some(&self.joint_pred_b),
            PRED_DIM,
            PRED_DIM,
            &h,
            1,
            pred_out,
        );
    }

    pub fn decode(&self, enc_out: &[f32], valid_sub: usize) -> Vec<u32> {
        if valid_sub == 0 {
            return Vec::new();
        }
        let mut t = 0usize;
        let mut count = 0usize;
        let mut state = KdaState::new();
        let mut pred = [0.0f32; PRED_DIM];
        self.predict(BLANK as usize, &mut state, &mut pred);

        let mut joint_in = [0.0f32; PRED_DIM];
        let mut scores = vec![0.0f32; self.joint_net_w.out_dim];
        let mut tokens = Vec::new();

        while t < valid_sub {
            let enc_t = &enc_out[t * PRED_DIM..(t + 1) * PRED_DIM];
            for d in 0..PRED_DIM {
                joint_in[d] = (enc_t[d] + pred[d]).max(0.0);
            }
            int8_linear(
                &self.joint_net_w,
                Some(&self.joint_net_b),
                &joint_in,
                1,
                &mut scores,
            );

            let id = argmax(&scores[..=BLANK as usize]) as u32;
            let mut dt = argmax(&scores[(BLANK as usize + 1)..]);
            let emit = id != BLANK;
            if emit {
                tokens.push(id);
                count += 1;
            }
            if !(emit && count < 10) {
                dt = dt.max(1);
            }
            if dt > 0 {
                count = 0;
            }
            t += dt;
            if t < valid_sub && emit {
                self.predict(id as usize, &mut state, &mut pred);
            }
        }
        tokens
    }
}

#[inline]
fn argmax(slice: &[f32]) -> usize {
    let mut best_idx = 0usize;
    let mut best_val = f32::NEG_INFINITY;
    for (i, &v) in slice.iter().enumerate() {
        if v > best_val {
            best_val = v;
            best_idx = i;
        }
    }
    best_idx
}
