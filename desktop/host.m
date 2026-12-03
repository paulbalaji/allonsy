#import <Cocoa/Cocoa.h>
#import <WebKit/WebKit.h>

static NSString *const CloseToTrayKey = @"CloseToTray";

static BOOL readFlag(id value) {
    return [value isKindOfClass:NSNumber.class] && [value boolValue];
}

@interface AllonsyHost : NSObject <NSApplicationDelegate, NSMenuDelegate, NSOpenSavePanelDelegate, NSWindowDelegate, WKNavigationDelegate, WKScriptMessageHandlerWithReply>
@property(nonatomic) NSWindow *window;
@property(nonatomic) WKWebView *web;
@property(nonatomic) NSURL *page;
@property(nonatomic) NSURL *engine;
@property(nonatomic) BOOL smoke;
@property(nonatomic) BOOL closeToTray;
@property(nonatomic) NSStatusItem *statusItem;
@property(nonatomic) NSMenuItem *traySummary;
@property(nonatomic) NSMenuItem *trayRun;
@property(nonatomic) NSMenuItem *trayPause;
@property(nonatomic) NSMenuItem *trayResume;
@end

@implementation AllonsyHost

- (void)showWindow:(id)sender {
    (void)sender;
    if (self.window.isMiniaturized) [self.window deminiaturize:nil];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

- (void)trayAction:(NSMenuItem *)sender {
    NSString *action = sender.representedObject;
    if ([action isEqualToString:@"paste"]) [self showWindow:nil];
    NSString *script = [NSString stringWithFormat:@"void window.allonsyTrayAction?.('%@')", action];
    [self.web evaluateJavaScript:script completionHandler:nil];
}

- (NSMenuItem *)addTrayAction:(NSString *)title action:(NSString *)action toMenu:(NSMenu *)menu {
    NSMenuItem *item = [menu addItemWithTitle:title action:@selector(trayAction:) keyEquivalent:@""];
    item.target = self;
    item.representedObject = action;
    return item;
}

- (void)menuWillOpen:(NSMenu *)menu {
    (void)menu;
    [self.web evaluateJavaScript:@"void window.allonsyTrayRefresh?.()" completionHandler:nil];
}

- (void)installTray {
    self.statusItem = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    NSURL *iconURL = [NSBundle.mainBundle URLForResource:@"allonsy-mark" withExtension:@"png"];
    NSImage *icon = iconURL ? [[NSImage alloc] initWithContentsOfURL:iconURL] : nil;
    if (icon) {
        icon.size = NSMakeSize(18, 18);
        self.statusItem.button.image = icon;
    } else self.statusItem.button.title = @"Allonsy";
    self.statusItem.button.toolTip = @"Allonsy";
    self.statusItem.button.accessibilityLabel = @"Allonsy";

    NSMenu *menu = [NSMenu new];
    menu.delegate = self;
    menu.autoenablesItems = NO;
    self.traySummary = [menu addItemWithTitle:@"Allonsy" action:nil keyEquivalent:@""];
    self.traySummary.enabled = NO;
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItemWithTitle:@"Show Allonsy" action:@selector(showWindow:) keyEquivalent:@""].target = self;
    [self addTrayAction:@"Review clipboard links" action:@"paste" toMenu:menu];
    self.trayRun = [self addTrayAction:@"Run queue" action:@"run" toMenu:menu];
    self.trayPause = [self addTrayAction:@"Pause download" action:@"pause" toMenu:menu];
    self.trayResume = [self addTrayAction:@"Resume paused download" action:@"resume" toMenu:menu];
    self.trayRun.enabled = self.trayPause.enabled = self.trayResume.enabled = NO;
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItemWithTitle:@"Quit Allonsy" action:@selector(terminate:) keyEquivalent:@""].target = NSApp;
    self.statusItem.menu = menu;
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    NSBundle *bundle = NSBundle.mainBundle;
    self.page = [bundle URLForResource:@"index" withExtension:@"html"];
    self.engine = [[bundle.executableURL URLByDeletingLastPathComponent] URLByAppendingPathComponent:@"allonsy-engine"];

    WKWebViewConfiguration *configuration = [WKWebViewConfiguration new];
    configuration.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
    if (@available(macOS 14.0, *)) {
        configuration.preferences.inactiveSchedulingPolicy = WKInactiveSchedulingPolicyThrottle;
    }
    [configuration.userContentController addUserScript:[[WKUserScript alloc]
        initWithSource:@"window.allonsyHasTray = true;"
        injectionTime:WKUserScriptInjectionTimeAtDocumentStart forMainFrameOnly:YES]];
    [configuration.userContentController addScriptMessageHandlerWithReply:self
        contentWorld:WKContentWorld.pageWorld name:@"allonsy"];
    self.web = [[WKWebView alloc] initWithFrame:NSZeroRect configuration:configuration];
    self.web.navigationDelegate = self;

    self.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1090, 750)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
        backing:NSBackingStoreBuffered defer:NO];
    self.window.title = @"Allonsy";
    self.window.minSize = NSMakeSize(740, 530);
    self.window.delegate = self;
    self.window.contentView = self.web;
    self.closeToTray = !self.smoke && [NSUserDefaults.standardUserDefaults boolForKey:CloseToTrayKey];
    [self installTray];
    [self.web loadFileURL:self.page allowingReadAccessToURL:self.page.URLByDeletingLastPathComponent];
    [self.window center];
    [self showWindow:nil];
    if (self.smoke) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            exit(1);
        });
    }
}

