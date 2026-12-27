// In-memory screens, applications and windows. No AX, events or workspace access.
#import "../windows_mac.m"
#import <assert.h>
#import <stdio.h>

static unsigned signals;
void bloodcast_mac_window_signal(void) {
    assert(NSThread.isMainThread && bloodcast_mac_window_status());
    ++signals;
}

@interface Screen : NSObject
@property(nonatomic) NSRect frame, visibleFrame;
@end
@implementation Screen
@end

@interface Window : NSObject
@property(nonatomic) CGRect frame;
@property(nonatomic) BOOL fullscreen, refuseMove, ignoreResize;
@property(nonatomic) unsigned writes;
@end
@implementation Window
@end

@interface Owner : NSObject
@property(nonatomic) pid_t processIdentifier;
@property(nonatomic, getter=isTerminated) BOOL terminated;
@property(nonatomic, getter=isHidden) BOOL hidden;
@property(nonatomic) NSApplicationActivationPolicy activationPolicy;
@property(nonatomic, copy) NSString *path, *bundleIdentifier;
@property(nonatomic, strong) Window *focused;
@property(nonatomic) BOOL refuseHide;
@end
@implementation Owner
- (BOOL)hide {
    assert(!NSThread.isMainThread && !self.hidden);
    self.hidden = !self.refuseHide;
    return self.hidden;
}
@end

@interface FakeWindows : BCWindowSource
@property(nonatomic) BOOL trusted;
@property(nonatomic, strong) NSArray<Owner *> *applications;
@property(nonatomic, strong) NSArray<Screen *> *screens;
@property(nonatomic) unsigned opens, reads, misses;
@property(nonatomic) CGKeyCode key;
@property(nonatomic, copy) NSString *delay;
@property(nonatomic, copy) void (^pending)(void);
@property(nonatomic, copy) void (^onRead)(void);
@end
@implementation FakeWindows
@synthesize trusted, applications, screens;
- (NSRunningApplication *)owner:(pid_t)pid {
    assert(!NSThread.isMainThread);
    for (Owner *owner in self.applications)
        if (owner.processIdentifier == pid) return (NSRunningApplication *)owner;
    return nil;
}
- (void)open:(NSString *)path completion:(void (^)(NSRunningApplication *))completion {
    assert(!NSThread.isMainThread);
    self.opens++;
    for (Owner *owner in self.applications) {
        if (![owner.path isEqual:path]) continue;
        if ([path isEqual:self.delay]) {
            self.pending = ^{ completion((NSRunningApplication *)owner); };
        } else {
            completion((NSRunningApplication *)owner);
            if (self.pending) self.pending();
        }
        return;
    }
    completion(nil);
}
- (id)focused:(pid_t)pid {
    assert(!NSThread.isMainThread);
    if (self.misses) { self.misses--; return nil; }
    return [(Owner *)[self owner:pid] focused];
}
- (CGRect)frame:(Window *)element {
    assert(!NSThread.isMainThread && element);
    self.reads++;
    if (self.onRead) self.onRead();
    return element.frame;
}
- (BOOL)resize:(Window *)element size:(CGSize)size {
    assert(!NSThread.isMainThread);
    element.writes++;
    if (!element.ignoreResize) element.frame = (CGRect){element.frame.origin, size};
    return YES;
}
- (BOOL)move:(Window *)element point:(CGPoint)point {
    assert(!NSThread.isMainThread);
    element.writes++;
    if (element.refuseMove) return NO;
    element.frame = (CGRect){point, element.frame.size};
    return YES;
}
- (NSNumber *)fullscreen:(Window *)element { return @(element.fullscreen); }
- (BOOL)setFullscreen:(Window *)element enabled:(BOOL)enabled {
    assert(!NSThread.isMainThread && element.fullscreen != enabled);
    element.fullscreen = enabled;
    return YES;
}
- (BOOL)space:(CGKeyCode)key {
    assert(!NSThread.isMainThread);
    self.key = key;
    return YES;
}
@end

static Owner *owner(unsigned offset, NSString *name) {
    Owner *o = [Owner new];
    o.processIdentifier = getpid() + offset;
    o.path = [NSString stringWithFormat:@"/Applications/%@.app", name];
    o.focused = [Window new];
    o.focused.frame = CGRectMake(100 * offset, 50, 640, 480);
    return o;
}

