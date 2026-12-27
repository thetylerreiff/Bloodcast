// Run as a standalone command-line program. No application, windows or global events.
#import "../editor_mac.m"
#import <assert.h>
#import <stdio.h>

@interface FakeHost : NSObject
@property (nonatomic, strong) NSView *contentView;
@property (nonatomic, weak) NSResponder *firstResponder;
@end
@implementation FakeHost
- (BOOL)makeFirstResponder:(NSResponder *)responder { self.firstResponder = responder; return YES; }
@end

@interface TestEditor : BCTextView
@property (nonatomic, weak) FakeHost *fakeWindow;
@end
@implementation TestEditor
- (NSWindow *)window { return (NSWindow *)self.fakeWindow; }
@end

static NSEvent *key(unsigned short code, NSString *value, NSEventModifierFlags flags) {
    return [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:flags
        timestamp:0 windowNumber:0 context:nil characters:value charactersIgnoringModifiers:value
        isARepeat:NO keyCode:code];
}

// Stub the host's window lookup with an unattached hierarchy of real AppKit views.
static FakeHost *fake[3];
static unsigned events[32];
void *blood_mac_nswindow(uint64_t host) { return host > 2 ? NULL : (__bridge void *)fake[host]; }
void bloodcast_mac_editor_signal(uint64_t action) { assert(action < 32); events[action]++; }

static void syncDoc(uint64_t host, uint64_t identity, uint64_t flags, NSString *value) {
    const uint8_t *bytes = (const uint8_t *)value.UTF8String;
    const char *placeholder = "Type here";
    assert(bloodcast_mac_editor_sync(host, identity, 30, 90, 450, 140, flags, bytes, strlen((char *)bytes),
        (const uint8_t *)placeholder, strlen(placeholder)) == 1);
}

