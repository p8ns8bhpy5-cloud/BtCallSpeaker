#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 锁屏密码加密存储（仅用于 SpringBoard 侧自动解锁）。
///
/// 安全约束：
///  - 密码明文只在设置面板输入框与本类内存中短暂存在，绝不写入任何日志；
///  - 落盘的是 AES-256-CBC 密文（Base64），密钥由设备硬件标识 + 固定盐经 SHA-256 派生，
///    与本机绑定，拷贝到其它设备无法解密；
///  - 提供清除接口；解密失败（密文损坏/密钥不匹配）返回 nil，调用方按“未设置/无效”处理，
///    绝不用空密码或猜测密码反复尝试解锁（避免触发系统失败计数）。
@interface AxsBtCallSpeakerPasscodeCrypto : NSObject

/// 加密明文密码，返回可直接写入偏好域的 Base64 字符串；空串/异常返回 nil。
+ (nullable NSString *)axs_encryptPasscode:(NSString *)plain;

/// 解密偏好域中的密文；未设置/损坏/密钥不匹配返回 nil。
+ (nullable NSString *)axs_decryptPasscode:(nullable NSString *)cipherBase64;

/// 便捷：从全局偏好域读取并解密当前锁屏密码。
+ (nullable NSString *)axs_storedPasscode;

/// 便捷：把明文加密后写入全局偏好域（面板唯一写入方调用）；plain 为 nil/空时清除。
+ (BOOL)axs_savePasscode:(nullable NSString *)plain error:(NSError **)error;

/// 清除已存密码。
+ (void)axs_clearPasscode;

/// 是否已设置有效密码（只返回布尔，不返回明文）。
+ (BOOL)axs_hasPasscode;

@end

NS_ASSUME_NONNULL_END
