#import "LCSharedUtils.h"
#import "FoundationPrivate.h"
#import "UIKitPrivate.h"
#import "utils.h"
#include "../litehook/src/litehook.h"
@import MachO;
#import <objc/message.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <fcntl.h>
#import <sys/select.h>
#import <errno.h>

extern NSUserDefaults *lcUserDefaults;
extern NSString *lcAppUrlScheme;
extern NSBundle *lcMainBundle;

NSString* FBSOpenApplicationOptionKeyActivateAsClassic = @"__ActivateAsClassic";
NSString* FBSOpenApplicationOptionKeyPayloadURL = @"__PayloadURL";

@implementation LCSharedUtils

// For TweakLoader, which doesn't link litehook. The filter returns true for
// images where calls to `replacee` should go to `replacement`.
+ (void)rebindSymbol:(void *)replacee to:(void *)replacement onlyIn:(bool (*)(const void *header))filter {
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, replacee, replacement, (bool (*)(const mach_header_u *))filter);
}

+ (NSString*) teamIdentifier {
    static NSString* ans = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
#if !TARGET_OS_SIMULATOR
        void* taskSelf = SecTaskCreateFromSelf(NULL);
        CFErrorRef error = NULL;
        CFTypeRef cfans = SecTaskCopyValueForEntitlement(taskSelf, CFSTR("com.apple.developer.team-identifier"), &error);
        if(cfans && CFGetTypeID(cfans) == CFStringGetTypeID()) {
            ans = (__bridge NSString*)cfans;
        }
        CFRelease(taskSelf);
#endif
        if(!ans) {
            // the above seems not to work if the device is jailbroken by Palera1n, so we use the public api one as backup
            // https://stackoverflow.com/a/11841898
            NSString *tempAccountName = @"bundleSeedID";
            NSDictionary *query = @{
                (__bridge NSString *)kSecClass : (__bridge NSString *)kSecClassGenericPassword,
                (__bridge NSString *)kSecAttrAccount : tempAccountName,
                (__bridge NSString *)kSecAttrService : @"",
                (__bridge NSString *)kSecReturnAttributes: (__bridge NSNumber *)kCFBooleanTrue,
            };
            CFDictionaryRef result = nil;
            OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, (CFTypeRef *)&result);
            if (status == errSecItemNotFound)
                status = SecItemAdd((__bridge CFDictionaryRef)query, (CFTypeRef *)&result);
            if (status == errSecSuccess) {
                status = SecItemDelete((__bridge CFDictionaryRef)query); // remove temp item
                NSDictionary *dict = (__bridge_transfer NSDictionary *)result;
                NSString *accessGroup = dict[(__bridge NSString *)kSecAttrAccessGroup];
                NSArray *components = [accessGroup componentsSeparatedByString:@"."];
                NSString *bundleSeedID = [[components objectEnumerator] nextObject];
                ans = bundleSeedID;
            }
        }
    });
    return ans;
}

+ (NSString *)appGroupID {
    static dispatch_once_t once;
    static NSString *appGroupID = @"Unknown";
    dispatch_once(&once, ^{
        NSArray* possibleAppGroups = @[
            [@"group.com.SideStore.SideStore" stringByAppendingPathExtension:[self teamIdentifier]],
            [@"group.com.rileytestut.AltStore" stringByAppendingPathExtension:[self teamIdentifier]]
        ];
        
        // we prefer app groups with "Apps" in it, which indicate this app group is actually used by the store.
        for (NSString *group in possibleAppGroups) {
            NSURL *path = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:group];
            if(!path) {
                continue;
            }
            NSURL *bundlePath = [path URLByAppendingPathComponent:@"Apps"];
            if ([NSFileManager.defaultManager fileExistsAtPath:bundlePath.path]) {
                // This will fail if LiveContainer is installed in both stores, but it should never be the case
                appGroupID = group;
                return;
            }
        }
        
        // if no "Apps" is found, we choose a valid group
        for (NSString *group in possibleAppGroups) {
            NSURL *path = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:group];
            if(!path) {
                continue;
            }
            appGroupID = group;
            return;
        }
        
        // if no possibleAppGroup is found, we detect app group from entitlement file
        // Cache app group after importing cert so we don't have to analyze executable every launch
        NSString *cached = [lcUserDefaults objectForKey:@"LCAppGroupID"];
        if (cached && [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:cached]) {
            appGroupID = cached;
            return;
        }
        CFErrorRef error = NULL;
        void* taskSelf = SecTaskCreateFromSelf(NULL);
        CFTypeRef value = SecTaskCopyValueForEntitlement(taskSelf, CFSTR("com.apple.security.application-groups"), &error);
        CFRelease(taskSelf);
        
        if(!value) {
            return;
        }
        NSArray* appGroups = (__bridge NSArray *)value;
        if(appGroups.count > 0) {
            appGroupID = [appGroups firstObject];
        }
    });
    return appGroupID;
}

+ (NSURL*) appGroupPath {
    static NSURL *appGroupPath = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        appGroupPath = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:[LCSharedUtils appGroupID]];
    });
    return appGroupPath;
}

+ (NSString *)certificatePassword {
    NSUserDefaults* nud = NSUserDefaults.lcSharedDefaults ?: NSUserDefaults.standardUserDefaults;
    return [nud objectForKey:@"LCCertificatePassword"];
}

