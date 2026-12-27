#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <unistd.h>

extern void bloodcast_mac_window_signal(void);

enum { BC_SINGLE = 1, BC_LAYOUT, BC_ROOM, BC_FULLSCREEN, BC_PREVIOUS_SPACE, BC_NEXT_SPACE };
enum { BC_READY = 1, BC_SUCCESS, BC_DENIED, BC_FAILURE, BC_MISSING, BC_PARTIAL };
enum { BC_MAX_SLOTS = 32, BC_HISTORY = 64, BC_POINT_LIMIT = 1 << 20 };

static BOOL valid_frame(CGRect r) {
    return fabs(r.origin.x) <= BC_POINT_LIMIT && fabs(r.origin.y) <= BC_POINT_LIMIT &&
        r.size.width > 0 && r.size.width <= BC_POINT_LIMIT && r.size.height > 0 && r.size.height <= BC_POINT_LIMIT;
}

static NSDictionary *frame_json(CGRect r) {
    return @{@"x": @(lround(r.origin.x)), @"y": @(lround(r.origin.y)),
             @"w": @(lround(r.size.width)), @"h": @(lround(r.size.height))};
}

static BOOL set_ax_value(id element, CFStringRef key, AXValueType type, const void *value) {
    AXValueRef boxed = AXValueCreate(type, value);
    if (!boxed) return NO;
    AXError err = AXUIElementSetAttributeValue((__bridge AXUIElementRef)element, key, boxed);
    CFRelease(boxed);
    return err == kAXErrorSuccess;
}

// The fake source replaces every interaction with the desktop.
@interface BCWindowSource : NSObject
@end
@implementation BCWindowSource
- (BOOL)trusted { return AXIsProcessTrusted(); }
- (NSArray *)screens { return NSScreen.screens; }
- (NSArray *)applications { return NSWorkspace.sharedWorkspace.runningApplications; }
- (NSRunningApplication *)owner:(pid_t)pid {
    return [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
}
- (void)open:(NSString *)path completion:(void (^)(NSRunningApplication *))completion {
    NSURL *url = [NSURL fileURLWithPath:path isDirectory:YES];
    NSWorkspaceOpenConfiguration *config = NSWorkspaceOpenConfiguration.configuration;
    config.promptsUserIfNeeded = NO;
    config.addsToRecentItems = NO;
    config.activates = YES;
    [NSWorkspace.sharedWorkspace openApplicationAtURL:url configuration:config
        completionHandler:^(NSRunningApplication *app, NSError *error) {
            // Launch Services can return a running copy from a different bundle.
            NSURL *actual = app.bundleURL;
            BOOL matches = [actual.path isEqual:path] || [actual.fileReferenceURL isEqual:url.fileReferenceURL];
            completion(!error && matches ? app : nil);
        }];
}
- (id)focused:(pid_t)pid {
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    if (!app) return nil;
    CFTypeRef window = NULL;
    if (AXUIElementSetMessagingTimeout(app, 0.12f) == kAXErrorSuccess)
        AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute, &window);
    CFRelease(app);
    id element = CFBridgingRelease(window);
    pid_t owner = 0;
    if (!window || CFGetTypeID(window) != AXUIElementGetTypeID() ||
        AXUIElementGetPid(window, &owner) != kAXErrorSuccess || owner != pid ||
        AXUIElementSetMessagingTimeout(window, 0.12f) != kAXErrorSuccess) return nil;
    return element;
}
- (CGRect)frame:(id)element {
    NSArray *keys = @[(__bridge id)kAXRoleAttribute, (__bridge id)kAXPositionAttribute, (__bridge id)kAXSizeAttribute];
    CFArrayRef values = NULL;
    if (AXUIElementCopyMultipleAttributeValues((__bridge AXUIElementRef)element,
            (__bridge CFArrayRef)keys, 0, &values) != kAXErrorSuccess) return CGRectNull;
    NSArray *attrs = CFBridgingRelease(values);
    if (attrs.count != 3 || ![attrs[0] isEqual:(__bridge id)kAXWindowRole]) return CGRectNull;
    AXValueRef position = (__bridge AXValueRef)attrs[1], size = (__bridge AXValueRef)attrs[2];
    CGRect r;
    if (CFGetTypeID(position) != AXValueGetTypeID() || CFGetTypeID(size) != AXValueGetTypeID() ||
        !AXValueGetValue(position, kAXValueCGPointType, &r.origin) ||
        !AXValueGetValue(size, kAXValueCGSizeType, &r.size)) return CGRectNull;
    return CGRectMake(round(r.origin.x), round(r.origin.y), round(r.size.width), round(r.size.height));
}
- (BOOL)resize:(id)element size:(CGSize)size {
    return set_ax_value(element, kAXSizeAttribute, kAXValueCGSizeType, &size);
}
- (BOOL)move:(id)element point:(CGPoint)point {
    return set_ax_value(element, kAXPositionAttribute, kAXValueCGPointType, &point);
}
- (NSNumber *)fullscreen:(id)element {
    CFTypeRef value = NULL;
    if (AXUIElementCopyAttributeValue((__bridge AXUIElementRef)element,
            CFSTR("AXFullScreen"), &value) != kAXErrorSuccess) return nil;
    NSNumber *flag = CFBridgingRelease(value);
    return flag && CFGetTypeID(value) == CFBooleanGetTypeID() ? flag : nil;
}
- (BOOL)setFullscreen:(id)element enabled:(BOOL)enabled {
    return AXUIElementSetAttributeValue((__bridge AXUIElementRef)element, CFSTR("AXFullScreen"),
        enabled ? kCFBooleanTrue : kCFBooleanFalse) == kAXErrorSuccess;
}
- (BOOL)space:(CGKeyCode)key {
    CGEventRef down = CGEventCreateKeyboardEvent(NULL, key, true);
    CGEventRef up = CGEventCreateKeyboardEvent(NULL, key, false);
    BOOL ok = down && up;
    if (ok) {
        CGEventSetFlags(down, kCGEventFlagMaskControl);
        CGEventSetFlags(up, kCGEventFlagMaskControl);
        CGEventPost(kCGHIDEventTap, down);
        CGEventPost(kCGHIDEventTap, up);
    }
    if (down) CFRelease(down);
    if (up) CFRelease(up);
    return ok;
}
@end

