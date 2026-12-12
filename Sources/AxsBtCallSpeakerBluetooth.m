#import "AxsBtCallSpeakerBluetooth.h"
#import "AxsBtCallSpeakerAddress.h"
#import <dlfcn.h>
#import <objc/message.h>

@implementation AxsBtCallSpeakerBluetoothDevice
@end

#pragma mark - 通知名 / 地址格式辅助

/// 优先用 dlsym 取系统框架导出的真实通知名常量；取不到时用字符串字面量（系统 post 的名字通常就是该字符串）。
static NSString *axs_bt_notificationName(NSString *literal) {
    @try {
        void *sym = dlsym(RTLD_DEFAULT, [literal UTF8String]);
        if (sym) {
            NSString *real = *(NSString * __unsafe_unretained *)sym;
            if ([real isKindOfClass:[NSString class]] && real.length) return real;
        }
    } @catch (__unused NSException *e) {}
    return literal;
}

static AxsBtCallSpeakerBTEventKind axs_bt_kindForName(NSString *name) {
    if (![name isKindOfClass:[NSString class]]) return AxsBtCallSpeakerBTEventUnknown;
    if ([name containsString:@"ConnectSuccess"]) return AxsBtCallSpeakerBTEventConnectSuccess;
    if ([name containsString:@"DisconnectSuccess"]) return AxsBtCallSpeakerBTEventDisconnectSuccess;
    if ([name containsString:@"ConnectionStatusChanged"]) return AxsBtCallSpeakerBTEventStatusChanged;
    return AxsBtCallSpeakerBTEventDeviceChanged;
}

/// 规范化 MAC（12 位小写 hex）的多种可能表示，用于 deviceFromAddressString: 兼容不同格式。
static NSArray<NSString *> *axs_bt_addressVariants(NSString *norm) {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    if (![norm isKindOfClass:[NSString class]] || norm.length == 0) return out;
    [out addObject:norm];
    [out addObject:norm.uppercaseString];
    if (norm.length == 12) {
        NSMutableString *colonUpper = [NSMutableString string];
        NSMutableString *colonLower = [NSMutableString string];
        for (NSUInteger i = 0; i < 12; i += 2) {
            if (i > 0) { [colonUpper appendString:@":"]; [colonLower appendString:@":"]; }
            NSString *pair = [norm substringWithRange:NSMakeRange(i, 2)];
            [colonUpper appendString:pair.uppercaseString];
            [colonLower appendString:pair.lowercaseString];
        }
        [out addObject:colonUpper];
        [out addObject:colonLower];
    }
    return out;
}

/// 从一个“可能是 BluetoothDevice 的对象”提取地址/名称/连接状态。
/// BluetoothManager 自身没有 address 方法，因此以 address/name 作为设备判定，避免误读全局状态。
static BOOL axs_bt_extractDevice(id dev, NSString **outAddress, NSString **outName, BOOL *outConnected) {
    if (!dev || ![dev isKindOfClass:[NSObject class]]) return NO;
    BOOL found = NO;
    @try {
        if ([dev respondsToSelector:@selector(address)]) {
            NSString *a = ((NSString * (*)(id, SEL))objc_msgSend)(dev, @selector(address));
            if ([a isKindOfClass:[NSString class]] && a.length) {
                NSString *norm = axs_btcallspeaker_normalizeAddress(a);
                if (norm.length) { if (outAddress) *outAddress = norm; found = YES; }
            }
        }
        if ([dev respondsToSelector:@selector(name)]) {
            NSString *n = ((NSString * (*)(id, SEL))objc_msgSend)(dev, @selector(name));
            if ([n isKindOfClass:[NSString class]] && n.length) { if (outName) *outName = n; found = YES; }
        }
        if ([dev respondsToSelector:@selector(connected)]) {
            if (outConnected) *outConnected = ((BOOL (*)(id, SEL))objc_msgSend)(dev, @selector(connected));
        }
    } @catch (__unused NSException *e) {}
    return found;
}