+ (BOOL)launchToGuestAppWithClassicMode:(NSUInteger)classicMode {
    void (^completionHandler)(BOOL) = ^(BOOL success) {
        // syscall(SYS_ptrace, PT_DENY_ATTACH, 0, 0, 0);
        __asm__ __volatile__ (
                              "mov x0, #31\n"
                              "mov x16, #26\n"
                              "svc #0x80"
                              );
        raise(SIGKILL);
    };
    
    if (!self.certificatePassword) {
        NSString *urlScheme = nil;
        NSString *tsPath = [NSString stringWithFormat:@"%@/../_TrollStore", NSBundle.mainBundle.bundlePath];
        if (!access(tsPath.UTF8String, F_OK)) {
            urlScheme = @"apple-magnifier://enable-jit?bundle-id=%@";
        }
        
        if(urlScheme) {
            NSURL *launchURL = [NSURL URLWithString:[NSString stringWithFormat:urlScheme, NSBundle.mainBundle.bundleIdentifier]];
            UIApplication *application = [NSClassFromString(@"UIApplication") sharedApplication];
            [application openURL:launchURL options:@{} completionHandler:completionHandler];
            return YES;
        }
    }

    int tries = 2;
    _LSOpenConfiguration *configuration = [[PrivClass(_LSOpenConfiguration) alloc] init];
    if(classicMode) {
        NSMutableDictionary* dict = [NSMutableDictionary new];
        dict[FBSOpenApplicationOptionKeyActivateAsClassic] = @(classicMode);
        configuration.frontBoardOptions = dict;
    }
    LSApplicationWorkspace* workspace = [PrivClass(LSApplicationWorkspace) defaultWorkspace];
    
    for (int i = 0; i < tries; i++) {
        [workspace openApplicationWithBundleIdentifier:NSUserDefaults.lcMainBundle.bundleIdentifier
                                         configuration:configuration
                                     completionHandler:^(BOOL success, NSError* error) {
            completionHandler(success);
        }];
    }
    return YES;
}

+ (BOOL)launchToGuestAppWithURL:(NSURL *)url {
    NSURLComponents* components = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    if(![components.host isEqualToString:@"livecontainer-launch"]) return NO;

    NSString* launchBundleId = nil;
    NSString* openUrl = nil;
    NSString* containerFolderName = nil;
    for (NSURLQueryItem* queryItem in components.queryItems) {
        if ([queryItem.name isEqualToString:@"bundle-name"]) {
            launchBundleId = queryItem.value;
        } else if ([queryItem.name isEqualToString:@"open-url"]){
            NSData *decodedData = [[NSData alloc] initWithBase64EncodedString:queryItem.value options:0];
            openUrl = [[NSString alloc] initWithData:decodedData encoding:NSUTF8StringEncoding];
        } else if ([queryItem.name isEqualToString:@"container-folder-name"]) {
            containerFolderName = queryItem.value;
        }
    }
    if(launchBundleId) {
        if (openUrl) {
            [lcUserDefaults setObject:openUrl forKey:@"launchAppUrlScheme"];
        }
        
        // Attempt to restart LiveContainer with the selected guest app
        [lcUserDefaults setObject:launchBundleId forKey:@"selected"];
        [lcUserDefaults setObject:containerFolderName forKey:@"selectedContainer"];
        bool isSharedApp = false;
        NSBundle *appBundle = [self findBundleWithBundleId:launchBundleId isSharedAppOut:&isSharedApp];
        NSDictionary *appInfo = [NSDictionary dictionaryWithContentsOfFile:
            [appBundle.bundlePath stringByAppendingPathComponent:@"LCAppInfo.plist"]];
        NSUInteger classicMode = [appInfo[@"classicMode"] boolValue]
            ? [appInfo[@"LCClassicModeCache"][@"defaultClassicMode"] unsignedIntegerValue]
            : 0;
        return [self launchToGuestAppWithClassicMode:classicMode];
    }
    
    return NO;
}

+ (void)setWebPageUrlForNextLaunch:(NSString*) urlString {
    [lcUserDefaults setObject:urlString forKey:@"webPageToOpen"];
}

+ (NSURL*)containerLockPath {
    static dispatch_once_t once;
    static NSURL *infoPath;
    
    dispatch_once(&once, ^{
        infoPath = [[LCSharedUtils appGroupPath] URLByAppendingPathComponent:@"LiveContainer/containerLock.plist"];
    });
    return infoPath;
}

+ (BOOL)isLCSchemeInUse:(NSString*)lc {
    NSURL* infoPath = [self containerLockPath];
    NSMutableDictionary *info = [NSMutableDictionary dictionaryWithContentsOfFile:infoPath.path];
    if (!info) {
        return NO;
    }
    
    NSNumber* num57 = info[lc];
    if(![num57 isKindOfClass:NSNumber.class]) {
        return NO;
    }
    
    uint64_t val57 = [num57 longLongValue];
    audit_token_t token;
    token.val[5] = val57 >> 32;
    token.val[7] = val57 & 0xffffffff;
    
    errno = 0;
    csops_audittoken(token.val[5], 0, NULL, 0, &token);
    return errno != ESRCH;
}

+ (NSString*)getContainerUsingLCSchemeWithFolderName:(NSString*)folderName {
    NSURL* infoPath = [self containerLockPath];
    NSMutableDictionary *info = [NSMutableDictionary dictionaryWithContentsOfFile:infoPath.path];
    if (!info) {
        return nil;
    }
    
    NSDictionary* appUsageInfo = info[folderName];
    if (!appUsageInfo) {
        return nil;
    }
    uint64_t val57 = [appUsageInfo[@"auditToken57"] longLongValue];
    audit_token_t token;
    token.val[5] = val57 >> 32;
    token.val[7] = val57 & 0xffffffff;
    
    errno = 0;
    csops_audittoken(token.val[5], 0, NULL, 0, &token);
    return errno==ESRCH ? nil : appUsageInfo[@"runningLC"];
}

