#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <Security/Security.h>
#import <ServiceManagement/ServiceManagement.h>
#import <errno.h>
#import <fcntl.h>
#import <pthread.h>
#import <stdatomic.h>
#import <stdbool.h>
#import <stdint.h>
#import <stdlib.h>
#import <string.h>
#import <sys/file.h>
#import <unistd.h>

// Native macOS production host integration for Bloodcast:
// 1. Single-instance guard (flock + NSDistributedNotificationCenter + kAEReopenApplication)
// 2. Native menu bar NSStatusItem (Retina template droplet + live menu)
// 3. Zero-CPU pipe wakeup fd for ui.app.Shell.fd
// 4. Launch at Login via SMAppService.mainAppService
// 5. Encrypted AI API key storage via Security.framework Keychain (SecItem*)

enum {
    BC_ACTION_NONE         = 0,
    BC_ACTION_SUMMON       = 1,
    BC_ACTION_SETTINGS     = 2,
    BC_ACTION_TOGGLE_LOGIN = 3,
    BC_ACTION_QUIT         = 4,
    BC_ACTION_PASTE_MISSED = 5,
    BC_ACTION_APPS_CHANGED = 9,
    BC_ACTION_OPEN_FAILED  = 33,
};

#define BC_QUEUE_CAP 32

static pthread_mutex_t g_queue_lock = PTHREAD_MUTEX_INITIALIZER;
static uint64_t g_queue[BC_QUEUE_CAP];
static uint32_t g_q_head = 0;
static uint32_t g_q_tail = 0;
static bool g_apps_changed; // Coalesce scans without losing an install to a full wake queue.
static int g_wake_pipe[2] = { -1, -1 };
static int g_lock_fd = -1;
static atomic_bool g_quit_requested = false;

@class BloodcastMenuTarget;
static NSStatusItem *g_status_item = nil;
static NSMenuItem *g_hyper_item = nil;
static NSMenuItem *g_login_item = nil;
static NSString *g_hyper_label = @"Hyper Key: Off";
static uint64_t g_login_status = 0;
static BloodcastMenuTarget *g_menu_target = nil;
static id g_dock_observer = nil;
static id g_dist_observer = nil;
static id g_reopen_target = nil;

static void ensure_wake_pipe(void) {
    pthread_mutex_lock(&g_queue_lock);
    if (g_wake_pipe[0] < 0) {
        if (pipe(g_wake_pipe) == 0) {
            for (int i = 0; i < 2; i++) {
                int fl = fcntl(g_wake_pipe[i], F_GETFL, 0);
                if (fl >= 0) {
                    (void)fcntl(g_wake_pipe[i], F_SETFL, fl | O_NONBLOCK);
                }
                (void)fcntl(g_wake_pipe[i], F_SETFD, FD_CLOEXEC);
            }
        }
    }
    pthread_mutex_unlock(&g_queue_lock);
}

static void enqueue_action(uint64_t action) {
    ensure_wake_pipe();
    pthread_mutex_lock(&g_queue_lock);
    uint32_t next_tail = (g_q_tail + 1u) % BC_QUEUE_CAP;
    if (action == BC_ACTION_APPS_CHANGED) {
        g_apps_changed = true;
    } else if (next_tail != g_q_head) {
        g_queue[g_q_tail] = action;
        g_q_tail = next_tail;
    }
    int wfd = g_wake_pipe[1];
    pthread_mutex_unlock(&g_queue_lock);

    if (wfd >= 0) {
        uint8_t byte = 1;
        (void)write(wfd, &byte, 1);
    }
}

void bloodcast_mac_apps_changed(void) {
    enqueue_action(BC_ACTION_APPS_CHANGED);
}

void bloodcast_mac_editor_signal(uint64_t action) {
    enqueue_action(action);
}

void bloodcast_mac_window_signal(void) {
    enqueue_action(32);
}

void bloodcast_mac_access_signal(uint64_t action) {
    enqueue_action(action);
}

void bloodcast_mac_job_signal(uint64_t slot) {
    enqueue_action(20 + slot);
}

static NSString *current_bundle_id(void) {
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
    if (bid == nil || [bid length] == 0) {
        return @"co.thetylerreiff.Bloodcast.cli";
    }
    return bid;
}

static uint64_t query_login_status_raw(void) {
    if (@available(macOS 13.0, *)) {
        SMAppServiceStatus st = [[SMAppService mainAppService] status];
        if (st == SMAppServiceStatusEnabled) {
            return 1u;
        }
        if (st == SMAppServiceStatusRequiresApproval) {
            return 2u;
        }
    }
    return 0u;
}

static void sync_login_menu_item_on_main(uint64_t st) {
    g_login_status = st;
    if (g_login_item == nil) {
        return;
    }
    if (st == 1u) {
        g_login_item.state = NSControlStateValueOn;
        g_login_item.title = @"Launch at Login";
    } else if (st == 2u) {
        g_login_item.state = NSControlStateValueMixed;
        g_login_item.title = @"Launch at Login (Approval Required)";
    } else {
        g_login_item.state = NSControlStateValueOff;
        g_login_item.title = @"Launch at Login";
    }
}

