#include "VaultLiveRemuxer.h"

#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/audio_fifo.h>
#include <libavutil/avutil.h>
#include <libavutil/channel_layout.h>
#include <libavutil/common.h>
#include <libavutil/dict.h>
#include <libavutil/error.h>
#include <libavutil/mathematics.h>
#include <libavutil/opt.h>
#include <libswresample/swresample.h>

#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct VaultRemuxCancelToken {
    atomic_int cancelled;
    atomic_long duration_ms;
};

VaultRemuxCancelToken *vault_remux_token_create(void) {
    VaultRemuxCancelToken *tok = (VaultRemuxCancelToken *)calloc(1, sizeof(VaultRemuxCancelToken));
    if (tok) {
        atomic_init(&tok->cancelled, 0);
        atomic_init(&tok->duration_ms, 0);
    }
    return tok;
}

void vault_remux_token_cancel(VaultRemuxCancelToken *token) {
    if (token) {
        atomic_store_explicit(&token->cancelled, 1, memory_order_release);
    }
}

double vault_remux_token_duration(const VaultRemuxCancelToken *token) {
    if (!token) {
        return 0.0;
    }
    long ms = atomic_load_explicit(&token->duration_ms, memory_order_acquire);
    return ms > 0 ? ((double)ms / 1000.0) : 0.0;
}

void vault_remux_token_destroy(VaultRemuxCancelToken *token) {
    free(token);
}

static bool vault_is_cancelled(const VaultRemuxCancelToken *tok) {
    return tok != NULL && atomic_load_explicit(&tok->cancelled, memory_order_acquire) != 0;
}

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
    const VaultRemuxCancelToken *tok = (const VaultRemuxCancelToken *)opaque;
    return vault_is_cancelled(tok) ? 1 : 0;
}

static bool is_hls_ts_compatible_video(enum AVCodecID id) {
    // iOS AVPlayer natively decodes H.264 and HEVC in HLS MPEG-TS via VideoToolbox.
    // Older MPEG-1/MPEG-2 streams are not natively supported by AVPlayer and should prompt external player.
    return id == AV_CODEC_ID_H264 ||
           id == AV_CODEC_ID_HEVC;
}

static bool is_hls_ts_compatible_audio(enum AVCodecID id) {
    return id == AV_CODEC_ID_AAC ||
           id == AV_CODEC_ID_MP3 ||
           id == AV_CODEC_ID_MP2 ||
           id == AV_CODEC_ID_AC3 ||
           id == AV_CODEC_ID_EAC3;
}

typedef struct VaultAudioTranscoder {
    AVCodecContext *dec_ctx;
    AVCodecContext *enc_ctx;
    SwrContext *swr_ctx;
    AVAudioFifo *fifo;
    AVFrame *dec_frame;
    AVFrame *enc_frame;
    AVPacket *enc_pkt;
    AVRational in_time_base;
    int64_t next_pts;
    bool pts_initialized;
    bool initialized;
} VaultAudioTranscoder;

static void audio_transcoder_free(VaultAudioTranscoder *tc) {
    if (!tc) return;
    if (tc->enc_pkt) av_packet_free(&tc->enc_pkt);
    if (tc->enc_frame) av_frame_free(&tc->enc_frame);
    if (tc->dec_frame) av_frame_free(&tc->dec_frame);
    if (tc->fifo) {
        av_audio_fifo_free(tc->fifo);
        tc->fifo = NULL;
    }
    if (tc->swr_ctx) swr_free(&tc->swr_ctx);
    if (tc->enc_ctx) avcodec_free_context(&tc->enc_ctx);
    if (tc->dec_ctx) avcodec_free_context(&tc->dec_ctx);
    tc->initialized = false;
}

