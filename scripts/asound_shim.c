/*
 * Minimal real-time ALSA (libasound.so.2) PCM clock shim for Brutal Legend Droid.
 * Allows FMODEx 4.42 (via Box32 wrappedasound) to initialize ALSA cleanly and drives
 * a real-time CLOCK_MONOTONIC audio clock so Bink cutscenes (DF_Logo.bik) and FMOD
 * events advance smoothly instead of stalling on missing audio output.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <pthread.h>

typedef unsigned long snd_pcm_uframes_t;
typedef long snd_pcm_sframes_t;

typedef struct {
    unsigned int rate;
    unsigned int channels;
    int format;
    int access;
    snd_pcm_uframes_t period_size;
    snd_pcm_uframes_t buffer_size;
    unsigned int periods;
    int state; /* 0=OPEN, 1=SETUP, 2=PREPARED, 3=RUNNING, 4=XRUN, 5=DRAINING, 6=PAUSED */
    uint64_t start_ns;
    uint64_t frames_written;
    int logged_write;
    uint8_t* mmap_buf;
    size_t mmap_bytes;
    int audio_fd;
    int audio_tried;
    int16_t* conv_buf;
    size_t conv_cap;
    pthread_mutex_t lock;
    uint64_t stat_writes;
    uint64_t stat_avail;
    uint64_t stat_wait;
    uint64_t stat_delay;
    uint64_t last_stat_ns;
    int last_peak;
} bld_pcm_t;

typedef struct {
    unsigned int rate;
    unsigned int channels;
    int format;
    int access;
    snd_pcm_uframes_t period_size;
    snd_pcm_uframes_t buffer_size;
    unsigned int periods;
} bld_hw_params_t;

typedef struct {
    snd_pcm_uframes_t avail_min;
    snd_pcm_uframes_t start_threshold;
    snd_pcm_uframes_t stop_threshold;
    snd_pcm_uframes_t silence_threshold;
    snd_pcm_uframes_t silence_size;
    snd_pcm_uframes_t boundary;
} bld_sw_params_t;

typedef struct {
    void* addr;
    unsigned int first;
    unsigned int step;
} snd_pcm_channel_area_t;

static uint64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static int fmt_bytes(int fmt) {
    switch (fmt) {
        case 0: case 1: return 1; /* S8, U8 */
        case 2: case 3: case 4: case 5: return 2; /* S16/U16 */
        case 6: case 7: case 8: case 9: return 3; /* S24/U24 */
        case 10: case 11: case 12: case 13: case 14: case 15: return 4; /* S32/U32/FLOAT */
        default: return 2;
    }
}

const char* snd_asoundlib_version(void) { return "1.2.10"; }

const char* snd_strerror(int errnum) {
    if (errnum == 0) return "Success";
    return strerror(errnum < 0 ? -errnum : errnum);
}

int snd_lib_error_set_handler(void* handler) {
    (void)handler;
    return 0;
}

int snd_config_update_free_global(void) { return 0; }

int snd_card_next(int* card) {
    if (!card) return -EINVAL;
    if (*card < 0) *card = 0;
    else *card = -1;
    return 0;
}

int snd_card_get_name(int card, char** name) {
    if (card != 0 || !name) return -ENODEV;
    *name = strdup("BLD Android Audio");
    return 0;
}

int snd_card_get_longname(int card, char** name) {
    return snd_card_get_name(card, name);
}

int snd_device_name_hint(int card, const char* iface, void*** hints) {
    (void)card;
    if (!hints) return -EINVAL;
    if (iface && strcmp(iface, "pcm") != 0) {
        void** arr = (void**)calloc(1, sizeof(void*));
        *hints = arr;
        return 0;
    }
    void** arr = (void**)calloc(2, sizeof(void*));
    arr[0] = strdup("NAMEdefault|DESCBLD Android Default Audio|IOIDOutput");
    *hints = arr;
    return 0;
}

char* snd_device_name_get_hint(const void* hint, const char* id) {
    (void)hint;
    if (!id) return NULL;
    if (strcmp(id, "NAME") == 0) return strdup("default");
    if (strcmp(id, "DESC") == 0) return strdup("BLD Android Default Audio");
    if (strcmp(id, "IOID") == 0) return strdup("Output");
    return NULL;
}

int snd_device_name_free_hint(void** hints) {
    if (!hints) return 0;
    for (int i = 0; hints[i]; i++) free(hints[i]);
    free(hints);
    return 0;
}

