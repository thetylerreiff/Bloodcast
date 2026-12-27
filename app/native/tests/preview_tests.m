// Offscreen only. Never instantiate Quick Look, an application or a window.
#import <Quartz/Quartz.h>
#import <assert.h>
#import <stdio.h>

static BOOL unavailable;
@interface FakePreview : NSView
@property (nonatomic) BOOL autostarts;
@property (nonatomic, strong) id<QLPreviewItem> previewItem;
@property (nonatomic) unsigned loads, closes, wheels;
@end
@implementation FakePreview
- (instancetype)initWithFrame:(NSRect)frame style:(QLPreviewViewStyle)style {
    assert(style == QLPreviewViewStyleCompact);
    if (unavailable) return nil;
    self = [super initWithFrame:frame];
    if (self) _autostarts = YES;
    return self;
}
- (void)setPreviewItem:(id<QLPreviewItem>)item {
    assert(!_autostarts && !_closes);
    if (item) {
        assert([(NSURL *)item isFileURL]);
        _loads++;
    }
    _previewItem = item;
}
- (void)close { assert(!_previewItem && !_closes); _closes++; }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)performKeyEquivalent:(NSEvent *)event { (void)event; assert(0); return YES; }
- (void)scrollWheel:(NSEvent *)event {
    assert(++_wheels == 1);
    [self.superview scrollWheel:event]; // Simulate an unconsumed wheel.
}
@end

#define BC_PREVIEW_CLASS FakePreview
#import "../preview_mac.m"

@interface FakeWindow : NSObject
@property (nonatomic, strong) NSView *contentView;
@end
@implementation FakeWindow
@end
@interface FlippedRoot : NSView
@end
@implementation FlippedRoot
- (BOOL)isFlipped { return YES; }
@end
@interface FakeMetal : NSView
@end
@implementation FakeMetal
- (BOOL)conformsToProtocol:(Protocol *)protocol {
    return protocol == @protocol(NSTextInputClient) || [super conformsToProtocol:protocol];
}
- (BOOL)acceptsFirstResponder { return YES; }
@end
@interface FakeWheel : NSObject
@end
@implementation FakeWheel
- (NSPoint)locationInWindow { return NSMakePoint(90, 210); }
@end

static FakeWindow *windows[3];
void *blood_mac_nswindow(uint64_t host) {
    assert(NSThread.isMainThread && host);
    return host > 2 ? NULL : (__bridge void *)windows[host];
}

static uint64_t show(uint64_t host, const char *path) {
    return bloodcast_mac_preview_sync(host, 30, 90, 300, 200, (const uint8_t *)path, strlen(path), 1);
}

int main(void) {
    @autoreleasepool {
        assert(!NSApp);
        NSRect frame = NSMakeRect(0, 0, 750, 475);
        windows[1] = [FakeWindow new];
        windows[2] = [FakeWindow new];
        NSView *root = windows[1].contentView = [[NSView alloc] initWithFrame:frame];
        windows[2].contentView = [[FlippedRoot alloc] initWithFrame:frame];
        assert(!show(0, "/file") && !show(3, "/file") && !bloodcast_mac_preview_hide(0));
        assert(!show(1, "") && !show(1, "relative") && !show(1, "https://example.org"));
        assert(!show(1, "//server/file") && !show(1, "/bad\xff"));
        assert(!bloodcast_mac_preview_sync(1, 0, 0, 2, 2, NULL, 2, 0));
        assert(!bloodcast_mac_preview_sync(1, 0, 0, 2, 2, (const uint8_t *)"/a\0b", 4, 0));
        unavailable = YES;
        assert(!show(1, "/file") && !root.subviews.count);
        unavailable = NO;

        NSView *metal = [[FakeMetal alloc] initWithFrame:frame];
        NSView *overlay = [NSView new];
        [root addSubview:metal];
        [root addSubview:overlay];
        const char *path = "/fake/文 #1.mov";
        assert(show(1, path) && show(2, "/fake/folder/"));
        BCPreviewPane *pane = preview_in(root);
        BCPreviewPane *other = preview_in(windows[2].contentView);
        FakePreview *view = pane.preview;
        assert(([root.subviews isEqualToArray:@[metal, pane, overlay]]));
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        [NSThread detachNewThreadWithBlock:^{
            assert(!show(1, "/fake/background") && !bloodcast_mac_preview_hide(1));
            dispatch_semaphore_signal(done);
        }];
        assert(!dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)));
        assert(NSEqualRects(pane.frame, NSMakeRect(30, 185, 300, 200)));
        assert(NSEqualRects(other.frame, NSMakeRect(30, 90, 300, 200)));
        assert([pane.appearance.name isEqualToString:NSAppearanceNameDarkAqua]);
        assert([[(NSURL *)view.previewItem path] isEqualToString:@"/fake/文 #1.mov"]);
        assert([(NSURL *)other.preview.previewItem hasDirectoryPath]);
        NSEvent *toggle = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
            modifierFlags:NSEventModifierFlagCommand timestamp:0 windowNumber:0 context:nil
            characters:@"y" charactersIgnoringModifiers:@"y" isARepeat:NO keyCode:16];
        assert(!pane.acceptsFirstResponder && ![pane performKeyEquivalent:toggle]);
        assert([pane hitTest:NSMakePoint(90, 210)] == pane && ![pane hitTest:NSZeroPoint]);
        [pane scrollWheel:(NSEvent *)[FakeWheel new]];
        assert(view.wheels == 1);
        assert(show(1, path));
        assert(bloodcast_mac_preview_sync(1, 45, 75, 340, 220, (const uint8_t *)path, strlen(path), 0));
        assert(preview_in(root) == pane && view.loads == 1 && !pane.pending);
        assert([pane.appearance.name isEqualToString:NSAppearanceNameAqua]);
        assert(NSEqualRects(view.frame, pane.bounds) && NSWidth(view.frame) == 340);

        // Fire timers directly, without sleeping or running an event loop.
        assert(show(1, "/fake/b"));
        NSTimer *stale = pane.pending;
        assert(view.hidden && stale.valid && show(1, "/fake/c"));
        assert(!stale.valid && show(1, "/fake/c"));
        [stale fire];
        assert(view.loads == 1 && pane.pending.valid);
        [pane.pending fire];
        assert(view.loads == 2 && !pane.pending && !view.hidden);
        assert([[(NSURL *)view.previewItem path] isEqualToString:@"/fake/c"]);
        assert(show(1, "/fake/d") && show(1, "/fake/c"));
        assert(!pane.pending && !view.hidden && view.loads == 2);
        assert(show(1, "/fake/d"));
        NSTimer *cancelled = pane.pending;
        assert(bloodcast_mac_preview_hide(1) && !bloodcast_mac_preview_hide(1));
        [cancelled fire];
        assert(!cancelled.valid && view.loads == 2 && view.closes == 1);
        assert(!view.previewItem && !pane.path && !pane.superview && !preview_in(root));
        assert(other.preview.loads == 1 && !other.preview.closes);
        assert(show(1, path) && preview_in(root) != pane);
        assert(!show(1, "invalid") && !preview_in(root));
        assert(!bloodcast_mac_preview_sync(2, NAN, 0, 30, 20, (const uint8_t *)"/a", 2, 1));
        assert(other.preview.closes == 1 && !other.superview);
        assert(!NSApp);
        puts("offscreen preview checks passed");
    }
}
