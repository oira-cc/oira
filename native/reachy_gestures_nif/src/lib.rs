//! Zero-Python Rustler NIF for Hugging Face's `HuggingFaceM4/reachy-gestures`
//! multilingual feeling/gesture policy.
//!
//! Runs ONNX Runtime dynamically (`ort` `load-dynamic`), parses `sentencepiece.bpe.model`
//! with a pure-Rust Unigram Viterbi tokenizer, reads `gesture_heads.npz` directly
//! in pure Rust, and executes inference on BEAM Dirty CPU schedulers so Oira's
//! 50 Hz real-time motor schedulers are never blocked — with ZERO Python on the robot!

use std::collections::HashMap;
use std::fs::File;
use std::io::Read;
use std::path::Path;
use std::sync::OnceLock;
use std::time::Instant;

use ort::environment::Environment;
use ort::session::{builder::GraphOptimizationLevel, Session};
use ort::value::Value;
use serde::Deserialize;

static ORT_ENV: OnceLock<Environment> = OnceLock::new();

const MAX_TOKENS: usize = 64;
const EMBEDDING_SCALE: f32 = 10.0;
const SPIECE_UNDERLINE: char = '\u{2581}';

// ============================================================================
// Pure-Rust SentencePiece Unigram Protobuf Parser & Viterbi Tokenizer
// ============================================================================

pub struct UnigramTokenizer {
    vocab: HashMap<String, (i64, f32)>,
    max_piece_bytes: usize,
}

impl UnigramTokenizer {
    pub fn from_file(path: &Path) -> Result<Self, String> {
        let mut bytes = Vec::new();
        File::open(path)
            .map_err(|e| format!("Failed to open SentencePiece model: {e}"))?
            .read_to_end(&mut bytes)
            .map_err(|e| format!("Failed to read SentencePiece model: {e}"))?;
        Self::from_protobuf_bytes(&bytes)
    }

    pub fn from_protobuf_bytes(bytes: &[u8]) -> Result<Self, String> {
        let mut vocab = HashMap::with_capacity(260_000);
        let mut max_piece_bytes = 0usize;
        let mut idx: i64 = 0;
        let mut pos = 0usize;

        while pos < bytes.len() {
            let tag = read_varint(bytes, &mut pos)?;
            let field_num = tag >> 3;
            let wire_type = tag & 0x7;

            if field_num == 1 && wire_type == 2 {
                // ModelProto.pieces (length-delimited SentencePiece)
                let len = read_varint(bytes, &mut pos)? as usize;
                if pos + len > bytes.len() {
                    return Err("Truncated SentencePiece entry".to_string());
                }
                let slice = &bytes[pos..pos + len];
                pos += len;

                let (piece, score, piece_type) = parse_sentencepiece_entry(slice)?;
                // Type 1 = NORMAL (default when omitted in proto2/3)
                if piece_type == 1 && !piece.is_empty() {
                    max_piece_bytes = max_piece_bytes.max(piece.len());
                    vocab.insert(piece, (idx, score));
                }
                idx += 1;
            } else {
                skip_field(bytes, &mut pos, wire_type)?;
            }
        }

        if vocab.is_empty() {
            return Err("No vocabulary entries parsed from SentencePiece model".to_string());
        }

        Ok(Self {
            vocab,
            max_piece_bytes,
        })
    }