// Draw a crisp 18x18pt template droplet silhouette for the macOS menu bar.
static NSImage *make_droplet_template_image(void) {
    NSSize sz = NSMakeSize(18.0, 18.0);
    NSImage *img = [NSImage imageWithSize:sz flipped:NO drawingHandler:^BOOL(NSRect dstRect) {
        (void)dstRect;
        NSBezierPath *drop = [NSBezierPath bezierPath];
        // Teardrop apex at top-center (9, 16.5), full rounded bulb at bottom
        [drop moveToPoint:NSMakePoint(9.0, 16.5)];
        [drop curveToPoint:NSMakePoint(14.5, 6.8)
             controlPoint1:NSMakePoint(11.4, 13.2)
             controlPoint2:NSMakePoint(14.5, 10.2)];
        [drop curveToPoint:NSMakePoint(9.0, 1.5)
             controlPoint1:NSMakePoint(14.5, 3.8)
             controlPoint2:NSMakePoint(12.1, 1.5)];
        [drop curveToPoint:NSMakePoint(3.5, 6.8)
             controlPoint1:NSMakePoint(5.9, 1.5)
             controlPoint2:NSMakePoint(3.5, 3.8)];
        [drop curveToPoint:NSMakePoint(9.0, 16.5)
             controlPoint1:NSMakePoint(3.5, 10.2)
             controlPoint2:NSMakePoint(6.6, 13.2)];
        [drop closePath];

        [[NSColor blackColor] setFill];
        [drop fill];

        // Subtle inner ">" cutout using Clear blend so it reads cleanly on any menu bar
        NSGraphicsContext *gc = [NSGraphicsContext currentContext];
        [gc saveGraphicsState];
        [gc setCompositingOperation:NSCompositingOperationClear];
        NSBezierPath *chev = [NSBezierPath bezierPath];
        [chev moveToPoint:NSMakePoint(6.9, 9.2)];
        [chev lineToPoint:NSMakePoint(10.0, 7.1)];
        [chev lineToPoint:NSMakePoint(6.9, 5.0)];
        [chev setLineWidth:1.6];
        [chev setLineCapStyle:NSLineCapStyleRound];
        [chev setLineJoinStyle:NSLineJoinStyleRound];
        [[NSColor blackColor] setStroke];
        [chev stroke];
        [gc restoreGraphicsState];
        return YES;
    }];
    [img setTemplate:YES];
    return img;
}

// ui.app currently routes both app-level EV_QUIT and window closure to on_close.
// Keep Quit distinct so closing a window can still leave the launcher running.
static void request_quit(void) {
    if (!atomic_exchange(&g_quit_requested, true)) {
        // The pipe wakes an idle runner. The flag also survives a full action queue.
        enqueue_action(BC_ACTION_QUIT);
    }
}

uint64_t bloodcast_mac_quit_requested(void) {
    return atomic_load(&g_quit_requested);
}

@interface BloodcastMenuTarget : NSObject <NSApplicationDelegate>
@property (nonatomic, strong) id<NSApplicationDelegate> shellDelegate;
- (void)onOpenPalette:(id)sender;
- (void)onOpenSettings:(id)sender;
- (void)onToggleLogin:(id)sender;
- (void)onQuit:(id)sender;
- (void)handleReopenEvent:(NSAppleEventDescriptor *)event withReplyEvent:(NSAppleEventDescriptor *)reply;
@end

@implementation BloodcastMenuTarget
- (BOOL)respondsToSelector:(SEL)selector {
    return [super respondsToSelector:selector] || [self.shellDelegate respondsToSelector:selector];
}
- (id)forwardingTargetForSelector:(SEL)selector {
    if ([self.shellDelegate respondsToSelector:selector]) return self.shellDelegate;
    return [super forwardingTargetForSelector:selector];
}
- (BOOL)applicationShouldHandleReopen:(NSApplication *)app hasVisibleWindows:(BOOL)visible {
    // The shell emits EV_REOPEN, which ui.app currently drops. Keep Finder and
    // Spotlight useful even with both icons off or an unavailable shortcut.
    if ([self.shellDelegate respondsToSelector:_cmd] &&
        ![self.shellDelegate applicationShouldHandleReopen:app hasVisibleWindows:visible]) {
        return NO;
    }
    enqueue_action(BC_ACTION_SUMMON);
    return YES;
}
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    (void)sender;
    request_quit();
    // Blood owns the event loop and must release its windows and Hyper Key before exiting.
    // NSTerminateLater would block it inside AppKit's nested termination loop.
    return NSTerminateCancel;
}
- (void)onOpenPalette:(id)sender {
    (void)sender;
    enqueue_action(BC_ACTION_SUMMON);
}
- (void)onOpenSettings:(id)sender {
    (void)sender;
    enqueue_action(BC_ACTION_SETTINGS);
}
- (void)onToggleLogin:(id)sender {
    (void)sender;
    enqueue_action(BC_ACTION_TOGGLE_LOGIN);
}
- (void)onQuit:(id)sender {
    (void)sender;
    request_quit();
}
- (void)handleReopenEvent:(NSAppleEventDescriptor *)event withReplyEvent:(NSAppleEventDescriptor *)reply {
    (void)event;
    (void)reply;
    enqueue_action(BC_ACTION_SUMMON);
}
@end

// --- 1. Single-instance guard + reopen notification ---

