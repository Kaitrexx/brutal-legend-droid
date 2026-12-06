/*
 * Lightweight PulseAudio (libpulse.so.0) -> Android AudioTrack TCP bridge
 * for Brutal Legend Droid (Box64/BOX32 + FMODEx 4.42).
 *
 * Implements the PulseAudio threaded-mainloop + standard mainloop async API
 * natively on ARM64 glibc so Box32's wrappedlibpulse routes FMODEx audio
 * directly into Kotlin's AudioServer (127.0.0.1:$BLD_AUDIO_PORT, S16_LE PCM).
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <math.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

/* =========================================================================
 * Official PulseAudio ABI types & constants
 * ========================================================================= */
#define PA_CHANNELS_MAX 32u
#define PA_VOLUME_NORM  0x10000u
#define PA_INVALID_INDEX ((uint32_t)-1)

typedef uint64_t pa_usec_t;
typedef uint32_t pa_volume_t;

typedef enum pa_sample_format {
    PA_SAMPLE_U8 = 0,
    PA_SAMPLE_ALAW = 1,
    PA_SAMPLE_ULAW = 2,
    PA_SAMPLE_S16LE = 3,
    PA_SAMPLE_S16BE = 4,
    PA_SAMPLE_FLOAT32LE = 5,
    PA_SAMPLE_FLOAT32BE = 6,
    PA_SAMPLE_S32LE = 7,
    PA_SAMPLE_S32BE = 8,
    PA_SAMPLE_S24LE = 9,
    PA_SAMPLE_S24BE = 10,
    PA_SAMPLE_S24_32LE = 11,
    PA_SAMPLE_S24_32BE = 12,
    PA_SAMPLE_MAX = 13,
    PA_SAMPLE_INVALID = -1
} pa_sample_format_t;

typedef struct pa_sample_spec {
    pa_sample_format_t format;
    uint32_t rate;
    uint8_t channels;
} pa_sample_spec;

typedef enum pa_channel_position {
    PA_CHANNEL_POSITION_INVALID = -1,
    PA_CHANNEL_POSITION_MONO = 0,
    PA_CHANNEL_POSITION_FRONT_LEFT = 1,
    PA_CHANNEL_POSITION_FRONT_RIGHT = 2,
    PA_CHANNEL_POSITION_FRONT_CENTER = 3,
    PA_CHANNEL_POSITION_REAR_CENTER = 4,
    PA_CHANNEL_POSITION_REAR_LEFT = 5,
    PA_CHANNEL_POSITION_REAR_RIGHT = 6,
    PA_CHANNEL_POSITION_LFE = 7
} pa_channel_position_t;

typedef struct pa_channel_map {
    uint8_t channels;
    pa_channel_position_t map[PA_CHANNELS_MAX];
} pa_channel_map;

typedef struct pa_cvolume {
    uint8_t channels;
    pa_volume_t values[PA_CHANNELS_MAX];
} pa_cvolume;

typedef struct pa_buffer_attr {
    uint32_t maxlength;
    uint32_t tlength;
    uint32_t prebuf;
    uint32_t minreq;
    uint32_t fragsize;
} pa_buffer_attr;

typedef enum pa_context_state {
    PA_CONTEXT_UNCONNECTED = 0,
    PA_CONTEXT_CONNECTING = 1,
    PA_CONTEXT_AUTHORIZING = 2,
    PA_CONTEXT_SETTING_NAME = 3,
    PA_CONTEXT_READY = 4,
    PA_CONTEXT_FAILED = 5,
    PA_CONTEXT_TERMINATED = 6
} pa_context_state_t;

typedef enum pa_stream_state {
    PA_STREAM_UNCONNECTED = 0,
    PA_STREAM_CREATING = 1,
    PA_STREAM_READY = 2,
    PA_STREAM_FAILED = 3,
    PA_STREAM_TERMINATED = 4
} pa_stream_state_t;

typedef enum pa_operation_state {
    PA_OPERATION_RUNNING = 0,
    PA_OPERATION_DONE = 1,
    PA_OPERATION_CANCELLED = 2
} pa_operation_state_t;

typedef enum pa_seek_mode {
    PA_SEEK_RELATIVE = 0,
    PA_SEEK_ABSOLUTE = 1,
    PA_SEEK_RELATIVE_ON_READ = 2,
    PA_SEEK_RELATIVE_END = 3
} pa_seek_mode_t;

typedef enum pa_stream_flags {
    PA_STREAM_NOFLAGS = 0x0000u,
    PA_STREAM_START_CORKED = 0x0001u
} pa_stream_flags_t;

typedef struct pa_timing_info {
    struct timeval timestamp;
    int synchronized_clocks;
    pa_usec_t sink_usec;
    pa_usec_t source_usec;
    pa_usec_t transport_usec;
    int playing;
    int write_index_corrupt;
    int64_t write_index;
    int read_index_corrupt;
    int64_t read_index;
    pa_usec_t configured_sink_usec;
    pa_usec_t configured_source_usec;
    int64_t since_underrun;
} pa_timing_info;

typedef struct pa_proplist {
    int dummy;
} pa_proplist;

typedef struct pa_server_info {
    const char *user_name;
    const char *host_name;
    const char *server_version;
    const char *server_name;
    pa_sample_spec sample_spec;
    const char *default_sink_name;
    const char *default_source_name;
    uint32_t cookie;
    pa_channel_map channel_map;
} pa_server_info;

typedef struct pa_sink_info {
    const char *name;
    uint32_t index;
    const char *description;
    pa_sample_spec sample_spec;
    pa_channel_map channel_map;
    uint32_t owner_module;
    pa_cvolume volume;
    int mute;
    uint32_t monitor_source;
    const char *monitor_source_name;
    pa_usec_t latency;
    const char *driver;
    int flags;
    pa_proplist *proplist;
    pa_usec_t configured_latency;
    pa_volume_t base_volume;
    int state;
    uint32_t n_volume_steps;
    uint32_t card;
    uint32_t n_ports;
    void **ports;
    void *active_port;
    uint8_t n_formats;
    void **formats;
} pa_sink_info;

typedef struct pa_mainloop_api pa_mainloop_api;
typedef struct pa_threaded_mainloop pa_threaded_mainloop;
typedef struct pa_mainloop pa_mainloop;
typedef struct pa_context pa_context;
typedef struct pa_stream pa_stream;
typedef struct pa_operation pa_operation;

typedef void (*pa_free_cb_t)(void *p);
typedef void (*pa_context_notify_cb_t)(pa_context *c, void *userdata);
typedef void (*pa_context_success_cb_t)(pa_context *c, int success, void *userdata);
typedef void (*pa_server_info_cb_t)(pa_context *c, const pa_server_info *i, void *userdata);
typedef void (*pa_sink_info_cb_t)(pa_context *c, const pa_sink_info *i, int eol, void *userdata);
typedef void (*pa_stream_notify_cb_t)(pa_stream *p, void *userdata);
typedef void (*pa_stream_request_cb_t)(pa_stream *p, size_t nbytes, void *userdata);
typedef void (*pa_stream_success_cb_t)(pa_stream *s, int success, void *userdata);

/* =========================================================================
 * Internal structures
 * ========================================================================= */
