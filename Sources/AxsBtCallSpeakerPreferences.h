#pragma once

#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import "AxsBtCallSpeakerPaths.h"

static NSString * const AxsBtCallSpeakerPreferencesDomain = @"com.axs.btcallspeaker";
static NSString * const AxsBtCallSpeakerPreferencesChanged = @"com.axs.btcallspeaker.preferences-changed";

// 前向声明：定义在本文件末尾，writePreference 成功后调用以镜像到 /tmp 与微信沙盒。
// 返回 @{@"written": 实际写入路径, @"kept": 空配置保护下保留的旧镜像路径}。
static inline NSDictionary<NSString *, NSArray<NSString *> *> *axs_btcallspeaker_mirrorConfig(NSDictionary *values);

static inline NSDictionary *axs_btcallspeaker_readPreferences(void) {
    NSString *path = axs_btcallspeaker_preferencesPath();
    NSDictionary *values = path.length > 0 ? [NSDictionary dictionaryWithContentsOfFile:path] : nil;
    if ([values isKindOfClass:[NSDictionary class]]) {
        return values;
    }
    // Compatibility fallback, not a second writable file location.
    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:AxsBtCallSpeakerPreferencesDomain];
    [defaults synchronize];
    return [defaults persistentDomainForName:AxsBtCallSpeakerPreferencesDomain] ?: @{};
}

// The PreferenceBundle is the only caller allowed to write.
static inline BOOL axs_btcallspeaker_writePreference(NSString *key, id value, NSError **error) {
    NSString *path = axs_btcallspeaker_preferencesPath();
    if (key.length == 0 || path.length == 0) {
        if (error) {
            *error = [NSError errorWithDomain:AxsBtCallSpeakerPreferencesDomain code:1
                                    userInfo:@{NSLocalizedDescriptionKey: @"Invalid preference path or key"}];
        }
        return NO;
    }
    NSFileManager *manager = [NSFileManager defaultManager];
    NSMutableDictionary *values;
    if ([manager fileExistsAtPath:path]) {
        NSData *existing = [NSData dataWithContentsOfFile:path options:0 error:error];
        id decoded = existing ? [NSPropertyListSerialization propertyListWithData:existing
                         options:NSPropertyListMutableContainers format:NULL error:error] : nil;
        if (![decoded isKindOfClass:[NSDictionary class]]) {
            if (error && !*error) {
                *error = [NSError errorWithDomain:AxsBtCallSpeakerPreferencesDomain code:2
                                        userInfo:@{NSLocalizedDescriptionKey: @"Preferences are not a dictionary"}];
            }
            return NO;
        }
        values = [decoded mutableCopy];
    } else {
        values = [axs_btcallspeaker_readPreferences() mutableCopy];
    }
    if (value) values[key] = value;
    else [values removeObjectForKey:key];
    if (![manager createDirectoryAtPath:[path stringByDeletingLastPathComponent]
            withIntermediateDirectories:YES attributes:nil error:error]) {
        return NO;
    }
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:values
                         format:NSPropertyListBinaryFormat_v1_0 options:0 error:error];
    if (!data || ![data writeToFile:path options:NSDataWritingAtomic error:error]) {
        return NO;
    }
    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:AxsBtCallSpeakerPreferencesDomain];
    // Mirror the whole snapshot so cfprefsd cannot flush stale unrelated keys.
    [defaults setPersistentDomain:values forName:AxsBtCallSpeakerPreferencesDomain];
    [defaults synchronize];
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)AxsBtCallSpeakerPreferencesChanged, NULL, NULL, true);

    // 跨进程镜像：微信沙盒进程读不到 /var/mobile/Library/Preferences，
    // 写入成功后同步镜像到 /tmp 与微信沙盒 Documents（失败不影响主写入）。
    axs_btcallspeaker_mirrorConfig(values);
    return YES;
}

#pragma mark - 跨进程配置镜像（微信沙盒进程读不到 /var/mobile/Library/Preferences）

// 全局共享镜像：/tmp 为 1777 全局可读写，微信进程已验证可写 /tmp（见 WX 日志“可写路径”）。
static inline NSString *axs_btcallspeaker_sharedMirrorPath(void) {
    return @"/tmp/BtCallSpeaker.config.plist";
}

