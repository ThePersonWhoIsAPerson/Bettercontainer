//
//  SystemAppSubstitutes.m
//  LiveContainer
//
//  Apps shared as .tipa often use two system features that need a permission
//  Union can't give. These are ordinary replacements that need no permission:
//
//  - System pop-ups (CFUserNotification) are shown as a normal alert inside
//    the app. Title, message, up to three buttons, text fields and timeouts
//    work. Check boxes, pop-up menus, icons and sounds are left out, and the
//    alert is only visible while the app is.
//  - Opening another app by its bundle ID opens the app inside Union if it is
//    installed there (Union asks before switching). Otherwise iOS is asked,
//    and if it refuses, the app's own link is opened when one is known.
//
//  Only the guest app's own code sees the C function replacements.
//

@import UIKit;
@import ObjectiveC;
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <os/lock.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#import "../LiveContainer/utils.h"
#import "SystemAppSubstitutes.h"

// In LiveContainerShared, looked up at runtime like the rest of LCSharedUtils.
@interface NSObject (LCSystemAppSubstitutes)
+ (void)rebindSymbol:(void *)replacee to:(void *)replacement onlyIn:(bool (*)(const void *header))filter;
@end

#pragma mark - Log

// LiveContainer/UnionStandInLogs/<app folder>.log in the app group. Each line
// is written at once, so the last one shows where a crash happened. The log
// starts over when the app is opened; the one before is kept as .old.log.
static int LCLogFile(void) {
    static int file = -1;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *group = NSUserDefaults.lcAppGroupPath;
        NSString *app = NSBundle.mainBundle.bundlePath.lastPathComponent;
        if(!group || !app.length) return;
        NSString *folder = [group stringByAppendingPathComponent:@"LiveContainer/UnionStandInLogs"];
        [NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *path = [folder stringByAppendingPathComponent:[app stringByAppendingString:@".log"]];
        rename(path.fileSystemRepresentation, [folder stringByAppendingPathComponent:[app stringByAppendingString:@".old.log"]].fileSystemRepresentation);
        file = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND | O_CLOEXEC, 0644);
    });
    return file;
}

static void LCLogWrite(const char *format, va_list list) {
    static _Atomic long written = 0;
    int savedErrno = errno;
    int file = LCLogFile();
    if(file >= 0 && written < 512 * 1024) {
        char line[2048];
        time_t now = time(NULL);
        struct tm parts;
        localtime_r(&now, &parts);
        size_t length = strftime(line, sizeof(line), "%H:%M:%S  ", &parts);
        int added = vsnprintf(line + length, sizeof(line) - length - 1, format, list);
        if(added > 0) {
            length += (size_t)added < sizeof(line) - length - 1 ? (size_t)added : sizeof(line) - length - 2;
            line[length++] = '\n';
            written += length;
            (void)!write(file, line, length);
        }
    }
    errno = savedErrno;
}

void LCStandInLog(const char *format, ...) {
    va_list list;
    va_start(list, format);
    LCLogWrite(format, list);
    va_end(list);
}

void LCStandInLogOnce(const char *key, const char *format, ...) {
    // A small set of hashes. When it is full, new keys are left out.
    static uint64_t seen[4096];
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    uint64_t hash = 14695981039346656037ULL;
    for(const char *c = key; *c; c++) hash = (hash ^ (uint8_t)*c) * 1099511628211ULL;
    hash |= 1;
    bool isNew = false;
    os_unfair_lock_lock(&lock);
    for(int i = 0; i < 64; i++) {
        uint64_t *slot = &seen[(hash + i) % 4096];
        if(*slot == hash) break;
        if(*slot == 0) {
            *slot = hash;
            isNew = true;
            break;
        }
    }
    os_unfair_lock_unlock(&lock);
    if(!isNew) return;
    va_list list;
    va_start(list, format);
    LCLogWrite(format, list);
    va_end(list);
}

