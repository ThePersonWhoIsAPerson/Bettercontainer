//
//  GuestPermissions.m
//  LiveContainer
//
//  iOS asks for a permission once, for LiveContainer, and every app run
//  inside it then shares that access. This gives each guest app its own
//  decision: the first time an app asks for (or tries to use) Location,
//  Camera, Microphone, Photos, Contacts, Calendars, Reminders or Tracking,
//  LiveContainer asks "Allow / Don't Allow" for that app. When it isn't
//  allowed, the app sees the permission as denied and its data requests
//  come back empty or fail.
//
//  Decisions: lcSharedDefaults "LCGuestPermissions" =
//      { <guest bundle id>: { "_name": <app name>, <permission>: 1 (allow) | 2 (deny) } }
//  Off switch: lcSharedDefaults "LCAskGuestPermissions" = NO.
//
//  Frameworks are looked up at runtime (nothing extra is linked), and hooks
//  are added when the framework is loaded, so apps that load them late are
//  covered too.
//

@import UIKit;
@import ObjectiveC;
#import <objc/message.h>
#import <os/lock.h>
#import <mach-o/dyld.h>
#import "../LiveContainer/utils.h"

typedef NS_ENUM(NSInteger, LCPermDecision) {
    LCPermAsk = 0,
    LCPermAllow = 1,
    LCPermDeny = 2,
};

static NSString *const LCPermLocation = @"location";
static NSString *const LCPermCamera = @"camera";
static NSString *const LCPermMicrophone = @"microphone";
static NSString *const LCPermPhotos = @"photos";
static NSString *const LCPermContacts = @"contacts";
static NSString *const LCPermCalendar = @"calendar";
static NSString *const LCPermReminders = @"reminders";
static NSString *const LCPermTracking = @"tracking";

#pragma mark - Decisions

static BOOL LCPermEnabled(void) {
    static BOOL enabled;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        id value = [NSUserDefaults.lcSharedDefaults objectForKey:@"LCAskGuestPermissions"];
        enabled = NSUserDefaults.lcGuestAppId.length > 0
            && !NSUserDefaults.isSideStore
            && (value == nil || [value boolValue]);
    });
    return enabled;
}

static NSString *LCPermAppName(void) {
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    NSString *name = info[@"CFBundleDisplayName"];
    if(![name isKindOfClass:NSString.class] || name.length == 0) name = info[@"CFBundleName"];
    if(![name isKindOfClass:NSString.class] || name.length == 0) name = NSUserDefaults.lcGuestAppId;
    return name;
}

static LCPermDecision LCPermGet(NSString *perm) {
    if(!LCPermEnabled()) return LCPermAllow;
    NSDictionary *all = [NSUserDefaults.lcSharedDefaults dictionaryForKey:@"LCGuestPermissions"];
    NSDictionary *app = all[NSUserDefaults.lcGuestAppId];
    if(![app isKindOfClass:NSDictionary.class]) return LCPermAsk;
    NSInteger value = [app[perm] integerValue];
    return (value == LCPermAllow || value == LCPermDeny) ? value : LCPermAsk;
}

static void LCPermSet(NSString *perm, LCPermDecision decision) {
    NSUserDefaults *defaults = NSUserDefaults.lcSharedDefaults;
    @synchronized(defaults) {
        NSMutableDictionary *all = [[defaults dictionaryForKey:@"LCGuestPermissions"] mutableCopy] ?: [NSMutableDictionary new];
        NSMutableDictionary *app = [all[NSUserDefaults.lcGuestAppId] mutableCopy] ?: [NSMutableDictionary new];
        app[@"_name"] = LCPermAppName();
        app[perm] = @(decision);
        all[NSUserDefaults.lcGuestAppId] = app;
        [defaults setObject:all forKey:@"LCGuestPermissions"];
    }
}

static BOOL LCPermAllowed(NSString *perm) {
    return LCPermGet(perm) == LCPermAllow;
}

#pragma mark - Prompt

static NSString *LCPermTitle(NSString *perm) {
    NSDictionary *names = @{
        LCPermLocation: @"your location",
        LCPermCamera: @"the camera",
        LCPermMicrophone: @"the microphone",
        LCPermPhotos: @"your photos",
        LCPermContacts: @"your contacts",
        LCPermCalendar: @"your calendars",
        LCPermReminders: @"your reminders",
        LCPermTracking: @"track you across apps and websites",
    };
    NSString *what = names[perm] ?: perm;
    if([perm isEqualToString:LCPermTracking]) {
        return [NSString stringWithFormat:@"Allow “%@” to %@?", LCPermAppName(), what];
    }
    return [NSString stringWithFormat:@"Allow “%@” to use %@?", LCPermAppName(), what];
}

static UIViewController *LCPermTopViewController(void) {
    UIWindow *window = nil;
    for(UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if(![scene isKindOfClass:UIWindowScene.class]) continue;
        for(UIWindow *w in ((UIWindowScene *)scene).windows) {
            if(w.isKeyWindow && w.rootViewController) { window = w; break; }
            if(!window && w.rootViewController && !w.hidden) window = w;
        }
        if(window.isKeyWindow) break;
    }
    UIViewController *vc = window.rootViewController;
    while(vc.presentedViewController && !vc.presentedViewController.isBeingDismissed) {
        vc = vc.presentedViewController;
    }
    return vc;
}

