// Exercise the same native callbacks as the launcher with an isolated queue and detached menus.
// No NSApplication, Dock, status bar, windows or system clipboard are used.
#import "../mac_host.m"
#import <assert.h>
#import <poll.h>
#import <stdio.h>

void *blood_mac_nswindow(uint64_t host) { (void)host; return NULL; }

@interface TestApplication : NSObject
@property (nonatomic, weak) id<NSApplicationDelegate> delegate;
@property (nonatomic, strong) NSMenu *mainMenu;
@property (nonatomic) NSApplicationActivationPolicy policy;
@property (nonatomic) unsigned policyChanges;
@property (nonatomic) BOOL rejectPolicy;
@end
@implementation TestApplication
- (NSApplicationActivationPolicy)activationPolicy { return self.policy; }
- (BOOL)setActivationPolicy:(NSApplicationActivationPolicy)policy {
    self.policyChanges++;
    if (self.rejectPolicy) return NO;
    self.policy = policy;
    return YES;
}
@end

@interface TestShellDelegate : NSObject <NSApplicationDelegate>
@property (nonatomic) BOOL reopened;
@end
@implementation TestShellDelegate
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender { return NO; }
- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)visible {
    self.reopened = YES;
    return YES;
}
@end

@interface TestStatusItem : NSObject
@property (nonatomic, getter=isVisible) BOOL visible;
@property (nonatomic, strong) NSMenu *menu;
@end
@implementation TestStatusItem
- (NSStatusBarButton *)button { return nil; }
@end

@interface TestStatusBar : NSObject
@property (nonatomic, strong) TestStatusItem *item;
@property (nonatomic) BOOL rejectItem;
@end
@implementation TestStatusBar
- (NSStatusItem *)statusItemWithLength:(CGFloat)length {
    assert(!self.item);
    if (self.rejectItem) return nil;
    self.item = [TestStatusItem new];
    self.item.visible = YES;
    return (NSStatusItem *)self.item;
}
- (void)removeStatusItem:(NSStatusItem *)item {
    assert(item == (NSStatusItem *)self.item && !self.item.menu);
    self.item = nil;
}
@end

static void assert_quit_woke_runner(void) {
    struct pollfd wake = { .fd = bloodcast_mac_wake_fd(), .events = POLLIN };
    assert(poll(&wake, 1, 0) == 1 && (wake.revents & POLLIN));
    assert(bloodcast_mac_poll_action() == BC_ACTION_QUIT);
    assert(bloodcast_mac_poll_action() == BC_ACTION_NONE);
    assert(bloodcast_mac_quit_requested());
    atomic_store(&g_quit_requested, false);
}

