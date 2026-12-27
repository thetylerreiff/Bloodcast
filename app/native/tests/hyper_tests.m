// Only synthetic flags, opaque device IDs and an inert worker. These tests never
// open a keyboard, read settings, request permissions or register an event tap.
#import "../hyper_mac.m"
#import <assert.h>
#import <stdio.h>

static unsigned latch_writes;
static bool latched;
static bool reject_write;

static kern_return_t fake_latch(io_connect_t connection, int selector, bool state) {
    assert(connection == 42 && selector == kIOHIDCapsLockState);
    if (reject_write) return KERN_FAILURE;
    ++latch_writes;
    latched = state;
    return KERN_SUCCESS;
}

static void test_caps(bool initially_on) {
    HyperSession session = { .target = KEY_CAPS, .initial_caps = initially_on,
        .caps_connection = 42, .caps_held = CFSetCreateMutable(NULL, 0, NULL) };
    int built_in = 1, external = 2;
    CGEventFlags original = initially_on ? kCGEventFlagMaskAlphaShift : 0;
    CGEventFlags toggled = original ^ kCGEventFlagMaskAlphaShift;
    CGEventFlags flags = original;
    latch_writes = 0;
    reject_write = false;

    // Real F18 remains available and a system latch transition cannot hold Hyper down.
    assert(transform_key(&session, kCGEventKeyDown, 79, &flags, fake_latch) == PASS_KEY);
    assert(flags == original && !session.down);
    flags = toggled;
    assert(transform_key(&session, kCGEventFlagsChanged, KEY_CAPS, &flags, fake_latch) == CONSUME_KEY);
    assert(!session.down && latch_writes == 1 && latched == initially_on);
    flags = original;
    assert(transform_key(&session, kCGEventFlagsChanged, KEY_CAPS, &flags, fake_latch) == CONSUME_KEY);
    assert(latch_writes == 1);

    // Pressing and releasing the physical key works even without a latch event.
    caps_edge(&session, &built_in, true);
    caps_edge(&session, &built_in, true);
    flags = toggled | kCGEventFlagMaskSecondaryFn;
    assert(transform_key(&session, kCGEventKeyDown, 12, &flags, fake_latch) == PASS_KEY);
    assert(flags == (HYPER_FLAGS | original | kCGEventFlagMaskSecondaryFn));
    flags = original;
    assert(transform_key(&session, kCGEventKeyUp, 12, &flags, fake_latch) == PASS_KEY);
    assert(flags == (HYPER_FLAGS | original));
    caps_edge(&session, &external, true);
    caps_edge(&session, &built_in, false);
    assert(session.down);
    keyboard_removed(&session, kIOReturnSuccess, NULL, (IOHIDDeviceRef)&external);
    flags = original;
    assert(transform_key(&session, kCGEventKeyDown, 12, &flags, fake_latch) == PASS_KEY);
    assert(!session.down && flags == original && latch_writes == 1);

    // Do not stay in Hyper mode if an input release or a lock restoration fails.
    caps_edge(&session, &built_in, true);
    caps_input(&session, kIOReturnError, NULL, NULL);
    assert(!session.down && CFSetGetCount(session.caps_held) == 0);
    reject_write = true;
    flags = toggled;
    assert(transform_key(&session, kCGEventFlagsChanged, KEY_CAPS, &flags, fake_latch) == STOP_HYPER);
    CFRelease(session.caps_held);
}

static void test_modifier(uint64_t key, CGEventFlags device) {
    HyperSession session = { .target = key };
    CGEventFlags flags = device;
    assert(transform_key(&session, kCGEventFlagsChanged, key, &flags, fake_latch) == PASS_KEY);
    assert(session.down && flags == (device | HYPER_FLAGS));
    flags = kCGEventFlagMaskControl | NX_DEVICELCTLKEYMASK;
    assert(transform_key(&session, kCGEventFlagsChanged, 59, &flags, fake_latch) == PASS_KEY);
    assert(flags == (HYPER_FLAGS | NX_DEVICELCTLKEYMASK));
    // Releasing the right-side target must not clear a left-side modifier.
    CGEventFlags left = kCGEventFlagMaskControl | NX_DEVICELCTLKEYMASK;
    flags = left;
    assert(transform_key(&session, kCGEventFlagsChanged, key, &flags, fake_latch) == PASS_KEY);
    assert(!session.down && flags == left);
}

static unsigned starts;
static void inert_source(void *info) { (void)info; }

static void *fake_worker(void *arg) {
    (void)arg;
    ++starts;
    CFRunLoopSourceContext context = { .perform = inert_source };
    CFRunLoopSourceRef source = CFRunLoopSourceCreate(NULL, 0, &context);
    g_loop = (CFRunLoopRef)CFRetain(CFRunLoopGetCurrent());
    CFRunLoopAddSource(g_loop, source, kCFRunLoopDefaultMode);
    atomic_store(&g_active, true);
    dispatch_semaphore_signal(g_ready);
    CFRunLoopRun();
    atomic_store(&g_active, false);
    CFRunLoopRemoveSource(g_loop, source, kCFRunLoopDefaultMode);
    CFRelease(source);
    return NULL;
}

static void *failed_worker(void *arg) {
    (void)arg;
    dispatch_semaphore_signal(g_ready);
    return NULL;
}

static void test_lifetime(void) {
    assert(!configure_hyper(KEY_CAPS, false, true, fake_worker));
    assert(!configure_hyper(KEY_CAPS, true, false, fake_worker));
    assert(!configure_hyper(KEY_RCMD, false, true, fake_worker));
    assert(!configure_hyper(79, true, true, fake_worker));
    assert(!starts && !bloodcast_hyper_is_active());
    assert(!configure_hyper(KEY_CAPS, true, true, failed_worker));
    assert(!g_target && !g_ready && !g_loop);
    assert(configure_hyper(KEY_RCMD, true, false, fake_worker));
    assert(configure_hyper(KEY_RCMD, true, false, fake_worker));
    assert(starts == 1 && bloodcast_hyper_is_active());
    assert(configure_hyper(KEY_CAPS, true, true, fake_worker));
    assert(starts == 2 && bloodcast_hyper_is_active());
    assert(!configure_hyper(KEY_CAPS, true, false, fake_worker));
    assert(!bloodcast_hyper_is_active() && !g_target && !g_ready && !g_loop);
    assert(configure_hyper(KEY_RSHIFT, true, false, fake_worker));
    assert(configure_hyper(0, false, false, fake_worker));
    assert(!bloodcast_hyper_is_active() && !g_target && !g_ready && !g_loop);
}

int main(void) {
    @autoreleasepool {
        test_caps(false);
        test_caps(true);
        test_modifier(KEY_RCMD, NX_DEVICERCMDKEYMASK);
        test_modifier(KEY_ROPT, NX_DEVICERALTKEYMASK);
        test_modifier(KEY_RCTRL, NX_DEVICERCTLKEYMASK);
        test_modifier(KEY_RSHIFT, NX_DEVICERSHIFTKEYMASK);
        test_lifetime();
        puts("Bloodcast Hyper Key tests passed");
    }
    return 0;
}
