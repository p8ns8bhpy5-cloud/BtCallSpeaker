#import "AxsBtCallSpeakerPasscodeCrypto.h"
#import "AxsBtCallSpeakerPreferences.h"
#import <CommonCrypto/CommonCrypto.h>
#import <CommonCrypto/CommonDigest.h>
#import <CommonCrypto/CommonHMAC.h>
#import <UIKit/UIKit.h>
#import <sys/sysctl.h>

// 偏好域内存储密文的 key（与面板 specifier 的 key 一致）。
static NSString *const kAxsPasscodeCipherKey = @"lockPasscodeEnc";
// 固定盐：仅用于把设备标识与应用域绑定，不是秘密；真正的保密性来自设备硬件标识。
static NSString *const kAxsPasscodeSalt = @"com.axs.btcallspeaker.lockpasscode.v1";

@implementation AxsBtCallSpeakerPasscodeCrypto

#pragma mark - 设备派生密钥

+ (NSString *)axs_deviceFingerprint {
    // 优先用 UDID 风格的稳定标识（IDFV 在同一厂商 App 间稳定；SpringBoard 与偏好面板同属
    // 本插件签名/同一容器，读取到的 IDFV 一致）。再叠加机型与硬件 UUID 兜底，避免单一来源为空。
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    @try {
        NSString *idfv = [[[UIDevice currentDevice] identifierForVendor] UUIDString];
        if (idfv.length > 0) [parts addObject:idfv];
    } @catch (__unused NSException *e) {}
    @try {
        size_t size = 0;
        sysctlbyname("hw.machine", NULL, &size, NULL, 0);
        if (size > 0) {
            char *buf = calloc(1, size);
            if (buf) {
                if (sysctlbyname("hw.machine", buf, &size, NULL, 0) == 0) {
                    [parts addObject:[NSString stringWithUTF8String:buf]];
                }
                free(buf);
            }
        }
    } @catch (__unused NSException *e) {}
    if (parts.count == 0) {
        // 极端情况下硬件标识取不到，用固定但仍与本插件域绑定的兜底值（仍优于明文）。
        [parts addObject:@"axs-fallback-device"];
    }
    return [parts componentsJoinedByString:@"|"];
}

+ (NSData *)axs_derivedKey {
    NSString *seed = [NSString stringWithFormat:@"%@::%@", kAxsPasscodeSalt, [self axs_deviceFingerprint]];
    NSData *seedData = [seed dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(seedData.bytes, (CC_LONG)seedData.length, digest);
    return [NSData dataWithBytes:digest length:CC_SHA256_DIGEST_LENGTH]; // 32 字节 = AES-256
}

#pragma mark - AES-256-CBC（随机 IV，密文 = IV(16) + ciphertext，整体 Base64）

+ (NSString *)axs_encryptPasscode:(NSString *)plain {
    if (plain.length == 0) return nil;
    @try {
        NSData *key = [self axs_derivedKey];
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
        return [combined base64EncodedStringWithOptions:0];
    } @catch (__unused NSException *e) {
        return nil;
    }
}

+ (NSString *)axs_decryptPasscode:(NSString *)cipherBase64 {
    if (cipherBase64.length == 0) return nil;
    @try {
        NSData *combined = [[NSData alloc] initWithBase64EncodedString:cipherBase64 options:0];
        if (combined.length <= kCCBlockSizeAES128) return nil;
        NSData *iv = [combined subdataWithRange:NSMakeRange(0, kCCBlockSizeAES128)];
        NSData *cipher = [combined subdataWithRange:NSMakeRange(kCCBlockSizeAES128,
                                                                combined.length - kCCBlockSizeAES128)];
        NSData *key = [self axs_derivedKey];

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
        return plain.length > 0 ? plain : nil;
    } @catch (__unused NSException *e) {
        return nil;
    }
}

#pragma mark - 偏好域读写

+ (NSString *)axs_storedPasscode {
    NSDictionary *prefs = axs_btcallspeaker_readPreferences();
    id cipher = prefs[kAxsPasscodeCipherKey];
    if (![cipher isKindOfClass:[NSString class]]) return nil;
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
    return axs_btcallspeaker_writePreference(kAxsPasscodeCipherKey, cipher, error);
}

+ (BOOL)axs_clearPasscodeWithError:(NSError **)error {
    // writePreference 对 nil 走 removeObjectForKey，确保密文被真正删除而非写入 NSNull。
    return axs_btcallspeaker_writePreference(kAxsPasscodeCipherKey, nil, error);
}

+ (void)axs_clearPasscode {
    NSError *error = nil;
    [self axs_clearPasscodeWithError:&error];
}

@end