static void axs_bt_handleNote(NSNotification *note,
                             AxsBtCallSpeakerBTEventHandler handler,
                             AxsBtCallSpeakerBTEventKind kind) {
    if (!handler) return;
    @try {
        id obj = note.object;
        NSDictionary *ui = [note.userInfo isKindOfClass:[NSDictionary class]] ? note.userInfo : nil;

        NSString *addr = nil, *name = nil;
        BOOL connected = NO;

        // 1) object 本身可能就是 BluetoothDevice。
        axs_bt_extractDevice(obj, &addr, &name, &connected);

        // 2) userInfo 里可能携带设备对象。
        if (!addr && !name && ui) {
            for (id value in ui.allValues) {
                if (axs_bt_extractDevice(value, &addr, &name, &connected)) break;
            }
        }

        // 3) userInfo 里的设备名字段（BluetoothNotificationNameKey 等）。
        if (!name && ui) {
            NSArray<NSString *> *nameKeys = @[
                @"BluetoothNotificationNameKey", @"Name", @"DeviceName",
                @"BluetoothDeviceName", @"name", @"deviceName"
            ];
            for (NSString *k in nameKeys) {
                id v = ui[k];
                if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) {
                    name = v;
                    break;
                }
            }
        }

        // 4) 事件类型是权威信号：连接成功/断开成功直接决定状态。
        if (kind == AxsBtCallSpeakerBTEventConnectSuccess) connected = YES;
        else if (kind == AxsBtCallSpeakerBTEventDisconnectSuccess) connected = NO;

        NSString *raw = [NSString stringWithFormat:@"kind=%ld object=%@ userInfo=%@",
                         (long)kind,
                         NSStringFromClass([obj class]) ?: @"nil",
                         ui ?: @{}];
        if (raw.length > 800) raw = [[raw substringToIndex:800] stringByAppendingString:@"…"];

        handler(kind, addr, name, connected, raw);
    } @catch (__unused NSException *e) {}
}

@implementation AxsBtCallSpeakerBluetooth

#pragma mark - 运行时加载私有 BluetoothManager

/// 拿到 BluetoothManager 类：优先用已加载的类，否则 dlopen 私有框架。
+ (Class)axs_managerClass {
    static Class cachedClass;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class cls = NSClassFromString(@"BluetoothManager");
        if (!cls) {
            const char *paths[] = {
                "/System/Library/PrivateFrameworks/BluetoothManager.framework/BluetoothManager",
                "/System/Library/PrivateFrameworks/BluetoothManager.framework/BluetoothManager"
            };
            for (size_t i = 0; i < sizeof(paths) / sizeof(paths[0]); i++) {
                void *handle = dlopen(paths[i], RTLD_LAZY | RTLD_GLOBAL);
                if (handle) {
                    cls = NSClassFromString(@"BluetoothManager");
                    if (cls) break;
                }
            }
        }
        cachedClass = cls;
    });
    return cachedClass;
}

+ (BOOL)axs_isAvailable {
    return [self axs_managerClass] != Nil;
}

/// 在专用串行队列上调用 BluetoothManager，避免与系统蓝牙栈竞争。
+ (id)axs_sharedManager {
    Class cls = [self axs_managerClass];
    if (!cls) return nil;

    static dispatch_queue_t queue;
    static dispatch_once_t qToken;
    dispatch_once(&qToken, ^{
        queue = dispatch_queue_create("com.axs.btcallspeaker.btmgr", DISPATCH_QUEUE_SERIAL);
    });

    __block id manager = nil;
    dispatch_sync(queue, ^{
        @try {
            // 头文件要求首次 sharedInstance 前设置回调队列；不同版本可能没有该方法，做保护。
            if ([cls respondsToSelector:@selector(setSharedInstanceQueue:)]) {
                ((void (*)(id, SEL, dispatch_queue_t))objc_msgSend)(cls, @selector(setSharedInstanceQueue:), queue);
            }
            if ([cls respondsToSelector:@selector(sharedInstance)]) {
                manager = ((id (*)(id, SEL))objc_msgSend)(cls, @selector(sharedInstance));
            }
        } @catch (__unused NSException *e) {
            manager = nil;
        }
    });
    return manager;
}

#pragma mark - 设备枚举

