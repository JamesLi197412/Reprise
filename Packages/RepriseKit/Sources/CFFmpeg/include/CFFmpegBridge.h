#ifndef CFFMPEG_BRIDGE_H
#define CFFMPEG_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct RepriseAudioDecoder RepriseAudioDecoder;

typedef struct RepriseAudioStreamInfo {
    int stream_index;
    int channel_count;
    int sample_rate;
    int64_t container_start_time_us;
    int64_t stream_start_time_us;
    int64_t duration_us;
    char codec_name[64];
    char language[32];
    char channel_layout[64];
} RepriseAudioStreamInfo;

/// Checks whether a libavfilter filter with the given name is compiled into the linked FFmpeg.
bool reprise_ffmpeg_has_filter(const char *filter_name);

/// Checks whether the linked FFmpeg supports VideoToolbox hardware decoding.
bool reprise_ffmpeg_has_videotoolbox(void);

/// Writes a human-readable summary of linked FFmpeg library versions into `out_buf`.
void reprise_ffmpeg_version_summary(char *out_buf, size_t out_buf_len);

/// Opens a read-only audio decoder for a specific stream index, validating mpv's `ff-index`
/// against stream type, codec, language, and channel count.
/// Returns NULL if the file cannot be opened or stream validation fails.
RepriseAudioDecoder *reprise_audio_decoder_open(
    const char *file_path,
    int expected_ff_index,
    const char *expected_codec,
    const char *expected_language,
    int expected_channels,
    int64_t engine_origin_us,
    RepriseAudioStreamInfo *out_info,
    char *err_buf,
    size_t err_buf_len
);

/// Seeks the read-only audio decoder to `target_media_us` (in engine-rebased media time).
/// Flushes codec and resampler state. Returns 0 on success, < 0 on failure.
int reprise_audio_decoder_seek(RepriseAudioDecoder *dec, int64_t target_media_us);

/// Decodes and resamples into exactly one 20 ms frame (320 samples) of mono 16 kHz signed 16-bit PCM.
/// Outputs the frame's start timestamp in engine-rebased integer microseconds (`out_pts_us`)
/// and sets `out_discontinuity` to true if a timestamp gap/jump was observed.
/// Returns:
///   1  = produced a valid 320-sample frame
///   0  = reached EOF
///  <0  = decode or resample error (caller must invalidate VAD evidence)
int reprise_audio_decoder_read_frame_20ms(
    RepriseAudioDecoder *dec,
    int16_t out_samples[320],
    int64_t *out_pts_us,
    bool *out_discontinuity
);

/// Attaches an optional FFmpeg `libavfilter` audio filter graph (for example RNNoise `arnndn`)
/// between audio decoding and 16 kHz mono resampling. Passing NULL or "" removes the filter graph.
/// Returns 0 on success, < 0 on failure (leaving the decoder intact).
int reprise_audio_decoder_set_filter_graph(
    RepriseAudioDecoder *dec,
    const char *filter_desc,
    char *err_buf,
    size_t err_buf_len
);

/// Closes the decoder and releases all FFmpeg allocations.
void reprise_audio_decoder_close(RepriseAudioDecoder *dec);

/// Runs an in-memory FFmpeg `libavfilter` graph on mono Float32 PCM samples and returns
/// mono Float32 output at `sample_rate`. Caller must free `*out_samples` via `reprise_audio_free_buffer`.
/// Returns 0 on success, < 0 on failure.
int reprise_audio_filter_pcm_f32(
    const float *in_samples,
    int num_in_samples,
    int sample_rate,
    const char *filter_desc,
    float **out_samples,
    int *out_num_samples,
    char *err_buf,
    size_t err_buf_len
);

/// Decodes the best (or specified `stream_index >= 0`) audio track of a media file to mono Float32 PCM
/// at `target_sample_rate`. Caller must free `*out_samples` via `reprise_audio_free_buffer`.
/// Returns 0 on success, < 0 on failure.
int reprise_audio_decode_file_pcm_f32(
    const char *file_path,
    int stream_index,
    int target_sample_rate,
    float **out_samples,
    int *out_num_samples,
    char *err_buf,
    size_t err_buf_len
);

/// Frees buffers allocated by `reprise_audio_filter_pcm_f32`, `reprise_audio_decode_file_pcm_f32`,
/// `reprise_extract_preview_frame_rgba`, or `reprise_extract_embedded_subtitles_text`.
void reprise_audio_free_buffer(void *ptr);

/// Extracts a single video preview frame near `target_time_us` (engine-rebased microseconds)
/// scaled to fit within `max_width` as tightly-packed 8-bit RGBA pixels.
/// Caller must free `*out_rgba` via `reprise_audio_free_buffer`. Returns 0 on success.
int reprise_extract_preview_frame_rgba(
    const char *file_path,
    int64_t engine_origin_us,
    int64_t target_time_us,
    int max_width,
    uint8_t **out_rgba,
    int *out_width,
    int *out_height,
    char *err_buf,
    size_t err_buf_len
);

/// Extracts plain-text timed lines (`[MM:SS] text\n`) from an embedded text subtitle stream
/// (`stream_index >= 0`, or `-1` for the first text subtitle stream).
/// Caller must free `*out_utf8` via `reprise_audio_free_buffer`. Returns 0 on success.
int reprise_extract_embedded_subtitles_text(
    const char *file_path,
    int stream_index,
    int64_t engine_origin_us,
    char **out_utf8,
    char *err_buf,
    size_t err_buf_len
);

typedef struct RepriseClipExportConfig {
    const char *input_path;
    const char *output_path;
    int64_t engine_origin_us;
    int64_t start_us;
    int64_t end_us;
    /// FFmpeg audio stream index (`-1` auto-selects the best audio stream).
    int audio_stream_index;
    bool include_video;
    bool include_audio;
    /// 0 = H.264, 1 = HEVC
    int video_codec;
    /// Maximum output height (`0` preserves source height).
    int max_video_height;
    int64_t video_bitrate_bps;
    int64_t audio_bitrate_bps;
    /// Optional FFmpeg `libavfilter` video graph (e.g., scale + blur/pixelate/drawbox redaction).
    const char *video_filter_desc;
    /// Optional FFmpeg `libavfilter` audio graph (e.g., clip-relative mute/bleep redaction).
    const char *audio_filter_desc;
    /// Strips all container and stream metadata tags when true.
    bool strip_metadata;
} RepriseClipExportConfig;

typedef void (*RepriseExportProgressCallback)(float fraction, void *user_data);

/// Exports a clipped, compressed, and optionally visually/audio-redacted media clip in-process
/// using bundled FFmpeg + VideoToolbox/AudioToolbox hardware encoders (100% App Sandbox safe).
/// Returns 0 on success, 1 if cancelled, < 0 on error.
int reprise_export_clip(
    const RepriseClipExportConfig *config,
    RepriseExportProgressCallback progress_cb,
    void *user_data,
    const volatile bool *cancel_flag,
    char *err_buf,
    size_t err_buf_len
);

#ifdef __cplusplus
}
#endif

#endif /* CFFMPEG_BRIDGE_H */
