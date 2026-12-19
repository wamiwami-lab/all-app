use half::f16;
use rayon::prelude::*;

use crate::safetensors::{Int8Matrix, PackedTernaryRef};

const fn build_base3_lut() -> [[i8; 5]; 256] {
    let mut lut = [[0i8; 5]; 256];
    let mut i = 0usize;
    while i < 256 {
        lut[i][0] = ((i % 3) as i8) - 1;
        lut[i][1] = (((i / 3) % 3) as i8) - 1;
        lut[i][2] = (((i / 9) % 3) as i8) - 1;
        lut[i][3] = (((i / 27) % 3) as i8) - 1;
        lut[i][4] = (((i / 81) % 3) as i8) - 1;
        i += 1;
    }
    lut
}

static BASE3_LUT: [[i8; 5]; 256] = build_base3_lut();

/// Unpack one ternary matrix row (`in_dim` elements) on the fly into raw `i8` codes in `{-1, 0, 1}`.
#[inline]
pub fn unpack_row_i8(packed: &[u8], row: usize, in_dim: usize, codes: &mut [i8]) {
    debug_assert_eq!(codes.len(), in_dim);

    let start = row * in_dim;
    let mut byte_idx = start / 5;
    let rem = start % 5;

    let mut pos = 0usize;
    if rem != 0 {
        let entry = BASE3_LUT[packed[byte_idx] as usize];
        let take = (5 - rem).min(in_dim);
        codes[..take].copy_from_slice(&entry[rem..rem + take]);
        pos += take;
        byte_idx += 1;
    }

    while pos + 5 <= in_dim {
        let entry = BASE3_LUT[packed[byte_idx] as usize];
        codes[pos..pos + 5].copy_from_slice(&entry);
        pos += 5;
        byte_idx += 1;
    }

    if pos < in_dim {
        let entry = BASE3_LUT[packed[byte_idx] as usize];
        let take = in_dim - pos;
        codes[pos..in_dim].copy_from_slice(&entry[..take]);
    }
}

/// Unpack one ternary matrix row (`in_dim` elements, `group` = 32) on the fly into `f32`.
#[inline]
pub fn unpack_row_f32(
    packed: &[u8],
    scales_bytes: &[u8],
    row: usize,
    in_dim: usize,
    group: usize,
    out: &mut [f32],
) {
    debug_assert_eq!(out.len(), in_dim);
    debug_assert_eq!(group, 32);
    debug_assert_eq!(in_dim % 32, 0);

    let groups_per_row = in_dim / 32;
    let scale_base = row * groups_per_row;
    let mut codes = [0i8; 4096];
    debug_assert!(in_dim <= codes.len());
    unpack_row_i8(packed, row, in_dim, &mut codes[..in_dim]);

    for g in 0..groups_per_row {
        let sb = (scale_base + g) * 2;
        let scale = f16::from_le_bytes([scales_bytes[sb], scales_bytes[sb + 1]]).to_f32();
        let src = &codes[g * 32..(g + 1) * 32];
        let dst = &mut out[g * 32..(g + 1) * 32];
        for i in 0..32 {
            dst[i] = (src[i] as f32) * scale;
        }
    }
}

#[inline(always)]
fn dot4_scalar(x: &[f32], w0: &[f32], w1: &[f32], w2: &[f32], w3: &[f32]) -> [f32; 4] {
    let mut s0 = 0.0f32;
    let mut s1 = 0.0f32;
    let mut s2 = 0.0f32;
    let mut s3 = 0.0f32;
    for i in 0..x.len() {
        let xv = x[i];
        s0 += xv * w0[i];
        s1 += xv * w1[i];
        s2 += xv * w2[i];
        s3 += xv * w3[i];
    }
    [s0, s1, s2, s3]
}

