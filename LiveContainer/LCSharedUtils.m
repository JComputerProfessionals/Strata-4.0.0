#import "LCSharedUtils.h"
#import "FoundationPrivate.h"
#import "UIKitPrivate.h"
#import "utils.h"
@import MachO;
#include <sys/sysctl.h>
#include <sys/file.h>
#include <fcntl.h>
#import <objc/message.h>

extern NSUserDefaults *lcUserDefaults;
extern NSString *lcAppUrlScheme;
extern NSBundle *lcMainBundle;
static int strataGuestDataFD = -1;
static NSExtension *strataHostHelper;

NSString* FBSOpenApplicationOptionKeyActivateAsClassic = @"__ActivateAsClassic";
NSString* FBSOpenApplicationOptionKeyPayloadURL = @"__PayloadURL";

@implementation LCSharedUtils

+ (void)strataStopHostJIT {
    if (strataHostHelper) { [strataHostHelper _kill:0]; strataHostHelper = nil; }
    NSUserDefaults *preferences = [[NSUserDefaults alloc] initWithSuiteName:self.appGroupID];
    [preferences removeObjectForKey:@"StrataJITVPNOwnerPID"];
    [preferences removeObjectForKey:@"StrataJITVPNActiveUntil"];
}

+ (void)strataReleaseGuestDataLease { if (strataGuestDataFD >= 0) { close(strataGuestDataFD); strataGuestDataFD = -1; } }

+ (NSString *)strataAcquireGuestDataLease:(NSString *)container {

    if (!container.length || ![container.lastPathComponent isEqualToString:container] || [container isEqualToString:@"."] || [container isEqualToString:@".."]) return @"Invalid guest data container.";
    NSURL *root = [self.appGroupPath URLByAppendingPathComponent:@"Library/StrataDataLocks"];
    if (!root || ![NSFileManager.defaultManager createDirectoryAtURL:root withIntermediateDirectories:YES attributes:nil error:nil]) return @"Cannot open the guest data lock directory.";
    NSURL *file = [root URLByAppendingPathComponent:[container stringByAppendingString:@".lock"]];
    int fd = open(file.fileSystemRepresentation, O_CREAT | O_RDWR | O_NOFOLLOW, 0600);
    if (fd < 0 || flock(fd, LOCK_SH | LOCK_NB) != 0) {
        if (fd >= 0) close(fd);
        return @"A backup, restore or file import is using this guest's data. Wait for it to finish before launching.";
    }
    if (strataGuestDataFD >= 0) close(strataGuestDataFD);
    strataGuestDataFD = fd; // Released automatically when this guest process exits.
    return nil;
}

