#import <Foundation/Foundation.h>
#import <CoreServices/CoreServices.h>
#import <EventKit/EventKit.h>
#import <errno.h>
#import <poll.h>
#import <signal.h>
#import <string.h>
#import <unistd.h>

// Blood owns all presentation state. The main thread owns these slots, including
// URLSession delegate callbacks. Pipe reads and system queries run off the UI thread.
extern void bloodcast_mac_job_signal(uint64_t slot);

enum {
    BC_QUICK = 1, BC_CHAT = 2, BC_SCRIPT = 3, BC_SHORTCUT_LIST = 4, BC_SHORTCUT_RUN = 5,
    BC_CALENDAR = 6, BC_DICTIONARY = 7, BC_SYSTEM = 8, BC_SLOT_COUNT
};
static const NSUInteger kMaxResponse = 2 * 1024 * 1024;
static const NSUInteger kMaxOutput = 256 * 1024;

@interface BCLauncherJob : NSObject <NSURLSessionDataDelegate>
@property(nonatomic) uint64_t slot;
@property(nonatomic) uint64_t status;
@property(nonatomic, strong) NSData *result;
@property(nonatomic, strong) NSURLSession *session;
@property(nonatomic, strong) NSMutableData *response;
@property(nonatomic, strong) NSTask *process;
@property(atomic) BOOL stopped;
@end

static BCLauncherJob *jobs[BC_SLOT_COUNT];

static BCLauncherJob *current_job(uint64_t slot) {
    return (slot >= BC_QUICK && slot < BC_SLOT_COUNT) ? jobs[slot] : nil;
}

static NSString *job_text(const uint8_t *bytes, size_t len) {
    if (!len) return @"";
    if (!bytes || memchr(bytes, 0, len)) return nil;
    return [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
}

static void finish_job(BCLauncherJob *job, BOOL success, NSData *result) {
    // The caller may already have stopped or replaced the job in this slot.
    if (current_job(job.slot) != job || job.status) return;
    job.stopped = YES;
    [job.session invalidateAndCancel];
    job.session = nil;
    job.process = nil;
    job.response = nil;
    job.result = result;
    job.status = success ? 1 : 2;
    bloodcast_mac_job_signal(job.slot);
}

static void fail_job(BCLauncherJob *job, NSString *message) {
    finish_job(job, NO, [message dataUsingEncoding:NSUTF8StringEncoding]);
}

// EventKit and Dictionary Services expose synchronous reads without a cancellation handle.
// Time out the UI slot and ignore late results, including after a replacement request.
static void limit_query(BCLauncherJob *job, NSTimeInterval timeout, NSString *failure) {
    __weak BCLauncherJob *pending = job;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        BCLauncherJob *live = pending;
        if (live && !live.stopped) fail_job(live, failure);
    });
}

static void stop_process(NSTask *task) {
    if (!task.running) return;
    // Stop a pipeline together only when NSTask owns its process group.
    pid_t pid = task.processIdentifier;
    if (pid <= 1) return;
    if (getpgid(pid) == pid) kill(-pid, SIGTERM);
    else [task terminate];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (task.running) kill(getpgid(pid) == pid ? -pid : pid, SIGKILL);
    });
}

uint64_t bloodcast_mac_job_cancel(uint64_t slot) {
    BCLauncherJob *job = current_job(slot);
    if (!job) return 0;
    jobs[slot] = nil;
    job.stopped = YES;
    [job.session invalidateAndCancel];
    job.session = nil;
    stop_process(job.process);
    return 1;
}

static BCLauncherJob *begin_job(uint64_t slot) {
    bloodcast_mac_job_cancel(slot);
    BCLauncherJob *job = [BCLauncherJob new];
    job.slot = slot;
    jobs[slot] = job;
    return job;
}

uint64_t bloodcast_mac_job_status(uint64_t slot) {
    return current_job(slot).status;
}

uint64_t bloodcast_mac_job_length(uint64_t slot) {
    return current_job(slot).result.length;
}

uint64_t bloodcast_mac_job_read(uint64_t slot, uint8_t *out, size_t capacity) {
    BCLauncherJob *job = current_job(slot);
    NSUInteger n = job.result.length;
    if (!job.status || n > capacity || (n && !out)) return 0;
    if (n) memcpy(out, job.result.bytes, n);
    jobs[slot] = nil;
    return n;
}