// lc can be something like livecontainer or livecontainer2.liveprocess, such that one LC can jump to another LC hosting the multitask app when user presses run while it's running
+ (void)setContainerUsingByLC:(NSString*)lc folderName:(NSString*)folderName auditToken:(uint64_t)val57 {
    NSURL* infoPath = [self containerLockPath];
    
    NSMutableDictionary *info = [NSMutableDictionary dictionaryWithContentsOfFile:infoPath.path];
    if (!info) {
        info = [NSMutableDictionary new];
    }
    
    if(val57 == 0) {
        audit_token_t token;
        mach_msg_type_number_t size = TASK_AUDIT_TOKEN_COUNT;
        
        kern_return_t kr = task_info(mach_task_self(), TASK_AUDIT_TOKEN, (task_info_t)&token, &size);
        if (kr != KERN_SUCCESS) {
            NSLog(@"Error getting task audit_token");
        }
        val57 = token.val[7] | ((uint64_t)token.val[5] << 32);
    }
    info[folderName] = @{
        @"runningLC": lc,
        @"auditToken57": @(val57)
    };
    
    info[lc] = @(val57);

    [info writeBinToFile:infoPath.path atomically:YES];
}

// move app data to private folder to prevent 0xdead10cc https://forums.developer.apple.com/forums/thread/126438
// This method is here for backward compatability, 0xdead10cc is already resolved.
+ (void)moveSharedAppFolderBack {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *libraryPathUrl = [fm URLsForDirectory:NSLibraryDirectory inDomains:NSUserDomainMask]
        .lastObject;
    NSURL *docPathUrl = [fm URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask]
        .lastObject;
    NSURL *appGroupFolder = [[LCSharedUtils appGroupPath] URLByAppendingPathComponent:@"LiveContainer"];
    
    NSError *error;
    NSString *sharedAppDataFolderPath = [libraryPathUrl.path stringByAppendingPathComponent:@"SharedDocuments"];
    if(![fm fileExistsAtPath:sharedAppDataFolderPath]){
        return;
    }
    // move all apps in shared folder back
    NSArray<NSString *> * sharedDataFoldersToMove = [fm contentsOfDirectoryAtPath:sharedAppDataFolderPath error:&error];
    
    // something went wrong with app group
    if(!appGroupFolder && sharedDataFoldersToMove.count > 0) {
        [lcUserDefaults setObject:@"LiveContainer was unable to move the data of shared app back because LiveContainer cannot access app group. Please check JITLess diagnose page in LiveContainer settings for more information." forKey:@"error"];
        return;
    }
    
    for(int i = 0; i < [sharedDataFoldersToMove count]; ++i) {
        NSString* destPath = [appGroupFolder.path stringByAppendingPathComponent:[NSString stringWithFormat:@"Data/Application/%@", sharedDataFoldersToMove[i]]];
        if([fm fileExistsAtPath:destPath]) {
            [fm
             moveItemAtPath:[sharedAppDataFolderPath stringByAppendingPathComponent:sharedDataFoldersToMove[i]]
             toPath:[docPathUrl.path stringByAppendingPathComponent:[NSString stringWithFormat:@"FOLDER_EXISTS_AT_APP_GROUP_%@", sharedDataFoldersToMove[i]]]
             error:&error
            ];
            
        } else {
            [fm
             moveItemAtPath:[sharedAppDataFolderPath stringByAppendingPathComponent:sharedDataFoldersToMove[i]]
             toPath:destPath
             error:&error
            ];
        }
    }
    
}

+ (NSBundle*)findBundleWithBundleId:(NSString*)bundleId isSharedAppOut:(bool*)isSharedAppOut {
    NSString *docPath = [NSString stringWithFormat:@"%s/Documents", getenv("LC_HOME_PATH")];
    
    NSURL *appGroupFolder = nil;
    
    NSString *bundlePath = [NSString stringWithFormat:@"%@/Applications/%@", docPath, bundleId];
    NSBundle *appBundle;
    if([NSFileManager.defaultManager fileExistsAtPath:bundlePath]) {
        appBundle = [[NSBundle alloc] initWithPath:bundlePath];
    }

    // not found locally, let's look for the app in shared folder
    if (!appBundle) {
        appGroupFolder = [[LCSharedUtils appGroupPath] URLByAppendingPathComponent:@"LiveContainer"];
        
        bundlePath = [NSString stringWithFormat:@"%@/Applications/%@", appGroupFolder.path, bundleId];
        if([NSFileManager.defaultManager fileExistsAtPath:bundlePath]) {
            appBundle = [[NSBundle alloc] initWithPath:bundlePath];
        }
        if(appBundle) {
            *isSharedAppOut = true;
        }
    } else {
        *isSharedAppOut = false;
    }
    return appBundle;
}