- (BOOL)windowShouldClose:(NSWindow *)sender {
    if (!self.closeToTray || !self.statusItem) return YES;
    [sender orderOut:nil];
    return NO;
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)visible {
    (void)sender;
    if (!visible) [self showWindow:nil];
    return YES;
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    (void)sender;
    return YES;
}

- (void)webView:(WKWebView *)webView decidePolicyForNavigationAction:(WKNavigationAction *)navigationAction
    decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    (void)webView;
    NSURL *url = navigationAction.request.URL;
    BOOL allowed = url.isFileURL && [url.path isEqualToString:self.page.path] && navigationAction.targetFrame.isMainFrame;
    decisionHandler(allowed ? WKNavigationActionPolicyAllow : WKNavigationActionPolicyCancel);
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    (void)navigation;
    if (!self.smoke) return;
    BOOL testPlayback = [NSProcessInfo.processInfo.environment[@"ALLONSY_TEST_PLAYBACK"] isEqualToString:@"1"];
    NSString *script = @"const bridge = window.webkit.messageHandlers.allonsy;"
        "const reply = await bridge.postMessage({ op: 'snapshot' });"
        "const tray = await bridge.postMessage({ op: 'tray_get' });"
        "const snapshot = JSON.parse(reply);"
        "if (!snapshot.ok || !tray.ok || !tray.data.available || tray.data.enabled ||"
        "    typeof linksIn !== 'function' || getComputedStyle(document.body).display !== 'grid') return false;"
        "if (!testPlayback) return true;"
        "const [file] = snapshot.data.media;"
        "await refresh();"
        "document.querySelector('[data-page=library]').click();"
        "const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));"
        "const playButton = () => document.querySelector(`[data-control=play-${file.id}]`);"
        "for (let attempt = 0; !playButton() && attempt < 30; attempt++) await sleep(100);"
        "playButton().click();"
        "const video = document.querySelector('#library-player-media');"
        "for (let attempt = 0; video.readyState < 2 && attempt < 100; attempt++) await sleep(100);"
        "if (video.readyState < 2) throw new Error(document.querySelector('#library-player-status').textContent);"
        "const endpoint = video.src.replace(/media$/, 'status');"
        "video.currentTime = 0.25;"
        "await video.play();"
        "for (let attempt = 0; video.currentTime < 0.31 && attempt < 30; attempt++) await sleep(100);"
        "if (video.currentTime < 0.31) throw new Error('Playback did not advance');"
        "document.querySelector('#close-library-player').click();"
        "for (let attempt = 0; attempt < 10; attempt++) {"
        "  await sleep(250);"
        "  if (await fetch(endpoint, {cache: 'no-store'}).then(() => false, () => true)) return true;"
        "}"
        "throw new Error('Playback worker stayed active after close');";
    [webView callAsyncJavaScript:script arguments:@{@"testPlayback": @(testPlayback)} inFrame:nil inContentWorld:WKContentWorld.pageWorld
        completionHandler:^(id result, NSError *error) {
        if (error != nil) {
            NSString *reason = error.userInfo[@"WKJavaScriptExceptionMessage"] ?: error.localizedDescription;
            fprintf(stderr, "%s\n", reason.UTF8String);
        }
        if (error != nil || ![result isEqual:@YES] || ![self windowShouldClose:self.window]) exit(1);
        self.closeToTray = YES;
        BOOL hidden = ![self windowShouldClose:self.window] && !self.window.isVisible;
        [self showWindow:nil];
        exit(hidden && self.window.isVisible ? 0 : 1);
    }];
}