#pragma mark - Pop-ups

// CFUserNotification isn't in the iOS SDK. Values are from CFUserNotification.h.
typedef void (*LCNoteCallback)(CFTypeRef notification, CFOptionFlags response);
enum {
    LCNoteResponseDefault = 0,
    LCNoteResponseAlternate = 1,
    LCNoteResponseOther = 2,
    LCNoteResponseCancel = 3,
};
static const CFOptionFlags LCNoteNoDefaultButtonFlag = 1UL << 5;
static const CFOptionFlags LCNoteSecureTextFieldFlag = 1UL << 16; // << field index

@interface LCGuestNotification : NSObject
@property(nonatomic, copy) NSDictionary *info;
@property(nonatomic) CFOptionFlags flags;
@property(nonatomic, copy) NSDictionary *responseInfo;
@property(nonatomic) LCNoteCallback callback;
@property(nonatomic, copy) void (^answer)(CFOptionFlags response);
@end

@implementation LCGuestNotification {
    NSCondition *_condition;
    BOOL _finished;
    CFOptionFlags _response;
    CFRunLoopSourceRef _source;
    NSMutableArray *_runLoops;
    // Main thread only.
    UIWindow *_window;
    __weak UIWindow *_previousKeyWindow;
    UIAlertController *_alert;
    NSTimer *_showTimer;
    NSTimer *_timeoutTimer;
}

- (instancetype)initWithInfo:(NSDictionary *)info flags:(CFOptionFlags)flags {
    self = [super init];
    _condition = [NSCondition new];
    _runLoops = [NSMutableArray new];
    _info = [info copy] ?: @{};
    _flags = flags;
    return self;
}

- (void)dealloc {
    if(_source) CFRelease(_source);
}

void LCNoteOnMain(void (^block)(void)) {
    if(NSThread.isMainThread) block();
    else dispatch_async(dispatch_get_main_queue(), block);
}

static UIWindowScene *LCNoteScene(void) {
    UIWindowScene *found = nil;
    for(UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if(![scene isKindOfClass:UIWindowScene.class]) continue;
        if(scene.activationState == UISceneActivationStateForegroundActive) return (UIWindowScene *)scene;
        found = found ?: (UIWindowScene *)scene;
    }
    return found;
}

static NSString *LCNoteString(id value) {
    return [value isKindOfClass:NSString.class] && [value length] ? value : nil;
}

// These keys hold either one string or an array of them.
static NSArray *LCNoteList(id value) {
    if([value isKindOfClass:NSArray.class]) return value;
    return value ? @[value] : @[];
}

- (BOOL)isFinished {
    [_condition lock];
    BOOL finished = _finished;
    [_condition unlock];
    return finished;
}

- (CFOptionFlags)response {
    [_condition lock];
    CFOptionFlags response = _response;
    [_condition unlock];
    return response;
}

- (void)showWithTimeout:(CFTimeInterval)timeout {
    LCNoteOnMain(^{
        [self setTimeout:timeout];
        [self tryToShow];
    });
}

- (void)setTimeout:(CFTimeInterval)timeout {
    [_timeoutTimer invalidate];
    _timeoutTimer = nil;
    if(timeout <= 0 || self.isFinished) return;
    // Common modes, so it also fires while a blocking call waits.
    _timeoutTimer = [NSTimer timerWithTimeInterval:timeout repeats:NO block:^(NSTimer *timer) {
        [self finish:LCNoteResponseCancel];
    }];
    [NSRunLoop.mainRunLoop addTimer:_timeoutTimer forMode:NSRunLoopCommonModes];
}

