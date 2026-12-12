#import "AxsBtCallSpeakerDeviceEnumerator.h"
#import "AxsBtCallSpeakerAddress.h"
#import <dlfcn.h>
#import <objc/message.h>

@implementation AxsBtCallSpeakerDeviceInfo
@end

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

+ (NSArray<AxsBtCallSpeakerDeviceInfo *> *)axs_devicesFromSelector:(SEL)sel {
    id mgr = [self axs_sharedManager];
    if (!mgr || ![mgr respondsToSelector:sel]) return @[];
    NSMutableArray *out = [NSMutableArray array];
    @try {
        NSArray *raw = ((NSArray * (*)(id, SEL))objc_msgSend)(mgr, sel);
        if (![raw isKindOfClass:[NSArray class]]) return @[];
        for (id d in raw) {
            @try {
                AxsBtCallSpeakerDeviceInfo *info = [[AxsBtCallSpeakerDeviceInfo alloc] init];
                if ([d respondsToSelector:@selector(address)]) {
                    NSString *rawAddress = ((NSString * (*)(id, SEL))objc_msgSend)(d, @selector(address)) ?: @"";
                    // 与 tweak 侧使用同一规范化函数，保证写入的 key 能被通话进程命中。
                    info.address = axs_btcallspeaker_normalizeAddress(rawAddress);
                }
                if ([d respondsToSelector:@selector(name)])
                    info.name = ((NSString * (*)(id, SEL))objc_msgSend)(d, @selector(name)) ?: @"";
                if ([d respondsToSelector:@selector(connected)])
                    info.connected = ((BOOL (*)(id, SEL))objc_msgSend)(d, @selector(connected));
                if ([d respondsToSelector:@selector(paired)])
                    info.paired = ((BOOL (*)(id, SEL))objc_msgSend)(d, @selector(paired));
                if ([d respondsToSelector:@selector(isAppleAudioDevice)])
                    info.audioDevice = ((BOOL (*)(id, SEL))objc_msgSend)(d, @selector(isAppleAudioDevice));
                if (info.address.length) [out addObject:info];
            } @catch (__unused NSException *e) {}
        }
    } @catch (__unused NSException *e) {}
    return out;
}

+ (NSArray<AxsBtCallSpeakerDeviceInfo *> *)axs_enumerateDevices {
    NSMutableDictionary<NSString *, AxsBtCallSpeakerDeviceInfo *> *merged = [NSMutableDictionary dictionary];

    for (AxsBtCallSpeakerDeviceInfo *d in [self axs_devicesFromSelector:@selector(pairedDevices)]) {
        merged[d.address] = d;
    }
    for (AxsBtCallSpeakerDeviceInfo *d in [self axs_devicesFromSelector:@selector(connectedDevices)]) {
        // 已连接信息更新/覆盖配对信息。
        AxsBtCallSpeakerDeviceInfo *old = merged[d.address];
        if (old) {
            d.paired = YES;
            if (d.name.length == 0) d.name = old.name;
            merged[d.address] = d;
        } else {
            merged[d.address] = d;
        }
    }

    NSMutableArray *list = [merged.allValues mutableCopy];
    [list sortUsingComparator:^NSComparisonResult(AxsBtCallSpeakerDeviceInfo *a, AxsBtCallSpeakerDeviceInfo *b) {
        if (a.connected != b.connected) return a.connected ? NSOrderedAscending : NSOrderedDescending;
        NSString *an = a.name.length ? a.name : @"";
        NSString *bn = b.name.length ? b.name : @"";
        return [an localizedCaseInsensitiveCompare:bn];
    }];
    return list;
}

@end
