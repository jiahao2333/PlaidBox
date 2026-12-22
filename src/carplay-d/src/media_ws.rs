//! Zero-copy Annex-B WebCodecs MediaSink & WebSocket broadcaster.
//!
//! `cars-airplay` `ScreenStream` delivers Annex-B (`00 00 00 01`) frames to `MediaSink::on_video_frame`,
//! while `on_video_config` provides the raw `avcC`/`hvcC` configuration box (or Annex-B SPS/PPS).
//! We extract Annex-B SPS/PPS from `avcC`/`hvcC` and ensure every IDR keyframe begins with SPS+PPS
//! so Chromium WebCodecs `VideoDecoder` (configured in Annex-B mode without `description`) decodes
//! cleanly on the very first keyframe and recovers instantly on reconnect or D-gear fallback.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};

use bytes::{BufMut, Bytes, BytesMut};
use cars_airplay::{AudioCodecKind, AudioFormat, AudioStreamId, MediaSink, VideoCodec};
use parking_lot::{Mutex, RwLock};
use tokio::sync::broadcast;

pub const WS_TAG_CODEC_CONFIG: u8 = 0x01;
pub const WS_TAG_VIDEO_FRAME: u8 = 0x02;
pub const WS_TAG_AUDIO_FRAME: u8 = 0x03;

#[derive(Clone, Debug)]
pub struct CachedCodec {
    pub codec: VideoCodec,
    pub codec_string: String,
    pub annex_b_param_sets: Vec<u8>,
}

#[derive(Clone, Debug, serde::Serialize)]
pub struct VideoStatsSnapshot {
    pub stream_active: bool,
    pub codec: String,
    pub frames_total: u64,
    pub keyframes_total: u64,
    pub last_frame_bytes: usize,
    pub has_cached_idr: bool,
    pub audio_packets_total: u64,
    pub audio_desc: String,
}

pub struct WebCodecsMediaSink {
    codec_state: RwLock<CachedCodec>,
    cached_idr: Mutex<Option<Bytes>>,
    recovery_cb: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    stream_active: AtomicBool,
    frames_total: AtomicU64,
    keyframes_total: AtomicU64,
    last_frame_bytes: AtomicU64,
    audio_packets_total: AtomicU64,
    audio_desc: RwLock<String>,
    tx: broadcast::Sender<Bytes>,
}

impl WebCodecsMediaSink {
    pub fn new() -> Arc<Self> {
        let (tx, _) = broadcast::channel(256);
        Arc::new(Self {
            codec_state: RwLock::new(CachedCodec {
                codec: VideoCodec::H264,
                codec_string: "avc1.64002a".to_owned(),
                annex_b_param_sets: Vec::new(),
            }),
            cached_idr: Mutex::new(None),
            recovery_cb: Mutex::new(None),
            stream_active: AtomicBool::new(false),
            frames_total: AtomicU64::new(0),
            keyframes_total: AtomicU64::new(0),
            last_frame_bytes: AtomicU64::new(0),
            audio_packets_total: AtomicU64::new(0),
            audio_desc: RwLock::new(String::new()),
            tx,
        })
    }

    pub fn subscribe(&self) -> broadcast::Receiver<Bytes> {
        self.tx.subscribe()
    }

    pub fn codec_packet(&self) -> Bytes {
        let cs = self.codec_state.read();
        build_codec_packet(cs.codec, &cs.codec_string)
    }

    pub fn cached_idr_packet(&self) -> Option<Bytes> {
        self.cached_idr.lock().clone()
    }

    pub fn request_keyframe(&self) {
        if let Some(cb) = self.recovery_cb.lock().clone() {
            cb();
        }
    }

    /// Push a raw frame packet directly (used by LAN upstream relay bridge).
    pub fn push_relay_packet(&self, packet: Bytes) {
        if packet.first() == Some(&WS_TAG_VIDEO_FRAME) {
            self.stream_active.store(true, Ordering::Release);
            self.frames_total.fetch_add(1, Ordering::Relaxed);
            self.last_frame_bytes.store(packet.len() as u64, Ordering::Relaxed);
            let is_idr = packet.get(1).copied().unwrap_or(0) & 0x01 != 0;
            if is_idr {
                self.keyframes_total.fetch_add(1, Ordering::Relaxed);
                *self.cached_idr.lock() = Some(packet.clone());
            }
        }
        let _ = self.tx.send(packet);
    }

    pub fn clear_stream(&self) {
        self.stream_active.store(false, Ordering::Release);
        *self.cached_idr.lock() = None;
    }

    pub fn stats(&self) -> VideoStatsSnapshot {
        let cs = self.codec_state.read();
        VideoStatsSnapshot {
            stream_active: self.stream_active.load(Ordering::Acquire),
            codec: cs.codec_string.clone(),
            frames_total: self.frames_total.load(Ordering::Relaxed),
            keyframes_total: self.keyframes_total.load(Ordering::Relaxed),
            last_frame_bytes: self.last_frame_bytes.load(Ordering::Relaxed) as usize,
            has_cached_idr: self.cached_idr.lock().is_some(),
            audio_packets_total: self.audio_packets_total.load(Ordering::Relaxed),
            audio_desc: self.audio_desc.read().clone(),
        }
    }
}