- (void)tryToShow {
    if(_window || self.isFinished) return;
    UIWindowScene *scene = LCNoteScene();
    if(!scene) {
        // The app is still starting: try again until it has a window.
        if(_showTimer) return;
        _showTimer = [NSTimer timerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *timer) {
            if(!LCNoteScene() && !self.isFinished) return;
            [timer invalidate];
            self->_showTimer = nil;
            [self tryToShow];
        }];
        [NSRunLoop.mainRunLoop addTimer:_showTimer forMode:NSRunLoopCommonModes];
        return;
    }

    _alert = [UIAlertController alertControllerWithTitle:LCNoteString(_info[@"AlertHeader"])
                                                 message:LCNoteString(_info[@"AlertMessage"])
                                          preferredStyle:UIAlertControllerStyleAlert];
    NSArray *fieldTitles = LCNoteList(_info[@"TextFieldTitles"]);
    NSArray *fieldValues = LCNoteList(_info[@"TextFieldValues"]);
    for(NSUInteger i = 0; i < fieldTitles.count; i++) {
        [_alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
            field.placeholder = LCNoteString(fieldTitles[i]);
            if(i < fieldValues.count) field.text = LCNoteString(fieldValues[i]);
            field.secureTextEntry = i < 8 && (self.flags & (LCNoteSecureTextFieldFlag << i)) != 0;
        }];
    }

    if(!(_flags & LCNoteNoDefaultButtonFlag)) {
        [self addButton:LCNoteString(_info[@"DefaultButtonTitle"]) ?: @"OK" response:LCNoteResponseDefault];
    }
    NSString *alternate = LCNoteString(_info[@"AlternateButtonTitle"]);
    if(alternate) [self addButton:alternate response:LCNoteResponseAlternate];
    NSString *other = LCNoteString(_info[@"OtherButtonTitle"]);
    if(other) [self addButton:other response:LCNoteResponseOther];

    for(UIWindow *window in scene.windows) {
        if(window.isKeyWindow) _previousKeyWindow = window;
    }
    _window = [[UIWindow alloc] initWithWindowScene:scene];
    _window.rootViewController = [UIViewController new];
    _window.windowLevel = UIWindowLevelAlert + 1;
    [_window makeKeyAndVisible];
    [_window.rootViewController presentViewController:_alert animated:YES completion:nil];
    LCStandInLog("Pop-up shown: %s", _alert.title.UTF8String ?: _alert.message.UTF8String ?: "(no text)");
}

- (void)addButton:(NSString *)title response:(CFOptionFlags)response {
    [_alert addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self finish:response];
    }]];
}

// Main thread only. The first answer wins.
- (void)finish:(CFOptionFlags)response {
    if(self.isFinished) return;

    NSMutableArray *texts = [NSMutableArray new];
    for(UITextField *field in _alert.textFields) [texts addObject:field.text ?: @""];

    [_showTimer invalidate];
    _showTimer = nil;
    [_timeoutTimer invalidate];
    _timeoutTimer = nil;
    [_alert.presentingViewController dismissViewControllerAnimated:NO completion:nil];
    _alert = nil;
    if(_window) {
        _window.hidden = YES;
        _window.windowScene = nil;
        _window = nil;
        [_previousKeyWindow makeKeyWindow];
    }

    [_condition lock];
    _responseInfo = texts.count ? @{@"TextFieldValues": texts} : @{};
    _response = response;
    LCStandInLog("Pop-up answered: button %lu (3 = cancelled or timed out)", (unsigned long)response);
    _finished = YES;
    CFRunLoopSourceRef source = _source;
    _source = NULL;
    NSArray *runLoops = [_runLoops copy];
    [_condition broadcast];
    [_condition unlock];

    if(source) {
        CFRunLoopSourceSignal(source);
        for(id runLoop in runLoops) CFRunLoopWakeUp((__bridge CFRunLoopRef)runLoop);
        CFRelease(source);
    }
    void (^answer)(CFOptionFlags) = _answer;
    _answer = nil;
    if(answer) answer(response);
}