// Callbacks waiting for the prompt of each permission (main queue only).
static NSMutableDictionary<NSString *, NSMutableArray *> *LCPermPending;

static void LCPermFinish(NSString *perm, BOOL allowed) {
    NSArray *callbacks = LCPermPending[perm];
    [LCPermPending removeObjectForKey:perm];
    for(void (^callback)(BOOL) in callbacks) callback(allowed);
}

static void LCPermPresent(NSString *perm, int attempt) {
    UIViewController *vc = LCPermTopViewController();
    if(!vc) {
        // the app has no window yet (very early in launch): try again shortly
        if(attempt < 40) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                LCPermPresent(perm, attempt + 1);
            });
        } else {
            LCPermFinish(perm, NO);    // never shown: deny this time, ask again next time
        }
        return;
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:LCPermTitle(perm)
        message:@"LiveContainer is asking for this app. You can change this later in LiveContainer → Settings → App Permissions."
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Don’t Allow" style:UIAlertActionStyleCancel handler:^(UIAlertAction *action) {
        LCPermSet(perm, LCPermDeny);
        LCPermFinish(perm, NO);
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Allow" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        LCPermSet(perm, LCPermAllow);
        LCPermFinish(perm, YES);
    }]];
    [vc presentViewController:alert animated:YES completion:nil];
}

// Calls done(allowed) on the main queue, asking the user first if needed.
static void LCPermRequest(NSString *perm, void (^done)(BOOL allowed)) {
    dispatch_async(dispatch_get_main_queue(), ^{
        LCPermDecision decision = LCPermGet(perm);
        if(decision != LCPermAsk) {
            done(decision == LCPermAllow);
            return;
        }
        if(!LCPermPending) LCPermPending = [NSMutableDictionary new];
        NSMutableArray *waiting = LCPermPending[perm];
        if(waiting) {
            [waiting addObject:[done copy]];   // a prompt for this permission is already up
            return;
        }
        LCPermPending[perm] = [NSMutableArray arrayWithObject:[done copy]];
        LCPermPresent(perm, 0);
    });
}

// For calls that must answer right away (no completion handler): if the app
// hasn't been asked yet, start the prompt so the next try can work.
static BOOL LCPermCheckNow(NSString *perm) {
    LCPermDecision decision = LCPermGet(perm);
    if(decision == LCPermAsk) LCPermRequest(perm, ^(BOOL allowed) {});
    return decision == LCPermAllow;
}

#pragma mark - Hook helper

// Replaces a method with a block and returns the implementation to call for
// the original behaviour (the superclass one if the method was inherited).
static IMP LCPermHook(Class cls, SEL sel, BOOL classMethod, id block) {
    if(!cls) return NULL;
    Class target = classMethod ? object_getClass(cls) : cls;
    Method method = class_getInstanceMethod(target, sel);
    if(!method) return NULL;
    IMP original = method_getImplementation(method);
    IMP previous = class_replaceMethod(target, sel, imp_implementationWithBlock(block), method_getTypeEncoding(method));
    return previous ?: original;
}

static NSError *LCPermError(NSString *domain, NSInteger code, NSString *perm) {
    return [NSError errorWithDomain:domain code:code userInfo:@{
        NSLocalizedDescriptionKey: [NSString stringWithFormat:@"Access to %@ isn't allowed for this app (LiveContainer → Settings → App Permissions).", perm],
    }];
}

#pragma mark - Location (CoreLocation)