    /// Encode UTF-8 text into SentencePiece Unigram token IDs using Viterbi DP.
    pub fn encode(&self, text: &str) -> Vec<i64> {
        let normalized = normalize_for_spm(text);
        if normalized.is_empty() {
            return Vec::new();
        }

        let char_offsets: Vec<usize> = normalized
            .char_indices()
            .map(|(b, _)| b)
            .chain(std::iter::once(normalized.len()))
            .collect();
        let n = char_offsets.len() - 1;

        let mut best_score = vec![f32::NEG_INFINITY; n + 1];
        let mut best_prev = vec![0usize; n + 1];
        let mut best_id = vec![0i64; n + 1];
        best_score[0] = 0.0;

        for i in 0..n {
            if !best_score[i].is_finite() {
                continue;
            }
            let start_b = char_offsets[i];
            let mut matched_any = false;

            for j in (i + 1)..=n {
                let end_b = char_offsets[j];
                if end_b - start_b > self.max_piece_bytes {
                    break;
                }
                let sub = &normalized[start_b..end_b];
                if let Some(&(id, score)) = self.vocab.get(sub) {
                    matched_any = true;
                    let cand = best_score[i] + score;
                    if cand > best_score[j] {
                        best_score[j] = cand;
                        best_prev[j] = i;
                        best_id[j] = id;
                    }
                }
            }

            if !matched_any {
                // Unknown single character fallback (SentencePiece <unk> = 0)
                let cand = best_score[i] - 100.0;
                if cand > best_score[i + 1] {
                    best_score[i + 1] = cand;
                    best_prev[i + 1] = i;
                    best_id[i + 1] = 0;
                }
            }
        }

        let mut rev_ids = Vec::new();
        let mut cur = n;
        while cur > 0 {
            rev_ids.push(best_id[cur]);
            cur = best_prev[cur];
        }
        rev_ids.reverse();

        // Collapse consecutive <unk> tokens (id == 0) like SentencePiece
        let mut collapsed = Vec::with_capacity(rev_ids.len());
        for id in rev_ids {
            if id == 0 && collapsed.last() == Some(&0) {
                continue;
            }
            collapsed.push(id);
        }
        collapsed
    }
}

fn normalize_for_spm(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + 4);
    let mut prev_ws = true;
    for ch in text.trim().chars() {
        if ch.is_whitespace() {
            if !prev_ws {
                out.push(SPIECE_UNDERLINE);
                prev_ws = true;
            }
        } else {
            if out.is_empty() {
                out.push(SPIECE_UNDERLINE);
            }
            out.push(ch);
            prev_ws = false;
        }
    }
    out
}

fn parse_sentencepiece_entry(slice: &[u8]) -> Result<(String, f32, u64), String> {
    let mut pos = 0usize;
    let mut piece = String::new();
    let mut score = 0.0f32;
    let mut ptype = 1u64; // NORMAL

    while pos < slice.len() {
        let tag = read_varint(slice, &mut pos)?;
        let field_num = tag >> 3;
        let wire_type = tag & 0x7;

        match (field_num, wire_type) {
            (1, 2) => {
                let len = read_varint(slice, &mut pos)? as usize;
                if pos + len > slice.len() {
                    return Err("Truncated piece string".to_string());
                }
                piece = String::from_utf8_lossy(&slice[pos..pos + len]).into_owned();
                pos += len;
            }
            (2, 5) => {
                if pos + 4 > slice.len() {
                    return Err("Truncated piece score".to_string());
                }
                let arr: [u8; 4] = slice[pos..pos + 4]
                    .try_into()
                    .map_err(|_| "Score slice error".to_string())?;
                score = f32::from_le_bytes(arr);
                pos += 4;
            }
            (3, 0) => {
                ptype = read_varint(slice, &mut pos)?;
            }
            _ => skip_field(slice, &mut pos, wire_type)?,
        }
    }

    Ok((piece, score, ptype))
}

fn read_varint(bytes: &[u8], pos: &mut usize) -> Result<u64, String> {
    let mut result = 0u64;
    let mut shift = 0u32;
    while *pos < bytes.len() && shift < 64 {
        let b = bytes[*pos];
        *pos += 1;
        result |= ((b & 0x7f) as u64) << shift;
        if (b & 0x80) == 0 {
            return Ok(result);
        }
        shift += 7;
    }
    Err("Invalid protobuf varint".to_string())
}

fn skip_field(bytes: &[u8], pos: &mut usize, wire_type: u64) -> Result<(), String> {
    match wire_type {
        0 => {
            let _ = read_varint(bytes, pos)?;
            Ok(())
        }
        1 => {
            if *pos + 8 > bytes.len() {
                return Err("Truncated 64-bit field".to_string());
            }
            *pos += 8;
            Ok(())
        }
        2 => {
            let len = read_varint(bytes, pos)? as usize;
            if *pos + len > bytes.len() {
                return Err("Truncated length-delimited field".to_string());
            }
            *pos += len;
            Ok(())
        }
        5 => {
            if *pos + 4 > bytes.len() {
                return Err("Truncated 32-bit field".to_string());
            }
            *pos += 4;
            Ok(())
        }
        other => Err(format!("Unsupported protobuf wire type {other}")),
    }
}

// ============================================================================
// Pure-Rust NPZ / NPY Float32 Loader & Classification Head Math
// ============================================================================

