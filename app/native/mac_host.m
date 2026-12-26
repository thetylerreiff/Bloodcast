#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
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
};

#define BC_QUEUE_CAP 32

static pthread_mutex_t g_queue_lock = PTHREAD_MUTEX_INITIALIZER;
static uint64_t g_queue[BC_QUEUE_CAP];
static uint32_t g_q_head = 0;
static uint32_t g_q_tail = 0;
static int g_wake_pipe[2] = { -1, -1 };
static int g_lock_fd = -1;

static NSStatusItem *g_status_item = nil;
static NSMenuItem *g_hyper_item = nil;
static NSMenuItem *g_login_item = nil;
static id g_menu_target = nil;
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
    if (next_tail != g_q_head) {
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

@interface BloodcastMenuTarget : NSObject
- (void)onOpenPalette:(id)sender;
- (void)onOpenSettings:(id)sender;
- (void)onToggleLogin:(id)sender;
- (void)onQuit:(id)sender;
- (void)handleReopenEvent:(NSAppleEventDescriptor *)event withReplyEvent:(NSAppleEventDescriptor *)reply;
@end

@implementation BloodcastMenuTarget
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
    enqueue_action(BC_ACTION_QUIT);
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
    }
    pthread_mutex_unlock(&g_queue_lock);
    return act;
}

// --- 3. Native Menu Bar NSStatusItem ---

static void setup_status_item_on_main(void) {
    if (g_status_item != nil) {
        return;
    }
    BloodcastMenuTarget *target = [[BloodcastMenuTarget alloc] init];
    g_menu_target = target;

    NSStatusItem *item = [[NSStatusBar systemStatusBar]
        statusItemWithLength:NSVariableStatusItemLength];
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

    NSMenuItem *hyperItem = [[NSMenuItem alloc] initWithTitle:@"Hyper Key: Off"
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
    sync_login_menu_item_on_main(query_login_status_raw());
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

uint64_t bloodcast_mac_status_item_init(void) {
    @autoreleasepool {
        if ([NSThread isMainThread]) {
            setup_status_item_on_main();
        } else {
            dispatch_sync(dispatch_get_main_queue(), ^{
                setup_status_item_on_main();
            });
        }
    }
    return g_status_item != nil ? 1u : 0u;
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
        if (n > out_len) {
            n = out_len;
        }
        if (n > 0) {
            memcpy(out_ptr, [data bytes], n);
        }
        return (uint64_t)n;
    }
}
