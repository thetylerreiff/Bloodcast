#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <QuartzCore/QuartzCore.h>

// Public bridge in Blood's mac/ui_abi.h. The returned window is autoreleased, or
// NULL for a headless or closed shell. AppKit owns the editor with the window.
extern void *blood_mac_nswindow(uint64_t host);
extern void bloodcast_mac_editor_signal(uint64_t action);

enum {
    BC_EDITOR_DARK = 1, BC_EDITOR_FOCUS = 2, BC_EDITOR_SCRIPT = 4,
    BC_EDITOR_NOTES = 8, BC_EDITOR_COVERED = 16,
};
enum {
    BC_EDIT_CHANGED = 10, BC_EDIT_SAVE, BC_EDIT_ESCAPE, BC_EDIT_ACTIONS,
    BC_EDIT_TAB, BC_EDIT_BACKTAB, BC_EDIT_CLOSE, BC_EDIT_CLOSE_NOTES,
    BC_EDIT_NEW_NOTE, BC_EDIT_FOCUSED, BC_EDIT_FIND_NOTE,
};

@interface BCTextView : NSTextView
@property (nonatomic) uint64_t identity;
@property (nonatomic) BOOL notesWindow;
@property (nonatomic) BOOL dirty;
@property (nonatomic) BOOL updating;
@property (nonatomic, copy) NSString *placeholder;
@property (nonatomic, strong) NSUndoManager *history;
@property (nonatomic, weak) NSView *metalView;
@end

@implementation BCTextView

// Keep the undo stack local to this draft, including when switching notes.
- (NSUndoManager *)undoManager {
    if (!_history) _history = [NSUndoManager new];
    return _history;
}

- (void)drawRect:(NSRect)rect {
    [super drawRect:rect];
    if (!self.string.length && !self.hasMarkedText) {
        NSRect box = NSInsetRect(self.bounds, self.textContainerInset.width, self.textContainerInset.height);
        [self.placeholder drawInRect:box withAttributes:@{
            NSFontAttributeName: self.font,
            NSForegroundColorAttributeName: NSColor.secondaryLabelColor,
        }];
    }
}

- (void)markChanged {
    if (self.updating || self.hasMarkedText || self.dirty) return;
    self.dirty = YES;
    self.needsDisplay = YES;
    bloodcast_mac_editor_signal(BC_EDIT_CHANGED);
}

- (void)didChangeText {
    [super didChangeText];
    [self markChanged];
}

- (void)unmarkText {
    BOOL wasMarked = self.hasMarkedText;
    [super unmarkText];
    if (wasMarked) [self markChanged];
}

- (void)mouseDown:(NSEvent *)event {
    if (!self.notesWindow) bloodcast_mac_editor_signal(BC_EDIT_FOCUSED);
    [super mouseDown:event];
}

- (void)returnFocus {
    if (self.window.firstResponder == self) [self.window makeFirstResponder:self.metalView];
}

// All other shortcuts and text composition continue through AppKit's responder
// chain, including Quit, copy, paste, undo and input-method candidate actions.
- (BOOL)performKeyEquivalent:(NSEvent *)event {
    NSEventModifierFlags mods = event.modifierFlags & (NSEventModifierFlagCommand |
        NSEventModifierFlagShift | NSEventModifierFlagControl | NSEventModifierFlagOption);
    if (self.window.firstResponder == self && !self.hasMarkedText && mods == NSEventModifierFlagCommand) {
        NSString *key = event.charactersIgnoringModifiers.lowercaseString;
        uint64_t action = 0;
        if ([key isEqualToString:@"w"]) action = self.notesWindow ? BC_EDIT_CLOSE_NOTES : BC_EDIT_CLOSE;
        else if (self.notesWindow && [key isEqualToString:@"n"]) action = BC_EDIT_NEW_NOTE;
        else if (self.notesWindow && [key isEqualToString:@"f"]) {
            [self returnFocus];
            action = BC_EDIT_FIND_NOTE;
        }
        else if (!self.notesWindow && [key isEqualToString:@"k"]) action = BC_EDIT_ACTIONS;
        else if (!self.notesWindow && ([key isEqualToString:@"s"] ||
                 event.keyCode == kVK_Return || event.keyCode == kVK_ANSI_KeypadEnter)) action = BC_EDIT_SAVE;
        if (action) {
            if (!event.isARepeat) bloodcast_mac_editor_signal(action);
            return YES;
        }
    }
    return [super performKeyEquivalent:event];
}