#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx2,fma")]
unsafe fn dot4_avx2_fma(x: &[f32], w0: &[f32], w1: &[f32], w2: &[f32], w3: &[f32]) -> [f32; 4] {
    use std::arch::x86_64::*;

    let len = x.len();
    let xp = x.as_ptr();
    let p0 = w0.as_ptr();
    let p1 = w1.as_ptr();
    let p2 = w2.as_ptr();
    let p3 = w3.as_ptr();

    let mut a0 = _mm256_setzero_ps();
    let mut a1 = _mm256_setzero_ps();
    let mut a2 = _mm256_setzero_ps();
    let mut a3 = _mm256_setzero_ps();

    let mut i = 0usize;
    while i + 8 <= len {
        let vx = _mm256_loadu_ps(xp.add(i));
        a0 = _mm256_fmadd_ps(vx, _mm256_loadu_ps(p0.add(i)), a0);
        a1 = _mm256_fmadd_ps(vx, _mm256_loadu_ps(p1.add(i)), a1);
        a2 = _mm256_fmadd_ps(vx, _mm256_loadu_ps(p2.add(i)), a2);
        a3 = _mm256_fmadd_ps(vx, _mm256_loadu_ps(p3.add(i)), a3);
        i += 8;
    }

    #[inline(always)]
    unsafe fn hsum256(v: __m256) -> f32 {
        let hi = _mm256_extractf128_ps::<1>(v);
        let lo = _mm256_castps256_ps128(v);
        let sum = _mm_add_ps(lo, hi);
        let shuf = _mm_movehdup_ps(sum);
        let sums = _mm_add_ps(sum, shuf);
        let shuf2 = _mm_movehl_ps(sums, sums);
        _mm_cvtss_f32(_mm_add_ss(sums, shuf2))
    }

    let mut res = [hsum256(a0), hsum256(a1), hsum256(a2), hsum256(a3)];
    while i < len {
        let xv = *xp.add(i);
        res[0] += xv * *p0.add(i);
        res[1] += xv * *p1.add(i);
        res[2] += xv * *p2.add(i);
        res[3] += xv * *p3.add(i);
        i += 1;
    }
    res
}

#[cfg(target_arch = "aarch64")]
#[inline]
unsafe fn dot4_neon(x: &[f32], w0: &[f32], w1: &[f32], w2: &[f32], w3: &[f32]) -> [f32; 4] {
    use std::arch::aarch64::*;

    let len = x.len();
    let xp = x.as_ptr();
    let p0 = w0.as_ptr();
    let p1 = w1.as_ptr();
    let p2 = w2.as_ptr();
    let p3 = w3.as_ptr();

    let mut a0 = vdupq_n_f32(0.0);
    let mut a1 = vdupq_n_f32(0.0);
    let mut a2 = vdupq_n_f32(0.0);
    let mut a3 = vdupq_n_f32(0.0);
    let mut b0 = vdupq_n_f32(0.0);
    let mut b1 = vdupq_n_f32(0.0);
    let mut b2 = vdupq_n_f32(0.0);
    let mut b3 = vdupq_n_f32(0.0);

    let mut i = 0usize;
    while i + 8 <= len {
        let vx0 = vld1q_f32(xp.add(i));
        let vx1 = vld1q_f32(xp.add(i + 4));
        a0 = vfmaq_f32(a0, vx0, vld1q_f32(p0.add(i)));
        b0 = vfmaq_f32(b0, vx1, vld1q_f32(p0.add(i + 4)));
        a1 = vfmaq_f32(a1, vx0, vld1q_f32(p1.add(i)));
        b1 = vfmaq_f32(b1, vx1, vld1q_f32(p1.add(i + 4)));
        a2 = vfmaq_f32(a2, vx0, vld1q_f32(p2.add(i)));
        b2 = vfmaq_f32(b2, vx1, vld1q_f32(p2.add(i + 4)));
        a3 = vfmaq_f32(a3, vx0, vld1q_f32(p3.add(i)));
        b3 = vfmaq_f32(b3, vx1, vld1q_f32(p3.add(i + 4)));
        i += 8;
    }

    a0 = vaddq_f32(a0, b0);
    a1 = vaddq_f32(a1, b1);
    a2 = vaddq_f32(a2, b2);
    a3 = vaddq_f32(a3, b3);

    while i + 4 <= len {
        let vx = vld1q_f32(xp.add(i));
        a0 = vfmaq_f32(a0, vx, vld1q_f32(p0.add(i)));
        a1 = vfmaq_f32(a1, vx, vld1q_f32(p1.add(i)));
        a2 = vfmaq_f32(a2, vx, vld1q_f32(p2.add(i)));
        a3 = vfmaq_f32(a3, vx, vld1q_f32(p3.add(i)));
        i += 4;
    }

    let mut res = [
        vaddvq_f32(a0),
        vaddvq_f32(a1),
        vaddvq_f32(a2),
        vaddvq_f32(a3),
    ];
    while i < len {
        let xv = *xp.add(i);
        res[0] += xv * *p0.add(i);
        res[1] += xv * *p1.add(i);
        res[2] += xv * *p2.add(i);
        res[3] += xv * *p3.add(i);
        i += 1;
    }
    res
}

