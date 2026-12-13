#pragma once

#import <Foundation/Foundation.h>
#import "AxsBtCallSpeakerAddress.h"

NS_ASSUME_NONNULL_BEGIN

/// 系统蓝牙“历史配对设备”存储读取器（tweak 与设置面板共用，header-only，无额外链接）。
///
/// 背景：私有 BluetoothManager 的 pairedDevices/connectedDevices 在 SpringBoard / Preferences
/// 等普通进程可能因 XPC/权限返回空数组；而系统“设置 → 蓝牙”的历史设备来自系统组容器里的
/// com.apple.MobileBluetooth.devices.plist。这里直接多路径读取并宽松递归解析，
/// 不依赖具体 plist 嵌套结构（不同 iOS 版本可能是 {MAC: {...}} 或 {Devices:{...}}）。
///
/// 设备统一用 NSDictionary 表示，键：
///   address     规范化后的 MAC/UUID（小写 hex，作为配置匹配键）
///   name        显示名（优先 Name，其次 DeviceName/DisplayName）
///   defaultName 出厂/广播名（DefaultName，更接近 AVAudioSession portName）
///   paired      NSNumber BOOL
///   connected   NSNumber BOOL
///   source      来源描述（仅诊断用）

static NSString *const kAxsBtcsDeviceAddress = @"address";
static NSString *const kAxsBtcsDeviceName = @"name";
static NSString *const kAxsBtcsDeviceDefaultName = @"defaultName";
static NSString *const kAxsBtcsDevicePaired = @"paired";
static NSString *const kAxsBtcsDeviceConnected = @"connected";
static NSString *const kAxsBtcsDevicePlistConnected = @"plistConnected"; // 仅诊断：plist 里 Connected 字段的历史原始值
static NSString *const kAxsBtcsDeviceSource = @"source";

/// tweak 侧写给面板兜底读取的设备缓存（/var/mobile/Library 下双方均可读写）。
static inline NSString *axs_btcs_deviceCachePath(void) {
    return @"/var/mobile/Library/BtCallSpeaker.devices.plist";
}

/// 所有可能存放“配对蓝牙设备 plist”的固定候选路径（存在性由调用方判断）。
static inline NSArray<NSString *> *axs_btcs_fixedBluetoothPlistPaths(void) {
    return @[
        // 系统组容器（iOS 13+，固定符号链接名 systemgroup.com.apple.bluetooth）
        @"/var/containers/Shared/SystemGroup/systemgroup.com.apple.bluetooth/Library/Preferences/com.apple.MobileBluetooth.devices.plist",
        @"/var/containers/Shared/SystemGroup/systemgroup.com.apple.bluetooth/Library/Preferences/com.apple.MobileBluetooth.ledevices.plist",
        // 旧版 / 移动库目录
        @"/var/mobile/Library/Preferences/com.apple.MobileBluetooth.devices.plist",
        @"/var/mobile/Library/Preferences/com.apple.MobileBluetooth.ledevices.plist",
        @"/var/mobile/Library/MobileBluetooth/com.apple.MobileBluetooth.devices.plist",
        @"/var/mobile/Library/MobileBluetooth/com.apple.MobileBluetooth.ledevices.plist",
        @"/var/mobile/Library/com.apple.MobileBluetooth.devices.plist",
        @"/var/mobile/Library/com.apple.MobileBluetooth.ledevices.plist",
    ];
}

