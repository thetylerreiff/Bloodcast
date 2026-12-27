#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <unistd.h>

extern void bloodcast_mac_access_signal(uint64_t action);

enum { BC_WINDOWS = 1, BC_MENUS = 2, BC_ACCESS_READY = 30, BC_ACCESS_FAILED = 31 };
enum { BC_ACCESS_OK = 1, BC_ACCESS_DENIED = 2, BC_ACCESS_ERROR = 3 };
enum { BC_MAX_RESULTS = 512, BC_MAX_NODES = 1500, BC_MAX_DEPTH = 12 };

@interface BCAccessNode : NSObject
@property(nonatomic, copy) NSString *role, *title;
@property(nonatomic, strong) NSNumber *enabled;
@property(nonatomic, strong) NSArray *children;
@property(nonatomic) BOOL minimized;
@end
@implementation BCAccessNode
@end

// All lookups and mutations of other applications are isolated here. The test
// harness supplies an in-memory implementation and never requests AX access.
@interface BCAccessSource : NSObject
@end
@implementation BCAccessSource
- (BOOL)trusted { return AXIsProcessTrusted(); }
- (NSArray *)applications { return NSWorkspace.sharedWorkspace.runningApplications; }
- (NSRunningApplication *)owner:(pid_t)pid {
    return [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
}
- (NSArray *)roots:(pid_t)pid mode:(uint64_t)mode {
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    if (!app) return nil;
    NSArray *roots = nil;
    if (AXUIElementSetMessagingTimeout(app, 0.12f) == kAXErrorSuccess) {
        if (mode == BC_WINDOWS) {
            CFArrayRef windows = NULL;
            AXError err = AXUIElementCopyAttributeValues(app, kAXWindowsAttribute, 0, BC_MAX_RESULTS, &windows);
            if (err == kAXErrorSuccess) roots = CFBridgingRelease(windows);
            if (err == kAXErrorNoValue) roots = @[];
        } else {
            CFTypeRef bar = NULL;
            if (AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute, &bar) == kAXErrorSuccess && bar)
                roots = @[CFBridgingRelease(bar)];
        }
    }
    CFRelease(app);
    return roots;
}
- (BCAccessNode *)inspect:(id)element pid:(pid_t)pid mode:(uint64_t)mode {
    AXUIElementRef ref = (__bridge AXUIElementRef)element;
    pid_t owner = 0;
    if (!ref || CFGetTypeID(ref) != AXUIElementGetTypeID() ||
        AXUIElementGetPid(ref, &owner) != kAXErrorSuccess || owner != pid ||
        AXUIElementSetMessagingTimeout(ref, 0.12f) != kAXErrorSuccess) return nil;
    // One IPC per node. Never request a window's children or document contents.
    NSArray *keys = mode == BC_WINDOWS
        ? @[(__bridge id)kAXRoleAttribute, (__bridge id)kAXTitleAttribute, (__bridge id)kAXMinimizedAttribute]
        : @[(__bridge id)kAXRoleAttribute, (__bridge id)kAXTitleAttribute,
            (__bridge id)kAXEnabledAttribute, (__bridge id)kAXChildrenAttribute];
    CFArrayRef values = NULL;
    if (AXUIElementCopyMultipleAttributeValues(ref, (__bridge CFArrayRef)keys, 0, &values) != kAXErrorSuccess)
        return nil;
    NSArray *attrs = CFBridgingRelease(values);
    if (attrs.count != keys.count || ![attrs[0] isKindOfClass:NSString.class]) return nil;
    BCAccessNode *node = [BCAccessNode new];
    node.role = attrs[0];
    node.title = [attrs[1] isKindOfClass:NSString.class]
        ? [attrs[1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : @"";
    if (mode == BC_WINDOWS) {
        node.minimized = [attrs[2] isEqual:@YES];
    } else {
        if ([attrs[2] isKindOfClass:NSNumber.class]) node.enabled = attrs[2];
        if ([attrs[3] isKindOfClass:NSArray.class]) node.children = attrs[3];
        else if (attrs[3] != NSNull.null) {
            // A failed submenu lookup must never turn a parent into a command.
            AXValueRef error = (__bridge AXValueRef)attrs[3];
            AXError code;
            if (CFGetTypeID(error) != AXValueGetTypeID() || !AXValueGetValue(error, kAXValueAXErrorType, &code) ||
                (code != kAXErrorAttributeUnsupported && code != kAXErrorNoValue)) return nil;
        }
    }
    return node;
}
- (BOOL)restore:(id)element {
    return AXUIElementSetAttributeValue((__bridge AXUIElementRef)element, kAXMinimizedAttribute,
                                        kCFBooleanFalse) == kAXErrorSuccess;
}
- (BOOL)perform:(id)element mode:(uint64_t)mode {
    AXUIElementRef ref = (__bridge AXUIElementRef)element;
    return AXUIElementSetMessagingTimeout(ref, 0.5f) == kAXErrorSuccess &&
        AXUIElementPerformAction(ref, mode == BC_WINDOWS ? kAXRaiseAction : kAXPressAction) == kAXErrorSuccess;
}
@end

@interface BCAccessTarget : NSObject
@property(nonatomic, strong) NSRunningApplication *owner;
@property(nonatomic) pid_t pid;
@property(nonatomic, strong) id element;
@property(nonatomic, copy) NSString *title;
@end
@implementation BCAccessTarget
@end

@interface BCAccessJob : NSObject
@property(atomic) BOOL cancelled;
@property(nonatomic) uint64_t mode, status;
@property(nonatomic) NSUInteger visited;
@property(nonatomic) NSTimeInterval deadline;
@property(nonatomic, strong) BCAccessSource *source;
@property(nonatomic, strong) NSData *json;
@property(nonatomic, strong) NSDictionary<NSNumber *, BCAccessTarget *> *targets;
@end
@implementation BCAccessJob
@end

// Only main publishes or consumes a snapshot. One worker owns the AX calls, so
// refreshing a sluggish app cannot start overlapping scans of the same tree.
static BCAccessJob *access_jobs[3];
static dispatch_queue_t access_queue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("co.thetylerreiff.Bloodcast.access",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    });
    return queue;
}

