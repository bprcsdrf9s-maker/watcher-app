// This takes the place of one small part of mpv, video/out/vulkan/context_moltenvk.m from MPVKit's patch: the linker
// finds `ra_ctx_vulkan_moltenvk` here first and leaves the library's own out. It does what that one does, plus what
// WatcherOutput.h says. mpv has no public way to get at a picture that's being shown without stopping the video.
//
// The structures below belong to mpv 0.41.0 with libplacebo 7.360.1, as in MPVKit 1.1.0-n9.0.2. project.yml pins that
// version; with another one, check every number marked "mpv 0.41.0" against its headers.

#import "WatcherOutput.h"

#if TARGET_OS_IOS
#import <QuartzCore/CAMetalLayer.h>
#include <pthread.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

// MARK: What mpv has (mpv 0.41.0)

struct mp_image;
struct mpvk_ctx { void *pllog, *vkinst, *vulkan, *gpu, *swapchain; uint64_t surface; };
struct ra_ctx {
    void *vo, *ra, *global, *log;
    struct { bool allow_sw, want_alpha, debug, probing, composition; void *context_list, *context_type_list; } opts;
    const void *fns;
    void *swapchain, *spirv;
    void *priv;
};
struct ra_ctx_params {
    bool (*check_visible)(struct ra_ctx *ctx);
    void *color_depth, *preferred_csp, *get_vsync, *swap_buffers;
};
struct ra_ctx_fns {
    const char *type, *name, *description;
    bool (*reconfig)(struct ra_ctx *ctx);
    bool (*pass_colorspace)(struct ra_ctx *ctx);
    int (*control)(struct ra_ctx *ctx, int *events, int request, void *arg);
    void (*wakeup)(struct ra_ctx *ctx);
    void (*wait_events)(struct ra_ctx *ctx, int64_t until);
    void (*update_render_opts)(struct ra_ctx *ctx);
    bool (*init)(struct ra_ctx *ctx);
    void (*uninit)(struct ra_ctx *ctx);
};
struct mp_osd_res { int w, h, mt, mb, ml, mr; double display_par; };

_Static_assert(offsetof(struct ra_ctx, priv) == 0x50, "mpv's ra_ctx");
_Static_assert(offsetof(struct ra_ctx, opts.probing) == 0x23, "mpv's ra_ctx_opts");
_Static_assert(offsetof(struct mpvk_ctx, surface) == 0x28, "mpv's mpvk_ctx");
_Static_assert(sizeof(struct ra_ctx_fns) == 88, "mpv's ra_ctx_fns");

enum {
    VO_OSD = 0x38, VO_OPTS = 0xe0, OPTS_WINID = 0x120,
    IMAGE_PARAMS = 8, IMAGE_TRANSFER = 52, IMAGE_LEVELS = 212, IMAGE_PTS = 400,
    TRANSFER_PQ = 12, TRANSFER_HLG = 13, LEVELS_FULL = 2,
    LOG_ERROR = 1, LOG_VERBOSE = 5, NOT_IMPLEMENTED = -3, DRAW_SUBTITLES = 2, PRESENT_FIFO = 2,
};
#define AT(type, base, offset) (*(type *)((char *)(base) + (offset)))

void *ta_zalloc_size(void *parent, size_t size);
void ta_free(void *ptr);
void mp_msg(void *log, int level, const char *format, ...);
bool mpvk_init(struct mpvk_ctx *vk, struct ra_ctx *ctx, const char *surface_ext);
void mpvk_uninit(struct mpvk_ctx *vk);
bool ra_vk_ctx_init(struct ra_ctx *ctx, struct mpvk_ctx *vk, struct ra_ctx_params params, int present_mode);
void ra_vk_ctx_uninit(struct ra_ctx *ctx);
bool ra_vk_ctx_resize(struct ra_ctx *ctx, int width, int height);
struct mp_image *vo_get_current_frame(void *vo);
void vo_redraw(void *vo);
struct mp_image *mp_image_hw_download(struct mp_image *image, void *pool);
struct mp_image *mp_image_new_copy(struct mp_image *image);
struct mp_osd_res osd_res_from_image_params(const void *params);
void osd_draw_on_image(void *osd, struct mp_osd_res res, double pts, int flags, struct mp_image *image);

// MARK: What FFmpeg and Vulkan have