- (void)keyDown:(NSEvent *)event {
    if (!self.notesWindow && !self.hasMarkedText &&
        !(event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagOption | NSEventModifierFlagControl))) {
        if (event.keyCode == kVK_Tab) {
            [self returnFocus];
            bloodcast_mac_editor_signal(event.modifierFlags & NSEventModifierFlagShift ? BC_EDIT_BACKTAB : BC_EDIT_TAB);
            return;
        }
        if (event.keyCode == kVK_Escape) {
            bloodcast_mac_editor_signal(BC_EDIT_ESCAPE);
            return;
        }
    }
    [super keyDown:event];
}
@end

static NSView *editor_root(uint64_t host) {
    if (!host || !NSThread.isMainThread) return nil;
    return ((__bridge NSWindow *)blood_mac_nswindow(host)).contentView;
}

static BCTextView *editor_in(NSView *root) {
    for (NSView *child in root.subviews) {
        if (![child isKindOfClass:NSScrollView.class]) continue;
        id document = ((NSScrollView *)child).documentView;
        if ([document isKindOfClass:BCTextView.class]) return document;
    }
    return nil;
}

static BCTextView *mount_editor(NSView *root, NSRect frame, uint64_t identity, uint64_t flags) {
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:frame];
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    scroll.borderType = NSNoBorder;
    scroll.wantsLayer = YES;
    scroll.layer.cornerRadius = 5;
    scroll.layer.masksToBounds = YES;

    NSSize area = scroll.contentSize;
    BCTextView *text = [[BCTextView alloc] initWithFrame:NSMakeRect(0, 0, area.width, area.height)];
    text.identity = identity;
    text.notesWindow = (flags & BC_EDITOR_NOTES) != 0;
    text.richText = NO;
    text.importsGraphics = NO;
    text.allowsUndo = YES;
    text.automaticQuoteSubstitutionEnabled = NO;
    text.automaticDashSubstitutionEnabled = NO;
    text.automaticSpellingCorrectionEnabled = NO;
    text.automaticTextReplacementEnabled = NO;
    text.smartInsertDeleteEnabled = NO;
    text.font = (flags & BC_EDITOR_SCRIPT) ? [NSFont monospacedSystemFontOfSize:13 weight:NSFontWeightRegular]
                                         : [NSFont systemFontOfSize:13];
    text.textColor = NSColor.labelColor;
    text.insertionPointColor = NSColor.labelColor;
    text.textContainerInset = NSMakeSize(8, 5);
    text.textContainer.lineFragmentPadding = 0;
    text.verticallyResizable = YES;
    text.horizontallyResizable = NO;
    text.maxSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
    text.autoresizingMask = NSViewWidthSizable;
    text.textContainer.containerSize = NSMakeSize(area.width, CGFLOAT_MAX);
    text.textContainer.widthTracksTextView = YES;
    scroll.documentView = text;

    // Blood routes events to hosted siblings above its flipped Metal surface.
    // Mount immediately above that surface so overlays retain hit-test priority.
    for (NSView *child in root.subviews) {
        if ([child conformsToProtocol:@protocol(NSTextInputClient)] && child.acceptsFirstResponder) {
            text.metalView = child;
            break;
        }
    }
    [root addSubview:scroll positioned:NSWindowAbove relativeTo:text.metalView];
    return text;
}

static NSString *editor_string(const uint8_t *bytes, size_t len) {
    return len ? [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding] : @"";
}