// changed: tell the delegate the authorization changed (after a prompt).
// failed: report "denied" to a location request. Never both from a request the
// app makes while already denied, so an app retrying from its delegate can't loop.
static void LCPermLocationNotify(id manager, BOOL changed, BOOL failed) {
    dispatch_async(dispatch_get_main_queue(), ^{
        id delegate = ((id (*)(id, SEL))objc_msgSend)(manager, @selector(delegate));
        if(!delegate) return;
        SEL changedSel = NSSelectorFromString(@"locationManagerDidChangeAuthorization:");
        SEL changedOld = NSSelectorFromString(@"locationManager:didChangeAuthorizationStatus:");
        if(!changed) {
            // only the failure below
        } else if([delegate respondsToSelector:changedSel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(delegate, changedSel, manager);
        } else if([delegate respondsToSelector:changedOld]) {
            int status = ((int (*)(id, SEL))objc_msgSend)(manager, @selector(authorizationStatus));
            ((void (*)(id, SEL, id, int))objc_msgSend)(delegate, changedOld, manager, status);
        }
        SEL failedSel = NSSelectorFromString(@"locationManager:didFailWithError:");
        if(failed && [delegate respondsToSelector:failedSel]) {
            // kCLErrorDenied = 1
            ((void (*)(id, SEL, id, id))objc_msgSend)(delegate, failedSel, manager, LCPermError(@"kCLErrorDomain", 1, @"your location"));
        }
    });
}

static void LCPermHookLocation(void) {
    Class cls = NSClassFromString(@"CLLocationManager");
    if(!cls) return;

    // status: 0 not determined, 2 denied, otherwise LiveContainer's real status
    __block IMP origStatus = LCPermHook(cls, @selector(authorizationStatus), NO, ^int(id self) {
        LCPermDecision d = LCPermGet(LCPermLocation);
        if(d == LCPermAsk) return 0;
        if(d == LCPermDeny) return 2;
        return ((int (*)(id, SEL))origStatus)(self, @selector(authorizationStatus));
    });
    __block IMP origClassStatus = LCPermHook(cls, @selector(authorizationStatus), YES, ^int(id self) {
        LCPermDecision d = LCPermGet(LCPermLocation);
        if(d == LCPermAsk) return 0;
        if(d == LCPermDeny) return 2;
        return ((int (*)(id, SEL))origClassStatus)(self, @selector(authorizationStatus));
    });

    for(NSString *name in @[@"requestWhenInUseAuthorization", @"requestAlwaysAuthorization"]) {
        SEL sel = NSSelectorFromString(name);
        __block IMP orig = LCPermHook(cls, sel, NO, ^(id self) {
            LCPermDecision d = LCPermGet(LCPermLocation);
            if(d == LCPermAllow) {
                ((void (*)(id, SEL))orig)(self, sel);
                return;
            }
            if(d == LCPermDeny) return;   // like iOS: asking again after "Don't Allow" does nothing
            LCPermRequest(LCPermLocation, ^(BOOL allowed) {
                if(allowed) ((void (*)(id, SEL))orig)(self, sel);
                // iOS won't report a change if LiveContainer already had access
                LCPermLocationNotify(self, YES, NO);
            });
        });
    }

    for(NSString *name in @[@"startUpdatingLocation", @"requestLocation", @"startMonitoringSignificantLocationChanges", @"startMonitoringVisits"]) {
        SEL sel = NSSelectorFromString(name);
        __block IMP orig = LCPermHook(cls, sel, NO, ^(id self) {
            LCPermDecision d = LCPermGet(LCPermLocation);
            if(d == LCPermAllow) {
                ((void (*)(id, SEL))orig)(self, sel);
                return;
            }
            if(d == LCPermDeny) {
                LCPermLocationNotify(self, NO, YES);
                return;
            }
            LCPermRequest(LCPermLocation, ^(BOOL allowed) {
                if(allowed) ((void (*)(id, SEL))orig)(self, sel);
                LCPermLocationNotify(self, YES, !allowed);
            });
        });
    }
    for(NSString *name in @[@"startMonitoringForRegion:", @"requestStateForRegion:"]) {
        SEL sel = NSSelectorFromString(name);
        __block IMP orig = LCPermHook(cls, sel, NO, ^(id self, id region) {
            LCPermDecision d = LCPermGet(LCPermLocation);
            if(d == LCPermAllow) {
                ((void (*)(id, SEL, id))orig)(self, sel, region);
                return;
            }
            if(d == LCPermDeny) {
                LCPermLocationNotify(self, NO, YES);
                return;
            }
            LCPermRequest(LCPermLocation, ^(BOOL allowed) {
                if(allowed) ((void (*)(id, SEL, id))orig)(self, sel, region);
                LCPermLocationNotify(self, YES, !allowed);
            });
        });
    }

    __block IMP origLocation = LCPermHook(cls, @selector(location), NO, ^id(id self) {
        if(!LCPermAllowed(LCPermLocation)) return nil;
        return ((id (*)(id, SEL))origLocation)(self, @selector(location));
    });
}

#pragma mark - Camera and microphone (AVFoundation)

static NSString *LCPermForMediaType(NSString *mediaType) {
    if([mediaType isEqualToString:@"vide"]) return LCPermCamera;      // AVMediaTypeVideo
    if([mediaType isEqualToString:@"soun"]) return LCPermMicrophone;  // AVMediaTypeAudio
    return nil;
}

static void LCPermHookAVCapture(void) {
    Class device = NSClassFromString(@"AVCaptureDevice");
    if(device) {
        SEL statusSel = NSSelectorFromString(@"authorizationStatusForMediaType:");
        __block IMP origStatus = LCPermHook(device, statusSel, YES, ^NSInteger(id self, NSString *mediaType) {
            NSString *perm = LCPermForMediaType(mediaType);
            if(perm) {
                LCPermDecision d = LCPermGet(perm);
                if(d == LCPermAsk) return 0;    // not determined
                if(d == LCPermDeny) return 2;   // denied
            }
            return ((NSInteger (*)(id, SEL, NSString *))origStatus)(self, statusSel, mediaType);
        });
        SEL requestSel = NSSelectorFromString(@"requestAccessForMediaType:completionHandler:");
        __block IMP origRequest = LCPermHook(device, requestSel, YES, ^(id self, NSString *mediaType, void (^handler)(BOOL)) {
            NSString *perm = LCPermForMediaType(mediaType);
            if(!perm || LCPermGet(perm) == LCPermAllow) {
                ((void (*)(id, SEL, NSString *, id))origRequest)(self, requestSel, mediaType, handler);
                return;
            }
            LCPermRequest(perm, ^(BOOL allowed) {
                if(allowed) {
                    ((void (*)(id, SEL, NSString *, id))origRequest)(self, requestSel, mediaType, handler);
                } else if(handler) {
                    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ handler(NO); });
                }
            });
        });
    }

    // Opening the camera or microphone for capture.
    Class input = NSClassFromString(@"AVCaptureDeviceInput");
    if(input) {
        NSString *(^permForDevice)(id) = ^NSString *(id dev) {
            SEL has = NSSelectorFromString(@"hasMediaType:");
            if(![dev respondsToSelector:has]) return nil;
            if(((BOOL (*)(id, SEL, NSString *))objc_msgSend)(dev, has, @"vide")) return LCPermCamera;
            if(((BOOL (*)(id, SEL, NSString *))objc_msgSend)(dev, has, @"soun")) return LCPermMicrophone;
            return nil;
        };
        SEL makeSel = NSSelectorFromString(@"deviceInputWithDevice:error:");
        __block IMP origMake = LCPermHook(input, makeSel, YES, ^id(id self, id dev, NSError **error) {
            NSString *perm = permForDevice(dev);
            if(perm && !LCPermCheckNow(perm)) {
                // AVErrorApplicationIsNotAuthorizedToUseDevice = -11852
                if(error) *error = LCPermError(@"AVFoundationErrorDomain", -11852, perm);
                return nil;
            }
            return ((id (*)(id, SEL, id, NSError **))origMake)(self, makeSel, dev, error);
        });
        SEL initSel = NSSelectorFromString(@"initWithDevice:error:");
        __block IMP origInit = LCPermHook(input, initSel, NO, ^id(id self, id dev, NSError **error) {
            NSString *perm = permForDevice(dev);
            if(perm && !LCPermCheckNow(perm)) {
                if(error) *error = LCPermError(@"AVFoundationErrorDomain", -11852, perm);
                return nil;
            }
            return ((id (*)(id, SEL, id, NSError **))origInit)(self, initSel, dev, error);
        });
    }
}