// Returns NO if there was no answer in time, or if waiting could never end.
- (BOOL)waitWithTimeout:(CFTimeInterval)timeout {
    NSDate *end = timeout > 0 ? [NSDate dateWithTimeIntervalSinceNow:timeout] : NSDate.distantFuture;
    if(NSThread.isMainThread) {
        // Before the app has a window nothing can be shown, and waiting here
        // would stop it from ever getting one.
        if(!self.isFinished && !_window) {
            LCStandInLog("FAILED pop-up: the app waits for an answer before it has a window");
            return NO;
        }
        while(!self.isFinished && end.timeIntervalSinceNow > 0) {
            @autoreleasepool {
                [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
            }
        }
        return self.isFinished;
    }
    [_condition lock];
    while(!_finished && [_condition waitUntilDate:end]) {}
    BOOL finished = _finished;
    [_condition unlock];
    return finished;
}

static void LCNoteSourceSchedule(void *info, CFRunLoopRef runLoop, CFRunLoopMode mode) {
    LCGuestNotification *note = (__bridge LCGuestNotification *)info;
    [note->_condition lock];
    [note->_runLoops addObject:(__bridge id)runLoop];
    [note->_condition unlock];
}

static void LCNoteSourcePerform(void *info) {
    LCGuestNotification *note = (__bridge LCGuestNotification *)info;
    if(note.callback) note.callback((__bridge CFTypeRef)note, note.response);
}

- (CFRunLoopSourceRef)newSourceWithAllocator:(CFAllocatorRef)allocator order:(CFIndex)order {
    CFRunLoopSourceContext context = {
        .info = (__bridge void *)self,
        .retain = CFRetain,
        .release = CFRelease,
        .schedule = LCNoteSourceSchedule,
        .perform = LCNoteSourcePerform,
    };
    CFRunLoopSourceRef source = CFRunLoopSourceCreate(allocator, order, &context);
    if(!source) return NULL;
    [_condition lock];
    BOOL finished = _finished;
    CFRunLoopSourceRef old = NULL;
    if(!finished) {
        // Kept until the answer comes; the source keeps this object alive.
        old = _source;
        _source = (CFRunLoopSourceRef)CFRetain(source);
    }
    [_condition unlock];
    if(old) CFRelease(old);
    if(finished) CFRunLoopSourceSignal(source);
    return source;
}

- (void)updateWithInfo:(NSDictionary *)info timeout:(CFTimeInterval)timeout {
    LCNoteOnMain(^{
        if(self.isFinished) return;
        NSMutableDictionary *merged = [self.info mutableCopy];
        [merged addEntriesFromDictionary:info ?: @{}];
        self.info = merged;
        self->_alert.title = LCNoteString(merged[@"AlertHeader"]);
        self->_alert.message = LCNoteString(merged[@"AlertMessage"]);
        [self setTimeout:timeout];
    });
}
@end

static LCGuestNotification *LCNoteFrom(CFTypeRef ref) {
    id object = (__bridge id)ref;
    return [object isKindOfClass:LCGuestNotification.class] ? object : nil;
}

static CFTypeRef LCNoteCreate(CFAllocatorRef allocator, CFTimeInterval timeout, CFOptionFlags flags, SInt32 *error, CFDictionaryRef dictionary) {
    LCGuestNotification *note = [[LCGuestNotification alloc] initWithInfo:(__bridge NSDictionary *)dictionary flags:flags];
    [note showWithTimeout:timeout];
    if(error) *error = 0;
    return CFBridgingRetain(note);
}

static SInt32 LCNoteReceiveResponse(CFTypeRef ref, CFTimeInterval timeout, CFOptionFlags *response) {
    LCGuestNotification *note = LCNoteFrom(ref);
    BOOL answered = [note waitWithTimeout:timeout];
    if(response) *response = answered ? note.response : LCNoteResponseCancel;
    return answered ? 0 : -1;
}

static CFStringRef LCNoteGetResponseValue(CFTypeRef ref, CFStringRef key, CFIndex index) {
    if(!key) return NULL;
    NSArray *values = LCNoteList(LCNoteFrom(ref).responseInfo[(__bridge NSString *)key]);
    return index >= 0 && index < (CFIndex)values.count ? (__bridge CFStringRef)values[index] : NULL;
}

static CFDictionaryRef LCNoteGetResponseDictionary(CFTypeRef ref) {
    return (__bridge CFDictionaryRef)LCNoteFrom(ref).responseInfo;
}

static SInt32 LCNoteUpdate(CFTypeRef ref, CFTimeInterval timeout, CFOptionFlags flags, CFDictionaryRef dictionary) {
    [LCNoteFrom(ref) updateWithInfo:(__bridge NSDictionary *)dictionary timeout:timeout];
    return 0;
}

static SInt32 LCNoteCancel(CFTypeRef ref) {
    LCGuestNotification *note = LCNoteFrom(ref);
    LCNoteOnMain(^{ [note finish:LCNoteResponseCancel]; });
    return 0;
}

static CFRunLoopSourceRef LCNoteCreateRunLoopSource(CFAllocatorRef allocator, CFTypeRef ref, LCNoteCallback callback, CFIndex order) {
    LCGuestNotification *note = LCNoteFrom(ref);
    note.callback = callback;
    return [note newSourceWithAllocator:allocator order:order];
}

static NSDictionary *LCNoteInfo(CFStringRef header, CFStringRef message, CFStringRef button, CFStringRef alternate, CFStringRef other) {
    NSMutableDictionary *info = [NSMutableDictionary new];
    info[@"AlertHeader"] = (__bridge NSString *)header;
    info[@"AlertMessage"] = (__bridge NSString *)message;
    info[@"DefaultButtonTitle"] = (__bridge NSString *)button;
    info[@"AlternateButtonTitle"] = (__bridge NSString *)alternate;
    info[@"OtherButtonTitle"] = (__bridge NSString *)other;
    return info;
}

static SInt32 LCNoteDisplayNotice(CFTimeInterval timeout, CFOptionFlags flags, CFURLRef icon, CFURLRef sound, CFURLRef localization,
                                  CFStringRef header, CFStringRef message, CFStringRef button) {
    [[[LCGuestNotification alloc] initWithInfo:LCNoteInfo(header, message, button, NULL, NULL) flags:flags] showWithTimeout:timeout];
    return 0;
}

static SInt32 LCNoteDisplayAlert(CFTimeInterval timeout, CFOptionFlags flags, CFURLRef icon, CFURLRef sound, CFURLRef localization,
                                 CFStringRef header, CFStringRef message, CFStringRef button, CFStringRef alternate, CFStringRef other,
                                 CFOptionFlags *response) {
    LCGuestNotification *note = [[LCGuestNotification alloc] initWithInfo:LCNoteInfo(header, message, button, alternate, other) flags:flags];
    [note showWithTimeout:timeout];
    // The alert's own timeout ends the wait.
    BOOL answered = [note waitWithTimeout:0];
    if(response) *response = answered ? note.response : LCNoteResponseCancel;
    return answered ? 0 : -1;
}

void LCAskUser(NSString *title, NSString *message, NSArray<NSString *> *buttons, void (^answer)(NSInteger index)) {
    NSMutableDictionary *info = [NSMutableDictionary new];
    info[@"AlertHeader"] = title;
    info[@"AlertMessage"] = message;
    NSArray *keys = @[@"DefaultButtonTitle", @"AlternateButtonTitle", @"OtherButtonTitle"];
    for(NSUInteger i = 0; i < buttons.count && i < keys.count; i++) info[keys[i]] = buttons[i];
    LCGuestNotification *note = [[LCGuestNotification alloc] initWithInfo:info flags:0];
    note.answer = ^(CFOptionFlags response) {
        answer(response == LCNoteResponseCancel ? -1 : (NSInteger)response);
    };
    [note showWithTimeout:0];
}

#pragma mark - Opening other apps

@interface NSObject (LCAppProxy)
+ (id)applicationProxyForIdentifier:(NSString *)identifier;
- (NSArray *)claimedURLSchemes;
@end

NSDictionary<NSString *, NSDictionary *> *LCUnionApps(void) {
    NSMutableArray *roots = [NSMutableArray new];
    const char *home = getenv("LC_HOME_PATH");
    if(home) [roots addObject:[@(home) stringByAppendingPathComponent:@"Documents/Applications"]];
    NSString *group = NSUserDefaults.lcAppGroupPath;
    if(group) [roots addObject:[group stringByAppendingPathComponent:@"LiveContainer/Applications"]];

    BOOL hideStrictly = [NSUserDefaults.lcSharedDefaults boolForKey:@"LCStrictHiding"];
    NSMutableDictionary *apps = [NSMutableDictionary new];
    for(NSString *root in roots) {
        for(NSString *folder in [NSFileManager.defaultManager contentsOfDirectoryAtPath:root error:nil]) {
            if(![folder.pathExtension isEqualToString:@"app"]) continue;
            NSString *path = [root stringByAppendingPathComponent:folder];
            NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[path stringByAppendingPathComponent:@"Info.plist"]];
            NSDictionary *lcInfo = [NSDictionary dictionaryWithContentsOfFile:[path stringByAppendingPathComponent:@"LCAppInfo.plist"]];
            // Don't tell apps about ones the user hid.
            if(hideStrictly && [lcInfo[@"isHidden"] boolValue]) continue;
            NSMutableDictionary *app = [NSMutableDictionary new];
            app[@"id"] = lcInfo[@"LCOrignalBundleIdentifier"] ?: info[@"CFBundleIdentifier"];
            app[@"name"] = info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"];
            app[@"version"] = info[@"CFBundleShortVersionString"];
            app[@"build"] = info[@"CFBundleVersion"];
            app[@"executable"] = info[@"CFBundleExecutable"];
            if(app[@"id"]) apps[path] = app;
        }
    }
    return apps;
}

