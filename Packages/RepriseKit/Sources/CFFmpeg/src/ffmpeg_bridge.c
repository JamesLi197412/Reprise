#include "CFFmpegBridge.h"

#include <ctype.h>
#include <libavcodec/avcodec.h>
#include <libavfilter/avfilter.h>
#include <libavfilter/buffersink.h>
#include <libavfilter/buffersrc.h>
#include <libavformat/avformat.h>
#include <libavutil/audio_fifo.h>
#include <libavutil/channel_layout.h>
#include <libavutil/dict.h>
#include <libavutil/error.h>
#include <libavutil/hwcontext.h>
#include <libavutil/mathematics.h>
#include <libavutil/opt.h>
#include <libavutil/samplefmt.h>
#include <libswresample/swresample.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define REPRISE_VAD_SAMPLE_RATE 16000
#define REPRISE_VAD_FRAME_SAMPLES 320
#define REPRISE_VAD_FRAME_DURATION_US 20000
#define REPRISE_DISCONTINUITY_THRESHOLD_US 150000

struct RepriseAudioDecoder {
    AVFormatContext *fmt_ctx;
    AVCodecContext *codec_ctx;
    SwrContext *swr_ctx;
    AVAudioFifo *fifo;
    AVPacket *pkt;
    AVFrame *frame;

    AVFilterGraph *filter_graph;
    AVFilterContext *buffersrc_ctx;
    AVFilterContext *buffersink_ctx;
    AVFrame *filter_frame;
    char *filter_desc;
    AVRational filter_sink_time_base;
    int swr_in_sample_rate;

    int stream_index;
    AVRational time_base;
    int64_t file_origin_us;

    bool has_fifo_pts;
    int64_t fifo_head_pts_us;
    bool eof_reached;
    bool flushed_decoder;
    bool flushed_filter;
    bool flushed_resampler;
};

static void write_err(char *buf, size_t len, const char *msg) {
    if (buf != NULL && len > 0) {
        snprintf(buf, len, "%s", msg ? msg : "Unknown FFmpeg error");
    }
}

static bool ascii_ieq(const char *a, const char *b) {
    if (a == NULL || b == NULL) {
        return false;
    }
    while (*a != '\0' && *b != '\0') {
        if (tolower((unsigned char)*a) != tolower((unsigned char)*b)) {
            return false;
        }
        a++;
        b++;
    }
    return *a == '\0' && *b == '\0';
}

static bool language_compatible(const char *expected, const char *actual) {
    if (expected == NULL || expected[0] == '\0' || actual == NULL || actual[0] == '\0') {
        return true;
    }
    if (ascii_ieq(expected, "und") || ascii_ieq(actual, "und")) {
        return true;
    }
    if (ascii_ieq(expected, actual)) {
        return true;
    }
    // Common ISO-639-1 / ISO-639-2B / 2T prefix equivalence (e.g., "en"/"eng", "de"/"deu"/"ger")
    if (strlen(expected) >= 2 && strlen(actual) >= 2 &&
        tolower((unsigned char)expected[0]) == tolower((unsigned char)actual[0]) &&
        tolower((unsigned char)expected[1]) == tolower((unsigned char)actual[1])) {
        return true;
    }
    if ((ascii_ieq(expected, "de") || ascii_ieq(expected, "deu") || ascii_ieq(expected, "ger")) &&
        (ascii_ieq(actual, "de") || ascii_ieq(actual, "deu") || ascii_ieq(actual, "ger"))) {
        return true;
    }
    if ((ascii_ieq(expected, "fr") || ascii_ieq(expected, "fra") || ascii_ieq(expected, "fre")) &&
        (ascii_ieq(actual, "fr") || ascii_ieq(actual, "fra") || ascii_ieq(actual, "fre"))) {
        return true;
    }
    return false;
}

static bool codec_compatible(const char *expected, const char *actual) {
    if (expected == NULL || expected[0] == '\0' || actual == NULL || actual[0] == '\0') {
        return true;
    }
    if (ascii_ieq(expected, actual)) {
        return true;
    }
    // mpv sometimes reports codec aliases (e.g. "dts" vs "dca", "aac" vs "aac_latm", "pcm_*" families)
    if ((ascii_ieq(expected, "dts") && ascii_ieq(actual, "dca")) ||
        (ascii_ieq(expected, "dca") && ascii_ieq(actual, "dts"))) {
        return true;
    }
    if (strncasecmp(expected, "pcm", 3) == 0 && strncasecmp(actual, "pcm", 3) == 0) {
        return true;
    }
    if (strncasecmp(expected, actual, strlen(actual)) == 0 ||
        strncasecmp(actual, expected, strlen(expected)) == 0) {
        return true;
    }
    return false;
}

bool reprise_ffmpeg_has_filter(const char *filter_name) {
    if (filter_name == NULL || filter_name[0] == '\0') {
        return false;
    }
    return avfilter_get_by_name(filter_name) != NULL;
}

bool reprise_ffmpeg_has_videotoolbox(void) {
    enum AVHWDeviceType type = AV_HWDEVICE_TYPE_NONE;
    while ((type = av_hwdevice_iterate_types(type)) != AV_HWDEVICE_TYPE_NONE) {
        if (type == AV_HWDEVICE_TYPE_VIDEOTOOLBOX) {
            return true;
        }
    }
    return false;
}

