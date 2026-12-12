#import "AxsBtCallSpeakerCallRoute.h"

#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>

#pragma mark - 动态消息发送辅助（不链接 TelephonyUtilities）

static id axs_cr_msg(id target, SEL sel) {
    if (!target || !sel) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(target, sel);
}

static id axs_cr_msgArg(id target, SEL sel, id arg) {
    if (!target || !sel) return nil;
    return ((id (*)(id, SEL, id))objc_msgSend)(target, sel, arg);
}

static BOOL axs_cr_msgBool(id target, SEL sel) {
    if (!target || !sel) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(target, sel);
}

static NSUInteger axs_cr_msgUInt(id target, SEL sel) {
    if (!target || !sel) return 0;
    return ((NSUInteger (*)(id, SEL))objc_msgSend)(target, sel);
}

/// 运行时获取 TelephonyUtilities 中的类；若尚未加载则 dlopen 私有框架（仅一次）。
static Class axs_cr_class(NSString *name) {
    Class cls = NSClassFromString(name);
    if (cls) return cls;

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
    return NSClassFromString(name);
}

@interface AxsBtCallSpeakerCallRoute ()
@property (nonatomic, strong) Class callCenterClass;
@property (nonatomic, copy) NSString *resolvedClassName;
@property (nonatomic, copy) NSArray<NSString *> *candidateClassNames;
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
        _callCenterClass = [self axs_resolveCallCenterClass];
    }
    return _callCenterClass;
}

/// 解析通话中心类：优先明文 TUCallCenter；找不到时遍历运行时类，
/// 找同时具备 sharedInstance / routeController / currentAudioAndVideoCallCount 的类
/// （只查方法存在性，不调用 sharedInstance，避免初始化副作用）。
- (Class)axs_resolveCallCenterClass {
    Class cls = axs_cr_class(@"TUCallCenter");
    if (cls) {
        self.resolvedClassName = @"TUCallCenter";
        return cls;
    }

    unsigned int count = 0;
    Class *classes = objc_copyClassList(&count);
    Class found = nil;
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    for (unsigned int i = 0; i < count; i++) {
        Class c = classes[i];
        if (!c || ![c respondsToSelector:@selector(sharedInstance)]) continue;
        if (class_getInstanceMethod(c, @selector(routeController)) &&
            class_getInstanceMethod(c, @selector(currentAudioAndVideoCallCount))) {
            NSString *cn = NSStringFromClass(c);
            [candidates addObject:cn];
            if (!found) found = c;
        }
    }
    free(classes);
    self.candidateClassNames = [candidates copy];
    if (found) {
        self.resolvedClassName = NSStringFromClass(found);
        return found;
    }
    return nil;
}

- (id)callCenter {
    Class cls = self.callCenterClass;
    if (!cls || ![cls respondsToSelector:@selector(sharedInstance)]) return nil;
    return axs_cr_msg(cls, @selector(sharedInstance));
}

- (BOOL)tuAvailable {
    return [self callCenter] != nil;
}

- (BOOL)hasActiveCall {
    id center = [self callCenter];
    if (!center) return NO;
    NSUInteger count = axs_cr_msgUInt(center, @selector(currentAudioAndVideoCallCount));
    if (count == 0) count = axs_cr_msgUInt(center, @selector(currentCallCount));
    return count > 0;
}

- (id)routeController {
    id center = [self callCenter];
    if (!center) return nil;
    return axs_cr_msg(center, @selector(routeController));
}

- (BOOL)routeControllerReady {
    return [self routeController] != nil;
}

- (NSArray *)axs_routes {
    id rc = [self routeController];
    if (!rc) return @[];
    id routes = axs_cr_msg(rc, @selector(routes));
    return [routes isKindOfClass:[NSArray class]] ? routes : @[];
}

- (NSString *)axs_routeDescription:(id)route {
    if (!route) return @"<nil>";
    NSString *name = axs_cr_msg(route, @selector(name));
    NSString *uid = axs_cr_msg(route, @selector(uniqueIdentifier));
    BOOL speaker = axs_cr_msgBool(route, @selector(isSpeaker));
    BOOL receiver = axs_cr_msgBool(route, @selector(isReceiver));
    BOOL bluetooth = axs_cr_msgBool(route, @selector(isBluetooth));
    BOOL picked = axs_cr_msgBool(route, @selector(isCurrentlyPicked));
    return [NSString stringWithFormat:@"%@{name=%@ uid=%@ speaker=%d receiver=%d bt=%d picked=%d}",
            NSStringFromClass([route class]),
            [name isKindOfClass:[NSString class]] && name.length ? name : @"",
            [uid isKindOfClass:[NSString class]] && uid.length ? uid : @"",
            speaker, receiver, bluetooth, picked];
}

