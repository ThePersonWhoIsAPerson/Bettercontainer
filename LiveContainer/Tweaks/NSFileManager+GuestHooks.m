@import Foundation;
#import "utils.h"
#import "LCSharedUtils.h"
#import "Tweaks.h"
#include "../../litehook/src/litehook.h"
#include "../LCMachOUtils.h"
#include <dlfcn.h>

BOOL isolateAppGroup = NO;
static NSString *extensionParentContainerPath;
void* webKitHeader = 0;
void NSFMGuestExtensionHooksInit(NSString *parentContainerPath) {
    extensionParentContainerPath = parentContainerPath;
    isolateAppGroup = [NSUserDefaults.guestContainerInfo[@"isolateAppGroup"] boolValue];
    swizzle(NSFileManager.class, @selector(containerURLForSecurityApplicationGroupIdentifier:), @selector(hook_containerURLForSecurityApplicationGroupIdentifier:));
}

void NSFMGuestHooksInit(void) {
    NSDictionary* infoDict = [NSUserDefaults guestContainerInfo];
    isolateAppGroup = [infoDict[@"isolateAppGroup"] boolValue];
    swizzle(NSFileManager.class, @selector(containerURLForSecurityApplicationGroupIdentifier:), @selector(hook_containerURLForSecurityApplicationGroupIdentifier:));
    
    /// To fix https://github.com/LiveContainer/LiveContainer/issues/888 i.e. WebKit being unable to save cookie issue, we have to hook -[NSFileManager createDirectoryAtPath:withIntermediateDirectories:attributes:error:] so that WebKit still creates bookmark for the symlinked lc's cookies folder, which is resolved by the kernel to the app's cookies folder
    /// see https://github.com/apple-oss-distributions/WebKit/blob/0c8cf3581e5c01d970ea411128007c9325ba2d48/Source/WebKit/Shared/Cocoa/SandboxExtensionCocoa.mm#L159 and https://github.com/apple-oss-distributions/WebKit/blob/0c8cf3581e5c01d970ea411128007c9325ba2d48/Source/WebKit/UIProcess/WebsiteData/WebsiteDataStore.cpp#L2225
    /// WebKit::WebsiteDataStore::createHandleFromResolvedPathIfPossible requires WebKit::WebsiteDataStore::resolvedCookieStorageDirectory to return a non-empty path to create a bookmark, which is possible when WebKit::resolveAndCreateReadWriteDirectoryForSandboxExtension is non-empty. However if -[NSFileManager createDirectoryAtPath:withIntermediateDirectories:attributes:error:] returns false for cookies folder since it's a symlink, resolveAndCreateReadWriteDirectoryForSandboxExtension will return empty value. So that com.apple.WebKit.Networking process does not receive the bookmark and is unable to access the cookies folder.
    /// So the hook is simple, we just check if the path is lc's cookies folder and return YES. For performance, we check if caller's address falls in WebKit+0 to WebKit+32M
    /// If you have a better solution, please let us know.
    void* dscPtr = getDSCAddr();
    webKitHeader = getCachedSymbol(@"webKitHeader", dscPtr);
    
    if(!webKitHeader) {
        dlopen("/System/Library/Frameworks/WebKit.framework/WebKit", RTLD_GLOBAL);
        webKitHeader = LCGetLoadedImageHeader(0, "/System/Library/Frameworks/WebKit.framework/WebKit");
        saveCachedSymbol(@"webKitHeader", dscPtr, webKitHeader-dscPtr);
    }
    
    swizzle(NSFileManager.class, @selector(createDirectoryAtPath:withIntermediateDirectories:attributes:error:), @selector(hook_createDirectoryAtPath:withIntermediateDirectories:attributes:error:));
    
}

// NSFileManager simulate app group
@implementation NSFileManager(LiveContainerHooks)

- (nullable NSURL *)hook_containerURLForSecurityApplicationGroupIdentifier:(NSString *)groupIdentifier {
    if([groupIdentifier isEqualToString:[NSClassFromString(@"LCSharedUtils") appGroupID]]) {
        return [NSURL fileURLWithPath: NSUserDefaults.lcAppGroupPath];
    }
    NSURL *result;
    if(isolateAppGroup) {
        NSString *homePath = extensionParentContainerPath ?: @(getenv("HOME"));
        result = [NSURL fileURLWithPath:[NSString stringWithFormat:@"%@/LCAppGroup/%@", homePath, groupIdentifier]];
    } else if (NSUserDefaults.lcAppGroupPath){
        result = [NSURL fileURLWithPath:[NSString stringWithFormat:@"%@/LiveContainer/Data/AppGroup/%@", NSUserDefaults.lcAppGroupPath, groupIdentifier]];
    } else {
        result = [NSURL fileURLWithPath:[NSString stringWithFormat:@"%s/Documents/Data/AppGroup/%@", getenv("LC_HOME_PATH"), groupIdentifier]];
    }
    [NSFileManager.defaultManager createDirectoryAtURL:[result URLByAppendingPathComponent:@"Library/Caches"] withIntermediateDirectories:YES attributes:nil error:nil];
    return result;
}