void reprise_ffmpeg_version_summary(char *out_buf, size_t out_buf_len) {
    if (out_buf == NULL || out_buf_len == 0) {
        return;
    }
    unsigned avf = avformat_version();
    unsigned avc = avcodec_version();
    unsigned swr = swresample_version();
    unsigned flt = avfilter_version();
    snprintf(
        out_buf,
        out_buf_len,
        "libavformat %u.%u.%u / libavcodec %u.%u.%u / libswresample %u.%u.%u / libavfilter %u.%u.%u",
        AV_VERSION_MAJOR(avf), AV_VERSION_MINOR(avf), AV_VERSION_MICRO(avf),
        AV_VERSION_MAJOR(avc), AV_VERSION_MINOR(avc), AV_VERSION_MICRO(avc),
        AV_VERSION_MAJOR(swr), AV_VERSION_MINOR(swr), AV_VERSION_MICRO(swr),
        AV_VERSION_MAJOR(flt), AV_VERSION_MINOR(flt), AV_VERSION_MICRO(flt)
    );
}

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
) {
    if (file_path == NULL || file_path[0] == '\0') {
        write_err(err_buf, err_buf_len, "Empty media path.");
        return NULL;
    }

    av_log_set_level(AV_LOG_QUIET);

    RepriseAudioDecoder *dec = (RepriseAudioDecoder *)calloc(1, sizeof(RepriseAudioDecoder));
    if (dec == NULL) {
        write_err(err_buf, err_buf_len, "Out of memory allocating decoder.");
        return NULL;
    }
    dec->stream_index = -1;

    int ret = avformat_open_input(&dec->fmt_ctx, file_path, NULL, NULL);
    if (ret < 0) {
        char av_err[128] = {0};
        av_strerror(ret, av_err, sizeof(av_err));
        write_err(err_buf, err_buf_len, av_err);
        reprise_audio_decoder_close(dec);
        return NULL;
    }

    ret = avformat_find_stream_info(dec->fmt_ctx, NULL);
    if (ret < 0) {
        write_err(err_buf, err_buf_len, "Could not inspect stream info.");
        reprise_audio_decoder_close(dec);
        return NULL;
    }

    // Strict validation of mpv's ff-index against stream type, codec, language, and channel count.
    if (expected_ff_index < 0 || (unsigned int)expected_ff_index >= dec->fmt_ctx->nb_streams) {
        write_err(err_buf, err_buf_len, "Audio ff-index out of range.");
        reprise_audio_decoder_close(dec);
        return NULL;
    }

    AVStream *stream = dec->fmt_ctx->streams[expected_ff_index];
    if (stream == NULL || stream->codecpar == NULL ||
        stream->codecpar->codec_type != AVMEDIA_TYPE_AUDIO) {
        write_err(err_buf, err_buf_len, "Matched ff-index is not an audio stream.");
        reprise_audio_decoder_close(dec);
        return NULL;
    }

    const AVCodecDescriptor *desc = avcodec_descriptor_get(stream->codecpar->codec_id);
    const char *actual_codec = desc ? desc->name : "";
    int actual_channels = stream->codecpar->ch_layout.nb_channels;
    AVDictionaryEntry *lang_tag = av_dict_get(stream->metadata, "language", NULL, 0);
    const char *actual_lang = lang_tag ? lang_tag->value : "";

    if (!codec_compatible(expected_codec, actual_codec)) {
        write_err(err_buf, err_buf_len, "Audio codec mismatch during ff-index validation.");
        reprise_audio_decoder_close(dec);
        return NULL;
    }
    if (expected_channels > 0 && actual_channels > 0 && expected_channels != actual_channels) {
        write_err(err_buf, err_buf_len, "Audio channel count mismatch during ff-index validation.");
        reprise_audio_decoder_close(dec);
        return NULL;
    }
    if (!language_compatible(expected_language, actual_lang)) {
        write_err(err_buf, err_buf_len, "Audio language mismatch during ff-index validation.");
        reprise_audio_decoder_close(dec);
        return NULL;
    }

    const AVCodec *codec = avcodec_find_decoder(stream->codecpar->codec_id);
    if (codec == NULL) {
        write_err(err_buf, err_buf_len, "No FFmpeg decoder available for audio stream.");
        reprise_audio_decoder_close(dec);
        return NULL;
    }

    dec->codec_ctx = avcodec_alloc_context3(codec);
    if (dec->codec_ctx == NULL) {
        write_err(err_buf, err_buf_len, "Could not allocate audio codec context.");
        reprise_audio_decoder_close(dec);
        return NULL;
    }

    ret = avcodec_parameters_to_context(dec->codec_ctx, stream->codecpar);
    if (ret < 0) {
        write_err(err_buf, err_buf_len, "Could not copy audio codec parameters.");
        reprise_audio_decoder_close(dec);
        return NULL;
    }

    dec->codec_ctx->thread_count = 1;
    ret = avcodec_open2(dec->codec_ctx, codec, NULL);
    if (ret < 0) {
        write_err(err_buf, err_buf_len, "Failed to open audio codec.");
        reprise_audio_decoder_close(dec);
        return NULL;
    }

    // Discard all other streams to avoid wasting I/O and CPU on video/other tracks.
    for (unsigned int i = 0; i < dec->fmt_ctx->nb_streams; i++) {
        if ((int)i != expected_ff_index) {
            dec->fmt_ctx->streams[i]->discard = AVDISCARD_ALL;
        }
    }

    AVChannelLayout out_layout = AV_CHANNEL_LAYOUT_MONO;
    AVChannelLayout in_layout;
    memset(&in_layout, 0, sizeof(in_layout));
    if (dec->codec_ctx->ch_layout.nb_channels > 0) {
        av_channel_layout_copy(&in_layout, &dec->codec_ctx->ch_layout);
    } else {
        av_channel_layout_default(&in_layout, actual_channels > 0 ? actual_channels : 2);
    }

    ret = swr_alloc_set_opts2(
        &dec->swr_ctx,
        &out_layout,
        AV_SAMPLE_FMT_S16,
        REPRISE_VAD_SAMPLE_RATE,
        &in_layout,
        dec->codec_ctx->sample_fmt,
        dec->codec_ctx->sample_rate,
        0,
        NULL
    );
    av_channel_layout_uninit(&in_layout);

    if (ret < 0 || dec->swr_ctx == NULL || swr_init(dec->swr_ctx) < 0) {
        write_err(err_buf, err_buf_len, "Failed to initialize libswresample for 16 kHz mono s16.");
        reprise_audio_decoder_close(dec);
        return NULL;
    }
    dec->swr_in_sample_rate = dec->codec_ctx->sample_rate;

    dec->fifo = av_audio_fifo_alloc(AV_SAMPLE_FMT_S16, 1, REPRISE_VAD_FRAME_SAMPLES * 32);
    dec->pkt = av_packet_alloc();
    dec->frame = av_frame_alloc();
    if (dec->fifo == NULL || dec->pkt == NULL || dec->frame == NULL) {
        write_err(err_buf, err_buf_len, "Failed to allocate audio FIFO or packet/frame buffers.");
        reprise_audio_decoder_close(dec);
        return NULL;
    }

    dec->stream_index = expected_ff_index;
    dec->time_base = stream->time_base;

    int64_t container_start_us = 0;
    if (dec->fmt_ctx->start_time != AV_NOPTS_VALUE) {
        container_start_us = av_rescale_q(dec->fmt_ctx->start_time, AV_TIME_BASE_Q, (AVRational){1, 1000000});
    }
    // Use mpv's reported demuxer-start-time origin when provided, otherwise container start time.
    dec->file_origin_us = (engine_origin_us != INT64_MIN) ? engine_origin_us : container_start_us;

    if (out_info != NULL) {
        memset(out_info, 0, sizeof(*out_info));
        out_info->stream_index = expected_ff_index;
        out_info->channel_count = dec->codec_ctx->ch_layout.nb_channels;
        out_info->sample_rate = dec->codec_ctx->sample_rate;
        out_info->container_start_time_us = container_start_us;
        if (stream->start_time != AV_NOPTS_VALUE) {
            out_info->stream_start_time_us = av_rescale_q(stream->start_time, stream->time_base, (AVRational){1, 1000000});
        }
        if (dec->fmt_ctx->duration != AV_NOPTS_VALUE) {
            out_info->duration_us = av_rescale_q(dec->fmt_ctx->duration, AV_TIME_BASE_Q, (AVRational){1, 1000000});
        }
        snprintf(out_info->codec_name, sizeof(out_info->codec_name), "%s", actual_codec);
        snprintf(out_info->language, sizeof(out_info->language), "%s", actual_lang);
        av_channel_layout_describe(&dec->codec_ctx->ch_layout, out_info->channel_layout, sizeof(out_info->channel_layout));
    }

    return dec;
}