// 扫描所有微信（com.tencent.xin）数据容器，返回其 Documents 目录下的镜像文件路径。
// 微信进程对自己沙盒内的文件 100% 可读，作为 /tmp 之外的持久兜底（/tmp 重启会清空）。
static inline NSArray<NSString *> *axs_btcallspeaker_wechatSandboxMirrorPaths(void) {
    NSMutableArray<NSString *> *result = [NSMutableArray array];
    @try {
        NSString *root = @"/var/mobile/Containers/Data/Application";
        NSFileManager *fm = [NSFileManager defaultManager];
        NSArray<NSString *> *dirs = [fm contentsOfDirectoryAtPath:root error:nil];
        for (NSString *uuid in dirs) {
            if (![uuid isKindOfClass:[NSString class]] || uuid.length != 36) continue;
            NSString *container = [root stringByAppendingPathComponent:uuid];
            NSString *meta = [container stringByAppendingPathComponent:
                              @".com.apple.mobile_container_manager_metadata.plist"];
            NSDictionary *md = [NSDictionary dictionaryWithContentsOfFile:meta];
            NSString *identifier = md[@"MCMMetadataIdentifier"];
            if ([identifier isKindOfClass:[NSString class]] &&
                [identifier isEqualToString:@"com.tencent.xin"]) {
                NSString *docs = [container stringByAppendingPathComponent:@"Documents"];
                [result addObject:[docs stringByAppendingPathComponent:@"BtCallSpeaker.config.plist"]];
            }
        }
    } @catch (__unused NSException *e) {}
    return result;
}

// 把完整配置字典镜像到 /tmp 与所有微信沙盒 Documents。全程 @try，失败不影响主写入。
// 防覆盖：若新配置为空字典（通常是 SpringBoard 启动早期 / cfprefsd 未就绪 / 全局偏好
// 因沙盒不可读而返回空），保留目标位置已有的非空镜像，绝不用空配置覆盖好配置。
// 返回 @{@"written": 实际写入路径, @"kept": 因空配置而保留的旧镜像路径}。
static inline NSDictionary<NSString *, NSArray<NSString *> *> *axs_btcallspeaker_mirrorConfig(NSDictionary *values) {
    NSMutableArray<NSString *> *written = [NSMutableArray array];
    NSMutableArray<NSString *> *kept = [NSMutableArray array];
    if (![values isKindOfClass:[NSDictionary class]]) {
        return @{@"written": written, @"kept": kept};
    }
    BOOL emptyValues = (values.count == 0);
    @try {
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:values
                                                                 format:NSPropertyListBinaryFormat_v1_0
                                                                options:0 error:nil];
        if (!data) return @{@"written": written, @"kept": kept};
        NSFileManager *fm = [NSFileManager defaultManager];

        NSMutableArray<NSString *> *targets = [NSMutableArray array];
        [targets addObject:axs_btcallspeaker_sharedMirrorPath()];
        [targets addObjectsFromArray:axs_btcallspeaker_wechatSandboxMirrorPaths()];

        for (NSString *path in targets) {
            @try {
                // 空配置保护：目标已有非空镜像时保留，不覆盖（避免启动早期空读毁掉好镜像）。
                if (emptyValues) {
                    NSDictionary *existing = [NSDictionary dictionaryWithContentsOfFile:path];
                    if ([existing isKindOfClass:[NSDictionary class]] && existing.count > 0) {
                        [kept addObject:path];
                        continue;
                    }
                }
                NSString *dir = [path stringByDeletingLastPathComponent];
                [fm createDirectoryAtPath:dir withIntermediateDirectories:YES
                              attributes:@{NSFilePosixPermissions: @0777} error:nil];
                if ([data writeToFile:path options:NSDataWritingAtomic error:nil]) {
                    [fm setAttributes:@{NSFilePosixPermissions: @0666} ofItemAtPath:path error:nil];
                    [written addObject:path];
                }
            } @catch (__unused NSException *e) {}
        }
    } @catch (__unused NSException *e) {}
    return @{@"written": written, @"kept": kept};
}