#[inline(always)]
fn dot4_simd(x: &[f32], w0: &[f32], w1: &[f32], w2: &[f32], w3: &[f32]) -> [f32; 4] {
    #[cfg(target_arch = "x86_64")]
    {
        if std::is_x86_feature_detected!("avx2") && std::is_x86_feature_detected!("fma") {
            return unsafe { dot4_avx2_fma(x, w0, w1, w2, w3) };
        }
    }
    #[cfg(target_arch = "aarch64")]
    {
        return unsafe { dot4_neon(x, w0, w1, w2, w3) };
    }
    #[allow(unreachable_code)]
    dot4_scalar(x, w0, w1, w2, w3)
}

#[cfg(target_arch = "aarch64")]
#[inline]
unsafe fn dot4x4_neon(
    [x0, x1, x2, x3]: [&[f32]; 4],
    [w0, w1, w2, w3]: [&[f32]; 4],
) -> [[f32; 4]; 4] {
    use std::arch::aarch64::*;

    let len = x0.len();
    let xp0 = x0.as_ptr();
    let xp1 = x1.as_ptr();
    let xp2 = x2.as_ptr();
    let xp3 = x3.as_ptr();
    let wp0 = w0.as_ptr();
    let wp1 = w1.as_ptr();
    let wp2 = w2.as_ptr();
    let wp3 = w3.as_ptr();

    let mut a = [[vdupq_n_f32(0.0); 4]; 4];
    let mut i = 0usize;
    while i + 4 <= len {
        let vx0 = vld1q_f32(xp0.add(i));
        let vx1 = vld1q_f32(xp1.add(i));
        let vx2 = vld1q_f32(xp2.add(i));
        let vx3 = vld1q_f32(xp3.add(i));

        let vw0 = vld1q_f32(wp0.add(i));
        a[0][0] = vfmaq_f32(a[0][0], vx0, vw0);
        a[0][1] = vfmaq_f32(a[0][1], vx1, vw0);
        a[0][2] = vfmaq_f32(a[0][2], vx2, vw0);
        a[0][3] = vfmaq_f32(a[0][3], vx3, vw0);

        let vw1 = vld1q_f32(wp1.add(i));
        a[1][0] = vfmaq_f32(a[1][0], vx0, vw1);
        a[1][1] = vfmaq_f32(a[1][1], vx1, vw1);
        a[1][2] = vfmaq_f32(a[1][2], vx2, vw1);
        a[1][3] = vfmaq_f32(a[1][3], vx3, vw1);

        let vw2 = vld1q_f32(wp2.add(i));
        a[2][0] = vfmaq_f32(a[2][0], vx0, vw2);
        a[2][1] = vfmaq_f32(a[2][1], vx1, vw2);
        a[2][2] = vfmaq_f32(a[2][2], vx2, vw2);
        a[2][3] = vfmaq_f32(a[2][3], vx3, vw2);

        let vw3 = vld1q_f32(wp3.add(i));
        a[3][0] = vfmaq_f32(a[3][0], vx0, vw3);
        a[3][1] = vfmaq_f32(a[3][1], vx1, vw3);
        a[3][2] = vfmaq_f32(a[3][2], vx2, vw3);
        a[3][3] = vfmaq_f32(a[3][3], vx3, vw3);

        i += 4;
    }

    // Horizontal pairwise reduce each row's 4 frame accumulators cleanly in SIMD.
    let mut out = [[0.0f32; 4]; 4];
    for r in 0..4 {
        let p01 = vpaddq_f32(a[r][0], a[r][1]);
        let p23 = vpaddq_f32(a[r][2], a[r][3]);
        let sums = vpaddq_f32(p01, p23);
        vst1q_f32(out[r].as_mut_ptr(), sums);
    }

    while i < len {
        let xs = [*xp0.add(i), *xp1.add(i), *xp2.add(i), *xp3.add(i)];
        let ws = [*wp0.add(i), *wp1.add(i), *wp2.add(i), *wp3.add(i)];
        for r in 0..4 {
            for f in 0..4 {
                out[r][f] += xs[f] * ws[r];
            }
        }
        i += 1;
    }
    out
}

