use crate::HaasError;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum PieceKind {
    Normal,
    Byte(u8),
    Special,
}

pub struct SentencePieceDecoder {
    pieces: Vec<(String, PieceKind)>,
}

fn read_varint(data: &[u8], pos: &mut usize) -> Result<u64, HaasError> {
    let mut val = 0u64;
    let mut shift = 0u32;
    loop {
        if *pos >= data.len() {
            return Err(HaasError::InvalidFormat("Truncated protobuf varint".into()));
        }
        let b = data[*pos];
        *pos += 1;
        val |= ((b & 0x7f) as u64) << shift;
        if (b & 0x80) == 0 {
            return Ok(val);
        }
        shift += 7;
        if shift >= 64 {
            return Err(HaasError::InvalidFormat("Varint overflow".into()));
        }
    }
}

fn skip_field(data: &[u8], pos: &mut usize, wire_type: u64) -> Result<(), HaasError> {
    match wire_type {
        0 => {
            read_varint(data, pos)?;
        }
        1 => {
            if *pos + 8 > data.len() {
                return Err(HaasError::InvalidFormat("Truncated 64-bit field".into()));
            }
            *pos += 8;
        }
        2 => {
            let len = read_varint(data, pos)? as usize;
            if *pos + len > data.len() {
                return Err(HaasError::InvalidFormat("Truncated bytes field".into()));
            }
            *pos += len;
        }
        5 => {
            if *pos + 4 > data.len() {
                return Err(HaasError::InvalidFormat("Truncated 32-bit field".into()));
            }
            *pos += 4;
        }
        other => {
            return Err(HaasError::InvalidFormat(format!(
                "Unsupported wire type {other}"
            )));
        }
    }
    Ok(())
}

fn parse_byte_piece(s: &str) -> Option<u8> {
    if s.len() == 6 && s.starts_with("<0x") && s.ends_with('>') {
        u8::from_str_radix(&s[3..5], 16).ok()
    } else {
        None
    }
}

impl SentencePieceDecoder {
    pub fn from_model_proto(data: &[u8]) -> Result<Self, HaasError> {
        let mut pieces = Vec::new();
        let mut pos = 0usize;
        while pos < data.len() {
            let tag = read_varint(data, &mut pos)?;
            let field = tag >> 3;
            let wire_type = tag & 7;
            if field == 1 && wire_type == 2 {
                let len = read_varint(data, &mut pos)? as usize;
                if pos + len > data.len() {
                    return Err(HaasError::InvalidFormat(
                        "Truncated SentencePiece entry".into(),
                    ));
                }
                let sub = &data[pos..pos + len];
                pos += len;

                let mut sub_pos = 0usize;
                let mut text = String::new();
                let mut ptype = 1u64;
                while sub_pos < sub.len() {
                    let t2 = read_varint(sub, &mut sub_pos)?;
                    let f2 = t2 >> 3;
                    let w2 = t2 & 7;
                    match (f2, w2) {
                        (1, 2) => {
                            let l2 = read_varint(sub, &mut sub_pos)? as usize;
                            if sub_pos + l2 > sub.len() {
                                return Err(HaasError::InvalidFormat(
                                    "Truncated piece text".into(),
                                ));
                            }
                            text = std::str::from_utf8(&sub[sub_pos..sub_pos + l2])
                                .map_err(|e| {
                                    HaasError::InvalidFormat(format!("Non-UTF8 piece: {e}"))
                                })?
                                .to_string();
                            sub_pos += l2;
                        }
                        (3, 0) => {
                            ptype = read_varint(sub, &mut sub_pos)?;
                        }
                        _ => skip_field(sub, &mut sub_pos, w2)?,
                    }
                }

                let kind = match ptype {
                    2..=4 => PieceKind::Special,
                    6 => parse_byte_piece(&text)
                        .map(PieceKind::Byte)
                        .unwrap_or(PieceKind::Normal),
                    _ => PieceKind::Normal,
                };
                pieces.push((text, kind));
            } else {
                skip_field(data, &mut pos, wire_type)?;
            }
        }
        if pieces.is_empty() {
            return Err(HaasError::InvalidFormat(
                "Empty SentencePiece vocabulary".into(),
            ));
        }
        Ok(Self { pieces })
    }

    pub fn decode(&self, ids: &[u32]) -> String {
        let mut raw = String::new();
        let mut byte_buf: Vec<u8> = Vec::new();
        let mut first_piece_checked = false;
        let mut strip_dummy_space = false;

        let flush_bytes = |buf: &mut Vec<u8>, out: &mut String| {
            if !buf.is_empty() {
                out.push_str(&String::from_utf8_lossy(buf));
                buf.clear();
            }
        };

        for &id in ids {
            let Some((text, kind)) = self.pieces.get(id as usize) else {
                continue;
            };
            match kind {
                PieceKind::Special => {
                    flush_bytes(&mut byte_buf, &mut raw);
                    raw.push_str(" ⁇ ");
                }
                PieceKind::Byte(b) => {
                    first_piece_checked = true;
                    byte_buf.push(*b);
                }
                PieceKind::Normal => {
                    flush_bytes(&mut byte_buf, &mut raw);
                    if !first_piece_checked {
                        first_piece_checked = true;
                        if text.starts_with('\u{2581}') {
                            strip_dummy_space = true;
                        }
                    }
                    raw.push_str(text);
                }
            }
        }
        flush_bytes(&mut byte_buf, &mut raw);

        let replaced = raw.replace('\u{2581}', " ");
        if strip_dummy_space {
            replaced.strip_prefix(' ').unwrap_or(&replaced).to_string()
        } else {
            replaced
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn encode_test_proto(entries: &[(&str, u64)]) -> Vec<u8> {
        let mut out = Vec::new();
        for (txt, ptype) in entries {
            let mut sub = Vec::new();
            sub.push((1 << 3) | 2);
            sub.push(txt.len() as u8);
            sub.extend_from_slice(txt.as_bytes());
            sub.push(3 << 3);
            sub.push(*ptype as u8);

            out.push((1 << 3) | 2);
            out.push(sub.len() as u8);
            out.extend_from_slice(&sub);
        }
        out
    }

    #[test]
    fn decodes_japanese_and_byte_fallback() {
        let proto = encode_test_proto(&[
            ("<unk>", 2),
            ("<0xE3>", 6),
            ("<0xB7>", 6),
            ("<0xAC>", 6),
            ("\u{2581}", 1),
            ("\u{2581}テスト", 1),
            ("テスト", 1),
            ("です", 1),
        ]);
        let dec = SentencePieceDecoder::from_model_proto(&proto).unwrap();
        assert_eq!(dec.decode(&[5, 7]), "テストです");
        assert_eq!(dec.decode(&[4, 6, 7]), "テストです");
        assert_eq!(dec.decode(&[4, 5, 7]), " テストです");
        assert_eq!(dec.decode(&[5, 1, 2, 3]), "テスト㷬");
    }
}