// AVAudioSessionRecordPermission / AVAudioApplicationRecordPermission values
static const NSUInteger LCRecordUndetermined = 0x756e6474; // 'undt'
static const NSUInteger LCRecordDenied = 0x64656e79;      // 'deny'

static void LCPermHookAudio(void) {
    for(NSString *className in @[@"AVAudioSession", @"AVAudioApplication"]) {
        Class cls = NSClassFromString(className);
        if(!cls) continue;
        SEL statusSel = NSSelectorFromString(@"recordPermission");
        __block IMP origStatus = LCPermHook(cls, statusSel, NO, ^NSUInteger(id self) {
            LCPermDecision d = LCPermGet(LCPermMicrophone);
            if(d == LCPermAsk) return LCRecordUndetermined;
            if(d == LCPermDeny) return LCRecordDenied;
            return ((NSUInteger (*)(id, SEL))origStatus)(self, statusSel);
        });
    }

    Class session = NSClassFromString(@"AVAudioSession");
    if(session) {
        SEL sel = NSSelectorFromString(@"requestRecordPermission:");
        __block IMP orig = LCPermHook(session, sel, NO, ^(id self, void (^handler)(BOOL)) {
            if(LCPermGet(LCPermMicrophone) == LCPermAllow) {
                ((void (*)(id, SEL, id))orig)(self, sel, handler);
                return;
            }
            LCPermRequest(LCPermMicrophone, ^(BOOL allowed) {
                if(allowed) ((void (*)(id, SEL, id))orig)(self, sel, handler);
                else if(handler) dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ handler(NO); });
            });
        });
    }
    Class application = NSClassFromString(@"AVAudioApplication");
    if(application) {
        SEL sel = NSSelectorFromString(@"requestRecordPermissionWithCompletionHandler:");
        __block IMP orig = LCPermHook(application, sel, YES, ^(id self, void (^handler)(BOOL)) {
            if(LCPermGet(LCPermMicrophone) == LCPermAllow) {
                ((void (*)(id, SEL, id))orig)(self, sel, handler);
                return;
            }
            LCPermRequest(LCPermMicrophone, ^(BOOL allowed) {
                if(allowed) ((void (*)(id, SEL, id))orig)(self, sel, handler);
                else if(handler) dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ handler(NO); });
            });
        });
    }

    // Recording with AVAudioRecorder.
    Class recorder = NSClassFromString(@"AVAudioRecorder");
    if(recorder) {
        SEL recordSel = @selector(record);
        __block IMP origRecord = LCPermHook(recorder, recordSel, NO, ^BOOL(id self) {
            if(!LCPermCheckNow(LCPermMicrophone)) return NO;
            return ((BOOL (*)(id, SEL))origRecord)(self, recordSel);
        });
        SEL durationSel = NSSelectorFromString(@"recordForDuration:");
        __block IMP origDuration = LCPermHook(recorder, durationSel, NO, ^BOOL(id self, NSTimeInterval duration) {
            if(!LCPermCheckNow(LCPermMicrophone)) return NO;
            return ((BOOL (*)(id, SEL, NSTimeInterval))origDuration)(self, durationSel, duration);
        });
        SEL atTimeSel = NSSelectorFromString(@"recordAtTime:");
        __block IMP origAtTime = LCPermHook(recorder, atTimeSel, NO, ^BOOL(id self, NSTimeInterval time) {
            if(!LCPermCheckNow(LCPermMicrophone)) return NO;
            return ((BOOL (*)(id, SEL, NSTimeInterval))origAtTime)(self, atTimeSel, time);
        });
    }
}

