#import <AppKit/AppKit.h>
#import <Quartz/Quartz.h>

extern void *blood_mac_nswindow(uint64_t host);

// The standalone tests substitute an inert NSView at compile time.
#ifndef BC_PREVIEW_CLASS
#define BC_PREVIEW_CLASS QLPreviewView
#endif

@interface BCPreviewPane : NSView
@property (nonatomic, strong) BC_PREVIEW_CLASS *preview;
@property (nonatomic, copy) NSString *path;
@property (nonatomic, strong) NSTimer *pending;
@end

@implementation BCPreviewPane {
    BOOL _forwardingWheel;
}

// Blood sends keys to AppKit when a hosted sibling owns focus. Keep Quick
// Look's buttons, links and media controls out of the mouse and key paths.
- (BOOL)acceptsFirstResponder { return NO; }
- (BOOL)performKeyEquivalent:(NSEvent *)event { (void)event; return NO; }
- (NSView *)hitTest:(NSPoint)point { return [super hitTest:point] ? self : nil; }
- (void)mouseDown:(NSEvent *)event { (void)event; }

- (void)scrollWheel:(NSEvent *)event {
    // An unhandled wheel can bubble back up through the responder chain.
    if (_forwardingWheel) return;
    NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
    _forwardingWheel = YES;
    [[self.preview hitTest:point] scrollWheel:event];
    _forwardingWheel = NO;
}

- (void)showPath:(NSString *)path {
    if ([self.path isEqualToString:path]) return;
    self.path = path;
    [self.pending invalidate];
    self.pending = nil;
    // Supply the directory hint explicitly so Foundation doesn't stat the path.
    NSURL *url = [NSURL fileURLWithPath:path isDirectory:[path hasSuffix:@"/"]];
    id<QLPreviewItem> current = self.preview.previewItem;
    if (!current || [url isEqual:current]) {
        if (!current) self.preview.previewItem = url;
        self.preview.hidden = NO;
        return;
    }
    // First open is immediate. Coalesce arrow repeats and hide stale content.
    self.preview.hidden = YES;
    __weak BCPreviewPane *weakPane = self;
    self.pending = [NSTimer scheduledTimerWithTimeInterval:0.08 repeats:NO block:^(NSTimer *timer) {
        BCPreviewPane *pane = weakPane;
        if (pane.pending != timer) return;
        pane.pending = nil;
        pane.preview.previewItem = url;
        pane.preview.hidden = NO;
    }];
}

- (void)close {
    [self.pending invalidate];
    self.pending = nil;
    self.path = nil;
    self.preview.previewItem = nil;
    [self.preview close];
    [self removeFromSuperview];
}
@end

static NSView *preview_root(uint64_t host) {
    if (!host || !NSThread.isMainThread) return nil;
    return ((__bridge NSWindow *)blood_mac_nswindow(host)).contentView;
}

static BCPreviewPane *preview_in(NSView *root) {
    for (NSView *child in root.subviews)
        if ([child isKindOfClass:BCPreviewPane.class]) return (BCPreviewPane *)child;
    return nil;
}

uint64_t bloodcast_mac_preview_sync(uint64_t host, float x, float y, float w, float h,
                                    const uint8_t *path, size_t len, uint64_t dark) {
    @autoreleasepool {
        NSView *root = preview_root(host);
        if (!root) return 0;
        BCPreviewPane *pane = preview_in(root);
        NSString *name = nil;
        if (path && len && path[0] == '/' && !(len > 1 && path[1] == '/') && !memchr(path, 0, len))
            name = [[NSString alloc] initWithBytes:path length:len encoding:NSUTF8StringEncoding];
        if (!name || !isfinite(x) || !isfinite(y) || !isfinite(w) || !isfinite(h) || w <= 0 || h <= 0) {
            [pane close];
            return 0;
        }
        NSRect frame = NSMakeRect(x, root.isFlipped ? y : NSHeight(root.bounds) - y - h, w, h);
        if (!pane) {
            pane = [[BCPreviewPane alloc] initWithFrame:frame];
            pane.preview = [[BC_PREVIEW_CLASS alloc] initWithFrame:pane.bounds style:QLPreviewViewStyleCompact];
            if (!pane.preview) return 0;
            pane.preview.autostarts = NO;
            pane.preview.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
            [pane addSubview:pane.preview];
            // Keep Blood's overlay surface above the preview.
            NSView *metal = nil;
            for (NSView *child in root.subviews) {
                if ([child conformsToProtocol:@protocol(NSTextInputClient)] && child.acceptsFirstResponder) {
                    metal = child;
                    break;
                }
            }
            [root addSubview:pane positioned:NSWindowAbove relativeTo:metal];
        }
        if (!NSEqualRects(pane.frame, frame)) pane.frame = frame;
        NSAppearanceName appearance = dark ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua;
        if (![pane.appearance.name isEqualToString:appearance])
            pane.appearance = [NSAppearance appearanceNamed:appearance];
        [pane showPath:name];
        return 1;
    }
}

uint64_t bloodcast_mac_preview_hide(uint64_t host) {
    @autoreleasepool {
        BCPreviewPane *pane = preview_in(preview_root(host));
        [pane close];
        return pane != nil;
    }
}