int snd_pcm_open(bld_pcm_t** pcmp, const char* name, int stream, int mode) {
    (void)mode;
    if (!pcmp) return -EINVAL;
    const char* en = getenv("BLD_ENABLE_ALSA");
    if (!en || strcmp(en, "1") != 0) {
        return -ENODEV; /* Bypass FMODEx ALSA hang on Box32 until PulseAudio bridge is active */
    }
    if (stream != 0) return -ENODEV; /* Playback only */
    bld_pcm_t* p = (bld_pcm_t*)calloc(1, sizeof(bld_pcm_t));
    if (!p) return -ENOMEM;
    p->rate = 48000;
    p->channels = 2;
    p->format = 2; /* SND_PCM_FORMAT_S16_LE */
    p->access = 3; /* RW_INTERLEAVED */
    p->period_size = 1024;
    p->periods = 4;
    p->buffer_size = 4096;
    p->state = 0;
    p->audio_fd = -1;
    p->audio_tried = 0;
    pthread_mutex_init(&p->lock, NULL);
    *pcmp = p;
    fprintf(stderr, "[bld-alsa] snd_pcm_open(%s) OK\n", name ? name : "default");
    fflush(stderr);
    return 0;
}

int snd_pcm_close(bld_pcm_t* pcm) {
    if (!pcm) return 0;
    if (pcm->audio_fd >= 0) close(pcm->audio_fd);
    free(pcm->conv_buf);
    free(pcm->mmap_buf);
    pthread_mutex_destroy(&pcm->lock);
    free(pcm);
    return 0;
}

const char* snd_pcm_name(bld_pcm_t* pcm) {
    (void)pcm;
    return "default";
}

int snd_pcm_nonblock(bld_pcm_t* pcm, int nonblock) {
    (void)pcm; (void)nonblock;
    return 0;
}

int snd_pcm_prepare(bld_pcm_t* pcm) {
    if (!pcm) return -EINVAL;
    pcm->state = 2; /* PREPARED */
    pcm->start_ns = now_ns();
    pcm->frames_written = 0;
    return 0;
}

int snd_pcm_start(bld_pcm_t* pcm) {
    if (!pcm) return -EINVAL;
    pcm->state = 3; /* RUNNING */
    if (!pcm->start_ns) pcm->start_ns = now_ns();
    return 0;
}

int snd_pcm_drop(bld_pcm_t* pcm) {
    if (!pcm) return -EINVAL;
    pcm->state = 1;
    return 0;
}

int snd_pcm_drain(bld_pcm_t* pcm) {
    if (!pcm) return -EINVAL;
    pcm->state = 1;
    return 0;
}

int snd_pcm_reset(bld_pcm_t* pcm) {
    if (!pcm) return -EINVAL;
    pcm->start_ns = now_ns();
    pcm->frames_written = 0;
    return 0;
}

int snd_pcm_pause(bld_pcm_t* pcm, int enable) {
    if (!pcm) return -EINVAL;
    pcm->state = enable ? 6 : 3;
    return 0;
}

int snd_pcm_resume(bld_pcm_t* pcm) {
    if (!pcm) return -EINVAL;
    pcm->state = 3;
    return 0;
}

int snd_pcm_state(bld_pcm_t* pcm) {
    return pcm ? pcm->state : 0;
}

int snd_pcm_recover(bld_pcm_t* pcm, int err, int silent) {
    (void)silent;
    if (!pcm) return err;
    if (err == -EPIPE || err == -ESTRPIPE || err == -EINTR) {
        snd_pcm_prepare(pcm);
        return 0;
    }
    return err;
}

static uint64_t played_frames(bld_pcm_t* pcm) {
    if (!pcm || !pcm->start_ns || pcm->rate == 0) return 0;
    uint64_t dt = now_ns() - pcm->start_ns;
    return (dt * (uint64_t)pcm->rate) / 1000000000ULL;
}

snd_pcm_sframes_t snd_pcm_avail_update(bld_pcm_t* pcm) {
    if (!pcm) return -EINVAL;
    pcm->stat_avail++;
    if (pcm->state < 3) return (snd_pcm_sframes_t)pcm->buffer_size;
    uint64_t played = played_frames(pcm);
    uint64_t buffered = (pcm->frames_written > played) ? (pcm->frames_written - played) : 0;
    if (buffered >= pcm->buffer_size) return 0;
    return (snd_pcm_sframes_t)(pcm->buffer_size - buffered);
}

snd_pcm_sframes_t snd_pcm_avail(bld_pcm_t* pcm) {
    return snd_pcm_avail_update(pcm);
}

int snd_pcm_delay(bld_pcm_t* pcm, snd_pcm_sframes_t* delayp) {
    if (!pcm || !delayp) return -EINVAL;
    pcm->stat_delay++;
    uint64_t played = played_frames(pcm);
    *delayp = (pcm->frames_written > played) ? (snd_pcm_sframes_t)(pcm->frames_written - played) : 0;
    return 0;
}

