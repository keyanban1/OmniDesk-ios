#ifndef VAULT_LIVE_REMUXER_H
#define VAULT_LIVE_REMUXER_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Opaque thread-safe cancellation & metadata token for an in-flight VaultPilot live HLS remux session.
typedef struct VaultRemuxCancelToken VaultRemuxCancelToken;

/// Allocates a new cancellation token (caller must free with `vault_remux_token_destroy` after worker exit).
VaultRemuxCancelToken *vault_remux_token_create(void);

/// Signals cancellation atomically from any thread.
void vault_remux_token_cancel(VaultRemuxCancelToken *token);

/// Reads the probed stream duration in seconds atomically (0.0 until header probe completes).
double vault_remux_token_duration(const VaultRemuxCancelToken *token);

/// Frees a cancellation token after `vault_live_remux_to_hls` has returned.
void vault_remux_token_destroy(VaultRemuxCancelToken *token);

/// Losslessly remuxes a non-native container stream (MKV / TS / FLV / AVI / WebM)
/// read from a local HTTP Range URL (e.g. Go's decrypted /_bridge/vault/stream)
/// into an event-style MPEG-TS HLS playlist (`<output_dir>/index.m3u8`) playable
/// immediately by iOS AVPlayer.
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
