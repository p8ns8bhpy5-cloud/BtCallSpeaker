#import "AxsBtCallSpeakerCallRoute.h"

#import <dlfcn.h>
#import <objc/message.h>

#pragma mark - 安全动态消息发送
// 所有调用都先校验 target 与 selector 响应，nil / 不响应时返回安全值，
// 避免在 SpringBoard 等进程里因未识别 selector 触发 NSInvalidArgumentException 崩溃。

static id axs_cr_msg(id target, SEL sel) {
    if (!target || !sel) return nil;
    if (![target respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(target, sel);
}

static id axs_cr_msgArg(id target, SEL sel, id arg) {
    if (!target || !sel || ![target respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL, id))objc_msgSend)(target, sel, arg);
}

static BOOL axs_cr_msgBool(id target, SEL sel) {
    if (!target || !sel || ![target respondsToSelector:sel]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(target, sel);
}

static NSUInteger axs_cr_msgUInt(id target, SEL sel) {
    if (!target || !sel || ![target respondsToSelector:sel]) return 0;
    return ((NSUInteger (*)(id, SEL))objc_msgSend)(target, sel);
}

/// 仅在“通话接通后”调用（此时系统已加载 TelephonyUtilities）。
/// 先明文查找 TUCallCenter；找不到再在 @try 内 dlopen 一次。
/// 注意：绝不在启动阶段调用，也不做 objc_copyClassList 全运行时类遍历
/// （该遍历 + 主动 dlopen 在 SpringBoard 启动早期后台线程可能引发崩溃/死锁，导致安全模式）。
static Class axs_cr_resolveCallCenterClass(NSString * _Nullable *outName) {
    Class cls = NSClassFromString(@"TUCallCenter");
    if (cls) {
        if (outName) *outName = @"TUCallCenter";
        return cls;
    }

    @try {
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            static const char *kPaths[] = {
                "/System/Library/PrivateFrameworks/TelephonyUtilities.framework/TelephonyUtilities",
                "/System/Library/Frameworks/TelephonyUtilities.framework/TelephonyUtilities",
            };
            for (NSUInteger i = 0; i < sizeof(kPaths) / sizeof(kPaths[0]); i++) {
                void *handle = dlopen(kPaths[i], RTLD_NOW | RTLD_GLOBAL);
                if (handle) break;
            }
        });
    } @catch (__unused NSException *e) {
        // dlopen 失败不影响主流程，返回 nil 即可。
    }

    cls = NSClassFromString(@"TUCallCenter");
    if (cls) {
        if (outName) *outName = @"TUCallCenter(dlopened)";
        return cls;
    }
    if (outName) *outName = nil;
    return nil;
}

@interface AxsBtCallSpeakerCallRoute ()
@property (nonatomic, strong) Class callCenterClass;
@property (nonatomic, copy) NSString *resolvedClassName;
@end

@implementation AxsBtCallSpeakerCallRoute