static void decoder_teardown_filter(RepriseAudioDecoder *dec) {
    if (dec->filter_frame != NULL) {
        av_frame_free(&dec->filter_frame);
    }
    if (dec->filter_graph != NULL) {
        avfilter_graph_free(&dec->filter_graph);
    }
    dec->buffersrc_ctx = NULL;
    dec->buffersink_ctx = NULL;
}

static int decoder_rebuild_swr(
    RepriseAudioDecoder *dec,
    const AVChannelLayout *in_layout,
    enum AVSampleFormat in_fmt,
    int in_rate,
    char *err_buf,
    size_t err_buf_len
) {
    SwrContext *new_swr = NULL;
    AVChannelLayout out_layout = AV_CHANNEL_LAYOUT_MONO;
    int ret = swr_alloc_set_opts2(
        &new_swr,
        &out_layout,
        AV_SAMPLE_FMT_S16,
        REPRISE_VAD_SAMPLE_RATE,
        in_layout,
        in_fmt,
        in_rate,
        0,
        NULL
    );
    if (ret < 0 || new_swr == NULL || swr_init(new_swr) < 0) {
        if (new_swr != NULL) {
            swr_free(&new_swr);
        }
        write_err(err_buf, err_buf_len, "Failed to configure libswresample for filtered audio.");
        return -1;
    }
    if (dec->swr_ctx != NULL) {
        swr_free(&dec->swr_ctx);
    }
    dec->swr_ctx = new_swr;
    dec->swr_in_sample_rate = in_rate;
    return 0;
}