+ (NSArray<AxsBtCallSpeakerBluetoothDevice *> *)axs_devicesFromSelector:(SEL)selector {
    id manager = [self axs_sharedManager];
    if (!manager || ![manager respondsToSelector:selector]) return @[];

    NSMutableArray<AxsBtCallSpeakerBluetoothDevice *> *result = [NSMutableArray array];
    @try {
        NSArray *raw = ((NSArray * (*)(id, SEL))objc_msgSend)(manager, selector);
        if (![raw isKindOfClass:[NSArray class]]) return @[];
        for (id device in raw) {
            @try {
                AxsBtCallSpeakerBluetoothDevice *d = [[AxsBtCallSpeakerBluetoothDevice alloc] init];
                if ([device respondsToSelector:@selector(address)]) {
                    NSString *rawAddress = ((NSString * (*)(id, SEL))objc_msgSend)(device, @selector(address)) ?: @"";
                    // 统一规范化后再作为配置匹配键，避免进程间 MAC 格式差异导致失配。
                    d.address = axs_btcallspeaker_normalizeAddress(rawAddress);
                }
                if ([device respondsToSelector:@selector(name)]) {
                    d.name = ((NSString * (*)(id, SEL))objc_msgSend)(device, @selector(name)) ?: @"";
                }
                if ([device respondsToSelector:@selector(connected)]) {
                    d.connected = ((BOOL (*)(id, SEL))objc_msgSend)(device, @selector(connected));
                }
                if ([device respondsToSelector:@selector(paired)]) {
                    d.paired = ((BOOL (*)(id, SEL))objc_msgSend)(device, @selector(paired));
                }
                if ([device respondsToSelector:@selector(isAppleAudioDevice)]) {
                    d.audioDevice = ((BOOL (*)(id, SEL))objc_msgSend)(device, @selector(isAppleAudioDevice));
                }
                if (d.address.length) [result addObject:d];
            } @catch (__unused NSException *e) {}
        }
    } @catch (__unused NSException *e) {}
    return result;
}

+ (NSArray<AxsBtCallSpeakerBluetoothDevice *> *)axs_connectedDevices {
    return [self axs_devicesFromSelector:@selector(connectedDevices)];
}

+ (NSArray<AxsBtCallSpeakerBluetoothDevice *> *)axs_connectingDevices {
    return [self axs_devicesFromSelector:@selector(connectingDevices)];
}

+ (NSArray<AxsBtCallSpeakerBluetoothDevice *> *)axs_pairedDevices {
    return [self axs_devicesFromSelector:@selector(pairedDevices)];
}

+ (BOOL)axs_audioConnected {
    id manager = [self axs_sharedManager];
    if (!manager || ![manager respondsToSelector:@selector(audioConnected)]) return NO;
    @try {
        return ((BOOL (*)(id, SEL))objc_msgSend)(manager, @selector(audioConnected));
    } @catch (__unused NSException *e) {
        return NO;
    }
}

+ (BOOL)axs_managerConnected {
    id manager = [self axs_sharedManager];
    if (!manager || ![manager respondsToSelector:@selector(connected)]) return NO;
    @try {
        return ((BOOL (*)(id, SEL))objc_msgSend)(manager, @selector(connected));
    } @catch (__unused NSException *e) {
        return NO;
    }
}