struct pa_mainloop_api {
    void *userdata;
    void *io_new;
    void *io_enable;
    void *io_free;
    void *io_set_destroy;
    void *time_new;
    void *time_restart;
    void *time_free;
    void *time_set_destroy;
    void *defer_new;
    void *defer_enable;
    void *defer_free;
    void *defer_set_destroy;
    void (*quit)(pa_mainloop_api *a, int retval);
};

typedef enum {
    TASK_CTX_CONNECT = 1,
    TASK_SERVER_INFO,
    TASK_SINK_INFO,
    TASK_STREAM_CONNECT,
    TASK_STREAM_SUCCESS,
    TASK_CTX_SUCCESS
} bld_task_kind_t;

typedef struct bld_task {
    bld_task_kind_t kind;
    pa_context *ctx;
    pa_stream *stream;
    pa_operation *op;
    void *cb;
    void *ud;
    struct bld_task *next;
} bld_task_t;

struct pa_operation {
    int refcount;
    pa_operation_state_t state;
};

#define MAX_STREAMS 8

struct pa_threaded_mainloop {
    pa_mainloop_api api;
    pthread_mutex_t mutex;
    pthread_cond_t cond;
    pthread_cond_t accept_cond;
    pthread_t thread;
    int thread_running;
    int quit;
    int retval;
    bld_task_t *task_head;
    bld_task_t *task_tail;
    pa_stream *streams[MAX_STREAMS];
};

struct pa_mainloop {
    pa_threaded_mainloop inner;
};

struct pa_context {
    int refcount;
    pa_threaded_mainloop *ml;
    pa_context_state_t state;
    int last_errno;
    pa_context_notify_cb_t state_cb;
    void *state_ud;
    char name[128];
};

struct pa_stream {
    int refcount;
    pa_context *ctx;
    pa_stream_state_t state;
    pa_sample_spec spec;
    pa_channel_map cmap;
    pa_buffer_attr attr;
    pa_timing_info timing;
    pa_stream_notify_cb_t state_cb;
    void *state_ud;
    pa_stream_request_cb_t write_cb;
    void *write_ud;
    pa_stream_notify_cb_t underflow_cb;
    void *underflow_ud;
    pa_stream_notify_cb_t overflow_cb;
    void *overflow_ud;
    pa_stream_notify_cb_t latency_cb;
    void *latency_ud;
    int corked;
    uint64_t start_ns;
    uint64_t bytes_written;
    uint64_t bytes_sent_tcp;
    int logged_first_write;
    int audio_fd;
    int audio_tried;
    int16_t *conv_buf;
    size_t conv_cap;
    void *begin_buf;
    size_t begin_cap;
    int begin_is_mmap;
};

/* =========================================================================
 * Time & sample helpers
 * ========================================================================= */
static uint64_t bld_now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

size_t pa_sample_size_of_format(pa_sample_format_t f) {
    switch (f) {
        case PA_SAMPLE_U8:
        case PA_SAMPLE_ALAW:
        case PA_SAMPLE_ULAW:
            return 1;
        case PA_SAMPLE_S16LE:
        case PA_SAMPLE_S16BE:
            return 2;
        case PA_SAMPLE_S24LE:
        case PA_SAMPLE_S24BE:
            return 3;
        case PA_SAMPLE_FLOAT32LE:
        case PA_SAMPLE_FLOAT32BE:
        case PA_SAMPLE_S32LE:
        case PA_SAMPLE_S32BE:
        case PA_SAMPLE_S24_32LE:
        case PA_SAMPLE_S24_32BE:
            return 4;
        default:
            return 2;
    }
}

size_t pa_sample_size(const pa_sample_spec *spec) {
    return spec ? pa_sample_size_of_format(spec->format) : 2;
}

size_t pa_frame_size(const pa_sample_spec *spec) {
    if (!spec || spec->channels == 0) return 4;
    return pa_sample_size_of_format(spec->format) * (size_t)spec->channels;
}

size_t pa_bytes_per_second(const pa_sample_spec *spec) {
    if (!spec || spec->rate == 0 || spec->channels == 0) return 192000;
    return (size_t)spec->rate * pa_frame_size(spec);
}

pa_usec_t pa_bytes_to_usec(uint64_t length, const pa_sample_spec *spec) {
    size_t bps = pa_bytes_per_second(spec);
    if (bps == 0) return 0;
    return (pa_usec_t)((length * 1000000ULL) / (uint64_t)bps);
}

size_t pa_usec_to_bytes(pa_usec_t t, const pa_sample_spec *spec) {
    size_t bps = pa_bytes_per_second(spec);
    size_t fs = pa_frame_size(spec);
    size_t b = (size_t)(((uint64_t)t * (uint64_t)bps) / 1000000ULL);
    if (fs > 0) b = (b / fs) * fs;
    return b;
}

int pa_sample_spec_valid(const pa_sample_spec *spec) {
    if (!spec) return 0;
    if (spec->rate < 1 || spec->rate > 384000) return 0;
    if (spec->channels < 1 || spec->channels > PA_CHANNELS_MAX) return 0;
    if (spec->format < 0 || spec->format >= PA_SAMPLE_MAX) return 0;
    return 1;
}

int pa_sample_spec_equal(const pa_sample_spec *a, const pa_sample_spec *b) {
    if (!a || !b) return 0;
    return a->format == b->format && a->rate == b->rate && a->channels == b->channels;
}

pa_sample_spec *pa_sample_spec_init(pa_sample_spec *spec) {
    if (!spec) return NULL;
    spec->format = PA_SAMPLE_INVALID;
    spec->rate = 0;
    spec->channels = 0;
    return spec;
}

pa_channel_map *pa_channel_map_init(pa_channel_map *m) {
    if (!m) return NULL;
    memset(m, 0, sizeof(*m));
    for (unsigned i = 0; i < PA_CHANNELS_MAX; i++) m->map[i] = PA_CHANNEL_POSITION_INVALID;
    return m;
}

pa_channel_map *pa_channel_map_init_stereo(pa_channel_map *m) {
    if (!m) return NULL;
    pa_channel_map_init(m);
    m->channels = 2;
    m->map[0] = PA_CHANNEL_POSITION_FRONT_LEFT;
    m->map[1] = PA_CHANNEL_POSITION_FRONT_RIGHT;
    return m;
}

pa_channel_map *pa_channel_map_init_auto(pa_channel_map *m, unsigned channels, int def) {
    (void)def;
    if (!m || channels == 0 || channels > PA_CHANNELS_MAX) return NULL;
    pa_channel_map_init(m);
    m->channels = (uint8_t)channels;
    if (channels == 1) {
        m->map[0] = PA_CHANNEL_POSITION_MONO;
    } else {
        m->map[0] = PA_CHANNEL_POSITION_FRONT_LEFT;
        m->map[1] = PA_CHANNEL_POSITION_FRONT_RIGHT;
        if (channels > 2) m->map[2] = PA_CHANNEL_POSITION_FRONT_CENTER;
        if (channels > 3) m->map[3] = PA_CHANNEL_POSITION_LFE;
        if (channels > 4) m->map[4] = PA_CHANNEL_POSITION_REAR_LEFT;
        if (channels > 5) m->map[5] = PA_CHANNEL_POSITION_REAR_RIGHT;
        for (unsigned i = 6; i < channels; i++) m->map[i] = PA_CHANNEL_POSITION_FRONT_LEFT;
    }
    return m;
}