- (void)userContentController:(WKUserContentController *)controller didReceiveScriptMessage:(WKScriptMessage *)message
    replyHandler:(void (^)(id, NSString *))reply {
    (void)controller;
    if (!message.frameInfo.isMainFrame || ![message.frameInfo.request.URL.path isEqualToString:self.page.path] ||
        ![message.body isKindOfClass:NSDictionary.class]) {
        reply(nil, @"Invalid desktop request.");
        return;
    }
    id op = message.body[@"op"];
    if ([op isEqual:@"tray_get"] || [op isEqual:@"tray_set"]) {
        if ([op isEqual:@"tray_set"]) {
            self.closeToTray = self.statusItem && readFlag(message.body[@"enabled"]);
            if (!self.smoke) [NSUserDefaults.standardUserDefaults setBool:self.closeToTray forKey:CloseToTrayKey];
        }
        reply(@{@"ok": @YES, @"data": @{@"available": @(self.statusItem != nil), @"enabled": @(self.closeToTray)}}, nil);
        return;
    }
    if ([op isEqual:@"tray_status"]) {
        id summary = message.body[@"summary"];
        if ([summary isKindOfClass:NSString.class] && [summary length] <= 100) self.traySummary.title = summary;
        self.trayRun.enabled = readFlag(message.body[@"run"]);
        self.trayPause.enabled = readFlag(message.body[@"pause"]);
        self.trayResume.enabled = readFlag(message.body[@"resume"]);
        reply(@{@"ok": @YES}, nil);
        return;
    }
    if ([message.body[@"op"] isEqual:@"clipboard_available"]) {
        NSArray<NSPasteboardType> *types = NSPasteboard.generalPasteboard.types;
        reply(@{@"ok": @YES, @"data": @([types containsObject:NSPasteboardTypeURL] ||
            [types containsObject:NSPasteboardTypeString])}, nil);
        return;
    }
    if ([message.body[@"op"] isEqual:@"paste_links"]) {
        NSPasteboard *pasteboard = NSPasteboard.generalPasteboard;
        NSString *text = [pasteboard stringForType:NSPasteboardTypeString] ?: [pasteboard stringForType:NSPasteboardTypeURL];
        if (text.length > 48 * 1024) {
            reply(@{@"ok": @NO, @"message": @"Paste a smaller batch of links."}, nil);
        } else {
            reply(@{@"ok": @YES, @"data": text ?: @""}, nil);
        }
        return;
    }
    BOOL chooseDirectory = [message.body[@"op"] isEqual:@"choose_directory"];
    if (chooseDirectory || [message.body[@"op"] isEqual:@"choose_file"]) {
        NSOpenPanel *panel = NSOpenPanel.openPanel;
        panel.canChooseDirectories = chooseDirectory;
        panel.canChooseFiles = !chooseDirectory;
        panel.canCreateDirectories = chooseDirectory;
        [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse result) {
            reply(@{@"ok": @YES, @"data": result == NSModalResponseOK ? panel.URL.path : NSNull.null}, nil);
        }];
        return;
    }
    if ([message.body[@"op"] isEqual:@"save_file"]) {
        NSSavePanel *panel = NSSavePanel.savePanel;
        panel.canCreateDirectories = YES;
        panel.delegate = self;
        id name = message.body[@"name"];
        if ([name isKindOfClass:NSString.class]) panel.nameFieldStringValue = [name lastPathComponent];
        [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse result) {
            reply(@{@"ok": @YES, @"data": result == NSModalResponseOK ? panel.URL.path : NSNull.null}, nil);
        }];
        return;
    }

    NSError *error = nil;
    NSData *input = [NSJSONSerialization dataWithJSONObject:message.body options:0 error:&error];
    if (input == nil || input.length > 128 * 1024) {
        reply(nil, @"The desktop request is too large or invalid.");
        return;
    }
    NSURL *engine = self.engine;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSTask *task = [NSTask new];
            task.executableURL = engine;
            NSPipe *request = NSPipe.pipe;
            NSPipe *response = NSPipe.pipe;
            task.standardInput = request;
            task.standardOutput = response;
            task.standardError = NSFileHandle.fileHandleWithNullDevice;
            NSError *launchError = nil;
            if (![task launchAndReturnError:&launchError]) {
                dispatch_async(dispatch_get_main_queue(), ^{ reply(nil, launchError.localizedDescription); });
                return;
            }
            NSError *ioError = nil;
            [request.fileHandleForWriting writeData:input error:&ioError];
            [request.fileHandleForWriting closeFile];
            NSData *bytes = [response.fileHandleForReading readDataToEndOfFile];
            [task waitUntilExit];
            NSString *result = bytes.length > 0 ? [[NSString alloc] initWithData:bytes encoding:NSUTF8StringEncoding] : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (result != nil && task.terminationStatus == 0) reply(result, nil);
                else reply(nil, ioError.localizedDescription ?: @"The Allonsy engine exited before replying.");
            });
        }
    });
}

