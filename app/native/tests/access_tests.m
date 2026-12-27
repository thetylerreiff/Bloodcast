// Synthetic owners and AX trees only. No workspace, desktop, or permission APIs.
#import "../access_mac.m"
#import <assert.h>
#import <stdio.h>

static unsigned ready, failures;
void bloodcast_mac_access_signal(uint64_t action) {
    assert(NSThread.isMainThread && (action == 30 || action == 31));
    if (action == 30) ready++;
    else failures++;
}

@interface FakeApp : NSObject
@property(nonatomic) pid_t processIdentifier;
@property(nonatomic, getter=isTerminated) BOOL terminated;
@property(nonatomic, getter=isActive) BOOL active;
@property(nonatomic) NSApplicationActivationPolicy activationPolicy;
@property(nonatomic, copy) NSString *localizedName;
@property(nonatomic, strong) NSURL *bundleURL;
@property(nonatomic, strong) NSArray *windows, *menus;
@property(nonatomic) unsigned activations;
@end
@implementation FakeApp
- (BOOL)activateWithOptions:(NSApplicationActivationOptions)options {
    assert(!NSThread.isMainThread && !options);
    self.activations++;
    self.active = YES;
    return YES;
}
@end

@interface FakeSource : BCAccessSource
@property(nonatomic) BOOL trusted;
@property(nonatomic, strong) NSArray<FakeApp *> *applications;
@property(nonatomic, strong) BCAccessNode *performed, *invalid;
@property(nonatomic) unsigned queries, visits, restores;
@property(nonatomic, copy) void (^onVisit)(void);
@end
@implementation FakeSource
@synthesize trusted, applications;
- (NSRunningApplication *)owner:(pid_t)pid {
    assert(!NSThread.isMainThread);
    self.queries++;
    for (FakeApp *app in self.applications)
        if (app.processIdentifier == pid) return (NSRunningApplication *)app;
    return nil;
}
- (NSArray *)roots:(pid_t)pid mode:(uint64_t)mode {
    FakeApp *app = (FakeApp *)[self owner:pid];
    return mode == BC_WINDOWS ? app.windows : app.menus;
}
- (BCAccessNode *)inspect:(id)element pid:(pid_t)pid mode:(uint64_t)mode {
    assert(!NSThread.isMainThread && pid && (mode == 1 || mode == 2));
    self.visits++;
    if (self.onVisit) self.onVisit();
    return self.invalid == element ? nil : element;
}
- (BOOL)restore:(id)element {
    assert(!NSThread.isMainThread && [element minimized]);
    self.restores++;
    return YES;
}
- (BOOL)perform:(id)element mode:(uint64_t)mode {
    assert(!NSThread.isMainThread && !self.performed);
    assert((mode == 1 && [[element role] isEqual:@"AXWindow"]) || (mode == 2 && menu_leaf(element)));
    self.performed = element;
    return YES;
}
@end

static FakeApp *app(pid_t pid, NSString *name) {
    FakeApp *a = [FakeApp new];
    a.processIdentifier = pid;
    a.localizedName = name;
    a.bundleURL = [NSURL fileURLWithPath:[@"/Applications" stringByAppendingPathComponent:
        [name stringByAppendingPathExtension:@"app"]] isDirectory:YES];
    return a;
}

static BCAccessNode *node(NSString *role, NSString *title, NSArray *children) {
    BCAccessNode *n = [BCAccessNode new];
    n.role = role;
    n.title = title;
    n.enabled = @YES;
    n.children = children;
    return n;
}

static NSArray *result(uint64_t mode, uint64_t expected) {
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 3;
    while (!bloodcast_mac_access_status(mode) && NSProcessInfo.processInfo.systemUptime < deadline)
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
    assert(bloodcast_mac_access_status(mode) == expected);
    size_t n = bloodcast_mac_access_length(mode);
    NSMutableData *bytes = [NSMutableData dataWithLength:n];
    if (n) {
        assert(!bloodcast_mac_access_read(mode, bytes.mutableBytes, n - 1));
        assert(!bloodcast_mac_access_read(mode, NULL, n));
        assert(bloodcast_mac_access_length(mode) == n);
    }
    assert(bloodcast_mac_access_read(mode, bytes.mutableBytes, n) == n);
    assert(!bloodcast_mac_access_status(mode) && !bloodcast_mac_access_length(mode));
    assert((n != 0) == (expected == BC_ACCESS_OK));
    if (!n) return nil;
    NSArray *rows = [NSJSONSerialization JSONObjectWithData:bytes options:0 error:nil];
    assert([rows isKindOfClass:NSArray.class]);
    return rows;
}

