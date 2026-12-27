#import <ApplicationServices/ApplicationServices.h>
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/hid/IOHIDLib.h>
#import <IOKit/hidsystem/IOHIDLib.h>
#import <IOKit/hidsystem/IOHIDParameter.h>
#import <IOKit/hidsystem/IOLLEvent.h>
#import <pthread.h>
#import <stdatomic.h>

// Both the event tap and the optional Caps Lock monitor live on one worker
// run loop. They never install, replace, or clear a system key mapping.
static const CGEventFlags HYPER_FLAGS = kCGEventFlagMaskControl |
    kCGEventFlagMaskAlternate | kCGEventFlagMaskShift | kCGEventFlagMaskCommand;

enum { KEY_RCMD = 54, KEY_CAPS = 57, KEY_RSHIFT = 60, KEY_ROPT = 61, KEY_RCTRL = 62 };

typedef struct {
    uint64_t target;
    bool down;
    bool initial_caps;
    CFMutableSetRef caps_held;
    IOHIDManagerRef caps_monitor;
    io_connect_t caps_connection;
    CFMachPortRef tap;
} HyperSession;

static pthread_t g_thread;
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static dispatch_semaphore_t g_ready;
static CFRunLoopRef g_loop;
static uint64_t g_target;
static atomic_bool g_active;

static CGEventFlags device_mask_for_keycode(uint64_t kc) {
    switch (kc) {
        case KEY_RCMD: return NX_DEVICERCMDKEYMASK;
        case KEY_ROPT: return NX_DEVICERALTKEYMASK;
        case KEY_RCTRL: return NX_DEVICERCTLKEYMASK;
        case KEY_RSHIFT: return NX_DEVICERSHIFTKEYMASK;
        default: return 0;
    }
}

static bool can_start_hyper(uint64_t target, bool trusted, bool input_trusted) {
    return trusted && (target == KEY_CAPS ? input_trusted : device_mask_for_keycode(target) != 0);
}

// Quartz reports the Caps Lock latch, not the physical release. Track the
// physical key separately, including overlapping keyboards and unplug events.
static void caps_edge(HyperSession *session, const void *device, bool pressed) {
    if (!device) return;
    if (pressed) CFSetAddValue(session->caps_held, device);
    else CFSetRemoveValue(session->caps_held, device);
    session->down = CFSetGetCount(session->caps_held) != 0;
}

static void clear_pressed_keys(HyperSession *session) {
    session->down = false;
    if (session->caps_held) CFSetRemoveAllValues(session->caps_held);
}

static void caps_input(void *context, IOReturn result, void *sender, IOHIDValueRef value) {
    (void)sender;
    if (result != kIOReturnSuccess || !value) {
        clear_pressed_keys(context);
        return;
    }
    IOHIDElementRef element = IOHIDValueGetElement(value);
    if (IOHIDElementGetUsagePage(element) != kHIDPage_KeyboardOrKeypad ||
        IOHIDElementGetUsage(element) != kHIDUsage_KeyboardCapsLock) return;
    caps_edge(context, IOHIDElementGetDevice(element), IOHIDValueGetIntegerValue(value) != 0);
}

static void keyboard_removed(void *context, IOReturn result, void *sender, IOHIDDeviceRef device) {
    (void)result;
    (void)sender;
    caps_edge(context, device, false);
}