int snd_pcm_wait(bld_pcm_t* pcm, int timeout) {
    if (!pcm) return -EINVAL;
    pcm->stat_wait++;
    snd_pcm_sframes_t av = snd_pcm_avail_update(pcm);
    if (av >= (snd_pcm_sframes_t)pcm->period_size) return 1;
    int sleep_ms = 10;
    if (pcm->rate > 0 && pcm->period_size > 0) {
        sleep_ms = (int)((pcm->period_size * 1000ULL) / pcm->rate);
        if (sleep_ms < 2) sleep_ms = 2;
        if (sleep_ms > 50) sleep_ms = 50;
    }
    if (timeout >= 0 && sleep_ms > timeout) sleep_ms = timeout;
    if (sleep_ms > 0) usleep((useconds_t)sleep_ms * 1000u);
    return 1;
}

static int bld_send_all(int fd, const void* data, size_t len) {
    const uint8_t* p = (const uint8_t*)data;
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = send(fd, p + sent, len - sent, MSG_NOSIGNAL);
        if (n <= 0) return -1;
        sent += (size_t)n;
    }
    return 0;
}

static void bld_audio_connect(bld_pcm_t* pcm) {
    if (pcm->audio_fd >= 0 || pcm->audio_tried >= 3) return;
    pcm->audio_tried++;
    const char* port_str = getenv("BLD_AUDIO_PORT");
    if (!port_str || !port_str[0]) {
        fprintf(stderr, "[bld-alsa] BLD_AUDIO_PORT yoxdur\n");
        fflush(stderr);
        return;
    }
    int port = atoi(port_str);
    if (port <= 0 || port > 65535) return;

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        fprintf(stderr, "[bld-alsa] socket(AF_INET) xəta: errno=%d (%s)\n", errno, strerror(errno));
        fflush(stderr);
        return;
    }
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    struct timeval tv;
    int sndbuf = 32768;
    setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sndbuf, sizeof(sndbuf));
    tv.tv_sec = 0;
    tv.tv_usec = 500000; /* 500ms send timeout so FMOD thread can NEVER deadlock */
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(fd, (struct sockaddr*)&addr, sizeof(addr)) != 0) {
        fprintf(stderr, "[bld-alsa] connect(127.0.0.1:%d) xəta: errno=%d (%s)\n", port, errno, strerror(errno));
        fflush(stderr);
        close(fd);
        return;
    }
    uint32_t hdr[2] = { pcm->rate ? pcm->rate : 48000u, pcm->channels ? pcm->channels : 2u };
    if (bld_send_all(fd, hdr, sizeof(hdr)) != 0) {
        fprintf(stderr, "[bld-alsa] header send xəta: errno=%d\n", errno);
        fflush(stderr);
        close(fd);
        return;
    }
    pcm->audio_fd = fd;
    fprintf(stderr, "[bld-alsa] Android AudioTrack qoşuldu (127.0.0.1:%d, %u Hz, %u ch, fmt=%d)\n",
            port, hdr[0], hdr[1], pcm->format);
    fflush(stderr);
}

static void bld_audio_push(bld_pcm_t* pcm, const void* buffer, snd_pcm_uframes_t frames) {
    if (!pcm || !buffer || frames == 0) return;
    if (pcm->audio_fd < 0) bld_audio_connect(pcm);
    if (pcm->audio_fd < 0) return;

    unsigned int ch = pcm->channels ? pcm->channels : 2u;
    size_t samples = (size_t)frames * (size_t)ch;
    const void* out_ptr = buffer;
    uint32_t out_bytes = (uint32_t)(samples * 2u);

    if (pcm->format != 2) { /* Convert non-S16_LE (e.g., FLOAT_LE=14 or S32_LE=10) to S16_LE */
        if (samples > pcm->conv_cap) {
            int16_t* nb = (int16_t*)realloc(pcm->conv_buf, samples * sizeof(int16_t));
            if (!nb) return;
            pcm->conv_buf = nb;
            pcm->conv_cap = samples;
        }
        if (pcm->format == 14) {
            const float* fp = (const float*)buffer;
            for (size_t i = 0; i < samples; i++) {
                float v = fp[i];
                if (v > 1.0f) v = 1.0f;
                else if (v < -1.0f) v = -1.0f;
                pcm->conv_buf[i] = (int16_t)(v * 32767.0f);
            }
        } else if (pcm->format == 10) {
            const int32_t* ip = (const int32_t*)buffer;
            for (size_t i = 0; i < samples; i++) {
                pcm->conv_buf[i] = (int16_t)(ip[i] >> 16);
            }
        } else {
            return;
        }
        out_ptr = pcm->conv_buf;
    }

    {
        const int16_t* sp = (const int16_t*)out_ptr;
        int pk = 0;
        for (size_t i = 0; i < samples; i += 8) {
            int v = sp[i] < 0 ? -sp[i] : sp[i];
            if (v > pk) pk = v;
        }
        if (pk > pcm->last_peak) pcm->last_peak = pk;
    }
    if (bld_send_all(pcm->audio_fd, &out_bytes, sizeof(out_bytes)) != 0 ||
        bld_send_all(pcm->audio_fd, out_ptr, out_bytes) != 0) {
        close(pcm->audio_fd);
        pcm->audio_fd = -1;
    }
}