- (NSString *)diagnosticDescription {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    Class cls = self.callCenterClass;
    [lines addObject:[NSString stringWithFormat:@"TUCallCenter 类=%@%@",
                      cls ? NSStringFromClass(cls) : @"未找到(框架未加载)",
                      (self.resolvedClassName && ![self.resolvedClassName isEqualToString:@"TUCallCenter"])
                          ? [NSString stringWithFormat:@"（运行时兜底命中，候选=%@）",
                             self.candidateClassNames ?: @[]]
                          : @""]];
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
        id picked = axs_cr_msg(rc, @selector(pickedRoute));
        [lines addObject:[NSString stringWithFormat:@"pickedRoute=%@", [self axs_routeDescription:picked]]];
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
}

- (NSArray<NSString *> *)liveBluetoothRouteNames {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (id route in [self axs_routes]) {
        if (!axs_cr_msgBool(route, @selector(isBluetooth))) continue;
        NSString *name = axs_cr_msg(route, @selector(name));
        if ([name isKindOfClass:[NSString class]] && name.length && ![names containsObject:name]) {
            [names addObject:name];
        }
    }
    return names;
}

/// 取目标路由：优先用控制器的 speakerRoute/receiverRoute 属性，缺失时从 routes 按标志位查找。
- (id)axs_targetRouteForSpeaker:(BOOL)speaker {
    id rc = [self routeController];
    if (!rc) return nil;

    id target = axs_cr_msg(rc, speaker ? @selector(speakerRoute) : @selector(receiverRoute));
    if (target) return target;

    SEL flag = speaker ? @selector(isSpeaker) : @selector(isReceiver);
    for (id route in [self axs_routes]) {
        if (axs_cr_msgBool(route, flag)) return route;
    }
    return nil;
}

- (BOOL)axs_pickSpeaker:(BOOL)speaker message:(NSString * _Nullable * _Nullable)message {
    NSMutableArray<NSString *> *log = [NSMutableArray array];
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

    if (picked && [picked isEqual:target]) {
        [log addObject:[NSString stringWithFormat:@"当前已是%@，无需重复 pick：%@",
                        speaker ? @"扬声器" : @"听筒", [self axs_routeDescription:target]]];
        if (message) *message = [log componentsJoinedByString:@"\n"];
        return YES;
    }

    axs_cr_msgArg(rc, @selector(pickRoute:), target);
    [log addObject:[NSString stringWithFormat:@"已调用 pickRoute: → %@", [self axs_routeDescription:target]]];
    if (picked) {
        [log addObject:[NSString stringWithFormat:@"切换前 picked=%@", [self axs_routeDescription:picked]]];
    }
    if (message) *message = [log componentsJoinedByString:@"\n"];
    return YES;
}

- (BOOL)pickSpeakerWithMessage:(NSString * _Nullable * _Nullable)message {
    return [self axs_pickSpeaker:YES message:message];
}

- (BOOL)pickReceiverWithMessage:(NSString * _Nullable * _Nullable)message {
    return [self axs_pickSpeaker:NO message:message];
}

- (id)axs_pickedRoute {
    id rc = [self routeController];
    return rc ? axs_cr_msg(rc, @selector(pickedRoute)) : nil;
}

- (BOOL)isSpeakerPicked {
    id picked = [self axs_pickedRoute];
    if (!picked) return NO;
    if (axs_cr_msgBool(picked, @selector(isSpeaker))) return YES;
    NSString *name = axs_cr_msg(picked, @selector(name));
    if ([name isKindOfClass:[NSString class]]) {
        NSString *lower = name.lowercaseString;
        if ([lower containsString:@"speaker"] || [lower containsString:@"扬声器"]) return YES;
    }
    return NO;
}

- (BOOL)isReceiverPicked {
    id picked = [self axs_pickedRoute];
    if (!picked) return NO;
    if (axs_cr_msgBool(picked, @selector(isReceiver))) return YES;
    NSString *name = axs_cr_msg(picked, @selector(name));
    if ([name isKindOfClass:[NSString class]]) {
        NSString *lower = name.lowercaseString;
        if ([lower containsString:@"receiver"] || [lower containsString:@"earpiece"] ||
            [lower containsString:@"听筒"]) return YES;
    }
    return NO;
}

@end