uint64_t bloodcast_mac_single_instance_check(void) {
    const char *allow_multi = getenv("BLOODCAST_ALLOW_MULTI");
    if (allow_multi != NULL && strcmp(allow_multi, "1") == 0) {
        return 0u;
    }

    @autoreleasepool {
        ensure_wake_pipe();
        NSString *bid = current_bundle_id();
        NSString *lockName = [NSString stringWithFormat:@"bloodcast-%@.lock", bid];
        NSString *lockPath = [NSTemporaryDirectory() stringByAppendingPathComponent:lockName];
        NSString *notifName = [NSString stringWithFormat:@"%@.summon", bid];

        // 1. Check NSRunningApplication first so even an older bundle without our lockfile is detected
        NSString *realBid = [[NSBundle mainBundle] bundleIdentifier];
        if (realBid != nil && [realBid length] > 0) {
            pid_t myPid = getpid();
            NSArray<NSRunningApplication *> *apps =
                [NSRunningApplication runningApplicationsWithBundleIdentifier:realBid];
            for (NSRunningApplication *app in apps) {
                if (app.processIdentifier != myPid && !app.terminated) {
                    [[NSDistributedNotificationCenter defaultCenter]
                        postNotificationName:notifName
                                      object:nil
                                    userInfo:nil
                          deliverImmediately:YES];
                    [app activateWithOptions:NSApplicationActivateAllWindows];
                    return 1u;
                }
            }
        }

        // 2. Non-blocking flock prevents races and covers unbundled CLI runs
        int fd = open([lockPath UTF8String], O_CREAT | O_RDWR | O_CLOEXEC, 0600);
        if (fd >= 0) {
            if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
                if (errno == EWOULDBLOCK) {
                    close(fd);
                    [[NSDistributedNotificationCenter defaultCenter]
                        postNotificationName:notifName
                                      object:nil
                                    userInfo:nil
                          deliverImmediately:YES];
                    return 1u;
                }
                close(fd);
            } else {
                g_lock_fd = fd;
            }
        }

        // Listen for second-instance summon broadcasts
        if (g_dist_observer == nil) {
            g_dist_observer = [[NSDistributedNotificationCenter defaultCenter]
                addObserverForName:notifName
                            object:nil
                             queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification *note) {
                            (void)note;
                            enqueue_action(BC_ACTION_SUMMON);
                        }];
        }

        // Also handle macOS Finder/Spotlight reopen AppleEvent (kAEReopenApplication)
        if (g_reopen_target == nil) {
            BloodcastMenuTarget *target = [[BloodcastMenuTarget alloc] init];
            g_reopen_target = target;
            [[NSAppleEventManager sharedAppleEventManager]
                setEventHandler:target
                    andSelector:@selector(handleReopenEvent:withReplyEvent:)
                  forEventClass:kCoreEventClass
                     andEventID:kAEReopenApplication];
        }
    }
    return 0u;
}

// --- 2. Zero-CPU wakeup pipe + action queue ---

int32_t bloodcast_mac_wake_fd(void) {
    ensure_wake_pipe();
    return (int32_t)g_wake_pipe[0];
}

uint64_t bloodcast_mac_poll_action(void) {
    ensure_wake_pipe();
    // Drain wakeup bytes non-blockingly
    if (g_wake_pipe[0] >= 0) {
        uint8_t sink[64];
        while (read(g_wake_pipe[0], sink, sizeof(sink)) > 0) {}
    }

    uint64_t act = BC_ACTION_NONE;
    pthread_mutex_lock(&g_queue_lock);
    if (g_q_head != g_q_tail) {
        act = g_queue[g_q_head];
        g_q_head = (g_q_head + 1u) % BC_QUEUE_CAP;
    } else if (g_apps_changed) {
        g_apps_changed = false;
        act = BC_ACTION_APPS_CHANGED;
    }
    pthread_mutex_unlock(&g_queue_lock);
    return act;
}

// --- 3. Application menu, Dock and optional menu bar status item ---

// Blood sets Regular just before finishLaunching. Apply the saved accessory policy
// before AppKit presents the first launcher window, even for an LSUIElement bundle.
uint64_t bloodcast_mac_prepare_dock(uint64_t dock) {
    @autoreleasepool {
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        if (g_dock_observer) {
            [center removeObserver:g_dock_observer];
            g_dock_observer = nil;
        }
        if (!dock) {
            g_dock_observer = [center addObserverForName:NSApplicationWillFinishLaunchingNotification
                object:nil queue:nil usingBlock:^(NSNotification *note) {
                    [NSNotificationCenter.defaultCenter removeObserver:g_dock_observer];
                    g_dock_observer = nil;
                    NSApplication *app = note.object;
                    if (app.activationPolicy == NSApplicationActivationPolicyRegular) {
                        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
                    }
                }];
        }
        return 1u;
    }
}

static void install_app_menu(NSApplication *app) {
    if (!g_menu_target) g_menu_target = [BloodcastMenuTarget new];
    if (app.delegate != g_menu_target) {
        g_menu_target.shellDelegate = app.delegate;
        app.delegate = g_menu_target;
    }
    // Keep Settings available from native text views and every sibling window.
    NSMenu *applicationMenu = app.mainMenu.itemArray.firstObject.submenu;
    if (applicationMenu && [applicationMenu indexOfItemWithTarget:g_menu_target
        andAction:@selector(onOpenSettings:)] == -1) {
        NSMenuItem *settings = [applicationMenu insertItemWithTitle:@"Settings…"
            action:@selector(onOpenSettings:) keyEquivalent:@"," atIndex:0];
        settings.target = g_menu_target;
        [applicationMenu insertItem:NSMenuItem.separatorItem atIndex:1];
    }
    // The native shell handles menu equivalents before Blood receives key events.
    // Match the actual Quit selector even if the user remapped its key equivalent.
    SEL shellQuit = NSSelectorFromString(@"cmdQuit:");
    for (NSMenuItem *top in app.mainMenu.itemArray) {
        for (NSMenuItem *item in top.submenu.itemArray) {
            if (item.action == shellQuit || item.action == @selector(terminate:)) {
                item.target = g_menu_target;
                item.action = @selector(onQuit:);
            }
        }
    }
}

