#import "AxsBtCallSpeakerDeviceEnumerator.h"
#import "AxsBtCallSpeakerAddress.h"
#import "AxsBtCallSpeakerDeviceStore.h"
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>

@implementation AxsBtCallSpeakerDeviceInfo
@end

#pragma mark - 面板侧轻量诊断日志（不依赖 tweak 的 Manager/Config，避免链接 Sources/*.m）

static NSString *axs_btcs_prefsLogPath(void) {
    NSString *home = NSHomeDirectory();
    NSArray<NSString *> *candidates = @[
        @"/var/mobile/Library/BtCallSpeaker.prefs.log",
        @"/var/mobile/Media/BtCallSpeaker.prefs.log",
        @"/var/mobile/BtCallSpeaker.prefs.log",
        [home stringByAppendingPathComponent:@"Documents/BtCallSpeaker.prefs.log"],
        [home stringByAppendingPathComponent:@"tmp/BtCallSpeaker.prefs.log"],
    ];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *path in candidates) {
        @try {
            NSString *dir = [path stringByDeletingLastPathComponent];
            [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
            if (![fm fileExistsAtPath:path]) {
                if (![[NSData data] writeToFile:path options:NSDataWritingAtomic error:nil]) continue;
            }
            NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:path];
            if (h) { [h closeFile]; return path; }
        } @catch (__unused NSException *e) {}
    }
    return nil;
}

static void axs_btcs_prefsLog(NSString *message) {
    if (message.length == 0) return;
    NSString *path = axs_btcs_prefsLogPath();
    if (path.length == 0) return;
    NSString *line = [NSString stringWithFormat:@"[%@][Preferences] %@\n",
                      [NSDateFormatter localizedStringFromDate:[NSDate date]
                                                     dateStyle:NSDateFormatterNoStyle
                                                     timeStyle:NSDateFormatterMediumStyle],
                      message];
    @try {
        NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:path];
        [h seekToEndOfFile];
        [h writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        [h closeFile];
    } @catch (__unused NSException *e) {}
}

@implementation AxsBtCallSpeakerDeviceEnumerator

+ (Class)axs_managerClass {
    static Class cached;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = NSClassFromString(@"BluetoothManager");
        if (!cls) {
            const char *path = "/System/Library/PrivateFrameworks/BluetoothManager.framework/BluetoothManager";
            void *h = dlopen(path, RTLD_LAZY | RTLD_GLOBAL);
            if (h) cls = NSClassFromString(@"BluetoothManager");
        }
        cached = cls;
    });
    return cached;
}

+ (BOOL)axs_isAvailable {
    return [self axs_managerClass] != Nil;
}

+ (id)axs_sharedManager {
    Class cls = [self axs_managerClass];
    if (!cls) return nil;
    static dispatch_queue_t q;
    static dispatch_once_t t;
    dispatch_once(&t, ^{ q = dispatch_queue_create("com.axs.btcs.prefs.btmgr", DISPATCH_QUEUE_SERIAL); });
    __block id mgr = nil;
    dispatch_sync(q, ^{
        @try {
            if ([cls respondsToSelector:@selector(setSharedInstanceQueue:)]) {
                ((void (*)(id, SEL, dispatch_queue_t))objc_msgSend)(cls, @selector(setSharedInstanceQueue:), q);
            }
            if ([cls respondsToSelector:@selector(sharedInstance)]) {
                mgr = ((id (*)(id, SEL))objc_msgSend)(cls, @selector(sharedInstance));
            }
        } @catch (__unused NSException *e) { mgr = nil; }
    });
    return mgr;
}

#pragma mark - BluetoothManager 来源（公开 selector + 内部缓存 ivar 双保险）

