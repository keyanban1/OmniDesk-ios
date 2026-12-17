//
//  decoder-porting.c
//  scrcpy-module
//
//  Created by Ethan on 2022/6/8.
//

#define avcodec_send_packet(...)        avcodec_send_packet_hijack(__VA_ARGS__)
#define avcodec_receive_frame(...)        avcodec_receive_frame_hijack(__VA_ARGS__)

#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <time.h>

#include "decoder.c"
#include <libavutil/mathematics.h>

#undef avcodec_receive_frame
#undef avcodec_send_packet

int ScrcpyEnableHardwareDecoding(void);
void ScrcpyTryResetVideo(void);
bool GetUpdateApplicationBackgroundState(bool update);
int avcodec_send_packet(AVCodecContext *avctx, const AVPacket *avpkt);
int avcodec_receive_frame(AVCodecContext *avctx, AVFrame *frame);
AVFrame * ScrcpyHandleFrame(AVFrame *pending_frame);

// Static buffer for converted YUV planes
static Uint8 *converted_Y_buffer = NULL;
static Uint8 *converted_U_buffer = NULL;
static Uint8 *converted_V_buffer = NULL;
static int buffer_width = 0;
static int buffer_height = 0;

// Function to convert YUV 420v format from frame->data[3] to separate Y, U, V planes
static bool convert_yuv420v_from_frame_data3(const Uint8 *frame_data3, int width, int height,
                                            const Uint8 **Y_plane, int *Y_pitch,
                                            const Uint8 **U_plane, int *U_pitch,
                                            const Uint8 **V_plane, int *V_pitch) {
    if (!frame_data3) return false;

    // Reallocate buffers if size changed
    if (width != buffer_width || height != buffer_height) {
        if (converted_Y_buffer) { free(converted_Y_buffer); converted_Y_buffer = NULL; }
        if (converted_U_buffer) { free(converted_U_buffer); converted_U_buffer = NULL; }
        if (converted_V_buffer) { free(converted_V_buffer); converted_V_buffer = NULL; }

        int y_size = width * height;
        int uv_size = (width / 2) * (height / 2);

        converted_Y_buffer = (Uint8*)malloc(y_size);
        converted_U_buffer = (Uint8*)malloc(uv_size);
        converted_V_buffer = (Uint8*)malloc(uv_size);

        if (!converted_Y_buffer || !converted_U_buffer || !converted_V_buffer) {
            if (converted_Y_buffer) { free(converted_Y_buffer); converted_Y_buffer = NULL; }
            if (converted_U_buffer) { free(converted_U_buffer); converted_U_buffer = NULL; }
            if (converted_V_buffer) { free(converted_V_buffer); converted_V_buffer = NULL; }
            return false;
        }

        buffer_width = width;
        buffer_height = height;
    }

    // YUV420 format layout in frame->data[3]:
    // Y plane: width * height bytes
    // U plane: (width/2) * (height/2) bytes
    // V plane: (width/2) * (height/2) bytes
    int y_size = width * height;
    int uv_size = (width / 2) * (height / 2);

    // Copy planes from 420v format data
    memcpy(converted_Y_buffer, frame_data3, y_size);
    memcpy(converted_U_buffer, frame_data3 + y_size, uv_size);
    memcpy(converted_V_buffer, frame_data3 + y_size + uv_size, uv_size);

    // Set output parameters
    *Y_plane = converted_Y_buffer;
    *U_plane = converted_U_buffer;
    *V_plane = converted_V_buffer;
    *Y_pitch = width;
    *U_pitch = width / 2;
    *V_pitch = width / 2;

    return true;
}

// Throttle for the decode-error logs below.
//
// AppLogManager redirects the process's stderr into a file on disk when logging
// is enabled, so an unthrottled fprintf here writes a line per packet for as
// long as the error persists. Both hijacks deliberately keep the stream alive
// across a failure (see the comments on each), which means a persistent error
// is logged forever rather than ending the session — a user reported a single
// log file at 76 GB.
//
// Log at most one line per interval per call site, and report how many
// occurrences were suppressed so the rate is still visible.
#define SC_DECODE_LOG_INTERVAL_SEC 5.0

static bool sc_should_log_decode_error(double *last_log_time, int *suppressed) {
    // Monotonic elapsed seconds. clock() would measure CPU time, not wall time,
    // which on a mostly-blocked decode thread runs far slower than real time and
    // would stretch the interval unpredictably. CLOCK_MONOTONIC is unaffected by
    // both CPU usage and the user changing the date.
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    double now = (double) ts.tv_sec + (double) ts.tv_nsec / 1e9;
    (*suppressed)++;
    if (now - *last_log_time < SC_DECODE_LOG_INTERVAL_SEC) {
        return false;
    }
    *last_log_time = now;
    return true;
}

