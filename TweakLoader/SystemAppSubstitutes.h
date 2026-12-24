// Shared by SystemAppSubstitutes.m, SystemStandIns.m and UIKit+GuestHooks.m.
@import Foundation;

// Adds a line to this app's log (App settings → Stand-In Log in Union).
void LCStandInLog(const char *format, ...) __attribute__((format(printf, 1, 2)));
// The same, but only the first time `key` is seen.
void LCStandInLogOnce(const char *key, const char *format, ...) __attribute__((format(printf, 2, 3)));

void LCNoteOnMain(void (^block)(void));
// Whether an address is in the guest app's own code.
bool LCIsGuestImage(const void *address);
// Sends the guest app's calls to `function` to `replacement`.
void LCReplaceFunction(void *function, void *replacement);
// Up to three buttons. `answer` gets the button's index, or -1 without an answer.
void LCAskUser(NSString *title, NSString *message, NSArray<NSString *> *buttons, void (^answer)(NSInteger index));

// The apps in Union an app may know about: folder path -> { id, name, version, build, executable }.
NSDictionary<NSString *, NSDictionary *> *LCUnionApps(void);
// This iPhone's apps as saved by Union, by bundle ID. Empty unless this app's stand-ins are on.
NSDictionary<NSString *, NSDictionary *> *LCDeviceApps(void);

// itms-services:// and the install links of SideStore, AltStore and TrollStore.
BOOL LCIsInstallLink(NSURL *url);
// Offers to let Union do the install. NO: not an install link, open it as usual.
BOOL LCHandleInstallLink(NSURL *url, void (^completion)(BOOL));
