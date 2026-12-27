// Exercise AppKit's real key-equivalent and menu routing without launching Bloodcast,
// showing a window, or sending any keystrokes outside this background-only process.
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <assert.h>
#import <poll.h>
#import "../mac_host.m"
void *blood_mac_nswindow(uint64_t host) { (void)host; return NULL; }

static NSEvent *chord(NSString *key, unsigned short code) {
    return [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:NSEventModifierFlagCommand
        timestamp:0 windowNumber:0 context:nil characters:key charactersIgnoringModifiers:key isARepeat:NO keyCode:code];
}

int main(void) {
    @autoreleasepool {
        NSApplication *app = NSApplication.sharedApplication;
        assert(app.activationPolicy == NSApplicationActivationPolicyProhibited);
        assert(!app.isActive && app.windows.count == 0);
        // Blood installs cmdQuit: as the native Quit equivalent before the runner sees the event.
        NSMenu *mainMenu = [NSMenu new], *applicationMenu = [[NSMenu alloc] initWithTitle:@"Bloodcast"];
        NSMenuItem *top = [mainMenu addItemWithTitle:@"Bloodcast" action:nil keyEquivalent:@""];
        top.submenu = applicationMenu;
        NSMenuItem *quit = [applicationMenu addItemWithTitle:@"Quit Bloodcast" action:NSSelectorFromString(@"cmdQuit:") keyEquivalent:@"q"];
        app.mainMenu = mainMenu;
        install_app_menu(app);
        install_app_menu(app); // Changing icon visibility must not duplicate native menu items.
        assert(applicationMenu.numberOfItems == 3);
        assert([applicationMenu performKeyEquivalent:chord(@",", kVK_ANSI_Comma)]);
        assert(bloodcast_mac_poll_action() == BC_ACTION_SETTINGS && !bloodcast_mac_quit_requested());
        assert([applicationMenu performKeyEquivalent:chord(@"q", kVK_ANSI_Q)]);
        struct pollfd wake = { .fd = bloodcast_mac_wake_fd(), .events = POLLIN };
        assert(poll(&wake, 1, 0) == 1 && (wake.revents & POLLIN));
        assert(bloodcast_mac_quit_requested() && bloodcast_mac_poll_action() == BC_ACTION_QUIT);
        atomic_store(&g_quit_requested, false);
        [applicationMenu performActionForItemAtIndex:[applicationMenu indexOfItem:quit]];
        assert(bloodcast_mac_quit_requested() && bloodcast_mac_poll_action() == BC_ACTION_QUIT);
        assert(!app.isActive && app.windows.count == 0);
        printf("AppKit routed Settings, Command-Q and Quit through the process-local menu. No windows or activation.\n");
    }
}