#[inline(always)]
pub fn dot_f32(a: &[f32], b: &[f32]) -> f32 {
    debug_assert_eq!(a.len(), b.len());
    #[cfg(target_arch = "x86_64")]
    {
        if std::is_x86_feature_detected!("avx2") && std::is_x86_feature_detected!("fma") {
            return unsafe { dot1_avx2_fma(a, b) };
        }
    }
    #[cfg(target_arch = "aarch64")]
    {
        return unsafe { dot1_neon(a, b) };
    }
    #[allow(unreachable_code)]
    a.iter().zip(b.iter()).map(|(x, y)| x * y).sum()
}

#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx2,fma")]
unsafe fn dot1_avx2_fma(a: &[f32], b: &[f32]) -> f32 {
    use std::arch::x86_64::*;

    let len = a.len();
    let ap = a.as_ptr();
    let bp = b.as_ptr();
    let mut acc0 = _mm256_setzero_ps();
    let mut acc1 = _mm256_setzero_ps();
    let mut i = 0usize;
    while i + 16 <= len {
        acc0 = _mm256_fmadd_ps(_mm256_loadu_ps(ap.add(i)), _mm256_loadu_ps(bp.add(i)), acc0);
        acc1 = _mm256_fmadd_ps(
            _mm256_loadu_ps(ap.add(i + 8)),
            _mm256_loadu_ps(bp.add(i + 8)),
            acc1,
        );
        i += 16;
    }
    let mut acc = _mm256_add_ps(acc0, acc1);
    while i + 8 <= len {
        acc = _mm256_fmadd_ps(_mm256_loadu_ps(ap.add(i)), _mm256_loadu_ps(bp.add(i)), acc);
        i += 8;
    }
    let hi = _mm256_extractf128_ps::<1>(acc);
    let lo = _mm256_castps256_ps128(acc);
    let sum = _mm_add_ps(lo, hi);
    let shuf = _mm_movehdup_ps(sum);
    let sums = _mm_add_ps(sum, shuf);
    let shuf2 = _mm_movehl_ps(sums, sums);
    let mut res = _mm_cvtss_f32(_mm_add_ss(sums, shuf2));
    while i < len {
        res += *ap.add(i) * *bp.add(i);
        i += 1;
    }
    res
}

#[cfg(target_arch = "aarch64")]
#[inline]
unsafe fn dot1_neon(a: &[f32], b: &[f32]) -> f32 {
    use std::arch::aarch64::*;

    let len = a.len();
    let ap = a.as_ptr();
    let bp = b.as_ptr();
    let mut acc0 = vdupq_n_f32(0.0);
    let mut acc1 = vdupq_n_f32(0.0);
    let mut i = 0usize;
    while i + 8 <= len {
        acc0 = vfmaq_f32(acc0, vld1q_f32(ap.add(i)), vld1q_f32(bp.add(i)));
        acc1 = vfmaq_f32(acc1, vld1q_f32(ap.add(i + 4)), vld1q_f32(bp.add(i + 4)));
        i += 8;
    }
    let mut acc = vaddq_f32(acc0, acc1);
    while i + 4 <= len {
        acc = vfmaq_f32(acc, vld1q_f32(ap.add(i)), vld1q_f32(bp.add(i)));
        i += 4;
    }
    let mut res = vaddvq_f32(acc);
    while i < len {
        res += *ap.add(i) * *bp.add(i);
        i += 1;
    }
    res
}

#[inline]
fn transpose_mt(out_t: &[f32], m: usize, t: usize, out: &mut [f32]) {
    if t == 1 {
        out.copy_from_slice(out_t);
        return;
    }
    out.par_chunks_mut(m).enumerate().for_each(|(ti, dst)| {
        for r in 0..m {
            dst[r] = out_t[r * t + ti];
        }
    });
}