/// 把一个 BluetoothDevice 风格对象（或字典）转成统一设备字典。
+ (NSDictionary *)axs_dictFromBluetoothObject:(id)device fallbackAddress:(NSString *)fallback {
    if (!device) return nil;
    NSMutableDictionary *d = [NSMutableDictionary dictionary];

    NSString *address = nil;
    NSString *name = nil;
    NSString *rawType = nil;
    BOOL connected = NO, paired = NO, audio = NO;

    if ([device isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = (NSDictionary *)device;
        address = axs_btcs_firstString(dict, @[@"Address", @"address", @"MACAddress", @"Identifier"]);
        name = axs_btcs_firstString(dict, @[@"Name", @"DeviceName", @"DisplayName", @"name"]);
        connected = axs_btcs_firstBool(dict, @[@"Connected", @"connected"]);
        paired = axs_btcs_firstBool(dict, @[@"Paired", @"paired"]);
        rawType = axs_btcs_firstString(dict, @[@"DeviceType", @"deviceType", @"Type", @"type",
                                                @"DeviceClass", @"deviceClass", @"MajorDeviceClass",
                                                @"majorDeviceClass", @"ProductType", @"productType",
                                                @"ServiceClass", @"serviceClass"]);
    } else {
        @try {
            if ([device respondsToSelector:@selector(address)]) {
                address = ((NSString * (*)(id, SEL))objc_msgSend)(device, @selector(address)) ?: @"";
            }
            if ([device respondsToSelector:@selector(name)]) {
                name = ((NSString * (*)(id, SEL))objc_msgSend)(device, @selector(name)) ?: @"";
            }
            if ([device respondsToSelector:@selector(connected)]) {
                connected = ((BOOL (*)(id, SEL))objc_msgSend)(device, @selector(connected));
            }
            if ([device respondsToSelector:@selector(paired)]) {
                paired = ((BOOL (*)(id, SEL))objc_msgSend)(device, @selector(paired));
            }
            if ([device respondsToSelector:@selector(isAppleAudioDevice)]) {
                audio = ((BOOL (*)(id, SEL))objc_msgSend)(device, @selector(isAppleAudioDevice));
            }
            // 设备类型：不同 iOS 版本 selector 名不同，逐个宽松探测（字符串或 NSNumber 都转成字符串）。
            NSArray<NSString *> *typeSels = @[@"deviceType", @"type", @"deviceClass",
                                               @"majorDeviceClass", @"productType", @"deviceCategory"];
            for (NSString *selName in typeSels) {
                SEL sel = NSSelectorFromString(selName);
                if (![device respondsToSelector:sel]) continue;
                id val = ((id (*)(id, SEL))objc_msgSend)(device, sel);
                if ([val isKindOfClass:[NSString class]] && [(NSString *)val length]) {
                    rawType = val; break;
                }
                if ([val isKindOfClass:[NSNumber class]]) {
                    rawType = [(NSNumber *)val stringValue]; break;
                }
            }
        } @catch (__unused NSException *e) {}
    }

    if (!axs_btcs_isLikelyAddress(address) && axs_btcs_isLikelyAddress(fallback)) {
        address = fallback;
    }
    NSString *norm = axs_btcallspeaker_normalizeAddress(address);
    if (norm.length == 0) return nil;

    d[kAxsBtcsDeviceAddress] = norm;
    if (name.length) d[kAxsBtcsDeviceName] = name;
    d[kAxsBtcsDeviceConnected] = @(connected);
    d[kAxsBtcsDevicePaired] = @(paired);
    if (audio) d[@"audioDevice"] = @YES;
    if (rawType.length) d[@"rawDeviceType"] = rawType;
    d[kAxsBtcsDeviceSource] = @"BluetoothManager";
    return d;
}

#pragma mark - 设备类型中文映射（对齐系统“设置→蓝牙→设备类型”）

/// 把 BluetoothManager / 系统 plist 里的原始类型（字符串或 CoD 数字）映射成中文类别。
/// 识别不到时返回 nil，由调用方兜底为“蓝牙设备”。
static NSString *axs_btcs_localizedDeviceType(NSString *raw, BOOL audioDevice) {
    if (![raw isKindOfClass:[NSString class]] || raw.length == 0) {
        return audioDevice ? @"耳机" : nil;
    }
    NSString *s = raw.lowercaseString;

    // 1) 明确的中文/英文关键词。
    if ([s containsString:@"car"] || [s containsString:@"auto"] || [s containsString:@"handsfree"] ||
        [s containsString:@"hands-free"] || [s containsString:@"car audio"] || [s containsString:@"car kit"] ||
        [s containsString:@"carkit"] || [s containsString:@"车载"] || [s containsString:@"汽车"])
        return @"汽车音响";
    if ([s containsString:@"headphone"] || [s containsString:@"headset"] || [s containsString:@"earbud"] ||
        [s containsString:@"earphone"] || [s containsString:@"airpods"] || [s containsString:@"buds"] ||
        [s containsString:@"耳机"] || [s containsString:@"耳塞"])
        return @"耳机";
    if ([s containsString:@"speaker"] || [s containsString:@"soundbar"] || [s containsString:@"音箱"] ||
        [s containsString:@"音响"] || [s containsString:@"扬声器"])
        return @"音箱";
    if ([s containsString:@"watch"] || [s containsString:@"band"] || [s containsString:@"手环"] ||
        [s containsString:@"手表"])
        return @"手表";
    if ([s containsString:@"keyboard"] || [s containsString:@"键盘"])
        return @"键盘";
    if ([s containsString:@"mouse"] || [s containsString:@"鼠标"])
        return @"鼠标";
    if ([s containsString:@"phone"] || [s containsString:@"mobile"] || [s containsString:@"手机"])
        return @"手机";
    if ([s containsString:@"computer"] || [s containsString:@"laptop"] || [s containsString:@"mac"] ||
        [s containsString:@"pc"] || [s containsString:@"电脑"])
        return @"电脑";
    if ([s containsString:@"tablet"] || [s containsString:@"ipad"] || [s containsString:@"平板"])
        return @"平板";
    if ([s containsString:@"remote"] || [s containsString:@"遥控器"])
        return @"遥控器";
    if ([s containsString:@"gamepad"] || [s containsString:@"controller"] || [s containsString:@"游戏"])
        return @"游戏手柄";

    // 2) 纯数字：蓝牙 CoD（Class of Device）。高 8 位为 Major Device Class。
    //    常见：0x04 音频/视频（含耳机/车载/音箱），0x02 电话，0x01 电脑，0x05 外设，0x06 影像，0x07 可穿戴。
    NSScanner *scanner = [NSScanner scannerWithString:s];
    unsigned int cod = 0;
    if ([s hasPrefix:@"0x"]) {
        unsigned int hex = 0;
        if ([scanner scanHexInt:&hex]) cod = hex;
    } else if ([scanner scanInt:(int *)&cod]) {
        // 十进制
    }
    if (cod > 0) {
        NSUInteger major = (cod >> 8) & 0x1F;
        NSUInteger minor = (cod >> 2) & 0x3F;
        switch (major) {
            case 0x04: { // Audio/Video
                // minor: 0x01 可穿戴耳机, 0x02 免提, 0x04 车载音频, 0x05 音箱, 0x06 耳机, 0x07 便携音频
                if (minor == 0x04 || minor == 0x02) return @"汽车音响";
                if (minor == 0x05 || minor == 0x07) return @"音箱";
                return @"耳机";
            }
            case 0x02: return @"手机";
            case 0x01: return @"电脑";
            case 0x05: // Peripheral
                if (minor == 0x10 || minor == 0x11) return @"键盘";
                if (minor == 0x20 || minor == 0x21 || minor == 0x22) return @"鼠标";
                return @"外设";
            case 0x07: return @"手表";
            case 0x06: return @"影像设备";
            default: break;
        }
    }

    // 3) 兜底：若原始值本身是可读中文/英文短词，直接展示；否则音频设备归为耳机。
    if (raw.length <= 12 && ![raw containsString:@" "]) return raw;
    return audioDevice ? @"耳机" : nil;
}

+ (NSArray<NSDictionary *> *)axs_devicesFromSelector:(SEL)sel {
    id mgr = [self axs_sharedManager];
    if (!mgr || ![mgr respondsToSelector:sel]) return @[];
    NSMutableArray *out = [NSMutableArray array];
    @try {
        NSArray *raw = ((NSArray * (*)(id, SEL))objc_msgSend)(mgr, sel);
        if (![raw isKindOfClass:[NSArray class]]) return @[];
        for (id device in raw) {
            NSDictionary *d = [self axs_dictFromBluetoothObject:device fallbackAddress:nil];
            if (d) [out addObject:d];
        }
    } @catch (__unused NSException *e) {}
    return out;
}

/// 直接读取 BluetoothManager 内部缓存字典 _btDeviceDict / _btAddrDict。
/// 某些进程公开 selector 返回空，但内部 ivar 仍保留配对缓存。
+ (NSArray<NSDictionary *> *)axs_devicesFromInternalIvars {
    id mgr = [self axs_sharedManager];
    Class cls = [self axs_managerClass];
    if (!mgr || !cls) return @[];
    NSMutableArray *out = [NSMutableArray array];
    NSArray<NSString *> *ivarNames = @[@"_btDeviceDict", @"_btAddrDict"];
    for (NSString *ivarName in ivarNames) {
        @try {
            Ivar ivar = class_getInstanceVariable(cls, [ivarName UTF8String]);
            if (!ivar) continue;
            id dict = object_getIvar(mgr, ivar);
            if (![dict isKindOfClass:[NSDictionary class]]) continue;
            for (id key in ((NSDictionary *)dict).allKeys) {
                id value = ((NSDictionary *)dict)[key];
                NSString *fallback = [key isKindOfClass:[NSString class]] ? key : nil;
                if ([value isKindOfClass:[NSArray class]]) {
                    for (id item in (NSArray *)value) {
                        NSDictionary *d = [self axs_dictFromBluetoothObject:item fallbackAddress:fallback];
                        if (d) [out addObject:d];
                    }
                } else {
                    NSDictionary *d = [self axs_dictFromBluetoothObject:value fallbackAddress:fallback];
                    if (d) [out addObject:d];
                }
            }
        } @catch (__unused NSException *e) {}
    }
    return out;
}

+ (NSArray<NSDictionary *> *)axs_bluetoothManagerDevicesWithDiagnostic:(NSMutableArray<NSString *> *)diag {
    NSMutableArray *all = [NSMutableArray array];
    BOOL available = [self axs_isAvailable];
    [diag addObject:[NSString stringWithFormat:@"BluetoothManager 可用=%d", available]];
    if (!available) return all;

    NSArray *paired = [self axs_devicesFromSelector:@selector(pairedDevices)];
    NSArray *connected = [self axs_devicesFromSelector:@selector(connectedDevices)];
    NSArray *connecting = [self axs_devicesFromSelector:@selector(connectingDevices)];
    NSArray *ivars = [self axs_devicesFromInternalIvars];

    id mgr = [self axs_sharedManager];
    BOOL audioConn = NO, mgrConn = NO;
    if (mgr) {
        @try {
            if ([mgr respondsToSelector:@selector(audioConnected)])
                audioConn = ((BOOL (*)(id, SEL))objc_msgSend)(mgr, @selector(audioConnected));
            if ([mgr respondsToSelector:@selector(connected)])
                mgrConn = ((BOOL (*)(id, SEL))objc_msgSend)(mgr, @selector(connected));
        } @catch (__unused NSException *e) {}
    }
    [diag addObject:[NSString stringWithFormat:
                     @"BluetoothManager paired=%lu connected=%lu connecting=%lu ivar缓存=%lu audioConnected=%d managerConnected=%d",
                     (unsigned long)paired.count, (unsigned long)connected.count,
                     (unsigned long)connecting.count, (unsigned long)ivars.count, audioConn, mgrConn]];
    [all addObjectsFromArray:paired];
    [all addObjectsFromArray:connected];
    [all addObjectsFromArray:connecting];
    [all addObjectsFromArray:ivars];
    return all;
}

#pragma mark - 面板侧实时音频端口（AVAudioSession 动态调用，不链接 AVFoundation）

/// Preferences 进程直接读当前音频路由里的蓝牙端口名；读不到时返回空数组（不影响主流程）。
+ (NSArray<NSString *> *)axs_liveBluetoothPortNames {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        static const char *kPaths[] = {
            "/System/Library/Frameworks/AVFAudio.framework/AVFAudio",
            "/System/Library/Frameworks/AVFoundation.framework/AVFoundation",
        };
        for (NSUInteger i = 0; i < sizeof(kPaths) / sizeof(kPaths[0]); i++) {
            if (dlopen(kPaths[i], RTLD_NOW | RTLD_GLOBAL)) break;
        }
    });

    Class sessionCls = NSClassFromString(@"AVAudioSession");
    if (!sessionCls || ![sessionCls respondsToSelector:@selector(sharedInstance)]) return @[];
    id session = ((id (*)(id, SEL))objc_msgSend)(sessionCls, @selector(sharedInstance));
    if (!session) return @[];

    NSMutableArray *ports = [NSMutableArray array];
    @try {
        id route = ((id (*)(id, SEL))objc_msgSend)(session, @selector(currentRoute));
        if ([route respondsToSelector:@selector(outputs)]) {
            id outputs = ((id (*)(id, SEL))objc_msgSend)(route, @selector(outputs));
            if ([outputs isKindOfClass:[NSArray class]]) [ports addObjectsFromArray:outputs];
        }
        if ([route respondsToSelector:@selector(inputs)]) {
            id inputs = ((id (*)(id, SEL))objc_msgSend)(route, @selector(inputs));
            if ([inputs isKindOfClass:[NSArray class]]) [ports addObjectsFromArray:inputs];
        }
    } @catch (__unused NSException *e) {
        return @[];
    }

    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (id port in ports) {
        @try {
            if (![port respondsToSelector:@selector(portType)] ||
                ![port respondsToSelector:@selector(portName)]) continue;
            NSString *type = ((NSString * (*)(id, SEL))objc_msgSend)(port, @selector(portType));
            NSString *name = ((NSString * (*)(id, SEL))objc_msgSend)(port, @selector(portName));
            if (![type isKindOfClass:[NSString class]] || ![type containsString:@"Bluetooth"]) continue;
            if ([name isKindOfClass:[NSString class]] && name.length &&
                ![names containsObject:name]) {
                [names addObject:name];
            }
        } @catch (__unused NSException *e) {}
    }
    return names;
}

