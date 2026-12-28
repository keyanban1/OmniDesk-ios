#include "ProxyMediaRemuxer.h"

#include <libavcodec/avcodec.h>
#include <libavcodec/bsf.h>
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

static void set_err(char *buf, size_t len, const char *prefix, int av_err) {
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

static int write_rescaled_packet(AVFormatContext *out_ctx,
                                 AVPacket *pkt,
                                 int out_idx,
                                 AVRational in_tb,
                                 AVRational out_tb,
                                 int64_t *last_dts) {
    if (pkt->dts == AV_NOPTS_VALUE && pkt->pts != AV_NOPTS_VALUE) {
        pkt->dts = pkt->pts;
    } else if (pkt->pts == AV_NOPTS_VALUE && pkt->dts != AV_NOPTS_VALUE) {
        pkt->pts = pkt->dts;
    }

    av_packet_rescale_ts(pkt, in_tb, out_tb);

    if (pkt->dts != AV_NOPTS_VALUE) {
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

    return av_interleaved_write_frame(out_ctx, pkt);
}

int proxy_media_remux_to_mp4(const char *input_path,
                             const char *output_path,
                             char *err_buf,
                             size_t err_buf_len) {
    if (!input_path || !output_path || input_path[0] == '\0' || output_path[0] == '\0') {
        set_err(err_buf, err_buf_len, "Invalid input or output path", 0);
        return AVERROR(EINVAL);
    }
    if (strcmp(input_path, output_path) == 0) {
        set_err(err_buf, err_buf_len, "Input and output paths must differ to prevent in-place truncation", 0);
        return AVERROR(EINVAL);
    }

    AVFormatContext *in_ctx = NULL;
    AVFormatContext *out_ctx = NULL;
    AVPacket *pkt = NULL;
    AVPacket *bsf_pkt = NULL;
    int *stream_map = NULL;
    AVBSFContext **bsf_ctxs = NULL;
    int64_t *last_dts = NULL;
    int ret = 0;
    unsigned int in_nb_streams = 0;
    int out_stream_count = 0;

    ret = avformat_open_input(&in_ctx, input_path, NULL, NULL);
    if (ret < 0) {
        set_err(err_buf, err_buf_len, "Failed to open input media", ret);
        goto cleanup;
    }

    ret = avformat_find_stream_info(in_ctx, NULL);
    if (ret < 0) {
        set_err(err_buf, err_buf_len, "Failed to inspect media streams", ret);
        goto cleanup;
    }

    ret = avformat_alloc_output_context2(&out_ctx, NULL, "mp4", output_path);
    if (ret < 0 || !out_ctx) {
        set_err(err_buf, err_buf_len, "Failed to allocate MP4 output context", ret < 0 ? ret : AVERROR_UNKNOWN);
        if (ret >= 0) ret = AVERROR_UNKNOWN;
        goto cleanup;
    }

    in_nb_streams = in_ctx->nb_streams;
    if (in_nb_streams == 0) {
        set_err(err_buf, err_buf_len, "Input media has no streams", 0);
        ret = AVERROR_INVALIDDATA;
        goto cleanup;
    }

    stream_map = (int *)malloc(sizeof(int) * in_nb_streams);
    bsf_ctxs = (AVBSFContext **)calloc(in_nb_streams, sizeof(AVBSFContext *));
    last_dts = (int64_t *)malloc(sizeof(int64_t) * in_nb_streams);
    if (!stream_map || !bsf_ctxs || !last_dts) {
        set_err(err_buf, err_buf_len, "Out of memory", 0);
        ret = AVERROR(ENOMEM);
        goto cleanup;
    }

    bool is_mpegts_input = false;
    if (in_ctx->iformat && in_ctx->iformat->name && strstr(in_ctx->iformat->name, "mpegts") != NULL) {
        is_mpegts_input = true;
    }

    for (unsigned int i = 0; i < in_nb_streams; i++) {
        stream_map[i] = -1;
        last_dts[i] = AV_NOPTS_VALUE;

        AVStream *in_st = in_ctx->streams[i];
        enum AVMediaType mtype = in_st->codecpar->codec_type;
        if (mtype != AVMEDIA_TYPE_VIDEO && mtype != AVMEDIA_TYPE_AUDIO) {
            continue;
        }
        // Skip attached cover pictures / unknown codecs that fail MP4 muxing.
        if (in_st->disposition & AV_DISPOSITION_ATTACHED_PIC) {
            continue;
        }
        if (in_st->codecpar->codec_id == AV_CODEC_ID_NONE) {
            continue;
        }

        AVStream *out_st = avformat_new_stream(out_ctx, NULL);
        if (!out_st) {
            set_err(err_buf, err_buf_len, "Failed to allocate output stream", 0);
            ret = AVERROR(ENOMEM);
            goto cleanup;
        }

        ret = avcodec_parameters_copy(out_st->codecpar, in_st->codecpar);
        if (ret < 0) {
            set_err(err_buf, err_buf_len, "Failed to copy codec parameters", ret);
            goto cleanup;
        }

        // Convert ADTS-framed AAC inside MPEG-TS to raw MP4 ASC framing for iOS AVPlayer/Photos.
        if (in_st->codecpar->codec_id == AV_CODEC_ID_AAC &&
            (is_mpegts_input || in_st->codecpar->extradata_size == 0)) {
            const AVBitStreamFilter *bsf = av_bsf_get_by_name("aac_adtstoasc");
            if (bsf) {
                AVBSFContext *bsf_ctx = NULL;
                if (av_bsf_alloc(bsf, &bsf_ctx) == 0) {
                    if (avcodec_parameters_copy(bsf_ctx->par_in, in_st->codecpar) >= 0) {
                        bsf_ctx->time_base_in = in_st->time_base;
                        if (av_bsf_init(bsf_ctx) >= 0) {
                            avcodec_parameters_copy(out_st->codecpar, bsf_ctx->par_out);
                            bsf_ctxs[i] = bsf_ctx;
                        } else {
                            av_bsf_free(&bsf_ctx);
                        }
                    } else {
                        av_bsf_free(&bsf_ctx);
                    }
                }
            }
        }

        // Apple AVPlayer / Photos requires the 'hvc1' codec tag for HEVC in MP4.
        if (out_st->codecpar->codec_id == AV_CODEC_ID_HEVC) {
            out_st->codecpar->codec_tag = MKTAG('h', 'v', 'c', '1');
        } else {
            out_st->codecpar->codec_tag = 0;
        }

        stream_map[i] = out_stream_count++;
    }

    if (out_stream_count == 0) {
        set_err(err_buf, err_buf_len, "No compatible video or audio streams found", 0);
        ret = AVERROR_STREAM_NOT_FOUND;
        goto cleanup;
    }

    if (!(out_ctx->oformat->flags & AVFMT_NOFILE)) {
        ret = avio_open(&out_ctx->pb, output_path, AVIO_FLAG_WRITE);
        if (ret < 0) {
            set_err(err_buf, err_buf_len, "Failed to open output MP4 file", ret);
            goto cleanup;
        }
    }

    AVDictionary *mux_opts = NULL;
    av_dict_set(&mux_opts, "movflags", "+faststart", 0);
    ret = avformat_write_header(out_ctx, &mux_opts);
    av_dict_free(&mux_opts);
    if (ret < 0) {
        set_err(err_buf, err_buf_len, "Failed to write MP4 header", ret);
        goto cleanup;
    }

    pkt = av_packet_alloc();
    bsf_pkt = av_packet_alloc();
    if (!pkt || !bsf_pkt) {
        set_err(err_buf, err_buf_len, "Failed to allocate AVPacket", 0);
        ret = AVERROR(ENOMEM);
        goto cleanup;
    }

    while ((ret = av_read_frame(in_ctx, pkt)) >= 0) {
        int in_idx = pkt->stream_index;
        if (in_idx < 0 || (unsigned int)in_idx >= in_nb_streams || stream_map[in_idx] < 0) {
            av_packet_unref(pkt);
            continue;
        }

        int out_idx = stream_map[in_idx];
        AVStream *in_st = in_ctx->streams[in_idx];
        AVStream *out_st = out_ctx->streams[out_idx];

        if (bsf_ctxs[in_idx]) {
            AVBSFContext *bsf_ctx = bsf_ctxs[in_idx];
            int send_ret = av_bsf_send_packet(bsf_ctx, pkt);
            av_packet_unref(pkt);
            if (send_ret < 0) {
                continue;
            }
            while (av_bsf_receive_packet(bsf_ctx, bsf_pkt) == 0) {
                int w_ret = write_rescaled_packet(out_ctx, bsf_pkt, out_idx, bsf_ctx->time_base_out, out_st->time_base, last_dts);
                av_packet_unref(bsf_pkt);
                if (w_ret < 0) {
                    set_err(err_buf, err_buf_len, "Failed to write filtered MP4 packet", w_ret);
                    ret = w_ret;
                    goto cleanup;
                }
            }
        } else {
            int w_ret = write_rescaled_packet(out_ctx, pkt, out_idx, in_st->time_base, out_st->time_base, last_dts);
            av_packet_unref(pkt);
            if (w_ret < 0) {
                set_err(err_buf, err_buf_len, "Failed to write MP4 packet", w_ret);
                ret = w_ret;
                goto cleanup;
            }
        }
    }

    if (ret != AVERROR_EOF) {
        set_err(err_buf, err_buf_len, "Error reading input media stream", ret);
        goto cleanup;
    }
    ret = 0;

    // Flush any buffered BSF packets before finalizing trailer.
    for (unsigned int i = 0; i < in_nb_streams; i++) {
        if (!bsf_ctxs[i] || stream_map[i] < 0) {
            continue;
        }
        int out_idx = stream_map[i];
        AVStream *out_st = out_ctx->streams[out_idx];
        if (av_bsf_send_packet(bsf_ctxs[i], NULL) == 0) {
            while (av_bsf_receive_packet(bsf_ctxs[i], bsf_pkt) == 0) {
                (void)write_rescaled_packet(out_ctx, bsf_pkt, out_idx, bsf_ctxs[i]->time_base_out, out_st->time_base, last_dts);
                av_packet_unref(bsf_pkt);
            }
        }
    }

    ret = av_write_trailer(out_ctx);
    if (ret < 0) {
        set_err(err_buf, err_buf_len, "Failed to finalize MP4 trailer", ret);
        goto cleanup;
    }

cleanup:
    if (pkt) av_packet_free(&pkt);
    if (bsf_pkt) av_packet_free(&bsf_pkt);
    if (bsf_ctxs) {
        for (unsigned int i = 0; i < in_nb_streams; i++) {
            if (bsf_ctxs[i]) {
                av_bsf_free(&bsf_ctxs[i]);
            }
        }
        free(bsf_ctxs);
    }
    if (stream_map) free(stream_map);
    if (last_dts) free(last_dts);
    if (in_ctx) avformat_close_input(&in_ctx);
    if (out_ctx) {
        if (!(out_ctx->oformat->flags & AVFMT_NOFILE) && out_ctx->pb) {
            avio_closep(&out_ctx->pb);
        }
        avformat_free_context(out_ctx);
    }
    return ret;
}