static int decoder_configure_filter_internal(
    RepriseAudioDecoder *dec,
    const char *filter_desc,
    char *err_buf,
    size_t err_buf_len
) {
    decoder_teardown_filter(dec);

    if (filter_desc == NULL || filter_desc[0] == '\0') {
        AVChannelLayout in_layout;
        memset(&in_layout, 0, sizeof(in_layout));
        if (dec->codec_ctx->ch_layout.nb_channels > 0) {
            av_channel_layout_copy(&in_layout, &dec->codec_ctx->ch_layout);
        } else {
            av_channel_layout_default(&in_layout, 2);
        }
        int ret = decoder_rebuild_swr(
            dec,
            &in_layout,
            dec->codec_ctx->sample_fmt,
            dec->codec_ctx->sample_rate,
            err_buf,
            err_buf_len
        );
        av_channel_layout_uninit(&in_layout);
        return ret;
    }

    const AVFilter *abuffersrc = avfilter_get_by_name("abuffer");
    const AVFilter *abuffersink = avfilter_get_by_name("abuffersink");
    if (abuffersrc == NULL || abuffersink == NULL) {
        write_err(err_buf, err_buf_len, "FFmpeg abuffer/abuffersink filters unavailable.");
        return -1;
    }

    AVFilterGraph *graph = avfilter_graph_alloc();
    if (graph == NULL) {
        write_err(err_buf, err_buf_len, "Out of memory allocating AVFilterGraph.");
        return -1;
    }
    graph->nb_threads = 1;

    AVChannelLayout in_layout;
    memset(&in_layout, 0, sizeof(in_layout));
    if (dec->codec_ctx->ch_layout.nb_channels > 0) {
        av_channel_layout_copy(&in_layout, &dec->codec_ctx->ch_layout);
    } else {
        av_channel_layout_default(&in_layout, 2);
    }
    char layout_str[128] = {0};
    av_channel_layout_describe(&in_layout, layout_str, sizeof(layout_str));
    av_channel_layout_uninit(&in_layout);

    const char *fmt_name = av_get_sample_fmt_name(dec->codec_ctx->sample_fmt);
    char src_args[512] = {0};
    snprintf(
        src_args,
        sizeof(src_args),
        "time_base=%d/%d:sample_rate=%d:sample_fmt=%s:channel_layout=%s",
        dec->time_base.num > 0 ? dec->time_base.num : 1,
        dec->time_base.den > 0 ? dec->time_base.den : dec->codec_ctx->sample_rate,
        dec->codec_ctx->sample_rate,
        fmt_name ? fmt_name : "fltp",
        layout_str[0] ? layout_str : "stereo"
    );

    AVFilterContext *src_ctx = NULL;
    AVFilterContext *sink_ctx = NULL;
    int ret = avfilter_graph_create_filter(&src_ctx, abuffersrc, "in", src_args, NULL, graph);
    if (ret < 0) {
        char av_err[128] = {0};
        av_strerror(ret, av_err, sizeof(av_err));
        write_err(err_buf, err_buf_len, av_err);
        avfilter_graph_free(&graph);
        return ret;
    }

    ret = avfilter_graph_create_filter(&sink_ctx, abuffersink, "out", NULL, NULL, graph);
    if (ret < 0) {
        char av_err[128] = {0};
        av_strerror(ret, av_err, sizeof(av_err));
        write_err(err_buf, err_buf_len, av_err);
        avfilter_graph_free(&graph);
        return ret;
    }

    AVFilterInOut *outputs = avfilter_inout_alloc();
    AVFilterInOut *inputs = avfilter_inout_alloc();
    if (outputs == NULL || inputs == NULL) {
        avfilter_inout_free(&outputs);
        avfilter_inout_free(&inputs);
        avfilter_graph_free(&graph);
        write_err(err_buf, err_buf_len, "Out of memory allocating filter endpoints.");
        return -1;
    }

    outputs->name = av_strdup("in");
    outputs->filter_ctx = src_ctx;
    outputs->pad_idx = 0;
    outputs->next = NULL;

    inputs->name = av_strdup("out");
    inputs->filter_ctx = sink_ctx;
    inputs->pad_idx = 0;
    inputs->next = NULL;

    ret = avfilter_graph_parse_ptr(graph, filter_desc, &inputs, &outputs, NULL);
    avfilter_inout_free(&inputs);
    avfilter_inout_free(&outputs);
    if (ret < 0) {
        char av_err[128] = {0};
        av_strerror(ret, av_err, sizeof(av_err));
        write_err(err_buf, err_buf_len, av_err);
        avfilter_graph_free(&graph);
        return ret;
    }

    ret = avfilter_graph_config(graph, NULL);
    if (ret < 0) {
        char av_err[128] = {0};
        av_strerror(ret, av_err, sizeof(av_err));
        write_err(err_buf, err_buf_len, av_err);
        avfilter_graph_free(&graph);
        return ret;
    }

    AVChannelLayout sink_layout;
    memset(&sink_layout, 0, sizeof(sink_layout));
    if (av_buffersink_get_ch_layout(sink_ctx, &sink_layout) < 0 || sink_layout.nb_channels <= 0) {
        av_channel_layout_default(&sink_layout, 1);
    }
    enum AVSampleFormat sink_fmt = (enum AVSampleFormat)av_buffersink_get_format(sink_ctx);
    int sink_rate = av_buffersink_get_sample_rate(sink_ctx);
    if (sink_rate <= 0) {
        sink_rate = 48000;
    }

    ret = decoder_rebuild_swr(dec, &sink_layout, sink_fmt, sink_rate, err_buf, err_buf_len);
    av_channel_layout_uninit(&sink_layout);
    if (ret < 0) {
        avfilter_graph_free(&graph);
        return ret;
    }

    dec->filter_frame = av_frame_alloc();
    if (dec->filter_frame == NULL) {
        avfilter_graph_free(&graph);
        write_err(err_buf, err_buf_len, "Out of memory allocating filter output frame.");
        return -1;
    }

    dec->filter_graph = graph;
    dec->buffersrc_ctx = src_ctx;
    dec->buffersink_ctx = sink_ctx;
    dec->filter_sink_time_base = av_buffersink_get_time_base(sink_ctx);
    dec->flushed_filter = false;
    return 0;
}

int reprise_audio_decoder_set_filter_graph(
    RepriseAudioDecoder *dec,
    const char *filter_desc,
    char *err_buf,
    size_t err_buf_len
) {
    if (dec == NULL || dec->codec_ctx == NULL) {
        write_err(err_buf, err_buf_len, "Invalid decoder handle.");
        return -1;
    }

    char *copy = NULL;
    if (filter_desc != NULL && filter_desc[0] != '\0') {
        copy = strdup(filter_desc);
        if (copy == NULL) {
            write_err(err_buf, err_buf_len, "Out of memory copying filter graph.");
            return -1;
        }
    }

    int ret = decoder_configure_filter_internal(dec, copy, err_buf, err_buf_len);
    if (ret < 0) {
        free(copy);
        // Restore unfiltered state cleanly on error.
        decoder_configure_filter_internal(dec, dec->filter_desc, NULL, 0);
        return ret;
    }

    free(dec->filter_desc);
    dec->filter_desc = copy;
    return 0;
}

int reprise_audio_decoder_seek(RepriseAudioDecoder *dec, int64_t target_media_us) {
    if (dec == NULL || dec->fmt_ctx == NULL || dec->codec_ctx == NULL) {
        return -1;
    }

    int64_t raw_target_us = target_media_us + dec->file_origin_us;
    if (raw_target_us < 0) {
        raw_target_us = 0;
    }
    int64_t stream_ts = av_rescale_q(raw_target_us, (AVRational){1, 1000000}, dec->time_base);

    int ret = av_seek_frame(dec->fmt_ctx, dec->stream_index, stream_ts, AVSEEK_FLAG_BACKWARD);
    if (ret < 0) {
        ret = av_seek_frame(dec->fmt_ctx, -1, raw_target_us, AVSEEK_FLAG_BACKWARD);
        if (ret < 0) {
            return ret;
        }
    }

    avcodec_flush_buffers(dec->codec_ctx);
    av_audio_fifo_reset(dec->fifo);
    if (dec->filter_desc != NULL) {
        (void)decoder_configure_filter_internal(dec, dec->filter_desc, NULL, 0);
    } else if (dec->swr_ctx != NULL) {
        swr_init(dec->swr_ctx);
    }

    dec->has_fifo_pts = false;
    dec->fifo_head_pts_us = 0;
    dec->eof_reached = false;
    dec->flushed_decoder = false;
    dec->flushed_filter = false;
    dec->flushed_resampler = false;
    return 0;
}