snd_pcm_sframes_t snd_pcm_writei(bld_pcm_t* pcm, const void* buffer, snd_pcm_uframes_t size) {
    if (!pcm) return -EINVAL;
    if (pcm->state < 3) {
        pcm->state = 3;
        pcm->start_ns = now_ns();
        pcm->frames_written = 0;
    }
    if (!pcm->logged_write) {
        pcm->logged_write = 1;
        fprintf(stderr, "[bld-alsa] Audio clock running (%u Hz, %u ch, fmt=%d, period=%lu, write=%lu)\n",
                pcm->rate, pcm->channels, pcm->format, (unsigned long)pcm->period_size, (unsigned long)size);
        fflush(stderr);
    }
    pthread_mutex_lock(&pcm->lock);
    pcm->stat_writes++;
    uint64_t t_now = now_ns();
    uint64_t played = played_frames(pcm);
    if (played > pcm->frames_written + pcm->buffer_size) {
        /* Resync monotonic clock after pause/init gap so FMOD never spins */
        pcm->frames_written = played;
    }
    bld_audio_push(pcm, buffer, size);
    pcm->frames_written += size;

    /* ALWAYS pace to real-time so FMOD never floods TCP buffer or inflates delay */
    uint64_t sleep_us = 0;
    if (pcm->frames_written > played + pcm->buffer_size) {
        uint64_t excess = pcm->frames_written - (played + pcm->buffer_size);
        sleep_us = (excess * 1000000ULL) / (pcm->rate ? pcm->rate : 48000u);
        if (sleep_us > 40000ULL) sleep_us = 40000ULL;
    }
    if (!pcm->last_stat_ns) pcm->last_stat_ns = t_now;
    if (t_now - pcm->last_stat_ns >= 5000000000ULL) {
        pcm->last_stat_ns = t_now;
        fprintf(stderr, "[bld-alsa-stat] writes=%llu avail=%llu wait=%llu delay=%llu fd=%d peak=%d\n",
                (unsigned long long)pcm->stat_writes,
                (unsigned long long)pcm->stat_avail,
                (unsigned long long)pcm->stat_wait,
                (unsigned long long)pcm->stat_delay,
                pcm->audio_fd, pcm->last_peak);
        fflush(stderr);
        pcm->last_peak = 0;
    }
    pthread_mutex_unlock(&pcm->lock);
    if (sleep_us > 0) usleep((useconds_t)sleep_us);
    return (snd_pcm_sframes_t)size;
}

snd_pcm_sframes_t snd_pcm_writen(bld_pcm_t* pcm, void** bufs, snd_pcm_uframes_t size) {
    (void)bufs;
    return snd_pcm_writei(pcm, NULL, size);
}

int snd_pcm_mmap_begin(bld_pcm_t* pcm, const snd_pcm_channel_area_t** areas,
                       snd_pcm_uframes_t* offset, snd_pcm_uframes_t* frames) {
    if (!pcm || !areas || !offset || !frames) return -EINVAL;
    size_t fb = (size_t)fmt_bytes(pcm->format) * (size_t)(pcm->channels ? pcm->channels : 2);
    size_t need = (size_t)pcm->buffer_size * fb;
    if (need > pcm->mmap_bytes) {
        free(pcm->mmap_buf);
        pcm->mmap_buf = (uint8_t*)calloc(1, need);
        pcm->mmap_bytes = pcm->mmap_buf ? need : 0;
    }
    static snd_pcm_channel_area_t s_areas[8];
    unsigned int ch = pcm->channels ? pcm->channels : 2;
    if (ch > 8) ch = 8;
    unsigned int bits = (unsigned int)fmt_bytes(pcm->format) * 8u;
    for (unsigned int i = 0; i < ch; i++) {
        s_areas[i].addr = pcm->mmap_buf;
        s_areas[i].first = i * bits;
        s_areas[i].step = ch * bits;
    }
    *areas = s_areas;
    *offset = 0;
    if (*frames > pcm->period_size) *frames = pcm->period_size;
    return 0;
}

snd_pcm_sframes_t snd_pcm_mmap_commit(bld_pcm_t* pcm, snd_pcm_uframes_t offset, snd_pcm_uframes_t frames) {
    const void* ptr = NULL;
    if (pcm && pcm->mmap_buf) {
        size_t fb = (size_t)fmt_bytes(pcm->format) * (size_t)(pcm->channels ? pcm->channels : 2);
        ptr = pcm->mmap_buf + (size_t)offset * fb;
    }
    return snd_pcm_writei(pcm, ptr, frames);
}

