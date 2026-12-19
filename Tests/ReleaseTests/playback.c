// Only built in the verifier's temporary directory. Test the extracted
// libmpv and its own codec graph without opening a window or audio device.
#include <mpv/client.h>
#include <mpv/render.h>
#include <stdbool.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <unistd.h>

static atomic_bool pending = false;

static void notify(void *unused) {
    (void)unused;
    atomic_store(&pending, true);
}

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    mpv_handle *player = mpv_create();
    if (!player) return 1;
    int red = 0;
    mpv_render_context *renderer = NULL;
    mpv_render_param api[] = {{MPV_RENDER_PARAM_API_TYPE, MPV_RENDER_API_TYPE_SW}, {0}};
    if (mpv_set_option_string(player, "config", "no") < 0 ||
        mpv_set_option_string(player, "load-scripts", "no") < 0 ||
        mpv_set_option_string(player, "ytdl", "no") < 0 ||
        mpv_set_option_string(player, "vo", "libmpv") < 0 ||
        mpv_set_option_string(player, "audio", "no") < 0 ||
        mpv_initialize(player) < 0 ||
        mpv_render_context_create(&renderer, player, api) < 0) goto finish;
    mpv_render_context_set_update_callback(renderer, notify, NULL);
    const char *load[] = {"loadfile", argv[1], "replace", NULL};
    if (mpv_command_async(player, 1, load) < 0) goto finish;

    int size[] = {160, 90};
    size_t stride = 160 * 4;
    _Alignas(64) uint8_t pixels[90][160][4] = {0};
    mpv_render_param frame[] = {
        {MPV_RENDER_PARAM_SW_SIZE, size}, {MPV_RENDER_PARAM_SW_STRIDE, &stride},
        {MPV_RENDER_PARAM_SW_FORMAT, "bgr0"}, {MPV_RENDER_PARAM_SW_POINTER, pixels}, {0}
    };
    for (int i = 0; i < 3000 && red < 8; i++) {
        usleep(2000);
        if (!atomic_exchange(&pending, false)) continue;
        if (!(mpv_render_context_update(renderer) & MPV_RENDER_UPDATE_FRAME)) continue;
        if (mpv_render_context_render(renderer, frame) < 0) break;
        const uint8_t *p = pixels[45][80];
        if (p[2] > 200 && p[1] < 40 && p[0] < 40) red++;
    }
finish:
    if (renderer) {
        mpv_render_context_set_update_callback(renderer, NULL, NULL);
        mpv_render_context_free(renderer);
    }
    mpv_terminate_destroy(player);
    printf("red=%d\n", red);
    return red == 8 ? 0 : 1;
}