- (bool)hook_createDirectoryAtPath:(NSString *)path withIntermediateDirectories:(BOOL)createIntermediates attributes:(NSDictionary<NSFileAttributeKey,id> *)attributes error:(NSError *__autoreleasing  _Nullable *)error {
    bool ans = [self hook_createDirectoryAtPath:path withIntermediateDirectories:createIntermediates attributes:attributes error:error];
    void* callerAddr = __builtin_return_address(0);
    // With Union's stand-ins on, every call comes through SystemStandIns.m instead.
    if((callerAddr > webKitHeader && callerAddr < (webKitHeader + (32 << 20) )) || [NSUserDefaults.guestAppInfo[@"UnionStandIns"] boolValue]) {
        if([path hasSuffix:@"Library/Cookies"]) {
            // symlink Cookies folder
            // https://github.com/apple-oss-distributions/WebKit/blob/0c8cf3581e5c01d970ea411128007c9325ba2d48/Source/WebKit/Shared/Cocoa/SandboxUtilities.mm#L56
            // unfortunately we cannot hook sandbox_container_path_for_pid, so we symlink Cookies folder in normal mode
            // see NSFileManager+GuestHooks.m for more info
            NSFileManager *fm = NSFileManager.defaultManager;
            const char *lcHomePath = getenv(NSUserDefaults.isLiveProcess ? "LP_HOME_PATH" : "LC_HOME_PATH");
            NSString *libraryPath = [@(lcHomePath) stringByAppendingPathComponent:@"Library"];
            NSString *cookies2Path = [libraryPath stringByAppendingPathComponent:@"Cookies2"];
            NSString *cookiesPath = [libraryPath stringByAppendingPathComponent:@"Cookies"];
            NSString* appCookiesPath = [@(getenv("HOME")) stringByAppendingPathComponent:@"Library/Cookies"];
            BOOL isDir = NO;
            if (![fm fileExistsAtPath:cookies2Path isDirectory:&isDir]) {
                if([fm fileExistsAtPath:cookiesPath isDirectory:&isDir]) {
                    [fm moveItemAtPath:cookiesPath toPath:cookies2Path error:nil];
                } else {
                    [fm createDirectoryAtPath:cookies2Path withIntermediateDirectories:YES attributes:nil error:nil];
                }
            }
            remove(cookiesPath.UTF8String);
            symlink(appCookiesPath.UTF8String, cookiesPath.UTF8String);
            return YES;
        }
    }
    return ans;
}

@end

// MARK: - Union fake-jailbreak environment
// Spoofs the common on-disk markers that apps/tweaks look for to decide a
// device is jailbroken, so jb-gated software will launch inside the guest.
// Nothing outside the guest process is touched; this only changes what this
// one app sees from NSFileManager. Toggle: lcSharedDefaults "UnionFakeJailbreak"
// (default ON). Can break apps that REFUSE to run when they detect a jailbreak
// (some banking / streaming / anti-cheat apps) — turn it off for those.
BOOL unionFakeJailbreak = NO;
static NSArray<NSString*>* unionFakeJBPaths = nil;

static BOOL unionIsFakeJBPath(NSString *path) {
    if(path.length == 0 || [path characterAtIndex:0] != '/') return NO;
    for(NSString *p in unionFakeJBPaths) {
        if([path isEqualToString:p] || [path hasPrefix:[p stringByAppendingString:@"/"]]) return YES;
    }
    return NO;
}

@implementation NSFileManager(UnionFakeJailbreak)

- (BOOL)hook_fileExistsAtPath:(NSString *)path {
    if(unionFakeJailbreak && unionIsFakeJBPath(path)) return YES;
    return [self hook_fileExistsAtPath:path];
}

- (BOOL)hook_fileExistsAtPath:(NSString *)path isDirectory:(BOOL *)isDirectory {
    if(unionFakeJailbreak && unionIsFakeJBPath(path)) {
        if(isDirectory) {
            NSString *ext = path.pathExtension;
            *isDirectory = (ext.length == 0 || [path hasSuffix:@".app"] || [path hasSuffix:@".bundle"] || [path hasSuffix:@".framework"]) && ![path hasSuffix:@".dylib"];
        }
        return YES;
    }
    return [self hook_fileExistsAtPath:path isDirectory:isDirectory];
}

@end

void UnionFakeJailbreakHooksInit(void) {
    id setting = [NSUserDefaults.lcSharedDefaults objectForKey:@"UnionFakeJailbreak"];
    unionFakeJailbreak = (setting == nil) ? YES : [setting boolValue]; // default ON
    if(!unionFakeJailbreak) return;
    unionFakeJBPaths = @[
        @"/Applications/Cydia.app",
        @"/Applications/Sileo.app",
        @"/Applications/Zebra.app",
        @"/Applications/Installer.app",
        @"/var/jb",
        @"/var/jb/usr/bin",
        @"/var/jb/usr/lib",
        @"/var/jb/etc/apt",
        @"/var/jb/Library/MobileSubstrate",
        @"/private/var/jb",
        @"/bin/bash",
        @"/bin/sh",
        @"/bin/zsh",
        @"/usr/bin/ssh",
        @"/usr/sbin/sshd",
        @"/usr/libexec/sftp-server",
        @"/etc/apt",
        @"/etc/ssh/sshd_config",
        @"/private/var/lib/apt",
        @"/private/var/lib/cydia",
        @"/private/var/stash",
        @"/usr/lib/systemhook.dylib",
        @"/usr/lib/TweakInject.dylib",
        @"/usr/lib/libjailbreak.dylib",
        @"/usr/lib/libhooker.dylib",
        @"/usr/lib/substrate",
        @"/Library/MobileSubstrate/MobileSubstrate.dylib",
        @"/Library/MobileSubstrate/DynamicLibraries",
        @"/Library/PreferenceBundles",
        @"/usr/libexec/cydia",
        @"/usr/libexec/substrate",
        @"/.installed_unc0ver",
        @"/.bootstrapped_electra",
        @"/jb",
        @"/taurine",
    ];
    swizzle(NSFileManager.class, @selector(fileExistsAtPath:), @selector(hook_fileExistsAtPath:));
    swizzle(NSFileManager.class, @selector(fileExistsAtPath:isDirectory:), @selector(hook_fileExistsAtPath:isDirectory:));
}