+ (AxsBtCallSpeakerBluetoothDevice *)axs_deviceForAddress:(NSString *)normalizedAddress {
    if (![normalizedAddress isKindOfClass:[NSString class]] || normalizedAddress.length == 0) return nil;
    id manager = [self axs_sharedManager];
    if (!manager || ![manager respondsToSelector:@selector(deviceFromAddressString:)]) return nil;

    for (NSString *addr in axs_bt_addressVariants(normalizedAddress)) {
        @try {
            id device = ((id (*)(id, SEL, id))objc_msgSend)(manager,
                                                            @selector(deviceFromAddressString:),
                                                            addr);
            if (!device) continue;
            AxsBtCallSpeakerBluetoothDevice *d = [[AxsBtCallSpeakerBluetoothDevice alloc] init];
            if ([device respondsToSelector:@selector(address)]) {
                NSString *raw = ((NSString * (*)(id, SEL))objc_msgSend)(device, @selector(address));
                d.address = axs_btcallspeaker_normalizeAddress(raw) ?: normalizedAddress;
            } else {
                d.address = normalizedAddress;
            }
            if ([device respondsToSelector:@selector(name)]) {
                NSString *n = ((NSString * (*)(id, SEL))objc_msgSend)(device, @selector(name));
                if ([n isKindOfClass:[NSString class]]) d.name = n;
            }
            if ([device respondsToSelector:@selector(connected)]) {
                d.connected = ((BOOL (*)(id, SEL))objc_msgSend)(device, @selector(connected));
            }
            if ([device respondsToSelector:@selector(paired)]) {
                d.paired = ((BOOL (*)(id, SEL))objc_msgSend)(device, @selector(paired));
            }
            if ([device respondsToSelector:@selector(isAppleAudioDevice)]) {
                d.audioDevice = ((BOOL (*)(id, SEL))objc_msgSend)(device, @selector(isAppleAudioDevice));
            }
            return d;
        } @catch (__unused NSException *e) {}
    }
    return nil;
}

#pragma mark - 连接/断开事件监听

+ (void)axs_startConnectionMonitorWithHandler:(AxsBtCallSpeakerBTEventHandler)handler {
    static dispatch_once_t onceToken;
    static NSMutableArray *observers;
    dispatch_once(&onceToken, ^{
        observers = [NSMutableArray array];
        Class cls = [self axs_managerClass]; // 触发框架加载
        if (!cls) return;
        // 关键：显式创建 sharedInstance，BluetoothManager 才会向蓝牙守护进程建立 XPC 订阅，
        // 后续连接/断开事件才会在本进程 post 通知（仅 dlopen 类而不初始化单例，可能收不到事件）。
        (void)[self axs_sharedManager];

        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        NSArray<NSString *> *literals = @[
            @"BluetoothConnectionStatusChangedNotification",
            @"BluetoothDeviceConnectSuccessNotification",
            @"BluetoothDeviceDisconnectSuccessNotification",
            @"BluetoothDeviceConnectFailedNotification",
            @"BluetoothDeviceDisconnectFailedNotification",
            @"BluetoothDeviceChangedNotification",
            @"BluetoothDeviceUpdatedNotification",
            @"BluetoothPairedStatusChangedNotification",
            @"BluetoothAvailabilityChangedNotification",
            @"BluetoothStateChangedNotification",
        ];

        for (NSString *literal in literals) {
            @try {
                NSString *name = axs_bt_notificationName(literal);
                AxsBtCallSpeakerBTEventKind kind = axs_bt_kindForName(literal);
                id observer = [nc addObserverForName:name
                                              object:nil
                                               queue:[NSOperationQueue mainQueue]
                                          usingBlock:^(NSNotification *note) {
                    axs_bt_handleNote(note, handler, kind);
                }];
                if (observer) [observers addObject:observer];
            } @catch (__unused NSException *e) {}
        }
    });
}

#pragma mark - 策略匹配

+ (NSString *)axs_policyForConnectedDevicesWithPolicies:(NSDictionary<NSString *, NSString *> *)policies
                                          matchedDevice:(NSString * _Nullable * _Nullable)matchedName {
    if (![policies isKindOfClass:[NSDictionary class]] || policies.count == 0) return nil;

    NSArray<AxsBtCallSpeakerBluetoothDevice *> *connected = [self axs_connectedDevices];
    if (connected.count == 0) return nil;

    AxsBtCallSpeakerBluetoothDevice *audioMatch = nil;
    AxsBtCallSpeakerBluetoothDevice *anyMatch = nil;

    for (AxsBtCallSpeakerBluetoothDevice *d in connected) {
        NSString *policy = policies[d.address];
        if (![policy isKindOfClass:[NSString class]] || policy.length == 0) continue;
        if (!anyMatch) anyMatch = d;
        if (d.audioDevice && !audioMatch) audioMatch = d;
    }

    AxsBtCallSpeakerBluetoothDevice *chosen = audioMatch ?: anyMatch;
    if (!chosen) return nil;
    if (matchedName) *matchedName = chosen.name.length ? chosen.name : chosen.address;
    return policies[chosen.address];
}

@end