static BCAccessJob *access_job(uint64_t mode) {
    return mode == BC_WINDOWS || mode == BC_MENUS ? access_jobs[mode] : nil;
}

static BOOL can_scan(BCAccessJob *job) {
    return !job.cancelled && job.visited < BC_MAX_NODES && NSProcessInfo.processInfo.systemUptime < job.deadline;
}

static BOOL menu_leaf(BCAccessNode *node) {
    return [node.role isEqual:(__bridge id)kAXMenuItemRole] && node.title.length &&
        node.enabled.boolValue && !node.children.count;
}

static void collect_nodes(BCAccessJob *job, NSRunningApplication *app, NSArray *elements, NSString *path,
                          NSUInteger depth, NSMutableArray *rows, NSMutableDictionary *targets) {
    if (depth > BC_MAX_DEPTH) return;
    for (id element in elements) {
        if (!can_scan(job) || rows.count >= BC_MAX_RESULTS) return;
        job.visited++;
        BCAccessNode *node = [job.source inspect:element pid:app.processIdentifier mode:job.mode];
        if (!node || node.title.length > 1024) continue;
        if (job.mode == BC_WINDOWS) {
            if (![node.role isEqual:(__bridge id)kAXWindowRole]) continue;
        } else {
            if ([node.enabled isEqual:@NO]) continue;
            if (node.children.count) {
                BOOL barItem = [node.role isEqual:(__bridge id)kAXMenuBarItemRole];
                BOOL item = [node.role isEqual:(__bridge id)kAXMenuItemRole];
                if (barItem && ([node.title isEqual:@"Apple"] || [node.title isEqual:@""])) continue;
                if (!barItem && !item && ![node.role isEqual:(__bridge id)kAXMenuBarRole] &&
                    ![node.role isEqual:(__bridge id)kAXMenuRole] && ![node.role isEqual:(__bridge id)kAXGroupRole]) continue;
                NSString *next = path;
                if ((barItem || item) && node.title.length)
                    next = path.length ? [NSString stringWithFormat:@"%@ › %@", path, node.title] : node.title;
                if (next.length <= 1024) collect_nodes(job, app, node.children, next, depth + 1, rows, targets);
                continue;
            }
            if (!menu_leaf(node) || !path.length) continue;
        }
        static uint64_t next_token;
        NSNumber *token = @(++next_token);
        BCAccessTarget *target = [BCAccessTarget new];
        target.owner = app;
        target.pid = app.processIdentifier;
        target.element = element;
        target.title = node.title;
        targets[token] = target;
        [rows addObject:@{@"token": token, @"title": node.title.length ? node.title : @"Untitled Window",
                          @"detail": path, @"app_path": app.bundleURL.path ?: @""}];
    }
}

static uint64_t enumerate_access(BCAccessJob *job, pid_t pid, NSMutableArray *rows, NSMutableDictionary *targets) {
    if (![job.source trusted]) return BC_ACCESS_DENIED;
    if (!can_scan(job)) return BC_ACCESS_ERROR;
    NSRunningApplication *preferred = pid > 0 ? [job.source owner:pid] : nil;
    if (job.mode == BC_MENUS && (!preferred || preferred.terminated || preferred.processIdentifier != pid))
        return BC_ACCESS_ERROR;
    NSMutableArray *apps = [NSMutableArray array];
    if (preferred) [apps addObject:preferred];
    if (job.mode == BC_WINDOWS && can_scan(job)) {
        for (NSRunningApplication *app in [job.source applications])
            if (![app isEqual:preferred]) [apps addObject:app];
    }
    BOOL attempted = NO, readable = NO;
    for (NSRunningApplication *app in apps) {
        if (!can_scan(job) || rows.count >= BC_MAX_RESULTS) break;
        if (app.terminated || app.processIdentifier <= 0 || app.processIdentifier == getpid()) continue;
        if (job.mode == BC_WINDOWS && app.activationPolicy != NSApplicationActivationPolicyRegular) continue;
        attempted = YES;
        NSArray *roots = [job.source roots:app.processIdentifier mode:job.mode];
        if (!roots) continue;
        readable = YES;
        NSString *name = app.localizedName ?: app.bundleURL.lastPathComponent.stringByDeletingPathExtension;
        collect_nodes(job, app, roots, job.mode == BC_MENUS ? @"" : (name ?: @"Application"), 0, rows, targets);
    }
    return (!attempted || readable) && (rows.count || can_scan(job)) ? BC_ACCESS_OK : BC_ACCESS_ERROR;
}