// Status record for the host-process JIT route (also mirrored into Strata's diagnostics export).
static void StrataWriteHostJITStatus(NSURL *group, NSString *stage, NSString *message, int pid) {
    NSNumber *now = @(NSDate.date.timeIntervalSince1970);
    NSDictionary *files = @{
        @"Library/StrataHostJIT/last-status.json": @{@"schema":@1,@"mode":@"inProcess",@"targetPID":@(pid),@"stage":stage ?: @"unknown",@"message":message ?: @"",@"timestamp":now},
        @"Library/StrataDiagnostics/host-jit.json": @{@"schema":@1,@"pid":@(pid),@"executionMode":@"inProcess",@"codeSigningDebugged":@([stage isEqual:@"attached"] || [stage isEqual:@"completed"]),@"message":message ?: @"",@"sampledAt":now}
    };
    [files enumerateKeysAndObjectsUsingBlock:^(NSString *path, NSDictionary *object, BOOL *stop) {
        NSURL *file = [group URLByAppendingPathComponent:path];
        [NSFileManager.defaultManager createDirectoryAtURL:file.URLByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
        [[NSJSONSerialization dataWithJSONObject:object options:0 error:nil] writeToURL:file options:NSDataWritingAtomic error:nil];
    }];
}

static NSDictionary *StrataReadJITStatus(NSURL *url) {
    NSData *data = [NSData dataWithContentsOfURL:url];
    id object = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    return [object isKindOfClass:NSDictionary.class] ? object : nil;
}

// Host-process JIT: the guest runs in Strata's own process and the separate JITHelper
// extension attaches the debugger to it. Behaviour follows StrataJIT.ipa.
+ (NSString *)strataAttachHostJIT:(NSDictionary *)request {
    NSURL *root = self.appGroupID ? self.appGroupPath : nil;
    if (!root) return @"Host JIT cannot access the signed app group.";
    int pid = getpid();
    NSString *token = request[@"token"];
    NSURL *documents = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
    NSData *pairing = [NSData dataWithContentsOfURL:[documents URLByAppendingPathComponent:@"StrataJIT/pairingFile.plist"]];
    if (!pairing.length || pairing.length >= 2000000) {
        StrataWriteHostJITStatus(root, @"failed", @"Import the remote pairing record in JIT setup first.", pid);
        return @"Host JIT needs a valid imported remote pairing record.";
    }
    NSUserDefaults *preferences = [[NSUserDefaults alloc] initWithSuiteName:self.appGroupID];
    NSString *address = [preferences stringForKey:@"StrataJITDeviceAddress"] ?: @"10.7.0.1";
    NSInteger port = ([preferences stringForKey:@"StrataJITRemotePairPort"] ?: @"49152").integerValue;
    if (port < 1 || port > 65535) return @"Invalid JIT remote pairing port.";
    NSString *script = [request[@"script"] isKindOfClass:NSString.class] ? request[@"script"] : @"";
    if (!NSClassFromString(@"NSExtension") || !NSClassFromString(@"NSExtensionItem")) return @"The JIT extension API is unavailable in this process.";
    NSError *error = nil;
    strataHostHelper = [NSClassFromString(@"NSExtension") extensionWithIdentifier:[lcMainBundle.bundleIdentifier stringByAppendingString:@".JITHelper"] error:&error];
    if (!strataHostHelper) return error.localizedDescription ?: @"JITHelper extension is missing or could not start.";
    NSExtensionItem *item = [NSClassFromString(@"NSExtensionItem") new];
    item.userInfo = @{@"strataJIT":@YES,@"group":self.appGroupID,@"operation":@"enable",@"token":token,@"pid":@(pid),@"pairing":pairing,@"script":script,@"deviceAddress":address,@"remotePairPort":@(port)};
    // Strata 4.0 addition: stops the automatic VPN disconnect from cutting the attach short.
    [preferences setInteger:pid forKey:@"StrataJITVPNOwnerPID"];
    [preferences setDouble:NSDate.date.timeIntervalSince1970 + 180 forKey:@"StrataJITVPNActiveUntil"];
    StrataWriteHostJITStatus(root, @"starting", @"Launching separate helper for the relaunched host PID.", pid);
    [strataHostHelper beginExtensionRequestWithInputItems:@[item] completion:^(NSUUID *requestID) {}];

    NSURL *statusURL = [root URLByAppendingPathComponent:[NSString stringWithFormat:@"Library/StrataJIT/%@.json", token]];
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 180;
    NSString *lastMessage = nil;
    while (NSProcessInfo.processInfo.systemUptime < deadline) {
        unsigned int codeFlags = 0;
        if (csops(pid, 0, &codeFlags, sizeof(codeFlags)) == 0 && (codeFlags & CS_DEBUGGED)) {
            StrataWriteHostJITStatus(root, @"attached", @"Debugger attached to host PID; entering guest in-process.", pid);
            // The helper stays alive; keep recording its progress while the guest runs.
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                for (int i = 0; i < 1440; i++) {
                    NSDictionary *status = StrataReadJITStatus(statusURL);
                    if ([status[@"done"] boolValue]) {
                        StrataWriteHostJITStatus(root, [status[@"success"] boolValue] ? @"completed" : @"failed", status[@"message"] ?: @"JIT helper completed.", pid);
                        break;
                    }
                    [NSThread sleepForTimeInterval:0.25];
                }
            });
            return nil;
        }
        NSDictionary *status = StrataReadJITStatus(statusURL);
        NSString *message = [status[@"message"] isKindOfClass:NSString.class] ? status[@"message"] : nil;
        if (message.length && ![message isEqual:lastMessage]) {
            lastMessage = message;
            StrataWriteHostJITStatus(root, @"waiting", message, pid);
        }
        if ([status[@"done"] boolValue]) {
            NSString *failure = message.length ? message : @"JIT helper completed without debugger attachment.";
            StrataWriteHostJITStatus(root, @"failed", failure, pid);
            strataHostHelper = nil;
            [preferences removeObjectForKey:@"StrataJITVPNOwnerPID"];
            [preferences removeObjectForKey:@"StrataJITVPNActiveUntil"];
            return failure;
        }
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
    }
    StrataWriteHostJITStatus(root, @"failed", @"Host JIT attachment timed out.", pid);
    strataHostHelper = nil;
    [preferences removeObjectForKey:@"StrataJITVPNOwnerPID"];
    [preferences removeObjectForKey:@"StrataJITVPNActiveUntil"];
    return @"Host JIT timed out before the debugger attached; use the LiveProcess fallback in JIT settings.";
}