/// 枚举 SystemGroup 下所有 UUID/命名组目录，补全 Library/Preferences 下的蓝牙 plist。
/// 覆盖真实目录名是 GUID（而非固定符号链接）的情况。
static inline NSArray<NSString *> *axs_btcs_enumeratedSystemGroupBluetoothPlistPaths(void) {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *systemGroup = @"/var/containers/Shared/SystemGroup";
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:systemGroup isDirectory:&isDir] || !isDir) return out;

    NSError *err = nil;
    NSArray<NSString *> *groups = [fm contentsOfDirectoryAtPath:systemGroup error:&err];
    if (![groups isKindOfClass:[NSArray class]]) return out;

    for (NSString *group in groups) {
        if (![group isKindOfClass:[NSString class]] || group.length == 0) continue;
        NSString *prefsDir = [[systemGroup stringByAppendingPathComponent:group]
                              stringByAppendingPathComponent:@"Library/Preferences"];
        BOOL prefsDirIsDir = NO;
        if (![fm fileExistsAtPath:prefsDir isDirectory:&prefsDirIsDir] || !prefsDirIsDir) continue;
        NSError *dirErr = nil;
        NSArray<NSString *> *files = [fm contentsOfDirectoryAtPath:prefsDir error:&dirErr];
        if (![files isKindOfClass:[NSArray class]]) continue;
        for (NSString *file in files) {
            if (![file isKindOfClass:[NSString class]]) continue;
            if ([file hasPrefix:@"com.apple.MobileBluetooth"] &&
                [file hasSuffix:@".plist"]) {
                [out addObject:[prefsDir stringByAppendingPathComponent:file]];
            }
        }
    }
    return out;
}

/// 去重后的全部候选 plist 路径（固定路径 + SystemGroup 枚举）。
static inline NSArray<NSString *> *axs_btcs_allBluetoothPlistPaths(void) {
    NSMutableOrderedSet<NSString *> *set = [NSMutableOrderedSet orderedSet];
    for (NSString *p in axs_btcs_fixedBluetoothPlistPaths()) [set addObject:p];
    for (NSString *p in axs_btcs_enumeratedSystemGroupBluetoothPlistPaths()) [set addObject:p];
    return set.array;
}

#pragma mark - 宽松递归解析

static inline BOOL axs_btcs_isLikelyAddress(NSString *_Nullable raw) {
    if (![raw isKindOfClass:[NSString class]] || raw.length == 0) return NO;
    NSString *hex = axs_btcallspeaker_normalizeAddress(raw);
    // MAC=12 位 hex；部分 BLE/系统标识为 32 位 UUID hex。
    return hex.length == 12 || hex.length == 32;
}

static inline NSString *_Nullable axs_btcs_firstString(NSDictionary *dict, NSArray<NSString *> *keys) {
    for (NSString *k in keys) {
        id v = dict[k];
        if ([v isKindOfClass:[NSString class]] && [(NSString *)v length] > 0) {
            return v;
        }
    }
    return nil;
}

static inline BOOL axs_btcs_firstBool(NSDictionary *dict, NSArray<NSString *> *keys) {
    for (NSString *k in keys) {
        id v = dict[k];
        if ([v isKindOfClass:[NSNumber class]]) return [v boolValue];
    }
    return NO;
}