pa_channel_map *pa_channel_map_init_extend(pa_channel_map *m, unsigned channels, int def) {
    return pa_channel_map_init_auto(m, channels, def);
}

int pa_channel_map_valid(const pa_channel_map *map) {
    return (map && map->channels >= 1 && map->channels <= PA_CHANNELS_MAX) ? 1 : 0;
}

pa_cvolume *pa_cvolume_set(pa_cvolume *a, unsigned channels, pa_volume_t v) {
    if (!a) return NULL;
    if (channels > PA_CHANNELS_MAX) channels = PA_CHANNELS_MAX;
    a->channels = (uint8_t)channels;
    for (unsigned i = 0; i < channels; i++) a->values[i] = v;
    return a;
}

pa_cvolume *pa_cvolume_reset(pa_cvolume *a, unsigned channels) {
    return pa_cvolume_set(a, channels, PA_VOLUME_NORM);
}

const char *pa_get_library_version(void) { return "15.0.0"; }
const char *pa_strerror(int error) { (void)error; return "OK"; }
void *pa_xmalloc(size_t l) { return malloc(l ? l : 1); }
void *pa_xmalloc0(size_t l) { return calloc(1, l ? l : 1); }
void *pa_xrealloc(void *ptr, size_t size) { return realloc(ptr, size ? size : 1); }
void pa_xfree(void *p) { free(p); }

/* Proplist stubs */
pa_proplist *pa_proplist_new(void) { return (pa_proplist *)calloc(1, sizeof(pa_proplist)); }
void pa_proplist_free(pa_proplist *p) { free(p); }
int pa_proplist_sets(pa_proplist *p, const char *key, const char *value) {
    (void)p; (void)key; (void)value; return 0;
}
int pa_proplist_set(pa_proplist *p, const char *key, const void *data, size_t nbytes) {
    (void)p; (void)key; (void)data; (void)nbytes; return 0;
}

/* =========================================================================
 * TCP bridge to Kotlin AudioServer (127.0.0.1:$BLD_AUDIO_PORT)
 * ========================================================================= */
static int bld_send_all(int fd, const void *data, size_t len) {
    const uint8_t *p = (const uint8_t *)data;
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = send(fd, p + sent, len - sent, MSG_NOSIGNAL);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) return -1;
        sent += (size_t)n;
    }
    return 0;
}

static void bld_audio_connect(pa_stream *s) {
    if (!s || s->audio_fd >= 0 || s->audio_tried >= 3) return;
    s->audio_tried++;

    const char *port_str = getenv("BLD_AUDIO_PORT");
    if (!port_str || !port_str[0]) {
        fprintf(stderr, "[bld-pulse] BLD_AUDIO_PORT tapılmadı\n");
        fflush(stderr);
        return;
    }
    int port = atoi(port_str);
    if (port <= 0 || port > 65535) return;

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        fprintf(stderr, "[bld-pulse] socket xəta: errno=%d (%s)\n", errno, strerror(errno));
        fflush(stderr);
        return;
    }
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    struct timeval tv;
    tv.tv_sec = 2;
    tv.tv_usec = 0;
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        fprintf(stderr, "[bld-pulse] connect(127.0.0.1:%d) xəta: errno=%d (%s)\n",
                port, errno, strerror(errno));
        fflush(stderr);
        close(fd);
        return;
    }

    uint32_t out_ch = (s->spec.channels == 1) ? 1u : 2u;
    uint32_t hdr[2] = { s->spec.rate ? s->spec.rate : 48000u, out_ch };
    if (bld_send_all(fd, hdr, sizeof(hdr)) != 0) {
        fprintf(stderr, "[bld-pulse] header send xəta: errno=%d\n", errno);
        fflush(stderr);
        close(fd);
        return;
    }
    s->audio_fd = fd;
    fprintf(stderr, "[bld-pulse] Android AudioTrack qoşuldu (127.0.0.1:%d, %uHz, %uch, fmt=%d)\n",
            port, hdr[0], hdr[1], (int)s->spec.format);
    fflush(stderr);
}

static void bld_audio_push(pa_stream *s, const void *data, size_t nbytes) {
    if (!s || !data || nbytes == 0) return;
    if (s->audio_fd < 0) bld_audio_connect(s);
    if (s->audio_fd < 0) return;

    unsigned int ch = s->spec.channels ? s->spec.channels : 2u;
    unsigned int out_ch = (ch == 1) ? 1u : 2u;
    size_t fs = pa_frame_size(&s->spec);
    if (fs == 0) return;
    size_t frames = nbytes / fs;
    if (frames == 0) return;

    const void *out_ptr = data;
    uint32_t out_bytes = (uint32_t)(frames * out_ch * 2u);

    /* Direct fast path: S16LE mono or stereo */
    if (!(s->spec.format == PA_SAMPLE_S16LE && ch == out_ch)) {
        size_t out_samples = frames * out_ch;
        if (out_samples > s->conv_cap) {
            int16_t *nb = (int16_t *)realloc(s->conv_buf, out_samples * sizeof(int16_t));
            if (!nb) return;
            s->conv_buf = nb;
            s->conv_cap = out_samples;
        }
        if (s->spec.format == PA_SAMPLE_FLOAT32LE) {
            const float *fp = (const float *)data;
            for (size_t f = 0; f < frames; f++) {
                for (unsigned int c = 0; c < out_ch; c++) {
                    float v = fp[f * ch + c];
                    if (v > 1.0f) v = 1.0f;
                    else if (v < -1.0f) v = -1.0f;
                    s->conv_buf[f * out_ch + c] = (int16_t)(v * 32767.0f);
                }
            }
        } else if (s->spec.format == PA_SAMPLE_S16LE) {
            /* Multi-channel (>2) downmix to stereo FL/FR */
            const int16_t *ip = (const int16_t *)data;
            for (size_t f = 0; f < frames; f++) {
                s->conv_buf[f * 2 + 0] = ip[f * ch + 0];
                s->conv_buf[f * 2 + 1] = ip[f * ch + 1];
            }
        } else if (s->spec.format == PA_SAMPLE_S32LE) {
            const int32_t *ip = (const int32_t *)data;
            for (size_t f = 0; f < frames; f++) {
                for (unsigned int c = 0; c < out_ch; c++) {
                    s->conv_buf[f * out_ch + c] = (int16_t)(ip[f * ch + c] >> 16);
                }
            }
        } else if (s->spec.format == PA_SAMPLE_U8) {
            const uint8_t *up = (const uint8_t *)data;
            for (size_t f = 0; f < frames; f++) {
                for (unsigned int c = 0; c < out_ch; c++) {
                    s->conv_buf[f * out_ch + c] = (int16_t)(((int)up[f * ch + c] - 128) << 8);
                }
            }
        } else {
            return;
        }
        out_ptr = s->conv_buf;
    }

    if (out_bytes > 262144u) out_bytes = 262144u;
    if (bld_send_all(s->audio_fd, &out_bytes, sizeof(out_bytes)) != 0 ||
        bld_send_all(s->audio_fd, out_ptr, out_bytes) != 0) {
        fprintf(stderr, "[bld-pulse] AudioTrack axını kəsildi (errno=%d)\n", errno);
        fflush(stderr);
        close(s->audio_fd);
        s->audio_fd = -1;
        return;
    }
    s->bytes_sent_tcp += out_bytes;
}