static int push_resampled_frame(
    RepriseAudioDecoder *dec,
    AVFrame *frame,
    AVRational frame_time_base,
    bool *out_discontinuity
) {
    int in_rate = dec->swr_in_sample_rate > 0 ? dec->swr_in_sample_rate : dec->codec_ctx->sample_rate;
    int64_t delay_samples = swr_get_delay(dec->swr_ctx, REPRISE_VAD_SAMPLE_RATE);
    int max_out_samples = (int)av_rescale_rnd(
        swr_get_delay(dec->swr_ctx, in_rate) + (frame ? frame->nb_samples : 0),
        REPRISE_VAD_SAMPLE_RATE,
        in_rate,
        AV_ROUND_UP
    );
    if (max_out_samples <= 0) {
        return 0;
    }

    int16_t *out_buf = (int16_t *)malloc((size_t)max_out_samples * sizeof(int16_t));
    if (out_buf == NULL) {
        return -1;
    }

    uint8_t *out_planes[1] = { (uint8_t *)out_buf };
    const uint8_t **in_planes = frame ? (const uint8_t **)frame->extended_data : NULL;
    int in_count = frame ? frame->nb_samples : 0;

    int converted = swr_convert(dec->swr_ctx, out_planes, max_out_samples, in_planes, in_count);
    if (converted < 0) {
        free(out_buf);
        return converted;
    }

    if (converted > 0) {
        int existing_fifo = av_audio_fifo_size(dec->fifo);

        if (frame != NULL) {
            int64_t raw_pts = (frame->best_effort_timestamp != AV_NOPTS_VALUE)
                ? frame->best_effort_timestamp
                : frame->pts;
            if (raw_pts != AV_NOPTS_VALUE) {
                int64_t frame_pts_us = av_rescale_q(raw_pts, frame_time_base, (AVRational){1, 1000000}) - dec->file_origin_us;
                int64_t resampler_delay_us = (delay_samples * 1000000LL) / REPRISE_VAD_SAMPLE_RATE;
                int64_t converted_start_pts_us = frame_pts_us - resampler_delay_us;

                if (!dec->has_fifo_pts) {
                    dec->fifo_head_pts_us = converted_start_pts_us - ((int64_t)existing_fifo * 1000000LL) / REPRISE_VAD_SAMPLE_RATE;
                    dec->has_fifo_pts = true;
                } else {
                    int64_t expected_start_pts_us = dec->fifo_head_pts_us + ((int64_t)existing_fifo * 1000000LL) / REPRISE_VAD_SAMPLE_RATE;
                    int64_t drift = converted_start_pts_us - expected_start_pts_us;
                    if (drift < -REPRISE_DISCONTINUITY_THRESHOLD_US || drift > REPRISE_DISCONTINUITY_THRESHOLD_US) {
                        if (out_discontinuity != NULL) {
                            *out_discontinuity = true;
                        }
                        // Re-anchor FIFO timing after discontinuity.
                        av_audio_fifo_reset(dec->fifo);
                        dec->fifo_head_pts_us = converted_start_pts_us;
                    }
                }
            }
        }

        if (av_audio_fifo_realloc(dec->fifo, av_audio_fifo_size(dec->fifo) + converted) < 0) {
            free(out_buf);
            return -1;
        }
        void *fifo_in[1] = { out_buf };
        if (av_audio_fifo_write(dec->fifo, fifo_in, converted) < converted) {
            free(out_buf);
            return -1;
        }
    }

    free(out_buf);
    return converted;
}

static int drain_filter_sink(RepriseAudioDecoder *dec, bool *out_discontinuity) {
    if (dec->buffersink_ctx == NULL || dec->filter_frame == NULL) {
        return 0;
    }
    while (true) {
        int sink_ret = av_buffersink_get_frame(dec->buffersink_ctx, dec->filter_frame);
        if (sink_ret == AVERROR(EAGAIN) || sink_ret == AVERROR_EOF) {
            return sink_ret;
        }
        if (sink_ret < 0) {
            return sink_ret;
        }
        int pushed = push_resampled_frame(dec, dec->filter_frame, dec->filter_sink_time_base, out_discontinuity);
        av_frame_unref(dec->filter_frame);
        if (pushed < 0) {
            return -1;
        }
        if (av_audio_fifo_size(dec->fifo) >= REPRISE_VAD_FRAME_SAMPLES) {
            return 0;
        }
    }
}