uint64_t bloodcast_mac_access_cancel(uint64_t mode) {
    BCAccessJob *job = access_job(mode);
    if (!job) return 0;
    job.cancelled = YES;
    access_jobs[mode] = nil;
    return 1;
}

static uint64_t start_access(uint64_t mode, uint64_t pid, BCAccessSource *source) {
    if (mode != BC_WINDOWS && mode != BC_MENUS) return 0;
    bloodcast_mac_access_cancel(mode);
    if (pid > INT32_MAX || (mode == BC_MENUS && (!pid || pid == (uint64_t)getpid()))) return 0;
    BCAccessJob *job = [BCAccessJob new];
    job.source = source;
    job.mode = mode;
    job.deadline = NSProcessInfo.processInfo.systemUptime + 2.5;
    access_jobs[mode] = job;
    dispatch_async(access_queue(), ^{
        @autoreleasepool {
            if (job.cancelled) return;
            NSMutableArray *rows = [NSMutableArray array];
            NSMutableDictionary *targets = [NSMutableDictionary dictionary];
            uint64_t status = can_scan(job) ? enumerate_access(job, (pid_t)pid, rows, targets) : BC_ACCESS_ERROR;
            if (job.cancelled) return;
            NSData *json = status == BC_ACCESS_OK ? [NSJSONSerialization dataWithJSONObject:rows options:0 error:nil] : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (job != access_job(mode)) return;
                job.status = status == BC_ACCESS_OK && !json ? BC_ACCESS_ERROR : status;
                job.json = json;
                if (json) job.targets = targets;
                bloodcast_mac_access_signal(BC_ACCESS_READY);
            });
        }
    });
    return 1;
}

uint64_t bloodcast_mac_access_start(uint64_t mode, uint64_t pid) {
    return start_access(mode, pid, [BCAccessSource new]);
}

uint64_t bloodcast_mac_access_status(uint64_t mode) { return access_job(mode).status; }
uint64_t bloodcast_mac_access_length(uint64_t mode) { return access_job(mode).json.length; }
uint64_t bloodcast_mac_access_read(uint64_t mode, uint8_t *out, size_t capacity) {
    BCAccessJob *job = access_job(mode);
    size_t n = job.json.length;
    if (!job.status || n > capacity || (n && !out)) return 0;
    if (n) memcpy(out, job.json.bytes, n);
    job.json = nil;
    job.status = 0;
    return n;
}

static BCAccessNode *valid_node(BCAccessJob *job, BCAccessTarget *target) {
    if (job.cancelled || target.owner.terminated || target.owner.processIdentifier != target.pid ||
        ![job.source trusted]) return nil;
    if (job.cancelled || ![[job.source owner:target.pid] isEqual:target.owner]) return nil;
    if (job.cancelled) return nil;
    BCAccessNode *node = [job.source inspect:target.element pid:target.pid mode:job.mode];
    if (job.mode == BC_WINDOWS) return [node.role isEqual:(__bridge id)kAXWindowRole] ? node : nil;
    return menu_leaf(node) && [node.title isEqual:target.title] ? node : nil;
}

// No second lookup by title, menu path or ordinal. Validate before changing
// focus and again once the owner is frontmost. Never retry an AX press.
static void activate_target(BCAccessJob *job, BCAccessTarget *target, unsigned attempt) {
    if (job.cancelled) return;
    NSRunningApplication *app = target.owner;
    BOOL ok = NO;
    if (app.active) {
        BCAccessNode *node = valid_node(job, target);
        if (node && !job.cancelled && app.active && (!node.minimized || [job.source restore:target.element]))
            ok = !job.cancelled && app.active && [job.source perform:target.element mode:job.mode];
    } else if (!app.terminated && attempt < 12 &&
               (attempt || (valid_node(job, target) && !job.cancelled && [app activateWithOptions:0]))) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 35 * NSEC_PER_MSEC), access_queue(), ^{
            activate_target(job, target, attempt + 1);
        });
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        if (job != access_job(job.mode)) return;
        access_jobs[job.mode] = nil;
        if (!ok) bloodcast_mac_access_signal(BC_ACCESS_FAILED);
    });
}

uint64_t bloodcast_mac_access_activate(uint64_t mode, uint64_t token) {
    BCAccessJob *job = access_job(mode);
    BCAccessTarget *target = job.targets[@(token)];
    if (!target) return 0;
    job.targets = nil;
    job.json = nil;
    job.status = 0;
    dispatch_async(access_queue(), ^{ activate_target(job, target, 0); });
    return 1;
}