/// 递归收集设备。parentKeyAddress 用于“设备字典的地址放在父 key（MAC）上”的结构。
static inline void axs_btcs_collectDevices(id obj,
                                            NSString *_Nullable parentKeyAddress,
                                            NSString *source,
                                            NSMutableArray<NSDictionary *> *out,
                                            NSMutableSet<NSString *> *seen) {
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = (NSDictionary *)obj;

        NSString *address = nil;
        // 1) 字典内显式地址键。
        NSString *rawAddr = axs_btcs_firstString(dict, @[
            @"Address", @"address", @"MACAddress", @"macAddress",
            @"DeviceAddress", @"BluetoothAddress", @"MAC", @"Identifier", @"identifier"
        ]);
        if (axs_btcs_isLikelyAddress(rawAddr)) {
            address = axs_btcallspeaker_normalizeAddress(rawAddr);
        }
        // 2) 父 key 本身是 MAC（常见结构 { "<MAC>": { Name=... } }）。
        if (!address && axs_btcs_isLikelyAddress(parentKeyAddress)) {
            address = axs_btcallspeaker_normalizeAddress(parentKeyAddress);
        }

        NSString *name = axs_btcs_firstString(dict, @[
            @"Name", @"DeviceName", @"DisplayName", @"name"
        ]);
        NSString *defaultName = axs_btcs_firstString(dict, @[
            @"DefaultName", @"defaultName", @"FactoryName", @"factoryName"
        ]);

        if (address.length && (name.length || defaultName.length)) {
            if (![seen containsObject:address]) {
                [seen addObject:address];
                NSMutableDictionary *dev = [NSMutableDictionary dictionary];
                dev[kAxsBtcsDeviceAddress] = address;
                dev[kAxsBtcsDeviceName] = name ?: (defaultName ?: @"");
                if (defaultName.length) dev[kAxsBtcsDeviceDefaultName] = defaultName;
                // 该 plist 本身就是配对/已知设备缓存，缺省视为已配对；显式 Paired=0 时以显式值为准。
                BOOL paired = YES;
                for (NSString *pk in @[@"Paired", @"IsPaired", @"paired", @"isPaired"]) {
                    id pv = dict[pk];
                    if ([pv isKindOfClass:[NSNumber class]]) { paired = [pv boolValue]; break; }
                }
                dev[kAxsBtcsDevicePaired] = @(paired);
                // 关键：plist 里的 Connected 是“上次断开时”写入的历史残留，不代表当前实时连接，
                // 直接信任会让早已断开的设备一直显示“已连接”。这里把原始值另存供诊断，
                // 最终 connected 一律先置 NO，由 AVAudioSession 端口名 / BluetoothManager /
                // TU 通话路由等实时来源在合并/缓存阶段校正。
                BOOL plistConnected = axs_btcs_firstBool(dict, @[
                    @"Connected", @"IsConnected", @"connected", @"isConnected"
                ]);
                dev[kAxsBtcsDeviceConnected] = @NO;
                dev[kAxsBtcsDevicePlistConnected] = @(plistConnected);
                // 设备类型：系统蓝牙 plist 可能用 DeviceType/MajorDeviceClass/ServiceClass 等键记录，
                // 原样保留，由面板枚举器统一映射成中文（如“汽车音响/耳机/音箱”）。
                NSString *rawType = axs_btcs_firstString(dict, @[
                    @"DeviceType", @"deviceType", @"Type", @"type",
                    @"DeviceClass", @"deviceClass", @"MajorDeviceClass", @"majorDeviceClass",
                    @"MinorDeviceClass", @"minorDeviceClass", @"ServiceClass", @"serviceClass",
                    @"ProductType", @"productType", @"DeviceCategory", @"deviceCategory"
                ]);
                if (rawType.length) dev[@"rawDeviceType"] = rawType;
                dev[kAxsBtcsDeviceSource] = source;
                [out addObject:dev];
            }
        }

        // 递归子节点；若某个 key 本身是 MAC，则作为其子字典的父地址传入。
        for (id key in dict.allKeys) {
            if (![key isKindOfClass:[NSString class]]) continue;
            NSString *childParent = axs_btcs_isLikelyAddress(key) ? key : nil;
            id value = dict[key];

            // 特殊结构：{ "<MAC>": "<设备名字符串>" }。
            if (childParent && [value isKindOfClass:[NSString class]] &&
                [(NSString *)value length] > 0) {
                NSString *addr = axs_btcallspeaker_normalizeAddress(key);
                if (addr.length && ![seen containsObject:addr]) {
                    [seen addObject:addr];
                    NSMutableDictionary *dev = [NSMutableDictionary dictionary];
                    dev[kAxsBtcsDeviceAddress] = addr;
                    dev[kAxsBtcsDeviceName] = value;
                    dev[kAxsBtcsDevicePaired] = @YES;
                    dev[kAxsBtcsDeviceConnected] = @NO;
                    dev[kAxsBtcsDeviceSource] = source;
                    [out addObject:dev];
                }
            }
            axs_btcs_collectDevices(value, childParent, source, out, seen);
        }
    } else if ([obj isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)obj) {
            axs_btcs_collectDevices(item, parentKeyAddress, source, out, seen);
        }
    }
}

/// 解析单个蓝牙 plist，返回设备字典数组（同一文件内按地址去重）。
static inline NSArray<NSDictionary *> *axs_btcs_devicesFromBluetoothPlist(NSString *path) {
    if (path.length == 0) return @[];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:path]) return @[];

    NSError *err = nil;
    NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:&err];
    if (!data) return @[];
    id plist = [NSPropertyListSerialization propertyListWithData:data
                                                         options:NSPropertyListImmutable
                                                          format:NULL
                                                           error:&err];
    if (!plist) return @[];

    NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    axs_btcs_collectDevices(plist, nil, path, out, seen);
    return out;
}

