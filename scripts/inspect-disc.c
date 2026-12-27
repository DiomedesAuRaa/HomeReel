/* Independent navigation smoke harness using VideoLAN libbluray.
 * This exercises the compiled disc, not the app's menu graph.
 * Usage: inspect-disc DISC_OR_ISO [down|up|left|right|enter|menu|hold|next|previous|drain ...]
 */
#include <libbluray/bluray.h>
#include <libbluray/keys.h>
#include <libbluray/overlay.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct { int draws; int menus; int errors; int in_menu; } State;

static void overlay(void *handle, const BD_OVERLAY *event) {
    State *state = handle;
    if (event && event->plane == BD_OVERLAY_IG && event->cmd == BD_OVERLAY_DRAW) {
        state->draws++;
        printf("OVERLAY draw %d %u,%u %ux%u\n", state->draws,
               event->x, event->y, event->w, event->h);
    }
}

static const char *event_name(unsigned event) {
    switch (event) {
        case BD_EVENT_ERROR: return "ERROR";
        case BD_EVENT_READ_ERROR: return "READ_ERROR";
        case BD_EVENT_ENCRYPTED: return "ENCRYPTED";
        case BD_EVENT_TITLE: return "TITLE";
        case BD_EVENT_PLAYLIST: return "PLAYLIST";
        case BD_EVENT_PLAYITEM: return "PLAYITEM";
        case BD_EVENT_CHAPTER: return "CHAPTER";
        case BD_EVENT_END_OF_TITLE: return "END_OF_TITLE";
        case BD_EVENT_MENU: return "MENU";
        case BD_EVENT_STILL_TIME: return "STILL_TIME";
        case BD_EVENT_SEEK: return "SEEK";
        default: return NULL;
    }
}

static void pump(BLURAY *bd, State *state, int hold_playback) {
    unsigned char buffer[6144 * 32];
    unsigned long long bytes = 0;
    int idle = 0;
    for (int n = 0; n < 20000; n++) {
        BD_EVENT event = {0};
        int result = bd_read_ext(bd, buffer, sizeof(buffer), &event);
        if (result < 0) { state->errors++; fprintf(stderr, "Disc read failed\n"); break; }
        if (result > 0) bytes += (unsigned)result;
        const char *name = event_name(event.event);
        if (name) printf("EVENT %s %u time=%llu\n", name, event.param,
                         (unsigned long long)bd_tell_time(bd));
        if (event.event == BD_EVENT_MENU) {
            state->in_menu = event.param != 0;
            if (event.param) state->menus++;
        }
        if (event.event == BD_EVENT_ERROR || event.event == BD_EVENT_READ_ERROR ||
            event.event == BD_EVENT_ENCRYPTED) { state->errors++; break; }
        /* Stop once buttons are ready. Music menus never enter an infinite
         * still, so draining their clips would loop thousands of times and
         * send the next key at an arbitrary, potentially inactive boundary. */
        if (event.event == BD_EVENT_MENU && event.param) break;
        if (hold_playback && event.event == BD_EVENT_MENU && !event.param) break;
        if (event.event == BD_EVENT_STILL_TIME || event.event == BD_EVENT_IDLE) break;
        if (result == 0 && event.event == BD_EVENT_NONE) {
            if (++idle > 8) break;
        } else idle = 0;
    }
    printf("READ bytes=%llu\n", bytes);
}

int main(int argc, char **argv) {
    if (argc < 2) { fprintf(stderr, "Usage: inspect-disc DISC_OR_ISO [keys...]\n"); return 2; }
    BLURAY *bd = bd_open(argv[1], NULL);
    if (!bd) { fprintf(stderr, "Could not open disc\n"); return 1; }
    const BLURAY_DISC_INFO *disc = bd_get_disc_info(bd);
    if (!disc || !disc->bluray_detected) {
        fprintf(stderr, "Not recognized as Blu-ray\n"); bd_close(bd); return 1;
    }
    printf("DISC titles=%u hdmv=%u bdj=%u first_play=%d top_menu=%d\n",
           disc->num_titles, disc->num_hdmv_titles, disc->num_bdj_titles,
           disc->first_play_supported, disc->top_menu_supported);
    unsigned titles = bd_get_titles(bd, TITLES_ALL, 0);
    for (unsigned i = 0; i < titles; i++) {
        BLURAY_TITLE_INFO *info = bd_get_title_info(bd, i, 0);
        if (!info) { fprintf(stderr, "Cannot parse title %u\n", i); bd_close(bd); return 1; }
        printf("PLAYLIST %05u clips=%u chapters=%u duration=%.3f\n",
               info->playlist, info->clip_count, info->chapter_count, info->duration / 90000.0);
        for (unsigned c = 0; c < info->chapter_count; c++)
            printf("  CHAPTER %u at=%.3f\n", c + 1, info->chapters[c].start / 90000.0);
        bd_free_title_info(info);
    }
    State state = {0};
    bd_register_overlay_proc(bd, &state, overlay);
    if (!bd_play(bd)) { fprintf(stderr, "First play failed\n"); bd_close(bd); return 1; }
    pump(bd, &state, 0);
    int hold_playback = 0;
    for (int i = 2; i < argc; i++) {
        if (!strcmp(argv[i], "hold")) {
            hold_playback = 1;
            printf("MODE hold playback\n");
            continue;
        }
        if (!strcmp(argv[i], "next") || !strcmp(argv[i], "previous")) {
            /* libbluray exposes chapter seeks, not remote transport key codes.
             * This tests playlist marks and seeking, not physical remote policy. */
            unsigned current = bd_get_current_chapter(bd);
            unsigned target = !strcmp(argv[i], "next") ? current + 1 : (current ? current - 1 : 0);
            int64_t result = bd_seek_chapter(bd, target);
            printf("CHAPTER_SEEK %s from=%u to=%u result=%lld time=%llu\n", argv[i], current, target,
                   (long long)result, (unsigned long long)bd_tell_time(bd));
            if (result < 0) state.errors++;
            continue;
        }
        int key = -1;
        if (!strcmp(argv[i], "down")) key = BD_VK_DOWN;
        else if (!strcmp(argv[i], "up")) key = BD_VK_UP;
        else if (!strcmp(argv[i], "left")) key = BD_VK_LEFT;
        else if (!strcmp(argv[i], "right")) key = BD_VK_RIGHT;
        else if (!strcmp(argv[i], "enter")) key = BD_VK_ENTER;
        else if (!strcmp(argv[i], "menu")) key = BD_VK_ROOT_MENU;
        else if (strcmp(argv[i], "drain")) {
            fprintf(stderr, "Unknown key: %s\n", argv[i]); bd_close(bd); return 2;
        }
        int changed = key < 0 ? 0 : bd_user_input(bd, -1, key);
        printf("KEY %s changed=%d\n", argv[i], changed);
        if (key >= 0 && changed < 0) state.errors++;
        /* Arrow navigation is applied synchronously by the IG controller.
         * Do not fast-forward a musical menu between remote key presses. */
        if (!(state.in_menu && (key == BD_VK_UP || key == BD_VK_DOWN ||
                                key == BD_VK_LEFT || key == BD_VK_RIGHT))) {
            pump(bd, &state, hold_playback && key != BD_VK_ROOT_MENU);
        }
    }
    printf("RESULT overlays=%d menus=%d errors=%d\n", state.draws, state.menus, state.errors);
    bd_close(bd);
    return state.errors || state.draws == 0 || state.menus == 0 ? 1 : 0;
}
