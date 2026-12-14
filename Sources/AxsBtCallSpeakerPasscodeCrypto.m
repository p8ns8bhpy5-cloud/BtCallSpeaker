#import "AxsBtCallSpeakerPasscodeCrypto.h"
#import "AxsBtCallSpeakerPreferences.h"
#import <CommonCrypto/CommonCrypto.h>
#import <CommonCrypto/CommonDigest.h>
#import <CommonCrypto/CommonHMAC.h>
#import <UIKit/UIKit.h>
#import <sys/sysctl.h>
#import <dlfcn.h>

// 偏好域内存储密文的 key（与面板 specifier 的 key 一致）。
static NSString *const kAxsPasscodeCipherKey = @"lockPasscodeEnc";

// v1（1.7.0-41 及以前）：固定盐 + IDFV + 机型。仅用于解密历史密文，不再用于新加密。
static NSString *const kAxsPasscodeV1Salt = @"com.axs.btcallspeaker.lockpasscode.v1";

// v2（1.7.0-42 起）：编译期固定应用密钥 + 内核机型标识 hw.machine。
// 关键：不使用 IDFV，也不把 MG UDID 纳入派生。Preferences 面板进程与 SpringBoard 进程是
// 不同宿主，越狱注入环境下 IDFV/MG 在不同注入宿主下可能取不到或取值不一致；固定 secret +
// hw.machine 是同一台设备任意进程都完全相同的材料，保证两端加解密密钥必然一致。
static NSString *const kAxsPasscodeV2AppSecret = @"axs-btcallspeaker-lockpass-v2-9f3a7c1e5b8d4026a1f3";
static NSString *const kAxsPasscodeV2Prefix = @"axs2:";

#pragma mark - 诊断状态（文件级静态，跨方法共享最近一次结果；仅存指纹/长度，不含明文）

static NSDictionary *g_axsLastDecrypt = nil;
static NSDictionary *g_axsLastSave = nil;

static void axs_storeLastDecrypt(NSDictionary *info) { g_axsLastDecrypt = info ?: @{}; }
static void axs_storeLastSave(NSDictionary *info) { g_axsLastSave = info ?: @{}; }

@implementation AxsBtCallSpeakerPasscodeCrypto

#pragma mark - 设备标识（跨进程稳定）

+ (NSString *)axs_hwMachine {
    @try {
        size_t size = 0;
        sysctlbyname("hw.machine", NULL, &size, NULL, 0);
        if (size > 0) {
            char *buf = calloc(1, size);
            if (buf) {
                NSString *machine = nil;
                if (sysctlbyname("hw.machine", buf, &size, NULL, 0) == 0) {
                    machine = [NSString stringWithUTF8String:buf];
                }
                free(buf);
                if (machine.length > 0) return machine;
            }
        }
    } @catch (__unused NSException *e) {}
    return @"unknown-machine";
}

+ (NSString *)axs_idfv {
    @try {
        NSString *idfv = [[[UIDevice currentDevice] identifierForVendor] UUIDString];
        return idfv.length > 0 ? idfv : nil;
    } @catch (__unused NSException *e) {
        return nil;
    }
}

// 动态获取 MobileGestalt 的 MGCopyAnswer（不链接私有框架，零新增链接依赖）。
// 系统进程（SpringBoard/Preferences）通常有权限取到设备唯一标识；取不到时返回 nil，
// 不影响 v2 密钥一致性（固定应用密钥 + hw.machine 已足够跨进程相同）。
+ (NSString *)axs_mobileGestaltValueForKey:(NSString *)key {
    static void *(*s_mgCopyAnswer)(CFStringRef) = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *handle = dlopen("/usr/lib/libMobileGestalt.dylib", RTLD_NOW | RTLD_GLOBAL);
        if (!handle) {
            handle = dlopen("/System/Library/PrivateFrameworks/MobileGestalt.framework/MobileGestalt",
                            RTLD_NOW | RTLD_GLOBAL);
        }
        if (handle) {
            s_mgCopyAnswer = (void *(*)(CFStringRef))dlsym(handle, "MGCopyAnswer");
        }
    });
    if (!s_mgCopyAnswer || key.length == 0) return nil;
    @try {
        CFTypeRef value = s_mgCopyAnswer((__bridge CFStringRef)key);
        if (!value) return nil;
        NSString *result = nil;
        if (CFGetTypeID(value) == CFStringGetTypeID()) {
            result = [NSString stringWithString:(__bridge NSString *)value];
        }
        CFRelease(value);
        return result.length > 0 ? result : nil;
    } @catch (__unused NSException *e) {
        return nil;
    }
}