uint64_t bloodcast_mac_editor_sync(uint64_t host, uint64_t identity, float x, float y, float w, float h,
                                   uint64_t flags, const uint8_t *bytes, size_t len,
                                   const uint8_t *hint, size_t hint_len) {
    @autoreleasepool {
        NSView *root = editor_root(host);
        if (!root || w <= 4 || h <= 4) return 0;
        NSRect frame = NSInsetRect(NSMakeRect(x, root.isFlipped ? y : NSHeight(root.bounds) - y - h, w, h), 2, 2);
        BCTextView *text = editor_in(root);
        if (text && text.identity != identity) {
            [text returnFocus];
            [text.enclosingScrollView removeFromSuperview];
            text = nil;
        }
        if (!text) text = mount_editor(root, frame, identity, flags);
        NSScrollView *scroll = text.enclosingScrollView;
        if (!NSEqualRects(scroll.frame, frame)) scroll.frame = frame;
        NSSize minSize = NSMakeSize(0, scroll.contentSize.height);
        if (!NSEqualSizes(text.minSize, minSize)) text.minSize = minSize;
        NSAppearanceName appearance = (flags & BC_EDITOR_DARK) ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua;
        if (![scroll.appearance.name isEqualToString:appearance]) {
            scroll.appearance = [NSAppearance appearanceNamed:appearance];
            NSColor *fill = (flags & BC_EDITOR_DARK)
                ? [NSColor colorWithSRGBRed:29.0/255 green:29.0/255 blue:29.0/255 alpha:1]
                : NSColor.whiteColor;
            scroll.backgroundColor = fill;
            text.backgroundColor = fill;
        }
        NSString *placeholder = editor_string(hint, hint_len);
        if (![text.placeholder isEqualToString:placeholder]) {
            text.placeholder = placeholder;
            text.accessibilityLabel = placeholder;
            text.needsDisplay = YES;
        }
        // A redraw may precede the wake-pipe callback carrying the user's edit.
        if (!text.dirty && !text.hasMarkedText) {
            NSString *value = editor_string(bytes, len);
            if (value && ![text.string isEqualToString:value]) {
                text.updating = YES;
                text.string = value;
                [text.undoManager removeAllActions];
                text.selectedRange = NSMakeRange(0, 0);
                [text scrollRangeToVisible:text.selectedRange];
                text.updating = NO;
            }
        }
        BOOL covered = (flags & BC_EDITOR_COVERED) != 0;
        if (covered) [text returnFocus];
        if (scroll.hidden != covered) scroll.hidden = covered;
        if (!covered && (flags & BC_EDITOR_FOCUS) && root.window.firstResponder != text)
            [root.window makeFirstResponder:text];
        return 1;
    }
}

uint64_t bloodcast_mac_editor_hide(uint64_t host) {
    @autoreleasepool {
        BCTextView *text = editor_in(editor_root(host));
        [text returnFocus];
        [text.enclosingScrollView removeFromSuperview];
        return text != nil;
    }
}

// Both calls use length + 1, so clearing the last character is distinguishable
// from a clean editor. An undersized read never consumes a pending edit.
uint64_t bloodcast_mac_editor_dirty_length(uint64_t host) {
    @autoreleasepool {
        BCTextView *text = editor_in(editor_root(host));
        if (!text.dirty || text.hasMarkedText) return 0;
        return [text.string lengthOfBytesUsingEncoding:NSUTF8StringEncoding] + 1;
    }
}

uint64_t bloodcast_mac_editor_read(uint64_t host, uint8_t *out, size_t capacity) {
    @autoreleasepool {
        BCTextView *text = editor_in(editor_root(host));
        if (!text.dirty || text.hasMarkedText) return 0;
        NSData *data = [text.string dataUsingEncoding:NSUTF8StringEncoding];
        if (!data || data.length > capacity || (data.length && !out)) return 0;
        if (data.length) memcpy(out, data.bytes, data.length);
        text.dirty = NO;
        return data.length + 1;
    }
}

uint64_t bloodcast_mac_editor_insert(uint64_t host, const uint8_t *bytes, size_t len) {
    @autoreleasepool {
        BCTextView *text = editor_in(editor_root(host));
        NSString *token = editor_string(bytes, len);
        if (!text || text.enclosingScrollView.hidden || !token.length || text.hasMarkedText) return 0;
        [text.window makeFirstResponder:text];
        [text insertText:token replacementRange:text.selectedRange];
        [text scrollRangeToVisible:text.selectedRange];
        if (!text.notesWindow) bloodcast_mac_editor_signal(BC_EDIT_FOCUSED);
        return 1;
    }
}