static void activate(uint64_t mode, NSNumber *token, BOOL expect_success) {
    unsigned before = failures;
    assert(bloodcast_mac_access_activate(mode, token.unsignedLongLongValue));
    assert(!bloodcast_mac_access_activate(mode, token.unsignedLongLongValue));
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 2;
    while (access_job(mode) && NSProcessInfo.processInfo.systemUptime < deadline)
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
    assert(!access_job(mode) && failures == before + (expect_success ? 0 : 1));
}

static void test_windows(void) {
    FakeSource *source = [FakeSource new];
    FakeApp *editor = app(getpid() + 1, @"Editor");
    FakeApp *browser = app(getpid() + 2, @"Browser");
    FakeApp *selfApp = app(getpid(), @"Bloodcast");
    FakeApp *helper = app(getpid() + 3, @"Helper");
    helper.activationPolicy = NSApplicationActivationPolicyProhibited;
    BCAccessNode *first = node(@"AXWindow", @"Plan\t“日本語”\n2", nil);
    BCAccessNode *second = node(@"AXWindow", first.title, nil);
    second.minimized = YES;
    editor.windows = @[first, second];
    browser.windows = @[node(@"AXWindow", @"", nil), node(@"AXButton", @"Wrong", nil)];
    helper.windows = selfApp.windows = @[first];
    source.applications = @[helper, selfApp, browser, editor];

    assert(start_access(1, editor.processIdentifier, source));
    assert(!result(1, 2) && !source.queries && !source.visits);
    source.trusted = YES;
    assert(start_access(1, editor.processIdentifier, source));
    NSArray *rows = result(1, 1);
    assert(rows.count == 3 && [rows[0][@"title"] isEqual:first.title]);
    assert([rows[0][@"detail"] isEqual:@"Editor"] && [rows[1][@"app_path"] isEqual:editor.bundleURL.path]);
    assert([rows[2][@"title"] isEqual:@"Untitled Window"] && [rows[2][@"detail"] isEqual:@"Browser"]);
    NSNumber *old = rows[1][@"token"];
    assert(old.unsignedLongLongValue && ![rows[0][@"token"] isEqual:old]);
    assert(!bloodcast_mac_access_activate(2, old.unsignedLongLongValue));
    assert(start_access(1, editor.processIdentifier, source));
    rows = result(1, 1);
    assert(!bloodcast_mac_access_activate(1, old.unsignedLongLongValue));
    editor.windows = @[second, first];
    activate(1, rows[1][@"token"], YES);
    assert(editor.activations == 1 && source.performed == second && source.restores == 1);
    source.performed = nil;
    assert(start_access(1, editor.processIdentifier, source));
    rows = result(1, 1);
    // A process reusing the PID cannot inherit the old application's token.
    source.applications = @[app(editor.processIdentifier, @"Replacement")];
    activate(1, rows[0][@"token"], NO);
    assert(!source.performed && source.restores == 1);
}

