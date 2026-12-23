@import Foundation;

@interface LCSharedUtils : NSObject
+ (NSString*) teamIdentifier;
+ (NSString *)appGroupID;
+ (NSURL*) appGroupPath;
+ (NSString *)certificatePassword;
+ (BOOL)launchToGuestAppWithClassicMode:(NSUInteger)classicMode;
+ (BOOL)launchToGuestAppWithURL:(NSURL *)url;
+ (void)setWebPageUrlForNextLaunch:(NSString*)urlString;
+ (BOOL)isLCSchemeInUse:(NSString*)lc;
+ (NSString*)getContainerUsingLCSchemeWithFolderName:(NSString*)folderName;
+ (void)setContainerUsingByLC:(NSString*)lc folderName:(NSString*)folderName auditToken:(uint64_t)val57;
+ (void)moveSharedAppFolderBack;
+ (NSBundle*)findBundleWithBundleId:(NSString*)bundleId isSharedAppOut:(bool*)isSharedAppOut;
+ (void)dumpPreferenceToPath:(NSString*)plistLocationTo dataUUID:(NSString*)dataUUID;
+ (NSString*)findDefaultContainerWithBundleId:(NSString*)bundleId;
+ (NSArray<NSString*>*)lcUnorderedUrlSchemes;
+ (NSArray<NSString*>*)lcUrlSchemes;
@end

// Built-in StikJIT, StikDebug-style: a helper process (LiveContainer's
// LiveProcess extension running libLCStikJIT) attaches to `pid` from outside,
// so it works for apps running in LiveContainer's own process.
@interface LCSharedUtils (BuiltInJIT)
// Runs in the background. `completion` gets nil on success or an error
// message, on the main queue. canRunShortcuts: UI is up, so the cellular
// data shortcuts may run. dataIsOff: mobile data was already turned off
// (by LiveContainer before launch) and must be turned back on afterwards.
+ (void)requestBuiltInJITForPID:(pid_t)pid scriptBase64:(NSString *)script canRunShortcuts:(BOOL)canRunShortcuts dataIsOff:(BOOL)dataIsOff completion:(void (^)(NSString *error))completion;
// Called before the guest app's code runs when it was launched with JIT
// (not in multitask). Waits up to 60 s for JIT; returns an error or nil.
+ (NSString *)waitForBuiltInJITOnLaunch;
// JIT logs, shown in LiveContainer → Settings → JIT → JIT Logs.
// LCJITLogMode (shared defaults): 0 = failures only (default), 1 = every attempt, 2 = off.
+ (NSString *)jitLogsDirectory;
+ (NSString *)jitLogTimestamp;
// Saves a log for one JIT attempt if LCJITLogMode allows it. Returns the file path or nil.
+ (NSString *)saveJITLog:(NSArray<NSString *> *)lines succeeded:(BOOL)succeeded;
@end