static pthread_mutex_t g_decode_log_mutex = PTHREAD_MUTEX_INITIALIZER;

// Lock-free cumulative counters for the real-time FPS & network throughput HUD
static _Atomic uint64_t g_scrcpy_stream_bytes = 0;
static _Atomic uint64_t g_scrcpy_video_frames = 0;
static _Atomic int g_scrcpy_network_tier = 0;
static _Atomic uint64_t g_scrcpy_last_frame_ms = 0;
static _Atomic int64_t g_scrcpy_last_pts = AV_NOPTS_VALUE;
static _Atomic uint64_t g_scrcpy_ema_lag_ms = 0;
static _Atomic uint64_t g_scrcpy_last_error_ms = 0;

static uint64_t sc_monotonic_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
}

void scrcpy_get_stream_stats(uint64_t *frames_out, uint64_t *bytes_out) {
    if (frames_out) {
        *frames_out = atomic_load_explicit(&g_scrcpy_video_frames, memory_order_relaxed);
    }
    if (bytes_out) {
        *bytes_out = atomic_load_explicit(&g_scrcpy_stream_bytes, memory_order_relaxed);
    }
}

void scrcpy_reset_stream_stats(void) {
    atomic_store_explicit(&g_scrcpy_video_frames, 0, memory_order_relaxed);
    atomic_store_explicit(&g_scrcpy_stream_bytes, 0, memory_order_relaxed);
    atomic_store_explicit(&g_scrcpy_network_tier, 0, memory_order_relaxed);
    atomic_store_explicit(&g_scrcpy_last_frame_ms, 0, memory_order_relaxed);
    atomic_store_explicit(&g_scrcpy_last_pts, AV_NOPTS_VALUE, memory_order_relaxed);
    atomic_store_explicit(&g_scrcpy_ema_lag_ms, 0, memory_order_relaxed);
    atomic_store_explicit(&g_scrcpy_last_error_ms, 0, memory_order_relaxed);
}

int scrcpy_get_network_quality_tier(void) {
    uint64_t now_ms = sc_monotonic_now_ms();
    uint64_t last_err = atomic_load_explicit(&g_scrcpy_last_error_ms, memory_order_relaxed);
    if (last_err > 0 && now_ms >= last_err && (now_ms - last_err) < 6000ULL) {
        return 2;
    }
    // Static/idle screen (>2.5s without frames and no decode error) should not remain stuck on weak-network
    uint64_t last_frame = atomic_load_explicit(&g_scrcpy_last_frame_ms, memory_order_relaxed);
    if (last_frame > 0 && now_ms >= last_frame && (now_ms - last_frame) > 2500ULL) {
        return 0;
    }
    return atomic_load_explicit(&g_scrcpy_network_tier, memory_order_relaxed);
}

int avcodec_send_packet_hijack(AVCodecContext *avctx, const AVPacket *avpkt) {
    if (avpkt && avpkt->size > 0) {
        atomic_fetch_add_explicit(&g_scrcpy_stream_bytes, (uint64_t)avpkt->size, memory_order_relaxed);
    }
    int ret = avcodec_send_packet(avctx, avpkt);
    // Upstream decoder.c is shared between video and audio threads; only apply
    // video error-swallowing and video encoder resets to video streams.
    if (!avctx || avctx->codec_type != AVMEDIA_TYPE_VIDEO) {
        return ret;
    }

    if (ret < 0) {
        static double last_log_time = 0;
        static int suppressed = 0;
        bool should_log = false;
        int suppressed_snapshot = 0;
        pthread_mutex_lock(&g_decode_log_mutex);
        if (sc_should_log_decode_error(&last_log_time, &suppressed)) {
            should_log = true;
            suppressed_snapshot = suppressed;
            suppressed = 0;
        }
        pthread_mutex_unlock(&g_decode_log_mutex);

        if (should_log) {
            char errbuf[AV_ERROR_MAX_STRING_SIZE];
            av_strerror(ret, errbuf, sizeof(errbuf));
            fprintf(stderr, "[ERROR] avcodec_send_packet error: %s (x%d in the last %.0fs)\n",
                    errbuf, suppressed_snapshot, SC_DECODE_LOG_INTERVAL_SEC);
        }
        atomic_store_explicit(&g_scrcpy_last_error_ms, sc_monotonic_now_ms(), memory_order_relaxed);
        ScrcpyTryResetVideo();
    }
    return ret < 0 ? 0 : ret;
}