static bool open_caps_monitor(HyperSession *session) {
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass));
    if (!service) return false;
    kern_return_t status = IOServiceOpen(service, mach_task_self(), kIOHIDParamConnectType,
                                         &session->caps_connection);
    IOObjectRelease(service);
    if (status != KERN_SUCCESS ||
        IOHIDGetModifierLockState(session->caps_connection, kIOHIDCapsLockState,
                                  &session->initial_caps) != KERN_SUCCESS) return false;

    session->caps_held = CFSetCreateMutable(NULL, 0, NULL);
    if (!session->caps_held) return false;
    IOHIDManagerRef monitor = IOHIDManagerCreate(NULL, kIOHIDManagerOptionNone);
    if (!monitor) return false;
    // Shared, non-exclusive keyboard access. Only physical Caps Lock values
    // are delivered to the listener, regardless of what else is being typed.
    NSDictionary *keyboard = @{
        @kIOHIDDeviceUsagePageKey: @(kHIDPage_GenericDesktop),
        @kIOHIDDeviceUsageKey: @(kHIDUsage_GD_Keyboard),
    };
    NSDictionary *caps = @{
        @kIOHIDElementUsagePageKey: @(kHIDPage_KeyboardOrKeypad),
        @kIOHIDElementUsageKey: @(kHIDUsage_KeyboardCapsLock),
    };
    IOHIDManagerSetDeviceMatching(monitor, (__bridge CFDictionaryRef)keyboard);
    IOHIDManagerSetInputValueMatching(monitor, (__bridge CFDictionaryRef)caps);
    IOHIDManagerRegisterInputValueCallback(monitor, caps_input, session);
    IOHIDManagerRegisterDeviceRemovalCallback(monitor, keyboard_removed, session);
    if (IOHIDManagerOpen(monitor, kIOHIDOptionsTypeNone) != kIOReturnSuccess) {
        CFRelease(monitor);
        return false;
    }
    IOHIDManagerScheduleWithRunLoop(monitor, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
    session->caps_monitor = monitor;
    return true;
}

static void close_caps_monitor(HyperSession *session) {
    if (session->caps_monitor) {
        IOHIDManagerUnscheduleFromRunLoop(session->caps_monitor, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
        IOHIDManagerClose(session->caps_monitor, kIOHIDOptionsTypeNone);
        CFRelease(session->caps_monitor);
    }
    if (session->caps_held) CFRelease(session->caps_held);
    if (session->caps_connection) IOServiceClose(session->caps_connection);
}

typedef kern_return_t (*SetCapsLatch)(io_connect_t, int, bool);
typedef enum { PASS_KEY, CONSUME_KEY, STOP_HYPER } KeyDecision;

static KeyDecision transform_key(HyperSession *session, CGEventType type, uint64_t key,
                                 CGEventFlags *flags, SetCapsLatch set_latch) {
    if (session->target == KEY_CAPS) {
        if (key == KEY_CAPS) {
            // The driver can toggle the latch before the tap sees the event. Only
            // counter that transition, preserving an intentionally enabled lock.
            if (type == kCGEventFlagsChanged &&
                ((*flags & kCGEventFlagMaskAlphaShift) != 0) != session->initial_caps &&
                set_latch(session->caps_connection, kIOHIDCapsLockState, session->initial_caps) != KERN_SUCCESS) {
                return STOP_HYPER;
            }
            return CONSUME_KEY;
        }
        if (session->initial_caps) *flags |= kCGEventFlagMaskAlphaShift;
        else *flags &= ~kCGEventFlagMaskAlphaShift;
    } else if (type == kCGEventFlagsChanged && key == session->target) {
        session->down = (*flags & device_mask_for_keycode(key)) != 0;
    }
    // The incoming release already reflects any real modifiers still held.
    if (session->down) *flags |= HYPER_FLAGS;
    return PASS_KEY;
}

static CGEventRef hyper_tap_callback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *context) {
    (void)proxy;
    HyperSession *session = context;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        clear_pressed_keys(session);
        CGEventTapEnable(session->tap, true);
        if (!CGEventTapIsEnabled(session->tap)) CFRunLoopStop(CFRunLoopGetCurrent());
        return event;
    }
    uint64_t key = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
    CGEventFlags incoming = CGEventGetFlags(event);
    CGEventFlags flags = incoming;
    switch (transform_key(session, type, key, &flags, IOHIDSetModifierLockState)) {
        case CONSUME_KEY: return NULL;
        case STOP_HYPER: CFRunLoopStop(CFRunLoopGetCurrent()); break;
        case PASS_KEY: if (flags != incoming) CGEventSetFlags(event, flags); break;
    }
    return event;
}