/// On-the-fly exact FP32 ternary matrix multiplication reusing caller-supplied `out_t` (`m * t`) buffer.
pub fn ternary_linear_into(
    mmap: &[u8],
    w: &PackedTernaryRef,
    x: &[f32],
    t: usize,
    out_t: &mut [f32],
    out: &mut [f32],
) {
    let m = w.out_dim;
    let k = w.in_dim;
    debug_assert_eq!(x.len(), t * k);
    debug_assert_eq!(out_t.len(), m * t);
    debug_assert_eq!(out.len(), t * m);
    if t == 0 || m == 0 {
        return;
    }

    let packed = &mmap[w.packed_range.clone()];
    let scales = &mmap[w.scale_range.clone()];
    const ROW_TILE: usize = 16;

    out_t
        .par_chunks_mut(ROW_TILE * t)
        .enumerate()
        .for_each_init(
            || vec![0.0f32; 4 * k],
            |w_buf, (tile_idx, tile_out)| {
                let r_start = tile_idx * ROW_TILE;
                let r_count = tile_out.len() / t;
                let mut local_r = 0usize;

                while local_r + 4 <= r_count {
                    let (w0, rest) = w_buf.split_at_mut(k);
                    let (w1, rest) = rest.split_at_mut(k);
                    let (w2, w3) = rest.split_at_mut(k);
                    unpack_row_f32(packed, scales, r_start + local_r, k, w.group, w0);
                    unpack_row_f32(packed, scales, r_start + local_r + 1, k, w.group, w1);
                    unpack_row_f32(packed, scales, r_start + local_r + 2, k, w.group, w2);
                    unpack_row_f32(packed, scales, r_start + local_r + 3, k, w.group, w3);

                    let (row0_out, rest_out) =
                        tile_out[local_r * t..(local_r + 4) * t].split_at_mut(t);
                    let (row1_out, rest_out) = rest_out.split_at_mut(t);
                    let (row2_out, row3_out) = rest_out.split_at_mut(t);

                    let mut ti = 0usize;
                    #[cfg(target_arch = "aarch64")]
                    while ti + 4 <= t {
                        let res = unsafe {
                            dot4x4_neon(
                                [
                                    &x[ti * k..(ti + 1) * k],
                                    &x[(ti + 1) * k..(ti + 2) * k],
                                    &x[(ti + 2) * k..(ti + 3) * k],
                                    &x[(ti + 3) * k..(ti + 4) * k],
                                ],
                                [w0, w1, w2, w3],
                            )
                        };
                        row0_out[ti..ti + 4].copy_from_slice(&res[0]);
                        row1_out[ti..ti + 4].copy_from_slice(&res[1]);
                        row2_out[ti..ti + 4].copy_from_slice(&res[2]);
                        row3_out[ti..ti + 4].copy_from_slice(&res[3]);
                        ti += 4;
                    }

                    while ti < t {
                        let xr = &x[ti * k..(ti + 1) * k];
                        let d = dot4_simd(xr, w0, w1, w2, w3);
                        row0_out[ti] = d[0];
                        row1_out[ti] = d[1];
                        row2_out[ti] = d[2];
                        row3_out[ti] = d[3];
                        ti += 1;
                    }
                    local_r += 4;
                }

                while local_r < r_count {
                    let w0 = &mut w_buf[..k];
                    unpack_row_f32(packed, scales, r_start + local_r, k, w.group, w0);
                    let row_out = &mut tile_out[local_r * t..(local_r + 1) * t];
                    for ti in 0..t {
                        let xr = &x[ti * k..(ti + 1) * k];
                        row_out[ti] = dot_f32(xr, w0);
                    }
                    local_r += 1;
                }
            },
        );

    transpose_mt(out_t, m, t, out);
}

/// On-the-fly ternary matrix multiplication: `out[t, out_dim] = x[t, in_dim] @ W^T`.
pub fn ternary_linear(mmap: &[u8], w: &PackedTernaryRef, x: &[f32], t: usize, out: &mut [f32]) {
    if t == 0 || w.out_dim == 0 {
        return;
    }
    let mut out_t = vec![0.0f32; w.out_dim * t];
    ternary_linear_into(mmap, w, x, t, &mut out_t, out);
}

