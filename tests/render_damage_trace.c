/* Optional, test-only wlroots frame telemetry. Loaded only into private Sway. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <GLES2/gl2.h>
#include <inttypes.h>
#include <limits.h>
#include <pixman.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>
#include <wlr/render/gles2.h>
#include <wlr/render/pass.h>
#include <wlr/render/pixman.h>
#include <wlr/render/swapchain.h>
#include <wlr/render/wlr_renderer.h>
#include <wlr/types/wlr_compositor.h>
#include <wlr/types/wlr_damage_ring.h>
#include <wlr/types/wlr_buffer.h>
#include <wlr/types/wlr_output.h>
#include "render/gles2.h"
#include "render/egl.h"
#include "render/pixman.h"
#include "render_output_experiment.h"
#include "render_input_capture.h"
#include "render_raw_snapshot.h"
#include "render_protocol_trace.h"
#include "render_hold_input.h"

/* wlroots 0.18: a GLES2 texture imported from a buffer points at a wlr_gles2_buffer, which holds the source
 * wlr_buffer and its EGLImage (0.17 kept both on the texture). */
#define SC7_GLES_SOURCE(gles) ((gles) && (gles)->buffer ? (gles)->buffer->buffer : NULL)
#define SC7_GLES_IMAGE(gles) ((gles) && (gles)->buffer ? (void *)(gles)->buffer->image : NULL)


static FILE *trace_file(void);
static uint64_t now_us(void);

/* The diagnostic is loaded into Sway only. Its children must not preload it. */
__attribute__((constructor)) static void isolate_preload(void) {
    if (getenv("SC7_RENDER_TRACE")) {
        unsetenv("LD_PRELOAD");
    }
}

static struct wlr_render_pass *active_pass;
static struct wlr_renderer *active_renderer;
static struct wlr_buffer *active_buffer;
static bool active_scene_frame;
static uint64_t render_frame;
static uint64_t active_frame;
static unsigned int capture_attempts;
static uint64_t input_capture_frame;
static struct wlr_texture *captured_inputs[8];
static size_t captured_input_count, captured_input_pixels;
static struct wl_listener held_renderer_destroy;
static struct wlr_renderer *held_renderer;

static void finish_held_inputs(void) {
    void (*finish)(void) = dlsym(RTLD_DEFAULT, "glFinish");
    sc7_render_finish_held_inputs(finish);
}

static void renderer_destroy_held_inputs(struct wl_listener *listener, void *data) {
    (void)listener; (void)data;
    if (sc7_render_held_input_count() && held_renderer &&
            wlr_renderer_is_gles2(held_renderer)) {
        struct wlr_gles2_renderer *gles = (void *)held_renderer;
        struct wlr_egl_context saved;
        if (wlr_egl_make_current(gles->egl, &saved)) {   /* 0.18 saves the previous context itself */
            finish_held_inputs();
            wlr_egl_restore_context(&saved);
        }
    }
    wl_list_remove(&held_renderer_destroy.link);
    held_renderer = NULL;
}

static void watch_held_renderer(struct wlr_renderer *renderer) {
    if (held_renderer == renderer) { return; }
    if (held_renderer) {
        renderer_destroy_held_inputs(&held_renderer_destroy, NULL);
    }
    held_renderer = renderer;
    held_renderer_destroy.notify = renderer_destroy_held_inputs;
    wl_signal_add(&renderer->events.destroy, &held_renderer_destroy);
}

uint64_t sc7_render_trace_frame(void) {
    return active_pass ? active_frame : render_frame;
}

