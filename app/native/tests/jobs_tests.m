// Standalone host tests. scripts/test-native.sh supplies an empty HOME and ZDOTDIR.
// Request tests call delegates directly. No network requests or application UI.
#import "../jobs_mac.m"
#import <assert.h>
#import <stdio.h>

#define BYTES(s) ((const uint8_t *)(s)), strlen(s)

static unsigned signals[BC_SLOT_COUNT];
void bloodcast_mac_job_signal(uint64_t slot) {
    assert(NSThread.isMainThread && slot >= BC_QUICK && slot < BC_SLOT_COUNT);
    signals[slot]++;
}

static void drain_main(void) {
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
}

static NSString *result(uint64_t slot, uint64_t status) {
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 5;
    while (!bloodcast_mac_job_status(slot) && NSProcessInfo.processInfo.systemUptime < deadline) drain_main();
    assert(bloodcast_mac_job_status(slot) == status);
    size_t n = bloodcast_mac_job_length(slot);
    NSMutableData *data = [NSMutableData dataWithLength:n];
    if (n) assert(!bloodcast_mac_job_read(slot, data.mutableBytes, n - 1));
    assert(bloodcast_mac_job_read(slot, data.mutableBytes, n) == n);
    assert(!bloodcast_mac_job_status(slot) && !bloodcast_mac_job_length(slot));
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

@interface TestJobSession : NSObject
@end
@implementation TestJobSession
- (void)invalidateAndCancel {}
@end

@interface TestJobTask : NSObject
@property(nonatomic, strong) NSHTTPURLResponse *response;
@end
@implementation TestJobTask
@end

static BCLauncherJob *mock_request(uint64_t slot) {
    BCLauncherJob *job = begin_job(slot);
    job.session = (NSURLSession *)[TestJobSession new];
    job.response = [NSMutableData data];
    return job;
}

static void test_requests(void) {
    NSURL *endpoint = [NSURL URLWithString:@"https://provider.test/chat"];
    NSData *body = [@"{}" dataUsingEncoding:NSUTF8StringEncoding];
    assert(!bloodcast_mac_ai_start(BC_SCRIPT, 0, NULL, 0, NULL, 0, NULL, 0));
    assert(bloodcast_mac_ai_start(BC_QUICK, 0, NULL, 0, NULL, 0, NULL, 0));
    assert([result(BC_QUICK, 2) containsString:@"endpoint"]);
    assert(!ai_request([NSURL URLWithString:@"file:///test"], @"", body, NO));
    assert(!ai_request([NSURL URLWithString:@"https://u:p@provider.test"], @"", body, NO));
    assert(!ai_request([NSURL URLWithString:@"http://localhost.provider.test"], @"fake", body, NO));
    assert(ai_request([NSURL URLWithString:@"http://127.0.0.1:11434"], @"fake", body, NO));
    assert(ai_request([NSURL URLWithString:@"http://[::1]:11434"], @"fake", body, NO));
    assert(!ai_request(endpoint, @"fake\r\nbad", body, YES));
    NSMutableURLRequest *openai = ai_request(endpoint, @"fake", body, NO);
    assert([[openai valueForHTTPHeaderField:@"Authorization"] isEqualToString:@"Bearer fake"]);
    assert(![openai valueForHTTPHeaderField:@"x-api-key"] && [openai.HTTPBody isEqualToData:body]);
    NSMutableURLRequest *anthropic = ai_request(endpoint, @"fake", body, YES);
    assert([[anthropic valueForHTTPHeaderField:@"x-api-key"] isEqualToString:@"fake"]);
    assert(![anthropic valueForHTTPHeaderField:@"Authorization"]);
    assert([[anthropic valueForHTTPHeaderField:@"anthropic-version"] isEqualToString:@"2023-06-01"]);

    TestJobTask *task = [TestJobTask new];
    BCLauncherJob *old = mock_request(BC_QUICK);
    BCLauncherJob *chat = mock_request(BC_CHAT);
    BCLauncherJob *quick = mock_request(BC_QUICK);
    finish_job(old, YES, body);
    assert(!bloodcast_mac_job_status(BC_QUICK));
    task.response = [[NSHTTPURLResponse alloc] initWithURL:endpoint statusCode:307 HTTPVersion:nil headerFields:nil];
    __block BOOL refused = NO;
    [quick URLSession:quick.session task:(NSURLSessionTask *)task willPerformHTTPRedirection:task.response
           newRequest:openai completionHandler:^(NSURLRequest *next) { refused = next == nil; }];
    assert(refused);
    [quick URLSession:quick.session task:(NSURLSessionTask *)task didCompleteWithError:nil];
    task.response = [[NSHTTPURLResponse alloc] initWithURL:endpoint statusCode:200 HTTPVersion:nil headerFields:nil];
    [chat URLSession:chat.session dataTask:(NSURLSessionDataTask *)task didReceiveData:body];
    [chat URLSession:chat.session task:(NSURLSessionTask *)task didCompleteWithError:nil];
    assert([result(BC_CHAT, 1) isEqualToString:@"{}"]);
    assert([result(BC_QUICK, 2) containsString:@"redirect"]);
    BCLauncherJob *large = mock_request(BC_CHAT);
    [large URLSession:large.session dataTask:(NSURLSessionDataTask *)task
           didReceiveData:[NSMutableData dataWithLength:kMaxResponse + 1]];
    assert([result(BC_CHAT, 2) containsString:@"large"]);
}

static void assert_stopped(NSTask *task) {
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 2;
    while (task.running && NSProcessInfo.processInfo.systemUptime < deadline) drain_main();
    assert(!task.running);
}

static void test_scripts(void) {
    // Refuse to execute a login shell unless the test script isolated the home directory.
    const char *home = getenv("HOME"), *dotfiles = getenv("ZDOTDIR");
    assert(home && dotfiles && !strcmp(home, dotfiles));
    assert([NSFileManager.defaultManager.currentDirectoryPath.stringByResolvingSymlinksInPath
            isEqualToString:[NSString stringWithUTF8String:home].stringByResolvingSymlinksInPath]);
    assert(bloodcast_mac_script_start(BYTES("printf '%s' \"$1\""), BYTES("$(printf BAD); hi 🌵")));
    assert([result(BC_SCRIPT, 1) isEqualToString:@"$(printf BAD); hi 🌵"]);
    start_script(@"if read -r x; then exit 7; else echo eof; fi", @"", 3);
    assert([result(BC_SCRIPT, 1) isEqualToString:@"eof"]);
    start_script(@"echo partial; echo error >&2; exit 1", @"", 3);
    assert([result(BC_SCRIPT, 2) isEqualToString:@"error"]);
    start_script(@":", @"", 3);
    assert(result(BC_SCRIPT, 1).length == 0);
    start_script(@"head -c 300000 /dev/zero >&2", @"", 3);
    assert([result(BC_SCRIPT, 2) containsString:@"256"]);
    start_script(@"for i in {1..11000}; do echo out$i; echo err$i >&2; done", @"", 3);
    NSString *out = result(BC_SCRIPT, 1);
    assert([out hasSuffix:@"out11000"] && ![out containsString:@"err"]);

    unsigned before = signals[BC_SCRIPT];
    start_script(@"sleep 5", @"", 10);
    NSTask *cancelled = current_job(BC_SCRIPT).process;
    assert(bloodcast_mac_job_cancel(BC_SCRIPT));
    assert_stopped(cancelled);
    assert(!bloodcast_mac_job_status(BC_SCRIPT));
    start_script(@"sleep 5", @"", 10);
    NSTask *replaced = current_job(BC_SCRIPT).process;
    start_script(@"echo replacement", @"", 3);
    assert([result(BC_SCRIPT, 1) isEqualToString:@"replacement"]);
    assert_stopped(replaced);
    assert(signals[BC_SCRIPT] == before + 1);
    start_script(@"trap '' TERM; sleep 5", @"", 0.2);
    NSTask *timed = current_job(BC_SCRIPT).process;
    assert([result(BC_SCRIPT, 2) containsString:@"timed out"]);
    assert_stopped(timed);
}

// Run this test binary as the Shortcuts executable. No real shortcut is queried or run.
static int fake_shortcuts(int argc, const char **argv) {
    if (argc == 2 && !strcmp(argv[1], "list")) {
        puts("Daily Check\nFocus Mode");
        return 0;
    }
    if (argc == 2 && !strcmp(argv[1], "warn")) {
        fputs("No shortcuts available", stderr);
        return 0;
    }
    if (argc != 3 || strcmp(argv[1], "run")) return 64;
    if (!strcmp(argv[2], "Slow")) sleep(5);
    if (!strcmp(argv[2], "Missing")) {
        fputs("Shortcut missing", stderr);
        return 1;
    }
    puts(argv[2]);
    return 0;
}

static void test_shortcuts(void) {
    NSString *program = NSBundle.mainBundle.executablePath;
    assert(program.isAbsolutePath);
    assert(!start_shortcuts(BC_SCRIPT, program, @"Test"));
    assert(start_shortcuts(BC_SHORTCUT_RUN, program, @""));
    assert([result(BC_SHORTCUT_RUN, 2) containsString:@"Choose"]);
    assert(start_shortcuts(BC_SHORTCUT_RUN, program, @"Missing"));
    assert([result(BC_SHORTCUT_RUN, 2) isEqualToString:@"Shortcut missing"]);
    start_process(begin_job(BC_SHORTCUT_LIST), program, @[@"warn"], 3);
    assert(result(BC_SHORTCUT_LIST, 1).length == 0);

    unsigned before = signals[BC_SHORTCUT_RUN];
    assert(start_shortcuts(BC_SHORTCUT_RUN, program, @"Slow"));
    NSTask *cancelled = current_job(BC_SHORTCUT_RUN).process;
    assert(start_shortcuts(BC_SHORTCUT_LIST, program, @""));
    start_script(@"echo separate", @"", 3);
    assert([result(BC_SHORTCUT_LIST, 1) isEqualToString:@"Daily Check\nFocus Mode"]);
    assert([result(BC_SCRIPT, 1) isEqualToString:@"separate"]);
    assert(bloodcast_mac_job_cancel(BC_SHORTCUT_RUN));
    assert_stopped(cancelled);
    NSString *name = @"Morning 🌵 $1; $(printf BAD) 'ok'";
    assert(start_shortcuts(BC_SHORTCUT_RUN, program, name));
    assert([result(BC_SHORTCUT_RUN, 1) isEqualToString:name]);
    assert(signals[BC_SHORTCUT_RUN] == before + 1);
}

// These stand-ins neither create an EKEventStore nor call any Calendar API.
@interface TestEvent : NSObject
@property(nonatomic, copy) NSString *eventIdentifier, *title, *notes, *location;
@property(nonatomic, strong) TestEvent *calendar;
@property(nonatomic, strong) NSURL *URL;
@property(nonatomic, strong) NSDate *startDate, *endDate;
@property(nonatomic) EKEventStatus status;
@property(nonatomic, getter=isAllDay) BOOL allDay;
@end
@implementation TestEvent
@end

@interface TestCalendar : NSObject
@property(atomic) EKAuthorizationStatus access;
@property(nonatomic) BOOL grant;
@property(nonatomic, copy) NSArray *events;
@property(nonatomic, strong) dispatch_semaphore_t gate;
@property(atomic) BOOL reading;
@end
@implementation TestCalendar
- (void)requestFullAccessToEventsWithCompletion:(EKEventStoreRequestAccessCompletionHandler)done {
    assert(!NSThread.isMainThread && self.access == EKAuthorizationStatusNotDetermined);
    self.access = self.grant ? EKAuthorizationStatusFullAccess : EKAuthorizationStatusDenied;
    done(self.grant, nil);
}
- (NSPredicate *)predicateForEventsWithStartDate:(NSDate *)now endDate:(NSDate *)until calendars:(NSArray *)calendars {
    assert(!NSThread.isMainThread && !calendars && self.access == EKAuthorizationStatusFullAccess);
    assert([until isEqualToDate:[NSCalendar.currentCalendar dateByAddingUnit:NSCalendarUnitDay value:7 toDate:now options:0]]);
    return [NSPredicate predicateWithValue:YES];
}
- (NSArray *)eventsMatchingPredicate:(NSPredicate *)predicate {
    assert(!NSThread.isMainThread && predicate);
    self.reading = YES;
    if (self.gate) assert(!dispatch_semaphore_wait(self.gate, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)));
    return self.events;
}
@end

