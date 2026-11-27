/* web_audio.c - the PulseAudio simple API the game uses (audio.asm: S16LE, 44100 Hz, stereo), on Web Audio.
 *
 * pa_simple_write converts a chunk to an AudioBuffer and schedules it right after the previous one, so the
 * mixer's steady stream becomes gapless playback. The page resumes the context on the first click (shell). */
#include <emscripten.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

enum { PA_SAMPLE_S16LE = 3, WEB_AUDIO_ERR = 1 };

/* 1 when the context exists, 0 when Web Audio is missing or refuses the rate. */
EM_JS(int, web_audio_open, (int rate, int channels), {
    const AC = window.AudioContext || window.webkitAudioContext;
    if (!AC)
        return 0;
    try {
        Module.acAudio = {ctx: new AC({sampleRate: rate}), next: 0, scheduled: 0, channels: channels, rate: rate};
    } catch (e) {
        console.error('Web Audio: ' + e);
        return 0;
    }
    return 1;
});

/* `data` holds interleaved s16 frames. Returns 0, or -1 when no stream is open. */
EM_JS(int, web_audio_push, (const void *data, int bytes), {
    const a = Module.acAudio;
    if (!a)
        return -1;
    const ch = a.channels;
    const frames = Math.floor(bytes / (2 * ch));
    if (frames === 0)
        return 0;
    const ctx = a.ctx;
    const t = Math.max(ctx.currentTime + 0.02, a.next);
    if (t - ctx.currentTime > 0.25)
        return 0;                       /* far ahead of the clock (suspended context): drop the chunk */
    const buf = ctx.createBuffer(ch, frames, a.rate);
    const base = data >>> 1;
    for (let c = 0; c < ch; c++) {
        const out = buf.getChannelData(c);
        for (let i = 0; i < frames; i++)
            out[i] = HEAP16[base + i * ch + c] / 32768;
    }
    const src = ctx.createBufferSource();
    src.buffer = buf;
    src.connect(ctx.destination);
    src.start(t);
    a.next = t + frames / a.rate;
    a.scheduled++;
    return 0;
});

EM_JS(void, web_audio_close, (void), {
    if (Module.acAudio) {
        Module.acAudio.ctx.close();
        Module.acAudio = null;
    }
});

/* pa_simple_new(server, name, dir, dev, stream_name, spec, map, attr, error) */
void *web_pa_simple_new(void *server, void *name, int dir, void *dev, void *stream_name, void *spec, void *map,
                        void *attr, void *error)
{
    (void)server; (void)name; (void)dir; (void)dev; (void)stream_name; (void)map; (void)attr;
    uint32_t format, rate;
    memcpy(&format, (const uint8_t *)spec + 0, 4);
    memcpy(&rate, (const uint8_t *)spec + 4, 4);
    uint8_t channels = ((const uint8_t *)spec)[8];
    if (format != PA_SAMPLE_S16LE || channels == 0 || channels > 32 || rate == 0 ||
        !web_audio_open((int)rate, channels)) {
        if (error) {
            int e = WEB_AUDIO_ERR;
            memcpy(error, &e, 4);
        }
        return NULL;
    }
    return (void *)1;
}

int web_pa_simple_write(void *h, void *data, size_t bytes, void *error)
{
    (void)h;
    if (web_audio_push(data, (int)bytes) != 0) {
        if (error) {
            int e = WEB_AUDIO_ERR;
            memcpy(error, &e, 4);
        }
        return -1;
    }
    return 0;
}

void web_pa_simple_free(void *h)
{
    (void)h;
    web_audio_close();
}