@implementation BCLauncherJob

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
        willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request
        completionHandler:(void (^)(NSURLRequest *))completion {
    // Never replay a prompt or an API key at a redirected endpoint.
    completion(nil);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
    if (session != self.session) return;
    if (data.length > kMaxResponse - self.response.length) {
        fail_job(self, @"The AI response was too large. Try a shorter request.");
        return;
    }
    [self.response appendData:data];
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    if (session != self.session) return;
    if (error) {
        // NSError and server error bodies may include the endpoint or credentials.
        fail_job(self, error.code == NSURLErrorTimedOut ? @"The AI request timed out. Try again."
            : @"Could not reach the AI provider. Check the endpoint and connection.");
        return;
    }
    NSInteger code = [(NSHTTPURLResponse *)task.response statusCode];
    if (code >= 200 && code < 300) {
        finish_job(self, YES, self.response);
    } else if (code == 401 || code == 403) {
        fail_job(self, @"Access denied. Check your API key and model in Settings.");
    } else if (code == 429) {
        fail_job(self, @"AI request limit reached. Wait a moment and try again.");
    } else if (code >= 300 && code < 400) {
        fail_job(self, @"The provider redirected the request. Set the final endpoint in Settings.");
    } else {
        fail_job(self, [NSString stringWithFormat:@"AI provider returned HTTP %ld. Check the endpoint and model.", (long)code]);
    }
}
@end

