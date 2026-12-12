#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 统一蓝牙设备地址匹配键：只保留十六进制字符并转小写。
/// 兼容系统在不同进程返回的 "AA:BB:CC:DD:EE:FF"、"aabbccddeeff"、
/// "AA-BB-..." 或 UUID 等格式，确保“面板写入的 key”与“通话进程匹配的 key”一致。
static inline NSString *axs_btcallspeaker_normalizeAddress(NSString *_Nullable raw) {
    if (![raw isKindOfClass:[NSString class]]) return @"";
    NSMutableString *hex = [NSMutableString stringWithCapacity:raw.length];
    for (NSUInteger i = 0; i < raw.length; i++) {
        unichar c = [raw characterAtIndex:i];
        if ((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) {
            [hex appendFormat:@"%C", c];
        }
    }
    return [hex lowercaseString];
}

/// 仅用于界面展示：把规范化后的 12 位 MAC 格式化为 AA:BB:CC:DD:EE:FF；
/// 非 12 位（如 UUID）原样返回。
static inline NSString *axs_btcallspeaker_formatAddress(NSString *_Nullable normalized) {
    NSString *h = axs_btcallspeaker_normalizeAddress(normalized);
    if (h.length == 12) {
        NSMutableString *out = [NSMutableString stringWithCapacity:17];
        for (NSUInteger i = 0; i < 12; i += 2) {
            if (i > 0) [out appendString:@":"];
            [out appendString:[h substringWithRange:NSMakeRange(i, 2)]];
        }
        return [out uppercaseString];
    }
    return normalized.length ? normalized : @"";
}

NS_ASSUME_NONNULL_END