static void *hyper_tap_thread(void *arg) {
    (void)arg;
    @autoreleasepool {
        HyperSession session = { .target = g_target };
        CFRunLoopSourceRef source = NULL;
        if (session.target != KEY_CAPS || open_caps_monitor(&session)) {
            CGEventMask mask = CGEventMaskBit(kCGEventFlagsChanged) |
                CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp);
            // Session taps work without root privileges. The raw Caps Lock
            // edges already come from the separately filtered HID listener.
            session.tap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap,
                kCGEventTapOptionDefault, mask, hyper_tap_callback, &session);
            if (session.tap) source = CFMachPortCreateRunLoopSource(NULL, session.tap, 0);
        }
        if (source) {
            g_loop = (CFRunLoopRef)CFRetain(CFRunLoopGetCurrent());
            CFRunLoopAddSource(g_loop, source, kCFRunLoopDefaultMode);
            CGEventTapEnable(session.tap, true);
            atomic_store(&g_active, CGEventTapIsEnabled(session.tap));
        }
        dispatch_semaphore_signal(g_ready);
        if (atomic_load(&g_active)) CFRunLoopRun();
        atomic_store(&g_active, false);
        if (source) {
            CFRunLoopRemoveSource(g_loop, source, kCFRunLoopDefaultMode);
            CFRelease(source);
        }
        if (session.tap) {
            CFMachPortInvalidate(session.tap);
            CFRelease(session.tap);
        }
        close_caps_monitor(&session);
    }
    return NULL;
}

uint64_t bloodcast_hyper_is_trusted(void) {
    return AXIsProcessTrusted() ? 1u : 0u;
}

uint64_t bloodcast_hyper_input_trusted(void) {
    return IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted;
}

uint64_t bloodcast_hyper_prompt_trust(void) {
    NSDictionary *opts = @{ (__bridge id)kAXTrustedCheckOptionPrompt : @YES };
    return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts) ? 1u : 0u;
}

uint64_t bloodcast_hyper_is_active(void) {
    return atomic_load(&g_active);
}

static void stop_hyper_thread(void) {
    if (!g_target) return;
    if (g_loop && atomic_load(&g_active)) {
        // Queue the stop even if the thread just signaled readiness and has
        // not entered CFRunLoopRun yet.
        CFRunLoopPerformBlock(g_loop, kCFRunLoopDefaultMode, ^{ CFRunLoopStop(CFRunLoopGetCurrent()); });
        CFRunLoopWakeUp(g_loop);
    }
    pthread_join(g_thread, NULL);
    g_ready = nil;
    if (g_loop) CFRelease(g_loop);
    g_loop = NULL;
    g_target = 0;
}

static bool configure_hyper(uint64_t key_code, bool trusted, bool input_trusted, void *(*worker)(void *)) {
    pthread_mutex_lock(&g_lock);
    bool permitted = can_start_hyper(key_code, trusted, input_trusted);
    if (!permitted || key_code != g_target || !atomic_load(&g_active)) {
        stop_hyper_thread();
        if (permitted) {
            g_ready = dispatch_semaphore_create(0);
            g_target = key_code;
            if (pthread_create(&g_thread, NULL, worker, NULL) == 0) {
                dispatch_semaphore_wait(g_ready, DISPATCH_TIME_FOREVER);
                if (!atomic_load(&g_active)) stop_hyper_thread();
            } else {
                g_target = 0;
                g_ready = nil;
            }
        }
    }
    bool success = key_code == 0 || atomic_load(&g_active);
    pthread_mutex_unlock(&g_lock);
    return success;
}

uint64_t bloodcast_hyper_set_key(uint64_t key_code) {
    return configure_hyper(key_code, key_code && bloodcast_hyper_is_trusted(),
                           key_code == KEY_CAPS && bloodcast_hyper_input_trusted(), hyper_tap_thread);
}