static NSMutableURLRequest *ai_request(NSURL *url, NSString *key, NSData *body, BOOL anthropic) {
    NSString *host = url.host.lowercaseString;
    if (!host.length || url.user || url.password || !body.length || !key) return nil;
    BOOL local = [@[@"localhost", @"127.0.0.1", @"::1", @"[::1]"] containsObject:host];
    BOOL secure = [url.scheme.lowercaseString isEqualToString:@"https"];
    if (!secure && (![url.scheme.lowercaseString isEqualToString:@"http"] || (key.length && !local))) return nil;
    if ([key rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) return nil;

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = @"POST";
    request.HTTPBody = body;
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    if (anthropic) [request setValue:@"2023-06-01" forHTTPHeaderField:@"anthropic-version"];
    if (key.length) {
        if (anthropic) [request setValue:key forHTTPHeaderField:@"x-api-key"];
        else [request setValue:[@"Bearer " stringByAppendingString:key] forHTTPHeaderField:@"Authorization"];
    }
    return request;
}

uint64_t bloodcast_mac_ai_start(uint64_t slot, uint64_t anthropic,
        const uint8_t *url, size_t urlLen, const uint8_t *key, size_t keyLen, const uint8_t *body, size_t bodyLen) {
    if (slot != BC_QUICK && slot != BC_CHAT) return 0;
    @autoreleasepool {
        BCLauncherJob *job = begin_job(slot);
        NSString *address = job_text(url, urlLen);
        NSString *secret = [job_text(key, keyLen) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSMutableURLRequest *request = ai_request(address ? [NSURL URLWithString:address] : nil,
            secret, body ? [NSData dataWithBytes:body length:bodyLen] : nil, anthropic != 0);
        if (!request) {
            fail_job(job, @"Check the AI endpoint and API key. Remote API keys require HTTPS.");
            return 1;
        }
        NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        config.timeoutIntervalForResource = 25;
        config.URLCache = nil;
        config.HTTPCookieStorage = nil;
        config.URLCredentialStorage = nil;
        job.response = [NSMutableData data];
        job.session = [NSURLSession sessionWithConfiguration:config delegate:job delegateQueue:NSOperationQueue.mainQueue];
        [[job.session dataTaskWithRequest:request] resume];
        return 1;
    }
}

// Drain both streams concurrently, without waiting for EOF from any background
// descendants that inherited the pipe. Keep stderr separate from copied stdout.
static void read_process(BCLauncherJob *job, NSTask *task, NSPipe *output, NSPipe *errors, NSTimeInterval timeout) {
    struct pollfd pipes[] = {
        {output.fileHandleForReading.fileDescriptor, POLLIN, 0},
        {errors.fileHandleForReading.fileDescriptor, POLLIN, 0}
    };
    NSMutableData *streams[] = {[NSMutableData data], [NSMutableData data]};
    NSString *failure = nil;
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + timeout;
    while (!failure) {
        if (NSProcessInfo.processInfo.systemUptime >= deadline) {
            failure = [NSString stringWithFormat:@"Command timed out after %g seconds.", timeout];
            break;
        }
        BOOL running = task.running;
        int ready = poll(pipes, 2, running ? 50 : 0);
        if (ready < 0) {
            if (errno == EINTR) continue;
            failure = @"Could not read command output.";
            break;
        }
        if (!ready && !running) break;
        for (unsigned i = 0; i < 2; i++) {
            if (!pipes[i].revents) continue;
            uint8_t buffer[8192];
            ssize_t n = read(pipes[i].fd, buffer, sizeof(buffer));
            if (!n) pipes[i].fd = -1;
            else if (n < 0) {
                if (errno != EINTR) failure = @"Could not read command output.";
            } else if ((NSUInteger)n > kMaxOutput - streams[i].length) {
                failure = @"Command output exceeded 256 KB. Narrow the command and try again.";
            } else {
                [streams[i] appendBytes:buffer length:(NSUInteger)n];
            }
        }
    }
    NSCharacterSet *space = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    unsigned first = !failure && task.terminationStatus ? 1 : 0;
    NSData *primary = streams[first], *fallback = streams[1 - first];
    NSString *text = [job_text(primary.bytes, primary.length) stringByTrimmingCharactersInSet:space];
    // A discovery warning on stderr must never become a selectable shortcut.
    if (text && !text.length && (first || job.slot != BC_SHORTCUT_LIST)) {
        text = [job_text(fallback.bytes, fallback.length) stringByTrimmingCharactersInSet:space];
    }
    if (!text && !failure) failure = @"Command output must be UTF-8 text.";
    dispatch_async(dispatch_get_main_queue(), ^{
        if (current_job(job.slot) != job) return;
        if (failure) {
            stop_process(task);
            fail_job(job, failure);
        } else if (task.terminationStatus && !text.length) {
            fail_job(job, [NSString stringWithFormat:@"Command exited with status %d.", task.terminationStatus]);
        } else {
            finish_job(job, task.terminationStatus == 0, [text dataUsingEncoding:NSUTF8StringEncoding]);
        }
    });
}

static void start_process(BCLauncherJob *job, NSString *program, NSArray<NSString *> *arguments, NSTimeInterval timeout) {
    NSTask *task = [NSTask new];
    NSPipe *output = NSPipe.pipe;
    NSPipe *errors = NSPipe.pipe;
    task.executableURL = [NSURL fileURLWithPath:program];
    task.arguments = arguments;
    task.standardInput = NSFileHandle.fileHandleWithNullDevice;
    task.standardOutput = output;
    task.standardError = errors;
    if (![task launchAndReturnError:nil]) {
        fail_job(job, job.slot == BC_SHORTCUT_LIST || job.slot == BC_SHORTCUT_RUN ? @"Could not start Shortcuts." : @"Could not start the command.");
        return;
    }
    job.process = task;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool { read_process(job, task, output, errors, timeout); }
    });
}

// A separate cancellable slot keeps slow Automation prompts off the main loop.
// The caller supplies an AppleScript from the built-in catalog or a fixed power action.
uint64_t bloodcast_mac_system_start(uint64_t power, const uint8_t *bytes, size_t len) {
    @autoreleasepool {
        NSString *value = job_text(bytes, len);
        if (!value.length || current_job(BC_SYSTEM)) return 0;
        if (power && ![value isEqualToString:@"sleepnow"] && ![value isEqualToString:@"displaysleepnow"]) return 0;
        BCLauncherJob *job = begin_job(BC_SYSTEM);
        if (power) start_process(job, @"/usr/bin/pmset", @[value], 5);
        else start_process(job, @"/usr/bin/osascript", @[@"-e", value], 15);
        return 1;
    }
}

