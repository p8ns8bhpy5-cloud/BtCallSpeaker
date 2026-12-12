#import "AxsBtCallSpeakerBluetooth.h"
#import "AxsBtCallSpeakerAddress.h"
#import <dlfcn.h>
#import <objc/message.h>

@implementation AxsBtCallSpeakerBluetoothDevice
@end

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

+ (NSArray<AxsBtCallSpeakerBluetoothDevice *> *)axs_pairedDevices {
    return [self axs_devicesFromSelector:@selector(pairedDevices)];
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