/// 从所有候选系统 plist 收集历史配对设备（跨文件按地址合并去重）。
static inline NSArray<NSDictionary *> *axs_btcs_storedBluetoothDevices(void) {
    NSMutableArray<NSDictionary *> *all = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSString *path in axs_btcs_allBluetoothPlistPaths()) {
        NSArray<NSDictionary *> *devices = axs_btcs_devicesFromBluetoothPlist(path);
        for (NSDictionary *d in devices) {
            NSString *addr = d[kAxsBtcsDeviceAddress];
            if (![addr isKindOfClass:[NSString class]] || addr.length == 0) continue;
            if ([seen containsObject:addr]) continue;
            [seen addObject:addr];
            [all addObject:d];
        }
    }
    return all;
}

#pragma mark - tweak 缓存中转（面板读不到系统组容器时的兜底）

static inline NSArray<NSDictionary *> *axs_btcs_readDeviceCache(void) {
    NSString *path = axs_btcs_deviceCachePath();
    NSDictionary *root = [NSDictionary dictionaryWithContentsOfFile:path];
    if (![root isKindOfClass:[NSDictionary class]]) return @[];
    id devices = root[@"devices"];
    if (![devices isKindOfClass:[NSArray class]]) return @[];
    NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
    for (id d in devices) {
        if ([d isKindOfClass:[NSDictionary class]]) [out addObject:d];
    }
    return out;
}

static inline BOOL axs_btcs_writeDeviceCache(NSArray<NSDictionary *> *devices, NSError **error) {
    NSString *path = axs_btcs_deviceCachePath();
    NSDictionary *root = @{
        @"version": @1,
        @"updatedAt": [NSDate date],
        @"devices": devices ?: @[],
    };
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:root
                                                               format:NSPropertyListBinaryFormat_v1_0
                                                              options:0
                                                                error:error];
    if (!data) return NO;
    return [data writeToFile:path options:NSDataWritingAtomic error:error];
}

#pragma mark - 多来源合并

/// 合并多个设备字典数组，按 address 去重；名称补全，连接/配对状态取“或”，来源拼接。
static inline NSArray<NSDictionary *> *axs_btcs_mergeDeviceSources(NSArray<NSArray<NSDictionary *> *> *sources) {
    NSMutableDictionary<NSString *, NSMutableDictionary *> *merged = [NSMutableDictionary dictionary];
    for (NSArray<NSDictionary *> *source in sources) {
        if (![source isKindOfClass:[NSArray class]]) continue;
        for (NSDictionary *d in source) {
            if (![d isKindOfClass:[NSDictionary class]]) continue;
            NSString *addr = d[kAxsBtcsDeviceAddress];
            if (![addr isKindOfClass:[NSString class]] || addr.length == 0) continue;
            NSMutableDictionary *m = merged[addr];
            if (!m) {
                m = [NSMutableDictionary dictionaryWithDictionary:d];
                merged[addr] = m;
                continue;
            }
            // 名称补全：已有空则用新值。
            if (![m[kAxsBtcsDeviceName] isKindOfClass:[NSString class]] ||
                [(NSString *)m[kAxsBtcsDeviceName] length] == 0) {
                if ([d[kAxsBtcsDeviceName] isKindOfClass:[NSString class]])
                    m[kAxsBtcsDeviceName] = d[kAxsBtcsDeviceName];
            }
            if (![m[kAxsBtcsDeviceDefaultName] isKindOfClass:[NSString class]] ||
                [(NSString *)m[kAxsBtcsDeviceDefaultName] length] == 0) {
                if ([d[kAxsBtcsDeviceDefaultName] isKindOfClass:[NSString class]])
                    m[kAxsBtcsDeviceDefaultName] = d[kAxsBtcsDeviceDefaultName];
            }
            // 设备类型原始值：首个来源缺失时用后续来源补全（BM 对象 / 系统 plist / 缓存）。
            if (![m[@"rawDeviceType"] isKindOfClass:[NSString class]] ||
                [(NSString *)m[@"rawDeviceType"] length] == 0) {
                if ([d[@"rawDeviceType"] isKindOfClass:[NSString class]] &&
                    [(NSString *)d[@"rawDeviceType"] length]) {
                    m[@"rawDeviceType"] = d[@"rawDeviceType"];
                }
            }
            // 音频设备标记取或。
            if ([d[@"audioDevice"] boolValue]) m[@"audioDevice"] = @YES;
            // 状态取或（仅实时来源 BM/缓存会置 YES；plist 来源的 connected 已强制为 NO）。
            if ([d[kAxsBtcsDevicePaired] boolValue]) m[kAxsBtcsDevicePaired] = @YES;
            if ([d[kAxsBtcsDeviceConnected] boolValue]) m[kAxsBtcsDeviceConnected] = @YES;
            // plist 历史 Connected 原始值仅用于诊断，合并时保留。
            if (!m[kAxsBtcsDevicePlistConnected] && d[kAxsBtcsDevicePlistConnected]) {
                m[kAxsBtcsDevicePlistConnected] = d[kAxsBtcsDevicePlistConnected];
            }
            // 来源去重拼接。
            NSString *src = d[kAxsBtcsDeviceSource];
            if ([src isKindOfClass:[NSString class]] && src.length) {
                NSString *existing = m[kAxsBtcsDeviceSource];
                if (![existing isKindOfClass:[NSString class]] ||
                    ![existing containsString:src]) {
                    m[kAxsBtcsDeviceSource] = [existing length] ? [NSString stringWithFormat:@"%@ | %@", existing, src] : src;
                }
            }
        }
    }
    NSMutableArray *list = [merged.allValues mutableCopy];
    [list sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        BOOL ca = [a[kAxsBtcsDeviceConnected] boolValue];
        BOOL cb = [b[kAxsBtcsDeviceConnected] boolValue];
        if (ca != cb) return ca ? NSOrderedAscending : NSOrderedDescending;
        NSString *na = a[kAxsBtcsDeviceName] ?: @"";
        NSString *nb = b[kAxsBtcsDeviceName] ?: @"";
        return [na localizedCaseInsensitiveCompare:nb];
    }];
    return list;
}