impl MediaSink for WebCodecsMediaSink {
    fn on_video_codec(&self, stream_type: i32, codec: VideoCodec) {
        if stream_type != 110 {
            return;
        }
        let mut cs = self.codec_state.write();
        cs.codec = codec;
        cs.codec_string = match codec {
            VideoCodec::H264 => "avc1.64002a".to_owned(),
            VideoCodec::H265 => "hvc1.1.6.L120.B0".to_owned(),
        };
        let pkt = build_codec_packet(cs.codec, &cs.codec_string);
        drop(cs);
        let _ = self.tx.send(pkt);
    }

    fn on_video_config(&self, stream_type: i32, codec_data: &[u8]) {
        if stream_type != 110 || codec_data.is_empty() {
            return;
        }
        let mut cs = self.codec_state.write();
        match cs.codec {
            VideoCodec::H264 => {
                if let Some((codec_str, param_sets)) = parse_avcc_to_annex_b(codec_data) {
                    cs.codec_string = codec_str;
                    cs.annex_b_param_sets = param_sets;
                } else if starts_with_annex_b(codec_data) {
                    cs.annex_b_param_sets = codec_data.to_vec();
                }
            }
            VideoCodec::H265 => {
                if let Some((codec_str, param_sets)) = parse_hvcc_to_annex_b(codec_data) {
                    cs.codec_string = codec_str;
                    cs.annex_b_param_sets = param_sets;
                } else if starts_with_annex_b(codec_data) {
                    cs.annex_b_param_sets = codec_data.to_vec();
                }
            }
        }
        let pkt = build_codec_packet(cs.codec, &cs.codec_string);
        drop(cs);
        let _ = self.tx.send(pkt);
    }

    fn on_video_frame(&self, stream_type: i32, annex_b: Vec<u8>, sender_nanos: u64, _arrival_nanos: u64) {
        if stream_type != 110 || annex_b.is_empty() {
            return;
        }
        let (codec, param_sets) = {
            let cs = self.codec_state.read();
            (cs.codec, cs.annex_b_param_sets.clone())
        };
        let is_hevc = codec == VideoCodec::H265;
        let (is_idr, has_sps) = inspect_annex_b(&annex_b, is_hevc);

        let pts_us = sender_nanos / 1_000;
        let flags: u8 = (if is_idr { 0x01 } else { 0 }) | (if is_hevc { 0x02 } else { 0 });

        let extra = if is_idr && !has_sps && !param_sets.is_empty() {
            param_sets.len()
        } else {
            0
        };
        let mut buf = BytesMut::with_capacity(10 + extra + annex_b.len());
        buf.put_u8(WS_TAG_VIDEO_FRAME);
        buf.put_u8(flags);
        buf.put_u64(pts_us);
        if extra > 0 {
            buf.extend_from_slice(&param_sets);
        }
        buf.extend_from_slice(&annex_b);
        let packet = buf.freeze();

        self.stream_active.store(true, Ordering::Release);
        self.frames_total.fetch_add(1, Ordering::Relaxed);
        self.last_frame_bytes.store(packet.len() as u64, Ordering::Relaxed);
        if is_idr {
            self.keyframes_total.fetch_add(1, Ordering::Relaxed);
            *self.cached_idr.lock() = Some(packet.clone());
        }
        let _ = self.tx.send(packet);
    }

    fn set_video_recovery_handler(&self, stream_type: i32, handler: Option<Arc<dyn Fn() + Send + Sync>>) {
        if stream_type != 110 {
            return;
        }
        *self.recovery_cb.lock() = handler;
    }

    fn on_screen_stream_active(&self, stream_type: i32, active: bool) {
        if stream_type != 110 {
            return;
        }
        self.stream_active.store(active, Ordering::Release);
        if !active {
            *self.cached_idr.lock() = None;
        }
    }

    fn on_audio_started(&self, _id: &AudioStreamId, format: &AudioFormat, _first_sample: u32) {
        *self.audio_desc.write() = format!(
            "{:?} {}Hz {}ch ({})",
            format.codec, format.sample_rate, format.channels, format.audio_type
        );
    }

    fn on_audio_rtp(&self, _id: &AudioStreamId, format: &AudioFormat, rtp: &[u8], _sample: u32) {
        if rtp.len() <= 12 {
            return;
        }
        let csrc_count = usize::from(rtp[0] & 0x0f);
        let hdr_len = 12 + 4 * csrc_count;
        if rtp.len() <= hdr_len {
            return;
        }
        let payload = &rtp[hdr_len..];
        if payload.is_empty() {
            return;
        }
        let codec_id: u8 = match format.codec {
            AudioCodecKind::Lpcm => 0,
            AudioCodecKind::AacLc => 1,
            AudioCodecKind::Opus => 2,
        };
        let channels: u8 = format.channels.clamp(1, 2) as u8;
        let stream_kind: u8 = if format.audio_type == "media" { 0 } else { 1 };
        let mut buf = BytesMut::with_capacity(8 + payload.len());
        buf.put_u8(WS_TAG_AUDIO_FRAME);
        buf.put_u8(codec_id);
        buf.put_u8(channels);
        buf.put_u8(stream_kind);
        buf.put_u32(format.sample_rate);
        buf.extend_from_slice(payload);
        self.audio_packets_total.fetch_add(1, Ordering::Relaxed);
        let _ = self.tx.send(buf.freeze());
    }