/* =========================================================================
 * Operation & Task queue helpers
 * ========================================================================= */
static pa_operation *bld_op_new(int initial_refs) {
    pa_operation *op = (pa_operation *)calloc(1, sizeof(pa_operation));
    if (op) {
        op->refcount = initial_refs;
        op->state = PA_OPERATION_RUNNING;
    }
    return op;
}

pa_operation *pa_operation_ref(pa_operation *o) {
    if (o) __sync_add_and_fetch(&o->refcount, 1);
    return o;
}

void pa_operation_unref(pa_operation *o) {
    if (!o) return;
    if (__sync_sub_and_fetch(&o->refcount, 1) <= 0) free(o);
}

void pa_operation_cancel(pa_operation *o) {
    if (o && o->state == PA_OPERATION_RUNNING) o->state = PA_OPERATION_CANCELLED;
}

pa_operation_state_t pa_operation_get_state(const pa_operation *o) {
    return o ? o->state : PA_OPERATION_CANCELLED;
}

static void bld_enqueue_task(pa_threaded_mainloop *m, bld_task_kind_t kind,
                             pa_context *ctx, pa_stream *stream,
                             pa_operation *op, void *cb, void *ud) {
    if (!m) return;
    bld_task_t *t = (bld_task_t *)calloc(1, sizeof(bld_task_t));
    if (!t) return;
    t->kind = kind;
    t->ctx = ctx;
    t->stream = stream;
    t->op = op;
    t->cb = cb;
    t->ud = ud;

    pthread_mutex_lock(&m->mutex);
    if (m->task_tail) m->task_tail->next = t;
    else m->task_head = t;
    m->task_tail = t;
    pthread_cond_broadcast(&m->cond);
    pthread_mutex_unlock(&m->mutex);
}

static uint64_t bld_stream_played_bytes(pa_stream *s) {
    if (!s || !s->start_ns || s->corked) return s ? s->bytes_written : 0;
    uint64_t dt_ns = bld_now_ns() - s->start_ns;
    size_t bps = pa_bytes_per_second(&s->spec);
    size_t fs = pa_frame_size(&s->spec);
    uint64_t bytes = (dt_ns / 1000ULL) * (uint64_t)bps / 1000000ULL;
    if (fs > 0) bytes = (bytes / fs) * fs;
    return bytes;
}

static size_t bld_stream_writable_locked(pa_stream *s) {
    if (!s || s->state != PA_STREAM_READY) return 0;
    uint32_t tlen = s->attr.tlength ? s->attr.tlength : 16384u;
    if (s->corked) return 0;
    uint64_t played = bld_stream_played_bytes(s);
    if (played > s->bytes_written + tlen) {
        /* Resync clock after load hitch so we don't burst */
        s->bytes_written = played;
    }
    uint64_t buffered = (s->bytes_written > played) ? (s->bytes_written - played) : 0;
    if (buffered >= tlen) return 0;
    size_t avail = (size_t)(tlen - buffered);
    size_t fs = pa_frame_size(&s->spec);
    if (fs > 0) avail = (avail / fs) * fs;
    return avail;
}

static void bld_update_timing_locked(pa_stream *s) {
    if (!s) return;
    gettimeofday(&s->timing.timestamp, NULL);
    s->timing.synchronized_clocks = 1;
    s->timing.sink_usec = 20000;
    s->timing.source_usec = 0;
    s->timing.transport_usec = 1000;
    s->timing.playing = (!s->corked && s->state == PA_STREAM_READY) ? 1 : 0;
    s->timing.write_index_corrupt = 0;
    s->timing.write_index = (int64_t)s->bytes_written;
    s->timing.read_index_corrupt = 0;
    s->timing.read_index = (int64_t)bld_stream_played_bytes(s);
    s->timing.configured_sink_usec = 40000;
    s->timing.configured_source_usec = 0;
    s->timing.since_underrun = (int64_t)s->bytes_written;
}

/* Dispatch queued tasks and pump active audio streams (caller holds m->mutex) */
static int bld_mainloop_step_locked(pa_threaded_mainloop *m) {
    int did_work = 0;

    while (m->task_head) {
        bld_task_t *t = m->task_head;
        m->task_head = t->next;
        if (!m->task_head) m->task_tail = NULL;
        did_work = 1;

        if (t->op && t->op->state == PA_OPERATION_CANCELLED) {
            pa_operation_unref(t->op);
            free(t);
            continue;
        }

        switch (t->kind) {
            case TASK_CTX_CONNECT:
                if (t->ctx && t->ctx->state == PA_CONTEXT_CONNECTING) {
                    t->ctx->state = PA_CONTEXT_READY;
                    fprintf(stderr, "[bld-pulse] pa_context READY\n");
                    fflush(stderr);
                    if (t->ctx->state_cb) {
                        t->ctx->state_cb(t->ctx, t->ctx->state_ud);
                    }
                }
                break;

            case TASK_SERVER_INFO:
                if (t->ctx && t->cb) {
                    pa_server_info info;
                    memset(&info, 0, sizeof(info));
                    info.user_name = "android";
                    info.host_name = "android";
                    info.server_version = "15.0.0";
                    info.server_name = "pulseaudio";
                    info.sample_spec.format = PA_SAMPLE_S16LE;
                    info.sample_spec.rate = 48000;
                    info.sample_spec.channels = 2;
                    info.default_sink_name = "bld_android_sink";
                    info.default_source_name = "bld_android_source";
                    info.cookie = 0x424C4401u;
                    pa_channel_map_init_stereo(&info.channel_map);
                    ((pa_server_info_cb_t)t->cb)(t->ctx, &info, t->ud);
                }
                break;

            case TASK_SINK_INFO:
                if (t->ctx && t->cb) {
                    pa_sink_info si;
                    memset(&si, 0, sizeof(si));
                    si.name = "bld_android_sink";
                    si.index = 0;
                    si.description = "Brutal Legend Android AudioTrack";
                    si.sample_spec.format = PA_SAMPLE_S16LE;
                    si.sample_spec.rate = 48000;
                    si.sample_spec.channels = 2;
                    pa_channel_map_init_stereo(&si.channel_map);
                    si.owner_module = 0;
                    pa_cvolume_reset(&si.volume, 2);
                    si.mute = 0;
                    si.monitor_source = 0;
                    si.monitor_source_name = "bld_android_sink.monitor";
                    si.latency = 20000;
                    si.driver = "module-android-audiotrack";
                    si.flags = 0;
                    si.proplist = NULL;
                    si.configured_latency = 40000;
                    si.base_volume = PA_VOLUME_NORM;
                    si.state = 0; /* PA_SINK_RUNNING */
                    si.n_volume_steps = 65537;
                    si.card = 0;
                    ((pa_sink_info_cb_t)t->cb)(t->ctx, &si, 0, t->ud);
                    ((pa_sink_info_cb_t)t->cb)(t->ctx, NULL, 1, t->ud);
                }
                break;

            case TASK_STREAM_CONNECT:
                if (t->stream && t->stream->state == PA_STREAM_CREATING) {
                    t->stream->state = PA_STREAM_READY;
                    t->stream->start_ns = bld_now_ns();
                    t->stream->bytes_written = 0;
                    bld_update_timing_locked(t->stream);
                    fprintf(stderr, "[bld-pulse] pa_stream READY (%uHz, %uch, fmt=%d, tlen=%u, minreq=%u)\n",
                            t->stream->spec.rate, t->stream->spec.channels,
                            (int)t->stream->spec.format,
                            t->stream->attr.tlength, t->stream->attr.minreq);
                    fflush(stderr);
                    if (t->stream->state_cb) {
                        t->stream->state_cb(t->stream, t->stream->state_ud);
                    }
                }
                break;

            case TASK_STREAM_SUCCESS:
                if (t->stream && t->cb) {
                    bld_update_timing_locked(t->stream);
                    ((pa_stream_success_cb_t)t->cb)(t->stream, 1, t->ud);
                }
                break;

            case TASK_CTX_SUCCESS:
                if (t->ctx && t->cb) {
                    ((pa_context_success_cb_t)t->cb)(t->ctx, 1, t->ud);
                }
                break;
        }

        if (t->op) {
            t->op->state = PA_OPERATION_DONE;
            pa_operation_unref(t->op);
        }
        pthread_cond_broadcast(&m->cond);
        free(t);
    }

    /* Pump active playback streams */
    for (int i = 0; i < MAX_STREAMS; i++) {
        pa_stream *s = m->streams[i];
        if (!s || s->state != PA_STREAM_READY || s->corked) continue;
        size_t writable = bld_stream_writable_locked(s);
        size_t minreq = s->attr.minreq ? (size_t)s->attr.minreq : 2048u;
        if (writable >= minreq && s->write_cb) {
            bld_update_timing_locked(s);
            s->write_cb(s, writable, s->write_ud);
            did_work = 1;
        }
    }

    return did_work;
}