// The folder name of the app in Union with this bundle ID, or nil.
static NSString *LCUnionAppFolder(NSString *bundleID) {
    NSDictionary *apps = LCUnionApps();
    for(NSString *path in apps) {
        if([apps[path][@"id"] isEqual:bundleID]) return path.lastPathComponent;
    }
    return nil;
}

// A link that opens this Home Screen app, or nil if none is known.
static NSURL *LCLinkForApp(NSString *bundleID) {
    static NSDictionary *links;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        links = @{
            @"com.apple.AppStore": @"itms-apps://",
            @"com.apple.DocumentsApp": @"shareddocuments://",
            @"com.apple.Maps": @"maps://",
            @"com.apple.MobileSMS": @"sms:",
            @"com.apple.Music": @"music://",
            @"com.apple.Preferences": @"App-prefs:",
            @"com.apple.iBooks": @"ibooks://",
            @"com.apple.mobilecal": @"calshow://",
            @"com.apple.mobilemail": @"message://",
            @"com.apple.mobilenotes": @"mobilenotes://",
            @"com.apple.mobilesafari": @"x-web-search://",
            @"com.apple.mobileslideshow": @"photos-redirect://",
            @"com.apple.podcasts": @"podcasts://",
            @"com.apple.shortcuts": @"shortcuts://",
        };
    });
    if(links[bundleID]) return [NSURL URLWithString:links[bundleID]];

    // From Union's own list if this app may see it. Otherwise iOS is asked,
    // which may keep it from Union, and then there is no link to use.
    id schemes = LCDeviceApps()[bundleID][@"schemes"];
    Class proxyClass = objc_getClass("LSApplicationProxy");
    if(!schemes && [proxyClass respondsToSelector:@selector(applicationProxyForIdentifier:)]) {
        id proxy = [proxyClass applicationProxyForIdentifier:bundleID];
        if([proxy respondsToSelector:@selector(claimedURLSchemes)]) schemes = [proxy claimedURLSchemes];
    }
    if(![schemes isKindOfClass:NSArray.class]) return nil;
    NSString *scheme = nil;
    for(id candidate in schemes) {
        if(![candidate isKindOfClass:NSString.class]) continue;
        // Shared ones could open a different app.
        if([@[@"http", @"https", @"mailto", @"tel", @"sms", @"file"] containsObject:[candidate lowercaseString]]) continue;
        scheme = candidate;
        break;
    }
    return scheme ? [NSURL URLWithString:[scheme stringByAppendingString:@"://"]] : nil;
}