static void setup_status_item_on_main(NSStatusBar *bar) {
    if (g_status_item != nil) {
        if (!g_status_item.isVisible) g_status_item.visible = YES;
        return;
    }
    BloodcastMenuTarget *target = g_menu_target;

    NSStatusItem *item = [bar statusItemWithLength:NSVariableStatusItemLength];
    if (item == nil) {
        return;
    }
    NSStatusBarButton *btn = item.button;
    if (btn != nil) {
        btn.image = make_droplet_template_image();
        btn.imagePosition = NSImageOnly;
        btn.toolTip = @"Bloodcast";
    }

    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Bloodcast"];

    NSMenuItem *openItem = [[NSMenuItem alloc] initWithTitle:@"Open Bloodcast"
                                                      action:@selector(onOpenPalette:)
                                               keyEquivalent:@""];
    openItem.target = target;
    [menu addItem:openItem];

    NSMenuItem *settingsItem = [[NSMenuItem alloc] initWithTitle:@"Bloodcast Settings…"
                                                          action:@selector(onOpenSettings:)
                                                   keyEquivalent:@","];
    settingsItem.target = target;
    [menu addItem:settingsItem];

    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *hyperItem = [[NSMenuItem alloc] initWithTitle:g_hyper_label
                                                       action:nil
                                                keyEquivalent:@""];
    hyperItem.enabled = NO;
    g_hyper_item = hyperItem;
    [menu addItem:hyperItem];

    NSMenuItem *loginItem = [[NSMenuItem alloc] initWithTitle:@"Launch at Login"
                                                       action:@selector(onToggleLogin:)
                                                keyEquivalent:@""];
    loginItem.target = target;
    g_login_item = loginItem;
    sync_login_menu_item_on_main(g_login_status);
    [menu addItem:loginItem];

    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"Quit Bloodcast"
                                                      action:@selector(onQuit:)
                                               keyEquivalent:@"q"];
    quitItem.target = target;
    [menu addItem:quitItem];

    item.menu = menu;
    g_status_item = item;
}

static uint64_t set_icons_on_main(NSApplication *app, NSStatusBar *bar, bool dock, bool menu) {
    if (!app) return 0;
    NSApplicationActivationPolicy policy = dock ? NSApplicationActivationPolicyRegular
                                               : NSApplicationActivationPolicyAccessory;
    if (app.activationPolicy != policy) [app setActivationPolicy:policy];
    install_app_menu(app);
    if (menu) {
        setup_status_item_on_main(bar);
    } else if (g_status_item) {
        g_status_item.menu = nil;
        [bar removeStatusItem:g_status_item];
        g_status_item = nil;
        g_login_item = nil;
        g_hyper_item = nil;
    }
    return (app.activationPolicy == NSApplicationActivationPolicyRegular ? 1u : 0u)
         | (g_status_item.isVisible ? 2u : 0u);
}

uint64_t bloodcast_mac_set_icons(uint64_t dock, uint64_t menu) {
    @autoreleasepool {
        __block uint64_t actual = 0;
        void (^apply)(void) = ^{
            NSStatusBar *bar = (menu || g_status_item) ? NSStatusBar.systemStatusBar : nil;
            actual = set_icons_on_main(NSApp, bar, dock != 0, menu != 0);
        };
        if (NSThread.isMainThread) apply();
        else dispatch_sync(dispatch_get_main_queue(), apply);
        return actual;
    }
}

uint64_t bloodcast_mac_status_item_set_hyper(const uint8_t *ptr, size_t len) {
    @autoreleasepool {
        NSString *text = (ptr != NULL && len > 0)
            ? [[NSString alloc] initWithBytes:ptr length:len encoding:NSUTF8StringEncoding]
            : @"Hyper Key: Off";
        if (text == nil) {
            text = @"Hyper Key: Off";
        }
        void (^apply)(void) = ^{
            g_hyper_label = text;
            if (g_hyper_item != nil) {
                g_hyper_item.title = text;
            }
        };
        if ([NSThread isMainThread]) {
            apply();
        } else {
            dispatch_async(dispatch_get_main_queue(), apply);
        }
    }
    return 1u;
}

// --- 4. Launch at Login (SMAppService.mainAppService) ---

uint64_t bloodcast_mac_login_item_status(void) {
    uint64_t st = query_login_status_raw();
    @autoreleasepool {
        void (^apply)(void) = ^{
            sync_login_menu_item_on_main(st);
        };
        if ([NSThread isMainThread]) {
            apply();
        } else {
            dispatch_async(dispatch_get_main_queue(), apply);
        }
    }
    return st;
}