static FakeWindows *fixture(void) {
    Screen *main = [Screen new], *other = [Screen new];
    main.frame = NSMakeRect(0, 0, 1440, 900);
    main.visibleFrame = NSMakeRect(0, 50, 1440, 826);
    other.frame = NSMakeRect(-1200, 200, 1200, 1000);
    other.visibleFrame = NSMakeRect(-1160, 200, 1160, 975);
    FakeWindows *source = [FakeWindows new];
    source.trusted = YES;
    source.screens = @[main, other];
    source.applications = @[owner(1, @"Editor"), owner(2, @"📚"), owner(3, @"Other")];
    return source;
}

static NSData *json(id object) {
    return [NSJSONSerialization dataWithJSONObject:object options:0 error:nil];
}

static BOOL start(FakeWindows *source, unsigned mode, NSArray *paths) {
    NSData *data = json(paths);
    return start_window(mode, getpid() + 1, data.bytes, data.length, source);
}

static void wait_status(uint64_t expected) {
    unsigned before = signals;
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 2;
    while (!bloodcast_mac_window_status() && NSProcessInfo.processInfo.systemUptime < deadline)
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
    assert(bloodcast_mac_window_status() == expected && signals == before + 1);
    if (expected != BC_READY) assert(!bloodcast_mac_window_length());
}

