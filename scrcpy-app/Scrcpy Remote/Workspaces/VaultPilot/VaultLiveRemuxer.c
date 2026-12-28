#include "VaultLiveRemuxer.h"

#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/avutil.h>
#include <libavutil/common.h>
#include <libavutil/dict.h>
#include <libavutil/error.h>
#include <libavutil/mathematics.h>

#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void vault_set_err(char *buf, size_t len, const char *prefix, int av_err) {
    if (!buf || len == 0) {
        return;
    }
    if (av_err < 0) {
        char av_msg[AV_ERROR_MAX_STRING_SIZE] = {0};
        av_strerror(av_err, av_msg, sizeof(av_msg));
        snprintf(buf, len, "%s: %s", prefix, av_msg);
    } else {
        snprintf(buf, len, "%s", prefix);
    }
}

static int vault_interrupt_cb(void *opaque) {
    VaultRemuxCancelToken *tok = (VaultRemuxCancelToken *)opaque;
    if (tok && tok->cancelled) {
        return 1;
    }
    return 0;
}

static bool is_hls_ts_compatible_video(enum AVCodecID id) {
    return id == AV_CODEC_ID_H264 ||
           id == AV_CODEC_ID_HEVC ||
           id == AV_CODEC_ID_MPEG2VIDEO ||
           id == AV_CODEC_ID_MPEG1VIDEO;
}

static bool is_hls_ts_compatible_audio(enum AVCodecID id) {
    return id == AV_CODEC_ID_AAC ||
           id == AV_CODEC_ID_MP3 ||
           id == AV_CODEC_ID_MP2 ||
           id == AV_CODEC_ID_AC3 ||
           id == AV_CODEC_ID_EAC3;
}