// This method is here for backward compatability, preferences is direcrly saved to app's preference folder.
+ (void)dumpPreferenceToPath:(NSString*)plistLocationTo dataUUID:(NSString*)dataUUID {
    NSFileManager* fm = [[NSFileManager alloc] init];
    NSError* error1;
    
    NSDictionary* preferences = [lcUserDefaults objectForKey:dataUUID];
    if(!preferences) {
        return;
    }
    
    [fm createDirectoryAtPath:plistLocationTo withIntermediateDirectories:YES attributes:@{} error:&error1];
    for(NSString* identifier in preferences) {
        NSDictionary* preference = preferences[identifier];
        NSString *itemPath = [plistLocationTo stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.plist", identifier]];
        if([preference count] == 0) {
            // Attempt to delete the file
            [fm removeItemAtPath:itemPath error:&error1];
            continue;
        }
        [preference writeToFile:itemPath atomically:YES];
    }
    [lcUserDefaults removeObjectForKey:dataUUID];
}

+ (NSString*)findDefaultContainerWithBundleId:(NSString*)bundleId {
    // find app's default container
    NSURL* appGroupFolder = [[LCSharedUtils appGroupPath] URLByAppendingPathComponent:@"LiveContainer"];
    
    NSString* bundleInfoPath = [NSString stringWithFormat:@"%@/Applications/%@/LCAppInfo.plist", appGroupFolder.path, bundleId];
    NSDictionary* infoDict = [NSDictionary dictionaryWithContentsOfFile:bundleInfoPath];
    return infoDict[@"LCDataUUID"];
}

+ (NSArray<NSString*>*)lcUnorderedUrlSchemes {
    NSArray<NSString *> *defaultSchemes = @[@"union", @"union2", @"union3"];
    return defaultSchemes;
}

+ (NSArray<NSString*>*)lcUrlSchemes {
    NSArray<NSString *> *defaultSchemes = [self lcUnorderedUrlSchemes];
    NSSet<NSString *> *allowedSchemes = [NSSet setWithArray:defaultSchemes];
    NSMutableArray<NSString *> *result = [NSMutableArray array];

    id savedValue = [NSUserDefaults.lcSharedDefaults objectForKey:@"LCMultiLaunchPriority"];
    if([savedValue isKindOfClass:NSArray.class]) {
        for(id value in (NSArray *)savedValue) {
            if(![value isKindOfClass:NSString.class]) {
                continue;
            }

            NSString *scheme = [(NSString *)value lowercaseString];
            if(![allowedSchemes containsObject:scheme] || [result containsObject:scheme]) {
                continue;
            }

            [result addObject:scheme];
        }
    }

    for(NSString *scheme in defaultSchemes) {
        if(![result containsObject:scheme]) {
            [result addObject:scheme];
        }
    }

    return result;
}
@end


#pragma mark - Built-in StikJIT helper

static const NSInteger LCJITEnablerBuiltInStikJIT = 7;
static id LCJITHelperExtension = nil;          // keeps the NSExtension alive while it runs
static BOOL LCJITRequestRunning = NO;          // one request at a time (guarded by main queue)
static volatile BOOL LCJITHelperExited = NO;   // the helper process ended (normally or not)
static volatile BOOL LCJITAttached = NO;        // the helper's debugger is attached to the requesting process

// One JIT attempt's log. Only the request's background thread appends to it.
#define JLOG(log, fmt, ...) [(log) add:[NSString stringWithFormat:(fmt), ##__VA_ARGS__]]

static BOOL LCJITIsDebugged(pid_t pid) {
    uint32_t flags = 0;
    if(csops(pid, 0, &flags, sizeof(flags)) != 0) return NO;
    return (flags & CS_DEBUGGED) != 0;
}

// TCP connect to the device's own lockdownd through LocalDevVPN.
static BOOL LCJITDeviceReachable(double timeout) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if(fd < 0) return NO;
    int fl = fcntl(fd, F_GETFL, 0);
    if(fl >= 0) fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_len = sizeof(addr);
    addr.sin_family = AF_INET;
    addr.sin_port = htons(62078);
    inet_pton(AF_INET, "10.7.0.1", &addr.sin_addr);
    BOOL ok = NO;
    if(connect(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0) {
        ok = YES;
    } else if(errno == EINPROGRESS) {
        fd_set wset;
        FD_ZERO(&wset);
        FD_SET(fd, &wset);
        struct timeval tv;
        tv.tv_sec = (time_t)timeout;
        tv.tv_usec = (suseconds_t)((timeout - (double)tv.tv_sec) * 1000000.0);
        if(select(fd + 1, NULL, &wset, NULL, &tv) > 0) {
            int err = 0;
            socklen_t len = sizeof(err);
            if(getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) == 0 && err == 0) ok = YES;
        }
    }
    close(fd);
    return ok;
}

static BOOL LCJITIsOnWiFi(void) {
    struct ifaddrs *list = NULL;
    if(getifaddrs(&list) != 0) return NO;
    BOOL wifi = NO;
    for(struct ifaddrs *i = list; i; i = i->ifa_next) {
        if(!i->ifa_addr || i->ifa_addr->sa_family != AF_INET) continue;
        if(!(i->ifa_flags & IFF_UP) || !(i->ifa_flags & IFF_RUNNING)) continue;
        if(strcmp(i->ifa_name, "en0") == 0) { wifi = YES; break; }
    }
    freeifaddrs(list);
    return wifi;
}