/* HW params */
size_t snd_pcm_hw_params_sizeof(void) { return sizeof(bld_hw_params_t); }

int snd_pcm_hw_params_malloc(bld_hw_params_t** ptr) {
    if (!ptr) return -EINVAL;
    *ptr = (bld_hw_params_t*)calloc(1, sizeof(bld_hw_params_t));
    return *ptr ? 0 : -ENOMEM;
}

void snd_pcm_hw_params_free(bld_hw_params_t* obj) { free(obj); }

int snd_pcm_hw_params_any(bld_pcm_t* pcm, bld_hw_params_t* params) {
    if (!pcm || !params) return -EINVAL;
    params->rate = pcm->rate;
    params->channels = pcm->channels;
    params->format = pcm->format;
    params->access = pcm->access;
    params->period_size = pcm->period_size;
    params->buffer_size = pcm->buffer_size;
    params->periods = pcm->periods;
    return 0;
}

int snd_pcm_hw_params_set_access(bld_pcm_t* pcm, bld_hw_params_t* params, int access) {
    (void)pcm; if (params) params->access = access; return 0;
}
int snd_pcm_hw_params_set_format(bld_pcm_t* pcm, bld_hw_params_t* params, int format) {
    (void)pcm; if (params) params->format = format; return 0;
}
int snd_pcm_hw_params_test_format(bld_pcm_t* pcm, bld_hw_params_t* params, int format) {
    (void)pcm; (void)params; (void)format; return 0;
}
int snd_pcm_hw_params_set_channels(bld_pcm_t* pcm, bld_hw_params_t* params, unsigned int val) {
    (void)pcm; if (params && val > 0) params->channels = val; return 0;
}
int snd_pcm_hw_params_set_channels_near(bld_pcm_t* pcm, bld_hw_params_t* params, unsigned int* val) {
    (void)pcm; if (params && val && *val > 0) params->channels = *val; return 0;
}
int snd_pcm_hw_params_get_channels(const bld_hw_params_t* params, unsigned int* val) {
    if (val) *val = params ? params->channels : 2; return 0;
}
int snd_pcm_hw_params_get_channels_max(const bld_hw_params_t* params, unsigned int* val) {
    (void)params; if (val) *val = 8; return 0;
}
int snd_pcm_hw_params_get_channels_min(const bld_hw_params_t* params, unsigned int* val) {
    (void)params; if (val) *val = 1; return 0;
}
int snd_pcm_hw_params_set_rate(bld_pcm_t* pcm, bld_hw_params_t* params, unsigned int val, int dir) {
    (void)pcm; (void)dir; if (params && val > 0) params->rate = val; return 0;
}
int snd_pcm_hw_params_set_rate_near(bld_pcm_t* pcm, bld_hw_params_t* params, unsigned int* val, int* dir) {
    (void)pcm; (void)dir; if (params && val && *val > 0) params->rate = *val; return 0;
}
int snd_pcm_hw_params_set_rate_resample(bld_pcm_t* pcm, bld_hw_params_t* params, unsigned int val) {
    (void)pcm; (void)params; (void)val; return 0;
}
int snd_pcm_hw_params_get_rate(const bld_hw_params_t* params, unsigned int* val, int* dir) {
    if (val) *val = params ? params->rate : 48000;
    if (dir) *dir = 0;
    return 0;
}
int snd_pcm_hw_params_set_period_size(bld_pcm_t* pcm, bld_hw_params_t* params, snd_pcm_uframes_t val, int dir) {
    (void)pcm; (void)dir; if (params && val > 0) params->period_size = val; return 0;
}
int snd_pcm_hw_params_set_period_size_near(bld_pcm_t* pcm, bld_hw_params_t* params, snd_pcm_uframes_t* val, int* dir) {
    (void)pcm; (void)dir; if (params && val && *val > 0) params->period_size = *val; return 0;
}
int snd_pcm_hw_params_get_period_size(const bld_hw_params_t* params, snd_pcm_uframes_t* val, int* dir) {
    if (val) *val = params ? params->period_size : 1024;
    if (dir) *dir = 0;
    return 0;
}
int snd_pcm_hw_params_set_periods(bld_pcm_t* pcm, bld_hw_params_t* params, unsigned int val, int dir) {
    (void)pcm; (void)dir; if (params && val > 0) { params->periods = val; params->buffer_size = params->period_size * val; } return 0;
}
int snd_pcm_hw_params_set_periods_near(bld_pcm_t* pcm, bld_hw_params_t* params, unsigned int* val, int* dir) {
    (void)pcm; (void)dir; if (params && val && *val > 0) { params->periods = *val; params->buffer_size = params->period_size * (*val); } return 0;
}
int snd_pcm_hw_params_get_periods(const bld_hw_params_t* params, unsigned int* val, int* dir) {
    if (val) *val = params ? params->periods : 4;
    if (dir) *dir = 0;
    return 0;
}
int snd_pcm_hw_params_set_buffer_size(bld_pcm_t* pcm, bld_hw_params_t* params, snd_pcm_uframes_t val) {
    (void)pcm; if (params && val > 0) params->buffer_size = val; return 0;
}
int snd_pcm_hw_params_set_buffer_size_near(bld_pcm_t* pcm, bld_hw_params_t* params, snd_pcm_uframes_t* val) {
    (void)pcm; if (params && val && *val > 0) params->buffer_size = *val; return 0;
}
int snd_pcm_hw_params_get_buffer_size(const bld_hw_params_t* params, snd_pcm_uframes_t* val) {
    if (val) *val = params ? params->buffer_size : 4096; return 0;
}
int snd_pcm_hw_params_set_buffer_time_near(bld_pcm_t* pcm, bld_hw_params_t* params, unsigned int* val, int* dir) {
    (void)pcm; (void)dir;
    if (params && val && *val > 0) {
        params->buffer_size = (snd_pcm_uframes_t)(((uint64_t)(*val) * params->rate) / 1000000ULL);
        if (params->buffer_size < 1024) params->buffer_size = 1024;
    }
    return 0;
}
int snd_pcm_hw_params_set_period_time_near(bld_pcm_t* pcm, bld_hw_params_t* params, unsigned int* val, int* dir) {
    (void)pcm; (void)dir;
    if (params && val && *val > 0) {
        params->period_size = (snd_pcm_uframes_t)(((uint64_t)(*val) * params->rate) / 1000000ULL);
        if (params->period_size < 256) params->period_size = 256;
    }
    return 0;
}
int snd_pcm_hw_params_can_pause(const bld_hw_params_t* params) { (void)params; return 1; }