static void test_icons_and_quit(void) {
    TestApplication *fake = [TestApplication new];
    TestStatusBar *status = [TestStatusBar new];
    NSApplication *app = (NSApplication *)fake;
    NSStatusBar *bar = (NSStatusBar *)status;
    TestShellDelegate *shell = [TestShellDelegate new];
    app.delegate = shell;
    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:@"Test"];
    NSMenuItem *other = [appMenu addItemWithTitle:@"Another command" action:@selector(hide:) keyEquivalent:@"q"];
    other.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
    NSMenuItem *quit = [appMenu addItemWithTitle:@"Beenden" action:NSSelectorFromString(@"cmdQuit:") keyEquivalent:@"q"];
    quit.target = shell;
    app.mainMenu = [NSMenu new];
    NSMenuItem *top = [NSMenuItem new];
    [app.mainMenu addItem:top];
    top.submenu = appMenu;

    // Activation policy is corrected before window creation and never reset unnecessarily.
    fake.policy = NSApplicationActivationPolicyRegular;
    bloodcast_mac_prepare_dock(0);
    [NSNotificationCenter.defaultCenter postNotificationName:NSApplicationWillFinishLaunchingNotification object:app];
    assert(fake.policy == NSApplicationActivationPolicyAccessory && !g_dock_observer);
    assert(set_icons_on_main(app, bar, false, false) == 0);
    assert(fake.policyChanges == 1 && !status.item && !bloodcast_mac_quit_requested());
    assert(other.action == @selector(hide:));
    assert(quit.action == @selector(onQuit:) && quit.target == app.delegate);
    NSMenuItem *settings = appMenu.itemArray.firstObject;
    assert(settings.action == @selector(onOpenSettings:) && settings.target == app.delegate);
    assert([settings.keyEquivalent isEqual:@","] && settings.keyEquivalentModifierMask == NSEventModifierFlagCommand);
    [settings.target onOpenSettings:settings];
    assert(bloodcast_mac_poll_action() == BC_ACTION_SETTINGS);
    assert([app.delegate respondsToSelector:@selector(applicationShouldTerminateAfterLastWindowClosed:)]);
    assert(![app.delegate applicationShouldTerminateAfterLastWindowClosed:app]);
    assert([app.delegate applicationShouldHandleReopen:app hasVisibleWindows:NO] && shell.reopened);
    assert(bloodcast_mac_poll_action() == BC_ACTION_SUMMON && !bloodcast_mac_quit_requested());
    [quit.target onQuit:quit];
    assert_quit_woke_runner();

    const char label[] = "Hyper Key: Right Cmd";
    bloodcast_mac_status_item_set_hyper((const uint8_t *)label, sizeof(label) - 1);
    sync_login_menu_item_on_main(1);
    assert(set_icons_on_main(app, bar, false, true) == 2);
    assert([g_hyper_item.title isEqualToString:@(label)] && g_login_item.state == NSControlStateValueOn);
    TestStatusItem *first = status.item;
    assert(set_icons_on_main(app, bar, true, true) == 3);
    assert(status.item == first && fake.policyChanges == 2);
    assert(appMenu.numberOfItems == 4 && appMenu.itemArray.firstObject == settings);
    NSMenuItem *statusQuit = status.item.menu.itemArray.lastObject;
    assert(statusQuit.target == quit.target && statusQuit.action == @selector(onQuit:));
    [statusQuit.target onQuit:statusQuit];
    assert_quit_woke_runner();
    assert(set_icons_on_main(app, bar, true, false) == 1);
    assert(!status.item && !g_hyper_item && !g_login_item && !first.menu);
    assert([app.delegate applicationShouldTerminate:app] == NSTerminateCancel);
    assert_quit_woke_runner();

    // A rejected policy change or unavailable status item reports actual state.
    fake.rejectPolicy = YES;
    status.rejectItem = YES;
    assert(set_icons_on_main(app, bar, false, true) == 1);
    fake.rejectPolicy = NO;
    status.rejectItem = NO;
    assert(set_icons_on_main(app, bar, false, true) == 2);
    assert(status.item != first && [g_hyper_item.title isEqualToString:@(label)]);
    assert(set_icons_on_main(app, bar, false, false) == 0);

    // Even a full ring cannot drop or clear the request. Normal callbacks still queue.
    for (int i = 0; i < BC_QUEUE_CAP - 1; ++i) enqueue_action(BC_ACTION_SUMMON);
    [quit.target onQuit:quit];
    bloodcast_mac_apps_changed();
    bloodcast_mac_apps_changed();
    for (int i = 0; i < BC_QUEUE_CAP - 1; ++i) assert(bloodcast_mac_poll_action() == BC_ACTION_SUMMON);
    assert(bloodcast_mac_poll_action() == BC_ACTION_APPS_CHANGED);
    assert(bloodcast_mac_poll_action() == BC_ACTION_NONE && bloodcast_mac_quit_requested());
    atomic_store(&g_quit_requested, false);
}

@interface TestRunningApp : NSObject
@property (nonatomic) pid_t processIdentifier;
@property (nonatomic) NSApplicationActivationPolicy activationPolicy;
@property (nonatomic, copy) NSString *bundleIdentifier;
@property (nonatomic, getter=isTerminated) BOOL terminated;
@property (nonatomic, getter=isHidden) BOOL hidden;
@end
@implementation TestRunningApp
- (BOOL)hide { self.hidden = YES; return YES; }
- (BOOL)unhide { self.hidden = NO; return YES; }
- (BOOL)terminate { self.terminated = YES; return YES; }
@end

@interface TestWorkspace : NSObject
@property (nonatomic, strong) NSURL *opened;
@property (nonatomic, strong) NSURL *revealed;
@property (nonatomic) BOOL fail;
@end
@implementation TestWorkspace
- (void)activateFileViewerSelectingURLs:(NSArray<NSURL *> *)urls { self.revealed = urls.firstObject; }
- (void)openURL:(NSURL *)url configuration:(NSWorkspaceOpenConfiguration *)configuration
    completionHandler:(void (^)(NSRunningApplication *, NSError *))handler {
    assert(configuration.promptsUserIfNeeded == [url.scheme isEqual:@"smb"]);
    self.opened = url;
    handler(nil, self.fail ? [NSError errorWithDomain:NSCocoaErrorDomain code:1 userInfo:nil] : nil);
}
@end

