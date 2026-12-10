/* Drives real wlroots scene frames on a headless output so the diagnostic
 * tracer's derived buffer age (render_damage_trace.c) can be checked against
 * wlroots' own per-buffer damage history (wlr_damage_ring_rotate_buffer).
 *
 * Frame 0 enables the output and paints a background. Frame k >= 1 moves a
 * 1x1 rectangle from x=k-1 to x=k, so its scene damage is exactly x in
 * [k-1, k]. The harness keeps the last `hold` committed buffers locked, like
 * a backend that still scans them out, which decides how many swapchain
 * buffers cycle. Usage: render-buffer-age <frames> <hold> */
#define _GNU_SOURCE
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <wayland-server-core.h>
#include <wlr/backend.h>
#include <wlr/backend/headless.h>
#include <wlr/render/allocator.h>
#include <wlr/render/pixman.h>
#include <wlr/render/wlr_renderer.h>
#include <wlr/types/wlr_buffer.h>
#include <wlr/types/wlr_output.h>
#include <wlr/types/wlr_scene.h>

#define MAX_HOLD 3

static struct wlr_buffer *held[MAX_HOLD];
static unsigned hold;
static unsigned commits;
static bool frame_ready;

static void handle_commit(struct wl_listener *listener, void *data) {
    (void)listener;
    struct wlr_output_event_commit *event = data;
    if (!hold || !(event->state->committed & WLR_OUTPUT_STATE_BUFFER) ||
            !event->state->buffer) {
        return;
    }
    if (held[hold - 1]) {
        wlr_buffer_unlock(held[hold - 1]);
    }
    for (unsigned i = hold - 1; i > 0; --i) {
        held[i] = held[i - 1];
    }
    held[0] = wlr_buffer_lock(event->state->buffer);
    ++commits;
}

static void handle_frame(struct wl_listener *listener, void *data) {
    (void)listener; (void)data;
    frame_ready = true;
}

static void wait_frame(struct wl_event_loop *loop) {
    struct timespec start, now;
    clock_gettime(CLOCK_MONOTONIC, &start);
    while (!frame_ready) {
        assert(wl_event_loop_dispatch(loop, 50) >= 0);
        clock_gettime(CLOCK_MONOTONIC, &now);
        assert(now.tv_sec - start.tv_sec < 5);
    }
    frame_ready = false;
}

int main(int argc, char **argv) {
    assert(argc == 3);
    unsigned frames = (unsigned)strtoul(argv[1], NULL, 10);
    hold = (unsigned)strtoul(argv[2], NULL, 10);
    assert(frames >= 2 && frames <= 64 && hold <= MAX_HOLD);
    struct wl_event_loop *loop = wl_event_loop_create();
    assert(loop);
    struct wlr_backend *backend = wlr_headless_backend_create(loop);
    assert(backend);
    struct wlr_renderer *renderer = wlr_pixman_renderer_create();
    assert(renderer);
    struct wlr_allocator *allocator = wlr_allocator_autocreate(backend, renderer);
    assert(allocator);
    struct wlr_output *output = wlr_headless_add_output(backend, 64, 8);
    assert(output && wlr_output_init_render(output, allocator, renderer));
    assert(wlr_backend_start(backend));
    struct wl_listener commit = {.notify = handle_commit};
    struct wl_listener frame = {.notify = handle_frame};
    wl_signal_add(&output->events.commit, &commit);
    wl_signal_add(&output->events.frame, &frame);

    struct wlr_scene *scene = wlr_scene_create();
    assert(scene);
    struct wlr_scene_output *scene_output = wlr_scene_output_create(scene, output);
    assert(scene_output);
    const float background[4] = {0, 0, 0.2f, 1}, marker[4] = {1, 1, 1, 1};
    assert(wlr_scene_rect_create(&scene->tree, 64, 8, background));
    struct wlr_scene_rect *dot = wlr_scene_rect_create(&scene->tree, 1, 1, marker);
    assert(dot);

    struct wlr_output_state state;
    wlr_output_state_init(&state);
    wlr_output_state_set_enabled(&state, true);
    assert(wlr_scene_output_build_state(scene_output, &state, NULL));
    assert(wlr_output_commit_state(output, &state));
    wlr_output_state_finish(&state);
    printf("frame 0 x=0\n");
    for (unsigned k = 1; k < frames; ++k) {
        wait_frame(loop);
        wlr_scene_node_set_position(&dot->node, (int)k, 0);
        assert(wlr_scene_output_commit(scene_output, NULL));
        printf("frame %u x=%u\n", k, k);
    }
    assert(!hold || commits == frames);
    for (unsigned i = 0; i < hold; ++i) {
        if (held[i]) {
            wlr_buffer_unlock(held[i]);
        }
    }
    wl_list_remove(&commit.link);
    wl_list_remove(&frame.link);
    wlr_scene_output_destroy(scene_output);
    wlr_scene_node_destroy(&scene->tree.node);
    wlr_output_destroy(output);
    wlr_allocator_destroy(allocator);
    wlr_renderer_destroy(renderer);
    wlr_backend_destroy(backend);
    wl_event_loop_destroy(loop);
    puts("buffer age harness completed");
    return 0;
}