int avcodec_receive_frame_hijack(AVCodecContext *avctx, AVFrame *frame) {
    int ret = avcodec_receive_frame(avctx, frame);
    // Never pass decoded audio frames into ScrcpyHandleFrame (which casts frame->data[3]
    // to CVPixelBufferRef) or apply background VideoToolbox suppression to audio.
    if (!avctx || avctx->codec_type != AVMEDIA_TYPE_VIDEO) {
        return ret;
    }

    if (ret == 0) {
        atomic_fetch_add_explicit(&g_scrcpy_video_frames, 1, memory_order_relaxed);
        uint64_t now_ms = sc_monotonic_now_ms();
        uint64_t prev_ms = atomic_exchange_explicit(&g_scrcpy_last_frame_ms, now_ms, memory_order_relaxed);
        int64_t cur_pts = frame ? frame->pts : AV_NOPTS_VALUE;
        int64_t prev_pts = atomic_exchange_explicit(&g_scrcpy_last_pts, cur_pts, memory_order_relaxed);

        if (prev_ms > 0 && now_ms > prev_ms) {
            uint64_t wall_dt_ms = now_ms - prev_ms;
            if (wall_dt_ms > 2000ULL) {
                // Static/idle pause: reset lag EMA so returning to activity starts clean
                atomic_store_explicit(&g_scrcpy_ema_lag_ms, 0, memory_order_relaxed);
                atomic_store_explicit(&g_scrcpy_network_tier, 0, memory_order_relaxed);
            } else if (cur_pts != AV_NOPTS_VALUE && prev_pts != AV_NOPTS_VALUE && cur_pts > prev_pts) {
                // Compare arrival delta vs Android encoder PTS delta: immune to low-FPS content / typing
                int64_t pts_dt_ms = -1;
                if (avctx->time_base.num > 0 && avctx->time_base.den > 0) {
                    pts_dt_ms = av_rescale_q(cur_pts - prev_pts, avctx->time_base, (AVRational){1, 1000});
                } else {
                    pts_dt_ms = (cur_pts - prev_pts) / 1000LL;
                }
                if (pts_dt_ms >= 0 && pts_dt_ms <= 5000LL) {
                    uint64_t lag_ms = (wall_dt_ms > (uint64_t)pts_dt_ms)
                                    ? (wall_dt_ms - (uint64_t)pts_dt_ms)
                                    : 0ULL;
                    if (lag_ms > 1000ULL) lag_ms = 1000ULL;
                    uint64_t ema = atomic_load_explicit(&g_scrcpy_ema_lag_ms, memory_order_relaxed);
                    ema = (ema * 3ULL + lag_ms) / 4ULL;
                    atomic_store_explicit(&g_scrcpy_ema_lag_ms, ema, memory_order_relaxed);
                    int tier = (ema >= 120ULL) ? 2 : ((ema >= 40ULL) ? 1 : 0);
                    atomic_store_explicit(&g_scrcpy_network_tier, tier, memory_order_relaxed);
                }
            }
        }
    }

    if (ret == 0 && ScrcpyEnableHardwareDecoding() > 0) {
        ScrcpyHandleFrame(frame);
        return 0;
    }

    if (ret < 0 && ret != AVERROR(EAGAIN) && ret != AVERROR_EOF) {
        bool inBg = GetUpdateApplicationBackgroundState(false);

        static double last_log_time = 0;
        static int suppressed = 0;
        bool should_log = false;
        int suppressed_snapshot = 0;
        pthread_mutex_lock(&g_decode_log_mutex);
        if (sc_should_log_decode_error(&last_log_time, &suppressed)) {
            should_log = true;
            suppressed_snapshot = suppressed;
            suppressed = 0;
        }
        pthread_mutex_unlock(&g_decode_log_mutex);

        if (should_log) {
            fprintf(stderr,
                    "[decoder-porting] receive_frame error ret=%d bg=%d%s (x%d in the last %.0fs)\n",
                    ret, (int)inBg, inBg ? " -> suppressing to EAGAIN" : "",
                    suppressed_snapshot, SC_DECODE_LOG_INTERVAL_SEC);
        }

        if (inBg) {
            return AVERROR(EAGAIN);
        }
    }
    return ret;
}