#pragma mark - Photos (PhotoKit)

static void LCPermHookPhotos(void) {
    Class library = NSClassFromString(@"PHPhotoLibrary");
    if(!library) return;

    SEL statusSel = NSSelectorFromString(@"authorizationStatus");
    __block IMP origStatus = LCPermHook(library, statusSel, YES, ^NSInteger(id self) {
        LCPermDecision d = LCPermGet(LCPermPhotos);
        if(d == LCPermAsk) return 0;
        if(d == LCPermDeny) return 2;
        return ((NSInteger (*)(id, SEL))origStatus)(self, statusSel);
    });
    SEL levelStatusSel = NSSelectorFromString(@"authorizationStatusForAccessLevel:");
    __block IMP origLevelStatus = LCPermHook(library, levelStatusSel, YES, ^NSInteger(id self, NSInteger level) {
        LCPermDecision d = LCPermGet(LCPermPhotos);
        if(d == LCPermAsk) return 0;
        if(d == LCPermDeny) return 2;
        return ((NSInteger (*)(id, SEL, NSInteger))origLevelStatus)(self, levelStatusSel, level);
    });
    SEL requestSel = NSSelectorFromString(@"requestAuthorization:");
    __block IMP origRequest = LCPermHook(library, requestSel, YES, ^(id self, void (^handler)(NSInteger)) {
        if(LCPermGet(LCPermPhotos) == LCPermAllow) {
            ((void (*)(id, SEL, id))origRequest)(self, requestSel, handler);
            return;
        }
        LCPermRequest(LCPermPhotos, ^(BOOL allowed) {
            if(allowed) ((void (*)(id, SEL, id))origRequest)(self, requestSel, handler);
            else if(handler) dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ handler(2); });
        });
    });
    SEL levelRequestSel = NSSelectorFromString(@"requestAuthorizationForAccessLevel:handler:");
    __block IMP origLevelRequest = LCPermHook(library, levelRequestSel, YES, ^(id self, NSInteger level, void (^handler)(NSInteger)) {
        if(LCPermGet(LCPermPhotos) == LCPermAllow) {
            ((void (*)(id, SEL, NSInteger, id))origLevelRequest)(self, levelRequestSel, level, handler);
            return;
        }
        LCPermRequest(LCPermPhotos, ^(BOOL allowed) {
            if(allowed) ((void (*)(id, SEL, NSInteger, id))origLevelRequest)(self, levelRequestSel, level, handler);
            else if(handler) dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ handler(2); });
        });
    });

    // Saving or changing photos.
    SEL changesSel = NSSelectorFromString(@"performChanges:completionHandler:");
    __block IMP origChanges = LCPermHook(library, changesSel, NO, ^(id self, id changes, void (^handler)(BOOL, NSError *)) {
        if(LCPermGet(LCPermPhotos) == LCPermAllow) {
            ((void (*)(id, SEL, id, id))origChanges)(self, changesSel, changes, handler);
            return;
        }
        LCPermRequest(LCPermPhotos, ^(BOOL allowed) {
            if(allowed) {
                ((void (*)(id, SEL, id, id))origChanges)(self, changesSel, changes, handler);
            } else if(handler) {
                // PHPhotosErrorAccessUserDenied = 3311
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ handler(NO, LCPermError(@"PHPhotosErrorDomain", 3311, @"your photos")); });
            }
        });
    });
    SEL waitSel = NSSelectorFromString(@"performChangesAndWait:error:");
    __block IMP origWait = LCPermHook(library, waitSel, NO, ^BOOL(id self, id changes, NSError **error) {
        if(!LCPermCheckNow(LCPermPhotos)) {
            if(error) *error = LCPermError(@"PHPhotosErrorDomain", 3311, @"your photos");
            return NO;
        }
        return ((BOOL (*)(id, SEL, id, NSError **))origWait)(self, waitSel, changes, error);
    });

    // Reading the library: fetches come back empty.
    Class asset = NSClassFromString(@"PHAsset");
    if(asset) {
        SEL emptySel = NSSelectorFromString(@"fetchAssetsWithLocalIdentifiers:options:");
        __block IMP origByIds = LCPermHook(asset, emptySel, YES, ^id(id self, NSArray *ids, id options) {
            if(!LCPermCheckNow(LCPermPhotos)) ids = @[];
            return ((id (*)(id, SEL, id, id))origByIds)(self, emptySel, ids, options);
        });
        id (^empty)(id) = ^id(id self) {
            return ((id (*)(id, SEL, id, id))origByIds)(self, emptySel, @[], nil);
        };
        SEL s1 = NSSelectorFromString(@"fetchAssetsWithOptions:");
        __block IMP o1 = LCPermHook(asset, s1, YES, ^id(id self, id options) {
            if(!LCPermCheckNow(LCPermPhotos)) return empty(self);
            return ((id (*)(id, SEL, id))o1)(self, s1, options);
        });
        SEL s2 = NSSelectorFromString(@"fetchAssetsWithMediaType:options:");
        __block IMP o2 = LCPermHook(asset, s2, YES, ^id(id self, NSInteger type, id options) {
            if(!LCPermCheckNow(LCPermPhotos)) return empty(self);
            return ((id (*)(id, SEL, NSInteger, id))o2)(self, s2, type, options);
        });
        SEL s3 = NSSelectorFromString(@"fetchAssetsInAssetCollection:options:");
        __block IMP o3 = LCPermHook(asset, s3, YES, ^id(id self, id collection, id options) {
            if(!LCPermCheckNow(LCPermPhotos)) return empty(self);
            return ((id (*)(id, SEL, id, id))o3)(self, s3, collection, options);
        });
        SEL s4 = NSSelectorFromString(@"fetchKeyAssetsInAssetCollection:options:");
        __block IMP o4 = LCPermHook(asset, s4, YES, ^id(id self, id collection, id options) {
            if(!LCPermCheckNow(LCPermPhotos)) return empty(self);
            return ((id (*)(id, SEL, id, id))o4)(self, s4, collection, options);
        });
    }
    Class collection = NSClassFromString(@"PHAssetCollection");
    if(collection) {
        SEL emptySel = NSSelectorFromString(@"fetchAssetCollectionsWithLocalIdentifiers:options:");
        __block IMP origByIds = LCPermHook(collection, emptySel, YES, ^id(id self, NSArray *ids, id options) {
            if(!LCPermCheckNow(LCPermPhotos)) ids = @[];
            return ((id (*)(id, SEL, id, id))origByIds)(self, emptySel, ids, options);
        });
        SEL s1 = NSSelectorFromString(@"fetchAssetCollectionsWithType:subtype:options:");
        __block IMP o1 = LCPermHook(collection, s1, YES, ^id(id self, NSInteger type, NSInteger subtype, id options) {
            if(!LCPermCheckNow(LCPermPhotos)) return ((id (*)(id, SEL, id, id))origByIds)(self, emptySel, @[], nil);
            return ((id (*)(id, SEL, NSInteger, NSInteger, id))o1)(self, s1, type, subtype, options);
        });
    }
}