uint64_t bloodcast_mac_login_item_set(uint64_t enable) {
    @autoreleasepool {
        if (@available(macOS 13.0, *)) {
            NSError *err = nil;
            if (enable != 0u) {
                (void)[[SMAppService mainAppService] registerAndReturnError:&err];
            } else {
                (void)[[SMAppService mainAppService] unregisterAndReturnError:&err];
            }
        }
        return bloodcast_mac_login_item_status();
    }
}

// --- 5. Encrypted macOS Keychain storage for AI API keys ---

static NSString *const BC_KEYCHAIN_SERVICE = @"co.thetylerreiff.Bloodcast";

static NSString *string_from_bytes(const uint8_t *ptr, size_t len) {
    if (ptr == NULL || len == 0) {
        return nil;
    }
    return [[NSString alloc] initWithBytes:ptr length:len encoding:NSUTF8StringEncoding];
}

uint64_t bloodcast_mac_keychain_delete(const uint8_t *acct_ptr, size_t acct_len) {
    @autoreleasepool {
        NSString *acct = string_from_bytes(acct_ptr, acct_len);
        if (acct == nil) {
            return 0u;
        }
        NSDictionary *query = @{
            (__bridge id)kSecClass       : (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecAttrService : BC_KEYCHAIN_SERVICE,
            (__bridge id)kSecAttrAccount : acct,
        };
        OSStatus st = SecItemDelete((__bridge CFDictionaryRef)query);
        return (st == errSecSuccess || st == errSecItemNotFound) ? 1u : 0u;
    }
}

uint64_t bloodcast_mac_keychain_set(
    const uint8_t *acct_ptr,
    size_t acct_len,
    const uint8_t *secret_ptr,
    size_t secret_len
) {
    @autoreleasepool {
        NSString *acct = string_from_bytes(acct_ptr, acct_len);
        if (acct == nil) {
            return 0u;
        }
        if (secret_ptr == NULL || secret_len == 0) {
            return bloodcast_mac_keychain_delete(acct_ptr, acct_len);
        }
        NSData *data = [NSData dataWithBytes:secret_ptr length:secret_len];
        NSDictionary *query = @{
            (__bridge id)kSecClass       : (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecAttrService : BC_KEYCHAIN_SERVICE,
            (__bridge id)kSecAttrAccount : acct,
        };
        NSDictionary *attrs = @{
            (__bridge id)kSecValueData : data,
        };
        OSStatus st = SecItemUpdate((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)attrs);
        if (st == errSecItemNotFound) {
            NSDictionary *add = @{
                (__bridge id)kSecClass          : (__bridge id)kSecClassGenericPassword,
                (__bridge id)kSecAttrService    : BC_KEYCHAIN_SERVICE,
                (__bridge id)kSecAttrAccount    : acct,
                (__bridge id)kSecAttrAccessible : (__bridge id)kSecAttrAccessibleAfterFirstUnlock,
                (__bridge id)kSecValueData      : data,
            };
            st = SecItemAdd((__bridge CFDictionaryRef)add, NULL);
        }
        return st == errSecSuccess ? 1u : 0u;
    }
}

uint64_t bloodcast_mac_keychain_get(
    const uint8_t *acct_ptr,
    size_t acct_len,
    uint8_t *out_ptr,
    size_t out_len
) {
    @autoreleasepool {
        NSString *acct = string_from_bytes(acct_ptr, acct_len);
        if (acct == nil || out_ptr == NULL || out_len == 0) {
            return 0u;
        }
        NSDictionary *query = @{
            (__bridge id)kSecClass       : (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecAttrService : BC_KEYCHAIN_SERVICE,
            (__bridge id)kSecAttrAccount : acct,
            (__bridge id)kSecReturnData  : @YES,
            (__bridge id)kSecMatchLimit  : (__bridge id)kSecMatchLimitOne,
        };
        CFTypeRef result = NULL;
        OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
        if (st != errSecSuccess || result == NULL) {
            return 0u;
        }
        NSData *data = (__bridge_transfer NSData *)result;
        NSUInteger n = [data length];
        if (n > out_len) return 0;
        if (n > 0) {
            memcpy(out_ptr, [data bytes], n);
        }
        return (uint64_t)n;
    }
}

// Ask only for the existence of a Keychain item when drawing settings. Secret bytes
// are read at request time and never become a pre-filled, selectable text field.
uint64_t bloodcast_mac_keychain_has(const uint8_t *ptr, size_t len) {
    @autoreleasepool {
        NSString *account = string_from_bytes(ptr, len);
        if (!account.length) return 0;
        NSDictionary *query = @{
            (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecAttrService: BC_KEYCHAIN_SERVICE,
            (__bridge id)kSecAttrAccount: account,
            (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne,
        };
        return SecItemCopyMatching((__bridge CFDictionaryRef)query, NULL) == errSecSuccess;
    }
}

extern void *blood_mac_nswindow(uint64_t host);

enum {
    BC_ACTION_KEY_SAVED = 6,
    BC_ACTION_KEY_FAILED = 7,
    BC_ACTION_KEY_INVALID = 8,
};

uint64_t bloodcast_mac_keychain_prompt(uint64_t host, const uint8_t *account, size_t account_len,
                                       const uint8_t *label, size_t label_len) {
    @autoreleasepool {
        NSWindow *parent = (__bridge NSWindow *)blood_mac_nswindow(host);
        NSString *provider = string_from_bytes(label, label_len);
        if (!parent || parent.attachedSheet || !account_len || !provider.length) return 0;
        NSData *acct = [NSData dataWithBytes:account length:account_len];
        NSAlert *sheet = [NSAlert new];
        sheet.messageText = [provider stringByAppendingString:@" API Key"];
        sheet.informativeText = @"The key will be stored in macOS Keychain. It won’t be included in Bloodcast backups.";
        [sheet addButtonWithTitle:@"Save to Keychain"];
        [sheet addButtonWithTitle:@"Cancel"].keyEquivalent = @"\033";
        NSSecureTextField *field = [[NSSecureTextField alloc] initWithFrame:NSMakeRect(0, 0, 320, 26)];
        field.placeholderString = @"API key";
        field.accessibilityLabel = sheet.messageText;
        sheet.accessoryView = field;
        sheet.window.initialFirstResponder = field;
        [sheet beginSheetModalForWindow:parent completionHandler:^(NSModalResponse result) {
            if (result != NSAlertFirstButtonReturn) return;
            NSString *key = [field.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            field.stringValue = @"";
            NSData *data = [key dataUsingEncoding:NSUTF8StringEncoding];
            if (!data.length || data.length > 8192) {
                enqueue_action(BC_ACTION_KEY_INVALID);
                return;
            }
            bool saved = bloodcast_mac_keychain_set(acct.bytes, acct.length, data.bytes, data.length);
            enqueue_action(saved ? BC_ACTION_KEY_SAVED : BC_ACTION_KEY_FAILED);
        }];
        return 1;
    }
}

// The launcher activates its own panel. Preserve the preceding application independently of
// clipboard history. These workspace callbacks and callers all run on the main thread.
static NSRunningApplication *g_previous_app;
static NSRunningApplication *g_active_app;
static id g_workspace_observer;
static NSInteger g_observed_change;
static NSString *g_clip_source;

static uint64_t copy_utf8(NSString *value, uint8_t *out, size_t capacity) {
    NSData *data = [value dataUsingEncoding:NSUTF8StringEncoding];
    if (!out || !data.length || data.length > capacity) return 0;
    memcpy(out, data.bytes, data.length);
    return data.length;
}

uint64_t bloodcast_mac_bundle_id(const uint8_t *path, size_t len, uint8_t *out, size_t capacity) {
    @autoreleasepool {
        NSString *app = string_from_bytes(path, len);
        if (!app.length) return 0;
        return copy_utf8([NSBundle bundleWithPath:app].bundleIdentifier, out, capacity);
    }
}

uint64_t bloodcast_mac_trash(const uint8_t *path, size_t len) {
    @autoreleasepool {
        NSString *item = string_from_bytes(path, len);
        if (!item.isAbsolutePath || [item.stringByStandardizingPath isEqualToString:@"/"]) return 0;
        return [NSFileManager.defaultManager trashItemAtURL:[NSURL fileURLWithPath:item]
                                          resultingItemURL:nil error:nil];
    }
}

static NSInteger observe_change(void) {
    NSInteger change = NSPasteboard.generalPasteboard.changeCount;
    if (change != g_observed_change) {
        g_observed_change = change;
        g_clip_source = g_active_app.localizedName;
    }
    return change;
}

static void observe_application(NSRunningApplication *app) {
    if (!app || [app isEqual:g_active_app]) return;
    // If the user copied then switched before the next timer tick, attribute it to the old app.
    observe_change();
    g_active_app = app;
    if (app.processIdentifier != getpid() && app.activationPolicy == NSApplicationActivationPolicyRegular) {
        g_previous_app = app;
    }
}

uint64_t bloodcast_mac_begin_tracking(void) {
    @autoreleasepool {
        NSWorkspace *workspace = NSWorkspace.sharedWorkspace;
        observe_application(workspace.frontmostApplication);
        if (!g_workspace_observer) {
            g_workspace_observer = [workspace.notificationCenter
                addObserverForName:NSWorkspaceDidActivateApplicationNotification object:nil
                queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *notification) {
                    observe_application(notification.userInfo[NSWorkspaceApplicationKey]);
                }];
        }
        return (uint64_t)observe_change();
    }
}

uint64_t bloodcast_mac_target_pid(void) {
    @autoreleasepool {
        observe_application(NSWorkspace.sharedWorkspace.frontmostApplication);
        return g_previous_app.terminated ? 0 : (uint64_t)g_previous_app.processIdentifier;
    }
}

uint64_t bloodcast_mac_target_name(uint8_t *out, size_t len) {
    @autoreleasepool {
        return g_previous_app.terminated ? 0 : copy_utf8(g_previous_app.localizedName, out, len);
    }
}

uint64_t bloodcast_mac_system_dark(void) {
    @autoreleasepool {
        NSAppearance *appearance = NSApp.effectiveAppearance ?: NSAppearance.currentDrawingAppearance;
        NSAppearanceName name = [appearance bestMatchFromAppearancesWithNames:@[
            NSAppearanceNameAqua, NSAppearanceNameDarkAqua
        ]];
        return [name isEqualToString:NSAppearanceNameDarkAqua] ? 1 : 0;
    }
}

uint64_t bloodcast_mac_clipboard_change(void) {
    @autoreleasepool { return (uint64_t)observe_change(); }
}

static bool recordable_types(NSArray<NSPasteboardType> *types) {
    for (NSString *type in types) {
        if ([type isEqualToString:@"org.nspasteboard.ConcealedType"] ||
            [type isEqualToString:@"org.nspasteboard.TransientType"] ||
            [type isEqualToString:@"org.nspasteboard.AutoGeneratedType"] ||
            [type isEqualToString:@"com.agilebits.onepassword"] ||
            [type isEqualToString:@"com.typeit4me.clipping"] ||
            [type isEqualToString:@"de.petermaurer.TransientPasteboardType"]) return false;
    }
    return [types containsObject:NSPasteboardTypeString];
}

// The caller checks the source against the exclusion list before asking for any text.
uint64_t bloodcast_mac_clipboard_source(uint64_t change, uint8_t *out, size_t len) {
    @autoreleasepool {
        NSPasteboard *pb = NSPasteboard.generalPasteboard;
        if ((uint64_t)pb.changeCount != change || !recordable_types(pb.types)) return 0;
        return copy_utf8(g_clip_source, out, len);
    }
}

// Avoid a blocking /usr/bin/open process on every launch. A path stays a file URL
// even when it contains percent escapes, fragments or characters meaningful to a shell.
static NSURL *launch_url(NSString *destination) {
    if (!destination.length) return nil;
    if (destination.isAbsolutePath) return [NSURL fileURLWithPath:destination];
    NSURL *url = [NSURL URLWithString:destination];
    return url.scheme.length ? url : nil;
}

static BOOL open_destination(NSWorkspace *workspace, NSString *destination, BOOL reveal) {
    NSURL *url = launch_url(destination);
    if (!url) return NO;
    if (reveal) {
        if (!url.isFileURL || ![NSFileManager.defaultManager fileExistsAtPath:url.path]) return NO;
        [workspace activateFileViewerSelectingURLs:@[url]];
    } else {
        NSWorkspaceOpenConfiguration *config = NSWorkspaceOpenConfiguration.configuration;
        // A user-selected network share may need to ask for authentication.
        config.promptsUserIfNeeded = [@[@"smb", @"afp", @"nfs", @"ftp", @"sftp", @"ftps"]
            containsObject:url.scheme.lowercaseString];
        [workspace openURL:url configuration:config completionHandler:^(NSRunningApplication *app, NSError *error) {
            if (error) enqueue_action(BC_ACTION_OPEN_FAILED);
        }];
    }
    return YES;
}

uint64_t bloodcast_mac_open(const uint8_t *bytes, size_t length, uint64_t reveal) {
    @autoreleasepool {
        return open_destination(NSWorkspace.sharedWorkspace, string_from_bytes(bytes, length), reveal != 0);
    }
}

enum { BC_HIDE_OTHERS = 1, BC_SHOW_ALL, BC_QUIT_OTHERS };

// Use application identity instead of localized names. Never force-quit, target
// the launcher itself, or hide everything if the previous app disappeared.
static BOOL update_applications(NSArray<NSRunningApplication *> *apps, uint64_t action, pid_t keep) {
    if (action < BC_HIDE_OTHERS || action > BC_QUIT_OTHERS) return NO;
    if (action == BC_HIDE_OTHERS) {
        BOOL found = NO;
        for (NSRunningApplication *app in apps) {
            if (keep > 0 && keep != getpid() && app.processIdentifier == keep &&
                app.activationPolicy == NSApplicationActivationPolicyRegular && !app.terminated) found = YES;
        }
        if (!found) return NO;
    }
    BOOL ok = YES;
    for (NSRunningApplication *app in apps) {
        if (app.terminated || app.processIdentifier == getpid() ||
            app.activationPolicy != NSApplicationActivationPolicyRegular) continue;
        if (action == BC_HIDE_OTHERS) {
            if (app.processIdentifier != keep && !app.hidden && ![app hide]) ok = NO;
        } else if (action == BC_SHOW_ALL) {
            if (app.hidden && ![app unhide]) ok = NO;
        } else if (![app.bundleIdentifier isEqualToString:@"com.apple.finder"] && ![app terminate]) {
            ok = NO;
        }
    }
    return ok;
}

uint64_t bloodcast_mac_update_apps(uint64_t action, uint64_t keep) {
    @autoreleasepool {
        if (action == BC_HIDE_OTHERS && (g_previous_app.terminated ||
            g_previous_app.processIdentifier != (pid_t)keep)) return 0;
        return update_applications(NSWorkspace.sharedWorkspace.runningApplications, action, (pid_t)keep);
    }
}

uint64_t bloodcast_mac_music_player(void) {
    @autoreleasepool {
        if ([NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.spotify.client"].count) return 1;
        if ([NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.Music"].count) return 2;
        return 0;
    }
}

typedef void (^BCEmitKey)(CGEventRef);

static bool send_key(CGKeyCode key, CGEventFlags flags, BCEmitKey emit) {
    CGEventRef down = CGEventCreateKeyboardEvent(NULL, key, true);
    CGEventRef up = CGEventCreateKeyboardEvent(NULL, key, false);
    if (down && up) {
        CGEventSetFlags(down, flags);
        CGEventSetFlags(up, flags);
        emit(down);
        emit(up);
    }
    bool ok = down && up;
    if (down) CFRelease(down);
    if (up) CFRelease(up);
    return ok;
}

static bool post_key(pid_t pid, CGKeyCode key, CGEventFlags flags) {
    if (pid <= 0) return false;
    return send_key(key, flags, ^(CGEventRef event) { CGEventPostToPid(pid, event); });
}

// Control-Command-Q requests the system lock. Display sleep alone is insufficient.
static bool request_lock(BOOL trusted, BCEmitKey emit) {
    return trusted && send_key(kVK_ANSI_Q, kCGEventFlagMaskControl | kCGEventFlagMaskCommand, emit);
}

uint64_t bloodcast_mac_request_lock(void) {
    return request_lock(AXIsProcessTrusted(), ^(CGEventRef event) { CGEventPost(kCGSessionEventTap, event); });
}

static void paste_when_active(NSRunningApplication *app, NSInteger change, NSUInteger left, int attempts) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 40 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (app.terminated || change != NSPasteboard.generalPasteboard.changeCount) {
            enqueue_action(BC_ACTION_PASTE_MISSED);
            return;
        }
        if (!app.active) {
            if (attempts > 1) paste_when_active(app, change, left, attempts - 1);
            else enqueue_action(BC_ACTION_PASTE_MISSED);
            return;
        }
        if (!post_key(app.processIdentifier, kVK_ANSI_V, kCGEventFlagMaskCommand)) {
            enqueue_action(BC_ACTION_PASTE_MISSED);
            return;
        }
        for (NSUInteger i = 0; i < left && app.active; i++) {
            if (!post_key(app.processIdentifier, kVK_LeftArrow, 0)) break;
        }
    });
}

// Translate the template's UTF-8 byte offset to visible cursor steps, including joined emoji.
static NSUInteger cursor_steps(NSString *suffix) {
    __block NSUInteger count = 0;
    [suffix enumerateSubstringsInRange:NSMakeRange(0, suffix.length)
                               options:NSStringEnumerationByComposedCharacterSequences
                            usingBlock:^(NSString *value, NSRange range, NSRange enclosing, BOOL *stop) {
        if (++count > 512) *stop = YES;
    }];
    return count > 512 ? 0 : count;
}

uint64_t bloodcast_mac_paste(uint64_t target, uint64_t change, const uint8_t *suffix, size_t len) {
    @autoreleasepool {
        if (!target || !AXIsProcessTrusted()) return 0;
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)target];
        // Reject stale captures, including PID reuse and a focus change during expansion.
        if (!app || app.terminated || app.processIdentifier == getpid() ||
            ![app isEqual:g_previous_app] || g_previous_app.terminated) return 0;
        if (!app.active && ![app activateWithOptions:0]) return 0;
        paste_when_active(app, (NSInteger)change, cursor_steps(string_from_bytes(suffix, len)), 8);
        return 1;
    }
}

// Feedback for commands that dismiss the launcher. Never make this panel key or
// put clipboard data on screen. It follows the pointer's display and active space.
static NSPanel *g_feedback;

uint64_t bloodcast_mac_feedback(const uint8_t *ptr, size_t len) {
    @autoreleasepool {
        NSString *message = string_from_bytes(ptr, len);
        if (!message.length || !NSThread.isMainThread || !NSApp) return 0;
        NSScreen *screen = NSScreen.mainScreen;
        for (NSScreen *candidate in NSScreen.screens) {
            if (NSMouseInRect(NSEvent.mouseLocation, candidate.frame, NO)) { screen = candidate; break; }
        }
        if (!screen) return 0;
        [g_feedback orderOut:nil];
        NSRect area = screen.visibleFrame;
        NSTextField *label = [NSTextField labelWithString:message];
        label.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
        label.alignment = NSTextAlignmentCenter;
        label.lineBreakMode = NSLineBreakByTruncatingTail;
        [label sizeToFit];
        CGFloat w = MIN(NSWidth(area) - 40, NSWidth(label.frame) + 38);
        NSRect frame = NSMakeRect(round(NSMidX(area) - w * .5), NSMinY(area) + 50, w, 40);
        NSPanel *panel = [[NSPanel alloc] initWithContentRect:frame
            styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
            backing:NSBackingStoreBuffered defer:NO];
        panel.opaque = NO;
        panel.backgroundColor = NSColor.clearColor;
        panel.hasShadow = YES;
        panel.ignoresMouseEvents = YES;
        panel.hidesOnDeactivate = NO;
        panel.level = NSStatusWindowLevel;
        panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
            NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorTransient;
        NSVisualEffectView *effect = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, w, 40)];
        effect.material = NSVisualEffectMaterialHUDWindow;
        effect.state = NSVisualEffectStateActive;
        effect.wantsLayer = YES;
        effect.layer.cornerRadius = 13;
        effect.layer.masksToBounds = YES;
        label.frame = NSMakeRect(12, round(20 - NSHeight(label.frame) * .5), w - 24, NSHeight(label.frame));
        [effect addSubview:label];
        panel.contentView = effect;
        g_feedback = panel;
        [panel orderFrontRegardless];
        NSAccessibilityPostNotificationWithUserInfo(NSApp, NSAccessibilityAnnouncementRequestedNotification,
            @{NSAccessibilityAnnouncementKey: message, NSAccessibilityPriorityKey: @(NSAccessibilityPriorityMedium)});
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1900 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            if (g_feedback != panel) return;
            [panel orderOut:nil];
            g_feedback = nil;
        });
        return 1;
    }
}