static void LCOpenLink(NSURL *url) {
    LCNoteOnMain(^{
        [UIApplication.sharedApplication openURL:url options:@{} completionHandler:^(BOOL success) {
            LCStandInLog("%sopening link %s://", success ? "OK " : "FAILED ", url.scheme.UTF8String ?: "?");
        }];
    });
}

static BOOL LCOpenAppInUnion(NSString *bundleID) {
    if([bundleID isEqualToString:NSBundle.mainBundle.bundleIdentifier]) return YES; // already open
    NSString *folder = LCUnionAppFolder(bundleID);
    LCStandInLog("Open app %s: %s", bundleID.UTF8String, folder ? "it is in Union" : "not in Union, asking iOS");
    if(!folder) return NO;
    // Union's usual link for this: it handles locked apps, apps already
    // running in multitask, and asking before it switches.
    NSURLComponents *link = [NSURLComponents new];
    NSString *scheme = NSUserDefaults.lcAppUrlScheme;
    link.scheme = !scheme || [scheme isEqualToString:@"liveprocess"] ? @"union" : scheme;
    link.host = @"livecontainer-launch";
    link.queryItems = @[[NSURLQueryItem queryItemWithName:@"bundle-name" value:folder]];
    if(!link.URL) return NO;
    LCOpenLink(link.URL);
    return YES;
}