    fn on_audio_stopped(&self, _id: &AudioStreamId) {}
}

fn build_codec_packet(codec: VideoCodec, codec_str: &str) -> Bytes {
    let raw = codec_str.as_bytes();
    let mut b = BytesMut::with_capacity(3 + raw.len());
    b.put_u8(WS_TAG_CODEC_CONFIG);
    b.put_u8(if codec == VideoCodec::H265 { 1 } else { 0 });
    b.put_u8(raw.len().min(255) as u8);
    b.extend_from_slice(&raw[..raw.len().min(255)]);
    b.freeze()
}

fn starts_with_annex_b(data: &[u8]) -> bool {
    (data.len() >= 4 && data[0] == 0 && data[1] == 0 && data[2] == 0 && data[3] == 1)
        || (data.len() >= 3 && data[0] == 0 && data[1] == 0 && data[2] == 1)
}

/// Parses an ISO BMFF `avcC` decoder configuration record into `(codec_string, annex_b_sps_pps)`.
pub fn parse_avcc_to_annex_b(data: &[u8]) -> Option<(String, Vec<u8>)> {
    if data.len() < 7 || data[0] != 1 {
        return None;
    }
    let codec_str = format!("avc1.{:02x}{:02x}{:02x}", data[1], data[2], data[3]);
    let mut out = Vec::new();
    let num_sps = (data[5] & 0x1f) as usize;
    let mut pos = 6;
    for _ in 0..num_sps {
        if pos + 2 > data.len() {
            return None;
        }
        let len = u16::from_be_bytes([data[pos], data[pos + 1]]) as usize;
        pos += 2;
        if pos + len > data.len() {
            return None;
        }
        out.extend_from_slice(&[0, 0, 0, 1]);
        out.extend_from_slice(&data[pos..pos + len]);
        pos += len;
    }
    if pos < data.len() {
        let num_pps = data[pos] as usize;
        pos += 1;
        for _ in 0..num_pps {
            if pos + 2 > data.len() {
                break;
            }
            let len = u16::from_be_bytes([data[pos], data[pos + 1]]) as usize;
            pos += 2;
            if pos + len > data.len() {
                break;
            }
            out.extend_from_slice(&[0, 0, 0, 1]);
            out.extend_from_slice(&data[pos..pos + len]);
            pos += len;
        }
    }
    Some((codec_str, out))
}

/// Parses an ISO BMFF `hvcC` configuration record into `(codec_string, annex_b_vps_sps_pps)`.
pub fn parse_hvcc_to_annex_b(data: &[u8]) -> Option<(String, Vec<u8>)> {
    if data.len() < 23 || data[0] != 1 {
        return None;
    }
    let profile_idc = data[1] & 0x1f;
    let level_idc = data[12];
    let codec_str = format!("hvc1.{profile_idc}.6.L{level_idc}.B0");
    let num_arrays = data[22] as usize;
    let mut pos = 23;
    let mut out = Vec::new();
    for _ in 0..num_arrays {
        if pos + 3 > data.len() {
            break;
        }
        let _nalu_type = data[pos] & 0x3f;
        let num_nalus = u16::from_be_bytes([data[pos + 1], data[pos + 2]]) as usize;
        pos += 3;
        for _ in 0..num_nalus {
            if pos + 2 > data.len() {
                break;
            }
            let len = u16::from_be_bytes([data[pos], data[pos + 1]]) as usize;
            pos += 2;
            if pos + len > data.len() {
                break;
            }
            out.extend_from_slice(&[0, 0, 0, 1]);
            out.extend_from_slice(&data[pos..pos + len]);
            pos += len;
        }
    }
    Some((codec_str, out))
}

/// Inspects an Annex-B buffer for IDR slice and SPS presence.
pub fn inspect_annex_b(data: &[u8], is_hevc: bool) -> (bool, bool) {
    let mut is_idr = false;
    let mut has_sps = false;
    let mut i = 0;
    while i + 3 < data.len() {
        let header_pos = if data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1 {
            Some(i + 3)
        } else if i + 4 < data.len() && data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 0 && data[i + 3] == 1 {
            Some(i + 4)
        } else {
            None
        };
        if let Some(hp) = header_pos {
            if hp < data.len() {
                let b = data[hp];
                if is_hevc {
                    let ntype = (b >> 1) & 0x3f;
                    if (16..=21).contains(&ntype) {
                        is_idr = true;
                    } else if ntype == 33 {
                        has_sps = true;
                    }
                } else {
                    let ntype = b & 0x1f;
                    if ntype == 5 {
                        is_idr = true;
                    } else if ntype == 7 {
                        has_sps = true;
                    }
                }
            }
            i = hp;
        } else {
            i += 1;
        }
    }
    (is_idr, has_sps)
}