static void start_script(NSString *source, NSString *value, NSTimeInterval timeout) {
    BCLauncherJob *job = begin_job(BC_SCRIPT);
    if (!source.length || !value) {
        fail_job(job, @"Enter a valid command and argument.");
        return;
    }
    NSArray *args = value.length ? @[@"-lc", source, @"--", value] : @[@"-lc", source];
    start_process(job, @"/bin/zsh", args, timeout);
}

uint64_t bloodcast_mac_script_start(const uint8_t *script, size_t scriptLen, const uint8_t *arg, size_t argLen) {
    @autoreleasepool {
        start_script(job_text(script, scriptLen), job_text(arg, argLen), 20);
        return 1;
    }
}

static uint64_t start_shortcuts(uint64_t slot, NSString *program, NSString *name) {
    if (slot != BC_SHORTCUT_LIST && slot != BC_SHORTCUT_RUN) return 0;
    BCLauncherJob *job = begin_job(slot);
    if (slot == BC_SHORTCUT_LIST) {
        start_process(job, program, @[@"list"], 3);
    } else if (name.length) {
        start_process(job, program, @[@"run", name], 15);
    } else {
        fail_job(job, @"Choose a shortcut to run.");
    }
    return 1;
}

uint64_t bloodcast_mac_shortcuts_start(uint64_t slot, const uint8_t *name, size_t len) {
    @autoreleasepool {
        return start_shortcuts(slot, @"/usr/bin/shortcuts", job_text(name, len));
    }
}

static NSString *bounded_text(NSString *value, NSUInteger limit) {
    if (value.length <= limit) return value ?: @"";
    return [value substringToIndex:[value rangeOfComposedCharacterSequenceAtIndex:limit].location];
}

static NSData *calendar_json(NSArray<EKEvent *> *events, NSDate *now, NSDate *until) {
    if (!events) return nil;
    NSDateFormatter *day = [NSDateFormatter new];
    day.dateStyle = NSDateFormatterShortStyle;
    day.doesRelativeDateFormatting = YES;
    NSDateFormatter *time = [day copy];
    time.timeStyle = NSDateFormatterShortStyle;
    NSMutableArray<EKEvent *> *ordered = [NSMutableArray array];
    for (EKEvent *event in events) {
        if (event.status == EKEventStatusCanceled || !event.startDate || !event.endDate) continue;
        if ([event.endDate compare:now] != NSOrderedDescending || [event.startDate compare:until] != NSOrderedAscending) continue;
        [ordered addObject:event];
    }
    [ordered sortUsingComparator:^NSComparisonResult(EKEvent *a, EKEvent *b) {
        NSComparisonResult order = [a.startDate compare:b.startDate];
        return order ?: [(a.eventIdentifier ?: @"") compare:b.eventIdentifier ?: @""];
    }];
    NSMutableArray *rows = [NSMutableArray array];
    for (EKEvent *event in ordered) {
        NSDateFormatter *format = event.isAllDay ? day : time;
        // EventKit's all-day end is the exclusive midnight after the last day.
        NSDate *end = event.isAllDay ? [event.endDate dateByAddingTimeInterval:-1] : event.endDate;
        NSString *identifier = event.eventIdentifier ?: event.calendarItemIdentifier;
        NSString *url = event.URL.absoluteString ?: @"";
        [rows addObject:@{
            @"id": [NSString stringWithFormat:@"%@:%0.0f", bounded_text(identifier, 256), event.startDate.timeIntervalSince1970],
            @"title": event.title.length ? bounded_text(event.title, 256) : @"Untitled Event",
            @"calendar_name": bounded_text(event.calendar.title, 128),
            @"start_label": [format stringFromDate:event.startDate],
            @"end_label": [format stringFromDate:end],
            @"location": bounded_text(event.location, 1024),
            @"meeting_url": url.length <= 4096 ? url : @"",
            @"notes": bounded_text(event.notes, 4096),
            @"is_all_day": @(event.isAllDay)
        }];
        if (rows.count == 200) break;
    }
    return [NSJSONSerialization dataWithJSONObject:rows options:0 error:nil];
}

typedef EKAuthorizationStatus (^CalendarAccess)(void);