static int audio_transcoder_init(VaultAudioTranscoder *tc, AVStream *in_audio_st) {
    memset(tc, 0, sizeof(*tc));
    const AVCodec *dec = avcodec_find_decoder(in_audio_st->codecpar->codec_id);
    // Prefer FFmpeg's built-in native AAC encoder (guarantees AV_SAMPLE_FMT_FLTP),
    // falling back to platform encoder if unavailable.
    const AVCodec *enc = avcodec_find_encoder_by_name("aac");
    if (!enc) {
        enc = avcodec_find_encoder(AV_CODEC_ID_AAC);
    }
    if (!dec || !enc) {
        return AVERROR_DECODER_NOT_FOUND;
    }

    tc->dec_ctx = avcodec_alloc_context3(dec);
    tc->enc_ctx = avcodec_alloc_context3(enc);
    if (!tc->dec_ctx || !tc->enc_ctx) {
        audio_transcoder_free(tc);
        return AVERROR(ENOMEM);
    }

    int ret = avcodec_parameters_to_context(tc->dec_ctx, in_audio_st->codecpar);
    if (ret < 0) {
        audio_transcoder_free(tc);
        return ret;
    }
    ret = avcodec_open2(tc->dec_ctx, dec, NULL);
    if (ret < 0) {
        audio_transcoder_free(tc);
        return ret;
    }

    if (tc->dec_ctx->ch_layout.nb_channels <= 0) {
        av_channel_layout_default(&tc->dec_ctx->ch_layout, 2);
    }
    if (tc->dec_ctx->sample_rate <= 0) {
        tc->dec_ctx->sample_rate = 48000;
    }
    int target_rate = tc->dec_ctx->sample_rate;
    if (target_rate != 44100 && target_rate != 48000) {
        target_rate = 48000;
    }
    av_channel_layout_default(&tc->enc_ctx->ch_layout, 2);
    tc->enc_ctx->sample_rate = target_rate;
    tc->enc_ctx->sample_fmt = AV_SAMPLE_FMT_FLTP;
    tc->enc_ctx->bit_rate = 192000;
    tc->enc_ctx->time_base = (AVRational){1, target_rate};

    ret = avcodec_open2(tc->enc_ctx, enc, NULL);
    if (ret < 0 && strcmp(enc->name, "aac_at") == 0) {
        // Apple AudioToolbox AAC encoder expects S16 interleaved samples.
        tc->enc_ctx->sample_fmt = AV_SAMPLE_FMT_S16;
        ret = avcodec_open2(tc->enc_ctx, enc, NULL);
    }
    if (ret < 0) {
        audio_transcoder_free(tc);
        return ret;
    }

    ret = swr_alloc_set_opts2(
        &tc->swr_ctx,
        &tc->enc_ctx->ch_layout,
        tc->enc_ctx->sample_fmt,
        tc->enc_ctx->sample_rate,
        &tc->dec_ctx->ch_layout,
        tc->dec_ctx->sample_fmt,
        tc->dec_ctx->sample_rate,
        0,
        NULL
    );
    if (ret < 0 || !tc->swr_ctx || swr_init(tc->swr_ctx) < 0) {
        audio_transcoder_free(tc);
        return ret < 0 ? ret : AVERROR_UNKNOWN;
    }

    int frame_size = tc->enc_ctx->frame_size > 0 ? tc->enc_ctx->frame_size : 1024;
    tc->fifo = av_audio_fifo_alloc(tc->enc_ctx->sample_fmt, tc->enc_ctx->ch_layout.nb_channels, frame_size * 4);
    tc->dec_frame = av_frame_alloc();
    tc->enc_frame = av_frame_alloc();
    tc->enc_pkt = av_packet_alloc();
    if (!tc->fifo || !tc->dec_frame || !tc->enc_frame || !tc->enc_pkt) {
        audio_transcoder_free(tc);
        return AVERROR(ENOMEM);
    }

    tc->in_time_base = in_audio_st->time_base;
    tc->next_pts = 0;
    tc->pts_initialized = false;
    tc->initialized = true;
    return 0;
}