static void test_menus(void) {
    FakeSource *source = [FakeSource new];
    source.trusted = YES;
    FakeApp *editor = app(getpid() + 1, @"Editor");
    BCAccessNode *leaf = node(@"AXMenuItem", @"Send…", nil);
    BCAccessNode *disabled = node(@"AXMenuItem", @"Unavailable", nil);
    disabled.enabled = @NO;
    BCAccessNode *submenu = node(@"AXMenuItem", @"Share", @[node(@"AXMenu", @"Share", @[leaf])]);
    BCAccessNode *duplicate = node(@"AXMenuItem", leaf.title, nil);
    BCAccessNode *group = node(@"AXMenu", @"", @[disabled, node(@"AXMenuItem", @"", nil), submenu, duplicate]);
    editor.menus = @[node(@"AXMenuBar", @"", @[node(@"AXMenuBarItem", @"Apple", @[group]),
        node(@"AXMenuBarItem", @"File", @[group])])];
    source.applications = @[editor];
    assert(start_access(2, editor.processIdentifier + 1, source));
    assert(!result(2, 3) && !source.visits);
    for (int i = 0; i < 5; ++i) {
        source.trusted = YES;
        source.invalid = nil;
        leaf.title = @"Send…";
        leaf.enabled = @YES;
        group.children = @[disabled, node(@"AXMenuItem", @"", nil), submenu, duplicate];
        assert(start_access(2, editor.processIdentifier, source));
        NSArray *rows = result(2, 1);
        assert(rows.count == 2 && !source.performed && !editor.activations);
        assert([rows[0][@"detail"] isEqual:@"File › Share"] && [rows[0][@"title"] isEqual:@"Send…"]);
        assert([rows[1][@"detail"] isEqual:@"File"]);
        group.children = @[duplicate, submenu];
        if (i == 0) leaf.enabled = @NO;
        if (i == 1) leaf.title = @"Delete";
        if (i == 2) source.invalid = leaf;
        if (i == 3) source.trusted = NO;
        activate(2, rows[0][@"token"], i == 4);
    }
    assert(source.performed == leaf && editor.activations == 1);

    // The selected command may become unavailable as the application activates.
    source.performed = nil;
    editor.active = NO;
    group.children = @[submenu];
    assert(start_access(2, editor.processIdentifier, source));
    NSArray *rows = result(2, 1);
    source.onVisit = ^{ if (editor.active) leaf.enabled = @NO; };
    activate(2, rows[0][@"token"], NO);
    assert(editor.activations == 2 && !source.performed);
    source.onVisit = nil;

    // An excessively deep path is skipped without suppressing its siblings.
    BCAccessNode *deep = node(@"AXMenuItem", @"Nested", nil);
    for (unsigned i = 0; i < BC_MAX_DEPTH; ++i) deep = node(@"AXMenu", @"", @[deep]);
    group.children = @[deep, duplicate];
    assert(start_access(2, editor.processIdentifier, source));
    rows = result(2, 1);
    assert(rows.count == 1 && [rows[0][@"title"] isEqual:duplicate.title]);
    assert(bloodcast_mac_access_cancel(2));
    assert(!bloodcast_mac_access_activate(2, [rows[0][@"token"] unsignedLongLongValue]));
}

static void test_bounds_and_cancellation(void) {
    FakeSource *source = [FakeSource new];
    source.trusted = YES;
    FakeApp *owner = app(getpid() + 1, @"Demo");
    source.applications = @[owner];
    NSMutableArray *windows = [NSMutableArray array];
    for (unsigned i = 0; i < BC_MAX_RESULTS + 50; ++i) [windows addObject:node(@"AXWindow", @"Window", nil)];
    owner.windows = windows;
    assert(start_access(1, 0, source));
    assert(result(1, 1).count == BC_MAX_RESULTS);
    assert(bloodcast_mac_access_cancel(1) && !bloodcast_mac_access_cancel(1));

    dispatch_semaphore_t entered = dispatch_semaphore_create(0), gate = dispatch_semaphore_create(0);
    source.onVisit = ^{
        dispatch_semaphore_signal(entered);
        assert(!dispatch_semaphore_wait(gate, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)));
    };
    source.visits = 0;
    unsigned signals = ready;
    assert(start_access(1, 0, source));
    assert(!dispatch_semaphore_wait(entered, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)));
    assert(bloodcast_mac_access_cancel(1));
    dispatch_semaphore_signal(gate);
    dispatch_sync(access_queue(), ^{});
    assert(source.visits == 1 && !access_job(1));
    source.onVisit = nil;
    // A request which times out before its worker starts must still complete.
    dispatch_async(access_queue(), ^{
        assert(!dispatch_semaphore_wait(gate, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)));
    });
    assert(start_access(1, 0, source));
    access_job(1).deadline = 0;
    dispatch_semaphore_signal(gate);
    assert(!result(1, 3) && ready == signals + 1 && source.visits == 1);
    assert(bloodcast_mac_access_cancel(1));
}

int main(void) {
    @autoreleasepool {
        assert(!start_access(0, 0, nil) && !start_access(3, 0, nil));
        assert(!start_access(2, 0, nil) && !start_access(2, getpid(), nil));
        assert(!start_access(2, UINT64_MAX, nil));
        test_windows();
        test_menus();
        test_bounds_and_cancellation();
        puts("Bloodcast offscreen window and menu search tests passed");
    }
    return 0;
}