int reprise_audio_decoder_read_frame_20ms(
    RepriseAudioDecoder *dec,
    int16_t out_samples[320],
    int64_t *out_pts_us,
    bool *out_discontinuity
) {
    if (dec == NULL || out_samples == NULL || out_pts_us == NULL) {
        return -1;
    }
    if (out_discontinuity != NULL) {
        *out_discontinuity = false;
    }

    while (av_audio_fifo_size(dec->fifo) < REPRISE_VAD_FRAME_SAMPLES) {
        if (dec->filter_graph != NULL) {
            int drain_ret = drain_filter_sink(dec, out_discontinuity);
            if (drain_ret == 0 && av_audio_fifo_size(dec->fifo) >= REPRISE_VAD_FRAME_SAMPLES) {
                break;
            }
            if (drain_ret < 0 && drain_ret != AVERROR(EAGAIN) && drain_ret != AVERROR_EOF) {
                return -1;
            }
        }

        int recv_ret = avcodec_receive_frame(dec->codec_ctx, dec->frame);
        if (recv_ret == 0) {
            if (dec->filter_graph != NULL) {
                if (dec->frame->pts == AV_NOPTS_VALUE && dec->frame->best_effort_timestamp != AV_NOPTS_VALUE) {
                    dec->frame->pts = dec->frame->best_effort_timestamp;
                }
                int add_ret = av_buffersrc_add_frame_flags(dec->buffersrc_ctx, dec->frame, AV_BUFFERSRC_FLAG_KEEP_REF);
                av_frame_unref(dec->frame);
                if (add_ret < 0) {
                    return -1;
                }
                int drain_ret = drain_filter_sink(dec, out_discontinuity);
                if (drain_ret < 0 && drain_ret != AVERROR(EAGAIN) && drain_ret != AVERROR_EOF) {
                    return -1;
                }
            } else {
                int pushed = push_resampled_frame(dec, dec->frame, dec->time_base, out_discontinuity);
                av_frame_unref(dec->frame);
                if (pushed < 0) {
                    return -1;
                }
            }
            continue;
        }

        if (recv_ret == AVERROR_EOF) {
            if (dec->filter_graph != NULL && !dec->flushed_filter) {
                dec->flushed_filter = true;
                (void)av_buffersrc_add_frame_flags(dec->buffersrc_ctx, NULL, 0);
                int drain_ret = drain_filter_sink(dec, out_discontinuity);
                if (drain_ret < 0 && drain_ret != AVERROR(EAGAIN) && drain_ret != AVERROR_EOF) {
                    return -1;
                }
                if (av_audio_fifo_size(dec->fifo) >= REPRISE_VAD_FRAME_SAMPLES) {
                    break;
                }
            }
            if (!dec->flushed_resampler) {
                dec->flushed_resampler = true;
                AVRational tb = dec->filter_graph != NULL ? dec->filter_sink_time_base : dec->time_base;
                int pushed = push_resampled_frame(dec, NULL, tb, out_discontinuity);
                if (pushed < 0) {
                    return -1;
                }
                if (av_audio_fifo_size(dec->fifo) >= REPRISE_VAD_FRAME_SAMPLES) {
                    break;
                }
            }
            return 0;
        }

        if (recv_ret != AVERROR(EAGAIN)) {
            return -1;
        }

        if (dec->flushed_decoder) {
            return 0;
        }

        // Read next packet belonging to the validated audio stream.
        bool sent_packet = false;
        while (!sent_packet) {
            int read_ret = av_read_frame(dec->fmt_ctx, dec->pkt);
            if (read_ret == AVERROR_EOF) {
                dec->eof_reached = true;
                dec->flushed_decoder = true;
                avcodec_send_packet(dec->codec_ctx, NULL);
                sent_packet = true;
                break;
            }
            if (read_ret < 0) {
                return -1;
            }
            if (dec->pkt->stream_index != dec->stream_index) {
                av_packet_unref(dec->pkt);
                continue;
            }
            int send_ret = avcodec_send_packet(dec->codec_ctx, dec->pkt);
            av_packet_unref(dec->pkt);
            if (send_ret < 0 && send_ret != AVERROR(EAGAIN)) {
                return -1;
            }
            sent_packet = true;
        }
    }

    void *fifo_out[1] = { out_samples };
    int read_samples = av_audio_fifo_read(dec->fifo, fifo_out, REPRISE_VAD_FRAME_SAMPLES);
    if (read_samples < REPRISE_VAD_FRAME_SAMPLES) {
        return 0;
    }

    *out_pts_us = dec->has_fifo_pts ? dec->fifo_head_pts_us : 0;
    dec->fifo_head_pts_us += REPRISE_VAD_FRAME_DURATION_US;
    return 1;
}

void reprise_audio_decoder_close(RepriseAudioDecoder *dec) {
    if (dec == NULL) {
        return;
    }
    decoder_teardown_filter(dec);
    free(dec->filter_desc);
    dec->filter_desc = NULL;
    if (dec->frame != NULL) {
        av_frame_free(&dec->frame);
    }
    if (dec->pkt != NULL) {
        av_packet_free(&dec->pkt);
    }
    if (dec->fifo != NULL) {
        av_audio_fifo_free(dec->fifo);
    }
    if (dec->swr_ctx != NULL) {
        swr_free(&dec->swr_ctx);
    }
    if (dec->codec_ctx != NULL) {
        avcodec_free_context(&dec->codec_ctx);
    }
    if (dec->fmt_ctx != NULL) {
        avformat_close_input(&dec->fmt_ctx);
    }
    free(dec);
}

// MARK: - In-Memory Float32 PCM Filter & Decode Helpers (Speech Enhancement Evaluation)

static int append_f32_samples(float **buf, size_t *len, size_t *cap, const float *src, size_t count) {
    if (count == 0) {
        return 0;
    }
    if (*len + count > *cap) {
        size_t new_cap = (*cap == 0) ? 16384 : *cap * 2;
        while (new_cap < *len + count) {
            new_cap *= 2;
        }
        float *resized = (float *)realloc(*buf, new_cap * sizeof(float));
        if (resized == NULL) {
            return -1;
        }
        *buf = resized;
        *cap = new_cap;
    }
    memcpy(*buf + *len, src, count * sizeof(float));
    *len += count;
    return 0;
}