static void readDoc(uint64_t host, NSString *expected) {
    uint64_t count = [expected lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    assert(bloodcast_mac_editor_dirty_length(host) == count + 1);
    uint8_t buf[4096] = {};
    assert(count <= sizeof buf);
    if (count) {
        assert(bloodcast_mac_editor_read(host, buf, count - 1) == 0);
        assert(bloodcast_mac_editor_dirty_length(host) == count + 1);
    }
    assert(bloodcast_mac_editor_read(host, buf, count) == count + 1);
    assert(!memcmp(buf, expected.UTF8String, count));
    assert(!bloodcast_mac_editor_dirty_length(host));
}

int main(void) {
    @autoreleasepool {
        for (int i = 1; i <= 2; i++) {
            fake[i] = [FakeHost new];
            fake[i].contentView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 750, 475)];
        }
        assert(!bloodcast_mac_editor_dirty_length(0));
        assert(!bloodcast_mac_editor_hide(3));
        syncDoc(1, 7, 1, @"First\nSecond");
        syncDoc(2, 9, 8, @"Another note");
        BCTextView *a = editor_in(fake[1].contentView);
        BCTextView *b = editor_in(fake[2].contentView);
        assert(a != nil && b != nil && a != b);
        assert(!a.richText && a.allowsUndo && !a.automaticQuoteSubstitutionEnabled);
        assert(NSEqualRects(a.enclosingScrollView.frame, NSMakeRect(32, 247, 446, 136)));
        assert(a.string.length == 12);
        assert(!a.dirty && !b.dirty);
        assert(b.notesWindow && !a.notesWindow);

        // Token insertion replaces just the selection. UTF-8 reads are all-or-nothing.
        a.selectedRange = NSMakeRange(6, 6);
        const char *token = "{date}";
        assert(bloodcast_mac_editor_insert(1, (const uint8_t *)token, strlen(token)));
        assert(events[BC_EDIT_FOCUSED] == 1);
        [a insertText:@"\n\tHello 👨‍👧‍👧\né" replacementRange:a.selectedRange];
        assert(events[BC_EDIT_CHANGED] == 1);
        syncDoc(1, 7, 0, @"stale");
        assert([a.string isEqualToString:@"First\n{date}\n\tHello 👨‍👧‍👧\né"]);
        assert([b.string isEqualToString:@"Another note"]);
        readDoc(1, @"First\n{date}\n\tHello 👨‍👧‍👧\né");

        // Covering the editor with an action menu keeps its selection.
        a.selectedRange = NSMakeRange(1, 3);
        syncDoc(1, 7, 16, a.string);
        assert(a.enclosingScrollView.hidden);
        assert(!bloodcast_mac_editor_insert(1, (const uint8_t *)token, strlen(token)));
        syncDoc(1, 7, 1, a.string);
        assert(!a.enclosingScrollView.hidden && NSEqualRanges(a.selectedRange, NSMakeRange(1, 3)));
        [a insertText:@"" replacementRange:NSMakeRange(0, a.string.length)];
        readDoc(1, @"");

        // A redraw cannot replace the in-progress IME candidate.
        [a setMarkedText:@"な" selectedRange:NSMakeRange(1, 0) replacementRange:NSMakeRange(0, 0)];
        assert(a.hasMarkedText && !bloodcast_mac_editor_dirty_length(1));
        syncDoc(1, 7, 1, @"");
        assert(a.hasMarkedText);
        [a insertText:@"名" replacementRange:a.markedRange];
        assert(!a.hasMarkedText);
        readDoc(1, @"名");

        // Changing the document identity clears the previous undo stack.
        [b insertText:@"replacement" replacementRange:NSMakeRange(0, b.string.length)];
        readDoc(2, @"replacement");
        assert(b.undoManager.canUndo);
        [b.undoManager undo];
        readDoc(2, @"Another note");
        [b.undoManager redo];
        readDoc(2, @"replacement");
        syncDoc(2, 20, 8, @"Replaced\nBody");
        BCTextView *fresh = editor_in(fake[2].contentView);
        assert(fresh != b && !fresh.undoManager.canUndo);
        assert([fresh.string isEqualToString:@"Replaced\nBody"]);
        assert(bloodcast_mac_editor_hide(1));
        assert(!editor_in(fake[1].contentView));
        assert(editor_in(fake[2].contentView) == fresh);
        assert(!bloodcast_mac_editor_hide(1));
        assert(bloodcast_mac_editor_hide(2));

        // Long scripts wrap to the viewport and grow vertically.
        NSString *script = [@"echo " stringByPaddingToLength:1600 withString:@"long argument " startingAtIndex:0];
        syncDoc(1, 22, 4, script);
        BCTextView *code = editor_in(fake[1].contentView);
        [code.layoutManager ensureLayoutForTextContainer:code.textContainer];
        assert(code.textContainer.widthTracksTextView && code.enclosingScrollView.hasVerticalScroller);
        assert(NSHeight([code.layoutManager usedRectForTextContainer:code.textContainer]) > 140.0);
        assert(bloodcast_mac_editor_hide(1));

        // Direct, in-process dispatch to an isolated first responder.
        TestEditor *proxy = [[TestEditor alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)];
        proxy.fakeWindow = fake[1];
        fake[1].firstResponder = proxy;
        assert([proxy performKeyEquivalent:key(kVK_Return, @"\r", NSEventModifierFlagCommand)]);
        assert([proxy performKeyEquivalent:key(kVK_ANSI_S, @"s", NSEventModifierFlagCommand)]);
        assert([proxy performKeyEquivalent:key(kVK_ANSI_K, @"k", NSEventModifierFlagCommand)]);
        assert([proxy performKeyEquivalent:key(kVK_ANSI_W, @"w", NSEventModifierFlagCommand)]);
        [proxy keyDown:key(kVK_Escape, @"\033", 0)];
        [proxy keyDown:key(kVK_Tab, @"\t", 0)];
        assert(fake[1].firstResponder == nil);
        [proxy keyDown:key(kVK_Tab, @"\t", NSEventModifierFlagShift)];
        assert(events[BC_EDIT_TAB] == 1 && events[BC_EDIT_BACKTAB] == 1);
        assert(events[BC_EDIT_SAVE] == 2 && events[BC_EDIT_ACTIONS] == 1);
        assert(events[BC_EDIT_ESCAPE] == 1 && events[BC_EDIT_CLOSE] == 1);
        proxy.notesWindow = YES;
        fake[1].firstResponder = proxy;
        assert([proxy performKeyEquivalent:key(kVK_ANSI_N, @"n", NSEventModifierFlagCommand)]);
        assert([proxy performKeyEquivalent:key(kVK_ANSI_W, @"w", NSEventModifierFlagCommand)]);
        assert(events[BC_EDIT_CLOSE_NOTES] == 1 && events[BC_EDIT_NEW_NOTE] == 1);
        assert(![proxy performKeyEquivalent:key(kVK_ANSI_Q, @"q", NSEventModifierFlagCommand)]);
        assert([proxy performKeyEquivalent:key(kVK_ANSI_F, @"f", NSEventModifierFlagCommand)]);
        assert(events[BC_EDIT_FIND_NOTE] == 1 && fake[1].firstResponder == nil);
        proxy.fakeWindow = nil;
        puts("offscreen editor checks passed");
    }
}