int snd_pcm_hw_params(bld_pcm_t* pcm, bld_hw_params_t* params) {
    if (!pcm || !params) return -EINVAL;
    if (params->rate > 0) pcm->rate = params->rate;
    if (params->channels > 0) pcm->channels = params->channels;
    pcm->format = params->format;
    pcm->access = params->access;
    if (params->period_size > 0) pcm->period_size = params->period_size;
    if (params->buffer_size > 0) pcm->buffer_size = params->buffer_size;
    if (params->periods > 0) pcm->periods = params->periods;
    pcm->state = 2; /* PREPARED */
    return 0;
}

/* SW params */
size_t snd_pcm_sw_params_sizeof(void) { return sizeof(bld_sw_params_t); }
int snd_pcm_sw_params_malloc(bld_sw_params_t** ptr) {
    if (!ptr) return -EINVAL;
    *ptr = (bld_sw_params_t*)calloc(1, sizeof(bld_sw_params_t));
    return *ptr ? 0 : -ENOMEM;
}
void snd_pcm_sw_params_free(bld_sw_params_t* obj) { free(obj); }
int snd_pcm_sw_params_current(bld_pcm_t* pcm, bld_sw_params_t* params) {
    if (!pcm || !params) return -EINVAL;
    params->avail_min = pcm->period_size;
    params->start_threshold = pcm->period_size;
    params->stop_threshold = pcm->buffer_size;
    params->boundary = 0x40000000UL;
    return 0;
}
int snd_pcm_sw_params_set_avail_min(bld_pcm_t* pcm, bld_sw_params_t* params, snd_pcm_uframes_t val) {
    (void)pcm; if (params) params->avail_min = val; return 0;
}
int snd_pcm_sw_params_set_start_threshold(bld_pcm_t* pcm, bld_sw_params_t* params, snd_pcm_uframes_t val) {
    (void)pcm; if (params) params->start_threshold = val; return 0;
}
int snd_pcm_sw_params_set_stop_threshold(bld_pcm_t* pcm, bld_sw_params_t* params, snd_pcm_uframes_t val) {
    (void)pcm; if (params) params->stop_threshold = val; return 0;
}
int snd_pcm_sw_params_get_boundary(const bld_sw_params_t* params, snd_pcm_uframes_t* val) {
    if (val) *val = (params && params->boundary) ? params->boundary : 0x40000000UL;
    return 0;
}
int snd_pcm_sw_params(bld_pcm_t* pcm, bld_sw_params_t* params) {
    (void)pcm; (void)params; return 0;
}