#pragma mark - Contacts

static void LCPermHookContacts(void) {
    Class store = NSClassFromString(@"CNContactStore");
    if(!store) return;
    // CNErrorCodeAuthorizationDenied = 100
    NSError *(^denied)(void) = ^NSError *{ return LCPermError(@"CNErrorDomain", 100, @"your contacts"); };

    SEL statusSel = NSSelectorFromString(@"authorizationStatusForEntityType:");
    __block IMP origStatus = LCPermHook(store, statusSel, YES, ^NSInteger(id self, NSInteger type) {
        LCPermDecision d = LCPermGet(LCPermContacts);
        if(d == LCPermAsk) return 0;
        if(d == LCPermDeny) return 2;
        return ((NSInteger (*)(id, SEL, NSInteger))origStatus)(self, statusSel, type);
    });
    SEL requestSel = NSSelectorFromString(@"requestAccessForEntityType:completionHandler:");
    __block IMP origRequest = LCPermHook(store, requestSel, NO, ^(id self, NSInteger type, void (^handler)(BOOL, NSError *)) {
        if(LCPermGet(LCPermContacts) == LCPermAllow) {
            ((void (*)(id, SEL, NSInteger, id))origRequest)(self, requestSel, type, handler);
            return;
        }
        LCPermRequest(LCPermContacts, ^(BOOL allowed) {
            if(allowed) ((void (*)(id, SEL, NSInteger, id))origRequest)(self, requestSel, type, handler);
            else if(handler) dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ handler(NO, denied()); });
        });
    });

    SEL s1 = NSSelectorFromString(@"unifiedContactsMatchingPredicate:keysToFetch:error:");
    __block IMP o1 = LCPermHook(store, s1, NO, ^id(id self, id predicate, id keys, NSError **error) {
        if(!LCPermCheckNow(LCPermContacts)) { if(error) *error = denied(); return nil; }
        return ((id (*)(id, SEL, id, id, NSError **))o1)(self, s1, predicate, keys, error);
    });
    SEL s2 = NSSelectorFromString(@"unifiedContactWithIdentifier:keysToFetch:error:");
    __block IMP o2 = LCPermHook(store, s2, NO, ^id(id self, id identifier, id keys, NSError **error) {
        if(!LCPermCheckNow(LCPermContacts)) { if(error) *error = denied(); return nil; }
        return ((id (*)(id, SEL, id, id, NSError **))o2)(self, s2, identifier, keys, error);
    });
    SEL s3 = NSSelectorFromString(@"enumerateContactsWithFetchRequest:error:usingBlock:");
    __block IMP o3 = LCPermHook(store, s3, NO, ^BOOL(id self, id request, NSError **error, id block) {
        if(!LCPermCheckNow(LCPermContacts)) { if(error) *error = denied(); return NO; }
        return ((BOOL (*)(id, SEL, id, NSError **, id))o3)(self, s3, request, error, block);
    });
    SEL s4 = NSSelectorFromString(@"containersMatchingPredicate:error:");
    __block IMP o4 = LCPermHook(store, s4, NO, ^id(id self, id predicate, NSError **error) {
        if(!LCPermCheckNow(LCPermContacts)) { if(error) *error = denied(); return nil; }
        return ((id (*)(id, SEL, id, NSError **))o4)(self, s4, predicate, error);
    });
    SEL s5 = NSSelectorFromString(@"groupsMatchingPredicate:error:");
    __block IMP o5 = LCPermHook(store, s5, NO, ^id(id self, id predicate, NSError **error) {
        if(!LCPermCheckNow(LCPermContacts)) { if(error) *error = denied(); return nil; }
        return ((id (*)(id, SEL, id, NSError **))o5)(self, s5, predicate, error);
    });
    SEL s6 = NSSelectorFromString(@"executeSaveRequest:error:");
    __block IMP o6 = LCPermHook(store, s6, NO, ^BOOL(id self, id request, NSError **error) {
        if(!LCPermCheckNow(LCPermContacts)) { if(error) *error = denied(); return NO; }
        return ((BOOL (*)(id, SEL, id, NSError **))o6)(self, s6, request, error);
    });
}