static NSString *LCJITShortcutName(NSString *key, NSString *fallback) {
    NSString *name = [[NSUserDefaults.lcSharedDefaults stringForKey:key] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    return name.length ? name : fallback;
}

static BOOL LCJITCellularShortcutsEnabled(void) {
    id value = [NSUserDefaults.lcSharedDefaults objectForKey:@"LCCellularJITShortcutEnabled"];
    return value ? [value boolValue] : YES;
}

// Opens a shortcut and waits until we've left and come back. Must not be
// called on the main thread.
static BOOL LCJITRunShortcut(NSString *name) {
    if(NSThread.isMainThread) return NO;
    Class appClass = NSClassFromString(@"UIApplication");
    if(!appClass) return NO;
    NSURLComponents *c = [NSURLComponents new];
    c.scheme = @"shortcuts";
    c.host = @"x-callback-url";
    c.path = @"/run-shortcut";
    NSString *back = [NSString stringWithFormat:@"%@://cellular-jit-done", NSUserDefaults.lcAppUrlScheme ?: @"union"];
    c.queryItems = @[
        [NSURLQueryItem queryItemWithName:@"name" value:name],
        [NSURLQueryItem queryItemWithName:@"x-success" value:back],
        [NSURLQueryItem queryItemWithName:@"x-error" value:back],
        [NSURLQueryItem queryItemWithName:@"x-cancel" value:back],
    ];
    NSURL *url = c.URL;
    if(!url) return NO;

    dispatch_semaphore_t left = dispatch_semaphore_create(0);
    dispatch_semaphore_t returned = dispatch_semaphore_create(0);
    dispatch_semaphore_t openDone = dispatch_semaphore_create(0);
    __block BOOL opened = NO;
    __block id leftObserver = nil, backObserver = nil;
    dispatch_sync(dispatch_get_main_queue(), ^{
        leftObserver = [NSNotificationCenter.defaultCenter addObserverForName:@"UIApplicationDidEnterBackgroundNotification" object:nil queue:nil usingBlock:^(NSNotification *n) {
            dispatch_semaphore_signal(left);
        }];
        backObserver = [NSNotificationCenter.defaultCenter addObserverForName:@"UIApplicationDidBecomeActiveNotification" object:nil queue:nil usingBlock:^(NSNotification *n) {
            dispatch_semaphore_signal(returned);
        }];
        id app = ((id (*)(id, SEL))objc_msgSend)(appClass, @selector(sharedApplication));
        if(!app) { dispatch_semaphore_signal(openDone); return; }
        void (^handler)(BOOL) = ^(BOOL success) {
            opened = success;
            dispatch_semaphore_signal(openDone);
        };
        ((void (*)(id, SEL, NSURL *, NSDictionary *, id))objc_msgSend)(app, @selector(openURL:options:completionHandler:), url, @{}, handler);
    });

    BOOL ok = NO;
    if(dispatch_semaphore_wait(openDone, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)) == 0 && opened) {
        if(dispatch_semaphore_wait(left, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)) == 0) {
            // ignore "active" events from before we left
            while(dispatch_semaphore_wait(returned, DISPATCH_TIME_NOW) == 0) {}
            ok = dispatch_semaphore_wait(returned, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC)) == 0;
        }
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter removeObserver:leftObserver];
        [NSNotificationCenter.defaultCenter removeObserver:backObserver];
    });
    return ok;
}

// Runs the data-on shortcut now if the app is active, otherwise once it becomes active.
static void LCJITRestoreDataWhenActive(void) {
    NSString *onName = LCJITShortcutName(@"LCCellularJITOnShortcutName", @"TurnOnData");
    dispatch_async(dispatch_get_main_queue(), ^{
        Class appClass = NSClassFromString(@"UIApplication");
        id app = appClass ? ((id (*)(id, SEL))objc_msgSend)(appClass, @selector(sharedApplication)) : nil;
        NSInteger state = app ? ((NSInteger (*)(id, SEL))objc_msgSend)(app, @selector(applicationState)) : 2;
        if(app && state == 0 /* UIApplicationStateActive */) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ LCJITRunShortcut(onName); });
            return;
        }
        __block id observer = [NSNotificationCenter.defaultCenter addObserverForName:@"UIApplicationDidBecomeActiveNotification" object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
            [NSNotificationCenter.defaultCenter removeObserver:observer];
            observer = nil;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ LCJITRunShortcut(onName); });
        }];
    });
}

// Starts LiveProcess with libLCStikJIT as its payload. Returns an error or nil.
static NSString *LCJITStartHelper(pid_t pid, NSString *script, NSString *pairingDir, NSString *ddiDir, NSString *resultName) {
    NSBundle *mainBundle = NSUserDefaults.lcMainBundle ?: NSBundle.mainBundle;
    NSBundle *liveProcess = [NSBundle bundleWithPath:[mainBundle.builtInPlugInsPath stringByAppendingPathComponent:@"LiveProcess.appex"]];
    NSString *bundleId = liveProcess.bundleIdentifier;
    if(!bundleId) {
        return @"LiveContainer's helper extension (LiveProcess) is missing. Reinstall LiveContainer and keep its extensions.";
    }
    NSString *dylib = [mainBundle.privateFrameworksPath stringByAppendingPathComponent:@"libLCStikJIT.dylib"];
    if(![NSFileManager.defaultManager fileExistsAtPath:dylib]) {
        return @"Built-in StikJIT isn't included in this LiveContainer build.";
    }
    NSError *error = nil;
    NSExtension *extension = [NSExtension extensionWithIdentifier:bundleId error:&error];
    if(!extension) {
        return [NSString stringWithFormat:@"Couldn't open the helper extension: %@", error.localizedDescription ?: @"unknown error"];
    }
    extension.preferredLanguages = @[];

    NSData *pairingBookmark = [[NSURL fileURLWithPath:pairingDir isDirectory:YES] bookmarkDataWithOptions:(1<<11) includingResourceValuesForKeys:nil relativeToURL:nil error:&error];
    NSData *ddiBookmark = pairingBookmark ? [[NSURL fileURLWithPath:ddiDir isDirectory:YES] bookmarkDataWithOptions:(1<<11) includingResourceValuesForKeys:nil relativeToURL:nil error:&error] : nil;
    if(!pairingBookmark || !ddiBookmark) {
        return [NSString stringWithFormat:@"Couldn't share the JIT files with the helper: %@", error.localizedDescription ?: @"unknown error"];
    }

    NSMutableDictionary *info = @{
        @"customPayloadDylib": dylib,
        @"customPayloadEntry": @"lc_stikjit_helper_main",
        @"jitPID": @(pid),
        @"pairingDirBookmark": pairingBookmark,
        @"ddiDirBookmark": ddiBookmark,
        @"resultFileName": resultName,
        @"forceScript": @([NSUserDefaults.lcSharedDefaults boolForKey:@"LCBuiltInStikJITForceScript"]),
    }.mutableCopy;
    if(script.length) info[@"scriptBase64"] = script;
    NSExtensionItem *item = [NSExtensionItem new];
    item.userInfo = info;

    dispatch_semaphore_t started = dispatch_semaphore_create(0);
    __block BOOL ok = NO;
    LCJITHelperExtension = extension;
    LCJITHelperExited = NO;
    [extension setRequestCancellationBlock:^(NSUUID *uuid, NSError *err) {
        NSLog(@"[Built-in StikJIT] helper cancelled: %@", err);
        LCJITHelperExited = YES;
    }];
    [extension setRequestInterruptionBlock:^(NSUUID *uuid) {
        NSLog(@"[Built-in StikJIT] helper exited");
        LCJITHelperExited = YES;
    }];
    [extension beginExtensionRequestWithInputItems:@[item] completion:^(NSUUID *identifier) {
        ok = identifier != nil;
        dispatch_semaphore_signal(started);
    }];
    if(dispatch_semaphore_wait(started, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC)) != 0) {
        return @"The JIT helper didn't start in time.";
    }
    return ok ? nil : @"The JIT helper process failed to start.";
}

