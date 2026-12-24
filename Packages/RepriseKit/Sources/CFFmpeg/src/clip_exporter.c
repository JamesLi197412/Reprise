#include "CFFmpegBridge.h"

#include <ctype.h>
#include <libavcodec/avcodec.h>
#include <libavfilter/avfilter.h>
#include <libavfilter/buffersink.h>
#include <libavfilter/buffersrc.h>
#include <libavformat/avformat.h>
#include <libavutil/audio_fifo.h>
#include <libavutil/channel_layout.h>
#include <libavutil/error.h>
#include <libavutil/imgutils.h>
#include <libavutil/mathematics.h>
#include <libavutil/opt.h>
#include <libavutil/pixdesc.h>
#include <libavutil/samplefmt.h>
#include <libswscale/swscale.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void clip_write_err(char *buf, size_t len, const char *msg) {
    if (buf != NULL && len > 0) {
        snprintf(buf, len, "%s", msg ? msg : "Unknown FFmpeg export error");
    }
}

static void clip_write_averr(char *buf, size_t len, const char *prefix, int errnum) {
    if (buf == NULL || len == 0) {
        return;
    }
    char avbuf[128] = {0};
    av_strerror(errnum, avbuf, sizeof(avbuf));
    snprintf(buf, len, "%s: %s", prefix ? prefix : "FFmpeg error", avbuf);
}

static int64_t resolve_origin_us(AVFormatContext *fmt, int64_t engine_origin_us) {
    if (engine_origin_us != INT64_MIN) {
        return engine_origin_us;
    }
    if (fmt != NULL && fmt->start_time != AV_NOPTS_VALUE) {
        return av_rescale_q(fmt->start_time, AV_TIME_BASE_Q, (AVRational){1, 1000000});
    }
    return 0;
}

