//
//  CodeSigner.h
//  codesign
//
//  Created by s s on 1/15/26.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface SecuritySigner : NSObject
+ (NSProgress *)signWithAppURL:(NSURL *)appURL key:(nullable NSData *)key pass:(nullable NSString *)pass completionHandler:(void (^)(BOOL success, NSError * _Nullable error))completionHandler;
+ (NSProgress *)signWithFileURLs:(NSArray<NSURL *> *)fileURLs key:(nullable NSData *)key pass:(nullable NSString *)pass completionHandler:(void (^)(BOOL success, NSError * _Nullable error))completionHandler;
+ (BOOL)adhocSignMachOAtPath:(NSURL *)fileURL bundleId:(nullable NSString *)bundleId entitlementData:(NSData *)entitlementData;
// Sign a .app for installation on the Home Screen with an imported certificate
// (.p12) and provisioning profile: re-signs nested frameworks/extensions/dylibs
// deepest-first, embeds the profile, and applies the profile's entitlements to
// the main executable, sealing the bundle. This is the Feather-style path that
// doesn't go through an Apple Account.
+ (NSProgress *)signAppForInstallAtURL:(NSURL *)appURL p12:(NSData *)p12 pass:(nullable NSString *)pass provisionData:(NSData *)provisionData completionHandler:(void (^)(BOOL success, NSError * _Nullable error))completionHandler NS_SWIFT_NAME(signAppForInstall(at:p12:pass:provision:completion:));
@end

@interface LCCertWrapper : NSObject
@property(nonatomic, readonly, nullable) NSString *organizationalUnit;
@property(nonatomic, readonly) NSDate *notValidAfter;
- (instancetype)init NS_UNAVAILABLE;
+ (nullable instancetype)certificateWithPKCS12Data:(nullable NSData *)data password:(nullable NSString *)password error:(NSError **)error;
- (BOOL)checkValidityWithError:(NSError **)error;
@end

NS_ASSUME_NONNULL_END
