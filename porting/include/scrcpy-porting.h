//
//  scrcpy.h
//  scrcpy-mobile
//
//  Created by Ethan on 2022/6/2.
//

#ifndef scrcpy_h
#define scrcpy_h

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
int scrcpy_main(int argc, char *argv[]);

// Inject UTF-8 text into the active scrcpy session (ASCII via INJECT_TEXT,
// Chinese/Unicode via SET_CLIPBOARD with auto-paste).
bool scrcpy_inject_utf8_text(const char *utf8_text);

// Read cumulative decoded video frame count and received compressed stream bytes
// for the real-time FPS & network rate overlay HUD.
void scrcpy_get_stream_stats(uint64_t *frames_out, uint64_t *bytes_out);
void scrcpy_reset_stream_stats(void);

// Real-time stream health tier: 0 = Good/HD, 1 = Moderate, 2 = Weak/Congested
int scrcpy_get_network_quality_tier(void);

enum ScrcpyStatus {
    ScrcpyStatusDisconnected = 0,
   	ScrcpyStatusADBConnected,
    ScrcpyStatusSDLInited,
    ScrcpyStatusSDLWindowCreated,
    ScrcpyStatusConnecting,
    ScrcpyStatusConnectingFailed,
    ScrcpyStatusConnected,
    ScrcpyStatusSDLWindowAppeared,
};
void ScrcpyUpdateStatus(enum ScrcpyStatus status, const char *message);

// Custom audio volume adjust
float ScrcpyAudioVolumeScale(float volume_scale);

// Get process last output
const char *
scrcpy_process_get_last_output();

#endif /* scrcpy_h */