static void *bld_mainloop_thread(void *arg) {
    pa_threaded_mainloop *m = (pa_threaded_mainloop *)arg;
    struct timespec next_wake;
    clock_gettime(CLOCK_MONOTONIC, &next_wake);

    while (1) {
        pthread_mutex_lock(&m->mutex);
        if (m->quit) {
            pthread_mutex_unlock(&m->mutex);
            break;
        }
        bld_mainloop_step_locked(m);
        int has_more = (m->task_head != NULL);
        pthread_mutex_unlock(&m->mutex);

        if (has_more) continue;

        /* 10ms real-time tick for low-jitter FMOD audio pumping */
        next_wake.tv_nsec += 10000000L;
        if (next_wake.tv_nsec >= 1000000000L) {
            next_wake.tv_sec += 1;
            next_wake.tv_nsec -= 1000000000L;
        }
        struct timespec now;
        clock_gettime(CLOCK_MONOTONIC, &now);
        if (next_wake.tv_sec < now.tv_sec ||
            (next_wake.tv_sec == now.tv_sec && next_wake.tv_nsec < now.tv_nsec)) {
            next_wake = now;
            next_wake.tv_nsec += 10000000L;
            if (next_wake.tv_nsec >= 1000000000L) {
                next_wake.tv_sec += 1;
                next_wake.tv_nsec -= 1000000000L;
            }
        }
        clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &next_wake, NULL);
    }
    return NULL;
}

/* =========================================================================
 * pa_threaded_mainloop API
 * ========================================================================= */
static void bld_api_quit(pa_mainloop_api *a, int retval) {
    if (!a || !a->userdata) return;
    pa_threaded_mainloop *m = (pa_threaded_mainloop *)a->userdata;
    pthread_mutex_lock(&m->mutex);
    m->quit = 1;
    m->retval = retval;
    pthread_cond_broadcast(&m->cond);
    pthread_mutex_unlock(&m->mutex);
}

static void bld_init_ml(pa_threaded_mainloop *m) {
    memset(m, 0, sizeof(*m));
    pthread_mutexattr_t mattr;
    pthread_mutexattr_init(&mattr);
    pthread_mutexattr_settype(&mattr, PTHREAD_MUTEX_RECURSIVE);
    pthread_mutex_init(&m->mutex, &mattr);
    pthread_mutexattr_destroy(&mattr);
    pthread_cond_init(&m->cond, NULL);
    pthread_cond_init(&m->accept_cond, NULL);
    m->api.userdata = m;
    m->api.quit = bld_api_quit;
}

pa_threaded_mainloop *pa_threaded_mainloop_new(void) {
    pa_threaded_mainloop *m = (pa_threaded_mainloop *)calloc(1, sizeof(pa_threaded_mainloop));
    if (!m) return NULL;
    bld_init_ml(m);
    fprintf(stderr, "[bld-pulse] pa_threaded_mainloop_new() OK\n");
    fflush(stderr);
    return m;
}

int pa_threaded_mainloop_start(pa_threaded_mainloop *m) {
    if (!m) return -1;
    if (m->thread_running) return 0;
    m->quit = 0;
    if (pthread_create(&m->thread, NULL, bld_mainloop_thread, m) != 0) return -1;
    m->thread_running = 1;
    return 0;
}

void pa_threaded_mainloop_stop(pa_threaded_mainloop *m) {
    if (!m || !m->thread_running) return;
    pthread_mutex_lock(&m->mutex);
    m->quit = 1;
    pthread_cond_broadcast(&m->cond);
    pthread_cond_broadcast(&m->accept_cond);
    pthread_mutex_unlock(&m->mutex);
    pthread_join(m->thread, NULL);
    m->thread_running = 0;
}

void pa_threaded_mainloop_free(pa_threaded_mainloop *m) {
    if (!m) return;
    pa_threaded_mainloop_stop(m);
    while (m->task_head) {
        bld_task_t *t = m->task_head;
        m->task_head = t->next;
        if (t->op) pa_operation_unref(t->op);
        free(t);
    }
    pthread_cond_destroy(&m->accept_cond);
    pthread_cond_destroy(&m->cond);
    pthread_mutex_destroy(&m->mutex);
    free(m);
}

void pa_threaded_mainloop_lock(pa_threaded_mainloop *m) {
    if (m) pthread_mutex_lock(&m->mutex);
}

void pa_threaded_mainloop_unlock(pa_threaded_mainloop *m) {
    if (m) pthread_mutex_unlock(&m->mutex);
}

void pa_threaded_mainloop_wait(pa_threaded_mainloop *m) {
    if (!m) return;
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    ts.tv_nsec += 50000000L; /* 50ms safety wakeup ceiling */
    if (ts.tv_nsec >= 1000000000L) {
        ts.tv_sec += 1;
        ts.tv_nsec -= 1000000000L;
    }
    pthread_cond_timedwait(&m->cond, &m->mutex, &ts);
}

void pa_threaded_mainloop_signal(pa_threaded_mainloop *m, int wait_for_accept) {
    if (!m) return;
    pthread_cond_broadcast(&m->cond);
    if (wait_for_accept) {
        struct timespec ts;
        clock_gettime(CLOCK_REALTIME, &ts);
        ts.tv_nsec += 20000000L;
        if (ts.tv_nsec >= 1000000000L) {
            ts.tv_sec += 1;
            ts.tv_nsec -= 1000000000L;
        }
        pthread_cond_timedwait(&m->accept_cond, &m->mutex, &ts);
    }
}