static void query_calendar(BCLauncherJob *job, EKEventStore *store, CalendarAccess access, NSTimeInterval timeout)
        API_AVAILABLE(macos(14.0)) {
    if (job.stopped) return;
    limit_query(job, timeout, @"calendar_failed");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            if (job.stopped) return;
            NSDate *now = NSDate.date;
            NSDate *until = [NSCalendar.currentCalendar dateByAddingUnit:NSCalendarUnitDay value:7 toDate:now options:0];
            NSPredicate *predicate = [store predicateForEventsWithStartDate:now endDate:until calendars:nil];
            NSArray<EKEvent *> *events = predicate ? [store eventsMatchingPredicate:predicate] : nil;
            if (job.stopped) return;
            BOOL allowed = access() == EKAuthorizationStatusFullAccess;
            NSData *json = allowed ? calendar_json(events, now, until) : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (json) finish_job(job, YES, json);
                else fail_job(job, allowed ? @"calendar_failed" : @"calendar_denied");
            });
        }
    });
}

static void start_calendar(NSString *usage, CalendarAccess access, EKEventStore *(^openStore)(void), NSTimeInterval timeout)
        API_AVAILABLE(macos(14.0)) {
    BCLauncherJob *job = begin_job(BC_CALENDAR);
    if (![usage isKindOfClass:NSString.class] ||
        ![usage stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length) {
        fail_job(job, @"calendar_unavailable");
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            if (job.stopped) return;
            EKAuthorizationStatus status = access();
            if (status != EKAuthorizationStatusNotDetermined && status != EKAuthorizationStatusFullAccess) {
                dispatch_async(dispatch_get_main_queue(), ^{ fail_job(job, @"calendar_denied"); });
                return;
            }
            EKEventStore *store = openStore();
            if (job.stopped) return;
            if (!store) {
                dispatch_async(dispatch_get_main_queue(), ^{ fail_job(job, @"calendar_unavailable"); });
            } else if (status == EKAuthorizationStatusFullAccess) {
                query_calendar(job, store, access, timeout);
            } else {
                [store requestFullAccessToEventsWithCompletion:^(BOOL granted, NSError *error) {
                    if (granted) {
                        query_calendar(job, store, access, timeout);
                    } else {
                        BOOL denied = !error || error.code == EKErrorEventStoreNotAuthorized;
                        dispatch_async(dispatch_get_main_queue(), ^{
                            fail_job(job, denied ? @"calendar_denied" : @"calendar_failed");
                        });
                    }
                }];
            }
        }
    });
}

uint64_t bloodcast_mac_calendar_start(void) {
    @autoreleasepool {
        if (@available(macOS 15.0, *)) {
            NSString *usage = [NSBundle.mainBundle objectForInfoDictionaryKey:@"NSCalendarsFullAccessUsageDescription"];
            start_calendar(usage, ^{ return [EKEventStore authorizationStatusForEntityType:EKEntityTypeEvent]; },
                ^{ return [EKEventStore new]; }, 6);
        } else {
            fail_job(begin_job(BC_CALENDAR), @"calendar_unavailable");
        }
        return 1;
    }
}

typedef NSString *(^DefinitionLookup)(NSString *term, CFRange range);

static void start_dictionary(NSString *word, NSTimeInterval timeout, DefinitionLookup lookup) {
    BCLauncherJob *job = begin_job(BC_DICTIONARY);
    NSString *term = [word stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!term.length) {
        fail_job(job, word ? @"dictionary_missing" : @"dictionary_failed");
        return;
    }
    limit_query(job, timeout, @"dictionary_failed");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            if (job.stopped) return;
            // NSString and Dictionary Services both index in UTF-16 code units.
            NSString *definition = lookup(term, CFRangeMake(0, (CFIndex)term.length));
            if (job.stopped) return;
            NSString *text = [bounded_text(definition, 32768)
                stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (data.length) finish_job(job, YES, data);
                else fail_job(job, data ? @"dictionary_missing" : @"dictionary_failed");
            });
        }
    });
}

uint64_t bloodcast_mac_dictionary_start(const uint8_t *word, size_t length) {
    @autoreleasepool {
        start_dictionary(job_text(word, length), 4, ^NSString *(NSString *term, CFRange range) {
            return CFBridgingRelease(DCSCopyTextDefinition(NULL, (__bridge CFStringRef)term, range));
        });
        return 1;
    }
}