static BOOL LCOpenAppWithLink(NSString *bundleID) {
    NSURL *link = LCLinkForApp(bundleID);
    if(!link) {
        LCStandInLog("FAILED to open app %s: iOS refused and no link is known", bundleID.UTF8String);
        return NO;
    }
    LCOpenLink(link);
    return YES;
}

// Union restarts itself and goes to the Home Screen with the same calls.
static BOOL LCIsUnionOrHomeScreen(NSString *bundleID) {
    return [bundleID isEqualToString:NSUserDefaults.lcMainBundle.bundleIdentifier] || [bundleID isEqualToString:@"com.apple.springboard"];
}

static BOOL (*LCOrigOpenApplication)(id, SEL, NSString *);
static BOOL LCOpenApplication(id self, SEL _cmd, NSString *bundleID) {
    if(![bundleID isKindOfClass:NSString.class] || LCIsUnionOrHomeScreen(bundleID)) {
        return LCOrigOpenApplication(self, _cmd, bundleID);
    }
    return LCOpenAppInUnion(bundleID) || LCOrigOpenApplication(self, _cmd, bundleID) || LCOpenAppWithLink(bundleID);
}

static int (*LCOrigSBSLaunch)(CFStringRef, Boolean);
static int LCSBSLaunch(CFStringRef identifier, Boolean suspended) {
    NSString *bundleID = (__bridge NSString *)identifier;
    // Starting an app in the background has no substitute.
    if(!bundleID || suspended || LCIsUnionOrHomeScreen(bundleID)) return LCOrigSBSLaunch(identifier, suspended);
    if(LCOpenAppInUnion(bundleID)) return 0;
    int error = LCOrigSBSLaunch(identifier, suspended);
    return error && LCOpenAppWithLink(bundleID) ? 0 : error;
}

