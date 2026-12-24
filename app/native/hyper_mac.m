#import <ApplicationServices/ApplicationServices.h>
#import <CoreFoundation/CoreFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOKit/hidsystem/IOLLEvent.h>
#import <pthread.h>
#import <stdatomic.h>
#import <stdbool.h>
#import <stdint.h>

// Native macOS CGEventTap Hyper Key remapper for Bloodcast.
// Remaps a chosen physical modifier key (Right Command = 54, Right Option = 61,
// Right Control = 62, Right Shift = 60, or Caps Lock = 57 via hidutil -> F18 = 79)
// into Hyper (Control + Option + Shift + Command) system-wide.

static const CGEventFlags HYPER_FLAGS =
    kCGEventFlagMaskControl |
    kCGEventFlagMaskAlternate |
    kCGEventFlagMaskShift |
    kCGEventFlagMaskCommand;

static const int64_t KEY_RCMD = 54;
static const int64_t KEY_CAPS = 57;
static const int64_t KEY_RSHIFT = 60;
static const int64_t KEY_ROPT = 61;
static const int64_t KEY_RCTRL = 62;
static const int64_t KEY_F18 = 79;

static _Atomic uint64_t g_target_code = 0;
static _Atomic bool g_hyper_down = false;
static _Atomic bool g_tap_active = false;
static _Atomic bool g_thread_started = false;
static CFMachPortRef g_tap = NULL;
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;

static uint64_t device_mask_for_keycode(int64_t kc) {
    switch (kc) {
        case KEY_RCMD: return NX_DEVICERCMDKEYMASK;
        case KEY_ROPT: return NX_DEVICERALTKEYMASK;
        case KEY_RCTRL: return NX_DEVICERCTLKEYMASK;
        case KEY_RSHIFT: return NX_DEVICERSHIFTKEYMASK;
        default: return 0;
    }
}

static CGEventRef hyper_tap_callback(
    CGEventTapProxy proxy,
    CGEventType type,
    CGEventRef event,
    void *refcon
) {
    (void)proxy;
    (void)refcon;

    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (g_tap != NULL && atomic_load(&g_target_code) != 0) {
            CGEventTapEnable(g_tap, true);
        }
        return event;
    }

    uint64_t target = atomic_load_explicit(&g_target_code, memory_order_relaxed);
    if (target == 0) {
        return event;
    }

    int64_t kc = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);

    // Caps Lock mode: hidutil remaps physical Caps Lock -> F18 (keycode 79), so we track
    // exact down/up edges without toggling the Caps Lock LED and swallow F18 itself.
    if (target == (uint64_t)KEY_CAPS && kc == KEY_F18) {
        if (type == kCGEventKeyDown) {
            atomic_store_explicit(&g_hyper_down, true, memory_order_relaxed);
            return NULL;
        }
        if (type == kCGEventKeyUp) {
            atomic_store_explicit(&g_hyper_down, false, memory_order_relaxed);
            return NULL;
        }
    }

    // Physical right-hand modifier keys (Right Cmd / Right Opt / Right Ctrl / Right Shift).
    if (type == kCGEventFlagsChanged && (uint64_t)kc == target) {
        uint64_t dev_mask = device_mask_for_keycode(kc);
        if (dev_mask != 0) {
            CGEventFlags flags = CGEventGetFlags(event);
            bool down = ((uint64_t)flags & dev_mask) != 0;
            atomic_store_explicit(&g_hyper_down, down, memory_order_relaxed);
            if (down) {
                CGEventSetFlags(event, flags | HYPER_FLAGS);
            } else {
                CGEventSetFlags(event, flags & ~HYPER_FLAGS);
            }
        }
        return event;
    }

    // While Hyper is held, stamp Ctrl+Opt+Shift+Cmd onto all key presses/releases.
    if ((type == kCGEventKeyDown || type == kCGEventKeyUp) &&
        atomic_load_explicit(&g_hyper_down, memory_order_relaxed)) {
        CGEventFlags flags = CGEventGetFlags(event);
        CGEventSetFlags(event, flags | HYPER_FLAGS);
    }

    return event;
}

static void *hyper_tap_thread(void *arg) {
    (void)arg;
    CFRunLoopSourceRef src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, g_tap, 0);
    if (!src) {
        atomic_store(&g_tap_active, false);
        atomic_store(&g_thread_started, false);
        return NULL;
    }
    CFRunLoopRef rl = CFRunLoopGetCurrent();
    CFRunLoopAddSource(rl, src, kCFRunLoopCommonModes);
    CGEventTapEnable(g_tap, true);
    atomic_store(&g_tap_active, true);
    CFRunLoopRun();
    CFRelease(src);
    return NULL;
}

static bool ensure_tap_running(void) {
    pthread_mutex_lock(&g_lock);
    if (g_tap != NULL) {
        CGEventTapEnable(g_tap, true);
        atomic_store(&g_tap_active, true);
        pthread_mutex_unlock(&g_lock);
        return true;
    }

    CGEventMask mask =
        CGEventMaskBit(kCGEventFlagsChanged) |
        CGEventMaskBit(kCGEventKeyDown) |
        CGEventMaskBit(kCGEventKeyUp);

    CFMachPortRef tap = CGEventTapCreate(
        kCGHIDEventTap,
        kCGHeadInsertEventTap,
        kCGEventTapOptionDefault,
        mask,
        hyper_tap_callback,
        NULL
    );
    if (!tap) {
        atomic_store(&g_tap_active, false);
        pthread_mutex_unlock(&g_lock);
        return false;
    }

    g_tap = tap;
    if (!atomic_exchange(&g_thread_started, true)) {
        pthread_t th;
        pthread_create(&th, NULL, hyper_tap_thread, NULL);
        pthread_detach(th);
    }
    atomic_store(&g_tap_active, true);
    pthread_mutex_unlock(&g_lock);
    return true;
}

uint64_t bloodcast_hyper_is_trusted(void) {
    return AXIsProcessTrusted() ? 1u : 0u;
}

uint64_t bloodcast_hyper_prompt_trust(void) {
    NSDictionary *opts = @{ (__bridge id)kAXTrustedCheckOptionPrompt : @YES };
    return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts) ? 1u : 0u;
}

uint64_t bloodcast_hyper_is_active(void) {
    return (atomic_load(&g_target_code) != 0 && atomic_load(&g_tap_active)) ? 1u : 0u;
}

uint64_t bloodcast_hyper_set_key(uint64_t key_code) {
    atomic_store(&g_hyper_down, false);
    atomic_store(&g_target_code, key_code);
    if (key_code == 0) {
        pthread_mutex_lock(&g_lock);
        if (g_tap != NULL) {
            CGEventTapEnable(g_tap, false);
        }
        atomic_store(&g_tap_active, false);
        pthread_mutex_unlock(&g_lock);
        return 1u;
    }
    return ensure_tap_running() ? 1u : 0u;
}