#pragma mark - Calendars and reminders (EventKit)

static NSString *LCPermForEntity(NSInteger type) {
    return type == 1 ? LCPermReminders : LCPermCalendar;   // EKEntityTypeEvent 0, EKEntityTypeReminder 1
}

static void LCPermHookEventKit(void) {
    Class store = NSClassFromString(@"EKEventStore");
    if(!store) return;
    // EKErrorEventStoreNotAuthorized = 29
    NSError *(^denied)(NSString *) = ^NSError *(NSString *perm) { return LCPermError(@"EKErrorDomain", 29, perm); };

    SEL statusSel = NSSelectorFromString(@"authorizationStatusForEntityType:");
    __block IMP origStatus = LCPermHook(store, statusSel, YES, ^NSInteger(id self, NSInteger type) {
        LCPermDecision d = LCPermGet(LCPermForEntity(type));
        if(d == LCPermAsk) return 0;
        if(d == LCPermDeny) return 2;
        return ((NSInteger (*)(id, SEL, NSInteger))origStatus)(self, statusSel, type);
    });

    SEL oldRequestSel = NSSelectorFromString(@"requestAccessToEntityType:completion:");
    __block IMP origOldRequest = LCPermHook(store, oldRequestSel, NO, ^(id self, NSInteger type, void (^handler)(BOOL, NSError *)) {
        NSString *perm = LCPermForEntity(type);
        if(LCPermGet(perm) == LCPermAllow) {
            ((void (*)(id, SEL, NSInteger, id))origOldRequest)(self, oldRequestSel, type, handler);
            return;
        }
        LCPermRequest(perm, ^(BOOL allowed) {
            if(allowed) ((void (*)(id, SEL, NSInteger, id))origOldRequest)(self, oldRequestSel, type, handler);
            else if(handler) dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ handler(NO, denied(perm)); });
        });
    });
    NSDictionary<NSString *, NSString *> *requests = @{
        @"requestFullAccessToEventsWithCompletion:": LCPermCalendar,
        @"requestWriteOnlyAccessToEventsWithCompletion:": LCPermCalendar,
        @"requestFullAccessToRemindersWithCompletion:": LCPermReminders,
    };
    [requests enumerateKeysAndObjectsUsingBlock:^(NSString *name, NSString *perm, BOOL *stop) {
        SEL sel = NSSelectorFromString(name);
        __block IMP orig = LCPermHook(store, sel, NO, ^(id self, void (^handler)(BOOL, NSError *)) {
            if(LCPermGet(perm) == LCPermAllow) {
                ((void (*)(id, SEL, id))orig)(self, sel, handler);
                return;
            }
            LCPermRequest(perm, ^(BOOL allowed) {
                if(allowed) ((void (*)(id, SEL, id))orig)(self, sel, handler);
                else if(handler) dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ handler(NO, denied(perm)); });
            });
        });
    }];

    SEL calendarsSel = NSSelectorFromString(@"calendarsForEntityType:");
    __block IMP origCalendars = LCPermHook(store, calendarsSel, NO, ^id(id self, NSInteger type) {
        if(!LCPermCheckNow(LCPermForEntity(type))) return @[];
        return ((id (*)(id, SEL, NSInteger))origCalendars)(self, calendarsSel, type);
    });
    SEL eventsSel = NSSelectorFromString(@"eventsMatchingPredicate:");
    __block IMP origEvents = LCPermHook(store, eventsSel, NO, ^id(id self, id predicate) {
        if(!LCPermCheckNow(LCPermCalendar)) return @[];
        return ((id (*)(id, SEL, id))origEvents)(self, eventsSel, predicate);
    });
    SEL enumerateSel = NSSelectorFromString(@"enumerateEventsMatchingPredicate:usingBlock:");
    __block IMP origEnumerate = LCPermHook(store, enumerateSel, NO, ^(id self, id predicate, id block) {
        if(!LCPermCheckNow(LCPermCalendar)) return;
        ((void (*)(id, SEL, id, id))origEnumerate)(self, enumerateSel, predicate, block);
    });
    SEL remindersSel = NSSelectorFromString(@"fetchRemindersMatchingPredicate:completion:");
    __block IMP origReminders = LCPermHook(store, remindersSel, NO, ^id(id self, id predicate, void (^handler)(NSArray *)) {
        if(!LCPermCheckNow(LCPermReminders)) {
            if(handler) dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ handler(@[]); });
            return nil;
        }
        return ((id (*)(id, SEL, id, id))origReminders)(self, remindersSel, predicate, handler);
    });
    SEL saveEventSel = NSSelectorFromString(@"saveEvent:span:commit:error:");
    __block IMP origSaveEvent = LCPermHook(store, saveEventSel, NO, ^BOOL(id self, id event, NSInteger span, BOOL commit, NSError **error) {
        if(!LCPermCheckNow(LCPermCalendar)) { if(error) *error = denied(LCPermCalendar); return NO; }
        return ((BOOL (*)(id, SEL, id, NSInteger, BOOL, NSError **))origSaveEvent)(self, saveEventSel, event, span, commit, error);
    });
    SEL saveReminderSel = NSSelectorFromString(@"saveReminder:commit:error:");
    __block IMP origSaveReminder = LCPermHook(store, saveReminderSel, NO, ^BOOL(id self, id reminder, BOOL commit, NSError **error) {
        if(!LCPermCheckNow(LCPermReminders)) { if(error) *error = denied(LCPermReminders); return NO; }
        return ((BOOL (*)(id, SEL, id, BOOL, NSError **))origSaveReminder)(self, saveReminderSel, reminder, commit, error);
    });
}