/// The start of AVFrame, which stays the same between versions.
struct AVFrame { uint8_t *data[8]; int linesize[8]; uint8_t **extended_data; int width, height, nb_samples, format; };
struct AVFrame *mp_image_to_av_frame(struct mp_image *image);
void av_frame_free(struct AVFrame **frame);
const char *av_get_pix_fmt_name(int format);
int av_get_pix_fmt(const char *name);
int av_vt_pixbuf_set_attachments(void *log, CVPixelBufferRef buffer, const struct AVFrame *frame);
void *sws_getCachedContext(void *context, int w, int h, int format, int to_w, int to_h, int to_format, int flags,
                           void *before, void *after, const double *params);
int sws_scale(void *context, const uint8_t *const from[], const int from_stride[], int y, int h,
              uint8_t *const to[], const int to_stride[]);
void sws_freeContext(void *context);

struct MetalSurfaceInfo { int32_t type; const void *next; uint32_t flags; const void *layer; };
int32_t vkCreateMetalSurfaceEXT(void *instance, const struct MetalSurfaceInfo *info, const void *allocator, uint64_t *surface);

// MARK: One player's output

struct WatcherOutput {
    WatcherOutput *next;
    const void *layer;
    pthread_mutex_t lock;   // for all below; held while a picture is handed over
    void *vo;               // mpv's output, while it's open
    WatcherPicture show;
    void *context;
    bool subtitles, resting;
    int64_t drawn;
    void *scaler;
    CVPixelBufferPoolRef pool;
    int pool_width, pool_height;
    OSType pool_format;
};

static pthread_mutex_t all_lock = PTHREAD_MUTEX_INITIALIZER;
static WatcherOutput *all;

WatcherOutput *WatcherOutputCreate(const void *layer) {
    WatcherOutput *output = calloc(1, sizeof(*output));
    if (!output) abort();
    output->layer = layer;
    pthread_mutex_init(&output->lock, NULL);
    pthread_mutex_lock(&all_lock);
    output->next = all;
    all = output;
    pthread_mutex_unlock(&all_lock);
    return output;
}

void WatcherOutputFree(WatcherOutput *output) {
    pthread_mutex_lock(&all_lock);
    for (WatcherOutput **at = &all; *at; at = &(*at)->next) {
        if (*at == output) { *at = output->next; break; }
    }
    pthread_mutex_unlock(&all_lock);
    pthread_mutex_destroy(&output->lock);
    sws_freeContext(output->scaler);
    CVPixelBufferPoolRelease(output->pool);
    free(output);
}

static WatcherOutput *output_for(const void *layer) {
    pthread_mutex_lock(&all_lock);
    WatcherOutput *output = all;
    while (output && output->layer != layer) output = output->next;
    pthread_mutex_unlock(&all_lock);
    return output;
}

// MARK: Handing over a picture

static CVPixelBufferRef new_buffer(WatcherOutput *output, int width, int height, OSType format) {
    if (!output->pool || output->pool_width != width || output->pool_height != height || output->pool_format != format) {
        CVPixelBufferPoolRelease(output->pool);
        output->pool = NULL;
        NSDictionary *kind = @{
            (id)kCVPixelBufferPixelFormatTypeKey: @(format),
            (id)kCVPixelBufferWidthKey: @(width), (id)kCVPixelBufferHeightKey: @(height),
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        };
        if (CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)kind, &output->pool)) return NULL;
        output->pool_width = width;
        output->pool_height = height;
        output->pool_format = format;
    }
    CVPixelBufferRef buffer = NULL;
    CVPixelBufferPoolCreatePixelBuffer(NULL, output->pool, &buffer);
    return buffer;
}

/// A picture that's in ordinary memory, as one iOS can show.
static CVPixelBufferRef copy_to_buffer(WatcherOutput *output, const struct AVFrame *frame, bool full_range) {
    const char *name = av_get_pix_fmt_name(frame->format);
    if (!name || frame->width < 16 || frame->height < 16) return NULL;
    // "yuv420p10le", "p010le" and the like; "nv12" and "yuv420p" have 8 bits.
    bool deep = strstr(name, "p10") || strstr(name, "p12") || strstr(name, "p16") || strstr(name, "p01");
    OSType format = deep
        ? (full_range ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        : (full_range ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
    output->scaler = sws_getCachedContext(output->scaler, frame->width, frame->height, frame->format, frame->width, frame->height,
                                          av_get_pix_fmt(deep ? "p010le" : "nv12"), 2 /* bilinear */, NULL, NULL, NULL);
    if (!output->scaler) return NULL;
    CVPixelBufferRef buffer = new_buffer(output, frame->width, frame->height, format);
    if (!buffer) return NULL;
    if (CVPixelBufferLockBaseAddress(buffer, 0) != kCVReturnSuccess) {
        CVPixelBufferRelease(buffer);
        return NULL;
    }
    if (CVPixelBufferGetPlaneCount(buffer) < 2 ||
        !CVPixelBufferGetBaseAddressOfPlane(buffer, 0) || !CVPixelBufferGetBaseAddressOfPlane(buffer, 1)) {
        CVPixelBufferUnlockBaseAddress(buffer, 0);
        CVPixelBufferRelease(buffer);
        return NULL;
    }
    uint8_t *to[4] = { CVPixelBufferGetBaseAddressOfPlane(buffer, 0), CVPixelBufferGetBaseAddressOfPlane(buffer, 1) };
    int stride[4] = { (int)CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), (int)CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) };
    int rows = sws_scale(output->scaler, (const uint8_t *const *)frame->data, frame->linesize, 0, frame->height, to, stride);
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    if (rows != frame->height) { CVPixelBufferRelease(buffer); return NULL; }
    return buffer;
}