static int drain_encoded_audio(VaultAudioTranscoder *tc,
                               AVFormatContext *out_ctx,
                               int audio_out_idx,
                               int64_t *last_dts,
                               bool flush_all) {
    AVStream *out_st = out_ctx->streams[audio_out_idx];
    int frame_size = tc->enc_ctx->frame_size > 0 ? tc->enc_ctx->frame_size : 1024;

    while (av_audio_fifo_size(tc->fifo) >= frame_size || (flush_all && av_audio_fifo_size(tc->fifo) > 0)) {
        int cur_samples = av_audio_fifo_size(tc->fifo);
        if (cur_samples > frame_size) {
            cur_samples = frame_size;
        }
        av_frame_unref(tc->enc_frame);
        tc->enc_frame->nb_samples = cur_samples;
        if (av_channel_layout_copy(&tc->enc_frame->ch_layout, &tc->enc_ctx->ch_layout) < 0) {
            return AVERROR(ENOMEM);
        }
        tc->enc_frame->format = tc->enc_ctx->sample_fmt;
        tc->enc_frame->sample_rate = tc->enc_ctx->sample_rate;
        if (av_frame_get_buffer(tc->enc_frame, 0) < 0) {
            return AVERROR(ENOMEM);
        }
        if (av_audio_fifo_read(tc->fifo, (void **)tc->enc_frame->data, cur_samples) < cur_samples) {
            return AVERROR_UNKNOWN;
        }
        tc->enc_frame->pts = tc->next_pts;
        tc->next_pts += cur_samples;

        int send_ret = avcodec_send_frame(tc->enc_ctx, tc->enc_frame);
        if (send_ret == AVERROR(EAGAIN)) {
            // Drain pending packets before retrying send_frame.
            while (avcodec_receive_packet(tc->enc_ctx, tc->enc_pkt) == 0) {
                av_packet_rescale_ts(tc->enc_pkt, tc->enc_ctx->time_base, out_st->time_base);
                if (tc->enc_pkt->dts == AV_NOPTS_VALUE) tc->enc_pkt->dts = tc->enc_pkt->pts;
                if (tc->enc_pkt->dts != AV_NOPTS_VALUE) {
                    if (last_dts[audio_out_idx] != AV_NOPTS_VALUE && tc->enc_pkt->dts <= last_dts[audio_out_idx]) {
                        tc->enc_pkt->dts = last_dts[audio_out_idx] + 1;
                        if (tc->enc_pkt->pts != AV_NOPTS_VALUE && tc->enc_pkt->pts < tc->enc_pkt->dts) {
                            tc->enc_pkt->pts = tc->enc_pkt->dts;
                        }
                    }
                    last_dts[audio_out_idx] = tc->enc_pkt->dts;
                }
                tc->enc_pkt->stream_index = audio_out_idx;
                tc->enc_pkt->pos = -1;
                int w_ret = av_interleaved_write_frame(out_ctx, tc->enc_pkt);
                av_packet_unref(tc->enc_pkt);
                if (w_ret < 0) return w_ret;
            }
            send_ret = avcodec_send_frame(tc->enc_ctx, tc->enc_frame);
        }
        if (send_ret < 0) {
            continue;
        }
        while (avcodec_receive_packet(tc->enc_ctx, tc->enc_pkt) == 0) {
            av_packet_rescale_ts(tc->enc_pkt, tc->enc_ctx->time_base, out_st->time_base);
            if (tc->enc_pkt->dts == AV_NOPTS_VALUE) {
                tc->enc_pkt->dts = tc->enc_pkt->pts;
            }
            if (tc->enc_pkt->dts != AV_NOPTS_VALUE) {
                if (last_dts[audio_out_idx] != AV_NOPTS_VALUE && tc->enc_pkt->dts <= last_dts[audio_out_idx]) {
                    tc->enc_pkt->dts = last_dts[audio_out_idx] + 1;
                    if (tc->enc_pkt->pts != AV_NOPTS_VALUE && tc->enc_pkt->pts < tc->enc_pkt->dts) {
                        tc->enc_pkt->pts = tc->enc_pkt->dts;
                    }
                }
                last_dts[audio_out_idx] = tc->enc_pkt->dts;
            }
            tc->enc_pkt->stream_index = audio_out_idx;
            tc->enc_pkt->pos = -1;
            int w_ret = av_interleaved_write_frame(out_ctx, tc->enc_pkt);
            av_packet_unref(tc->enc_pkt);
            if (w_ret < 0) {
                return w_ret;
            }
        }
    }

    if (flush_all) {
        if (avcodec_send_frame(tc->enc_ctx, NULL) == 0) {
            while (avcodec_receive_packet(tc->enc_ctx, tc->enc_pkt) == 0) {
                av_packet_rescale_ts(tc->enc_pkt, tc->enc_ctx->time_base, out_st->time_base);
                if (tc->enc_pkt->dts == AV_NOPTS_VALUE) {
                    tc->enc_pkt->dts = tc->enc_pkt->pts;
                }
                if (tc->enc_pkt->dts != AV_NOPTS_VALUE) {
                    if (last_dts[audio_out_idx] != AV_NOPTS_VALUE && tc->enc_pkt->dts <= last_dts[audio_out_idx]) {
                        tc->enc_pkt->dts = last_dts[audio_out_idx] + 1;
                        if (tc->enc_pkt->pts != AV_NOPTS_VALUE && tc->enc_pkt->pts < tc->enc_pkt->dts) {
                            tc->enc_pkt->pts = tc->enc_pkt->dts;
                        }
                    }
                    last_dts[audio_out_idx] = tc->enc_pkt->dts;
                }
                tc->enc_pkt->stream_index = audio_out_idx;
                tc->enc_pkt->pos = -1;
                (void)av_interleaved_write_frame(out_ctx, tc->enc_pkt);
                av_packet_unref(tc->enc_pkt);
            }
        }
    }
    return 0;
}