@interface BCWindowTarget : NSObject
@property(nonatomic, strong) NSRunningApplication *owner;
@property(nonatomic) pid_t pid;
@property(nonatomic, strong) id element;
@property(nonatomic) CGRect current, original;
@property(nonatomic) BOOL canRestore;
@end
@implementation BCWindowTarget
@end

@interface BCWindowJob : NSObject
@property(atomic) BOOL cancelled;
@property(nonatomic) uint64_t mode, status;
@property(nonatomic) NSTimeInterval deadline;
@property(nonatomic, strong) BCWindowSource *source;
@property(nonatomic, strong) NSArray<BCWindowTarget *> *targets;
@property(nonatomic, strong) NSArray *screens;
@property(nonatomic, strong) NSData *json;
@end
@implementation BCWindowJob
@end

// Only main owns the active job and its published snapshot. AX and restore
// history stay on one queue, even when a cancelled call is still returning.
static BCWindowJob *window_job;
static NSMutableArray<BCWindowTarget *> *history;
static dispatch_queue_t window_queue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("co.thetylerreiff.Bloodcast.windows",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
        history = [NSMutableArray array];
    });
    return queue;
}

static BOOL live(BCWindowJob *job) {
    return !job.cancelled && NSProcessInfo.processInfo.systemUptime < job.deadline;
}

static BOOL same_owner(BCWindowJob *job, BCWindowTarget *t) {
    return t.pid > 0 && t.pid != getpid() && !t.owner.terminated && t.owner.processIdentifier == t.pid &&
        [[job.source owner:t.pid] isEqual:t.owner];
}

static BCWindowTarget *saved_window(BCWindowTarget *t) {
    for (BCWindowTarget *entry in history)
        if (entry.pid == t.pid && [entry.owner isEqual:t.owner] && [entry.element isEqual:t.element]) return entry;
    return nil;
}