void pa_threaded_mainloop_accept(pa_threaded_mainloop *m) {
    if (m) pthread_cond_broadcast(&m->accept_cond);
}

int pa_threaded_mainloop_get_retval(const pa_threaded_mainloop *m) {
    return m ? m->retval : 0;
}

pa_mainloop_api *pa_threaded_mainloop_get_api(pa_threaded_mainloop *m) {
    return m ? &m->api : NULL;
}

int pa_threaded_mainloop_in_thread(pa_threaded_mainloop *m) {
    if (!m || !m->thread_running) return 0;
    return pthread_equal(pthread_self(), m->thread) ? 1 : 0;
}

void pa_threaded_mainloop_set_name(pa_threaded_mainloop *m, const char *name) {
    (void)m; (void)name;
}

/* =========================================================================
 * Standard pa_mainloop API (in case FMOD uses non-threaded mainloop)
 * ========================================================================= */
pa_mainloop *pa_mainloop_new(void) {
    pa_mainloop *m = (pa_mainloop *)calloc(1, sizeof(pa_mainloop));
    if (!m) return NULL;
    bld_init_ml(&m->inner);
    fprintf(stderr, "[bld-pulse] pa_mainloop_new() OK\n");
    fflush(stderr);
    return m;
}

void pa_mainloop_free(pa_mainloop *m) {
    if (!m) return;
    pthread_cond_destroy(&m->inner.accept_cond);
    pthread_cond_destroy(&m->inner.cond);
    pthread_mutex_destroy(&m->inner.mutex);
    free(m);
}

pa_mainloop_api *pa_mainloop_get_api(pa_mainloop *m) {
    return m ? &m->inner.api : NULL;
}

int pa_mainloop_prepare(pa_mainloop *m, int timeout) { (void)m; (void)timeout; return 0; }
int pa_mainloop_poll(pa_mainloop *m) { (void)m; return 0; }

int pa_mainloop_dispatch(pa_mainloop *m) {
    if (!m) return -1;
    pthread_mutex_lock(&m->inner.mutex);
    int w = bld_mainloop_step_locked(&m->inner);
    pthread_mutex_unlock(&m->inner.mutex);
    return w;
}

int pa_mainloop_iterate(pa_mainloop *m, int block, int *retval) {
    if (!m) return -1;
    if (m->inner.quit) {
        if (retval) *retval = m->inner.retval;
        return -1;
    }
    int w = pa_mainloop_dispatch(m);
    if (!w && block) usleep(5000);
    if (retval) *retval = m->inner.retval;
    return w ? 1 : 0;
}

int pa_mainloop_run(pa_mainloop *m, int *retval) {
    if (!m) return -1;
    while (!m->inner.quit) {
        pa_mainloop_iterate(m, 1, retval);
    }
    return 0;
}

void pa_mainloop_quit(pa_mainloop *m, int retval) {
    if (m) bld_api_quit(&m->inner.api, retval);
}

void pa_mainloop_wakeup(pa_mainloop *m) {
    if (m) pthread_cond_broadcast(&m->inner.cond);
}

int pa_mainloop_get_retval(const pa_mainloop *m) {
    return m ? m->inner.retval : 0;
}

/* =========================================================================
 * pa_context API
 * ========================================================================= */
pa_context *pa_context_new_with_proplist(pa_mainloop_api *mainloop, const char *name,
                                         const pa_proplist *proplist) {
    (void)proplist;
    pa_context *c = (pa_context *)calloc(1, sizeof(pa_context));
    if (!c) return NULL;
    c->refcount = 1;
    c->ml = mainloop ? (pa_threaded_mainloop *)mainloop->userdata : NULL;
    c->state = PA_CONTEXT_UNCONNECTED;
    if (name) snprintf(c->name, sizeof(c->name), "%s", name);
    return c;
}

pa_context *pa_context_new(pa_mainloop_api *mainloop, const char *name) {
    return pa_context_new_with_proplist(mainloop, name, NULL);
}

pa_context *pa_context_ref(pa_context *c) {
    if (c) __sync_add_and_fetch(&c->refcount, 1);
    return c;
}

void pa_context_unref(pa_context *c) {
    if (!c) return;
    if (__sync_sub_and_fetch(&c->refcount, 1) <= 0) free(c);
}

void pa_context_set_state_callback(pa_context *c, pa_context_notify_cb_t cb, void *userdata) {
    if (!c) return;
    c->state_cb = cb;
    c->state_ud = userdata;
}

int pa_context_connect(pa_context *c, const char *server, int flags, const void *api) {
    (void)server; (void)flags; (void)api;
    if (!c) return -1;
    c->state = PA_CONTEXT_CONNECTING;
    if (c->ml) {
        bld_enqueue_task(c->ml, TASK_CTX_CONNECT, c, NULL, NULL, NULL, NULL);
    } else {
        c->state = PA_CONTEXT_READY;
        if (c->state_cb) c->state_cb(c, c->state_ud);
    }
    return 0;
}

void pa_context_disconnect(pa_context *c) {
    if (!c) return;
    c->state = PA_CONTEXT_TERMINATED;
    if (c->state_cb) c->state_cb(c, c->state_ud);
}

pa_context_state_t pa_context_get_state(const pa_context *c) {
    return c ? c->state : PA_CONTEXT_FAILED;
}

int pa_context_errno(const pa_context *c) {
    return c ? c->last_errno : 0;
}

uint32_t pa_context_get_protocol_version(const pa_context *c) { (void)c; return 35; }
uint32_t pa_context_get_server_protocol_version(const pa_context *c) { (void)c; return 35; }
const char *pa_context_get_server(const pa_context *c) { (void)c; return "127.0.0.1"; }
int pa_context_is_local(const pa_context *c) { (void)c; return 1; }

pa_operation *pa_context_get_server_info(pa_context *c, pa_server_info_cb_t cb, void *userdata) {
    if (!c) return NULL;
    pa_operation *op = bld_op_new(2);
    bld_enqueue_task(c->ml, TASK_SERVER_INFO, c, NULL, op, (void *)cb, userdata);
    return op;
}

pa_operation *pa_context_get_sink_info_list(pa_context *c, pa_sink_info_cb_t cb, void *userdata) {
    if (!c) return NULL;
    pa_operation *op = bld_op_new(2);
    bld_enqueue_task(c->ml, TASK_SINK_INFO, c, NULL, op, (void *)cb, userdata);
    return op;
}

pa_operation *pa_context_get_sink_info_by_name(pa_context *c, const char *name,
                                               pa_sink_info_cb_t cb, void *userdata) {
    (void)name;
    return pa_context_get_sink_info_list(c, cb, userdata);
}

pa_operation *pa_context_get_sink_info_by_index(pa_context *c, uint32_t idx,
                                                pa_sink_info_cb_t cb, void *userdata) {
    (void)idx;
    return pa_context_get_sink_info_list(c, cb, userdata);
}

pa_operation *pa_context_set_sink_input_volume(pa_context *c, uint32_t idx,
                                               const pa_cvolume *volume,
                                               pa_context_success_cb_t cb, void *userdata) {
    (void)idx; (void)volume;
    if (!c) return NULL;
    pa_operation *op = bld_op_new(2);
    bld_enqueue_task(c->ml, TASK_CTX_SUCCESS, c, NULL, op, (void *)cb, userdata);
    return op;
}

