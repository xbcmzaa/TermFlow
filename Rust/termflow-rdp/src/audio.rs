//! RDPSND 音频输出：把远端 PCM 直接交给 C 回调（Swift 侧 AVAudioEngine 播放）。
//!
//! 线程模型：`RdpsndClientHandler` 在 RDP 会话线程被调用；回调内不持锁，
//! Swift 必须在回调返回前复制 PCM 数据。

use std::borrow::Cow;
use std::sync::Arc;

use ironrdp::rdpsnd::client::RdpsndClientHandler;
use ironrdp::rdpsnd::pdu::{AudioFormat, PitchPdu, VolumePdu, WaveFormat};

use crate::session::Shared;

/// 只声明 16-bit 立体声 PCM，避免引入 ADPCM 等解码依赖。
pub struct AudioBackend {
    shared: Arc<Shared>,
    formats: Vec<AudioFormat>,
}

impl std::fmt::Debug for AudioBackend {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("AudioBackend")
            .field("formats", &self.formats)
            .finish()
    }
}

impl AudioBackend {
    pub fn new(shared: Arc<Shared>) -> Self {
        let pcm = |rate: u32, channels: u16| AudioFormat {
            format: WaveFormat::PCM,
            n_channels: channels,
            n_samples_per_sec: rate,
            n_avg_bytes_per_sec: rate * u32::from(channels) * 2,
            n_block_align: channels * 2,
            bits_per_sample: 16,
            data: None,
        };
        Self {
            shared,
            formats: vec![pcm(48_000, 2), pcm(44_100, 2), pcm(22_050, 2)],
        }
    }
}

impl RdpsndClientHandler for AudioBackend {
    fn get_formats(&self) -> &[AudioFormat] {
        &self.formats
    }

    fn wave(&mut self, format: &AudioFormat, _ts: u32, data: Cow<'_, [u8]>) {
        self.shared
            .emit_audio_pcm(format.n_samples_per_sec, format.n_channels, &data);
    }

    fn set_volume(&mut self, volume: VolumePdu) {
        self.shared
            .emit_audio_volume(volume.volume_left, volume.volume_right);
    }

    fn set_pitch(&mut self, _pitch: PitchPdu) {}

    fn close(&mut self) {
        self.shared.log("rdpsnd closed by server");
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::Config;
    use crate::session::{Callbacks, Shared};

    #[test]
    fn advertises_stereo_pcm16_at_common_rates() {
        let mut config = Config::new(
            "example".into(),
            3389,
            "user".into(),
            None,
            "secret".into(),
            None,
            1280,
            720,
            100,
            0,
            true,
        )
        .expect("valid config");
        config.enable_audio = true;
        let shared = Shared::new(config, Callbacks::default());
        let backend = AudioBackend::new(shared);
        let formats = backend.get_formats();
        assert!(!formats.is_empty());
        assert!(formats.iter().all(|format| {
            format.format == WaveFormat::PCM
                && format.n_channels == 2
                && format.bits_per_sample == 16
        }));
        assert!(formats
            .iter()
            .any(|format| format.n_samples_per_sec == 48_000));
    }
}