- (BOOL)panel:(id)sender validateURL:(NSURL *)url error:(NSError **)error {
    (void)sender;
    if (![NSFileManager.defaultManager fileExistsAtPath:url.path]) return YES;
    if (error) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteFileExistsError userInfo:@{
        NSLocalizedDescriptionKey: @"Choose a new output filename. The selected file already exists."
    }];
    return NO;
}

@end

static void setupMenu(void) {
    NSMenu *menu = [NSMenu new];
    NSMenuItem *appMenu = [NSMenuItem new];
    [menu addItem:appMenu];
    appMenu.submenu = [[NSMenu alloc] initWithTitle:@"Allonsy"];
    [appMenu.submenu addItemWithTitle:@"Quit Allonsy" action:@selector(terminate:) keyEquivalent:@"q"];

    NSMenuItem *editMenu = [NSMenuItem new];
    [menu addItem:editMenu];
    editMenu.submenu = [[NSMenu alloc] initWithTitle:@"Edit"];
    [editMenu.submenu addItemWithTitle:@"Undo" action:@selector(undo:) keyEquivalent:@"z"];
    [editMenu.submenu addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [editMenu.submenu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [editMenu.submenu addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [editMenu.submenu addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    NSApp.mainMenu = menu;
}

int main(void) {
    @autoreleasepool {
        NSApplication *app = NSApplication.sharedApplication;
        AllonsyHost *host = [AllonsyHost new];
        host.smoke = [NSProcessInfo.processInfo.arguments containsObject:@"--smoke-test"];
        app.delegate = host;
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        setupMenu();
        [app run];
    }
    return 0;
}