static NSArray *visible_screens(BCWindowSource *source) {
    NSArray<NSScreen *> *screens = [source screens];
    if (!screens.count) return nil;
    CGFloat top = NSMaxY(screens.firstObject.frame);
    NSMutableArray *result = [NSMutableArray array];
    for (NSScreen *screen in screens) {
        NSRect r = screen.visibleFrame;
        r.origin.y = top - NSMaxY(r);
        if (!valid_frame(r)) return nil;
        [result addObject:frame_json(r)];
    }
    return result;
}

static void publish(BCWindowJob *job, uint64_t status) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (job != window_job) return;
        job.status = status;
        if (status == BC_READY) {
            job.screens = visible_screens(job.source);
            NSMutableArray *windows = [NSMutableArray array];
            for (BCWindowTarget *t in job.targets)
                [windows addObject:@{@"current": frame_json(t.current), @"original": frame_json(t.original),
                                     @"can_restore": @(t.canRestore)}];
            if (job.screens) job.json = [NSJSONSerialization dataWithJSONObject:
                @{@"screens": job.screens, @"windows": windows} options:0 error:nil];
            if (!job.json) job.status = BC_FAILURE;
        }
        bloodcast_mac_window_signal();
    });
}

// Workspace may finish launches out of order or never call back. Wait only
// for the unresolved slots, with one deadline shared by the entire layout.
static void measure(BCWindowJob *job) {
    if (job.cancelled) return;
    if (![job.source trusted]) return publish(job, BC_DENIED);
    NSMutableSet *owners = [NSMutableSet set];
    for (BCWindowTarget *t in job.targets) {
        if ([owners containsObject:@(t.pid)]) return publish(job, BC_MISSING);
        [owners addObject:@(t.pid)];
        if (t.element) continue;
        if (!live(job)) return publish(job, BC_MISSING);
        if (t.pid && !same_owner(job, t)) return publish(job, BC_MISSING);
        id element = t.pid ? [job.source focused:t.pid] : nil;
        if (element && job.mode == BC_FULLSCREEN) {
            NSNumber *flag = [job.source fullscreen:element];
            if (!flag || !same_owner(job, t) || ![[job.source focused:t.pid] isEqual:element])
                return publish(job, BC_FAILURE);
            if (![job.source trusted]) return publish(job, BC_DENIED);
            BOOL ok = live(job) && [job.source setFullscreen:element enabled:!flag.boolValue];
            return publish(job, ok ? BC_SUCCESS : BC_FAILURE);
        }
        CGRect frame = element ? [job.source frame:element] : CGRectNull;
        if (!valid_frame(frame)) {
            if (job.mode == BC_SINGLE || job.mode == BC_FULLSCREEN) return publish(job, BC_MISSING);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_MSEC), window_queue(), ^{
                measure(job);
            });
            return;
        }
        t.element = element;
        t.current = frame;
        BCWindowTarget *saved = saved_window(t);
        t.canRestore = saved != nil;
        t.original = saved ? saved.original : frame;
    }
    publish(job, BC_READY);
}

static void begin_window(BCWindowJob *job, pid_t pid, NSArray *paths) {
    if (!live(job)) return publish(job, BC_FAILURE);
    if (![job.source trusted]) return publish(job, BC_DENIED);
    if (job.mode == BC_PREVIOUS_SPACE || job.mode == BC_NEXT_SPACE) {
        BOOL ok = live(job) && [job.source space:job.mode == BC_PREVIOUS_SPACE ? 123 : 124];
        return publish(job, ok ? BC_SUCCESS : BC_FAILURE);
    }
    if (!paths.count) {
        BCWindowTarget *t = [BCWindowTarget new];
        t.pid = pid;
        t.owner = [job.source owner:pid];
        job.targets = @[t];
    } else {
        NSMutableArray *targets = [NSMutableArray array];
        for (NSString *path in paths) {
            if (!live(job)) return publish(job, BC_FAILURE);
            BCWindowTarget *t = [BCWindowTarget new];
            [targets addObject:t];
            [job.source open:path completion:^(NSRunningApplication *app) {
                dispatch_async(window_queue(), ^{
                    t.owner = app;
                    t.pid = app.processIdentifier ?: -1;
                });
            }];
        }
        job.targets = targets;
    }
    measure(job);
}