static void read_test_calendar(TestCalendar *store, NSTimeInterval timeout) {
    start_calendar(@"Tests", ^{ return store.access; }, ^{
        assert(!NSThread.isMainThread);
        assert(store.access == EKAuthorizationStatusFullAccess || store.access == EKAuthorizationStatusNotDetermined);
        return (EKEventStore *)store;
    }, timeout);
}

static TestEvent *test_event(NSDate *start, NSTimeInterval duration) {
    TestEvent *event = [TestEvent new];
    event.eventIdentifier = @"recurring";
    event.startDate = start;
    event.endDate = [start dateByAddingTimeInterval:duration];
    return event;
}

static void test_calendar(void) {
    start_calendar(nil, ^{ abort(); return EKAuthorizationStatusDenied; }, ^{ abort(); return (EKEventStore *)nil; }, 1);
    assert([result(BC_CALENDAR, 2) isEqualToString:@"calendar_unavailable"]);
    TestCalendar *store = [TestCalendar new];
    for (NSNumber *status in @[@(EKAuthorizationStatusRestricted), @(EKAuthorizationStatusDenied),
                               @(EKAuthorizationStatusWriteOnly), @(EKAuthorizationStatusNotDetermined)]) {
        store.access = status.integerValue;
        read_test_calendar(store, 1);
        assert([result(BC_CALENDAR, 2) isEqualToString:@"calendar_denied"]);
    }
    assert(!store.reading);
    store.access = EKAuthorizationStatusNotDetermined;
    store.grant = YES;
    store.events = @[];
    read_test_calendar(store, 1);
    assert([result(BC_CALENDAR, 1) isEqualToString:@"[]"]);
    store.events = nil;
    read_test_calendar(store, 1);
    assert([result(BC_CALENDAR, 2) isEqualToString:@"calendar_failed"]);

    NSDate *now = NSDate.date;
    TestEvent *ongoing = test_event([now dateByAddingTimeInterval:-60], 3600);
    ongoing.notes = @"agenda line 1\nline 2\t📎";
    ongoing.title = @"Team Sync";
    ongoing.calendar = [TestEvent new];
    ongoing.calendar.title = @"Work";
    ongoing.URL = [NSURL URLWithString:@"https://meet.example.test/call?a=1&b=2"];
    TestEvent *later = test_event([now dateByAddingTimeInterval:7200], 86400);
    later.allDay = YES;
    later.notes = [@"x" stringByPaddingToLength:5001 withString:@"🌵" startingAtIndex:0];
    TestEvent *cancelled = test_event(now, 3600);
    cancelled.status = EKEventStatusCanceled;
    store.events = @[later, cancelled, test_event([now dateByAddingTimeInterval:-300], 30),
                     test_event([now dateByAddingTimeInterval:8 * 86400], 1800), ongoing];
    read_test_calendar(store, 1);
    NSData *wire = [result(BC_CALENDAR, 1) dataUsingEncoding:NSUTF8StringEncoding];
    NSArray<NSDictionary *> *items = [NSJSONSerialization JSONObjectWithData:wire options:0 error:nil];
    assert(items.count == 2 && [items[0][@"title"] isEqualToString:ongoing.title]);
    assert([items[0][@"notes"] isEqualToString:ongoing.notes] && [items[0][@"calendar_name"] isEqualToString:@"Work"]);
    assert([items[0][@"meeting_url"] isEqualToString:ongoing.URL.absoluteString]);
    assert([items[0][@"start_label"] length] && [items[0][@"end_label"] length]);
    assert(![items[0][@"id"] isEqual:items[1][@"id"]] && [items[1][@"is_all_day"] boolValue]);
    assert([items[1][@"notes"] length] == 4095 && [items[1][@"notes"] hasSuffix:@"🌵"]);
    assert([items[1][@"location"] isEqualToString:@""]);
    NSMutableArray *many = [NSMutableArray array];
    for (int i = 220; i > 0; i--) [many addObject:test_event([now dateByAddingTimeInterval:i], 3600)];
    store.events = many;
    read_test_calendar(store, 1);
    wire = [result(BC_CALENDAR, 1) dataUsingEncoding:NSUTF8StringEncoding];
    assert([[NSJSONSerialization JSONObjectWithData:wire options:0 error:nil] count] == 200);

    store.gate = dispatch_semaphore_create(0);
    store.reading = NO;
    read_test_calendar(store, 3);
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 2;
    while (!store.reading && NSProcessInfo.processInfo.systemUptime < deadline) drain_main();
    assert(store.reading && bloodcast_mac_job_cancel(BC_CALENDAR));
    dispatch_semaphore_signal(store.gate);
    TestCalendar *slow = [TestCalendar new];
    slow.access = EKAuthorizationStatusFullAccess;
    slow.gate = dispatch_semaphore_create(0);
    read_test_calendar(slow, 0.1);
    assert([result(BC_CALENDAR, 2) isEqualToString:@"calendar_failed"]);
    dispatch_semaphore_signal(slow.gate);
}