pub fn int8_linear(w: &Int8Matrix, bias: Option<&[f32]>, x: &[f32], t: usize, out: &mut [f32]) {
    let m = w.out_dim;
    let k = w.in_dim;
    debug_assert_eq!(x.len(), t * k);
    debug_assert_eq!(out.len(), t * m);
    if t == 0 || m == 0 {
        return;
    }

    if t == 1 {
        out.par_chunks_mut(64)
            .enumerate()
            .for_each(|(chunk_idx, dst)| {
                let r0 = chunk_idx * 64;
                for (offset, val) in dst.iter_mut().enumerate() {
                    let r = r0 + offset;
                    let row = &w.data[r * k..(r + 1) * k];
                    let mut acc = 0.0f32;
                    for j in 0..k {
                        acc += x[j] * (row[j] as f32);
                    }
                    *val = acc * w.scales[r] + bias.map_or(0.0, |b| b[r]);
                }
            });
        return;
    }

    const LANES: usize = 16;
    let groups = t.div_ceil(LANES);
    let mut frames = vec![[0.0f32; LANES]; groups * k];
    for (g, block) in frames.chunks_mut(k.max(1)).enumerate() {
        let first = g * LANES;
        for lane in 0..LANES.min(t - first) {
            let src = &x[(first + lane) * k..(first + lane + 1) * k];
            for (columns, &v) in block.iter_mut().zip(src) {
                columns[lane] = v;
            }
        }
    }
    let mut batch = vec![[0.0f32; LANES]; groups * m];
    batch.par_iter_mut().enumerate().for_each(|(idx, dst)| {
        let r = idx % m;
        let start = idx / m * k;
        let group = &frames[start..start + k];
        let row = &w.data[r * k..(r + 1) * k];
        let mut acc = [0.0f32; LANES];
        for (columns, &weight) in group.iter().zip(row) {
            for lane in 0..LANES {
                acc[lane] += columns[lane] * weight as f32;
            }
        }
        for lane in 0..LANES {
            dst[lane] = acc[lane] * w.scales[r] + bias.map_or(0.0, |b| b[r]);
        }
    });
    for (i, dst) in out.chunks_mut(m).enumerate() {
        let start = i / LANES * m;
        for (y, block) in dst.iter_mut().zip(&batch[start..start + m]) {
            *y = block[i % LANES];
        }
    }
}