+ (NSString *)axs_deviceUniqueID {
    // 依次尝试常见的设备唯一标识键；任一成功即可。
    NSArray<NSString *> *keys = @[@"UniqueDeviceID", @"DeviceID", @"SerialNumber"];
    for (NSString *key in keys) {
        NSString *v = [self axs_mobileGestaltValueForKey:key];
        if (v.length > 0) return v;
    }
    return nil;
}

#pragma mark - 密钥派生

// v2 种子：只使用“跨进程必然一致”的材料——编译期固定应用密钥 + 内核 hw.machine。
// 刻意不使用 IDFV（不同宿主进程可能不同），也不把 MG UDID 纳入派生（系统进程在不同注入宿主下
// 可能取不到或取值不一致，曾导致 SpringBoard 解密失败）；MG 仅在诊断信息里记录指纹供观察。
+ (NSString *)axs_v2Seed {
    NSString *hw = [self axs_hwMachine];
    return [NSString stringWithFormat:@"axs-v2::%@::%@", kAxsPasscodeV2AppSecret, hw];
}

// v1 种子：精确复刻 1.7.0-41 的 IDFV+机型派生，用于解密历史密文。
+ (NSString *)axs_v1Seed {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    NSString *idfv = [self axs_idfv];
    if (idfv.length > 0) [parts addObject:idfv];
    [parts addObject:[self axs_hwMachine]];
    if (parts.count == 0) [parts addObject:@"axs-fallback-device"];
    return [NSString stringWithFormat:@"%@::%@", kAxsPasscodeV1Salt, [parts componentsJoinedByString:@"|"]];
}