static NSArray *window_array(const uint8_t *bytes, size_t len) {
    if (!bytes || !len || len > 65536 || memchr(bytes, 0, len)) return nil;
    NSData *data = [NSData dataWithBytes:bytes length:len];
    id array = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [array isKindOfClass:NSArray.class] && [array count] <= BC_MAX_SLOTS ? array : nil;
}

static uint64_t start_window(uint64_t mode, uint64_t pid, const uint8_t *bytes, size_t len, BCWindowSource *source) {
    if (mode < BC_SINGLE || mode > BC_NEXT_SPACE || (window_job && window_job.status <= BC_READY)) return 0;
    if ((mode == BC_SINGLE || mode == BC_FULLSCREEN) && (!pid || pid > INT32_MAX || pid == (uint64_t)getpid())) return 0;
    NSArray *paths = len ? window_array(bytes, len) : @[];
    if (!paths || (paths.count > 0) != (mode == BC_LAYOUT || mode == BC_ROOM)) return 0;
    if ([NSSet setWithArray:paths].count != paths.count) return 0;
    for (NSString *path in paths) {
        if (![path isKindOfClass:NSString.class] || ![path hasPrefix:@"/"] ||
            ![path.pathExtension.lowercaseString isEqual:@"app"] || [path containsString:@"\0"] ||
            [path.pathComponents containsObject:@".."] || [path.pathComponents containsObject:@"."] ||
            [path isEqual:NSBundle.mainBundle.bundlePath]) return 0;
    }
    BCWindowJob *job = [BCWindowJob new];
    job.mode = mode;
    job.source = source;
    job.deadline = NSProcessInfo.processInfo.systemUptime + (paths.count ? 6 : 2);
    window_job = job;
    dispatch_async(window_queue(), ^{ begin_window(job, (pid_t)pid, paths); });
    return 1;
}

uint64_t bloodcast_mac_window_start(uint64_t mode, uint64_t pid, const uint8_t *paths, size_t len) {
    return start_window(mode, pid, paths, len, [BCWindowSource new]);
}

uint64_t bloodcast_mac_window_cancel(void) {
    if (!window_job) return 0;
    window_job.cancelled = YES;
    window_job = nil;
    return 1;
}

uint64_t bloodcast_mac_window_status(void) { return window_job.status; }
uint64_t bloodcast_mac_window_length(void) { return window_job.json.length; }
uint64_t bloodcast_mac_window_read(uint8_t *out, size_t cap) {
    NSData *data = window_job.json;
    if (!data.length || !out || data.length > cap) return 0;
    memcpy(out, data.bytes, data.length);
    return data.length;
}

static CGRect requested_frame(NSDictionary *row) {
    return CGRectMake([row[@"x"] doubleValue], [row[@"y"] doubleValue],
                      [row[@"w"] doubleValue], [row[@"h"] doubleValue]);
}

static BOOL valid_request(BCWindowJob *job, BCWindowTarget *t, NSDictionary *row) {
    if (![row isKindOfClass:NSDictionary.class] || !row[@"restore"] ||
        CFGetTypeID((__bridge CFTypeRef)row[@"restore"]) != CFBooleanGetTypeID()) return NO;
    for (NSString *key in @[@"x", @"y", @"w", @"h"]) {
        NSNumber *n = row[key];
        if (![n isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)n) == CFBooleanGetTypeID() ||
            CFNumberIsFloatType((__bridge CFNumberRef)n)) return NO;
    }
    CGRect frame = requested_frame(row);
    if (!valid_frame(frame)) return NO;
    // Blood can fit a saved frame to the remaining displays after a disconnect.
    if ([row[@"restore"] boolValue] && !t.canRestore) return NO;
    for (NSDictionary *screen in job.screens)
        if (CGRectIntersectsRect(frame, requested_frame(screen))) return YES;
    return NO;
}

static BOOL still_focused(BCWindowJob *job, BCWindowTarget *t) {
    return live(job) && same_owner(job, t) && [[job.source focused:t.pid] isEqual:t.element];
}

