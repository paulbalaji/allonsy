#import <Cocoa/Cocoa.h>
#import <WebKit/WebKit.h>

@interface AllonsyHost : NSObject <NSApplicationDelegate, NSOpenSavePanelDelegate, WKNavigationDelegate, WKScriptMessageHandlerWithReply>
@property(nonatomic) NSWindow *window;
@property(nonatomic) NSURL *page;
@property(nonatomic) NSURL *engine;
@property(nonatomic) BOOL smoke;
@end

@implementation AllonsyHost

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    NSBundle *bundle = NSBundle.mainBundle;
    self.page = [bundle URLForResource:@"index" withExtension:@"html"];
    self.engine = [[bundle.executableURL URLByDeletingLastPathComponent] URLByAppendingPathComponent:@"allonsy-engine"];

    WKWebViewConfiguration *configuration = [WKWebViewConfiguration new];
    configuration.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
    [configuration.userContentController addScriptMessageHandlerWithReply:self
        contentWorld:WKContentWorld.pageWorld name:@"allonsy"];
    WKWebView *web = [[WKWebView alloc] initWithFrame:NSZeroRect configuration:configuration];
    web.navigationDelegate = self;
    [web loadFileURL:self.page allowingReadAccessToURL:self.page.URLByDeletingLastPathComponent];

    self.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1090, 750)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
        backing:NSBackingStoreBuffered defer:NO];
    self.window.title = @"Allonsy";
    self.window.minSize = NSMakeSize(740, 530);
    self.window.contentView = web;
    [self.window center];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    if (self.smoke) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            exit(1);
        });
    }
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
    NSString *script = @"const reply = await window.webkit.messageHandlers.allonsy.postMessage({ op: 'snapshot' });"
        "return JSON.parse(reply).ok && typeof linksIn === 'function' && getComputedStyle(document.body).display === 'grid';";
    [webView callAsyncJavaScript:script arguments:@{} inFrame:nil inContentWorld:WKContentWorld.pageWorld
        completionHandler:^(id result, NSError *error) {
        if (error != nil) fprintf(stderr, "%s\n", error.localizedDescription.UTF8String);
        exit(error == nil && [result isEqual:@YES] ? 0 : 1);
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