pa_operation *pa_context_set_sink_input_mute(pa_context *c, uint32_t idx, int mute,
                                             pa_context_success_cb_t cb, void *userdata) {
    (void)idx; (void)mute;
    if (!c) return NULL;
    pa_operation *op = bld_op_new(2);
    bld_enqueue_task(c->ml, TASK_CTX_SUCCESS, c, NULL, op, (void *)cb, userdata);
    return op;
}

/* =========================================================================
 * pa_stream API
 * ========================================================================= */
pa_stream *pa_stream_new_with_proplist(pa_context *c, const char *name,
                                       const pa_sample_spec *ss,
                                       const pa_channel_map *map,
                                       pa_proplist *p) {
    (void)name; (void)p;
    if (!c) return NULL;
    pa_stream *s = (pa_stream *)calloc(1, sizeof(pa_stream));
    if (!s) return NULL;
    s->refcount = 1;
    s->ctx = pa_context_ref(c);
    s->state = PA_STREAM_UNCONNECTED;
    s->audio_fd = -1;
    if (ss && pa_sample_spec_valid(ss)) {
        s->spec = *ss;
    } else {
        s->spec.format = PA_SAMPLE_S16LE;
        s->spec.rate = 48000;
        s->spec.channels = 2;
    }
    if (map && pa_channel_map_valid(map)) {
        s->cmap = *map;
    } else {
        pa_channel_map_init_auto(&s->cmap, s->spec.channels, 0);
    }
    /* Default ~85ms target buffer, ~21ms minreq */
    size_t bps = pa_bytes_per_second(&s->spec);
    size_t fs = pa_frame_size(&s->spec);
    uint32_t tlen = (uint32_t)(((bps / 12u) / fs) * fs);
    if (tlen < 4096u) tlen = 4096u;
    uint32_t minreq = (uint32_t)(((tlen / 4u) / fs) * fs);
    if (minreq < 1024u) minreq = 1024u;
    s->attr.maxlength = tlen * 2u;
    s->attr.tlength = tlen;
    s->attr.prebuf = minreq;
    s->attr.minreq = minreq;
    s->attr.fragsize = minreq;
    return s;
}

pa_stream *pa_stream_new(pa_context *c, const char *name,
                         const pa_sample_spec *ss, const pa_channel_map *map) {
    return pa_stream_new_with_proplist(c, name, ss, map, NULL);
}

pa_stream *pa_stream_ref(pa_stream *s) {
    if (s) __sync_add_and_fetch(&s->refcount, 1);
    return s;
}

static void bld_unregister_stream(pa_stream *s) {
    if (!s || !s->ctx || !s->ctx->ml) return;
    pa_threaded_mainloop *m = s->ctx->ml;
    pthread_mutex_lock(&m->mutex);
    for (int i = 0; i < MAX_STREAMS; i++) {
        if (m->streams[i] == s) m->streams[i] = NULL;
    }
    pthread_mutex_unlock(&m->mutex);
}

void pa_stream_unref(pa_stream *s) {
    if (!s) return;
    if (__sync_sub_and_fetch(&s->refcount, 1) <= 0) {
        bld_unregister_stream(s);
        if (s->audio_fd >= 0) close(s->audio_fd);
        free(s->conv_buf);
        if (s->begin_buf) {
            if (s->begin_is_mmap) munmap(s->begin_buf, s->begin_cap);
            else free(s->begin_buf);
        }
        pa_context_unref(s->ctx);
        free(s);
    }
}

void pa_stream_set_state_callback(pa_stream *p, pa_stream_notify_cb_t cb, void *userdata) {
    if (!p) return;
    p->state_cb = cb;
    p->state_ud = userdata;
}

void pa_stream_set_write_callback(pa_stream *p, pa_stream_request_cb_t cb, void *userdata) {
    if (!p) return;
    p->write_cb = cb;
    p->write_ud = userdata;
}

void pa_stream_set_underflow_callback(pa_stream *p, pa_stream_notify_cb_t cb, void *userdata) {
    if (!p) return;
    p->underflow_cb = cb;
    p->underflow_ud = userdata;
}

void pa_stream_set_overflow_callback(pa_stream *p, pa_stream_notify_cb_t cb, void *userdata) {
    if (!p) return;
    p->overflow_cb = cb;
    p->overflow_ud = userdata;
}

void pa_stream_set_latency_update_callback(pa_stream *p, pa_stream_notify_cb_t cb, void *userdata) {
    if (!p) return;
    p->latency_cb = cb;
    p->latency_ud = userdata;
}

int pa_stream_connect_playback(pa_stream *p, const char *dev,
                               const pa_buffer_attr *attr,
                               pa_stream_flags_t flags,
                               const pa_cvolume *volume,
                               pa_stream *sync_stream) {
    (void)dev; (void)volume; (void)sync_stream;
    if (!p) return -1;

    if (attr) {
        if (attr->tlength != (uint32_t)-1 && attr->tlength >= 2048u && attr->tlength <= 131072u)
            p->attr.tlength = attr->tlength;
        if (attr->maxlength != (uint32_t)-1 && attr->maxlength >= p->attr.tlength)
            p->attr.maxlength = attr->maxlength;
        else
            p->attr.maxlength = p->attr.tlength * 2u;
        if (attr->minreq != (uint32_t)-1 && attr->minreq >= 512u && attr->minreq <= p->attr.tlength)
            p->attr.minreq = attr->minreq;
        else
            p->attr.minreq = p->attr.tlength / 4u;
        if (attr->prebuf != (uint32_t)-1)
            p->attr.prebuf = attr->prebuf;
    }

    p->corked = (flags & PA_STREAM_START_CORKED) ? 1 : 0;
    p->state = PA_STREAM_CREATING;

    if (p->ctx && p->ctx->ml) {
        pa_threaded_mainloop *m = p->ctx->ml;
        pthread_mutex_lock(&m->mutex);
        for (int i = 0; i < MAX_STREAMS; i++) {
            if (m->streams[i] == NULL || m->streams[i] == p) {
                m->streams[i] = p;
                break;
            }
        }
        pthread_mutex_unlock(&m->mutex);
        bld_enqueue_task(m, TASK_STREAM_CONNECT, p->ctx, p, NULL, NULL, NULL);
    } else {
        p->state = PA_STREAM_READY;
        p->start_ns = bld_now_ns();
        if (p->state_cb) p->state_cb(p, p->state_ud);
    }
    return 0;
}

int pa_stream_disconnect(pa_stream *p) {
    if (!p) return -1;
    bld_unregister_stream(p);
    p->state = PA_STREAM_TERMINATED;
    if (p->audio_fd >= 0) {
        close(p->audio_fd);
        p->audio_fd = -1;
    }
    if (p->state_cb) p->state_cb(p, p->state_ud);
    return 0;
}

pa_stream_state_t pa_stream_get_state(const pa_stream *p) {
    return p ? p->state : PA_STREAM_FAILED;
}

pa_context *pa_stream_get_context(const pa_stream *p) {
    return p ? p->ctx : NULL;
}

uint32_t pa_stream_get_index(const pa_stream *p) {
    (void)p;
    return 0;
}