pub fn f32_linear(
    w: &[f32],
    bias: Option<&[f32]>,
    out_dim: usize,
    in_dim: usize,
    x: &[f32],
    t: usize,
    out: &mut [f32],
) {
    debug_assert_eq!(w.len(), out_dim * in_dim);
    debug_assert_eq!(x.len(), t * in_dim);
    debug_assert_eq!(out.len(), t * out_dim);
    for ti in 0..t {
        let xr = &x[ti * in_dim..(ti + 1) * in_dim];
        let dst = &mut out[ti * out_dim..(ti + 1) * out_dim];
        for r in 0..out_dim {
            let wr = &w[r * in_dim..(r + 1) * in_dim];
            dst[r] = dot_f32(xr, wr) + bias.map_or(0.0, |b| b[r]);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn int8_projection_preserves_scalar_bits_across_frame_tiles() {
        for (m, k) in [(7, 0), (13, 37), (5, 4096)] {
            let w = Int8Matrix {
                data: (0..m * k).map(|i| (i * 103 + i / 7) as i8).collect(),
                scales: (0..m).map(|i| (i + 1) as f32 * 0.0023).collect(),
                out_dim: m,
                in_dim: k,
            };
            let bias: Vec<f32> = (0..m).map(|i| i as f32 * -0.1327).collect();
            for t in [0, 1, 2, 15, 16, 17, 28, 32, 46, 65] {
                let x: Vec<f32> = (0..t * k)
                    .map(|i| ((i * 19 % 127) as f32 - 63.0) * 0.0131)
                    .collect();
                for b in [None, Some(bias.as_slice())] {
                    let mut result = vec![f32::NAN; t * m];
                    int8_linear(&w, b, &x, t, &mut result);
                    for (i, &got) in result.iter().enumerate() {
                        let row = i % m;
                        let mut sum = 0.0f32;
                        for j in 0..k {
                            sum += x[i / m * k + j] * w.data[row * k + j] as f32;
                        }
                        let expected = sum * w.scales[row] + b.map_or(0.0, |v| v[row]);
                        assert_eq!(got.to_bits(), expected.to_bits(), "t={t} k={k} i={i}");
                    }
                }
            }
        }
    }

    #[test]
    fn base3_unpack_matches_formula() {
        let vals: Vec<i8> = (0..64).map(|i| ((i % 3) as i8) - 1).collect();
        let mut packed = vec![0u8; 13];
        for (bi, chunk) in vals.chunks(5).enumerate() {
            let mut p = 1usize;
            let mut v = 0usize;
            for &c in chunk {
                v += ((c + 1) as usize) * p;
                p *= 3;
            }
            for _ in chunk.len()..5 {
                v += p;
                p *= 3;
            }
            packed[bi] = v as u8;
        }
        let s0 = f16::from_f32(0.5);
        let s1 = f16::from_f32(1.25);
        let mut scales = Vec::new();
        scales.extend_from_slice(&s0.to_le_bytes());
        scales.extend_from_slice(&s1.to_le_bytes());

        let mut out = [0.0f32; 64];
        unpack_row_f32(&packed, &scales, 0, 64, 32, &mut out);
        for i in 0..32 {
            assert!((out[i] - (vals[i] as f32) * s0.to_f32()).abs() < 1e-6);
        }
        for i in 32..64 {
            assert!((out[i] - (vals[i] as f32) * s1.to_f32()).abs() < 1e-6);
        }
    }

    #[test]
    fn ternary_linear_tiled_matches_scalar_across_lengths() {
        let out_dim = 17usize;
        let in_dim = 64usize;
        let vals: Vec<i8> = (0..out_dim * in_dim)
            .map(|i| (((i * 7 + 3) % 3) as i8) - 1)
            .collect();
        let mut packed = Vec::new();
        for chunk in vals.chunks(5) {
            let mut p = 1usize;
            let mut v = 0usize;
            for &c in chunk {
                v += ((c + 1) as usize) * p;
                p *= 3;
            }
            for _ in chunk.len()..5 {
                v += p;
                p *= 3;
            }
            packed.push(v as u8);
        }
        let n_groups = (out_dim * in_dim) / 32;
        let mut scales_f16 = Vec::new();
        let mut scales_bytes = Vec::new();
        for g in 0..n_groups {
            let sc = f16::from_f32(0.05 + (g as f32) * 0.01);
            scales_f16.push(sc.to_f32());
            scales_bytes.extend_from_slice(&sc.to_le_bytes());
        }

        let mut mmap_buf = Vec::new();
        let packed_start = mmap_buf.len();
        mmap_buf.extend_from_slice(&packed);
        let packed_end = mmap_buf.len();
        let scale_start = mmap_buf.len();
        mmap_buf.extend_from_slice(&scales_bytes);
        let scale_end = mmap_buf.len();

        let tref = PackedTernaryRef {
            packed_range: packed_start..packed_end,
            scale_range: scale_start..scale_end,
            out_dim,
            in_dim,
            group: 32,
        };

        for t in [1usize, 3, 7, 9] {
            let x: Vec<f32> = (0..t * in_dim)
                .map(|i| ((i % 19) as f32 - 9.0) * 0.1)
                .collect();
            let mut got = vec![0.0f32; t * out_dim];
            ternary_linear(&mmap_buf, &tref, &x, t, &mut got);

            for ti in 0..t {
                for r in 0..out_dim {
                    let mut ref_val = 0.0f32;
                    for j in 0..in_dim {
                        let idx = r * in_dim + j;
                        let w_ij = (vals[idx] as f32) * scales_f16[idx / 32];
                        ref_val += x[ti * in_dim + j] * w_ij;
                    }
                    let diff = (got[ti * out_dim + r] - ref_val).abs();
                    assert!(
                        diff < 1e-4,
                        "t={t} mismatch at ({ti}, {r}): {} vs {}",
                        got[ti * out_dim + r],
                        ref_val
                    );
                }
            }
        }
    }
}
