#ifndef VAULT_LIVE_REMUXER_H
#define VAULT_LIVE_REMUXER_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Opaque cancellation token for an in-flight VaultPilot live HLS remux session.
typedef struct VaultRemuxCancelToken {
    volatile int cancelled;
} VaultRemuxCancelToken;

/// Losslessly remuxes a non-native container stream (MKV / TS / FLV / AVI / WebM)
/// read from a local HTTP Range URL (e.g. Go's decrypted /_bridge/vault/stream)
/// into an event-style MPEG-TS HLS playlist (`<output_dir>/index.m3u8`) playable
/// immediately by iOS AVPlayer.
///
/// - input_url: loopback HTTP URL serving the source (or Rclone-decrypted) media stream.
/// - output_dir: existing writable directory for index.m3u8 and seg_XXXXX.ts chunks.
/// - start_seconds: optional seek offset in seconds (<= 0 starts from beginning).
/// - cancel_token: optional pointer whose `cancelled` field can be set to 1 from another thread.
/// - out_duration_seconds: optional out-parameter receiving total stream duration when known.
/// - err_buf / err_buf_len: optional human-readable error buffer.
///
/// Returns 0 on normal EOF or clean cancellation, or a negative FFmpeg error code on failure.
int vault_live_remux_to_hls(const char *input_url,
                            const char *output_dir,
                            double start_seconds,
                            VaultRemuxCancelToken *cancel_token,
                            double *out_duration_seconds,
                            char *err_buf,
                            size_t err_buf_len);

#ifdef __cplusplus
}
#endif

#endif /* VAULT_LIVE_REMUXER_H */