static void test_dictionary(void) {
    assert(bloodcast_mac_dictionary_start(BYTES("  \n")));
    assert([result(BC_DICTIONARY, 2) isEqualToString:@"dictionary_missing"]);
    assert(bloodcast_mac_dictionary_start(BYTES("\xff")));
    assert([result(BC_DICTIONARY, 2) isEqualToString:@"dictionary_failed"]);
    DefinitionLookup lookup = ^NSString *(NSString *term, CFRange range) {
        assert(!NSThread.isMainThread && range.location == 0 && range.length == (CFIndex)term.length);
        if ([term isEqualToString:@"café 汉 🌵"]) {
            assert(range.length == 9);
            return @"first line\nsecond line";
        }
        if ([term isEqualToString:@"long"]) {
            return [@"x" stringByPaddingToLength:33001 withString:@"🌵" startingAtIndex:0];
        }
        return nil;
    };
    start_dictionary(@"  café 汉 🌵\n", 1, lookup);
    assert([result(BC_DICTIONARY, 1) isEqualToString:@"first line\nsecond line"]);
    start_dictionary(@"missing", 1, lookup);
    assert([result(BC_DICTIONARY, 2) isEqualToString:@"dictionary_missing"]);
    start_dictionary(@"long", 1, lookup);
    NSString *text = result(BC_DICTIONARY, 1);
    assert(text.length == 32767 && [text hasSuffix:@"🌵"]);

    dispatch_semaphore_t entered = dispatch_semaphore_create(0);
    dispatch_semaphore_t gate = dispatch_semaphore_create(0);
    DefinitionLookup slow = ^NSString *(NSString *term, CFRange range) {
        assert(!NSThread.isMainThread && range.length == (CFIndex)term.length);
        dispatch_semaphore_signal(entered);
        assert(!dispatch_semaphore_wait(gate, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)));
        return @"late";
    };
    unsigned before = signals[BC_DICTIONARY];
    start_dictionary(@"superseded", 2, slow);
    assert(!dispatch_semaphore_wait(entered, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)));
    start_dictionary(@"café 汉 🌵", 1, lookup);
    dispatch_semaphore_signal(gate);
    assert([result(BC_DICTIONARY, 1) isEqualToString:@"first line\nsecond line"]);
    start_dictionary(@"cancel", 2, slow);
    assert(bloodcast_mac_job_cancel(BC_DICTIONARY));
    dispatch_semaphore_signal(gate);
    assert(signals[BC_DICTIONARY] == before + 1);
    dispatch_semaphore_t timeoutGate = dispatch_semaphore_create(0);
    start_dictionary(@"timeout", 0.1, ^NSString *(NSString *term, CFRange range) {
        assert(range.length == (CFIndex)term.length);
        assert(!dispatch_semaphore_wait(timeoutGate, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)));
        return @"late";
    });
    assert([result(BC_DICTIONARY, 2) isEqualToString:@"dictionary_failed"]);
    dispatch_semaphore_signal(timeoutGate);
    assert(signals[BC_DICTIONARY] == before + 2);
}

int main(int argc, const char **argv) {
    if (argc > 1) return fake_shortcuts(argc, argv);
    @autoreleasepool {
        test_requests();
        test_scripts();
        assert(!bloodcast_mac_system_start(1, BYTES("not-a-power-action")));
        assert(!bloodcast_mac_system_start(0, NULL, 0));
        assert(bloodcast_mac_system_start(0, BYTES("return 6 * 7")));
        assert(!bloodcast_mac_system_start(0, BYTES("return 0")));
        assert([result(BC_SYSTEM, 1) isEqualToString:@"42"]);
        assert(bloodcast_mac_system_start(0, BYTES("error \"denied\" number -1743")));
        assert([result(BC_SYSTEM, 2) containsString:@"-1743"]);
        test_shortcuts();
        test_calendar();
        test_dictionary();
        puts("Native AI, command, system, Shortcuts, calendar and dictionary jobs passed");
    }
}
