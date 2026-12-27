#import <CoreServices/CoreServices.h>
#import <Foundation/Foundation.h>

// The host wakes Blood through its pipe. All filtering and debouncing stays off
// the launcher thread, including during large copies into an application bundle.
extern void bloodcast_mac_apps_changed(void);

static FSEventStreamRef apps_stream;
static NSSet<NSString *> *apps_roots;
static dispatch_source_t apps_timer;

static dispatch_queue_t apps_queue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("co.thetylerreiff.Bloodcast.apps",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    });
    return queue;
}

// FSEvents reports physical paths (including /private for /var or /tmp). Resolve
// the existing prefix even when a user's Applications directory is still absent.
static NSString *physical_app_root(NSString *path) {
    NSString *normalized = path.stringByStandardizingPath;
    NSString *prefix = normalized;
    char physical[PATH_MAX];
    while (!realpath(prefix.fileSystemRepresentation, physical)) {
        if (prefix.length <= 1) return nil;
        prefix = prefix.stringByDeletingLastPathComponent;
    }
    NSString *base = [NSFileManager.defaultManager stringWithFileSystemRepresentation:physical
                                                                              length:strlen(physical)];
    return [base stringByAppendingPathComponent:[normalized substringFromIndex:prefix.length]];
}

static NSSet<NSString *> *parse_app_roots(const uint8_t *bytes, size_t len) {
    if (!bytes || !len) return nil;
    NSData *data = [NSData dataWithBytes:bytes length:len];
    id paths = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![paths isKindOfClass:NSArray.class]) return nil;
    NSMutableSet *roots = [NSMutableSet set];
    for (NSString *path in paths) {
        if (![path isKindOfClass:NSString.class] || ![path hasPrefix:@"/"] ||
            [path containsString:@"\0"] || [path.pathComponents containsObject:@".."]) return nil;
        NSString *root = physical_app_root(path);
        if (root.length <= 1) return nil;
        [roots addObject:root];
    }
    return roots.copy;
}

// Match core.discover_apps: bundles in a root or one visible subfolder.
// A whole subfolder can arrive or disappear in a single rename notification.
static bool app_catalog_event(NSSet<NSString *> *roots, NSString *path, FSEventStreamEventFlags flags) {
    const FSEventStreamEventFlags rescan = kFSEventStreamEventFlagMustScanSubDirs |
        kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped |
        kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagRootChanged |
        kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount;
    if (flags & rescan) return true; // A dropped batch can have "/" for its only path.
    const FSEventStreamEventFlags change = kFSEventStreamEventFlagItemCreated |
        kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed |
        kFSEventStreamEventFlagItemCloned;
    if (flags && !(flags & change)) return false;
    if ([roots containsObject:path]) return true;
    bool bundle = [path.pathExtension.lowercaseString isEqualToString:@"app"];
    if (!bundle && flags && !(flags & kFSEventStreamEventFlagItemIsDir)) return false;
    NSString *parent = path.stringByDeletingLastPathComponent;
    if ([roots containsObject:parent]) return bundle || ![path.lastPathComponent hasPrefix:@"."];
    return bundle && [roots containsObject:parent.stringByDeletingLastPathComponent] &&
        ![parent.lastPathComponent hasPrefix:@"."] && ![parent.pathExtension.lowercaseString isEqualToString:@"app"];
}

static void app_events(ConstFSEventStreamRef stream, void *info, size_t count, void *paths,
                       const FSEventStreamEventFlags flags[], const FSEventStreamEventId ids[]) {
    (void)info;
    (void)ids;
    if (stream != apps_stream) return;
    @autoreleasepool {
        NSArray *batch = (__bridge NSArray *)paths;
        for (size_t i = 0; i < count; ++i) {
            if (!app_catalog_event(apps_roots, batch[i], flags[i])) continue;
            dispatch_source_set_timer(apps_timer, dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC),
                                      DISPATCH_TIME_FOREVER, 20 * NSEC_PER_MSEC);
            break;
        }
    }
}

// Only touched on apps_queue, serialized with stream callbacks and the timer.
static void stop_app_watch(void) {
    if (!apps_stream) return;
    dispatch_source_cancel(apps_timer);
    apps_timer = nil;
    FSEventStreamStop(apps_stream);
    FSEventStreamInvalidate(apps_stream);
    FSEventStreamRelease(apps_stream);
    apps_stream = NULL;
    apps_roots = nil;
}

uint64_t bloodcast_mac_watch_apps(const uint8_t *roots_json, size_t len) {
    @autoreleasepool {
        NSSet *roots = parse_app_roots(roots_json, len);
        if (!roots.count) return 0;
        __block bool watching = false;
        dispatch_sync(apps_queue(), ^{
            if ([apps_roots isEqualToSet:roots]) {
                watching = true;
                return;
            }
            FSEventStreamRef stream = FSEventStreamCreate(NULL, app_events, NULL,
                (__bridge CFArrayRef)roots.allObjects, kFSEventStreamEventIdSinceNow, 0.15,
                kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents |
                kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer);
            if (!stream) return;
            FSEventStreamSetDispatchQueue(stream, apps_queue());
            if (!FSEventStreamStart(stream)) {
                FSEventStreamInvalidate(stream);
                FSEventStreamRelease(stream);
                return;
            }
            stop_app_watch();
            apps_stream = stream;
            apps_roots = roots;
            apps_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, apps_queue());
            dispatch_source_set_event_handler(apps_timer, ^{ bloodcast_mac_apps_changed(); });
            dispatch_activate(apps_timer);
            watching = true;
        });
        return watching;
    }
}

uint64_t bloodcast_mac_unwatch_apps(void) {
    dispatch_sync(apps_queue(), ^{ stop_app_watch(); });
    return 1;
}