static NSString *LCJITPerformRequest(pid_t pid, NSString *script, BOOL canRunShortcuts, BOOL *dataIsOff, LCJITLog *log) {
    JLOG(log, @"Request for pid %d (script: %@, can run shortcuts: %@, data already off: %@)", pid, script.length ? @"custom" : @"universal", canRunShortcuts ? @"yes" : @"no", *dataIsOff ? @"yes" : @"no");
    if([NSUserDefaults.lcSharedDefaults integerForKey:@"LCJITEnablerType"] != LCJITEnablerBuiltInStikJIT) {
        return @"This app asked for JIT. Select Built-in StikJIT in LiveContainer → Settings → JIT so it can be turned on automatically.";
    }
    if(LCJITIsDebugged(pid)) {
        JLOG(log, @"Already debugged (JIT already on), nothing to do.");
        return nil;
    }

    const char *home = getenv("LC_HOME_PATH");
    NSString *lcHome = home ? @(home) : NSHomeDirectory();
    NSString *pairingDir = [lcHome stringByAppendingPathComponent:@"Documents/StikJIT"];
    NSString *ddiDir = [lcHome stringByAppendingPathComponent:@"Library/StikJIT"];
    NSFileManager *fm = NSFileManager.defaultManager;
    if(![fm isReadableFileAtPath:[pairingDir stringByAppendingPathComponent:@"pairingFile.plist"]]) {
        return @"Import a pairing file first: LiveContainer → Settings → JIT → Built-in StikJIT → Import Pairing File.";
    }
    [fm createDirectoryAtPath:ddiDir withIntermediateDirectories:YES attributes:nil error:nil];

    BOOL onWiFi = LCJITIsOnWiFi();
    JLOG(log, @"Network: %@", onWiFi ? @"Wi-Fi" : @"no Wi-Fi (cellular)");
    BOOL reachableNow = LCJITDeviceReachable(1.0);
    JLOG(log, @"Device reachable through LocalDevVPN (10.7.0.1:62078): %@", reachableNow ? @"yes" : @"no");
    if(!reachableNow) {
        if(onWiFi) {
            return @"Can't reach this device through LocalDevVPN. Make sure LocalDevVPN is connected, then try again.";
        }
        if(!LCJITCellularShortcutsEnabled()) {
            return @"JIT on cellular needs mobile data turned off briefly. Turn on \"Cellular: use SideStore's data shortcuts\" in LiveContainer → Settings → JIT, or connect to Wi-Fi.";
        }
        if(!*dataIsOff) {
            if(!canRunShortcuts) {
                return @"No Wi-Fi, and the cellular shortcut can't run at this moment. Try again from inside the app.";
            }
            NSString *offName = LCJITShortcutName(@"LCCellularJITOffShortcutName", @"TurnOffData");
            JLOG(log, @"Running shortcut \"%@\"...", offName);
            if(!LCJITRunShortcut(offName)) {
                JLOG(log, @"Shortcut didn't run or didn't come back.");
                return [NSString stringWithFormat:@"Couldn't run the \"%@\" shortcut. It's the one SideStore's Cellular Refresh uses; check it exists in the Shortcuts app.", offName];
            }
            *dataIsOff = YES;
            JLOG(log, @"Shortcut done, mobile data off.");
        }
        BOOL reachable = NO;
        for(int i = 0; i < 40 && !reachable; i++) {
            reachable = LCJITDeviceReachable(0.5);
            if(!reachable) usleep(200 * 1000);
        }
        JLOG(log, @"Reachable after data off: %@", reachable ? @"yes" : @"no");
        if(!reachable) {
            return @"Mobile data is off, but the device still isn't reachable through LocalDevVPN. Check LocalDevVPN is connected, then try again.";
        }
    }

    NSString *resultName = [NSString stringWithFormat:@"helper-result-%d.plist", pid];
    NSString *resultPath = [ddiDir stringByAppendingPathComponent:resultName];
    [fm removeItemAtPath:resultPath error:nil];
    JLOG(log, @"Starting the helper process...");
    NSString *error = LCJITStartHelper(pid, script, pairingDir, ddiDir, resultName);
    if(error) return error;
    JLOG(log, @"Helper started, waiting for its result...");

    // The helper writes its result when it's done. While it attaches this
    // process is paused, which is fine: the wait just continues afterwards.
    // As soon as the debugger is attached, LCJITAttached lets a paused app launch
    // continue: the JIT script only finishes once the app runs its own JIT setup,
    // so the launch must not wait for the helper's final result.
    NSDictionary *result = nil;
    int graceAfterExit = 8;                         // 2 s for the result file after the helper exits
    CFAbsoluteTime helperStart = CFAbsoluteTimeGetCurrent();
    for(int i = 0; i < 600 && !result; i++) {      // up to 150 s (first run may download the Developer Disk Image)
        usleep(250 * 1000);
        if(!LCJITAttached && LCJITIsDebugged(pid)) {
            JLOG(log, @"Debugger attached after %.1f s; the app can continue.", CFAbsoluteTimeGetCurrent() - helperStart);
            LCJITAttached = YES;
        }
        result = [NSDictionary dictionaryWithContentsOfFile:resultPath];
        if(!result && LCJITHelperExited && --graceAfterExit <= 0) break;
    }
    [fm removeItemAtPath:resultPath error:nil];
    JLOG(log, @"Helper %@. Process debugged now: %@", result ? @"reported back" : (LCJITHelperExited ? @"exited without a result" : @"timed out"), LCJITIsDebugged(pid) ? @"yes" : @"no");
    for(NSString *line in result[@"log"]) {
        if([line isKindOfClass:NSString.class]) [log addTimestamped:[@"[helper] " stringByAppendingString:line]];
    }
    if(!result) {
        if(LCJITIsDebugged(pid)) return nil;
        return LCJITHelperExited ? @"The JIT helper stopped unexpectedly." : @"The JIT helper didn't finish in time.";
    }
    if(![result[@"ok"] boolValue]) {
        NSString *message = result[@"error"];
        return [NSString stringWithFormat:@"Built-in StikJIT couldn't enable JIT: %@", message.length ? message : @"unknown error"];
    }
    return nil;
}