int vault_live_remux_to_hls(const char *input_url,
                            const char *output_dir,
                            double start_seconds,
                            VaultRemuxCancelToken *cancel_token,
                            double *out_duration_seconds,
                            char *err_buf,
                            size_t err_buf_len) {
    if (!input_url || !output_dir || input_url[0] == '\0' || output_dir[0] == '\0') {
        vault_set_err(err_buf, err_buf_len, "Invalid input URL or output directory", 0);
        return AVERROR(EINVAL);
    }

    char playlist_path[1024] = {0};
    char seg_pattern[1024] = {0};
    snprintf(playlist_path, sizeof(playlist_path), "%s/index.m3u8", output_dir);
    snprintf(seg_pattern, sizeof(seg_pattern), "%s/seg_%%05d.ts", output_dir);

    AVFormatContext *in_ctx = NULL;
    AVFormatContext *out_ctx = NULL;
    AVDictionary *in_opts = NULL;
    AVDictionary *mux_opts = NULL;
    AVPacket *pkt = NULL;
    int ret = 0;

    in_ctx = avformat_alloc_context();
    if (!in_ctx) {
        vault_set_err(err_buf, err_buf_len, "Failed to allocate AVFormatContext", 0);
        return AVERROR(ENOMEM);
    }
    if (cancel_token) {
        in_ctx->interrupt_callback.callback = vault_interrupt_cb;
        in_ctx->interrupt_callback.opaque = cancel_token;
    }

    av_dict_set(&in_opts, "reconnect", "1", 0);
    av_dict_set(&in_opts, "reconnect_streamed", "1", 0);
    av_dict_set(&in_opts, "reconnect_delay_max", "3", 0);
    av_dict_set(&in_opts, "rw_timeout", "20000000", 0);

    ret = avformat_open_input(&in_ctx, input_url, NULL, &in_opts);
    av_dict_free(&in_opts);
    if (ret < 0) {
        if (cancel_token && cancel_token->cancelled) {
            ret = 0;
        } else {
            vault_set_err(err_buf, err_buf_len, "Failed to open media stream", ret);
        }
        goto cleanup;
    }

    ret = avformat_find_stream_info(in_ctx, NULL);
    if (ret < 0) {
        if (cancel_token && cancel_token->cancelled) {
            ret = 0;
        } else {
            vault_set_err(err_buf, err_buf_len, "Failed to inspect media streams", ret);
        }
        goto cleanup;
    }

    if (out_duration_seconds) {
        if (in_ctx->duration > 0 && in_ctx->duration != AV_NOPTS_VALUE) {
            *out_duration_seconds = (double)in_ctx->duration / (double)AV_TIME_BASE;
        } else {
            *out_duration_seconds = 0.0;
        }
    }

    if (start_seconds > 0.5) {
        int64_t seek_ts = (int64_t)(start_seconds * (double)AV_TIME_BASE);
        (void)av_seek_frame(in_ctx, -1, seek_ts, AVSEEK_FLAG_BACKWARD);
    }

    int video_in_idx = av_find_best_stream(in_ctx, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    int audio_in_idx = av_find_best_stream(in_ctx, AVMEDIA_TYPE_AUDIO, -1, video_in_idx, NULL, 0);

    if (video_in_idx >= 0 && !is_hls_ts_compatible_video(in_ctx->streams[video_in_idx]->codecpar->codec_id)) {
        vault_set_err(err_buf, err_buf_len, "Video codec is not compatible with iOS lossless remux; please open in external player", 0);
        ret = AVERROR_DECODER_NOT_FOUND;
        goto cleanup;
    }
    if (audio_in_idx >= 0 && !is_hls_ts_compatible_audio(in_ctx->streams[audio_in_idx]->codecpar->codec_id)) {
        // Unsupported audio (e.g. DTS/Opus/Vorbis): drop audio track instead of failing video playback.
        audio_in_idx = -1;
    }

    if (video_in_idx < 0 && audio_in_idx < 0) {
        vault_set_err(err_buf, err_buf_len, "No iOS-compatible video or audio stream found", 0);
        ret = AVERROR_STREAM_NOT_FOUND;
        goto cleanup;
    }

    ret = avformat_alloc_output_context2(&out_ctx, NULL, "hls", playlist_path);
    if (ret < 0 || !out_ctx) {
        vault_set_err(err_buf, err_buf_len, "Failed to allocate HLS muxer context", ret < 0 ? ret : AVERROR_UNKNOWN);
        if (ret >= 0) ret = AVERROR_UNKNOWN;
        goto cleanup;
    }

    int video_out_idx = -1;
    int audio_out_idx = -1;

    if (video_in_idx >= 0) {
        AVStream *out_v = avformat_new_stream(out_ctx, NULL);
        if (!out_v) {
            ret = AVERROR(ENOMEM);
            goto cleanup;
        }
        ret = avcodec_parameters_copy(out_v->codecpar, in_ctx->streams[video_in_idx]->codecpar);
        if (ret < 0) {
            vault_set_err(err_buf, err_buf_len, "Failed to copy video codec parameters", ret);
            goto cleanup;
        }
        out_v->codecpar->codec_tag = 0;
        out_v->time_base = in_ctx->streams[video_in_idx]->time_base;
        video_out_idx = out_v->index;
    }

    if (audio_in_idx >= 0) {
        AVStream *out_a = avformat_new_stream(out_ctx, NULL);
        if (!out_a) {
            ret = AVERROR(ENOMEM);
            goto cleanup;
        }
        ret = avcodec_parameters_copy(out_a->codecpar, in_ctx->streams[audio_in_idx]->codecpar);
        if (ret < 0) {
            vault_set_err(err_buf, err_buf_len, "Failed to copy audio codec parameters", ret);
            goto cleanup;
        }
        out_a->codecpar->codec_tag = 0;
        out_a->time_base = in_ctx->streams[audio_in_idx]->time_base;
        audio_out_idx = out_a->index;
    }

    av_dict_set(&mux_opts, "hls_time", "4", 0);
    av_dict_set(&mux_opts, "hls_list_size", "0", 0);
    av_dict_set(&mux_opts, "hls_playlist_type", "event", 0);
    av_dict_set(&mux_opts, "hls_flags", "independent_segments+temp_file", 0);
    av_dict_set(&mux_opts, "hls_segment_filename", seg_pattern, 0);

    ret = avformat_write_header(out_ctx, &mux_opts);
    av_dict_free(&mux_opts);
    if (ret < 0) {
        vault_set_err(err_buf, err_buf_len, "Failed to initialize HLS stream header", ret);
        goto cleanup;
    }

    pkt = av_packet_alloc();
    if (!pkt) {
        ret = AVERROR(ENOMEM);
        goto cleanup;
    }

    int64_t last_dts[2] = {AV_NOPTS_VALUE, AV_NOPTS_VALUE};

    while ((ret = av_read_frame(in_ctx, pkt)) >= 0) {
        if (cancel_token && cancel_token->cancelled) {
            av_packet_unref(pkt);
            ret = 0;
            break;
        }

        int out_idx = -1;
        if (pkt->stream_index == video_in_idx) {
            out_idx = video_out_idx;
        } else if (pkt->stream_index == audio_in_idx) {
            out_idx = audio_out_idx;
        } else {
            av_packet_unref(pkt);
            continue;
        }

        AVStream *in_st = in_ctx->streams[pkt->stream_index];
        AVStream *out_st = out_ctx->streams[out_idx];

        if (pkt->dts == AV_NOPTS_VALUE && pkt->pts != AV_NOPTS_VALUE) {
            pkt->dts = pkt->pts;
        } else if (pkt->pts == AV_NOPTS_VALUE && pkt->dts != AV_NOPTS_VALUE) {
            pkt->pts = pkt->dts;
        }

        av_packet_rescale_ts(pkt, in_st->time_base, out_st->time_base);

        if (out_idx >= 0 && out_idx < 2 && pkt->dts != AV_NOPTS_VALUE) {
            if (last_dts[out_idx] != AV_NOPTS_VALUE && pkt->dts <= last_dts[out_idx]) {
                pkt->dts = last_dts[out_idx] + 1;
                if (pkt->pts != AV_NOPTS_VALUE && pkt->pts < pkt->dts) {
                    pkt->pts = pkt->dts;
                }
            }
            last_dts[out_idx] = pkt->dts;
        }

        if (pkt->duration < 0) {
            pkt->duration = 0;
        }
        pkt->stream_index = out_idx;
        pkt->pos = -1;

        int w_ret = av_interleaved_write_frame(out_ctx, pkt);
        av_packet_unref(pkt);
        if (w_ret < 0) {
            if (cancel_token && cancel_token->cancelled) {
                ret = 0;
                break;
            }
            vault_set_err(err_buf, err_buf_len, "Failed writing HLS segment packet", w_ret);
            ret = w_ret;
            goto cleanup;
        }
    }

    if (ret == AVERROR_EOF || (cancel_token && cancel_token->cancelled)) {
        ret = 0;
    } else if (ret < 0) {
        vault_set_err(err_buf, err_buf_len, "Error reading source media stream", ret);
        goto cleanup;
    }

    if (!cancel_token || !cancel_token->cancelled) {
        (void)av_write_trailer(out_ctx);
    }

cleanup:
    if (pkt) av_packet_free(&pkt);
    if (in_ctx) avformat_close_input(&in_ctx);
    if (out_ctx) {
        avformat_free_context(out_ctx);
    }
    return ret;
}
