// A standalone FSEvents test. Only empty mock bundles in a unique temporary tree are touched.
#import "../apps_mac.m"
#import <assert.h>
#import <stdio.h>

static dispatch_semaphore_t changed;
void bloodcast_mac_apps_changed(void) {
    dispatch_semaphore_signal(changed);
}

static bool wait_for_change(unsigned millis) {
    return dispatch_semaphore_wait(changed, dispatch_time(DISPATCH_TIME_NOW, millis * NSEC_PER_MSEC)) == 0;
}

static bool watch(NSArray *roots) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:roots options:0 error:nil];
    return bloodcast_mac_watch_apps(json.bytes, json.length) != 0;
}

static void test_filter(void) {
    assert(!bloodcast_mac_watch_apps(NULL, 0));
    assert(!bloodcast_mac_watch_apps((const uint8_t *)"oops", 4));
    assert(!watch(@[]) && !watch(@[@42]) && !watch(@[@"relative"]));
    assert(!watch(@[@"/"]) && !watch(@[@"/tmp/../"]) && !watch(@[@"/bad\0path"]));
    NSSet *roots = [NSSet setWithObject:@"/TestRoots/Apps"];
    FSEventStreamEventFlags added = kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsDir;
    assert(app_catalog_event(roots, @"/TestRoots/Apps/A.app", added));
    assert(app_catalog_event(roots, @"/TestRoots/Apps/Tools/A.app", kFSEventStreamEventFlagItemRemoved));
    assert(app_catalog_event(roots, @"/TestRoots/Apps/Tools", kFSEventStreamEventFlagItemRenamed |
        kFSEventStreamEventFlagItemIsDir));
    assert(!app_catalog_event(roots, @"/TestRoots/AppsExtra/A.app", added));
    assert(!app_catalog_event(roots, @"/TestRoots/Apps/Tools/More/A.app", added));
    assert(!app_catalog_event(roots, @"/TestRoots/Apps/.staging/A.app", added));
    assert(!app_catalog_event(roots, @"/TestRoots/Apps/A.app/Helper.app", added));
    assert(!app_catalog_event(roots, @"/TestRoots/Apps/A.app/Contents/MacOS/A", added));
    assert(!app_catalog_event(roots, @"/TestRoots/Apps/A.app", kFSEventStreamEventFlagItemXattrMod));
    assert(!app_catalog_event(roots, @"/TestRoots/Apps/README", kFSEventStreamEventFlagItemCreated |
        kFSEventStreamEventFlagItemIsFile));
    assert(app_catalog_event(roots, @"/TestRoots/Apps", kFSEventStreamEventFlagRootChanged));
    assert(app_catalog_event(roots, @"/", kFSEventStreamEventFlagKernelDropped));
    assert(app_catalog_event(roots, @"/", kFSEventStreamEventFlagUserDropped));
    assert(app_catalog_event(roots, @"/", kFSEventStreamEventFlagMustScanSubDirs));
}

static void mkdirs(NSString *path) {
    assert([NSFileManager.defaultManager createDirectoryAtPath:path withIntermediateDirectories:YES
                                                  attributes:nil error:nil]);
}

static void simulate_dropped_events(void) {
    dispatch_sync(apps_queue(), ^{
        FSEventStreamEventFlags flags[] = {kFSEventStreamEventFlagUserDropped};
        FSEventStreamEventId ids[] = {0};
        for (int i = 0; i < 8; ++i) app_events(apps_stream, NULL, 1, (__bridge void *)@[@"/"], flags, ids);
    });
}

static void test_stream(NSString *base) {
    NSString *root = [base stringByAppendingPathComponent:@"Local Apps"];
    NSString *other = [base stringByAppendingPathComponent:@"Other"];
    NSString *tools = [root stringByAppendingPathComponent:@"Tools"];
    mkdirs(tools);
    mkdirs(other);
    NSString *future = [base stringByAppendingPathComponent:@"Future"];
    NSArray *paths = @[root, future];
    assert(watch(paths) && watch(paths));
    assert(!wait_for_change(50));
    NSString *bundle = [root stringByAppendingPathComponent:@"Demo.app"];
    mkdirs(bundle);
    assert(wait_for_change(5000));
    mkdirs([bundle stringByAppendingPathComponent:@"Contents/Helpers/Embedded.app"]);
    mkdirs([other stringByAppendingPathComponent:@"Out of scope.app"]);
    assert(!wait_for_change(600));
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *nested = [tools stringByAppendingPathComponent:@"New name.app"];
    assert([fm moveItemAtPath:bundle toPath:nested error:nil]);
    assert(wait_for_change(5000));
    assert([fm removeItemAtPath:nested error:nil]);
    assert(wait_for_change(5000));
    mkdirs(future);
    assert(wait_for_change(5000));
    mkdirs([future stringByAppendingPathComponent:@"Later.app"]);
    assert(wait_for_change(5000));

    // Simulate event loss and a burst of notifications on the serial delivery queue.
    simulate_dropped_events();
    assert(wait_for_change(3000) && !wait_for_change(400));
    simulate_dropped_events();
    assert(watch(@[other]));
    mkdirs(bundle);
    assert(!wait_for_change(600));
    mkdirs([other stringByAppendingPathComponent:@"Here.app"]);
    assert(wait_for_change(5000));
    simulate_dropped_events();
    assert(bloodcast_mac_unwatch_apps() && bloodcast_mac_unwatch_apps());
    mkdirs([other stringByAppendingPathComponent:@"After stop.app"]);
    assert(!wait_for_change(600));
}

int main(void) {
    @autoreleasepool {
        changed = dispatch_semaphore_create(0);
        test_filter();
        NSString *temp = NSProcessInfo.processInfo.environment[@"TMPDIR"] ?: NSTemporaryDirectory();
        NSString *base = [temp stringByAppendingPathComponent:
            [@"bloodcast-watch-" stringByAppendingString:NSUUID.UUID.UUIDString]];
        test_stream(base);
        assert([NSFileManager.defaultManager removeItemAtPath:base error:nil]);
        puts("Bloodcast application watcher tests passed");
    }
    return 0;
}