+ (NSData *)axs_sha256DataForString:(NSString *)seed {
    NSData *seedData = [seed dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(seedData.bytes, (CC_LONG)seedData.length, digest);
    return [NSData dataWithBytes:digest length:CC_SHA256_DIGEST_LENGTH]; // 32 字节 = AES-256
}

+ (NSData *)axs_v2Key { return [self axs_sha256DataForString:[self axs_v2Seed]]; }
+ (NSData *)axs_v1Key { return [self axs_sha256DataForString:[self axs_v1Seed]]; }

// 只取 SHA256 前 8 字节的十六进制指纹（16 个字符），用于日志对比，不泄露完整密钥/标识。
+ (NSString *)axs_shortFingerprintForString:(NSString *)input {
    if (input.length == 0) return @"(empty)";
    NSData *digest = [self axs_sha256DataForString:input];
    const uint8_t *bytes = digest.bytes;
    NSMutableString *hex = [NSMutableString stringWithCapacity:16];
    for (NSUInteger i = 0; i < 8; i++) {
        [hex appendFormat:@"%02x", bytes[i]];
    }
    return hex;
}

+ (NSString *)axs_keyFingerprintV2 {
    return [self axs_shortFingerprintForString:[self axs_v2Seed]];
}
+ (NSString *)axs_keyFingerprintV1 {
    return [self axs_shortFingerprintForString:[self axs_v1Seed]];
}

#pragma mark - 诊断

+ (NSDictionary<NSString *, NSString *> *)axs_diagnosticInfo {
    NSString *idfv = [self axs_idfv];
    NSString *mg = [self axs_deviceUniqueID];
    return @{
        @"process": [NSProcessInfo processInfo].processName ?: @"?",
        @"hw": [self axs_hwMachine],
        @"idfvFP": idfv.length ? [self axs_shortFingerprintForString:idfv] : @"(nil)",
        @"mgFP": mg.length ? [self axs_shortFingerprintForString:mg] : @"(nil)",
        @"v2keyFP": [self axs_keyFingerprintV2],
        @"v1keyFP": [self axs_keyFingerprintV1],
    };
}

+ (NSDictionary *)axs_lastDecryptDiagnostic {
    return g_axsLastDecrypt ?: @{};
}

+ (NSDictionary *)axs_lastSaveDiagnostic {
    return g_axsLastSave ?: @{};
}

#pragma mark - 明文合理性校验（防止错误密钥解出乱码被当成密码去解锁）

// 锁屏密码在 iOS 上为数字或字母数字（可含常见符号），均为可打印 ASCII；
// 错误密钥 + PKCS7 偶尔会得到 padding 合法但内容为乱码的结果，这里拒绝非合理明文。
+ (BOOL)axs_isPlausiblePasscode:(NSString *)plain {
    if (plain.length == 0 || plain.length > 64) return NO;
    NSData *data = [plain dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return NO;
    const uint8_t *bytes = data.bytes;
    for (NSUInteger i = 0; i < data.length; i++) {
        uint8_t b = bytes[i];
        if (b < 0x20 || b > 0x7E) return NO; // 拒绝控制字符/非 ASCII（中文等）
    }
    return YES;
}

#pragma mark - AES-256-CBC（随机 IV，密文 = IV(16) + ciphertext，整体 Base64）

+ (NSString *)axs_encryptPasscode:(NSString *)plain {
    if (plain.length == 0) return nil;
    @try {
        NSData *key = [self axs_v2Key];
        NSData *plainData = [plain dataUsingEncoding:NSUTF8StringEncoding];

        uint8_t ivBytes[kCCBlockSizeAES128];
        if (SecRandomCopyBytes(kSecRandomDefault, sizeof(ivBytes), ivBytes) != errSecSuccess) {
            return nil;
        }
        NSData *iv = [NSData dataWithBytes:ivBytes length:sizeof(ivBytes)];

        size_t bufferSize = plainData.length + kCCBlockSizeAES128;
        void *buffer = malloc(bufferSize);
        if (!buffer) return nil;
        size_t moved = 0;
        CCCryptorStatus status = CCCrypt(kCCEncrypt, kCCAlgorithmAES, kCCOptionPKCS7Padding,
                                          key.bytes, kCCKeySizeAES256, iv.bytes,
                                          plainData.bytes, plainData.length,
                                          buffer, bufferSize, &moved);
        if (status != kCCSuccess) {
            free(buffer);
            return nil;
        }
        NSMutableData *combined = [NSMutableData dataWithData:iv];
        [combined appendBytes:buffer length:moved];
        free(buffer);
        NSString *b64 = [combined base64EncodedStringWithOptions:0];
        NSString *out = [kAxsPasscodeV2Prefix stringByAppendingString:b64];

        axs_storeLastSave(@{
            @"version": @"v2",
            @"plainLength": @(plain.length),
            @"cipherLength": @(out.length),
            @"v2keyFP": [self axs_keyFingerprintV2],
            @"diagnostic": [self axs_diagnosticInfo],
        });
        return out;
    } @catch (__unused NSException *e) {
        return nil;
    }
}

// 用指定 key 解密 IV+cipher，返回明文（已做合理性校验）；失败返回 nil。
+ (NSString *)axs_decryptWithKey:(NSData *)key iv:(NSData *)iv cipher:(NSData *)cipher {
    @try {
        size_t bufferSize = cipher.length + kCCBlockSizeAES128;
        void *buffer = malloc(bufferSize);
        if (!buffer) return nil;
        size_t moved = 0;
        CCCryptorStatus status = CCCrypt(kCCDecrypt, kCCAlgorithmAES, kCCOptionPKCS7Padding,
                                          key.bytes, kCCKeySizeAES256, iv.bytes,
                                          cipher.bytes, cipher.length,
                                          buffer, bufferSize, &moved);
        if (status != kCCSuccess) {
            free(buffer);
            return nil;
        }
        NSData *plainData = [NSData dataWithBytes:buffer length:moved];
        free(buffer);
        NSString *plain = [[NSString alloc] initWithData:plainData encoding:NSUTF8StringEncoding];
        if (![self axs_isPlausiblePasscode:plain]) return nil;
        return plain;
    } @catch (__unused NSException *e) {
        return nil;
    }
}

+ (NSString *)axs_decryptPasscode:(NSString *)cipherBase64 {
    if (cipherBase64.length == 0) return nil;
    @try {
        BOOL hasV2Prefix = [cipherBase64 hasPrefix:kAxsPasscodeV2Prefix];
        NSString *body = hasV2Prefix
            ? [cipherBase64 substringFromIndex:kAxsPasscodeV2Prefix.length]
            : cipherBase64;

        NSData *combined = [[NSData alloc] initWithBase64EncodedString:body options:0];
        if (combined.length <= kCCBlockSizeAES128) {
            axs_storeLastDecrypt(@{
                @"cipherLength": @(cipherBase64.length),
                @"result": @"fail",
                @"reason": @"bad-base64-or-too-short",
                @"hasV2Prefix": @(hasV2Prefix),
                @"tried": @[],
            });
            return nil;
        }
        NSData *iv = [combined subdataWithRange:NSMakeRange(0, kCCBlockSizeAES128)];
        NSData *cipher = [combined subdataWithRange:NSMakeRange(kCCBlockSizeAES128,
                                                                combined.length - kCCBlockSizeAES128)];

        // 候选密钥：v2 优先；历史无前缀密文再试 v1（IDFV）。有 v2 前缀时也保留 v1 兜底。
        NSArray<NSDictionary *> *candidates = @[
            @{@"name": @"v2", @"key": [self axs_v2Key], @"fp": [self axs_keyFingerprintV2]},
            @{@"name": @"v1", @"key": [self axs_v1Key], @"fp": [self axs_keyFingerprintV1]},
        ];

        NSMutableArray<NSDictionary *> *tried = [NSMutableArray array];
        for (NSDictionary *cand in candidates) {
            NSData *key = cand[@"key"];
            NSString *name = cand[@"name"];
            NSString *fp = cand[@"fp"];
            NSString *plain = [self axs_decryptWithKey:key iv:iv cipher:cipher];
            BOOL ok = plain.length > 0;
            [tried addObject:@{@"key": name, @"keyFP": fp, @"ok": @(ok)}];
            if (ok) {
                axs_storeLastDecrypt(@{
                    @"cipherLength": @(cipherBase64.length),
                    @"result": @"ok",
                    @"usedKey": name,
                    @"hasV2Prefix": @(hasV2Prefix),
                    @"tried": tried,
                    @"diagnostic": [self axs_diagnosticInfo],
                });
                return plain;
            }
        }

        axs_storeLastDecrypt(@{
            @"cipherLength": @(cipherBase64.length),
            @"result": @"fail",
            @"reason": @"all-keys-failed-or-plain-implausible",
            @"hasV2Prefix": @(hasV2Prefix),
            @"tried": tried,
            @"diagnostic": [self axs_diagnosticInfo],
        });
        return nil;
    } @catch (NSException *e) {
        axs_storeLastDecrypt(@{@"result": @"exception", @"reason": e.reason ?: @""});
        return nil;
    }
}

#pragma mark - 偏好域读写

+ (NSString *)axs_storedPasscode {
    NSDictionary *prefs = axs_btcallspeaker_readPreferences();
    id cipher = prefs[kAxsPasscodeCipherKey];
    if (![cipher isKindOfClass:[NSString class]]) {
        axs_storeLastDecrypt(@{@"result": @"no-cipher-in-prefs",
                               @"prefsKeys": prefs.count ? [prefs.allKeys sortedArrayUsingSelector:@selector(compare:)] : @[]});
        return nil;
    }
    return [self axs_decryptPasscode:cipher];
}

+ (BOOL)axs_hasPasscode {
    return [self axs_storedPasscode].length > 0;
}

+ (BOOL)axs_savePasscode:(NSString *)plain error:(NSError **)error {
    if (plain.length == 0) {
        return [self axs_clearPasscodeWithError:error];
    }
    NSString *cipher = [self axs_encryptPasscode:plain];
    if (cipher.length == 0) {
        if (error) {
            *error = [NSError errorWithDomain:AxsBtCallSpeakerPreferencesDomain code:3
                                    userInfo:@{NSLocalizedDescriptionKey: @"密码加密失败，请重试。"}];
        }
        return NO;
    }
    BOOL ok = axs_btcallspeaker_writePreference(kAxsPasscodeCipherKey, cipher, error);
    if (ok) {
        // 写入成功后立即回读校验（同进程加解密应一致），把结果并入保存诊断。
        NSString *readback = [self axs_storedPasscode];
        NSMutableDictionary *info = [[self axs_lastSaveDiagnostic] mutableCopy] ?: [NSMutableDictionary dictionary];
        info[@"writeOk"] = @YES;
        info[@"readbackOk"] = @(readback.length > 0);
        axs_storeLastSave(info);
    }
    return ok;
}

+ (BOOL)axs_clearPasscodeWithError:(NSError **)error {
    // writePreference 对 nil 走 removeObjectForKey，确保密文被真正删除而非写入 NSNull。
    BOOL ok = axs_btcallspeaker_writePreference(kAxsPasscodeCipherKey, nil, error);
    if (ok) axs_storeLastSave(@{@"cleared": @YES});
    return ok;
}

+ (void)axs_clearPasscode {
    NSError *error = nil;
    [self axs_clearPasscodeWithError:&error];
}

@end