int reprise_audio_filter_pcm_f32(
    const float *in_samples,
    int num_in_samples,
    int sample_rate,
    const char *filter_desc,
    float **out_samples,
    int *out_num_samples,
    char *err_buf,
    size_t err_buf_len
) {
    if (in_samples == NULL || num_in_samples <= 0 || sample_rate <= 0 ||
        out_samples == NULL || out_num_samples == NULL) {
        write_err(err_buf, err_buf_len, "Invalid arguments to reprise_audio_filter_pcm_f32.");
        return -1;
    }
    *out_samples = NULL;
    *out_num_samples = 0;

    av_log_set_level(AV_LOG_QUIET);

    // Bypass cleanly when filter_desc is empty.
    if (filter_desc == NULL || filter_desc[0] == '\0') {
        float *copy = (float *)malloc((size_t)num_in_samples * sizeof(float));
        if (copy == NULL) {
            write_err(err_buf, err_buf_len, "Out of memory copying PCM samples.");
            return -1;
        }
        memcpy(copy, in_samples, (size_t)num_in_samples * sizeof(float));
        *out_samples = copy;
        *out_num_samples = num_in_samples;
        return 0;
    }

    const AVFilter *abuffersrc = avfilter_get_by_name("abuffer");
    const AVFilter *abuffersink = avfilter_get_by_name("abuffersink");
    if (abuffersrc == NULL || abuffersink == NULL) {
        write_err(err_buf, err_buf_len, "FFmpeg abuffer/abuffersink unavailable.");
        return -1;
    }

    AVFilterGraph *graph = avfilter_graph_alloc();
    if (graph == NULL) {
        write_err(err_buf, err_buf_len, "Out of memory allocating filter graph.");
        return -1;
    }
    graph->nb_threads = 1;

    char src_args[256] = {0};
    snprintf(
        src_args,
        sizeof(src_args),
        "time_base=1/%d:sample_rate=%d:sample_fmt=flt:channel_layout=mono",
        sample_rate,
        sample_rate
    );

    AVFilterContext *src_ctx = NULL;
    AVFilterContext *sink_ctx = NULL;
    int ret = avfilter_graph_create_filter(&src_ctx, abuffersrc, "in", src_args, NULL, graph);
    if (ret < 0) {
        avfilter_graph_free(&graph);
        write_err(err_buf, err_buf_len, "Failed to create abuffer.");
        return ret;
    }
    ret = avfilter_graph_create_filter(&sink_ctx, abuffersink, "out", NULL, NULL, graph);
    if (ret < 0) {
        avfilter_graph_free(&graph);
        write_err(err_buf, err_buf_len, "Failed to create abuffersink.");
        return ret;
    }

    // Ensure normalized mono Float32 output at the requested sample rate.
    size_t full_len = strlen(filter_desc) + 128;
    char *full_desc = (char *)malloc(full_len);
    if (full_desc == NULL) {
        avfilter_graph_free(&graph);
        write_err(err_buf, err_buf_len, "Out of memory building filter graph string.");
        return -1;
    }
    snprintf(
        full_desc,
        full_len,
        "%s,aresample=%d,aformat=sample_fmts=flt:channel_layouts=mono",
        filter_desc,
        sample_rate
    );

    AVFilterInOut *outputs = avfilter_inout_alloc();
    AVFilterInOut *inputs = avfilter_inout_alloc();
    if (outputs == NULL || inputs == NULL) {
        free(full_desc);
        avfilter_inout_free(&outputs);
        avfilter_inout_free(&inputs);
        avfilter_graph_free(&graph);
        write_err(err_buf, err_buf_len, "Out of memory allocating filter endpoints.");
        return -1;
    }
    outputs->name = av_strdup("in");
    outputs->filter_ctx = src_ctx;
    outputs->pad_idx = 0;
    outputs->next = NULL;

    inputs->name = av_strdup("out");
    inputs->filter_ctx = sink_ctx;
    inputs->pad_idx = 0;
    inputs->next = NULL;

    ret = avfilter_graph_parse_ptr(graph, full_desc, &inputs, &outputs, NULL);
    free(full_desc);
    avfilter_inout_free(&inputs);
    avfilter_inout_free(&outputs);
    if (ret < 0) {
        char av_err[128] = {0};
        av_strerror(ret, av_err, sizeof(av_err));
        write_err(err_buf, err_buf_len, av_err);
        avfilter_graph_free(&graph);
        return ret;
    }

    ret = avfilter_graph_config(graph, NULL);
    if (ret < 0) {
        char av_err[128] = {0};
        av_strerror(ret, av_err, sizeof(av_err));
        write_err(err_buf, err_buf_len, av_err);
        avfilter_graph_free(&graph);
        return ret;
    }

    AVFrame *in_frame = av_frame_alloc();
    AVFrame *out_frame = av_frame_alloc();
    if (in_frame == NULL || out_frame == NULL) {
        av_frame_free(&in_frame);
        av_frame_free(&out_frame);
        avfilter_graph_free(&graph);
        write_err(err_buf, err_buf_len, "Out of memory allocating AVFrames.");
        return -1;
    }

    float *result_buf = NULL;
    size_t result_len = 0;
    size_t result_cap = 0;

    const int chunk_size = 480; // 10 ms at 48 kHz (RNNoise native frame size)
    int offset = 0;
    while (offset < num_in_samples) {
        int n = num_in_samples - offset;
        if (n > chunk_size) {
            n = chunk_size;
        }
        in_frame->format = AV_SAMPLE_FMT_FLT;
        in_frame->sample_rate = sample_rate;
        av_channel_layout_default(&in_frame->ch_layout, 1);
        // Always supply full 480-sample zero-padded frames so FFmpeg arnndn never reads
        // past a partial trailing frame into uninitialized heap memory.
        in_frame->nb_samples = chunk_size;
        in_frame->pts = offset;

        ret = av_frame_get_buffer(in_frame, 0);
        if (ret < 0) {
            break;
        }
        memset(in_frame->data[0], 0, (size_t)chunk_size * sizeof(float));
        memcpy(in_frame->data[0], in_samples + offset, (size_t)n * sizeof(float));

        ret = av_buffersrc_add_frame_flags(src_ctx, in_frame, 0);
        av_frame_unref(in_frame);
        if (ret < 0) {
            break;
        }

        while (true) {
            int sret = av_buffersink_get_frame(sink_ctx, out_frame);
            if (sret == AVERROR(EAGAIN) || sret == AVERROR_EOF) {
                break;
            }
            if (sret < 0) {
                ret = sret;
                break;
            }
            if (append_f32_samples(&result_buf, &result_len, &result_cap, (const float *)out_frame->data[0], (size_t)out_frame->nb_samples) < 0) {
                av_frame_unref(out_frame);
                ret = -1;
                break;
            }
            av_frame_unref(out_frame);
        }
        if (ret < 0) {
            break;
        }
        offset += n;
    }

    if (ret >= 0) {
        (void)av_buffersrc_add_frame_flags(src_ctx, NULL, 0);
        while (true) {
            int sret = av_buffersink_get_frame(sink_ctx, out_frame);
            if (sret == AVERROR(EAGAIN) || sret == AVERROR_EOF) {
                break;
            }
            if (sret < 0) {
                ret = sret;
                break;
            }
            if (append_f32_samples(&result_buf, &result_len, &result_cap, (const float *)out_frame->data[0], (size_t)out_frame->nb_samples) < 0) {
                av_frame_unref(out_frame);
                ret = -1;
                break;
            }
            av_frame_unref(out_frame);
        }
    }

    av_frame_free(&in_frame);
    av_frame_free(&out_frame);
    avfilter_graph_free(&graph);

    if (ret < 0) {
        free(result_buf);
        write_err(err_buf, err_buf_len, "Audio filter processing failed.");
        return ret;
    }

    *out_samples = result_buf;
    *out_num_samples = (int)result_len;
    return 0;
}