/// mpv draws white subtitles at the format's very brightest, which in HDR is far brighter than the film's own white.
static void calm_subtitles(const struct AVFrame *with, const struct AVFrame *without, double brightest) {
    // A failed download of the comparison frame must not turn a hardware
    // surface into a CPU-readable luma plane. Leave that frame unchanged.
    if (!with || !without || with->format != without->format ||
        with->width != without->width || with->height != without->height ||
        !with->data[0] || !without->data[0] || with->width <= 0 || with->height <= 0) return;
    int64_t bytes = (int64_t)with->width * 2;
    if ((with->linesize[0] > -bytes && with->linesize[0] < bytes) ||
        (without->linesize[0] > -bytes && without->linesize[0] < bytes)) return;
    const char *name = av_get_pix_fmt_name(with->format);
    if (!name || (strcmp(name, "p010le") && strcmp(name, "yuv420p10le"))) return;
    uint16_t limit = (uint16_t)((int)(64 + 876 * brightest) << (name[0] == 'p' ? 6 : 0));
    for (int y = 0; y < with->height; y++) {
        uint16_t *a = (uint16_t *)(with->data[0] + (ptrdiff_t)y * with->linesize[0]);
        const uint16_t *b = (const uint16_t *)(without->data[0] + (ptrdiff_t)y * without->linesize[0]);
        for (int x = 0; x < with->width; x++) a[x] = (a[x] != b[x] && a[x] > limit) ? limit : a[x];
    }
}

/// With `output->lock` held.
static bool hand_over(WatcherOutput *output, WatcherPicture show, void *context) {
    struct mp_image *image = output->vo ? vo_get_current_frame(output->vo) : NULL;
    if (!image) return false;
    int transfer = AT(int, image, IMAGE_TRANSFER);
    bool full_range = AT(int, image, IMAGE_LEVELS) == LEVELS_FULL;
    struct AVFrame *frame = mp_image_to_av_frame(image);
    const char *name = frame ? av_get_pix_fmt_name(frame->format) : NULL;
    bool decoded_by_chip = name && !strcmp(name, "videotoolbox_vld");
    void *osd = AT(void *, output->vo, VO_OSD);
    if (frame && output->subtitles && osd) {
        struct mp_image *plain = decoded_by_chip ? mp_image_hw_download(image, NULL) : NULL;
        struct mp_image *drawn = plain || !decoded_by_chip ? mp_image_new_copy(plain ? plain : image) : NULL;
        if (drawn) {
            osd_draw_on_image(osd, osd_res_from_image_params((char *)drawn + IMAGE_PARAMS), AT(double, image, IMAGE_PTS),
                              DRAW_SUBTITLES, drawn);
            struct AVFrame *with = mp_image_to_av_frame(drawn);
            struct AVFrame *without = plain ? mp_image_to_av_frame(plain) : NULL;
            if (with && (transfer == TRANSFER_PQ || transfer == TRANSFER_HLG))
                calm_subtitles(with, decoded_by_chip ? without : frame, transfer == TRANSFER_PQ ? 0.58 : 0.75);
            av_frame_free(&without);
            if (with) {
                av_frame_free(&frame);
                frame = with;
                decoded_by_chip = false;
            }
        }
        ta_free(drawn);
        ta_free(plain);
    }
    CVPixelBufferRef buffer = NULL;
    if (frame) {
        if (decoded_by_chip) {
            if (frame->data[3]) buffer = CVPixelBufferRetain((CVPixelBufferRef)(void *)frame->data[3]);
        } else {
            buffer = copy_to_buffer(output, frame, full_range);
        }
    }
    if (buffer) {
        av_vt_pixbuf_set_attachments(NULL, buffer, frame);   // the film's own colors and shape
        show(context, buffer);
        CVPixelBufferRelease(buffer);
    }
    av_frame_free(&frame);
    ta_free(image);
    return buffer != NULL;
}

