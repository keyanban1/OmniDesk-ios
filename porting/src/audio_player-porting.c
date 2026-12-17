//
//  audio_player-porting.c
//  scrcpy-module
//
//  Created by Ethan on 2023/5/21.
//

#define sc_audio_regulator_pull(...)        sc_audio_regulator_pull_hijack(__VA_ARGS__)

#include "audio_player.c"

#undef sc_audio_regulator_pull

float ScrcpyAudioVolumeScale(float update_scale);

void sc_audio_regulator_pull(struct sc_audio_regulator *ar, uint8_t *out,
                        uint32_t out_samples);
void sc_audio_regulator_pull_hijack(struct sc_audio_regulator *ar, uint8_t *out,
                        uint32_t out_samples) {
	sc_audio_regulator_pull(ar, out, out_samples);

	// Get adjust volume
    float volume_scale = ScrcpyAudioVolumeScale(0);

    // 处理 AUDIO_F32 格式：按实际 sample_size 计算通道数，防止单声道（如 mic）缓冲区越界
    float *samples = (float *)out;
    size_t channels = (ar && ar->sample_size >= sizeof(float))
        ? (ar->sample_size / sizeof(float))
        : 2;
    size_t sample_count = (size_t)out_samples * channels;

    for (size_t i = 0; i < sample_count; ++i) {
        samples[i] *= volume_scale;

        // 限制在浮点音频的正常范围内 (-1.0 到 1.0)
        if (samples[i] > 1.0f) samples[i] = 1.0f;
        if (samples[i] < -1.0f) samples[i] = -1.0f;
    }
}