static void test_workspace_actions(void) {
    TestWorkspace *fake = [TestWorkspace new];
    NSWorkspace *workspace = (NSWorkspace *)(id)fake;
    assert(!open_destination(workspace, @"", NO));
    assert(!open_destination(workspace, @"-a", NO));
    assert(!open_destination(workspace, @"https://example.org", YES));
    assert(open_destination(workspace, @"/tmp/Project #1 100%.app", NO));
    assert(fake.opened.isFileURL && [fake.opened.path isEqualToString:@"/tmp/Project #1 100%.app"]);
    assert(open_destination(workspace, @"https://example.org/?q=C%2B%2B", NO));
    assert([fake.opened.absoluteString isEqualToString:@"https://example.org/?q=C%2B%2B"]);
    assert(open_destination(workspace, @"smb://nas.local/Project%20Files", NO));
    assert([fake.opened.absoluteString isEqualToString:@"smb://nas.local/Project%20Files"]);
    assert(open_destination(workspace, @"/tmp", YES) && fake.revealed.isFileURL);
    assert(bloodcast_mac_poll_action() == BC_ACTION_NONE);
    fake.fail = YES;
    assert(open_destination(workspace, @"x-sample://unavailable", NO));
    assert(bloodcast_mac_poll_action() == BC_ACTION_OPEN_FAILED);

    TestRunningApp *launcher = [TestRunningApp new], *previous = [TestRunningApp new];
    TestRunningApp *other = [TestRunningApp new], *finder = [TestRunningApp new];
    TestRunningApp *helper = [TestRunningApp new];
    launcher.processIdentifier = getpid();
    previous.processIdentifier = getpid() + 1;
    other.processIdentifier = getpid() + 2;
    finder.processIdentifier = getpid() + 3;
    finder.bundleIdentifier = @"com.apple.finder";
    helper.activationPolicy = NSApplicationActivationPolicyAccessory;
    NSArray *apps = @[launcher, finder, helper, previous, other];
    assert(!update_applications(apps, BC_HIDE_OTHERS, 0) && !other.hidden);
    assert(!update_applications(apps, BC_HIDE_OTHERS, 999999) && !other.hidden);
    assert(update_applications(apps, BC_HIDE_OTHERS, previous.processIdentifier));
    assert(!previous.hidden && !launcher.hidden && !helper.hidden && other.hidden);
    assert(update_applications(apps, BC_SHOW_ALL, 0) && !other.hidden);
    assert(update_applications(apps, BC_QUIT_OTHERS, 0));
    assert(previous.terminated && other.terminated && !launcher.terminated && !finder.terminated && !helper.terminated);

    // Inspect detached events only. Never send a key to a PID or to the session.
    __block int count = 0;
    BCEmitKey capture = ^(CGEventRef event) {
        assert(CGEventGetType(event) == (count ? kCGEventKeyUp : kCGEventKeyDown));
        assert(CGEventGetFlags(event) == (kCGEventFlagMaskControl | kCGEventFlagMaskCommand));
        assert(CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode) == kVK_ANSI_Q);
        count++;
    };
    assert(!request_lock(NO, capture) && count == 0);
    assert(request_lock(YES, capture) && count == 2);
    assert(!post_key(0, kVK_ANSI_V, kCGEventFlagMaskCommand));
}

int main(void) {
    @autoreleasepool {
        assert(!NSApp);
        test_icons_and_quit();
        test_workspace_actions();
        assert(recordable_types(@[NSPasteboardTypeString]));
        assert(!recordable_types(@[NSPasteboardTypeString, @"org.nspasteboard.ConcealedType"]));
        assert(!recordable_types(@[NSPasteboardTypeString, @"org.nspasteboard.TransientType"]));
        assert(!recordable_types(@[NSPasteboardTypePNG]));
        assert(cursor_steps(@"abc") == 3);
        assert(cursor_steps(@"e\u0301👨‍👩‍👧‍👦") == 2);
        assert(!bloodcast_mac_keychain_prompt(0, NULL, 0, NULL, 0));
        assert(!bloodcast_mac_feedback((const uint8_t *)"Detached", 8));
        assert(!NSApp);
        puts("Bloodcast native host tests passed");
    }
    return 0;
}