static NSDictionary *snapshot(void) {
    wait_status(BC_READY);
    size_t n = bloodcast_mac_window_length();
    NSMutableData *data = [NSMutableData dataWithLength:n];
    assert(n && !bloodcast_mac_window_read(NULL, n) && !bloodcast_mac_window_read(data.mutableBytes, n - 1));
    assert(bloodcast_mac_window_read(data.mutableBytes, n) == n && bloodcast_mac_window_status() == BC_READY);
    return [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
}

static NSDictionary *placement(CGRect r, BOOL restore) {
    NSMutableDictionary *row = frame_json(r).mutableCopy;
    row[@"restore"] = @(restore);
    return row;
}

static BOOL apply(NSArray *rows) {
    NSData *data = json(rows);
    return bloodcast_mac_window_apply(data.bytes, data.length);
}

static void commit(NSArray *rows, unsigned status) {
    assert(apply(rows) && !bloodcast_mac_window_length() && !bloodcast_mac_window_status());
    assert(!apply(rows));
    wait_status(status);
}

static void test_validation(void) {
    FakeWindows *source = fixture();
    assert(!start(source, 0, @[]) && !start(source, 7, @[]));
    assert(!start_window(1, 0, NULL, 0, source) && !start_window(4, getpid(), NULL, 0, source));
    assert(!start_window(1, UINT64_MAX, NULL, 0, source));
    assert(!start_window(2, 0, NULL, 1, source) && !start_window(2, 0, (const uint8_t *)"[", 1, source));
    for (NSArray *paths in @[@[], @[@1], @[@"Name.app"], @[@"/A.app", @"/A.app"], @[@"/A/../B.app"],
                             @[@"/A.app", @"/B"], @[@"/A\0.app"]])
        assert(!start(source, BC_ROOM, paths));
    source.trusted = NO;
    for (unsigned mode = 1; mode <= 6; mode++) {
        assert(start(source, mode, mode == 2 || mode == 3 ? @[@"/A.app"] : @[]));
        wait_status(BC_DENIED);
    }
    assert(!source.opens && !source.key && !source.reads && !source.applications[0].focused.fullscreen);
    source.trusted = YES;
    assert(start(source, 1, @[]) && !start(source, 4, @[]));
    NSDictionary *state = snapshot();
    assert(!start(source, 1, @[]));
    assert([state[@"screens"] isEqual:(@[@{@"x": @0, @"y": @24, @"w": @1440, @"h": @826},
                                         @{@"x": @-1160, @"y": @-275, @"w": @1160, @"h": @975}])]);
    CGRect goal = CGRectMake(-1100, -200, 500, 400);
    NSDictionary *row = placement(goal, NO);
    assert(!apply(@[]) && !apply(@[row, row]) && !apply(@[NSNull.null]) && !apply(@[frame_json(goal)]));
    assert(!apply(@[placement(goal, YES)]) && !apply(@[placement(CGRectMake(99999, 0, 100, 100), NO)]));
    for (id bad in @[@0, @-1, @YES, @1.5, @"100", NSNull.null, @(INT64_MAX)]) {
        NSMutableDictionary *invalid = row.mutableCopy;
        invalid[@"w"] = bad;
        assert(!apply(@[invalid]));
    }
    NSMutableDictionary *invalid = row.mutableCopy;
    invalid[@"restore"] = @1;
    assert(!apply(@[invalid]));
    source.screens[1].visibleFrame = NSMakeRect(0, 0, 100, 100);
    assert(!apply(@[row]));
    source.screens[1].visibleFrame = NSMakeRect(-1160, 200, 1160, 975);
    source.trusted = NO;
    commit(@[row], BC_DENIED);
    assert(!source.applications[0].focused.writes);
}

static NSDictionary *single(FakeWindows *source) {
    assert(start(source, 1, @[]));
    return snapshot()[@"windows"][0];
}

static void test_identity(void) {
    FakeWindows *source = fixture();
    Owner *editor = source.applications[0];
    Window *first = editor.focused, *second = [Window new];
    CGRect original = first.frame;
    second.frame = original;
    NSArray *left = @[placement(CGRectMake(-1150, -200, 550, 800), NO)];
    NSArray *right = @[placement(CGRectMake(800, 100, 600, 700), NO)];
    NSDictionary *initial = single(source);
    assert([initial[@"current"] isEqual:initial[@"original"]] && ![initial[@"can_restore"] boolValue]);
    editor.focused = second;
    commit(left, BC_MISSING);
    assert(!first.writes && !second.writes);
    editor.focused = first;
    single(source);
    commit(left, BC_SUCCESS);
    assert([single(source)[@"can_restore"] boolValue]);
    commit(right, BC_SUCCESS);
    editor.focused = second;
    assert(![single(source)[@"can_restore"] boolValue]);
    commit(left, BC_SUCCESS);
    editor.focused = first;
    assert([single(source)[@"original"] isEqual:frame_json(original)]);
    commit(@[placement(original, YES)], BC_SUCCESS);
    assert(CGRectEqualToRect(first.frame, original) && ![single(source)[@"can_restore"] boolValue]);
    assert(bloodcast_mac_window_cancel());
    editor.focused = second;
    assert([single(source)[@"can_restore"] boolValue]);
    Owner *replacement = owner(1, @"Editor");
    replacement.focused = second;
    source.applications = @[replacement];
    commit(right, BC_MISSING);
    assert(![single(source)[@"can_restore"] boolValue]);
    second.frame = original;
    commit(right, BC_MISSING);
    assert(start(source, BC_FULLSCREEN, @[]));
    wait_status(BC_SUCCESS);
    assert(second.fullscreen && start(source, BC_FULLSCREEN, @[]));
    wait_status(BC_SUCCESS);
    assert(!second.fullscreen);
    assert(start(source, BC_PREVIOUS_SPACE, @[]));
    wait_status(BC_SUCCESS);
    assert(source.key == 123 && start(source, BC_NEXT_SPACE, @[]));
    wait_status(BC_SUCCESS);
    assert(source.key == 124);
}

static void test_history(void) {
    FakeWindows *source = fixture();
    Owner *editor = source.applications[0];
    Window *first = editor.focused;
    CGRect original = first.frame;
    single(source);
    commit(@[placement(original, NO)], BC_SUCCESS);
    assert(!first.writes && ![single(source)[@"can_restore"] boolValue]);
    first.refuseMove = YES;
    commit(@[placement(CGRectMake(-800, 0, 500, 400), NO)], BC_PARTIAL);
    assert([single(source)[@"original"] isEqual:frame_json(original)]);
    first.refuseMove = NO;
    commit(@[placement(original, YES)], BC_SUCCESS);
    for (unsigned i = 0; i <= BC_HISTORY; ++i) {
        if (i) editor.focused = [Window new];
        editor.focused.frame = original;
        single(source);
        commit(@[placement(CGRectMake(0, 50, 640, 480), NO)], BC_SUCCESS);
    }
    assert([single(source)[@"can_restore"] boolValue]);
    assert(bloodcast_mac_window_cancel());
    editor.focused = first;
    assert(![single(source)[@"can_restore"] boolValue]);
    assert(bloodcast_mac_window_cancel());
}

static void test_rooms(void) {
    FakeWindows *source = fixture();
    Owner *a = source.applications[0], *b = source.applications[1], *other = source.applications[2];
    Owner *finder = owner(4, @"Finder"), *launcher = owner(0, @"Self"), *helper = owner(5, @"Helper");
    finder.bundleIdentifier = @"com.apple.finder";
    helper.activationPolicy = NSApplicationActivationPolicyAccessory;
    source.applications = @[a, b, finder, other, launcher, helper];
    NSArray *paths = @[b.path, a.path];
    NSArray *rows = @[placement(CGRectMake(0, 50, 640, 480), NO),
                      placement(CGRectMake(640, 50, 640, 480), NO)];
    assert(start(source, BC_ROOM, @[a.path, @"/Missing.app"]));
    wait_status(BC_MISSING);
    assert(!a.focused.writes && !other.hidden);

    // Launch completion order differs from the layout. First window appears late.
    source.misses = 1;
    source.delay = b.path;
    assert(start(source, BC_ROOM, paths));
    NSArray *windows = snapshot()[@"windows"];
    assert([windows[0][@"current"] isEqual:frame_json(b.focused.frame)]);
    assert([windows[1][@"current"] isEqual:frame_json(a.focused.frame)]);
    a.terminated = YES;
    commit(rows, BC_MISSING);
    assert(!b.focused.writes && !other.hidden);
    a.terminated = NO;
    b.focused.refuseMove = YES;
    assert(start(source, BC_ROOM, paths));
    snapshot();
    commit(rows, BC_FAILURE);
    assert(!a.focused.writes && !other.hidden);

    b.focused.refuseMove = NO;
    a.focused.refuseMove = YES;
    assert(start(source, BC_ROOM, paths));
    snapshot();
    commit(rows, BC_PARTIAL);
    assert(!other.hidden && b.focused.frame.origin.x == 0);
    a.focused.refuseMove = NO;
    assert(start(source, BC_LAYOUT, paths));
    windows = snapshot()[@"windows"];
    assert([windows[0][@"can_restore"] boolValue] && ![windows[1][@"can_restore"] boolValue]);
    commit(rows, BC_SUCCESS);
    assert(!other.hidden && a.focused.frame.origin.x == 640);

    a.focused.ignoreResize = YES;
    assert(start(source, BC_ROOM, paths));
    snapshot();
    commit(@[rows[0], placement(CGRectMake(640, 50, 600, 450), NO)], BC_FAILURE);
    assert(!other.hidden);
    a.focused.ignoreResize = NO;
    other.refuseHide = YES;
    assert(start(source, BC_ROOM, paths));
    snapshot();
    commit(rows, BC_PARTIAL);
    other.refuseHide = NO;
    assert(start(source, BC_ROOM, paths));
    snapshot();
    commit(rows, BC_SUCCESS);
    assert(other.hidden && !finder.hidden && !launcher.hidden && !helper.hidden && !a.hidden && !b.hidden);
}

static void test_cancel(void) {
    FakeWindows *source = fixture();
    Owner *editor = source.applications[0];
    source.delay = editor.path;
    assert(start(source, BC_LAYOUT, @[editor.path]));
    dispatch_sync(window_queue(), ^{ window_job.deadline = 0; });
    wait_status(BC_MISSING);
    source.pending();
    assert(!editor.focused.writes && bloodcast_mac_window_cancel());

    single(source);
    dispatch_semaphore_t entered = dispatch_semaphore_create(0), release = dispatch_semaphore_create(0);
    source.onRead = ^{
        dispatch_semaphore_signal(entered);
        assert(!dispatch_semaphore_wait(release, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)));
    };
    unsigned before = signals;
    assert(apply(@[placement(CGRectMake(0, 50, 500, 500), NO)]));
    assert(!dispatch_semaphore_wait(entered, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)));
    assert(bloodcast_mac_window_cancel() && !bloodcast_mac_window_status() && !bloodcast_mac_window_length());
    dispatch_semaphore_signal(release);
    dispatch_sync(window_queue(), ^{});
    source.onRead = nil;
    assert(!editor.focused.writes && signals == before);
    // A queued ready signal from an old job must not overwrite its successor.
    assert(start(source, 1, @[]));
    dispatch_sync(window_queue(), ^{});
    assert(bloodcast_mac_window_cancel());
    source.screens = @[];
    assert(start(source, 1, @[]));
    wait_status(BC_FAILURE);
    assert(signals == before + 1);
    assert(bloodcast_mac_window_cancel() && !bloodcast_mac_window_cancel());
}

int main(void) {
    @autoreleasepool {
        test_validation();
        test_identity();
        test_history();
        test_rooms();
        test_cancel();
        puts("Bloodcast offscreen window arrangement tests passed");
    }
    return 0;
}