/* Format / frame helpers */
int snd_pcm_format_width(int format) { return fmt_bytes(format) * 8; }
int snd_pcm_format_physical_width(int format) { return fmt_bytes(format) * 8; }
ssize_t snd_pcm_frames_to_bytes(bld_pcm_t* pcm, snd_pcm_sframes_t frames) {
    int ch = (pcm && pcm->channels) ? (int)pcm->channels : 2;
    int fb = pcm ? fmt_bytes(pcm->format) : 2;
    return (ssize_t)(frames * ch * fb);
}
snd_pcm_sframes_t snd_pcm_bytes_to_frames(bld_pcm_t* pcm, ssize_t bytes) {
    int ch = (pcm && pcm->channels) ? (int)pcm->channels : 2;
    int fb = pcm ? fmt_bytes(pcm->format) : 2;
    int d = ch * fb;
    return d > 0 ? (snd_pcm_sframes_t)(bytes / d) : 0;
}
int snd_pcm_format_set_silence(int format, void* buf, unsigned int samples) {
    if (buf && samples > 0) memset(buf, 0, (size_t)samples * (size_t)fmt_bytes(format));
    return 0;
}

/* Additional ALSA symbols resolved via dlsym() by FMODEx 4.42 */
snd_pcm_sframes_t snd_pcm_readi(bld_pcm_t* pcm, void* buffer, snd_pcm_uframes_t size) {
    if (!pcm) return -EINVAL;
    if (buffer && size > 0) {
        size_t bytes = (size_t)size * (size_t)(pcm->channels ? pcm->channels : 2) * (size_t)fmt_bytes(pcm->format);
        memset(buffer, 0, bytes);
    }
    return (snd_pcm_sframes_t)size;
}

snd_pcm_sframes_t snd_pcm_readn(bld_pcm_t* pcm, void** bufs, snd_pcm_uframes_t size) {
    (void)bufs;
    return pcm ? (snd_pcm_sframes_t)size : -EINVAL;
}

snd_pcm_sframes_t snd_pcm_mmap_writei(bld_pcm_t* pcm, const void* buffer, snd_pcm_uframes_t size) {
    return snd_pcm_writei(pcm, buffer, size);
}

snd_pcm_sframes_t snd_pcm_mmap_readi(bld_pcm_t* pcm, void* buffer, snd_pcm_uframes_t size) {
    return snd_pcm_readi(pcm, buffer, size);
}

snd_pcm_sframes_t snd_pcm_mmap_writen(bld_pcm_t* pcm, void** bufs, snd_pcm_uframes_t size) {
    return snd_pcm_writen(pcm, bufs, size);
}

snd_pcm_sframes_t snd_pcm_mmap_readn(bld_pcm_t* pcm, void** bufs, snd_pcm_uframes_t size) {
    return snd_pcm_readn(pcm, bufs, size);
}

int snd_pcm_hwsync(bld_pcm_t* pcm) { return pcm ? 0 : -EINVAL; }
snd_pcm_sframes_t snd_pcm_forward(bld_pcm_t* pcm, snd_pcm_uframes_t frames) { return pcm ? (snd_pcm_sframes_t)frames : -EINVAL; }
snd_pcm_sframes_t snd_pcm_rewind(bld_pcm_t* pcm, snd_pcm_uframes_t frames) { return pcm ? (snd_pcm_sframes_t)frames : -EINVAL; }

int snd_pcm_poll_descriptors_count(bld_pcm_t* pcm) { (void)pcm; return 0; }
int snd_pcm_poll_descriptors(bld_pcm_t* pcm, void* pfds, unsigned int space) { (void)pcm; (void)pfds; (void)space; return 0; }
int snd_pcm_poll_descriptors_revents(bld_pcm_t* pcm, void* pfds, unsigned int nfds, unsigned short* revents) {
    (void)pcm; (void)pfds; (void)nfds; if (revents) *revents = 0; return 0;
}

/* PCM info & CTL helpers */
size_t snd_pcm_info_sizeof(void) { return 64; }
int snd_pcm_info_malloc(void** ptr) { if (!ptr) return -EINVAL; *ptr = calloc(1, 64); return *ptr ? 0 : -ENOMEM; }
void snd_pcm_info_free(void* obj) { free(obj); }
void snd_pcm_info_set_device(void* obj, unsigned int val) { (void)obj; (void)val; }
void snd_pcm_info_set_subdevice(void* obj, unsigned int val) { (void)obj; (void)val; }
void snd_pcm_info_set_stream(void* obj, int val) { (void)obj; (void)val; }
const char* snd_pcm_info_get_name(const void* obj) { (void)obj; return "BLD Android Audio"; }
const char* snd_pcm_info_get_id(const void* obj) { (void)obj; return "default"; }
int snd_pcm_info_get_card(const void* obj) { (void)obj; return 0; }