pub struct HeadWeights {
    pub rows: usize,
    pub cols: usize,
    pub weight: Vec<f32>,
    pub bias: Vec<f32>,
    pub labels: Vec<String>,
    pub none_index: usize,
}

#[derive(Deserialize)]
struct LabelsJson {
    say: Vec<String>,
    react: Vec<String>,
}

pub fn load_npy_f32(data: &[u8]) -> Result<(Vec<usize>, Vec<f32>), String> {
    if data.len() < 10 || &data[0..6] != b"\x93NUMPY" {
        return Err("Invalid NPY magic header".to_string());
    }
    let major = data[6];
    let (header_len, header_start) = match major {
        1 => (u16::from_le_bytes([data[8], data[9]]) as usize, 10usize),
        2 | 3 => {
            if data.len() < 12 {
                return Err("Truncated NPY v2 header".to_string());
            }
            (
                u32::from_le_bytes([data[8], data[9], data[10], data[11]]) as usize,
                12usize,
            )
        }
        v => return Err(format!("Unsupported NPY version {v}")),
    };

    let data_start = header_start + header_len;
    if data_start > data.len() {
        return Err("Truncated NPY header body".to_string());
    }

    let header = std::str::from_utf8(&data[header_start..data_start])
        .map_err(|_| "Non-UTF8 NPY header".to_string())?;
    if !header.contains("<f4") && !header.contains("float32") {
        return Err(format!("Expected float32 NPY array, got header: {header}"));
    }

    let shape = parse_npy_shape(header)?;
    let expected_elems = shape.iter().try_fold(1usize, |n, &axis| n.checked_mul(axis))
        .ok_or("NPY tensor size overflow")?;
    let payload = &data[data_start..];
    if expected_elems > payload.len() / 4 {
        return Err("Truncated NPY float32 payload".to_string());
    }

    let mut floats = Vec::with_capacity(expected_elems);
    for chunk in payload[..expected_elems * 4].chunks_exact(4) {
        floats.push(f32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]));
    }

    Ok((shape, floats))
}

fn parse_npy_shape(header: &str) -> Result<Vec<usize>, String> {
    let idx = header
        .find("'shape'")
        .or_else(|| header.find("\"shape\""))
        .ok_or("Missing shape in NPY header")?;
    let after = &header[idx..];
    let lparen = after.find('(').ok_or("Missing '(' in NPY shape")?;
    let rparen = after[lparen + 1..]
        .find(')')
        .ok_or("Missing ')' in NPY shape")?;
    let inside = &after[lparen + 1..lparen + 1 + rparen];

    let mut dims = Vec::new();
    for part in inside.split(',') {
        let trimmed = part.trim();
        if !trimmed.is_empty() {
            let d = trimmed
                .parse::<usize>()
                .map_err(|_| format!("Bad shape dim {trimmed}"))?;
            dims.push(d);
        }
    }
    if dims.is_empty() {
        return Err("Empty NPY shape".to_string());
    }
    Ok(dims)
}

fn read_npz_array(
    archive: &mut zip::ZipArchive<File>,
    name: &str,
) -> Result<(Vec<usize>, Vec<f32>), String> {
    let mut entry = archive
        .by_name(name)
        .map_err(|e| format!("Missing {name} in NPZ: {e}"))?;
    let mut buf = Vec::new();
    entry
        .read_to_end(&mut buf)
        .map_err(|e| format!("Failed reading {name} from NPZ: {e}"))?;
    load_npy_f32(&buf)
}

pub fn classify_embedding(
    sent_emb: &[f32],
    head: &HeadWeights,
    threshold: f64,
) -> (Option<String>, f64, f64) {
    let mut norm_sq = 0.0f32;
    for &v in sent_emb {
        norm_sq += v * v;
    }
    let norm = norm_sq.sqrt();
    let scale = if norm > 0.0 {
        EMBEDDING_SCALE / norm
    } else {
        0.0
    };

    let mut logits = Vec::with_capacity(head.rows);
    let mut max_logit = f32::NEG_INFINITY;
    for r in 0..head.rows {
        let row_offset = r * head.cols;
        let mut dot = head.bias[r];
        for c in 0..head.cols {
            dot += head.weight[row_offset + c] * (sent_emb[c] * scale);
        }
        if dot > max_logit {
            max_logit = dot;
        }
        logits.push(dot);
    }

    let mut probs = Vec::with_capacity(head.rows);
    let mut sum = 0.0f64;
    for &l in &logits {
        let e = ((l - max_logit) as f64).exp();
        sum += e;
        probs.push(e);
    }
    for p in &mut probs {
        *p /= sum;
    }

    let none_prob = probs[head.none_index];
    let mut best_idx = 0usize;
    let mut best_prob = -1.0f64;
    for (idx, &p) in probs.iter().enumerate() {
        if idx != head.none_index && p > best_prob {
            best_prob = p;
            best_idx = idx;
        }
    }

    let mv = if best_prob >= threshold && head.labels[best_idx] != "none" {
        Some(head.labels[best_idx].clone())
    } else {
        None
    };

    (mv, best_prob.max(0.0), none_prob)
}