static void capture_pre_submit(uint64_t frame) {
    const char *trigger = getenv("SC7_RENDER_CAPTURE_TRIGGER");
    const char *directory = getenv("SC7_RENDER_CAPTURE_DIR");
    if (!trigger || !*trigger || !directory || !*directory ||
            access(trigger, F_OK) != 0 || !active_renderer || !active_buffer ||
            !active_scene_frame) {
        return;
    }
    const char *inputs = getenv("SC7_RENDER_CAPTURE_INPUTS");
    /* A trigger arriving mid-pass must wait for the next whole scene, rather
     * than pair the final output with an incomplete set of client inputs. */
    if (inputs && strcmp(inputs, "1") == 0 && input_capture_frame != frame &&
            capture_attempts < 8) { return; }
    /* One trigger captures one completed render pass before output commit. */
    unlink(trigger);
    uint32_t width = active_buffer->width, height = active_buffer->height;
    FILE *log = trace_file();
    if (capture_attempts++ >= 8) {
        if (log) {
            fprintf(log, "%" PRIu64 " pre-submit frame=%" PRIu64
                " buffer=%p ok=0 reason=capture-limit\n",
                now_us(), frame, (void *)active_buffer);
        }
        return;
    }
    if (width == 0 || height == 0 || width > 4096 || height > 4096 ||
            width > UINT32_MAX / 4) {
        if (log) {
            fprintf(log, "%" PRIu64 " pre-submit frame=%" PRIu64
                " buffer=%p size=%ux%u ok=0 reason=dimensions\n",
                now_us(), frame, (void *)active_buffer, width, height);
        }
        return;
    }
    uint32_t stride = width * 4;
    unsigned char *pixels = malloc((size_t)stride * height);
    if (!pixels) {
        if (log) {
            fprintf(log, "%" PRIu64 " pre-submit frame=%" PRIu64
                " buffer=%p size=%ux%u ok=0 reason=allocation\n",
                now_us(), frame, (void *)active_buffer, width, height);
        }
        return;
    }
    bool bottom_up = wlr_renderer_is_gles2(active_renderer);
    bool ok = false;
    unsigned int target = 0;
    if (bottom_up) {
        struct wlr_gles2_render_pass *pass = (void *)active_pass;
        void (*read_pixels)(GLint, GLint, GLsizei, GLsizei, GLenum, GLenum, void *) =
            dlsym(RTLD_DEFAULT, "glReadPixels");
        void (*get_integer)(GLenum, GLint *) = dlsym(RTLD_DEFAULT, "glGetIntegerv");
        void (*pixel_store)(GLenum, GLint) = dlsym(RTLD_DEFAULT, "glPixelStorei");
        GLenum (*get_error)(void) = dlsym(RTLD_DEFAULT, "glGetError");
        if (read_pixels && get_integer && pixel_store && get_error) {
            GLint fbo = 0;
            get_integer(GL_FRAMEBUFFER_BINDING, &fbo);
            target = (unsigned int)fbo;
            GLenum prior_error = GL_NO_ERROR;
            bool errors_drained = false;
            for (int i = 0; i < 16; ++i) {
                GLenum error = get_error();
                if (error == GL_NO_ERROR) {
                    errors_drained = true;
                    break;
                }
                prior_error = error;
                if (log) {
                    fprintf(log, "%" PRIu64 " pre-submit-gl-error frame=%" PRIu64
                        " error=0x%x\n", now_us(), frame, error);
                }
            }
            if (target != 0 && target == pass->buffer->fbo && errors_drained) {
                GLint pack_alignment = 4;
                get_integer(GL_PACK_ALIGNMENT, &pack_alignment);
                pixel_store(GL_PACK_ALIGNMENT, 1);
                read_pixels(0, 0, width, height, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
                ok = get_error() == GL_NO_ERROR;
                pixel_store(GL_PACK_ALIGNMENT, pack_alignment);
            } else if (log) {
                fprintf(log, "%" PRIu64 " pre-submit-invalid-target frame=%" PRIu64
                    " bound=%u expected=%u drained=%d prior_error=0x%x\n",
                    now_us(), frame, target, pass->buffer->fbo,
                    errors_drained, prior_error);
            }
        }
    } else if (wlr_renderer_is_pixman(active_renderer)) {
        struct wlr_pixman_render_pass *pass = (void *)active_pass;
        pixman_image_t *image = pass->buffer->image;
        pixman_format_code_t format = pixman_image_get_format(image);
        if ((format == PIXMAN_x8r8g8b8 || format == PIXMAN_a8r8g8b8) &&
                pixman_image_get_width(image) == (int)width &&
                pixman_image_get_height(image) == (int)height &&
                pixman_image_get_stride(image) >= (int)stride) {
            const unsigned char *source = (void *)pixman_image_get_data(image);
            int source_stride = pixman_image_get_stride(image);
            for (uint32_t y = 0; y < height; ++y) {
                for (uint32_t x = 0; x < width; ++x) {
                    const unsigned char *src = source + (size_t)y * source_stride + x * 4;
                    unsigned char *dst = pixels + (size_t)y * stride + x * 4;
                    dst[0] = src[2]; dst[1] = src[1]; dst[2] = src[0]; dst[3] = src[3];
                }
            }
            ok = true;
        }
    }
    char path[PATH_MAX];
    int name_len = snprintf(path, sizeof(path), "%s/pre-submit-%012" PRIu64 ".ppm",
        directory, frame);
    if (ok && name_len > 0 && (size_t)name_len < sizeof(path)) {
        char temporary[PATH_MAX];
        int temporary_len = snprintf(temporary, sizeof(temporary), "%s.tmp", path);
        FILE *image = temporary_len > 0 && (size_t)temporary_len < sizeof(temporary)
            ? fopen(temporary, "wb") : NULL;
        if (image) {
            ok = fprintf(image, "P6\n%u %u\n255\n", width, height) > 0;
            unsigned char *rgb_row = malloc((size_t)width * 3);
            ok = ok && rgb_row != NULL;
            for (uint32_t y = 0; ok && y < height; ++y) {
                uint32_t source_y = bottom_up ? height - y - 1 : y;
                const unsigned char *row = pixels + (size_t)source_y * stride;
                for (uint32_t x = 0; x < width; ++x) {
                    memcpy(rgb_row + (size_t)x * 3, row + (size_t)x * 4, 3);
                }
                ok = fwrite(rgb_row, 3, width, image) == width;
            }
            free(rgb_row);
            if (fclose(image) != 0) {
                ok = false;
            }
            if (ok && rename(temporary, path) != 0) {
                ok = false;
            }
            if (!ok) {
                unlink(temporary);
            }
        } else {
            ok = false;
        }
    } else {
        ok = false;
    }
    if (log) {
        fprintf(log, "%" PRIu64 " pre-submit frame=%" PRIu64
            " buffer=%p size=%ux%u renderer=%s target=%u path=%s ok=%d\n",
            now_us(), frame, (void *)active_buffer, width, height,
            bottom_up ? "gles2" : "pixman", target,
            ok ? path : "<none>", ok);
    }
    free(pixels);
    input_capture_frame = 0;
    captured_input_count = captured_input_pixels = 0;
}

static FILE *trace_file(void) {
    static FILE *file;
    static bool stopped;
    if (!file && !stopped) {
        const char *path = getenv("SC7_RENDER_TRACE");
        if (path && *path) {
            file = fopen(path, "a");
            if (file) {
                setvbuf(file, NULL, _IOLBF, 0);
            } else {
                stopped = true;
            }
        }
    }
    if (file && ftello(file) >= (off_t)(16 * 1024 * 1024)) {
        const char *path = getenv("SC7_RENDER_TRACE");
        char previous[PATH_MAX];
        int length = snprintf(previous, sizeof(previous), "%s.previous", path);
        fclose(file);
        file = NULL;
        if (length > 0 && (size_t)length < sizeof(previous) &&
                rename(path, previous) == 0) {
            file = fopen(path, "w");
            if (file) {
                setvbuf(file, NULL, _IOLBF, 0);
                fputs("trace-rotated chunk_limit=16777216\n", file);
            }
        }
        stopped = file == NULL;
    }
    return file;
}

static uint64_t now_us(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000 + ts.tv_nsec / 1000;
}

struct watched_buffer {
    struct wl_list link;
    struct wlr_buffer *buffer;
    uint64_t generation;
    uint32_t resource_id;
    pid_t pid;
    struct wl_listener release;
    struct wl_listener destroy;
};

static struct wl_list watched_buffers = {&watched_buffers, &watched_buffers};
static uint64_t buffer_generation;

static void buffer_released(struct wl_listener *listener, void *data) {
    (void)data;
    struct watched_buffer *watch = wl_container_of(listener, watch, release);
    FILE *file = trace_file();
    if (file) {
        fprintf(file, "%" PRIu64 " buffer-release buffer=%p generation=%" PRIu64
            " locks=%zu\n", now_us(), (void *)watch->buffer,
            watch->generation, watch->buffer->n_locks);
    }
}

static void buffer_destroyed(struct wl_listener *listener, void *data) {
    (void)data;
    struct watched_buffer *watch = wl_container_of(listener, watch, destroy);
    FILE *file = trace_file();
    if (file) {
        fprintf(file, "%" PRIu64 " buffer-destroy buffer=%p generation=%" PRIu64 "\n",
            now_us(), (void *)watch->buffer, watch->generation);
    }
    wl_list_remove(&watch->release.link);
    wl_list_remove(&watch->destroy.link);
    wl_list_remove(&watch->link);
    free(watch);
}

static uint64_t watch_buffer(struct wlr_buffer *buffer) {
    if (!buffer) {
        return 0;
    }
    struct watched_buffer *watch;
    wl_list_for_each(watch, &watched_buffers, link) {
        if (watch->buffer == buffer) {
            return watch->generation;
        }
    }
    watch = calloc(1, sizeof(*watch));
    if (!watch) {
        return 0;
    }
    watch->buffer = buffer;
    watch->generation = ++buffer_generation;
    watch->release.notify = buffer_released;
    watch->destroy.notify = buffer_destroyed;
    wl_signal_add(&buffer->events.release, &watch->release);
    wl_signal_add(&buffer->events.destroy, &watch->destroy);
    wl_list_insert(&watched_buffers, &watch->link);
    FILE *file = trace_file();
    if (file) {
        fprintf(file, "%" PRIu64 " buffer-observe buffer=%p generation=%" PRIu64
            " size=%dx%d locks=%zu\n", now_us(), (void *)buffer,
            watch->generation, buffer->width, buffer->height, buffer->n_locks);
    }
    return watch->generation;
}

FILE *sc7_render_trace_file(void) { return trace_file(); }
uint64_t sc7_render_watch_buffer(struct wlr_buffer *buffer) { return watch_buffer(buffer); }
uint64_t sc7_render_trace_time_us(void) { return now_us(); }

struct watched_resource {
    struct wl_listener destroy;
    struct wl_resource *resource;
    uint32_t id;
    pid_t pid;
};

static void resource_destroyed(struct wl_listener *listener, void *data) {
    (void)data;
    struct watched_resource *watch = wl_container_of(listener, watch, destroy);
    FILE *file = trace_file();
    if (file) {
        fprintf(file, "%" PRIu64 " wl-buffer-destroy resource=%p id=%u pid=%ld\n",
            now_us(), (void *)watch->resource, watch->id, (long)watch->pid);
    }
    wl_list_remove(&watch->destroy.link);
    free(watch);
}

struct wlr_buffer *wlr_buffer_try_from_resource(struct wl_resource *resource) {
    static struct wlr_buffer *(*next)(struct wl_resource *);
    if (!next) { next = dlsym(RTLD_NEXT, "wlr_buffer_try_from_resource"); }
    struct wlr_buffer *buffer = next(resource);
    uint64_t generation = watch_buffer(buffer);
    sc7_render_protocol_resource_buffer(resource, buffer);
    const char *kind = buffer ? "other" : "none";
    uint32_t format = 0;
    uint64_t modifier = 0;
    struct wlr_dmabuf_attributes dma;
    struct wlr_shm_attributes shm;
    if (buffer && wlr_buffer_get_dmabuf(buffer, &dma)) {
        kind = "dmabuf"; format = dma.format; modifier = dma.modifier;
    } else if (buffer && wlr_buffer_get_shm(buffer, &shm)) {
        kind = "shm"; format = shm.format;
    }
    pid_t pid = 0;
    wl_client_get_credentials(wl_resource_get_client(resource), &pid, NULL, NULL);
    struct watched_buffer *buffer_watch;
    wl_list_for_each(buffer_watch, &watched_buffers, link) {
        if (buffer_watch->buffer == buffer) {
            buffer_watch->resource_id = wl_resource_get_id(resource);
            buffer_watch->pid = pid;
            break;
        }
    }
    if (!wl_resource_get_destroy_listener(resource, resource_destroyed)) {
        struct watched_resource *watch = calloc(1, sizeof(*watch));
        if (watch) {
            watch->resource = resource;
            watch->id = wl_resource_get_id(resource);
            watch->pid = pid;
            watch->destroy.notify = resource_destroyed;
            wl_resource_add_destroy_listener(resource, &watch->destroy);
        }
    }
    FILE *file = trace_file();
    if (file) {
        fprintf(file, "%" PRIu64 " wl-buffer-attach resource=%p id=%u pid=%ld"
            " buffer=%p generation=%" PRIu64 " kind=%s size=%dx%d"
            " format=0x%08" PRIx32 " modifier=0x%016" PRIx64 "\n",
            now_us(), (void *)resource, wl_resource_get_id(resource), (long)pid,
            (void *)buffer, generation, kind, buffer ? buffer->width : 0,
            buffer ? buffer->height : 0, format, modifier);
    }
    return buffer;
}

struct sampled_surface {
    struct wl_list link;
    struct wl_listener destroy;
    struct wlr_surface *surface;
    struct wlr_texture *texture;
    struct wlr_buffer *source;
    uint64_t generation, observation;
    pid_t pid;
    uint32_t id;
};
static struct wl_list sampled_surfaces = {&sampled_surfaces, &sampled_surfaces};
static uint64_t surface_observation;

static void sampled_surface_destroy(struct wl_listener *listener, void *data) {
    (void)data;
    struct sampled_surface *entry = wl_container_of(listener, entry, destroy);
    wl_list_remove(&entry->destroy.link);
    wl_list_remove(&entry->link);
    free(entry);
}

static struct wlr_buffer *sampled_texture_source(struct wlr_texture *texture) {
    if (texture && wlr_texture_is_gles2(texture)) {
        return SC7_GLES_SOURCE((struct wlr_gles2_texture *)texture);
    }
    if (texture && wlr_texture_is_pixman(texture)) {
        return ((struct wlr_pixman_texture *)texture)->buffer;
    }
    return NULL;
}

static void observe_sampled_surface(struct wlr_surface *surface,
        struct wlr_texture *texture) {
    struct sampled_surface *entry = NULL, *candidate;
    wl_list_for_each(candidate, &sampled_surfaces, link) {
        if (candidate->surface == surface) { entry = candidate; break; }
    }
    if (!entry) {
        entry = calloc(1, sizeof(*entry));
        if (!entry) { return; }
        entry->surface = surface;
        entry->destroy.notify = sampled_surface_destroy;
        wl_signal_add(&surface->events.destroy, &entry->destroy);
        wl_list_insert(&sampled_surfaces, &entry->link);
    }
    entry->texture = texture;
    entry->source = sampled_texture_source(texture);
    entry->generation = watch_buffer(entry->source);
    entry->observation = ++surface_observation;
    entry->id = wl_resource_get_id(surface->resource);
    wl_client_get_credentials(wl_resource_get_client(surface->resource),
        &entry->pid, NULL, NULL);
}

static void capture_sampled_input(struct wlr_texture *texture) {
    const char *enabled = getenv("SC7_RENDER_CAPTURE_INPUTS");
    const char *trigger = getenv("SC7_RENDER_CAPTURE_TRIGGER");
    const char *directory = getenv("SC7_RENDER_CAPTURE_DIR");
    if (!enabled || strcmp(enabled, "1") != 0 || !active_scene_frame ||
            !trigger || !directory || !texture || capture_attempts >= 8) { return; }
    uint64_t frame = active_frame;
    if (input_capture_frame != frame) { return; }
    for (size_t i = 0; i < captured_input_count; ++i) {
        if (captured_inputs[i] == texture) { return; }
    }
    size_t pixels = (size_t)texture->width * texture->height;
    if (captured_input_count >= 8 || texture->width > 4096 ||
            texture->height > 4096 || pixels > 8 * 1024 * 1024 ||
            captured_input_pixels > 8 * 1024 * 1024 - pixels) {
        FILE *file = trace_file();
        if (file) {
            fprintf(file, "%" PRIu64 " input-capture-skipped frame=%" PRIu64
                " texture=%p reason=per-frame-limit\n", now_us(), frame, (void *)texture);
        }
        return;
    }
    struct wlr_buffer *source = sampled_texture_source(texture);
    uint64_t generation = watch_buffer(source);
    struct sampled_surface *identity = NULL, *candidate;
    wl_list_for_each(candidate, &sampled_surfaces, link) {
        if (candidate->texture == texture && candidate->source == source &&
                candidate->generation == generation &&
                (!identity || candidate->observation > identity->observation)) {
            identity = candidate;
        }
    }
    pid_t pid = identity ? identity->pid : 0;
    uint32_t buffer_id = 0;
    struct watched_buffer *watch;
    wl_list_for_each(watch, &watched_buffers, link) {
        if (watch->buffer == source && watch->generation == generation) {
            if (!pid) { pid = watch->pid; }
            break;
        }
    }
    struct sc7_render_protocol_identity protocol_identity = {0};
    if (source && sc7_render_protocol_buffer_identity(source, &protocol_identity)) {
        buffer_id = protocol_identity.id;
        if (!pid) { pid = protocol_identity.pid; }
    }
    /* Unassociated compositor textures (e.g. borders) are not client inputs. */
    if (!pid) { return; }
    captured_inputs[captured_input_count++] = texture;
    captured_input_pixels += pixels;
    char raw_path[PATH_MAX], gl_path[PATH_MAX], reason[256] = "unsupported-renderer";
    int raw_length = snprintf(raw_path, sizeof(raw_path),
        "%s/frame-%012" PRIu64 "-pid-%ld-surface-%u-input-%zu-raw.ppm",
        directory, frame, (long)pid, identity ? identity->id : 0, captured_input_count);
    int gl_length = snprintf(gl_path, sizeof(gl_path),
        "%s/frame-%012" PRIu64 "-pid-%ld-surface-%u-input-%zu-gles.ppm",
        directory, frame, (long)pid, identity ? identity->id : 0, captured_input_count);
    if (raw_length <= 0 || (size_t)raw_length >= sizeof(raw_path) ||
            gl_length <= 0 || (size_t)gl_length >= sizeof(gl_path)) { return; }
    /* A texture's own original buffer is authoritative. A copied SHM upload
     * has no live source here; cached client->source is not an exact snapshot. */
    bool raw_ok = source && sc7_render_raw_snapshot(source, raw_path);
    char raw_reason[256];
    snprintf(raw_reason, sizeof(raw_reason), "%s", source
        ? sc7_render_raw_snapshot_reason() : "texture-owned-upload-no-live-source");
    int gl_status = sc7_render_capture_input_gles2(active_renderer, texture,
        gl_path, reason, sizeof(reason));
    struct wlr_dmabuf_attributes dma = {0};
    struct wlr_shm_attributes shm = {0};
    const char *kind = source ? "other" : "owned-upload";
    uint32_t format = 0;
    if (source && wlr_buffer_get_dmabuf(source, &dma)) {
        kind = "dmabuf"; format = dma.format;
    } else if (source && wlr_buffer_get_shm(source, &shm)) {
        kind = "shm"; format = shm.format;
    }
    struct wlr_gles2_texture *gles = wlr_texture_is_gles2(texture) ? (void *)texture : NULL;
    FILE *file = trace_file();
    if (file) {
        fprintf(file, "%" PRIu64 " input-capture frame=%" PRIu64
            " pid=%ld surface=%p surface_id=%u wl_buffer=%u wl_buffer_generation=%" PRIu64
            " owner_source=%p source=%p generation=%" PRIu64
            " kind=%s size=%ux%u format=0x%08" PRIx32 " modifier=0x%016" PRIx64
            " planes=%d stride0=%u offset0=%u texture=%p gl_texture=%u egl_image=%p"
            " association=%s raw_ok=%d raw_reason=%s raw_path=%s"
            " gles_status=%d gles_reason=%s gles_path=%s\n",
            now_us(), frame, (long)pid, identity ? (void *)identity->surface : NULL,
            identity ? identity->id : 0, buffer_id, protocol_identity.generation,
            (void *)protocol_identity.source, (void *)source, generation,
            kind, texture->width, texture->height, format, dma.modifier, dma.n_planes,
            dma.stride[0], dma.offset[0], (void *)texture, gles ? gles->tex : 0,
            SC7_GLES_IMAGE(gles), identity ? "surface-and-source" : "source-only",
            raw_ok, raw_reason, raw_ok ? raw_path : "<none>", gl_status, reason,
            gl_status == SC7_RENDER_INPUT_CAPTURE_OK ? gl_path : "<none>");
    }
}

struct wlr_texture *wlr_surface_get_texture(struct wlr_surface *surface) {
    static struct wlr_texture *(*next)(struct wlr_surface *);
    if (!next) {
        next = dlsym(RTLD_NEXT, "wlr_surface_get_texture");
    }
    struct wlr_texture *texture = next(surface);
    sc7_render_protocol_watch_surface(surface);
    observe_sampled_surface(surface, texture);
    struct wlr_buffer *source = surface->buffer ? surface->buffer->source : NULL;
    uint64_t generation = watch_buffer(source);
    FILE *file = trace_file();
    if (file) {
        const char *kind = source ? "other" : "none";
        uint32_t format = 0;
        uint64_t modifier = 0;
        struct wlr_dmabuf_attributes dma;
        struct wlr_shm_attributes shm;
        if (source && wlr_buffer_get_dmabuf(source, &dma)) {
            kind = "dmabuf"; format = dma.format; modifier = dma.modifier;
        } else if (source && wlr_buffer_get_shm(source, &shm)) {
            kind = "shm"; format = shm.format;
        }
        pid_t pid = 0;
        wl_client_get_credentials(wl_resource_get_client(surface->resource), &pid, NULL, NULL);
        unsigned int gl_texture = 0, gl_target = 0;
        void *image = NULL;
        if (texture && wlr_texture_is_gles2(texture)) {
            struct wlr_gles2_texture *gles = (void *)texture;
            gl_texture = gles->tex; gl_target = gles->target; image = (EGLImageKHR)SC7_GLES_IMAGE(gles);
        }
        fprintf(file, "%" PRIu64 " input surface=%p resource=%u pid=%ld"
            " cached_source=%p cached_generation=%" PRIu64 " cached_kind=%s size=%dx%d"
            " format=0x%08" PRIx32 " modifier=0x%016" PRIx64
            " texture=%p gl_texture=%u gl_target=0x%x egl_image=%p\n",
            now_us(), (void *)surface, wl_resource_get_id(surface->resource), (long)pid,
            (void *)source, generation, kind, source ? source->width : 0,
            source ? source->height : 0, format, modifier,
            (void *)texture, gl_texture, gl_target, image);
    }
    return texture;
}

EGLImageKHR wlr_egl_create_image_from_dmabuf(struct wlr_egl *egl,
        struct wlr_dmabuf_attributes *attributes, bool *external_only) {
    static EGLImageKHR (*next)(struct wlr_egl *, struct wlr_dmabuf_attributes *, bool *);
    if (!next) { next = dlsym(RTLD_NEXT, "wlr_egl_create_image_from_dmabuf"); }
    EGLImageKHR image = next(egl, attributes, external_only);
    FILE *file = trace_file();
    if (file) {
        fprintf(file, "%" PRIu64 " egl-image-create egl=%p image=%p size=%dx%d"
            " format=0x%08" PRIx32 " modifier=0x%016" PRIx64
            " planes=%d external=%d ok=%d\n", now_us(), (void *)egl, (void *)image,
            attributes->width, attributes->height, attributes->format,
            attributes->modifier, attributes->n_planes,
            image != EGL_NO_IMAGE_KHR && external_only ? *external_only : -1,
            image != EGL_NO_IMAGE_KHR);
    }
    return image;
}

bool wlr_egl_destroy_image(struct wlr_egl *egl, EGLImageKHR image) {
    static bool (*next)(struct wlr_egl *, EGLImageKHR);
    if (!next) { next = dlsym(RTLD_NEXT, "wlr_egl_destroy_image"); }
    bool ok = next(egl, image);
    FILE *file = trace_file();
    if (file) {
        fprintf(file, "%" PRIu64 " egl-image-destroy egl=%p image=%p ok=%d\n",
            now_us(), (void *)egl, (void *)image, ok);
    }
    return ok;
}

void wlr_render_pass_add_texture(struct wlr_render_pass *pass,
        const struct wlr_render_texture_options *options) {
    static void (*next)(struct wlr_render_pass *, const struct wlr_render_texture_options *);
    if (!next) { next = dlsym(RTLD_NEXT, "wlr_render_pass_add_texture"); }
    struct wlr_texture *texture = options->texture;
    struct wlr_gles2_texture *gles = texture && wlr_texture_is_gles2(texture)
        ? (void *)texture : NULL;
    uint64_t generation = watch_buffer(SC7_GLES_SOURCE(gles));
    struct wlr_box destination;
    wlr_render_texture_options_get_dst_box(options, &destination);
    FILE *file = trace_file();
    if (file) {
        fprintf(file, "%" PRIu64 " sample-texture frame=%" PRIu64
            " pass=%p texture=%p source=%p generation=%" PRIu64
            " gl_texture=%u gl_target=0x%x egl_image=%p dst=%d,%d,%d,%d\n",
            now_us(), render_frame + 1, (void *)pass, (void *)texture,
            (void *)SC7_GLES_SOURCE(gles), generation,
            gles ? gles->tex : 0, gles ? gles->target : 0,
            SC7_GLES_IMAGE(gles), destination.x, destination.y,
            destination.width, destination.height);
    }
    if (pass == active_pass) {
        if (gles && gles->buffer) {
            const char *mode = getenv("SC7_RENDER_EXPERIMENT");
            if (mode && strcmp(mode, "hold-input") == 0) {
                watch_held_renderer(active_renderer);
                sc7_render_hold_input(SC7_GLES_SOURCE(gles));
            }
        }
        capture_sampled_input(texture);
    }
    next(pass, options);
}

struct wlr_render_pass *wlr_renderer_begin_buffer_pass(struct wlr_renderer *renderer,
        struct wlr_buffer *buffer, const struct wlr_buffer_pass_options *options) {
    static struct wlr_render_pass *(*next)(struct wlr_renderer *,
        struct wlr_buffer *, const struct wlr_buffer_pass_options *);
    if (!next) {
        next = dlsym(RTLD_NEXT, "wlr_renderer_begin_buffer_pass");
    }
    struct wlr_buffer *target = sc7_render_fresh_target(renderer, buffer);
    if (!target) { return NULL; }
    struct wlr_render_pass *pass = next(renderer, target, options);
    sc7_render_target_drop(buffer, target);
    if (pass) {
        active_pass = pass;
        active_frame = render_frame + 1;
        active_renderer = renderer;
        active_buffer = buffer;
        active_scene_frame = false;
        uint64_t generation = watch_buffer(buffer);
        FILE *file = trace_file();
        if (file && wlr_renderer_is_gles2(renderer)) {
            struct wlr_gles2_render_pass *gles = (void *)pass;
            fprintf(file, "%" PRIu64 " render-begin frame=%" PRIu64
                " renderer=gles2 buffer=%p generation=%" PRIu64
                " size=%dx%d target=%p fbo=%u rbo=%u egl_image=%p\n",
                now_us(), render_frame + 1, (void *)buffer, generation,
                buffer->width, buffer->height, (void *)gles->buffer,
                gles->buffer->fbo, gles->buffer->rbo, (void *)gles->buffer->image);
        } else if (file) {
            fprintf(file, "%" PRIu64 " render-begin frame=%" PRIu64
                " renderer=pixman buffer=%p generation=%" PRIu64 " size=%dx%d\n",
                now_us(), render_frame + 1, (void *)buffer, generation,
                buffer->width, buffer->height);
        }
    }
    return pass;
}

bool wlr_render_pass_submit(struct wlr_render_pass *pass) {
    static bool (*next)(struct wlr_render_pass *);
    if (!next) {
        next = dlsym(RTLD_NEXT, "wlr_render_pass_submit");
    }
    if (pass == active_pass) {
        capture_pre_submit(++render_frame);
    }
    bool is_active = pass == active_pass;
    bool ok = next(pass);
    if (is_active) {
        FILE *file = trace_file();
        if (file) {
            fprintf(file, "%" PRIu64 " render-submit frame=%" PRIu64 " ok=%d gpu_complete=0\n",
                now_us(), render_frame, ok);
        }
        /* wlroots' GLES2 submit flushes, then frees the pass. The opt-in hold
         * experiment completes that same current context before source unlock. */
        if (sc7_render_held_input_count()) { finish_held_inputs(); }
    }
    if (pass == active_pass) {
        active_pass = NULL;
        active_frame = 0;
        active_renderer = NULL;
        active_buffer = NULL;
        active_scene_frame = false;
        input_capture_frame = 0;
        captured_input_count = captured_input_pixels = 0;
    }
    return ok;
}

/* wlroots >= 0.19 removed swapchain buffer age (slot->age, the acquire age
 * argument and wlr_swapchain_set_buffer_submitted). The trace keeps the 0.17
 * definition, derived from what it observes: a buffer's age is the number of
 * successful commits of its swapchain since that buffer was last committed
 * (1 = it holds the previous frame), and 0 when it never was (fresh storage).
 * 0.17 computed exactly this in wlr_swapchain_set_buffer_submitted, which its
 * output code called after each successful commit of a swapchain buffer.
 * Buffers are keyed by trace generation, so storage reallocated at the same
 * address is never mistaken for an aged buffer. */
#define SC7_AGE_CHAINS 8
#define SC7_AGE_BUFFERS (4 * WLR_SWAPCHAIN_CAP)
struct age_entry { uint64_t generation, submitted; };
struct age_chain {
    struct wlr_swapchain *chain;
    uint64_t submits;
    struct age_entry buffers[SC7_AGE_BUFFERS];
    size_t next;
};
static struct age_chain age_chains[SC7_AGE_CHAINS];
static size_t age_chains_next;

static struct age_chain *age_chain_for(struct wlr_swapchain *chain, bool create) {
    for (size_t i = 0; i < SC7_AGE_CHAINS; ++i) {
        if (age_chains[i].chain == chain) { return &age_chains[i]; }
    }
    if (!create) { return NULL; }
    struct age_chain *record = &age_chains[age_chains_next++ % SC7_AGE_CHAINS];
    *record = (struct age_chain){.chain = chain};
    return record;
}

static struct age_entry *age_entry_for(struct age_chain *record, uint64_t generation,
        bool create) {
    for (size_t i = 0; record && i < SC7_AGE_BUFFERS; ++i) {
        if (record->buffers[i].generation == generation) { return &record->buffers[i]; }
    }
    if (!record || !create) { return NULL; }
    struct age_entry *entry = &record->buffers[record->next++ % SC7_AGE_BUFFERS];
    *entry = (struct age_entry){.generation = generation};
    return entry;
}

static int age_of(const struct age_chain *record, const struct age_entry *entry) {
    if (!record || !entry || !entry->submitted) { return 0; }
    return (int)(record->submits - entry->submitted + 1);
}

/* -> age of `buffer` in `chain` per the definition above; -1 if untracked. */
int sc7_render_buffer_age(struct wlr_swapchain *chain, struct wlr_buffer *buffer) {
    uint64_t generation = watch_buffer(buffer);
    struct age_chain *record = age_chain_for(chain, false);
    struct age_entry *entry = age_entry_for(record, generation, false);
    return entry ? age_of(record, entry) : -1;
}

static int buffer_age_any_chain(uint64_t generation) {
    for (size_t i = 0; i < SC7_AGE_CHAINS; ++i) {
        struct age_entry *entry = age_entry_for(age_chains[i].chain ? &age_chains[i] : NULL,
            generation, false);
        if (entry) { return age_of(&age_chains[i], entry); }
    }
    return -1;
}

static void record_submission(struct wlr_buffer *buffer, uint64_t generation) {
    for (size_t i = 0; i < SC7_AGE_CHAINS; ++i) {
        struct age_chain *record = &age_chains[i];
        struct age_entry *entry = record->chain ?
            age_entry_for(record, generation, false) : NULL;
        if (!entry || !wlr_swapchain_has_buffer(record->chain, buffer)) { continue; }
        entry->submitted = ++record->submits;
        FILE *file = trace_file();
        if (file) {
            fprintf(file, "%" PRIu64 " submit chain=%p size=%dx%d buffer=%p\n",
                now_us(), (void *)record->chain, record->chain->width,
                record->chain->height, (void *)buffer);
        }
        return;
    }
}

struct wlr_buffer *wlr_swapchain_acquire(struct wlr_swapchain *chain) {
    static struct wlr_buffer *(*next)(struct wlr_swapchain *);
    if (!next) {
        next = dlsym(RTLD_NEXT, "wlr_swapchain_acquire");
    }
    sc7_render_retire_released_outputs(chain);
    struct wlr_buffer *buffer = next(chain);
    uint64_t generation = watch_buffer(buffer);
    struct age_chain *record = buffer ? age_chain_for(chain, true) : NULL;
    int age = buffer ? age_of(record, age_entry_for(record, generation, true)) : -1;
    FILE *file = trace_file();
    if (file) {
        struct wlr_dmabuf_attributes dma;
        struct wlr_shm_attributes shm;
        const char *kind = "other";
        uint64_t modifier = 0;
        if (buffer && wlr_buffer_get_dmabuf(buffer, &dma)) {
            kind = "dmabuf";
            modifier = dma.modifier;
        } else if (buffer && wlr_buffer_get_shm(buffer, &shm)) {
            kind = "shm";
        }
        int slot = -1;
        for (int i = 0; i < WLR_SWAPCHAIN_CAP; ++i) {
            if (chain->slots[i].buffer == buffer) { slot = i; break; }
        }
        fprintf(file, "%" PRIu64 " acquire chain=%p size=%dx%d buffer=%p age=%d format=0x%08" PRIx32 " kind=%s modifier=0x%016" PRIx64 " generation=%" PRIu64 " slot=%d locks=%zu\n",
            now_us(), (void *)chain, chain->width, chain->height,
            (void *)buffer, age, chain->format.format,
            kind, modifier, generation, slot, buffer ? buffer->n_locks : 0);
    }
    return buffer;
}

/* 0.19+ replaced wlr_damage_ring_get_buffer_damage(ring, age, damage) with
 * per-buffer history: the ring returns the damage accumulated since this
 * buffer last carried a frame. The ring no longer has a size; the buffer does. */
void wlr_damage_ring_rotate_buffer(struct wlr_damage_ring *ring,
        struct wlr_buffer *buffer, pixman_region32_t *damage) {
    static void (*next)(struct wlr_damage_ring *, struct wlr_buffer *, pixman_region32_t *);
    if (!next) {
        next = dlsym(RTLD_NEXT, "wlr_damage_ring_rotate_buffer");
    }
    next(ring, buffer, damage);
    /* Sway queries scene damage after starting its composed output pass.
     * wlroots' empty modeset/test passes do not query this damage ring. */
    if (active_pass) {
        if (!active_scene_frame) {
            const char *inputs = getenv("SC7_RENDER_CAPTURE_INPUTS");
            const char *trigger = getenv("SC7_RENDER_CAPTURE_TRIGGER");
            if (inputs && strcmp(inputs, "1") == 0 && trigger &&
                    access(trigger, F_OK) == 0 && capture_attempts < 8) {
                input_capture_frame = active_frame;
            }
        }
        active_scene_frame = true;
    }
    FILE *file = trace_file();
    if (file) {
        int count;
        pixman_region32_rectangles(damage, &count);
        const pixman_box32_t *extents = pixman_region32_extents(damage);
        fprintf(file, "%" PRIu64 " damage ring=%p size=%dx%d age=%d rects=%d box=%d,%d,%d,%d\n",
            now_us(), (void *)ring, buffer ? buffer->width : 0,
            buffer ? buffer->height : 0, buffer_age_any_chain(watch_buffer(buffer)),
            count, extents->x1, extents->y1, extents->x2, extents->y2);
    }
}

bool wlr_output_commit_state(struct wlr_output *output,
        const struct wlr_output_state *state) {
    static bool (*next)(struct wlr_output *, const struct wlr_output_state *);
    if (!next) {
        next = dlsym(RTLD_NEXT, "wlr_output_commit_state");
    }
    bool ok = next(output, state);
    if (ok && (state->committed & WLR_OUTPUT_STATE_BUFFER) && state->buffer) {
        record_submission(state->buffer, watch_buffer(state->buffer));
    }
    static int last_width, last_height;
    static uint64_t resize_generation;
    if (ok && (output->width != last_width || output->height != last_height)) {
        last_width = output->width; last_height = output->height;
        ++resize_generation;
    }
    uint64_t generation = watch_buffer(state->buffer);
    FILE *file = trace_file();
    if (file) {
        int count = 0;
        const pixman_box32_t *extents = NULL;
        if (state->committed & WLR_OUTPUT_STATE_DAMAGE) {
            pixman_region32_rectangles(&state->damage, &count);
            extents = pixman_region32_extents((pixman_region32_t *)&state->damage);
        }
        fprintf(file, "%" PRIu64 " commit output=%s size=%dx%d seq=%" PRIu32
            " fields=0x%08" PRIx32 " buffer=%p damage_rects=%d"
            " box=%d,%d,%d,%d ok=%d frame=%" PRIu64
            " resize_generation=%" PRIu64 " buffer_generation=%" PRIu64 "\n",
            now_us(), output->name ? output->name : "<unnamed>",
            output->width, output->height, output->commit_seq,
            state->committed, (void *)state->buffer, count,
            extents ? extents->x1 : 0, extents ? extents->y1 : 0,
            extents ? extents->x2 : 0, extents ? extents->y2 : 0, ok,
            render_frame, resize_generation, generation);
    }
    return ok;
}

void wlr_surface_get_effective_damage(struct wlr_surface *surface,
        pixman_region32_t *damage) {
    static void (*next)(struct wlr_surface *, pixman_region32_t *);
    if (!next) {
        next = dlsym(RTLD_NEXT, "wlr_surface_get_effective_damage");
    }
    next(surface, damage);
    FILE *file = trace_file();
    if (file) {
        int count;
        pixman_region32_rectangles(damage, &count);
        const pixman_box32_t *extents = pixman_region32_extents(damage);
        fprintf(file, "%" PRIu64 " surface-damage surface=%p size=%dx%d"
            " rects=%d box=%d,%d,%d,%d\n", now_us(), (void *)surface,
            surface->current.width, surface->current.height, count,
            extents->x1, extents->y1, extents->x2, extents->y2);
    }
}
