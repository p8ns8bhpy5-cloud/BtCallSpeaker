#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 锁屏密码加密存储（仅用于 SpringBoard 侧自动解锁）。
///
/// 安全约束：
///  - 密码明文只在设置面板输入框与本类内存中短暂存在，绝不写入任何日志；
///  - 落盘的是 AES-256-CBC 密文（Base64，带 axs2: 前缀），密钥由“编译期固定应用密钥 +
///    内核机型标识 hw.machine”经 SHA-256 派生，**不依赖 IDFV/MG UDID**，保证 Preferences
///    面板进程加密与 SpringBoard 进程解密得到完全一致的密钥（两进程 IDFV 在越狱注入环境下
///    可能不同）；
///  - 与本机绑定，拷贝到其它设备无法解密；
///  - 提供清除接口；解密失败（密文损坏/密钥不匹配/明文不合理）返回 nil，调用方按“未设置/无效”
///    处理，绝不用空密码或猜测密码反复尝试解锁（避免触发系统失败计数）。
@interface AxsBtCallSpeakerPasscodeCrypto : NSObject

/// 加密明文密码，返回可直接写入偏好域的 Base64 字符串（带版本前缀）；空串/异常返回 nil。
+ (nullable NSString *)axs_encryptPasscode:(NSString *)plain;

/// 解密偏好域中的密文；未设置/损坏/密钥不匹配返回 nil。
/// 自动兼容 1.7.0-41 及以前用 IDFV 派生的旧密文（无前缀）。
+ (nullable NSString *)axs_decryptPasscode:(nullable NSString *)cipherBase64;

/// 便捷：从全局偏好域读取并解密当前锁屏密码。
+ (nullable NSString *)axs_storedPasscode;

/// 便捷：把明文加密后写入全局偏好域（面板唯一写入方调用）；plain 为 nil/空时清除。
+ (BOOL)axs_savePasscode:(nullable NSString *)plain error:(NSError **)error;

/// 清除已存密码。
+ (void)axs_clearPasscode;

/// 是否已设置有效密码（只返回布尔，不返回明文）。
+ (BOOL)axs_hasPasscode;

/// 跨进程诊断信息（仅含指纹/机型/进程名，绝不含明文密码或完整密钥），供日志定位
/// “面板加密进程”与“SpringBoard 解密进程”的密钥是否一致。
+ (NSDictionary<NSString *, NSString *> *)axs_diagnosticInfo;

/// 最近一次解密诊断（密文长度、尝试过的密钥版本、命中版本、失败原因）。
+ (nullable NSDictionary *)axs_lastDecryptDiagnostic;

/// 最近一次保存诊断（密文长度、明文长度、密钥版本/指纹）。
+ (nullable NSDictionary *)axs_lastSaveDiagnostic;

@end

NS_ASSUME_NONNULL_END