fn level_threshold(level: &str) -> f64 {
    match level {
        "when_necessary" => 0.8,
        "when_unsure" | "every_sentence" => 0.05,
        _ => 0.4,
    }
}

// ============================================================================
// Classifier Engine (ort load-dynamic + Pure Rust Tokenizer & Heads)
// ============================================================================

pub struct RustGestureClassifier {
    session: Session,
    tokenizer: UnigramTokenizer,
    say_head: HeadWeights,
    react_head: HeadWeights,
}

impl RustGestureClassifier {
    pub fn load(
        lib_path: &str,
        onnx_path: &str,
        heads_path: &str,
        labels_path: &str,
        spm_path: &str,
        optimized: bool,
    ) -> Result<(Self, f64), String> {
        let t0 = Instant::now();

        let env = match ORT_ENV.get() {
            Some(existing) => existing,
            None => {
                let built = ort::init_from(lib_path)
                    .map_err(|e| format!("Failed loading libonnxruntime from {lib_path}: {e}"))?
                    .with_name("oira-gestures")
                    .build()
                    .map_err(|e| format!("Failed creating ORT environment: {e}"))?;
                let _ = ORT_ENV.set(built);
                ORT_ENV
                    .get()
                    .ok_or_else(|| "ORT environment unavailable".to_string())?
            }
        };

        let opt_level = if optimized {
            GraphOptimizationLevel::Disable
        } else {
            GraphOptimizationLevel::Level3
        };

        let session = Session::builder(env)
            .map_err(|e| format!("ORT builder error: {e}"))?
            .with_intra_threads(1)
            .map_err(|e| format!("ORT intra_threads error: {e}"))?
            .with_inter_threads(1)
            .map_err(|e| format!("ORT inter_threads error: {e}"))?
            .with_optimization_level(opt_level)
            .map_err(|e| format!("ORT opt level error: {e}"))?
            .commit_from_file(onnx_path)
            .map_err(|e| format!("Failed loading ONNX model {onnx_path}: {e}"))?;

        let tokenizer = UnigramTokenizer::from_file(Path::new(spm_path))?;

        let labels_raw = std::fs::read_to_string(labels_path)
            .map_err(|e| format!("Failed reading {labels_path}: {e}"))?;
        let labels_json: LabelsJson = serde_json::from_str(&labels_raw)
            .map_err(|e| format!("Failed parsing labels JSON: {e}"))?;

        let npz_file =
            File::open(heads_path).map_err(|e| format!("Failed opening {heads_path}: {e}"))?;
        let mut archive = zip::ZipArchive::new(npz_file)
            .map_err(|e| format!("Failed opening NPZ zip {heads_path}: {e}"))?;

        let say_head = build_head(&mut archive, "say", labels_json.say)?;
        let react_head = build_head(&mut archive, "react", labels_json.react)?;

        let load_ms = t0.elapsed().as_secs_f64() * 1000.0;

        Ok((
            Self {
                session,
                tokenizer,
                say_head,
                react_head,
            },
            load_ms,
        ))
    }