@implementation LCSharedUtils (BuiltInJIT)

+ (void)requestBuiltInJITForPID:(pid_t)pid scriptBase64:(NSString *)script canRunShortcuts:(BOOL)canRunShortcuts dataIsOff:(BOOL)dataIsOff completion:(void (^)(NSString *error))completion {
    [self requestBuiltInJITForPID:pid scriptBase64:script canRunShortcuts:canRunShortcuts dataIsOff:dataIsOff logName:nil completion:completion];
}

+ (void)requestBuiltInJITForPID:(pid_t)pid scriptBase64:(NSString *)script canRunShortcuts:(BOOL)canRunShortcuts dataIsOff:(BOOL)dataIsOff logName:(NSString *)logName completion:(void (^)(NSString *error))completion {
    LCJITLog *log = logName.length ? [LCJITLog continueLogNamed:logName title:@"Built-in StikJIT"] : [LCJITLog startWithTitle:@"Built-in StikJIT"];
    dispatch_async(dispatch_get_main_queue(), ^{
        if(LCJITIsDebugged(pid)) {
            // JIT is already on (for example the app asks again after "Launch with JIT"),
            // even if the helper from that attach is still finishing.
            [log add:@"Already debugged (JIT already on), nothing to do."];
            NSString *error = [log finishWithError:nil];
            if(completion) completion(error);
            return;
        }
        if(LCJITRequestRunning) {
            NSString *error = [log finishWithError:@"JIT is already being turned on. Wait a few seconds; if nothing happens, close the app and try again."];
            if(completion) completion(error);
            return;
        }
        LCJITRequestRunning = YES;
        LCJITAttached = NO;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            BOOL dataOff = dataIsOff;
            NSString *error = LCJITPerformRequest(pid, script, canRunShortcuts, &dataOff, log);
            if(dataOff) {
                if(canRunShortcuts) {
                    NSString *onName = LCJITShortcutName(@"LCCellularJITOnShortcutName", @"TurnOnData");
                    JLOG(log, @"Turning mobile data back on with \"%@\": %@", onName, LCJITRunShortcut(onName) ? @"done" : @"failed");
                } else {
                    JLOG(log, @"Mobile data will be turned back on once the app is open.");
                    LCJITRestoreDataWhenActive();
                }
            }
            error = [log finishWithError:error];
            dispatch_async(dispatch_get_main_queue(), ^{
                LCJITHelperExtension = nil;
                LCJITRequestRunning = NO;
                if(completion) completion(error);
            });
        });
    });
}

+ (NSString *)jitLogsDirectory {
    // The app group is shared by LiveContainer and apps running in multitask
    // (LiveProcess), so one attempt can be logged from both.
    NSString *group = NSUserDefaults.lcAppGroupPath;
    if(group.length) return [group stringByAppendingPathComponent:@"LiveContainer/JIT Logs"];
    const char *home = getenv("LC_HOME_PATH");
    NSString *lcHome = home ? @(home) : NSHomeDirectory();
    return [lcHome stringByAppendingPathComponent:@"Documents/JIT Logs"];
}

+ (NSString *)jitLogTimestamp {
    static NSDateFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [NSDateFormatter new];
        formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        formatter.dateFormat = @"HH:mm:ss.SSS";
    });
    @synchronized(formatter) {
        return [formatter stringFromDate:NSDate.date];
    }
}