static int flush_audio_resampler(VaultAudioTranscoder *tc,
                                 AVFormatContext *out_ctx,
                                 int audio_out_idx,
                                 int64_t *last_dts) {
    if (!tc || !tc->swr_ctx) return 0;
    int delayed = (int)swr_get_delay(tc->swr_ctx, tc->enc_ctx->sample_rate);
    if (delayed <= 0) return 0;
    uint8_t **converted = NULL;
    int linesize = 0;
    if (av_samples_alloc_array_and_samples(
            &converted,
            &linesize,
            tc->enc_ctx->ch_layout.nb_channels,
            delayed,
            tc->enc_ctx->sample_fmt,
            0) < 0) {
        return 0;
    }
    int produced = swr_convert(tc->swr_ctx, converted, delayed, NULL, 0);
    if (produced > 0) {
        int need = av_audio_fifo_size(tc->fifo) + produced;
        if (av_audio_fifo_realloc(tc->fifo, need) >= 0) {
            av_audio_fifo_write(tc->fifo, (void **)converted, produced);
        }
    }
    if (converted) {
        av_freep(&converted[0]);
        av_freep(&converted);
    }
    return drain_encoded_audio(tc, out_ctx, audio_out_idx, last_dts, false);
}

static int transcode_audio_packet(VaultAudioTranscoder *tc,
                                  AVPacket *in_pkt,
                                  AVFormatContext *out_ctx,
                                  int audio_out_idx,
                                  int64_t *last_dts) {
    int send_ret = avcodec_send_packet(tc->dec_ctx, in_pkt);
    if (send_ret < 0 && send_ret != AVERROR(EAGAIN)) {
        return 0;
    }
    while (avcodec_receive_frame(tc->dec_ctx, tc->dec_frame) == 0) {
        if (!tc->pts_initialized) {
            int64_t src_pts = tc->dec_frame->best_effort_timestamp;
            if (src_pts == AV_NOPTS_VALUE && in_pkt) {
                src_pts = (in_pkt->pts != AV_NOPTS_VALUE) ? in_pkt->pts : in_pkt->dts;
            }
            if (src_pts != AV_NOPTS_VALUE && tc->in_time_base.den > 0) {
                int64_t scaled = av_rescale_q(src_pts, tc->in_time_base, tc->enc_ctx->time_base);
                tc->next_pts = scaled >= 0 ? scaled : 0;
            }
            tc->pts_initialized = true;
        }
        int in_rate = tc->dec_ctx->sample_rate > 0 ? tc->dec_ctx->sample_rate : 48000;
        int out_samples = (int)av_rescale_rnd(
            swr_get_delay(tc->swr_ctx, in_rate) + tc->dec_frame->nb_samples,
            tc->enc_ctx->sample_rate,
            in_rate,
            AV_ROUND_UP
        );
        if (out_samples <= 0) {
            av_frame_unref(tc->dec_frame);
            continue;
        }
        uint8_t **converted = NULL;
        int linesize = 0;
        if (av_samples_alloc_array_and_samples(
                &converted,
                &linesize,
                tc->enc_ctx->ch_layout.nb_channels,
                out_samples,
                tc->enc_ctx->sample_fmt,
                0) < 0) {
            av_frame_unref(tc->dec_frame);
            return AVERROR(ENOMEM);
        }
        int produced = swr_convert(
            tc->swr_ctx,
            converted,
            out_samples,
            (const uint8_t **)tc->dec_frame->extended_data,
            tc->dec_frame->nb_samples
        );
        av_frame_unref(tc->dec_frame);
        if (produced > 0) {
            int need = av_audio_fifo_size(tc->fifo) + produced;
            if (av_audio_fifo_realloc(tc->fifo, need) >= 0) {
                av_audio_fifo_write(tc->fifo, (void **)converted, produced);
            }
        }
        if (converted) {
            av_freep(&converted[0]);
            av_freep(&converted);
        }
        int d_ret = drain_encoded_audio(tc, out_ctx, audio_out_idx, last_dts, false);
        if (d_ret < 0) {
            return d_ret;
        }
    }
    return 0;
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
    int pl_n = snprintf(playlist_path, sizeof(playlist_path), "%s/index.m3u8", output_dir);
    int sp_n = snprintf(seg_pattern, sizeof(seg_pattern), "%s/seg_%%05d.ts", output_dir);
    if (pl_n < 0 || (size_t)pl_n >= sizeof(playlist_path) || sp_n < 0 || (size_t)sp_n >= sizeof(seg_pattern)) {
        vault_set_err(err_buf, err_buf_len, "Output directory path too long", 0);
        return AVERROR(ENAMETOOLONG);
    }

    AVFormatContext *in_ctx = NULL;
    AVFormatContext *out_ctx = NULL;
    AVDictionary *in_opts = NULL;
    AVDictionary *mux_opts = NULL;
    AVPacket *pkt = NULL;
    VaultAudioTranscoder audio_tc;
    memset(&audio_tc, 0, sizeof(audio_tc));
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

    in_ctx->flags |= AVFMT_FLAG_GENPTS | AVFMT_FLAG_DISCARD_CORRUPT;
    av_dict_set(&in_opts, "protocol_whitelist", "http,tcp", 0);
    av_dict_set(&in_opts, "reconnect", "1", 0);
    av_dict_set(&in_opts, "reconnect_streamed", "1", 0);
    av_dict_set(&in_opts, "reconnect_delay_max", "3", 0);
    av_dict_set(&in_opts, "rw_timeout", "20000000", 0);
    av_dict_set(&in_opts, "analyzeduration", "5000000", 0);
    av_dict_set(&in_opts, "probesize", "10000000", 0);

    ret = avformat_open_input(&in_ctx, input_url, NULL, &in_opts);
    av_dict_free(&in_opts);
    if (ret < 0) {
        if (vault_is_cancelled(cancel_token)) {
            ret = 0;
        } else {
            vault_set_err(err_buf, err_buf_len, "Failed to open media stream", ret);
        }
        goto cleanup;
    }

    ret = avformat_find_stream_info(in_ctx, NULL);
    if (ret < 0) {
        if (vault_is_cancelled(cancel_token)) {
            ret = 0;
        } else {
            vault_set_err(err_buf, err_buf_len, "Failed to inspect media streams", ret);
        }
        goto cleanup;
    }

    double detected_dur = 0.0;
    if (in_ctx->duration > 0 && in_ctx->duration != AV_NOPTS_VALUE) {
        detected_dur = (double)in_ctx->duration / (double)AV_TIME_BASE;
    }
    if (cancel_token && detected_dur > 0.0) {
        atomic_store_explicit(&cancel_token->duration_ms, (long)(detected_dur * 1000.0), memory_order_release);
    }
    if (out_duration_seconds) {
        *out_duration_seconds = detected_dur;
    }

    if (start_seconds > 0.5) {
        int64_t seek_ts = (int64_t)(start_seconds * (double)AV_TIME_BASE);
        (void)av_seek_frame(in_ctx, -1, seek_ts, AVSEEK_FLAG_BACKWARD);
    }

    int video_in_idx = av_find_best_stream(in_ctx, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    // Skip embedded cover-art streams (MJPEG/PNG album art) so audio/MKV files aren't misclassified.
    if (video_in_idx >= 0 && (in_ctx->streams[video_in_idx]->disposition & AV_DISPOSITION_ATTACHED_PIC)) {
        video_in_idx = -1;
        for (unsigned int i = 0; i < in_ctx->nb_streams; i++) {
            AVStream *st = in_ctx->streams[i];
            if (st->codecpar->codec_type == AVMEDIA_TYPE_VIDEO && !(st->disposition & AV_DISPOSITION_ATTACHED_PIC)) {
                video_in_idx = (int)i;
                break;
            }
        }
    }
    int audio_in_idx = av_find_best_stream(in_ctx, AVMEDIA_TYPE_AUDIO, -1, video_in_idx, NULL, 0);

    if (video_in_idx >= 0 && !is_hls_ts_compatible_video(in_ctx->streams[video_in_idx]->codecpar->codec_id)) {
        vault_set_err(err_buf, err_buf_len, "Video codec is not compatible with iOS lossless remux; please open in external player", 0);
        ret = AVERROR_DECODER_NOT_FOUND;
        goto cleanup;
    }

    bool transcode_audio = false;
    if (audio_in_idx >= 0 && !is_hls_ts_compatible_audio(in_ctx->streams[audio_in_idx]->codecpar->codec_id)) {
        // Real-time transcode DTS / Opus / FLAC / Vorbis audio track to AAC while keeping video lossless copy!
        if (audio_transcoder_init(&audio_tc, in_ctx->streams[audio_in_idx]) == 0) {
            transcode_audio = true;
        } else {
            audio_in_idx = -1;
        }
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
        if (transcode_audio) {
            ret = avcodec_parameters_from_context(out_a->codecpar, audio_tc.enc_ctx);
            if (ret < 0) {
                vault_set_err(err_buf, err_buf_len, "Failed to copy transcoded AAC parameters", ret);
                goto cleanup;
            }
            out_a->codecpar->codec_tag = 0;
            out_a->time_base = audio_tc.enc_ctx->time_base;
        } else {
            ret = avcodec_parameters_copy(out_a->codecpar, in_ctx->streams[audio_in_idx]->codecpar);
            if (ret < 0) {
                vault_set_err(err_buf, err_buf_len, "Failed to copy audio codec parameters", ret);
                goto cleanup;
            }
            out_a->codecpar->codec_tag = 0;
            out_a->time_base = in_ctx->streams[audio_in_idx]->time_base;
        }
        audio_out_idx = out_a->index;
    }

    av_dict_set(&mux_opts, "hls_time", "2", 0);
    av_dict_set(&mux_opts, "hls_list_size", "0", 0);
    av_dict_set(&mux_opts, "hls_playlist_type", "event", 0);
    av_dict_set(&mux_opts, "hls_segment_type", "mpegts", 0);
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
        if (vault_is_cancelled(cancel_token)) {
            av_packet_unref(pkt);
            ret = 0;
            break;
        }

        if (pkt->stream_index == audio_in_idx && transcode_audio) {
            int t_ret = transcode_audio_packet(&audio_tc, pkt, out_ctx, audio_out_idx, last_dts);
            av_packet_unref(pkt);
            if (t_ret < 0) {
                if (vault_is_cancelled(cancel_token)) {
                    ret = 0;
                    break;
                }
                vault_set_err(err_buf, err_buf_len, "Failed transcoding audio packet", t_ret);
                ret = t_ret;
                goto cleanup;
            }
            continue;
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

        bool synthetic_ts = false;
        if (pkt->dts == AV_NOPTS_VALUE && pkt->pts != AV_NOPTS_VALUE) {
            pkt->dts = pkt->pts;
        } else if (pkt->pts == AV_NOPTS_VALUE && pkt->dts != AV_NOPTS_VALUE) {
            pkt->pts = pkt->dts;
        } else if (pkt->dts == AV_NOPTS_VALUE && pkt->pts == AV_NOPTS_VALUE) {
            // Raw .ts recordings often start with timestamp-less packets before the first PES header.
            // last_dts is already in out_st->time_base, so do NOT rescale synthetic timestamps again.
            if (out_idx >= 0 && out_idx < 2 && last_dts[out_idx] != AV_NOPTS_VALUE) {
                pkt->dts = last_dts[out_idx] + 1;
                pkt->pts = pkt->dts;
                synthetic_ts = true;
            } else {
                av_packet_unref(pkt);
                continue;
            }
        }

        if (!synthetic_ts) {
            av_packet_rescale_ts(pkt, in_st->time_base, out_st->time_base);
        }

        if (out_idx >= 0 && out_idx < 2 && pkt->dts != AV_NOPTS_VALUE) {
            if (last_dts[out_idx] != AV_NOPTS_VALUE && pkt->dts <= last_dts[out_idx]) {
                pkt->dts = last_dts[out_idx] + 1;
            }
            if (pkt->pts != AV_NOPTS_VALUE && pkt->pts < pkt->dts) {
                pkt->pts = pkt->dts;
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
            if (vault_is_cancelled(cancel_token)) {
                ret = 0;
                break;
            }
            vault_set_err(err_buf, err_buf_len, "Failed writing HLS segment packet", w_ret);
            ret = w_ret;
            goto cleanup;
        }
    }

    if (ret == AVERROR_EOF || vault_is_cancelled(cancel_token)) {
        ret = 0;
    } else if (ret < 0) {
        vault_set_err(err_buf, err_buf_len, "Error reading source media stream", ret);
        goto cleanup;
    }

    if (transcode_audio && !vault_is_cancelled(cancel_token)) {
        (void)transcode_audio_packet(&audio_tc, NULL, out_ctx, audio_out_idx, last_dts);
        (void)flush_audio_resampler(&audio_tc, out_ctx, audio_out_idx, last_dts);
        (void)drain_encoded_audio(&audio_tc, out_ctx, audio_out_idx, last_dts, true);
    }

    if (!vault_is_cancelled(cancel_token)) {
        (void)av_write_trailer(out_ctx);
    }

cleanup:
    audio_transcoder_free(&audio_tc);
    if (pkt) av_packet_free(&pkt);
    if (in_ctx) avformat_close_input(&in_ctx);
    if (out_ctx) {
        avformat_free_context(out_ctx);
    }
    return ret;
}