    pub fn predict(
        &mut self,
        text: &str,
        kind: &str,
        level: &str,
    ) -> Result<(Option<String>, f64, f64, f64), String> {
        let t0 = Instant::now();
        if text.trim().is_empty() {
            return Ok((None, 0.0, 1.0, 0.0));
        }

        let raw_pieces = self.tokenizer.encode(text);
        let take_start = raw_pieces.len().saturating_sub(MAX_TOKENS - 2);
        let tail = &raw_pieces[take_start..];

        let mut input_ids = Vec::with_capacity(tail.len() + 2);
        input_ids.push(0i64); // <s> in XLM-R
        for &p in tail {
            input_ids.push(if p != 0 { p + 1 } else { 3 });
        }
        input_ids.push(2i64); // </s>

        let seq_len = input_ids.len();
        let attention_mask = vec![1i64; seq_len];
        let token_type_ids = vec![0i64; seq_len];

        let ids_val = Value::from_array(([1usize, seq_len], input_ids))
            .map_err(|e| format!("Tensor input_ids error: {e}"))?;
        let mask_val = Value::from_array(([1usize, seq_len], attention_mask))
            .map_err(|e| format!("Tensor attention_mask error: {e}"))?;
        let types_val = Value::from_array(([1usize, seq_len], token_type_ids))
            .map_err(|e| format!("Tensor token_type_ids error: {e}"))?;

        let outputs = self
            .session
            .run(ort::inputs![
                "input_ids" => ids_val,
                "attention_mask" => mask_val,
                "token_type_ids" => types_val
            ])
            .map_err(|e| format!("ONNX inference error: {e}"))?;

        if outputs.len() == 0 {
            return Err("Missing ONNX output".into());
        }
        let (shape, data) = outputs[0]
            .try_extract_tensor::<f32>()
            .map_err(|e| format!("Output tensor extract error: {e}"))?;

        let hidden_dim = *shape.last().ok_or("Empty output tensor shape")? as usize;
        if seq_len == 0 || hidden_dim == 0 || hidden_dim > data.len() / seq_len {
            return Err("Unexpected ONNX embedding output shape".to_string());
        }

        // Mean-pool across sequence length
        let mut sent_emb = vec![0.0f32; hidden_dim];
        for t in 0..seq_len {
            let base = t * hidden_dim;
            for d in 0..hidden_dim {
                sent_emb[d] += data[base + d];
            }
        }
        let inv = 1.0 / (seq_len as f32);
        for v in &mut sent_emb {
            *v *= inv;
        }

        let head = if kind == "react" {
            &self.react_head
        } else {
            &self.say_head
        };

        if hidden_dim != head.cols {
            return Err("Embedding width does not match gesture classifier".into());
        }
        let (mv, conf, none_prob) = classify_embedding(&sent_emb, head, level_threshold(level));
        let latency_ms = t0.elapsed().as_secs_f64() * 1000.0;

        Ok((mv, conf, none_prob, latency_ms))
    }
}

fn build_head(
    archive: &mut zip::ZipArchive<File>,
    kind: &str,
    labels: Vec<String>,
) -> Result<HeadWeights, String> {
    let (w_shape, weight) = read_npz_array(archive, &format!("{kind}_weight.npy"))?;
    let (_b_shape, bias) = read_npz_array(archive, &format!("{kind}_bias.npy"))?;

    if w_shape.len() != 2 || w_shape[0] != labels.len() || bias.len() != labels.len() {
        return Err(format!("Head shape mismatch for {kind}: {w_shape:?}"));
    }

    let none_index = labels
        .iter()
        .position(|l| l == "none")
        .ok_or_else(|| format!("Missing 'none' label in {kind} head"))?;

    Ok(HeadWeights {
        rows: w_shape[0],
        cols: w_shape[1],
        weight,
        bias,
        labels,
        none_index,
    })
}

// ============================================================================
// Elixir Rustler NIF Bindings (Dirty CPU Scheduler — Never Blocks 50Hz BEAM!)
// ============================================================================

#[cfg(feature = "rustler-bindings")]
mod rustler_bindings {
    use super::*;
    use once_cell::sync::Lazy;
    use rustler::{Env, Term};
    use std::sync::Mutex;

    static CLASSIFIER: Lazy<Mutex<Option<RustGestureClassifier>>> = Lazy::new(|| Mutex::new(None));

    #[rustler::nif(schedule = "DirtyCpu")]
    fn gesture_init(
        lib_path: String,
        onnx_path: String,
        heads_path: String,
        labels_path: String,
        spm_path: String,
        optimized: bool,
    ) -> Result<(usize, usize, f64), String> {
        let (clf, load_ms) = RustGestureClassifier::load(
            &lib_path,
            &onnx_path,
            &heads_path,
            &labels_path,
            &spm_path,
            optimized,
        )?;
        let say_n = clf.say_head.rows;
        let react_n = clf.react_head.rows;

        let mut guard = CLASSIFIER
            .lock()
            .map_err(|_| "Gesture classifier mutex poisoned".to_string())?;
        *guard = Some(clf);

        Ok((say_n, react_n, load_ms))
    }