static BOOL unchanged(BCWindowJob *job, BCWindowTarget *t) {
    return live(job) && same_owner(job, t) && CGRectEqualToRect([job.source frame:t.element], t.current) &&
        still_focused(job, t);
}

static uint64_t hide_others(BCWindowJob *job) {
    if (![job.source trusted]) return BC_PARTIAL;
    NSMutableSet *members = [NSMutableSet set];
    for (BCWindowTarget *t in job.targets) {
        if (!still_focused(job, t)) return BC_PARTIAL;
        [members addObject:@(t.pid)];
    }
    for (NSRunningApplication *app in [job.source applications]) {
        pid_t pid = app.processIdentifier;
        if (pid <= 0 || pid == getpid() || app.terminated || app.hidden ||
            app.activationPolicy != NSApplicationActivationPolicyRegular ||
            [app.bundleIdentifier isEqual:@"com.apple.finder"] || [members containsObject:@(pid)]) continue;
        if (!live(job) || ![app hide]) return BC_PARTIAL;
    }
    return BC_SUCCESS;
}

static uint64_t apply_frames(BCWindowJob *job, NSArray *rows) {
    if (![job.source trusted]) return BC_DENIED;
    // Preflight the entire snapshot before changing even the first window.
    if (job.targets.count > 1)
        for (BCWindowTarget *t in job.targets)
            if (!unchanged(job, t)) return BC_MISSING;
    BOOL changed = NO;
    NSUInteger index = 0;
    for (BCWindowTarget *t in job.targets) {
        NSDictionary *row = rows[index++];
        CGRect goal = requested_frame(row);
        if (!unchanged(job, t)) return changed ? BC_PARTIAL : BC_MISSING;
        if (![job.source trusted]) return changed ? BC_PARTIAL : BC_DENIED;
        if (!live(job)) return changed ? BC_PARTIAL : BC_FAILURE;
        // Shrink before moving to a smaller display and grow on the destination.
        CGSize interim = CGSizeMake(MIN(goal.size.width, t.current.size.width),
                                    MIN(goal.size.height, t.current.size.height));
        BOOL move = !CGPointEqualToPoint(goal.origin, t.current.origin);
        if (!move) interim = goal.size;
        BOOL ok = CGSizeEqualToSize(interim, t.current.size) || [job.source resize:t.element size:interim];
        if (ok && move) ok = live(job) && [job.source move:t.element point:goal.origin];
        if (ok && !CGSizeEqualToSize(interim, goal.size))
            ok = live(job) && [job.source resize:t.element size:goal.size];
        // AX setters can succeed even when an app clamps or ignores the frame.
        CGRect actual = [job.source frame:t.element];
        BOOL moved = valid_frame(actual) ? !CGRectEqualToRect(actual, t.current)
                                         : ok && !CGRectEqualToRect(goal, t.current);
        BOOL success = ok && CGRectEqualToRect(actual, goal);
        BCWindowTarget *saved = saved_window(t);
        if (success && [row[@"restore"] boolValue]) {
            if (saved) [history removeObjectIdenticalTo:saved];
        } else if (moved && !saved) {
            if (history.count == BC_HISTORY) [history removeObjectAtIndex:0];
            [history addObject:t];
        }
        changed |= moved;
        if (!success) return changed ? BC_PARTIAL : BC_FAILURE;
    }
    return job.mode == BC_ROOM ? hide_others(job) : BC_SUCCESS;
}

uint64_t bloodcast_mac_window_apply(const uint8_t *json, size_t len) {
    BCWindowJob *job = window_job;
    if (job.status != BC_READY) return 0;
    NSArray *rows = window_array(json, len);
    if (rows.count != job.targets.count) return 0;
    for (NSUInteger i = 0; i < rows.count; ++i)
        if (!valid_request(job, job.targets[i], rows[i])) return 0;
    if (![job.screens isEqual:visible_screens(job.source)]) return 0;
    job.status = 0;
    job.json = nil;
    job.deadline = NSProcessInfo.processInfo.systemUptime + 4;
    dispatch_async(window_queue(), ^{
        if (!job.cancelled) publish(job, apply_frames(job, rows));
    });
    return 1;
}