static int (*LCOrigSBSLaunchWithOptions)(CFStringRef, CFDictionaryRef, Boolean);
static int LCSBSLaunchWithOptions(CFStringRef identifier, CFDictionaryRef options, Boolean suspended) {
    NSString *bundleID = (__bridge NSString *)identifier;
    if(!bundleID || suspended || LCIsUnionOrHomeScreen(bundleID)) return LCOrigSBSLaunchWithOptions(identifier, options, suspended);
    if(LCOpenAppInUnion(bundleID)) return 0;
    int error = LCOrigSBSLaunchWithOptions(identifier, options, suspended);
    return error && LCOpenAppWithLink(bundleID) ? 0 : error;
}

#pragma mark - Setup

// Called from dyld for each image: only the guest app's own code is changed.
bool LCIsGuestImage(const void *address) {
    static char folder[PATH_MAX]; // "/Name.app/"
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *name = NSBundle.mainBundle.bundlePath.lastPathComponent;
        if(name.length) snprintf(folder, sizeof(folder), "/%s/", name.fileSystemRepresentation);
    });
    Dl_info info;
    return folder[0] && dladdr(address, &info) && info.dli_fname && strstr(info.dli_fname, folder);
}

void LCReplaceFunction(void *function, void *replacement) {
    Class utils = NSClassFromString(@"LCSharedUtils");
    if(!function || ![utils respondsToSelector:@selector(rebindSymbol:to:onlyIn:)]) {
        LCStandInLog("FAILED to replace a function: %s", function ? "Union is missing the hook" : "iOS doesn't have it");
        return;
    }
    [utils rebindSymbol:function to:replacement onlyIn:LCIsGuestImage];
}

static void LCReplace(void *handle, const char *name, void *replacement, void **original) {
    void *function = dlsym(handle, name);
    if(!function) return;
    if(original) *original = function;
    LCReplaceFunction(function, replacement);
}

__attribute__((constructor))
static void LCSystemAppSubstitutesInit(void) {
    if(!NSUserDefaults.lcGuestAppId || NSUserDefaults.isSideStore) return;

    Method open = class_getInstanceMethod(objc_getClass("LSApplicationWorkspace"), @selector(openApplicationWithBundleID:));
    if(open) LCOrigOpenApplication = (void *)method_setImplementation(open, (IMP)LCOpenApplication);

    // All of them or none: the app passes our objects to the others.
    struct { const char *name; void *replacement; } notes[] = {
        { "CFUserNotificationCreate", LCNoteCreate },
        { "CFUserNotificationReceiveResponse", LCNoteReceiveResponse },
        { "CFUserNotificationGetResponseValue", LCNoteGetResponseValue },
        { "CFUserNotificationGetResponseDictionary", LCNoteGetResponseDictionary },
        { "CFUserNotificationUpdate", LCNoteUpdate },
        { "CFUserNotificationCancel", LCNoteCancel },
        { "CFUserNotificationCreateRunLoopSource", LCNoteCreateRunLoopSource },
        { "CFUserNotificationDisplayNotice", LCNoteDisplayNotice },
        { "CFUserNotificationDisplayAlert", LCNoteDisplayAlert },
    };
    size_t count = sizeof(notes) / sizeof(notes[0]);
    BOOL allFound = YES;
    for(size_t i = 0; i < count; i++) allFound = allFound && dlsym(RTLD_DEFAULT, notes[i].name);
    for(size_t i = 0; allFound && i < count; i++) LCReplace(RTLD_DEFAULT, notes[i].name, notes[i].replacement, NULL);

    void *springBoard = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_LAZY);
    if(springBoard) {
        LCReplace(springBoard, "SBSLaunchApplicationWithIdentifier", LCSBSLaunch, (void **)&LCOrigSBSLaunch);
        LCReplace(springBoard, "SBSLaunchApplicationWithIdentifierAndLaunchOptions", LCSBSLaunchWithOptions, (void **)&LCOrigSBSLaunchWithOptions);
    }
}