    #[rustler::nif]
    fn gesture_is_initialized() -> bool {
        CLASSIFIER.lock().map(|g| g.is_some()).unwrap_or(false)
    }

    #[rustler::nif(schedule = "DirtyCpu")]
    fn gesture_predict(
        text: String,
        kind: String,
        level: String,
    ) -> Result<(Option<String>, f64, f64, f64), String> {
        let mut guard = CLASSIFIER
            .lock()
            .map_err(|_| "Gesture classifier mutex poisoned".to_string())?;
        let clf = guard
            .as_mut()
            .ok_or_else(|| "Gesture classifier not initialized".to_string())?;
        clf.predict(&text, &kind, &level)
    }

    fn load(_env: Env, _: Term) -> bool {
        true
    }

    rustler::init!("Elixir.Oira.Voice.GestureNif", load = load);
}

// ============================================================================
// Pure-Rust Unit Tests (Zero external assets required)
// ============================================================================

#[cfg(test)]
mod tests {
    use super::*;

    fn encode_varint(mut v: u64, out: &mut Vec<u8>) {
        loop {
            let mut b = (v & 0x7f) as u8;
            v >>= 7;
            if v != 0 {
                b |= 0x80;
            }
            out.push(b);
            if v == 0 {
                break;
            }
        }
    }

    fn push_piece(proto: &mut Vec<u8>, piece: &str, score: f32, ptype: u64) {
        let mut entry = Vec::new();
        // field 1 (piece, wire 2)
        entry.push((1 << 3) | 2);
        encode_varint(piece.len() as u64, &mut entry);
        entry.extend_from_slice(piece.as_bytes());
        // field 2 (score, wire 5)
        entry.push((2 << 3) | 5);
        entry.extend_from_slice(&score.to_le_bytes());
        // field 3 (type, wire 0)
        entry.push((3 << 3) | 0);
        encode_varint(ptype, &mut entry);

        proto.push((1 << 3) | 2);
        encode_varint(entry.len() as u64, proto);
        proto.extend_from_slice(&entry);
    }

    #[test]
    fn test_unigram_viterbi_tokenizer() {
        let mut proto = Vec::new();
        push_piece(&mut proto, "<unk>", 0.0, 2);
        push_piece(&mut proto, "<s>", 0.0, 3);
        push_piece(&mut proto, "</s>", 0.0, 3);
        push_piece(&mut proto, "▁Hola", -2.0, 1);
        push_piece(&mut proto, "▁Oira", -2.5, 1);
        push_piece(&mut proto, "!", -1.5, 1);
        push_piece(&mut proto, "▁", -5.0, 1);

        let tok = UnigramTokenizer::from_protobuf_bytes(&proto).expect("parse proto");
        assert_eq!(tok.encode("Hola Oira!"), vec![3, 4, 5]);
    }

    #[test]
    fn test_npy_parser_and_classification() {
        let mut npy = Vec::new();
        npy.extend_from_slice(b"\x93NUMPY\x01\x00");
        let dict = "{'descr': '<f4', 'fortran_order': False, 'shape': (2, 2), }";
        let mut hdr = dict.as_bytes().to_vec();
        while (10 + hdr.len() + 1) % 64 != 0 {
            hdr.push(b' ');
        }
        hdr.push(b'\n');
        npy.extend_from_slice(&(hdr.len() as u16).to_le_bytes());
        npy.extend_from_slice(&hdr);
        for val in [1.0f32, 0.0, 0.0, 1.0] {
            npy.extend_from_slice(&val.to_le_bytes());
        }

        let (shape, floats) = load_npy_f32(&npy).expect("load npy");
        assert_eq!(shape, vec![2, 2]);
        assert_eq!(floats, vec![1.0, 0.0, 0.0, 1.0]);

        let head = HeadWeights {
            rows: 2,
            cols: 2,
            weight: floats,
            bias: vec![0.0, 0.0],
            labels: vec!["amazed1".to_string(), "none".to_string()],
            none_index: 1,
        };
        let (mv, conf, none_prob) = classify_embedding(&[1.0, 0.0], &head, 0.4);
        assert_eq!(mv.as_deref(), Some("amazed1"));
        assert!(conf > 0.99);
        assert!(none_prob < 0.01);
    }
}