uint32_t pa_stream_get_device_index(const pa_stream *p) {
    (void)p;
    return 0;
}

const char *pa_stream_get_device_name(const pa_stream *p) {
    (void)p;
    return "bld_android_sink";
}

int pa_stream_is_suspended(const pa_stream *p) { (void)p; return 0; }
int pa_stream_is_corked(const pa_stream *p) { return p ? p->corked : 0; }

size_t pa_stream_writable_size(const pa_stream *p) {
    return bld_stream_writable_locked((pa_stream *)p);
}

int pa_stream_begin_write(pa_stream *p, void **data, size_t *nbytes) {
    if (!p || !data || !nbytes) return -1;
    size_t want = *nbytes;
    if (want == (size_t)-1 || want == 0) {
        want = bld_stream_writable_locked(p);
        if (want == 0) want = p->attr.minreq ? (size_t)p->attr.minreq : 4096u;
    }
    if (want > 65536u) want = 65536u;
    if (want > p->begin_cap) {
        if (p->begin_buf) {
            if (p->begin_is_mmap) munmap(p->begin_buf, p->begin_cap);
            else free(p->begin_buf);
            p->begin_buf = NULL;
            p->begin_cap = 0;
            p->begin_is_mmap = 0;
        }
        /* Try <4GB mmap first for Box32 safety, fallback to malloc */
        size_t alloc_sz = (want + 4095u) & ~4095u;
        void *m = mmap((void *)(uintptr_t)0x38000000u, alloc_sz,
                       PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (m != MAP_FAILED && (uintptr_t)m < 0x100000000ULL) {
            p->begin_buf = m;
            p->begin_cap = alloc_sz;
            p->begin_is_mmap = 1;
        } else {
            if (m != MAP_FAILED) munmap(m, alloc_sz);
            p->begin_buf = malloc(alloc_sz);
            if (!p->begin_buf) return -1;
            p->begin_cap = alloc_sz;
            p->begin_is_mmap = 0;
        }
    }
    *data = p->begin_buf;
    *nbytes = want;
    return 0;
}

int pa_stream_cancel_write(pa_stream *p) { (void)p; return 0; }

int pa_stream_write(pa_stream *p, const void *data, size_t nbytes,
                    pa_free_cb_t free_cb, int64_t offset, pa_seek_mode_t seek) {
    (void)offset; (void)seek;
    if (!p) return -1;
    if (data && nbytes > 0) {
        if (!p->logged_first_write) {
            p->logged_first_write = 1;
            fprintf(stderr, "[bld-pulse] İlk audio paketi gəldi (%zu bayt, %uHz, %uch, fmt=%d)\n",
                    nbytes, p->spec.rate, p->spec.channels, (int)p->spec.format);
            fflush(stderr);
        }
        bld_audio_push(p, data, nbytes);
        p->bytes_written += nbytes;
        p->timing.write_index = (int64_t)p->bytes_written;
    }
    if (free_cb && data) free_cb((void *)data);
    return 0;
}

int pa_stream_write_ext_free(pa_stream *p, const void *data, size_t nbytes,
                             pa_free_cb_t free_cb, void *free_cb_data,
                             int64_t offset, pa_seek_mode_t seek) {
    (void)offset; (void)seek;
    if (!p) return -1;
    if (data && nbytes > 0) {
        bld_audio_push(p, data, nbytes);
        p->bytes_written += nbytes;
        p->timing.write_index = (int64_t)p->bytes_written;
    }
    if (free_cb) free_cb(free_cb_data);
    return 0;
}

pa_operation *pa_stream_cork(pa_stream *s, int b, pa_stream_success_cb_t cb, void *userdata) {
    if (!s) return NULL;
    s->corked = b ? 1 : 0;
    if (!s->corked) {
        s->start_ns = bld_now_ns();
        s->bytes_written = 0;
    }
    pa_operation *op = bld_op_new(2);
    bld_enqueue_task(s->ctx ? s->ctx->ml : NULL, TASK_STREAM_SUCCESS, s->ctx, s, op, (void *)cb, userdata);
    return op;
}

pa_operation *pa_stream_flush(pa_stream *s, pa_stream_success_cb_t cb, void *userdata) {
    if (!s) return NULL;
    s->start_ns = bld_now_ns();
    s->bytes_written = 0;
    pa_operation *op = bld_op_new(2);
    bld_enqueue_task(s->ctx ? s->ctx->ml : NULL, TASK_STREAM_SUCCESS, s->ctx, s, op, (void *)cb, userdata);
    return op;
}

pa_operation *pa_stream_drain(pa_stream *s, pa_stream_success_cb_t cb, void *userdata) {
    if (!s) return NULL;
    pa_operation *op = bld_op_new(2);
    bld_enqueue_task(s->ctx ? s->ctx->ml : NULL, TASK_STREAM_SUCCESS, s->ctx, s, op, (void *)cb, userdata);
    return op;
}

pa_operation *pa_stream_trigger(pa_stream *s, pa_stream_success_cb_t cb, void *userdata) {
    if (!s) return NULL;
    pa_operation *op = bld_op_new(2);
    bld_enqueue_task(s->ctx ? s->ctx->ml : NULL, TASK_STREAM_SUCCESS, s->ctx, s, op, (void *)cb, userdata);
    return op;
}

pa_operation *pa_stream_update_timing_info(pa_stream *p, pa_stream_success_cb_t cb, void *userdata) {
    if (!p) return NULL;
    bld_update_timing_locked(p);
    pa_operation *op = bld_op_new(2);
    bld_enqueue_task(p->ctx ? p->ctx->ml : NULL, TASK_STREAM_SUCCESS, p->ctx, p, op, (void *)cb, userdata);
    return op;
}

const pa_timing_info *pa_stream_get_timing_info(pa_stream *p) {
    if (!p) return NULL;
    bld_update_timing_locked(p);
    return &p->timing;
}

int pa_stream_get_latency(pa_stream *p, pa_usec_t *r_usec, int *negative) {
    if (!p) return -1;
    if (r_usec) *r_usec = 20000;
    if (negative) *negative = 0;
    return 0;
}

int pa_stream_get_time(pa_stream *p, pa_usec_t *r_usec) {
    if (!p || !r_usec) return -1;
    *r_usec = pa_bytes_to_usec(bld_stream_played_bytes(p), &p->spec);
    return 0;
}

const pa_sample_spec *pa_stream_get_sample_spec(pa_stream *p) {
    return p ? &p->spec : NULL;
}

const pa_channel_map *pa_stream_get_channel_map(pa_stream *p) {
    return p ? &p->cmap : NULL;
}

const pa_buffer_attr *pa_stream_get_buffer_attr(pa_stream *p) {
    return p ? &p->attr : NULL;
}

pa_operation *pa_stream_set_buffer_attr(pa_stream *p, const pa_buffer_attr *attr,
                                        pa_stream_success_cb_t cb, void *userdata) {
    if (!p) return NULL;
    if (attr && attr->tlength != (uint32_t)-1 && attr->tlength >= 2048u) p->attr.tlength = attr->tlength;
    pa_operation *op = bld_op_new(2);
    bld_enqueue_task(p->ctx ? p->ctx->ml : NULL, TASK_STREAM_SUCCESS, p->ctx, p, op, (void *)cb, userdata);
    return op;
}