#pragma mark - 设备名匹配（AVAudioSession portName ↔ 用户勾选设备名）

/// 名称规范化：小写，仅保留字母/数字/中文，丢弃空格、标点、连字符等。
static inline NSString *axs_btcs_normalizeDeviceName(NSString *_Nullable name) {
    if (![name isKindOfClass:[NSString class]]) return @"";
    NSMutableString *out = [NSMutableString stringWithCapacity:name.length];
    for (NSUInteger i = 0; i < name.length; i++) {
        unichar c = [name characterAtIndex:i];
        BOOL asciiAlnum = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9');
        BOOL cjk = (c >= 0x4E00 && c <= 0x9FFF) || (c >= 0x3400 && c <= 0x4DBF) ||
                   (c >= 0xF900 && c <= 0xFAFF);
        if (asciiAlnum || cjk) [out appendFormat:@"%C", c];
    }
    return [out lowercaseString];
}

/// 判断“配置的设备名”与“当前音频端口名”是否指向同一台设备。
/// 先规范化精确相等；再做双向包含（要求较短串足够长，避免短名误匹配）。
static inline BOOL axs_btcs_deviceNameMatches(NSString *_Nullable configuredName,
                                             NSString *_Nullable actualPortName) {
    NSString *a = axs_btcs_normalizeDeviceName(configuredName);
    NSString *b = axs_btcs_normalizeDeviceName(actualPortName);
    if (a.length == 0 || b.length == 0) return NO;
    if ([a isEqualToString:b]) return YES;

    NSString *shortStr = a.length <= b.length ? a : b;
    NSString *longStr = a.length <= b.length ? b : a;
    // 英文/数字名至少 5 个字符；中文名至少 2 个字符，防止 “Pro”“耳机” 之类误匹配。
    NSUInteger minLen = 5;
    BOOL hasCJK = NO;
    for (NSUInteger i = 0; i < shortStr.length; i++) {
        unichar c = [shortStr characterAtIndex:i];
        if (c >= 0x4E00 && c <= 0x9FFF) { hasCJK = YES; break; }
    }
    if (hasCJK) minLen = 2;
    if (shortStr.length < minLen) return NO;
    return [longStr containsString:shortStr];
}

NS_ASSUME_NONNULL_END