int snd_ctl_open(void** ctl, const char* name, int mode) {
    (void)name; (void)mode;
    if (!ctl) return -EINVAL;
    *ctl = calloc(1, 16);
    return *ctl ? 0 : -ENOMEM;
}
int snd_ctl_close(void* ctl) { free(ctl); return 0; }
size_t snd_ctl_card_info_sizeof(void) { return 64; }
int snd_ctl_card_info_malloc(void** ptr) { if (!ptr) return -EINVAL; *ptr = calloc(1, 64); return *ptr ? 0 : -ENOMEM; }
void snd_ctl_card_info_free(void* obj) { free(obj); }
int snd_ctl_card_info(void* ctl, void* info) { (void)ctl; (void)info; return 0; }
const char* snd_ctl_card_info_get_name(const void* info) { (void)info; return "BLD Android Audio"; }
const char* snd_ctl_card_info_get_id(const void* info) { (void)info; return "BLD"; }
int snd_ctl_pcm_next_device(void* ctl, int* device) {
    (void)ctl;
    if (!device) return -EINVAL;
    *device = (*device < 0) ? 0 : -1;
    return 0;
}
int snd_ctl_pcm_info(void* ctl, void* info) { (void)ctl; (void)info; return 0; }

/* Extra hw_params / sw_params / status / format helpers */
int snd_pcm_hw_params_test_rate(bld_pcm_t* pcm, bld_hw_params_t* params, unsigned int val, int dir) {
    (void)pcm; (void)params; (void)val; (void)dir; return 0;
}
int snd_pcm_hw_params_test_channels(bld_pcm_t* pcm, bld_hw_params_t* params, unsigned int val) {
    (void)pcm; (void)params; (void)val; return 0;
}
int snd_pcm_hw_params_test_access(bld_pcm_t* pcm, bld_hw_params_t* params, int access) {
    (void)pcm; (void)params; (void)access; return 0;
}
int snd_pcm_hw_params_get_rate_min(const bld_hw_params_t* params, unsigned int* val, int* dir) {
    (void)params; if (val) *val = 8000; if (dir) *dir = 0; return 0;
}
int snd_pcm_hw_params_get_rate_max(const bld_hw_params_t* params, unsigned int* val, int* dir) {
    (void)params; if (val) *val = 96000; if (dir) *dir = 0; return 0;
}
int snd_pcm_hw_params_get_format(const bld_hw_params_t* params, int* val) {
    if (val) *val = params ? params->format : 2; return 0;
}
int snd_pcm_hw_params_get_access(const bld_hw_params_t* params, int* val) {
    if (val) *val = params ? params->access : 3; return 0;
}
void snd_pcm_hw_params_copy(bld_hw_params_t* dst, const bld_hw_params_t* src) {
    if (dst && src) memcpy(dst, src, sizeof(bld_hw_params_t));
}
int snd_pcm_sw_params_set_xfer_align(bld_pcm_t* pcm, bld_sw_params_t* params, snd_pcm_uframes_t val) {
    (void)pcm; (void)params; (void)val; return 0;
}
int snd_pcm_sw_params_set_tstamp_mode(bld_pcm_t* pcm, bld_sw_params_t* params, int val) {
    (void)pcm; (void)params; (void)val; return 0;
}
int snd_pcm_sw_params_set_silence_threshold(bld_pcm_t* pcm, bld_sw_params_t* params, snd_pcm_uframes_t val) {
    (void)pcm; if (params) params->silence_threshold = val; return 0;
}
int snd_pcm_sw_params_set_silence_size(bld_pcm_t* pcm, bld_sw_params_t* params, snd_pcm_uframes_t val) {
    (void)pcm; if (params) params->silence_size = val; return 0;
}
size_t snd_pcm_status_sizeof(void) { return 64; }
int snd_pcm_status_malloc(void** ptr) { if (!ptr) return -EINVAL; *ptr = calloc(1, 64); return *ptr ? 0 : -ENOMEM; }
void snd_pcm_status_free(void* obj) { free(obj); }
int snd_pcm_status(bld_pcm_t* pcm, void* status) {
    if (!pcm || !status) return -EINVAL;
    *(int*)status = pcm->state;
    return 0;
}
int snd_pcm_status_get_state(const void* status) { return status ? *(const int*)status : 3; }
snd_pcm_uframes_t snd_pcm_status_get_avail(const void* status) { (void)status; return 2048; }
snd_pcm_sframes_t snd_pcm_status_get_delay(const void* status) { (void)status; return 1024; }
ssize_t snd_pcm_format_size(int format, size_t samples) { return (ssize_t)(samples * (size_t)fmt_bytes(format)); }
const char* snd_pcm_format_name(int format) { (void)format; return "S16_LE"; }
const char* snd_pcm_format_description(int format) { (void)format; return "Signed 16 bit Little Endian"; }
