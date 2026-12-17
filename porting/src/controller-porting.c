//
//  controller-porting.c
//  scrcpy-mobile
//
//  Created by Ethan on 2022/6/2.
//

// include time
#include <sys/time.h>

#define sc_controller_push_msg(...)     sc_controller_push_msg_hijack(__VA_ARGS__)

#include "controller.c"

#undef sc_controller_push_msg

#define MAX(a, b) ((a) > (b) ? (a) : (b))
#define MIN(a, b) ((a) < (b) ? (a) : (b))

// Defined in screen-porting.m
#import "screen.h"
struct sc_screen *
sc_screen_current_screen(struct sc_screen *screen);

// Fix negative point values and larger than screen size
bool sc_controller_push_msg(struct sc_controller *controller,
                            const struct sc_control_msg *msg) {
    if (!controller || !msg) {
        return false;
    }

    if (msg->type == SC_CONTROL_MSG_TYPE_INJECT_TOUCH_EVENT) {
        struct sc_control_msg clamped = *msg;

        // x/y is negative
        clamped.inject_touch_event.position.point.x = MAX(clamped.inject_touch_event.position.point.x, 0);
        clamped.inject_touch_event.position.point.y = MAX(clamped.inject_touch_event.position.point.y, 0);

        // x/y exceed max frame size (guard against NULL/uninitialized frame before first video frame)
        struct sc_screen *screen = sc_screen_current_screen(NULL);
        if (screen != NULL && screen->frame != NULL &&
            screen->frame->width > 0 && screen->frame->height > 0) {
            clamped.inject_touch_event.position.point.x =
                MIN(clamped.inject_touch_event.position.point.x, screen->frame->width);
            clamped.inject_touch_event.position.point.y =
                MIN(clamped.inject_touch_event.position.point.y, screen->frame->height);
        }

        return sc_controller_push_msg_hijack(controller, &clamped);
    }

    return sc_controller_push_msg_hijack(controller, msg);
}