+ (NSString *)waitForBuiltInJITOnLaunch {
    NSString *script = [lcUserDefaults stringForKey:@"LCBuiltInJITOnLaunchScript"];
    BOOL dataIsOff = [lcUserDefaults boolForKey:@"LCBuiltInJITDataIsOff"];
    [lcUserDefaults removeObjectForKey:@"LCBuiltInJITOnLaunch"];
    [lcUserDefaults removeObjectForKey:@"LCBuiltInJITOnLaunchScript"];
    [lcUserDefaults removeObjectForKey:@"LCBuiltInJITDataIsOff"];

    __block BOOL finished = NO;
    __block NSString *result = nil;
    LCJITAttached = NO;
    [self requestBuiltInJITForPID:getpid() scriptBase64:script canRunShortcuts:NO dataIsOff:dataIsOff completion:^(NSString *error) {
        result = error;
        finished = YES;
    }];
    // Spin the main run loop (completion arrives on the main queue) until the
    // debugger is attached or the request ends. Once attached the app must run:
    // the JIT script finishes only when the app itself asks for its JIT memory.
    CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + 170;
    while(!finished && !LCJITAttached && CFAbsoluteTimeGetCurrent() < deadline) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, false);
    }
    if(finished) return result;
    if(LCJITAttached) return nil;
    return @"Timed out waiting for Built-in StikJIT.";
}

@end

@implementation LCJITLog {
    NSString *_path;    // nil when logging is off or the file couldn't be made
}

+ (NSInteger)mode {
    return [NSUserDefaults.lcSharedDefaults integerForKey:@"LCJITLogMode"];
}

+ (instancetype)startWithTitle:(NSString *)title {
    NSDateFormatter *f = [NSDateFormatter new];
    f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    f.dateFormat = @"yyyyMMdd_HHmmss";
    NSString *name = [NSString stringWithFormat:@"jit_%@_%d.log", [f stringFromDate:NSDate.date], getpid()];
    return [[self alloc] initWithName:name title:title isNew:YES];
}

+ (instancetype)continueLogNamed:(NSString *)name title:(NSString *)title {
    // only plain file names made by startWithTitle:
    if(!name.length || ![name hasPrefix:@"jit_"] || ![name hasSuffix:@".log"] || [name containsString:@"/"]) {
        return [self startWithTitle:title];
    }
    return [[self alloc] initWithName:name title:title isNew:NO];
}

- (instancetype)initWithName:(NSString *)name title:(NSString *)title isNew:(BOOL)isNew {
    self = [super init];
    _name = name;
    if(LCJITLog.mode == 2) return self;
    NSString *dir = [LCSharedUtils jitLogsDirectory];
    NSFileManager *fm = NSFileManager.defaultManager;
    if(![fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil]) return self;
    _path = [dir stringByAppendingPathComponent:name];
    if(isNew || ![fm fileExistsAtPath:_path]) {
        NSBundle *lcBundle = NSUserDefaults.lcMainBundle ?: NSBundle.mainBundle;
        NSString *header = [NSString stringWithFormat:@"%@ log\nStarted: %@\nLiveContainer: %@ %@\niOS: %@\n\n",
            title, NSDate.date,
            lcBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"?", lcBundle.infoDictionary[@"LCVersionInfo"] ?: @"",
            NSProcessInfo.processInfo.operatingSystemVersionString];
        if(![header writeToFile:_path atomically:YES encoding:NSUTF8StringEncoding error:nil]) {
            _path = nil;
            return self;
        }
        [self.class prune:dir];
    }
    [self add:[NSString stringWithFormat:@"--- %@ (%@, pid %d) ---", title, NSBundle.mainBundle.bundleIdentifier ?: @"?", getpid()]];
    return self;
}

- (void)add:(NSString *)line {
    [self addTimestamped:[NSString stringWithFormat:@"%@ %@", [LCSharedUtils jitLogTimestamp], line]];
}

- (void)addTimestamped:(NSString *)line {
    NSLog(@"[Built-in StikJIT] %@", line);
    @synchronized(self) {
        if(!_path) return;
        FILE *file = fopen(_path.fileSystemRepresentation, "a");
        if(!file) return;
        fprintf(file, "%s\n", line.UTF8String ?: "");
        fclose(file);
    }
}

- (NSString *)finishWithError:(NSString *)error {
    [self add:[NSString stringWithFormat:@"Result: %@", error ?: @"JIT enabled"]];
    NSString *finalPath = nil;
    @synchronized(self) {
        if(_path) {
            NSFileManager *fm = NSFileManager.defaultManager;
            if(!error && LCJITLog.mode != 1) {
                [fm removeItemAtPath:_path error:nil];
            } else {
                finalPath = [[_path stringByDeletingPathExtension] stringByAppendingString:error ? @"_failed.log" : @"_ok.log"];
                if(![fm moveItemAtPath:_path toPath:finalPath error:nil]) finalPath = _path;
            }
            _path = nil;
        }
    }
    if(error && finalPath) {
        return [error stringByAppendingString:@"\n\nA log was saved in LiveContainer → Settings → JIT → JIT Logs."];
    }
    return error;
}

+ (void)prune:(NSString *)dir {
    // keep the 30 newest logs
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray *files = [[fm contentsOfDirectoryAtPath:dir error:nil] filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"self BEGINSWITH 'jit_' AND self ENDSWITH '.log'"]];
    files = [files sortedArrayUsingSelector:@selector(compare:)];
    for(NSInteger i = 0; i + 30 < (NSInteger)files.count; i++) {
        [fm removeItemAtPath:[dir stringByAppendingPathComponent:files[i]] error:nil];
    }
}

@end