#pragma mark - Tracking (App Tracking Transparency, advertising ID)

static void LCPermHookTracking(void) {
    Class manager = NSClassFromString(@"ATTrackingManager");
    if(manager) {
        SEL statusSel = NSSelectorFromString(@"trackingAuthorizationStatus");
        __block IMP origStatus = LCPermHook(manager, statusSel, YES, ^NSUInteger(id self) {
            LCPermDecision d = LCPermGet(LCPermTracking);
            if(d == LCPermAsk) return 0;
            if(d == LCPermDeny) return 2;
            return ((NSUInteger (*)(id, SEL))origStatus)(self, statusSel);
        });
        SEL requestSel = NSSelectorFromString(@"requestTrackingAuthorizationWithCompletionHandler:");
        __block IMP origRequest = LCPermHook(manager, requestSel, YES, ^(id self, void (^handler)(NSUInteger)) {
            if(LCPermGet(LCPermTracking) == LCPermAllow) {
                ((void (*)(id, SEL, id))origRequest)(self, requestSel, handler);
                return;
            }
            LCPermRequest(LCPermTracking, ^(BOOL allowed) {
                if(allowed) ((void (*)(id, SEL, id))origRequest)(self, requestSel, handler);
                else if(handler) dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ handler(2); });
            });
        });
    }
    Class identifiers = NSClassFromString(@"ASIdentifierManager");
    if(identifiers) {
        SEL idSel = NSSelectorFromString(@"advertisingIdentifier");
        __block IMP origId = LCPermHook(identifiers, idSel, NO, ^id(id self) {
            if(!LCPermAllowed(LCPermTracking)) return [[NSUUID alloc] initWithUUIDString:@"00000000-0000-0000-0000-000000000000"];
            return ((id (*)(id, SEL))origId)(self, idSel);
        });
    }
}

#pragma mark - Setup

typedef struct {
    const char *className;
    void (*install)(void);
    BOOL done;
} LCPermGroup;

static LCPermGroup LCPermGroups[] = {
    { "CLLocationManager", LCPermHookLocation, NO },
    { "AVCaptureDevice", LCPermHookAVCapture, NO },
    { "AVAudioSession", LCPermHookAudio, NO },
    { "PHPhotoLibrary", LCPermHookPhotos, NO },
    { "CNContactStore", LCPermHookContacts, NO },
    { "EKEventStore", LCPermHookEventKit, NO },
    { "ATTrackingManager", LCPermHookTracking, NO },
};

static os_unfair_lock LCPermHookLock = OS_UNFAIR_LOCK_INIT;

// Hooks each framework once, when its classes exist.
static void LCPermInstallHooks(void) {
    os_unfair_lock_lock(&LCPermHookLock);
    for(size_t i = 0; i < sizeof(LCPermGroups) / sizeof(LCPermGroups[0]); i++) {
        if(LCPermGroups[i].done || !objc_getClass(LCPermGroups[i].className)) continue;
        LCPermGroups[i].done = YES;
        LCPermGroups[i].install();
    }
    os_unfair_lock_unlock(&LCPermHookLock);
}

static void LCPermImageAdded(const struct mach_header *header, intptr_t slide) {
    // Not from inside dyld's callback: hook on the main queue once the image is ready.
    static volatile int32_t scheduled = 0;
    if(!__sync_bool_compare_and_swap(&scheduled, 0, 1)) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        scheduled = 0;
        LCPermInstallHooks();
    });
}

__attribute__((constructor))
static void LCGuestPermissionsInit(void) {
    if(!LCPermEnabled()) return;
    LCPermInstallHooks();
    _dyld_register_func_for_add_image(LCPermImageAdded);
}