void WatcherOutputFeed(WatcherOutput *output, WatcherPicture show, void *context) {
    pthread_mutex_lock(&output->lock);
    output->show = show;
    output->context = context;
    pthread_mutex_unlock(&output->lock);
}

bool WatcherOutputShowNow(WatcherOutput *output, WatcherPicture show, void *context) {
    pthread_mutex_lock(&output->lock);
    bool shown = hand_over(output, show, context);
    pthread_mutex_unlock(&output->lock);
    return shown;
}

void WatcherOutputSetSubtitles(WatcherOutput *output, bool on) {
    pthread_mutex_lock(&output->lock);
    output->subtitles = on;
    pthread_mutex_unlock(&output->lock);
}

void WatcherOutputRest(WatcherOutput *output, bool rest) {
    pthread_mutex_lock(&output->lock);
    bool wakes = output->resting && !rest;
    output->resting = rest;
    if (wakes && output->vo) vo_redraw(output->vo);   // a paused video, too
    pthread_mutex_unlock(&output->lock);
}

int64_t WatcherOutputDrawn(WatcherOutput *output) {
    pthread_mutex_lock(&output->lock);
    int64_t drawn = output->drawn;
    pthread_mutex_unlock(&output->lock);
    return drawn;
}

// MARK: mpv's side

struct priv {
    struct mpvk_ctx vk;
    const void *layer;
    WatcherOutput *output;
};

/// mpv asks this before it draws each picture. When the answer is no, it goes on without drawing.
static bool watcher_visible(struct ra_ctx *ctx) {
    WatcherOutput *output = ((struct priv *)ctx->priv)->output;
    if (!output) return true;
    pthread_mutex_lock(&output->lock);
    if (output->show) hand_over(output, output->show, output->context);
    bool visible = !output->resting;
    if (visible) output->drawn++;
    pthread_mutex_unlock(&output->lock);
    return visible;
}

static void watcher_uninit(struct ra_ctx *ctx) {
    struct priv *p = ctx->priv;
    if (p->output) {
        pthread_mutex_lock(&p->output->lock);
        p->output->vo = NULL;
        pthread_mutex_unlock(&p->output->lock);
    }
    ra_vk_ctx_uninit(ctx);
    mpvk_uninit(&p->vk);
}

static bool watcher_init(struct ra_ctx *ctx) {
    struct priv *p = ctx->priv = ta_zalloc_size(ctx, sizeof(struct priv));
    if (!p) abort();
    int level = ctx->opts.probing ? LOG_VERBOSE : LOG_ERROR;
    int64_t window = AT(int64_t, AT(void *, ctx->vo, VO_OPTS), OPTS_WINID);
    if (window == -1) {
        mp_msg(ctx->log, level, "WinID missing\n");
        goto fail;
    }
    if (!mpvk_init(&p->vk, ctx, "VK_EXT_metal_surface")) goto fail;
    p->layer = (const void *)(intptr_t)window;
    struct MetalSurfaceInfo info = { .type = 1000217000, .layer = p->layer };
    if (vkCreateMetalSurfaceEXT(*(void **)p->vk.vkinst, &info, NULL, &p->vk.surface)) {
        mp_msg(ctx->log, level, "Failed creating MoltenVK surface\n");
        goto fail;
    }
    if (!ra_vk_ctx_init(ctx, &p->vk, (struct ra_ctx_params){ .check_visible = watcher_visible }, PRESENT_FIFO)) goto fail;
    p->output = output_for(p->layer);
    if (p->output) {
        pthread_mutex_lock(&p->output->lock);
        p->output->vo = ctx->vo;
        pthread_mutex_unlock(&p->output->lock);
    }
    return true;
fail:
    watcher_uninit(ctx);
    return false;
}

static bool watcher_reconfig(struct ra_ctx *ctx) {
    CGSize size = ((__bridge CAMetalLayer *)((struct priv *)ctx->priv)->layer).drawableSize;
    ra_vk_ctx_resize(ctx, (int)size.width, (int)size.height);
    return true;
}

static int watcher_control(struct ra_ctx *ctx, int *events, int request, void *arg) {
    return NOT_IMPLEMENTED;
}

const struct ra_ctx_fns ra_ctx_vulkan_moltenvk = {
    .type = "vulkan",
    .name = "moltenvk",
    .reconfig = watcher_reconfig,
    .control = watcher_control,
    .init = watcher_init,
    .uninit = watcher_uninit,
};
#endif