+ (NSString*) teamIdentifier {
    static NSString* ans = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
#if !TARGET_OS_SIMULATOR
        void* taskSelf = SecTaskCreateFromSelf(NULL);
        CFErrorRef error = NULL;
        CFTypeRef cfans = SecTaskCopyValueForEntitlement(taskSelf, CFSTR("com.apple.developer.team-identifier"), &error);
        if(CFGetTypeID(cfans) == CFStringGetTypeID()) {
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
            [@"group.com.SideStore.SideStore." stringByAppendingString:[self teamIdentifier]],
            [@"group.com.rileytestut.AltStore." stringByAppendingString:[self teamIdentifier]]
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
    NSDictionary *identity = [self strataSigningIdentity];
    if (identity) return identity[@"password"];
    NSUserDefaults* nud = NSUserDefaults.lcSharedDefaults ?: NSUserDefaults.standardUserDefaults;
    return [nud objectForKey:@"LCCertificatePassword"];
}

// A single Keychain item replaces identity and password atomically. All execution
// paths use the already-provisioned shared group; no new entitlement is requested.
+ (NSMutableDictionary *)strataIdentityQuery {
    NSMutableDictionary *q = [@{(__bridge id)kSecClass:(__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService:@"com.strata.signing.v1", (__bridge id)kSecAttrAccount:@"activeIdentity"} mutableCopy];
#if !TARGET_OS_SIMULATOR
    NSString *team = self.teamIdentifier;
    if (team.length) q[(__bridge id)kSecAttrAccessGroup] = [team stringByAppendingString:@".com.kdt.livecontainer.shared"];
#endif
    return q;
}
+ (NSDictionary *)strataSigningIdentity {
    NSMutableDictionary *q = [self strataIdentityQuery];
    q[(__bridge id)kSecReturnData] = @YES;
    q[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;
    CFTypeRef result = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &result) != errSecSuccess) return nil;
    NSData *bytes = CFBridgingRelease(result);
    if (![bytes isKindOfClass:NSData.class]) return nil;
    NSDictionary *record = [NSPropertyListSerialization propertyListWithData:bytes options:0 format:nil error:nil];
    if (![record isKindOfClass:NSDictionary.class] || ![record[@"p12"] isKindOfClass:NSData.class] || ![record[@"password"] isKindOfClass:NSString.class]) return nil;
    return record;
}
+ (BOOL)strataStoreSigningIdentity:(NSData *)p12 password:(NSString *)password error:(NSError **)error {
    if (!p12.length || p12.length > 16*1024*1024 || !password) {
        if (error) *error = [NSError errorWithDomain:@"StrataIdentity" code:1 userInfo:@{NSLocalizedDescriptionKey:@"Choose a valid .p12 signing identity."}];
        return NO;
    }
    // Reuse the shipping signer's PKCS#12/private-key validation. Apple's native
    // importer rejects some valid empty-password encodings that this signer accepts.
    Class validator = NSClassFromString(@"LCUtils");
    SEL selector = NSSelectorFromString(@"getCertTeamIdWithKeyData:password:");
    NSString *team = [validator respondsToSelector:selector] ? ((id (*)(id, SEL, id, id))objc_msgSend)(validator, selector, p12, password) : nil;
    if (!team.length) {
        if (error) *error = [NSError errorWithDomain:@"StrataIdentity" code:2 userInfo:@{NSLocalizedDescriptionKey:@"The .p12 could not be opened with that password, or has no usable signing private key."}];
        return NO;
    }
    OSStatus status;
    NSData *bytes = [NSPropertyListSerialization dataWithPropertyList:@{@"schema":@1,@"p12":p12,@"password":password,@"importedAt":NSDate.date} format:NSPropertyListBinaryFormat_v1_0 options:0 error:error];
    if (!bytes) return NO;
    NSMutableDictionary *q = [self strataIdentityQuery];
    NSDictionary *attributes = @{(__bridge id)kSecValueData:bytes,(__bridge id)kSecAttrAccessible:(__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly};
    status = SecItemUpdate((__bridge CFDictionaryRef)q, (__bridge CFDictionaryRef)attributes);
    if (status == errSecItemNotFound) {
        [q addEntriesFromDictionary:attributes];
        status = SecItemAdd((__bridge CFDictionaryRef)q, NULL);
    }
    if (status != errSecSuccess && error) *error = [NSError errorWithDomain:@"StrataIdentity" code:status userInfo:@{NSLocalizedDescriptionKey:[NSString stringWithFormat:@"The shared Keychain could not save the identity (%d). The previous identity was retained.", (int)status]}];
    if (status == errSecSuccess) {
        NSDictionary *stored = [self strataSigningIdentity];
        if (![stored[@"p12"] isEqual:p12] || ![stored[@"password"] isEqual:password]) {
            if (error) *error = [NSError errorWithDomain:@"StrataIdentity" code:3 userInfo:@{NSLocalizedDescriptionKey:@"The saved identity could not be read back. Legacy credentials were retained; retry after unlocking the device."}];
            return NO;
        }
    }
    return status == errSecSuccess;
}
+ (BOOL)strataRemoveSigningIdentityWithError:(NSError **)error {
    OSStatus status = SecItemDelete((__bridge CFDictionaryRef)[self strataIdentityQuery]);
    if (status != errSecSuccess && status != errSecItemNotFound) {
        if (error) *error = [NSError errorWithDomain:@"StrataIdentity" code:status userInfo:@{NSLocalizedDescriptionKey:@"The shared Keychain identity could not be removed."}];
        return NO;
    }
    return YES;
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
            NSLog(@"success=%d error=%@", success, error);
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
    NSArray<NSString *> *defaultSchemes = @[@"livecontainer", @"livecontainer2", @"livecontainer3"];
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