+ (instancetype)shared {
    static AxsBtCallSpeakerCallRoute *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (Class)callCenterClass {
    if (!_callCenterClass) {
        NSString *name = nil;
        _callCenterClass = axs_cr_resolveCallCenterClass(&name);
        self.resolvedClassName = name;
    }
    return _callCenterClass;
}

- (id)callCenter {
    @try {
        Class cls = self.callCenterClass;
        if (!cls || ![cls respondsToSelector:@selector(sharedInstance)]) return nil;
        return ((id (*)(id, SEL))objc_msgSend)(cls, @selector(sharedInstance));
    } @catch (__unused NSException *e) {
        return nil;
    }
}

- (BOOL)tuAvailable {
    return [self callCenter] != nil;
}

- (BOOL)hasActiveCall {
    @try {
        id center = [self callCenter];
        if (!center) return NO;
        NSUInteger count = axs_cr_msgUInt(center, @selector(currentAudioAndVideoCallCount));
        if (count == 0) count = axs_cr_msgUInt(center, @selector(currentCallCount));
        return count > 0;
    } @catch (__unused NSException *e) {
        return NO;
    }
}

- (id)routeController {
    @try {
        id center = [self callCenter];
        if (!center) return nil;
        return axs_cr_msg(center, @selector(routeController));
    } @catch (__unused NSException *e) {
        return nil;
    }
}

- (BOOL)routeControllerReady {
    return [self routeController] != nil;
}

- (NSArray *)axs_routes {
    @try {
        id rc = [self routeController];
        if (!rc) return @[];
        id routes = axs_cr_msg(rc, @selector(routes));
        return [routes isKindOfClass:[NSArray class]] ? routes : @[];
    } @catch (__unused NSException *e) {
        return @[];
    }
}

- (NSString *)axs_routeDescription:(id)route {
    if (!route) return @"<nil>";
    @try {
        NSString *name = axs_cr_msg(route, @selector(name));
        NSString *uid = axs_cr_msg(route, @selector(uniqueIdentifier));
        BOOL speaker = axs_cr_msgBool(route, @selector(isSpeaker));
        BOOL receiver = axs_cr_msgBool(route, @selector(isReceiver));
        BOOL bluetooth = axs_cr_msgBool(route, @selector(isBluetooth));
        BOOL picked = axs_cr_msgBool(route, @selector(isCurrentlyPicked));
        NSString *clsName = NSStringFromClass([route class]) ?: @"?";
        return [NSString stringWithFormat:@"%@{name=%@ uid=%@ speaker=%d receiver=%d bt=%d picked=%d}",
                clsName,
                [name isKindOfClass:[NSString class]] ? name : @"",
                [uid isKindOfClass:[NSString class]] ? uid : @"",
                speaker, receiver, bluetooth, picked];
    } @catch (__unused NSException *e) {
        return @"<route描述异常>";
    }
}

- (NSString *)diagnosticDescription {
    @try {
        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        Class cls = self.callCenterClass;
        [lines addObject:[NSString stringWithFormat:@"TUCallCenter 类=%@",
                          cls ? (self.resolvedClassName ?: NSStringFromClass(cls)) : @"未找到(框架未加载)"]];
        id center = [self callCenter];
        [lines addObject:[NSString stringWithFormat:@"sharedInstance=%@ 通话数=%lu",
                          center ? @"有" : @"无", (unsigned long)[self hasActiveCall]]];

        // 备用通道诊断：TUAudioDeviceController（setCurrentAudioOutputDeviceToDeviceWithUID:）。
        id audioCtrl = axs_cr_msg(center, @selector(audioDeviceController));
        NSUInteger outDevCount = 0;
        if (audioCtrl && [audioCtrl respondsToSelector:@selector(outputDevices)]) {
            id devs = axs_cr_msg(audioCtrl, @selector(outputDevices));
            if ([devs isKindOfClass:[NSArray class]]) outDevCount = ((NSArray *)devs).count;
        }
        [lines addObject:[NSString stringWithFormat:@"audioDeviceController=%@ outputDevices=%lu",
                          audioCtrl ? NSStringFromClass([audioCtrl class]) : @"nil",
                          (unsigned long)outDevCount]];

        id rc = [self routeController];
        [lines addObject:[NSString stringWithFormat:@"routeController=%@",
                          rc ? NSStringFromClass([rc class]) : @"nil（通话路由尚未就绪）"]];
        if (rc) {
            [lines addObject:[NSString stringWithFormat:@"pickedRoute=%@",
                              [self axs_routeDescription:axs_cr_msg(rc, @selector(pickedRoute))]]];
            [lines addObject:[NSString stringWithFormat:@"speakerRoute=%@",
                              [self axs_routeDescription:axs_cr_msg(rc, @selector(speakerRoute))]]];
            [lines addObject:[NSString stringWithFormat:@"receiverRoute=%@",
                              [self axs_routeDescription:axs_cr_msg(rc, @selector(receiverRoute))]]];
            NSArray *routes = [self axs_routes];
            [lines addObject:[NSString stringWithFormat:@"routes(%lu):", (unsigned long)routes.count]];
            for (id route in routes) {
                [lines addObject:[NSString stringWithFormat:@"  - %@", [self axs_routeDescription:route]]];
            }
        }
        return [lines componentsJoinedByString:@"\n"];
    } @catch (NSException *e) {
        return [NSString stringWithFormat:@"TU 诊断异常: %@", e];
    }
}

- (NSArray<NSString *> *)liveBluetoothRouteNames {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    @try {
        for (id route in [self axs_routes]) {
            if (!axs_cr_msgBool(route, @selector(isBluetooth))) continue;
            NSString *name = axs_cr_msg(route, @selector(name));
            if ([name isKindOfClass:[NSString class]] && name.length &&
                ![names containsObject:name]) {
                [names addObject:name];
            }
        }
    } @catch (__unused NSException *e) {}
    return names;
}

/// 取目标路由：优先用控制器的 speakerRoute/receiverRoute 属性，缺失时从 routes 按标志位查找。
- (id)axs_targetRouteForSpeaker:(BOOL)speaker {
    @try {
        id rc = [self routeController];
        if (!rc) return nil;

        id target = axs_cr_msg(rc, speaker ? @selector(speakerRoute) : @selector(receiverRoute));
        if (target) return target;

        SEL flag = speaker ? @selector(isSpeaker) : @selector(isReceiver);
        for (id route in [self axs_routes]) {
            if (axs_cr_msgBool(route, flag)) return route;
        }
    } @catch (__unused NSException *e) {}
    return nil;
}

- (BOOL)axs_pickSpeaker:(BOOL)speaker force:(BOOL)force message:(NSString * _Nullable * _Nullable)message {
    NSMutableArray<NSString *> *log = [NSMutableArray array];
    @try {
        id rc = [self routeController];
        if (!rc) {
            [log addObject:@"TU routeController=nil（TUCallCenter 不可用或通话路由尚未就绪）"];
            if (message) *message = [log componentsJoinedByString:@"\n"];
            return NO;
        }

        id picked = axs_cr_msg(rc, @selector(pickedRoute));
        id target = [self axs_targetRouteForSpeaker:speaker];
        if (!target) {
            [log addObject:[NSString stringWithFormat:@"未找到%@路由（routes=%lu）",
                            speaker ? @"扬声器" : @"听筒", (unsigned long)[self axs_routes].count]];
            if (message) *message = [log componentsJoinedByString:@"\n"];
            return NO;
        }

        // 非强制模式下，TU 已 picked 到目标路由则跳过；强制模式（接通窗口对抗系统回拉）下每次都真正调用。
        if (!force && picked && [picked isEqual:target]) {
            [log addObject:[NSString stringWithFormat:@"当前已是%@，无需重复 pick：%@",
                            speaker ? @"扬声器" : @"听筒", [self axs_routeDescription:target]]];
            if (message) *message = [log componentsJoinedByString:@"\n"];
            return YES;
        }

        axs_cr_msgArg(rc, @selector(pickRoute:), target);
        [log addObject:[NSString stringWithFormat:@"%@pickRoute: → %@",
                        force ? @"强制 " : @"已调用 ", [self axs_routeDescription:target]]];
        if (picked) {
            [log addObject:[NSString stringWithFormat:@"切换前 picked=%@", [self axs_routeDescription:picked]]];
        }
        if (message) *message = [log componentsJoinedByString:@"\n"];
        return YES;
    } @catch (NSException *e) {
        [log addObject:[NSString stringWithFormat:@"pickRoute 异常: %@", e]];
        if (message) *message = [log componentsJoinedByString:@"\n"];
        return NO;
    }
}

- (BOOL)pickSpeakerWithMessage:(NSString * _Nullable * _Nullable)message {
    return [self axs_pickSpeaker:YES force:NO message:message];
}

- (BOOL)pickReceiverWithMessage:(NSString * _Nullable * _Nullable)message {
    return [self axs_pickSpeaker:NO force:NO message:message];
}

- (BOOL)forcePickSpeakerWithMessage:(NSString * _Nullable * _Nullable)message {
    return [self axs_pickSpeaker:YES force:YES message:message];
}

- (BOOL)forcePickReceiverWithMessage:(NSString * _Nullable * _Nullable)message {
    return [self axs_pickSpeaker:NO force:YES message:message];
}

- (id)axs_pickedRoute {
    @try {
        id rc = [self routeController];
        return rc ? axs_cr_msg(rc, @selector(pickedRoute)) : nil;
    } @catch (__unused NSException *e) {
        return nil;
    }
}

- (BOOL)isSpeakerPicked {
    @try {
        id picked = [self axs_pickedRoute];
        if (!picked) return NO;
        if (axs_cr_msgBool(picked, @selector(isSpeaker))) return YES;
        NSString *name = axs_cr_msg(picked, @selector(name));
        if ([name isKindOfClass:[NSString class]]) {
            NSString *lower = name.lowercaseString;
            if ([lower containsString:@"speaker"] || [lower containsString:@"扬声器"]) return YES;
        }
    } @catch (__unused NSException *e) {}
    return NO;
}

- (BOOL)isReceiverPicked {
    @try {
        id picked = [self axs_pickedRoute];
        if (!picked) return NO;
        if (axs_cr_msgBool(picked, @selector(isReceiver))) return YES;
        NSString *name = axs_cr_msg(picked, @selector(name));
        if ([name isKindOfClass:[NSString class]]) {
            NSString *lower = name.lowercaseString;
            if ([lower containsString:@"receiver"] || [lower containsString:@"earpiece"] ||
                [lower containsString:@"听筒"]) return YES;
        }
    } @catch (__unused NSException *e) {}
    return NO;
}

@end