int reprise_audio_decode_file_pcm_f32(
    const char *file_path,
    int stream_index,
    int target_sample_rate,
    float **out_samples,
    int *out_num_samples,
    char *err_buf,
    size_t err_buf_len
) {
    if (file_path == NULL || file_path[0] == '\0' || target_sample_rate <= 0 ||
        out_samples == NULL || out_num_samples == NULL) {
        write_err(err_buf, err_buf_len, "Invalid arguments to reprise_audio_decode_file_pcm_f32.");
        return -1;
    }
    *out_samples = NULL;
    *out_num_samples = 0;

    av_log_set_level(AV_LOG_QUIET);

    AVFormatContext *fmt_ctx = NULL;
    int ret = avformat_open_input(&fmt_ctx, file_path, NULL, NULL);
    if (ret < 0) {
        write_err(err_buf, err_buf_len, "Failed to open audio file.");
        return ret;
    }
    ret = avformat_find_stream_info(fmt_ctx, NULL);
    if (ret < 0) {
        avformat_close_input(&fmt_ctx);
        write_err(err_buf, err_buf_len, "Failed to find stream info.");
        return ret;
    }

    int audio_idx = stream_index;
    if (audio_idx < 0) {
        audio_idx = av_find_best_stream(fmt_ctx, AVMEDIA_TYPE_AUDIO, -1, -1, NULL, 0);
    }
    if (audio_idx < 0 || (unsigned int)audio_idx >= fmt_ctx->nb_streams) {
        avformat_close_input(&fmt_ctx);
        write_err(err_buf, err_buf_len, "No audio stream found.");
        return -1;
    }

    AVStream *stream = fmt_ctx->streams[audio_idx];
    const AVCodec *codec = avcodec_find_decoder(stream->codecpar->codec_id);
    if (codec == NULL) {
        avformat_close_input(&fmt_ctx);
        write_err(err_buf, err_buf_len, "No audio decoder found.");
        return -1;
    }

    AVCodecContext *codec_ctx = avcodec_alloc_context3(codec);
    if (codec_ctx == NULL || avcodec_parameters_to_context(codec_ctx, stream->codecpar) < 0 ||
        avcodec_open2(codec_ctx, codec, NULL) < 0) {
        avcodec_free_context(&codec_ctx);
        avformat_close_input(&fmt_ctx);
        write_err(err_buf, err_buf_len, "Failed to open audio decoder.");
        return -1;
    }

    SwrContext *swr_ctx = NULL;
    AVChannelLayout out_layout = AV_CHANNEL_LAYOUT_MONO;
    AVChannelLayout in_layout;
    memset(&in_layout, 0, sizeof(in_layout));
    if (codec_ctx->ch_layout.nb_channels > 0) {
        av_channel_layout_copy(&in_layout, &codec_ctx->ch_layout);
    } else {
        av_channel_layout_default(&in_layout, 2);
    }
    ret = swr_alloc_set_opts2(
        &swr_ctx,
        &out_layout,
        AV_SAMPLE_FMT_FLT,
        target_sample_rate,
        &in_layout,
        codec_ctx->sample_fmt,
        codec_ctx->sample_rate,
        0,
        NULL
    );
    av_channel_layout_uninit(&in_layout);
    if (ret < 0 || swr_ctx == NULL || swr_init(swr_ctx) < 0) {
        swr_free(&swr_ctx);
        avcodec_free_context(&codec_ctx);
        avformat_close_input(&fmt_ctx);
        write_err(err_buf, err_buf_len, "Failed to initialize resampler.");
        return -1;
    }

    AVPacket *pkt = av_packet_alloc();
    AVFrame *frame = av_frame_alloc();
    float *result_buf = NULL;
    size_t result_len = 0;
    size_t result_cap = 0;
    bool ok = (pkt != NULL && frame != NULL);

    while (ok) {
        int rret = av_read_frame(fmt_ctx, pkt);
        bool eof = (rret == AVERROR_EOF);
        if (rret < 0 && !eof) {
            ok = false;
            break;
        }
        if (!eof) {
            if (pkt->stream_index != audio_idx) {
                av_packet_unref(pkt);
                continue;
            }
            (void)avcodec_send_packet(codec_ctx, pkt);
            av_packet_unref(pkt);
        } else {
            (void)avcodec_send_packet(codec_ctx, NULL);
        }

        while (true) {
            int cret = avcodec_receive_frame(codec_ctx, frame);
            if (cret == AVERROR(EAGAIN) || cret == AVERROR_EOF) {
                break;
            }
            if (cret < 0) {
                ok = false;
                break;
            }
            int max_out = (int)av_rescale_rnd(
                swr_get_delay(swr_ctx, codec_ctx->sample_rate) + frame->nb_samples,
                target_sample_rate,
                codec_ctx->sample_rate,
                AV_ROUND_UP
            );
            if (max_out > 0) {
                float *tmp = (float *)malloc((size_t)max_out * sizeof(float));
                if (tmp == NULL) {
                    ok = false;
                    av_frame_unref(frame);
                    break;
                }
                uint8_t *out_planes[1] = { (uint8_t *)tmp };
                int conv = swr_convert(swr_ctx, out_planes, max_out, (const uint8_t **)frame->extended_data, frame->nb_samples);
                if (conv > 0) {
                    if (append_f32_samples(&result_buf, &result_len, &result_cap, tmp, (size_t)conv) < 0) {
                        ok = false;
                    }
                }
                free(tmp);
            }
            av_frame_unref(frame);
        }

        if (eof) {
            break;
        }
    }

    if (ok) {
        int tail_max = (int)av_rescale_rnd(
            swr_get_delay(swr_ctx, codec_ctx->sample_rate),
            target_sample_rate,
            codec_ctx->sample_rate,
            AV_ROUND_UP
        ) + 64;
        float *tmp = (float *)malloc((size_t)tail_max * sizeof(float));
        if (tmp != NULL) {
            uint8_t *out_planes[1] = { (uint8_t *)tmp };
            int conv = swr_convert(swr_ctx, out_planes, tail_max, NULL, 0);
            if (conv > 0) {
                (void)append_f32_samples(&result_buf, &result_len, &result_cap, tmp, (size_t)conv);
            }
            free(tmp);
        }
    }

    av_frame_free(&frame);
    av_packet_free(&pkt);
    swr_free(&swr_ctx);
    avcodec_free_context(&codec_ctx);
    avformat_close_input(&fmt_ctx);

    if (!ok) {
        free(result_buf);
        write_err(err_buf, err_buf_len, "Failed decoding audio samples.");
        return -1;
    }

    *out_samples = result_buf;
    *out_num_samples = (int)result_len;
    return 0;
}

void reprise_audio_free_buffer(void *ptr) {
    free(ptr);
}
