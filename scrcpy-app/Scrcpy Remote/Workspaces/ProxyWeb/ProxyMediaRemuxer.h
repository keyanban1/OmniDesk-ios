#ifndef PROXY_MEDIA_REMUXER_H
#define PROXY_MEDIA_REMUXER_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Losslessly remuxes an MPEG-TS (or fragmented MP4) file into a standard
/// faststart MP4 container using FFmpeg (stream copy, no re-encoding).
/// Automatically attaches the `aac_adtstoasc` bitstream filter when needed
/// and normalizes non-monotonic HLS timestamps for iOS AVPlayer / Photos compatibility.
///
/// Returns 0 on success, or a negative error code on failure (with details written to err_buf).
int proxy_media_remux_to_mp4(const char *input_path,
                             const char *output_path,
                             char *err_buf,
                             size_t err_buf_len);

#ifdef __cplusplus
}
#endif

#endif /* PROXY_MEDIA_REMUXER_H */