#pragma mark - 统一枚举（三来源合并）

+ (NSArray<AxsBtCallSpeakerDeviceInfo *> *)axs_enumerateDevices {
    NSMutableArray<NSArray<NSDictionary *> *> *sources = [NSMutableArray array];
    NSMutableArray<NSString *> *diag = [NSMutableArray array];

    // 来源 1：BluetoothManager（公开 selector + 内部 ivar）。
    [sources addObject:[self axs_bluetoothManagerDevicesWithDiagnostic:diag]];

    // 来源 2：系统蓝牙历史 plist（逐路径记录可读性与解析数量，便于真机诊断）。
    NSMutableArray<NSDictionary *> *plistDevices = [NSMutableArray array];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *path in axs_btcs_allBluetoothPlistPaths()) {
        BOOL exists = [fm fileExistsAtPath:path];
        NSArray<NSDictionary *> *devs = exists ? axs_btcs_devicesFromBluetoothPlist(path) : @[];
        [diag addObject:[NSString stringWithFormat:@"plist %@ exists=%d 设备=%lu",
                         path, exists, (unsigned long)devs.count]];
        [plistDevices addObjectsFromArray:devs];
    }
    [sources addObject:plistDevices];

    // 来源 3：tweak 侧写入的缓存（SpringBoard 常驻读取后中转）。
    NSString *cachePath = axs_btcs_deviceCachePath();
    BOOL cacheExists = [fm fileExistsAtPath:cachePath];
    NSArray<NSDictionary *> *cache = axs_btcs_readDeviceCache();
    [diag addObject:[NSString stringWithFormat:@"tweak缓存 %@ exists=%d 设备=%lu",
                     cachePath, cacheExists, (unsigned long)cache.count]];
    [sources addObject:cache];

    NSArray<NSDictionary *> *merged = axs_btcs_mergeDeviceSources(sources);

    // 面板进程直接读当前音频路由，作为连接状态的实时补充。只做“命中即置已连”，不做降级：
    // 最终状态以常驻 SpringBoard 校正后写入的 tweak 缓存为准（面板进程可能读不到路由）。
    NSArray<NSString *> *livePortNames = [self axs_liveBluetoothPortNames];
    [diag addObject:[NSString stringWithFormat:@"面板实时蓝牙端口=[%@]",
                     livePortNames.count ? [livePortNames componentsJoinedByString:@", "] : @"空"]];

    // tweak 缓存 v2：更新时间、BM 全局状态、当前端口、connectedMap（常驻 SB 事件驱动的连接状态）。
    NSDictionary *cacheRoot = [NSDictionary dictionaryWithContentsOfFile:cachePath];
    if ([cacheRoot isKindOfClass:[NSDictionary class]]) {
        id updatedAt = cacheRoot[@"updatedAt"];
        NSArray *livePorts = [cacheRoot[@"livePortNames"] isKindOfClass:[NSArray class]] ? cacheRoot[@"livePortNames"] : @[];
        [diag addObject:[NSString stringWithFormat:
                         @"tweak缓存 version=%@ updatedAt=%@ bmAudio=%@ bmMgr=%@ 端口=[%@]",
                         cacheRoot[@"version"] ?: @"?",
                         [updatedAt isKindOfClass:[NSDate class]] ? updatedAt : @"无",
                         cacheRoot[@"bmAudioConnected"] ?: @"?",
                         cacheRoot[@"bmManagerConnected"] ?: @"?",
                         livePorts.count ? [livePorts componentsJoinedByString:@", "] : @"空"]];
        NSDictionary *cmap = cacheRoot[@"connectedMap"];
        if ([cmap isKindOfClass:[NSDictionary class]]) {
            NSMutableArray<NSString *> *cs = [NSMutableArray array];
            for (NSString *k in cmap) {
                NSDictionary *st = cmap[k];
                if ([st isKindOfClass:[NSDictionary class]]) {
                    [cs addObject:[NSString stringWithFormat:@"%@:%@/%@",
                                   k,
                                   [st[@"connected"] boolValue] ? @"连" : @"断",
                                   st[@"source"] ?: @"?"]];
                }
            }
            [diag addObject:[NSString stringWithFormat:@"缓存connectedMap(%lu): %@",
                             (unsigned long)cmap.count, cs.count ? [cs componentsJoinedByString:@"; "] : @"空"]];
        }
    } else {
        [diag addObject:@"tweak缓存读取失败（文件不存在或不可读）"];
    }

    NSMutableArray<AxsBtCallSpeakerDeviceInfo *> *result = [NSMutableArray array];
    NSMutableArray<NSString *> *summary = [NSMutableArray array];
    for (NSDictionary *raw in merged) {
        NSMutableDictionary *d = [raw mutableCopy];
        NSString *addr = d[kAxsBtcsDeviceAddress];
        if (![addr isKindOfClass:[NSString class]] || addr.length == 0) continue;

        BOOL connected = [d[kAxsBtcsDeviceConnected] boolValue];
        if (!connected && livePortNames.count) {
            NSString *name = d[kAxsBtcsDeviceName];
            NSString *defaultName = d[kAxsBtcsDeviceDefaultName];
            for (NSString *portName in livePortNames) {
                if (([name isKindOfClass:[NSString class]] && name.length &&
                     axs_btcs_deviceNameMatches(name, portName)) ||
                    ([defaultName isKindOfClass:[NSString class]] && defaultName.length &&
                     axs_btcs_deviceNameMatches(defaultName, portName))) {
                    connected = YES;
                    break;
                }
            }
            if (connected) d[kAxsBtcsDeviceConnected] = @YES;
        }

        AxsBtCallSpeakerDeviceInfo *info = [[AxsBtCallSpeakerDeviceInfo alloc] init];
        info.address = addr;
        info.name = [d[kAxsBtcsDeviceName] isKindOfClass:[NSString class]] ? d[kAxsBtcsDeviceName] : @"";
        info.defaultName = [d[kAxsBtcsDeviceDefaultName] isKindOfClass:[NSString class]] ? d[kAxsBtcsDeviceDefaultName] : @"";
        info.connected = connected;
        info.paired = [d[kAxsBtcsDevicePaired] boolValue];
        info.audioDevice = [d[@"audioDevice"] boolValue];
        info.source = [d[kAxsBtcsDeviceSource] isKindOfClass:[NSString class]] ? d[kAxsBtcsDeviceSource] : @"";

        // 设备类型：优先用合并后的原始类型映射；取不到时按音频设备标记兜底；最终仍无则“蓝牙设备”。
        NSString *rawType = [d[@"rawDeviceType"] isKindOfClass:[NSString class]] ? d[@"rawDeviceType"] : nil;
        NSString *localized = axs_btcs_localizedDeviceType(rawType, info.audioDevice);
        info.deviceType = localized.length ? localized : @"蓝牙设备";

        [result addObject:info];

        // plist 历史 Connected 原始值仅用于诊断，帮助确认“误显示已连接”是否来自历史残留。
        BOOL plistConnected = [d[kAxsBtcsDevicePlistConnected] boolValue];
        NSString *connSource = [d[@"connectedSource"] isKindOfClass:[NSString class]] ? d[@"connectedSource"] : @"";
        NSString *stateText = info.connected
            ? [NSString stringWithFormat:@"已连%@", connSource.length ? [NSString stringWithFormat:@"(%@)", connSource] : @""]
            : @"未连";
        [summary addObject:[NSString stringWithFormat:@"%@(%@/%@%@%@)",
                            info.name.length ? info.name : @"?",
                            axs_btcallspeaker_formatAddress(info.address),
                            stateText,
                            info.source.length ? [NSString stringWithFormat:@"/%@", info.source] : @"",
                            plistConnected ? @"/plist历史Connected=1" : @""]];
    }
    [diag addObject:[NSString stringWithFormat:@"最终合并 %lu 台：%@",
                     (unsigned long)result.count,
                     summary.count ? [summary componentsJoinedByString:@"; "] : @"空"]];
    axs_btcs_prefsLog([diag componentsJoinedByString:@"\n"]);

    return result;
}

+ (void)axs_writeDiagnosticLog {
    // 枚举过程本身已写诊断；这里再触发一次，供“查看日志”入口手动刷新。
    [self axs_enumerateDevices];
}

@end