// MARK: - Preview Frame Extraction (RGBA)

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
) {
    if (file_path == NULL || out_rgba == NULL || out_width == NULL || out_height == NULL) {
        clip_write_err(err_buf, err_buf_len, "Invalid preview extraction arguments.");
        return -1;
    }
    *out_rgba = NULL;
    *out_width = 0;
    *out_height = 0;

    av_log_set_level(AV_LOG_QUIET);

    AVFormatContext *fmt = NULL;
    int ret = avformat_open_input(&fmt, file_path, NULL, NULL);
    if (ret < 0) {
        clip_write_averr(err_buf, err_buf_len, "Could not open media for preview", ret);
        return ret;
    }
    ret = avformat_find_stream_info(fmt, NULL);
    if (ret < 0) {
        avformat_close_input(&fmt);
        clip_write_averr(err_buf, err_buf_len, "Could not inspect media streams", ret);
        return ret;
    }

    int vidx = av_find_best_stream(fmt, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    if (vidx < 0) {
        avformat_close_input(&fmt);
        clip_write_err(err_buf, err_buf_len, "No video stream available for preview.");
        return -1;
    }

    AVStream *vstream = fmt->streams[vidx];
    const AVCodec *vcodec = avcodec_find_decoder(vstream->codecpar->codec_id);
    if (vcodec == NULL) {
        avformat_close_input(&fmt);
        clip_write_err(err_buf, err_buf_len, "No video decoder found for preview.");
        return -1;
    }

    AVCodecContext *vctx = avcodec_alloc_context3(vcodec);
    if (vctx == NULL || avcodec_parameters_to_context(vctx, vstream->codecpar) < 0 ||
        avcodec_open2(vctx, vcodec, NULL) < 0) {
        avcodec_free_context(&vctx);
        avformat_close_input(&fmt);
        clip_write_err(err_buf, err_buf_len, "Could not open video decoder for preview.");
        return -1;
    }

    for (unsigned int i = 0; i < fmt->nb_streams; i++) {
        if ((int)i != vidx) {
            fmt->streams[i]->discard = AVDISCARD_ALL;
        }
    }

    int64_t origin_us = resolve_origin_us(fmt, engine_origin_us);
    int64_t raw_target_us = target_time_us + origin_us;
    if (raw_target_us < 0) {
        raw_target_us = 0;
    }
    int64_t seek_ts = av_rescale_q(raw_target_us, (AVRational){1, 1000000}, vstream->time_base);
    (void)av_seek_frame(fmt, vidx, seek_ts, AVSEEK_FLAG_BACKWARD);
    avcodec_flush_buffers(vctx);

    AVPacket *pkt = av_packet_alloc();
    AVFrame *frame = av_frame_alloc();
    AVFrame *best = av_frame_alloc();
    bool has_best = false;
    int decoded_count = 0;

    while (pkt != NULL && frame != NULL && best != NULL && decoded_count < 160) {
        int rret = av_read_frame(fmt, pkt);
        bool eof = (rret == AVERROR_EOF);
        if (rret < 0 && !eof) {
            break;
        }
        if (!eof) {
            if (pkt->stream_index != vidx) {
                av_packet_unref(pkt);
                continue;
            }
            (void)avcodec_send_packet(vctx, pkt);
            av_packet_unref(pkt);
        } else {
            (void)avcodec_send_packet(vctx, NULL);
        }

        bool reached = false;
        while (true) {
            int cret = avcodec_receive_frame(vctx, frame);
            if (cret == AVERROR(EAGAIN) || cret == AVERROR_EOF) {
                break;
            }
            if (cret < 0) {
                reached = true;
                break;
            }
            decoded_count++;
            av_frame_unref(best);
            if (av_frame_ref(best, frame) == 0) {
                has_best = true;
            }
            int64_t raw_pts = (frame->best_effort_timestamp != AV_NOPTS_VALUE) ? frame->best_effort_timestamp : frame->pts;
            av_frame_unref(frame);
            if (raw_pts != AV_NOPTS_VALUE) {
                int64_t frame_us = av_rescale_q(raw_pts, vstream->time_base, (AVRational){1, 1000000}) - origin_us;
                if (frame_us >= target_time_us - 40000) {
                    reached = true;
                    break;
                }
            } else if (has_best) {
                reached = true;
                break;
            }
        }
        if (reached || eof) {
            break;
        }
    }

    int status = -1;
    if (has_best && best->width > 0 && best->height > 0) {
        int dst_w = best->width;
        int dst_h = best->height;
        double sar = 1.0;
        if (best->sample_aspect_ratio.num > 0 && best->sample_aspect_ratio.den > 0) {
            sar = (double)best->sample_aspect_ratio.num / (double)best->sample_aspect_ratio.den;
        }
        int display_w = (int)(dst_w * sar + 0.5);
        if (display_w <= 0) {
            display_w = dst_w;
        }
        if (max_width > 0 && display_w > max_width) {
            dst_h = (int)((double)dst_h * ((double)max_width / (double)display_w) + 0.5);
            dst_w = max_width;
        } else {
            dst_w = display_w;
        }
        dst_w = (dst_w < 2) ? 2 : (dst_w & ~1);
        dst_h = (dst_h < 2) ? 2 : (dst_h & ~1);

        struct SwsContext *sws = sws_getContext(
            best->width,
            best->height,
            (enum AVPixelFormat)best->format,
            dst_w,
            dst_h,
            AV_PIX_FMT_RGBA,
            SWS_BILINEAR,
            NULL,
            NULL,
            NULL
        );
        if (sws != NULL) {
            size_t total_bytes = (size_t)dst_w * (size_t)dst_h * 4;
            uint8_t *rgba = (uint8_t *)malloc(total_bytes);
            if (rgba != NULL) {
                uint8_t *dst_data[4] = { rgba, NULL, NULL, NULL };
                int dst_linesize[4] = { dst_w * 4, 0, 0, 0 };
                sws_scale(
                    sws,
                    (const uint8_t *const *)best->data,
                    best->linesize,
                    0,
                    best->height,
                    dst_data,
                    dst_linesize
                );
                *out_rgba = rgba;
                *out_width = dst_w;
                *out_height = dst_h;
                status = 0;
            }
            sws_freeContext(sws);
        }
    }

    if (status < 0) {
        clip_write_err(err_buf, err_buf_len, "Could not decode a preview video frame.");
    }

    av_frame_free(&best);
    av_frame_free(&frame);
    av_packet_free(&pkt);
    avcodec_free_context(&vctx);
    avformat_close_input(&fmt);
    return status;
}

// MARK: - Embedded Subtitle Text Extraction

static int strbuf_append(char **buf, size_t *len, size_t *cap, const char *s, size_t slen) {
    if (slen == 0) {
        return 0;
    }
    if (*len + slen + 1 > *cap) {
        size_t new_cap = (*cap == 0) ? 4096 : *cap * 2;
        while (new_cap < *len + slen + 1) {
            new_cap *= 2;
        }
        char *next = (char *)realloc(*buf, new_cap);
        if (next == NULL) {
            return -1;
        }
        *buf = next;
        *cap = new_cap;
    }
    memcpy(*buf + *len, s, slen);
    *len += slen;
    (*buf)[*len] = '\0';
    return 0;
}

static void clean_subtitle_line(const char *raw, bool is_ass, char *out, size_t out_cap) {
    if (raw == NULL || out == NULL || out_cap == 0) {
        return;
    }
    const char *p = raw;
    if (is_ass) {
        // FFmpeg ASS rects follow "ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text" (8 commas)
        // or "Dialogue: Layer,Start,End,Style,Name,MarginL,MarginR,MarginV,Effect,Text" (9 commas).
        int target_commas = (strncasecmp(p, "Dialogue:", 9) == 0) ? 9 : 8;
        int seen = 0;
        const char *scan = p;
        while (*scan != '\0' && seen < target_commas) {
            if (*scan == ',') {
                seen++;
            }
            scan++;
        }
        if (seen == target_commas) {
            p = scan;
        }
    }

    size_t w = 0;
    bool in_brace = false;
    bool in_angle = false;
    bool last_space = true;

    while (*p != '\0' && w + 1 < out_cap) {
        if (*p == '{') {
            in_brace = true;
            p++;
            continue;
        }
        if (*p == '}' && in_brace) {
            in_brace = false;
            p++;
            continue;
        }
        if (in_brace) {
            p++;
            continue;
        }
        if (*p == '<') {
            in_angle = true;
            p++;
            continue;
        }
        if (*p == '>' && in_angle) {
            in_angle = false;
            p++;
            continue;
        }
        if (in_angle) {
            p++;
            continue;
        }
        if (*p == '\\' && (p[1] == 'N' || p[1] == 'n' || p[1] == 'h')) {
            if (!last_space && w + 1 < out_cap) {
                out[w++] = ' ';
                last_space = true;
            }
            p += 2;
            continue;
        }
        if (*p == '\r' || *p == '\n' || *p == '\t') {
            if (!last_space && w + 1 < out_cap) {
                out[w++] = ' ';
                last_space = true;
            }
            p++;
            continue;
        }
        if (*p == ' ') {
            if (!last_space) {
                out[w++] = ' ';
                last_space = true;
            }
            p++;
            continue;
        }
        out[w++] = *p++;
        last_space = false;
    }
    while (w > 0 && out[w - 1] == ' ') {
        w--;
    }
    out[w] = '\0';
}

int reprise_extract_embedded_subtitles_text(
    const char *file_path,
    int stream_index,
    int64_t engine_origin_us,
    char **out_utf8,
    char *err_buf,
    size_t err_buf_len
) {
    if (file_path == NULL || out_utf8 == NULL) {
        clip_write_err(err_buf, err_buf_len, "Invalid subtitle extraction arguments.");
        return -1;
    }
    *out_utf8 = NULL;
    av_log_set_level(AV_LOG_QUIET);

    AVFormatContext *fmt = NULL;
    int ret = avformat_open_input(&fmt, file_path, NULL, NULL);
    if (ret < 0) {
        clip_write_averr(err_buf, err_buf_len, "Could not open media for subtitle extraction", ret);
        return ret;
    }
    ret = avformat_find_stream_info(fmt, NULL);
    if (ret < 0) {
        avformat_close_input(&fmt);
        clip_write_averr(err_buf, err_buf_len, "Could not inspect subtitle streams", ret);
        return ret;
    }

    int sidx = -1;
    if (stream_index >= 0 && (unsigned int)stream_index < fmt->nb_streams) {
        AVStream *cand = fmt->streams[stream_index];
        const AVCodecDescriptor *desc = avcodec_descriptor_get(cand->codecpar->codec_id);
        if (cand->codecpar->codec_type == AVMEDIA_TYPE_SUBTITLE &&
            desc != NULL && (desc->props & AV_CODEC_PROP_TEXT_SUB) != 0) {
            sidx = stream_index;
        }
    }
    if (sidx < 0) {
        for (unsigned int i = 0; i < fmt->nb_streams; i++) {
            AVStream *cand = fmt->streams[i];
            if (cand->codecpar->codec_type != AVMEDIA_TYPE_SUBTITLE) {
                continue;
            }
            const AVCodecDescriptor *desc = avcodec_descriptor_get(cand->codecpar->codec_id);
            if (desc != NULL && (desc->props & AV_CODEC_PROP_TEXT_SUB) != 0) {
                sidx = (int)i;
                break;
            }
        }
    }

    if (sidx < 0) {
        avformat_close_input(&fmt);
        clip_write_err(err_buf, err_buf_len, "No embedded text subtitle track found.");
        return -1;
    }

    AVStream *sstream = fmt->streams[sidx];
    const AVCodec *scodec = avcodec_find_decoder(sstream->codecpar->codec_id);
    if (scodec == NULL) {
        avformat_close_input(&fmt);
        clip_write_err(err_buf, err_buf_len, "No decoder available for embedded subtitle track.");
        return -1;
    }

    AVCodecContext *sctx = avcodec_alloc_context3(scodec);
    if (sctx == NULL || avcodec_parameters_to_context(sctx, sstream->codecpar) < 0 ||
        avcodec_open2(sctx, scodec, NULL) < 0) {
        avcodec_free_context(&sctx);
        avformat_close_input(&fmt);
        clip_write_err(err_buf, err_buf_len, "Could not open subtitle decoder.");
        return -1;
    }

    for (unsigned int i = 0; i < fmt->nb_streams; i++) {
        if ((int)i != sidx) {
            fmt->streams[i]->discard = AVDISCARD_ALL;
        }
    }

    int64_t origin_us = resolve_origin_us(fmt, engine_origin_us);
    AVPacket *pkt = av_packet_alloc();
    char *text_buf = NULL;
    size_t text_len = 0;
    size_t text_cap = 0;
    char cleaned[2048];
    char line_out[2200];

    while (pkt != NULL && av_read_frame(fmt, pkt) >= 0) {
        if (pkt->stream_index != sidx) {
            av_packet_unref(pkt);
            continue;
        }
        AVSubtitle sub;
        memset(&sub, 0, sizeof(sub));
        int got_sub = 0;
        int dret = avcodec_decode_subtitle2(sctx, &sub, &got_sub, pkt);
        if (dret >= 0 && got_sub) {
            int64_t start_us = 0;
            if (pkt->pts != AV_NOPTS_VALUE) {
                start_us = av_rescale_q(pkt->pts, sstream->time_base, (AVRational){1, 1000000}) - origin_us;
            } else if (sub.pts != AV_NOPTS_VALUE) {
                start_us = sub.pts - origin_us;
            }
            if (start_us < 0) {
                start_us = 0;
            }
            int total_sec = (int)(start_us / 1000000LL);
            int hrs = total_sec / 3600;
            int mins = (total_sec % 3600) / 60;
            int secs = total_sec % 60;

            for (unsigned int r = 0; r < sub.num_rects; r++) {
                AVSubtitleRect *rect = sub.rects[r];
                if (rect == NULL) {
                    continue;
                }
                cleaned[0] = '\0';
                if (rect->type == SUBTITLE_ASS && rect->ass != NULL) {
                    clean_subtitle_line(rect->ass, true, cleaned, sizeof(cleaned));
                } else if (rect->type == SUBTITLE_TEXT && rect->text != NULL) {
                    clean_subtitle_line(rect->text, false, cleaned, sizeof(cleaned));
                }
                if (cleaned[0] != '\0') {
                    int n = 0;
                    if (hrs > 0) {
                        n = snprintf(line_out, sizeof(line_out), "[%d:%02d:%02d] %s\n", hrs, mins, secs, cleaned);
                    } else {
                        n = snprintf(line_out, sizeof(line_out), "[%02d:%02d] %s\n", mins, secs, cleaned);
                    }
                    if (n > 0) {
                        (void)strbuf_append(&text_buf, &text_len, &text_cap, line_out, (size_t)n);
                    }
                }
            }
            avsubtitle_free(&sub);
        }
        av_packet_unref(pkt);
    }

    av_packet_free(&pkt);
    avcodec_free_context(&sctx);
    avformat_close_input(&fmt);

    if (text_buf == NULL || text_len == 0) {
        free(text_buf);
        clip_write_err(err_buf, err_buf_len, "Subtitle track contained no readable dialogue lines.");
        return -1;
    }

    *out_utf8 = text_buf;
    return 0;
}

// MARK: - In-Process Clipping, Compression & Redaction Exporter

static int drain_encoder_packets(
    AVCodecContext *enc,
    AVFormatContext *ofmt,
    AVStream *ost,
    AVPacket *opkt
) {
    while (true) {
        int ret = avcodec_receive_packet(enc, opkt);
        if (ret == AVERROR(EAGAIN) || ret == AVERROR_EOF) {
            return 0;
        }
        if (ret < 0) {
            return ret;
        }
        av_packet_rescale_ts(opkt, enc->time_base, ost->time_base);
        opkt->stream_index = ost->index;
        ret = av_interleaved_write_frame(ofmt, opkt);
        av_packet_unref(opkt);
        if (ret < 0) {
            return ret;
        }
    }
}

static AVCodecContext *open_video_encoder(
    int video_codec_kind,
    int width,
    int height,
    AVRational framerate,
    int64_t bitrate_bps,
    bool global_header,
    char *err_buf,
    size_t err_buf_len
) {
    const char *candidates[3] = { NULL, NULL, NULL };
    if (video_codec_kind == 1) {
        candidates[0] = "hevc_videotoolbox";
        candidates[1] = "h264_videotoolbox";
        candidates[2] = "libx264";
    } else {
        candidates[0] = "h264_videotoolbox";
        candidates[1] = "libx264";
        candidates[2] = NULL;
    }

    int fps_num = (framerate.num > 0 && framerate.den > 0) ? framerate.num : 30;
    int fps_den = (framerate.num > 0 && framerate.den > 0) ? framerate.den : 1;
    if ((double)fps_num / (double)fps_den > 120.0 || (double)fps_num / (double)fps_den < 1.0) {
        fps_num = 30;
        fps_den = 1;
    }

    for (int i = 0; i < 3 && candidates[i] != NULL; i++) {
        const AVCodec *codec = avcodec_find_encoder_by_name(candidates[i]);
        if (codec == NULL) {
            continue;
        }
        AVCodecContext *ctx = avcodec_alloc_context3(codec);
        if (ctx == NULL) {
            continue;
        }
        ctx->width = width;
        ctx->height = height;
        ctx->pix_fmt = AV_PIX_FMT_YUV420P;
        ctx->time_base = (AVRational){1, 90000};
        ctx->framerate = (AVRational){fps_num, fps_den};
        ctx->bit_rate = bitrate_bps > 0 ? bitrate_bps : 3500000;
        ctx->gop_size = (int)((double)fps_num / (double)fps_den * 2.0);
        if (ctx->gop_size < 12) {
            ctx->gop_size = 24;
        }
        ctx->max_b_frames = 0;
        if (global_header) {
            ctx->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
        }

        if (strcmp(candidates[i], "hevc_videotoolbox") == 0) {
            ctx->codec_tag = MKTAG('h', 'v', 'c', '1');
            av_opt_set(ctx->priv_data, "allow_sw", "1", 0);
        } else if (strcmp(candidates[i], "h264_videotoolbox") == 0) {
            av_opt_set(ctx->priv_data, "allow_sw", "1", 0);
            av_opt_set(ctx->priv_data, "profile", "high", 0);
        } else if (strcmp(candidates[i], "libx264") == 0) {
            av_opt_set(ctx->priv_data, "preset", "veryfast", 0);
            av_opt_set(ctx->priv_data, "tune", "zerolatency", 0);
        }

        if (avcodec_open2(ctx, codec, NULL) == 0) {
            return ctx;
        }
        avcodec_free_context(&ctx);
    }

    clip_write_err(err_buf, err_buf_len, "Could not initialize H.264/HEVC video encoder.");
    return NULL;
}

static AVCodecContext *open_audio_encoder(
    int64_t bitrate_bps,
    bool global_header,
    char *err_buf,
    size_t err_buf_len
) {
    const char *candidates[2] = { "aac_at", "aac" };
    for (int i = 0; i < 2; i++) {
        const AVCodec *codec = avcodec_find_encoder_by_name(candidates[i]);
        if (codec == NULL) {
            continue;
        }
        AVCodecContext *ctx = avcodec_alloc_context3(codec);
        if (ctx == NULL) {
            continue;
        }
        ctx->sample_rate = 48000;
        av_channel_layout_default(&ctx->ch_layout, 2);
        ctx->sample_fmt = (strcmp(candidates[i], "aac_at") == 0) ? AV_SAMPLE_FMT_S16 : AV_SAMPLE_FMT_FLTP;
        ctx->bit_rate = bitrate_bps > 0 ? bitrate_bps : 128000;
        ctx->time_base = (AVRational){1, 48000};
        if (global_header) {
            ctx->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
        }
        if (avcodec_open2(ctx, codec, NULL) == 0) {
            return ctx;
        }
        avcodec_free_context(&ctx);
    }
    clip_write_err(err_buf, err_buf_len, "Could not initialize AAC audio encoder.");
    return NULL;
}

int reprise_export_clip(
    const RepriseClipExportConfig *config,
    RepriseExportProgressCallback progress_cb,
    void *user_data,
    const volatile bool *cancel_flag,
    char *err_buf,
    size_t err_buf_len
) {
    if (config == NULL || config->input_path == NULL || config->output_path == NULL ||
        config->end_us <= config->start_us || (!config->include_video && !config->include_audio)) {
        clip_write_err(err_buf, err_buf_len, "Invalid clip export configuration.");
        return -1;
    }

    av_log_set_level(AV_LOG_QUIET);

    AVFormatContext *ifmt = NULL;
    AVFormatContext *ofmt = NULL;
    AVCodecContext *vdec = NULL;
    AVCodecContext *adec = NULL;
    AVCodecContext *venc = NULL;
    AVCodecContext *aenc = NULL;
    AVFilterGraph *vgraph = NULL;
    AVFilterContext *vsrc = NULL;
    AVFilterContext *vsink = NULL;
    AVFilterGraph *agraph = NULL;
    AVFilterContext *asrc = NULL;
    AVFilterContext *asink = NULL;
    AVAudioFifo *afifo = NULL;
    AVPacket *ipkt = NULL;
    AVPacket *opkt = NULL;
    AVFrame *dframe = NULL;
    AVFrame *fframe = NULL;
    AVFrame *aout_frame = NULL;

    int status = -1;
    int vidx = -1;
    int aidx = -1;
    AVStream *ovst = NULL;
    AVStream *oast = NULL;
    bool wrote_header = false;

    int ret = avformat_open_input(&ifmt, config->input_path, NULL, NULL);
    if (ret < 0) {
        clip_write_averr(err_buf, err_buf_len, "Failed to open input media", ret);
        goto cleanup;
    }
    ret = avformat_find_stream_info(ifmt, NULL);
    if (ret < 0) {
        clip_write_averr(err_buf, err_buf_len, "Failed to inspect input media", ret);
        goto cleanup;
    }

    if (config->include_video) {
        vidx = av_find_best_stream(ifmt, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    }
    if (config->include_audio) {
        if (config->audio_stream_index >= 0 && (unsigned int)config->audio_stream_index < ifmt->nb_streams &&
            ifmt->streams[config->audio_stream_index]->codecpar->codec_type == AVMEDIA_TYPE_AUDIO) {
            aidx = config->audio_stream_index;
        } else {
            aidx = av_find_best_stream(ifmt, AVMEDIA_TYPE_AUDIO, -1, -1, NULL, 0);
        }
    }
    if (vidx < 0 && aidx < 0) {
        clip_write_err(err_buf, err_buf_len, "No matching video or audio stream to export.");
        goto cleanup;
    }

    for (unsigned int i = 0; i < ifmt->nb_streams; i++) {
        if ((int)i != vidx && (int)i != aidx) {
            ifmt->streams[i]->discard = AVDISCARD_ALL;
        }
    }

    // Open decoders
    if (vidx >= 0) {
        AVStream *vst = ifmt->streams[vidx];
        const AVCodec *vc = avcodec_find_decoder(vst->codecpar->codec_id);
        if (vc == NULL) {
            clip_write_err(err_buf, err_buf_len, "Unsupported video codec in source file.");
            goto cleanup;
        }
        vdec = avcodec_alloc_context3(vc);
        if (vdec == NULL || avcodec_parameters_to_context(vdec, vst->codecpar) < 0 ||
            avcodec_open2(vdec, vc, NULL) < 0) {
            clip_write_err(err_buf, err_buf_len, "Could not open source video decoder.");
            goto cleanup;
        }
    }
    if (aidx >= 0) {
        AVStream *ast = ifmt->streams[aidx];
        const AVCodec *ac = avcodec_find_decoder(ast->codecpar->codec_id);
        if (ac == NULL) {
            clip_write_err(err_buf, err_buf_len, "Unsupported audio codec in source file.");
            goto cleanup;
        }
        adec = avcodec_alloc_context3(ac);
        if (adec == NULL || avcodec_parameters_to_context(adec, ast->codecpar) < 0 ||
            avcodec_open2(adec, ac, NULL) < 0) {
            clip_write_err(err_buf, err_buf_len, "Could not open source audio decoder.");
            goto cleanup;
        }
    }

    // Open output container (MP4 / M4A)
    ret = avformat_alloc_output_context2(&ofmt, NULL, NULL, config->output_path);
    if (ret < 0 || ofmt == NULL) {
        ret = avformat_alloc_output_context2(&ofmt, NULL, "mp4", config->output_path);
    }
    if (ret < 0 || ofmt == NULL) {
        clip_write_averr(err_buf, err_buf_len, "Could not create output container", ret);
        goto cleanup;
    }

    bool global_header = (ofmt->oformat->flags & AVFMT_GLOBALHEADER) != 0;

    // Configure video filtergraph & encoder
    if (vidx >= 0) {
        AVStream *ivst = ifmt->streams[vidx];
        vgraph = avfilter_graph_alloc();
        if (vgraph == NULL) {
            clip_write_err(err_buf, err_buf_len, "Out of memory allocating video filtergraph.");
            goto cleanup;
        }

        const AVFilter *bsrc = avfilter_get_by_name("buffer");
        const AVFilter *bsink = avfilter_get_by_name("buffersink");
        AVRational sar = (vdec->sample_aspect_ratio.num > 0 && vdec->sample_aspect_ratio.den > 0)
            ? vdec->sample_aspect_ratio
            : (AVRational){1, 1};
        char vargs[512] = {0};
        snprintf(
            vargs,
            sizeof(vargs),
            "video_size=%dx%d:pix_fmt=%d:time_base=1/1000000:pixel_aspect=%d/%d",
            vdec->width,
            vdec->height,
            vdec->pix_fmt,
            sar.num,
            sar.den
        );

        ret = avfilter_graph_create_filter(&vsrc, bsrc, "in", vargs, NULL, vgraph);
        if (ret < 0) {
            clip_write_averr(err_buf, err_buf_len, "Failed creating video buffer source", ret);
            goto cleanup;
        }
        ret = avfilter_graph_create_filter(&vsink, bsink, "out", NULL, NULL, vgraph);
        if (ret < 0) {
            clip_write_averr(err_buf, err_buf_len, "Failed creating video buffer sink", ret);
            goto cleanup;
        }

        // Compose optional user filtergraph (redaction boxes) + optional downscale + even-dimension yuv420p
        char scale_part[160] = {0};
        if (config->max_video_height > 0 && vdec->height > config->max_video_height) {
            snprintf(
                scale_part,
                sizeof(scale_part),
                "scale=-2:%d:flags=lanczos,setsar=1,format=yuv420p",
                config->max_video_height & ~1
            );
        } else {
            snprintf(scale_part, sizeof(scale_part), "scale=trunc(iw/2)*2:trunc(ih/2)*2,setsar=1,format=yuv420p");
        }

        size_t vdesc_len = (config->video_filter_desc ? strlen(config->video_filter_desc) : 0) + strlen(scale_part) + 16;
        char *vdesc = (char *)malloc(vdesc_len);
        if (vdesc == NULL) {
            clip_write_err(err_buf, err_buf_len, "Out of memory allocating video filter string.");
            goto cleanup;
        }
        if (config->video_filter_desc != NULL && config->video_filter_desc[0] != '\0') {
            snprintf(vdesc, vdesc_len, "%s,%s", config->video_filter_desc, scale_part);
        } else {
            snprintf(vdesc, vdesc_len, "%s", scale_part);
        }

        AVFilterInOut *outputs = avfilter_inout_alloc();
        AVFilterInOut *inputs = avfilter_inout_alloc();
        outputs->name = av_strdup("in");
        outputs->filter_ctx = vsrc;
        outputs->pad_idx = 0;
        outputs->next = NULL;
        inputs->name = av_strdup("out");
        inputs->filter_ctx = vsink;
        inputs->pad_idx = 0;
        inputs->next = NULL;

        ret = avfilter_graph_parse_ptr(vgraph, vdesc, &inputs, &outputs, NULL);
        free(vdesc);
        avfilter_inout_free(&inputs);
        avfilter_inout_free(&outputs);
        if (ret < 0) {
            clip_write_averr(err_buf, err_buf_len, "Failed parsing video redaction filtergraph", ret);
            goto cleanup;
        }
        ret = avfilter_graph_config(vgraph, NULL);
        if (ret < 0) {
            clip_write_averr(err_buf, err_buf_len, "Failed configuring video filtergraph", ret);
            goto cleanup;
        }

        int out_w = av_buffersink_get_w(vsink);
        int out_h = av_buffersink_get_h(vsink);
        AVRational fps = av_guess_frame_rate(ifmt, ivst, NULL);
        venc = open_video_encoder(
            config->video_codec,
            out_w,
            out_h,
            fps,
            config->video_bitrate_bps,
            global_header,
            err_buf,
            err_buf_len
        );
        if (venc == NULL) {
            goto cleanup;
        }

        ovst = avformat_new_stream(ofmt, NULL);
        if (ovst == NULL || avcodec_parameters_from_context(ovst->codecpar, venc) < 0) {
            clip_write_err(err_buf, err_buf_len, "Failed creating output video stream.");
            goto cleanup;
        }
        ovst->time_base = venc->time_base;
        if (venc->codec_tag != 0) {
            ovst->codecpar->codec_tag = venc->codec_tag;
        }
    }

    // Configure audio encoder & filtergraph
    if (aidx >= 0) {
        aenc = open_audio_encoder(config->audio_bitrate_bps, global_header, err_buf, err_buf_len);
        if (aenc == NULL) {
            goto cleanup;
        }

        agraph = avfilter_graph_alloc();
        if (agraph == NULL) {
            clip_write_err(err_buf, err_buf_len, "Out of memory allocating audio filtergraph.");
            goto cleanup;
        }
        const AVFilter *absrc = avfilter_get_by_name("abuffer");
        const AVFilter *absink = avfilter_get_by_name("abuffersink");

        AVChannelLayout in_layout;
        memset(&in_layout, 0, sizeof(in_layout));
        if (adec->ch_layout.nb_channels > 0) {
            av_channel_layout_copy(&in_layout, &adec->ch_layout);
        } else {
            av_channel_layout_default(&in_layout, 2);
        }
        char layout_str[128] = {0};
        av_channel_layout_describe(&in_layout, layout_str, sizeof(layout_str));
        av_channel_layout_uninit(&in_layout);

        const char *in_fmt_name = av_get_sample_fmt_name(adec->sample_fmt);
        char aargs[512] = {0};
        snprintf(
            aargs,
            sizeof(aargs),
            "time_base=1/1000000:sample_rate=%d:sample_fmt=%s:channel_layout=%s",
            adec->sample_rate,
            in_fmt_name ? in_fmt_name : "fltp",
            layout_str[0] ? layout_str : "stereo"
        );

        ret = avfilter_graph_create_filter(&asrc, absrc, "in", aargs, NULL, agraph);
        if (ret < 0) {
            clip_write_averr(err_buf, err_buf_len, "Failed creating audio buffer source", ret);
            goto cleanup;
        }
        ret = avfilter_graph_create_filter(&asink, absink, "out", NULL, NULL, agraph);
        if (ret < 0) {
            clip_write_averr(err_buf, err_buf_len, "Failed creating audio buffer sink", ret);
            goto cleanup;
        }

        const char *enc_fmt_name = av_get_sample_fmt_name(aenc->sample_fmt);
        char norm_tail[160] = {0};
        snprintf(
            norm_tail,
            sizeof(norm_tail),
            "aresample=%d,aformat=sample_fmts=%s:channel_layouts=stereo",
            aenc->sample_rate,
            enc_fmt_name ? enc_fmt_name : "fltp"
        );

        size_t adesc_len = (config->audio_filter_desc ? strlen(config->audio_filter_desc) : 0) + strlen(norm_tail) + 16;
        char *adesc = (char *)malloc(adesc_len);
        if (adesc == NULL) {
            clip_write_err(err_buf, err_buf_len, "Out of memory allocating audio filter string.");
            goto cleanup;
        }
        if (config->audio_filter_desc != NULL && config->audio_filter_desc[0] != '\0') {
            snprintf(adesc, adesc_len, "%s,%s", config->audio_filter_desc, norm_tail);
        } else {
            snprintf(adesc, adesc_len, "%s", norm_tail);
        }

        AVFilterInOut *outputs = avfilter_inout_alloc();
        AVFilterInOut *inputs = avfilter_inout_alloc();
        outputs->name = av_strdup("in");
        outputs->filter_ctx = asrc;
        outputs->pad_idx = 0;
        outputs->next = NULL;
        inputs->name = av_strdup("out");
        inputs->filter_ctx = asink;
        inputs->pad_idx = 0;
        inputs->next = NULL;

        ret = avfilter_graph_parse_ptr(agraph, adesc, &inputs, &outputs, NULL);
        free(adesc);
        avfilter_inout_free(&inputs);
        avfilter_inout_free(&outputs);
        if (ret < 0) {
            clip_write_averr(err_buf, err_buf_len, "Failed parsing audio redaction filtergraph", ret);
            goto cleanup;
        }
        ret = avfilter_graph_config(agraph, NULL);
        if (ret < 0) {
            clip_write_averr(err_buf, err_buf_len, "Failed configuring audio filtergraph", ret);
            goto cleanup;
        }

        oast = avformat_new_stream(ofmt, NULL);
        if (oast == NULL || avcodec_parameters_from_context(oast->codecpar, aenc) < 0) {
            clip_write_err(err_buf, err_buf_len, "Failed creating output audio stream.");
            goto cleanup;
        }
        oast->time_base = aenc->time_base;

        afifo = av_audio_fifo_alloc(aenc->sample_fmt, 2, 48000);
        if (afifo == NULL) {
            clip_write_err(err_buf, err_buf_len, "Out of memory allocating audio FIFO.");
            goto cleanup;
        }
    }

    // Metadata privacy policy
    if (config->strip_metadata) {
        av_dict_free(&ofmt->metadata);
    } else if (ifmt->metadata != NULL) {
        av_dict_copy(&ofmt->metadata, ifmt->metadata, 0);
    }

    if (!(ofmt->oformat->flags & AVFMT_NOFILE)) {
        ret = avio_open(&ofmt->pb, config->output_path, AVIO_FLAG_WRITE);
        if (ret < 0) {
            clip_write_averr(err_buf, err_buf_len, "Could not open output file for writing", ret);
            goto cleanup;
        }
    }

    AVDictionary *mux_opts = NULL;
    av_dict_set(&mux_opts, "movflags", "+faststart", 0);
    ret = avformat_write_header(ofmt, &mux_opts);
    av_dict_free(&mux_opts);
    if (ret < 0) {
        clip_write_averr(err_buf, err_buf_len, "Failed writing output container header", ret);
        goto cleanup;
    }
    wrote_header = true;

    // Seek input slightly before clip start for exact trimming
    int64_t origin_us = resolve_origin_us(ifmt, config->engine_origin_us);
    int64_t raw_start_us = config->start_us + origin_us;
    if (raw_start_us < 0) {
        raw_start_us = 0;
    }
    int64_t seek_ts = av_rescale_q(raw_start_us, (AVRational){1, 1000000}, AV_TIME_BASE_Q);
    (void)av_seek_frame(ifmt, -1, seek_ts, AVSEEK_FLAG_BACKWARD);
    if (vdec != NULL) avcodec_flush_buffers(vdec);
    if (adec != NULL) avcodec_flush_buffers(adec);

    ipkt = av_packet_alloc();
    opkt = av_packet_alloc();
    dframe = av_frame_alloc();
    fframe = av_frame_alloc();
    aout_frame = av_frame_alloc();
    if (ipkt == NULL || opkt == NULL || dframe == NULL || fframe == NULL || aout_frame == NULL) {
        clip_write_err(err_buf, err_buf_len, "Out of memory allocating packet/frame buffers.");
        goto cleanup;
    }

    int64_t clip_duration_us = config->end_us - config->start_us;
    int64_t last_v_pts = -1;
    int64_t audio_sample_pts = 0;
    bool video_done = (vidx < 0);
    bool audio_done = (aidx < 0);
    float last_reported = -1.0f;

    while (!video_done || !audio_done) {
        if (cancel_flag != NULL && *cancel_flag) {
            status = 1;
            goto cleanup;
        }

        int rret = av_read_frame(ifmt, ipkt);
        bool eof = (rret == AVERROR_EOF);
        if (rret < 0 && !eof) {
            clip_write_averr(err_buf, err_buf_len, "Error reading source media", rret);
            goto cleanup;
        }

        // Video stream packet
        if ((!eof && ipkt->stream_index == vidx) || (eof && !video_done)) {
            if (!eof) {
                (void)avcodec_send_packet(vdec, ipkt);
                av_packet_unref(ipkt);
            } else {
                (void)avcodec_send_packet(vdec, NULL);
            }

            while (true) {
                int cret = avcodec_receive_frame(vdec, dframe);
                if (cret == AVERROR(EAGAIN) || cret == AVERROR_EOF) {
                    break;
                }
                if (cret < 0) {
                    break;
                }
                int64_t raw_pts = (dframe->best_effort_timestamp != AV_NOPTS_VALUE) ? dframe->best_effort_timestamp : dframe->pts;
                int64_t media_us = (raw_pts != AV_NOPTS_VALUE)
                    ? av_rescale_q(raw_pts, ifmt->streams[vidx]->time_base, (AVRational){1, 1000000}) - origin_us
                    : config->start_us;

                if (media_us < config->start_us) {
                    av_frame_unref(dframe);
                    continue;
                }
                if (media_us > config->end_us) {
                    av_frame_unref(dframe);
                    video_done = true;
                    break;
                }

                // Rebase PTS to clip-relative microseconds starting at 0
                dframe->pts = media_us - config->start_us;
                if (av_buffersrc_add_frame_flags(vsrc, dframe, AV_BUFFERSRC_FLAG_KEEP_REF) >= 0) {
                    while (av_buffersink_get_frame(vsink, fframe) >= 0) {
                        int64_t enc_pts = av_rescale_q(fframe->pts, (AVRational){1, 1000000}, venc->time_base);
                        if (enc_pts <= last_v_pts) {
                            enc_pts = last_v_pts + 1;
                        }
                        last_v_pts = enc_pts;
                        fframe->pts = enc_pts;
                        fframe->pict_type = AV_PICTURE_TYPE_NONE;

                        if (avcodec_send_frame(venc, fframe) >= 0) {
                            ret = drain_encoder_packets(venc, ofmt, ovst, opkt);
                            if (ret < 0) {
                                av_frame_unref(fframe);
                                av_frame_unref(dframe);
                                clip_write_averr(err_buf, err_buf_len, "Failed writing video frame", ret);
                                goto cleanup;
                            }
                        }
                        av_frame_unref(fframe);
                    }
                }

                if (progress_cb != NULL && clip_duration_us > 0) {
                    float frac = (float)((double)(media_us - config->start_us) / (double)clip_duration_us);
                    if (frac < 0.0f) frac = 0.0f;
                    if (frac > 0.99f) frac = 0.99f;
                    if (frac - last_reported >= 0.02f) {
                        last_reported = frac;
                        progress_cb(frac, user_data);
                    }
                }
                av_frame_unref(dframe);
            }
            if (eof) {
                video_done = true;
            }
        }
        // Audio stream packet
        else if ((!eof && ipkt->stream_index == aidx) || (eof && !audio_done)) {
            if (!eof) {
                (void)avcodec_send_packet(adec, ipkt);
                av_packet_unref(ipkt);
            } else {
                (void)avcodec_send_packet(adec, NULL);
            }

            while (true) {
                int cret = avcodec_receive_frame(adec, dframe);
                if (cret == AVERROR(EAGAIN) || cret == AVERROR_EOF) {
                    break;
                }
                if (cret < 0) {
                    break;
                }
                int64_t raw_pts = (dframe->best_effort_timestamp != AV_NOPTS_VALUE) ? dframe->best_effort_timestamp : dframe->pts;
                int64_t media_us = (raw_pts != AV_NOPTS_VALUE)
                    ? av_rescale_q(raw_pts, ifmt->streams[aidx]->time_base, (AVRational){1, 1000000}) - origin_us
                    : config->start_us;
                int64_t frame_dur_us = (adec->sample_rate > 0)
                    ? ((int64_t)dframe->nb_samples * 1000000LL) / adec->sample_rate
                    : 0;

                if (media_us + frame_dur_us < config->start_us) {
                    av_frame_unref(dframe);
                    continue;
                }
                if (media_us > config->end_us) {
                    av_frame_unref(dframe);
                    audio_done = true;
                    break;
                }

                // Rebase audio frame PTS to clip-relative microseconds so `between(t, s, e)` matches clip time!
                dframe->pts = (media_us >= config->start_us) ? (media_us - config->start_us) : 0;
                if (av_buffersrc_add_frame_flags(asrc, dframe, AV_BUFFERSRC_FLAG_KEEP_REF) >= 0) {
                    while (av_buffersink_get_frame(asink, fframe) >= 0) {
                        if (av_audio_fifo_realloc(afifo, av_audio_fifo_size(afifo) + fframe->nb_samples) >= 0) {
                            (void)av_audio_fifo_write(afifo, (void **)fframe->extended_data, fframe->nb_samples);
                        }
                        av_frame_unref(fframe);

                        int req_size = aenc->frame_size > 0 ? aenc->frame_size : 1024;
                        while (av_audio_fifo_size(afifo) >= req_size) {
                            aout_frame->nb_samples = req_size;
                            av_channel_layout_copy(&aout_frame->ch_layout, &aenc->ch_layout);
                            aout_frame->format = aenc->sample_fmt;
                            aout_frame->sample_rate = aenc->sample_rate;
                            if (av_frame_get_buffer(aout_frame, 0) < 0) {
                                break;
                            }
                            (void)av_audio_fifo_read(afifo, (void **)aout_frame->extended_data, req_size);
                            aout_frame->pts = audio_sample_pts;
                            audio_sample_pts += req_size;

                            if (avcodec_send_frame(aenc, aout_frame) >= 0) {
                                ret = drain_encoder_packets(aenc, ofmt, oast, opkt);
                                if (ret < 0) {
                                    av_frame_unref(aout_frame);
                                    av_frame_unref(dframe);
                                    clip_write_averr(err_buf, err_buf_len, "Failed writing audio packet", ret);
                                    goto cleanup;
                                }
                            }
                            av_frame_unref(aout_frame);
                        }
                    }
                }

                if (vidx < 0 && progress_cb != NULL && clip_duration_us > 0) {
                    float frac = (float)((double)(media_us - config->start_us) / (double)clip_duration_us);
                    if (frac < 0.0f) frac = 0.0f;
                    if (frac > 0.99f) frac = 0.99f;
                    if (frac - last_reported >= 0.02f) {
                        last_reported = frac;
                        progress_cb(frac, user_data);
                    }
                }
                av_frame_unref(dframe);
            }
            if (eof) {
                audio_done = true;
            }
        } else if (!eof) {
            av_packet_unref(ipkt);
        }

        if (eof) {
            break;
        }
    }

    // Flush video filter & encoder
    if (vidx >= 0 && vsrc != NULL && vsink != NULL && venc != NULL) {
        (void)av_buffersrc_add_frame_flags(vsrc, NULL, 0);
        while (av_buffersink_get_frame(vsink, fframe) >= 0) {
            int64_t enc_pts = av_rescale_q(fframe->pts, (AVRational){1, 1000000}, venc->time_base);
            if (enc_pts <= last_v_pts) enc_pts = last_v_pts + 1;
            last_v_pts = enc_pts;
            fframe->pts = enc_pts;
            fframe->pict_type = AV_PICTURE_TYPE_NONE;
            (void)avcodec_send_frame(venc, fframe);
            (void)drain_encoder_packets(venc, ofmt, ovst, opkt);
            av_frame_unref(fframe);
        }
        (void)avcodec_send_frame(venc, NULL);
        (void)drain_encoder_packets(venc, ofmt, ovst, opkt);
    }

    // Flush audio filter, FIFO & encoder
    if (aidx >= 0 && asrc != NULL && asink != NULL && aenc != NULL && afifo != NULL) {
        (void)av_buffersrc_add_frame_flags(asrc, NULL, 0);
        while (av_buffersink_get_frame(asink, fframe) >= 0) {
            if (av_audio_fifo_realloc(afifo, av_audio_fifo_size(afifo) + fframe->nb_samples) >= 0) {
                (void)av_audio_fifo_write(afifo, (void **)fframe->extended_data, fframe->nb_samples);
            }
            av_frame_unref(fframe);
        }
        int rem = av_audio_fifo_size(afifo);
        if (rem > 0) {
            aout_frame->nb_samples = rem;
            av_channel_layout_copy(&aout_frame->ch_layout, &aenc->ch_layout);
            aout_frame->format = aenc->sample_fmt;
            aout_frame->sample_rate = aenc->sample_rate;
            if (av_frame_get_buffer(aout_frame, 0) == 0) {
                (void)av_audio_fifo_read(afifo, (void **)aout_frame->extended_data, rem);
                aout_frame->pts = audio_sample_pts;
                audio_sample_pts += rem;
                (void)avcodec_send_frame(aenc, aout_frame);
                (void)drain_encoder_packets(aenc, ofmt, oast, opkt);
                av_frame_unref(aout_frame);
            }
        }
        (void)avcodec_send_frame(aenc, NULL);
        (void)drain_encoder_packets(aenc, ofmt, oast, opkt);
    }

    ret = av_write_trailer(ofmt);
    if (ret < 0) {
        clip_write_averr(err_buf, err_buf_len, "Failed finalizing output clip", ret);
        goto cleanup;
    }

    if (progress_cb != NULL) {
        progress_cb(1.0f, user_data);
    }
    status = 0;

cleanup:
    if (aout_frame != NULL) av_frame_free(&aout_frame);
    if (fframe != NULL) av_frame_free(&fframe);
    if (dframe != NULL) av_frame_free(&dframe);
    if (opkt != NULL) av_packet_free(&opkt);
    if (ipkt != NULL) av_packet_free(&ipkt);
    if (afifo != NULL) av_audio_fifo_free(afifo);
    if (agraph != NULL) avfilter_graph_free(&agraph);
    if (vgraph != NULL) avfilter_graph_free(&vgraph);
    if (aenc != NULL) avcodec_free_context(&aenc);
    if (venc != NULL) avcodec_free_context(&venc);
    if (adec != NULL) avcodec_free_context(&adec);
    if (vdec != NULL) avcodec_free_context(&vdec);
    if (ofmt != NULL) {
        if (!(ofmt->oformat->flags & AVFMT_NOFILE) && ofmt->pb != NULL) {
            avio_closep(&ofmt->pb);
        }
        avformat_free_context(ofmt);
    }
    if (ifmt != NULL) {
        avformat_close_input(&ifmt);
    }
    // Remove incomplete partial output on error/cancel
    if (status != 0 && wrote_header && config->output_path != NULL) {
        (void)remove(config->output_path);
    }
    return status;
}
