#import "AxsBtCallSpeakerWXDiagnostic.h"
#import "AxsBtCallSpeakerPreferences.h"

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <mach-o/dyld.h>
#import <sys/sysctl.h>

// 诊断版版本号（仅日志展示，不影响 control/CI 版本）。
static NSString *const kAxsWXDiagVersion = @"1.7.0-beta2";
static NSString *const kAxsWXLogFileName = @"BtCallSpeaker.log";

// 私有 MPAVRoutingController 枚举总开关。
// 该类为系统私有、跨进程 XPC，虽已按真实类型安全读取，仍保留开关以便在真机异常时一键关闭。
static const BOOL kAxsWXEnableRoutingControllerDump = YES;

@interface AxsBtCallSpeakerWXDiagnostic ()
@property (nonatomic, strong) NSLock *logLock;
/// 所有可写日志句柄（全局路径 + 微信沙盒 Documents 双写，确保真机一定能取到）。
@property (nonatomic, strong) NSMutableArray<NSFileHandle *> *logHandles;
@property (nonatomic, strong) NSMutableArray<NSString *> *logPaths;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, assign) BOOL bootLogged;
@property (nonatomic, assign) BOOL sessionDumpLogged;
@property (nonatomic, assign) BOOL routingDumpLogged;
@property (nonatomic, copy) NSString *lastRouteSignature;
@property (nonatomic, assign) BOOL lastCallActive;
@end

@implementation AxsBtCallSpeakerWXDiagnostic

+ (instancetype)shared {
    static AxsBtCallSpeakerWXDiagnostic *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _logLock = [[NSLock alloc] init];
        _logHandles = [NSMutableArray array];
        _logPaths = [NSMutableArray array];
    }
    return self;
}

#pragma mark - 启动

- (void)axs_start {
    // ctor 内只做一次延迟派发，所有文件/音频/私有类访问都等微信主界面起来后在主线程执行，
    // 最大限度避免注入早期（dyld/启动阶段）触碰任何可能导致闪退的子系统。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @autoreleasepool {
            @try {
                [self axs_bootstrap];
            } @catch (NSException *e) {
                // 此时日志可能尚未打开，用 NSLog 兜底。
                NSLog(@"[BtCallSpeakerWX] bootstrap 异常(已捕获): %@", e);
            }
        }
    });
}

- (void)axs_bootstrap {
    [self axs_openLog];
    [self axs_log:@"================ 微信路由诊断版 %@ 已注入 ================", kAxsWXDiagVersion];
    [self axs_log:@"进程=%@ PID=%d 镜像=%s",
                  [NSProcessInfo processInfo].processName ?: @"?",
                  [NSProcessInfo processInfo].processIdentifier,
                  _dyld_get_image_name(0) ?: "?"];
    [self axs_log:@"Bundle=%@ 可执行=%@ iOS=%@ 机型=%@",
                  [[NSBundle mainBundle] bundleIdentifier] ?: @"<nil>",
                  [[NSBundle mainBundle] executablePath] ?: @"<nil>",
                  [UIDevice currentDevice].systemVersion ?: @"?",
                  [self axs_machineName]];
    [self axs_log:@"日志文件(%lu 个可写): %@",
                  (unsigned long)self.logPaths.count,
                  self.logPaths.count ? [self.logPaths componentsJoinedByString:@" | "] : @"<所有候选路径均不可写>"];

    // 配置快照（与主 dylib 同一偏好域）。
    [self axs_logConfigSnapshot];

    [self axs_install];
}

- (void)axs_install {
    // 1) 路由变化通知（系统级，微信进程内可收到）。
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self
           selector:@selector(axs_onRouteChange:)
               name:AVAudioSessionRouteChangeNotification
             object:nil];
    [nc addObserver:self
           selector:@selector(axs_onInterruption:)
               name:AVAudioSessionInterruptionNotification
             object:nil];
    [nc addObserver:self
           selector:@selector(axs_onMediaServicesReset:)
               name:AVAudioSessionMediaServicesWereResetNotification
             object:nil];

    // 2) 启动基线只做公开 API 的 AVAudioSession 快照（微信自身也在用，安全）。
    //    私有 MPAVRoutingController 枚举与微信私有类方法枚举延后到“通话建立后”，
    //    避免在微信启动早期、音频子系统未就绪时触碰私有类导致闪退。
    [self axs_dumpAudioSession:@"启动基线"];

    // 3) 1.0s 轮询：检测通话建立/结束、路由签名变化，通话期间持续记录。
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                     repeats:YES
                                                       block:^(NSTimer *t) {
        @try {
            [AxsBtCallSpeakerWXDiagnostic.shared axs_pollTick];
        } @catch (NSException *e) {
            [AxsBtCallSpeakerWXDiagnostic.shared axs_log:@"pollTick 异常: %@", e];
        }
    }];
    [[NSRunLoop mainRunLoop] addTimer:self.pollTimer forMode:NSRunLoopCommonModes];

    [self axs_log:@"诊断监听已安装：AVAudioSession 路由通知 + 1s 轮询（只读，不切换路由）。"];
}

#pragma mark - 配置快照

- (void)axs_logConfigSnapshot {
    @try {
        NSDictionary *prefs = axs_btcallspeaker_readPreferences();
        id enabled = prefs[@"enabled"];
        id autoRoute = prefs[@"autoRoute"];
        id wechatSupport = prefs[@"wechatSupport"];
        id policies = prefs[@"devicePolicies"];
        id names = prefs[@"deviceNames"];

        NSMutableArray *policyLines = [NSMutableArray array];
        if ([policies isKindOfClass:[NSDictionary class]]) {
            [(NSDictionary *)policies enumerateKeysAndObjectsUsingBlock:^(id key, id obj, BOOL *stop) {
                NSString *name = nil;
                if ([names isKindOfClass:[NSDictionary class]]) {
                    name = names[key];
                }
                [policyLines addObject:[NSString stringWithFormat:@"    %@ (%@) -> %@",
                                        key,
                                        [name isKindOfClass:[NSString class]] ? name : @"<无名>",
                                        obj]];
            }];
        }
        [self axs_log:@"偏好域 com.axs.btcallspeaker 快照: enabled=%@ autoRoute=%@ wechatSupport=%@ 已设置设备=%lu 台",
                      enabled ?: @"<缺省YES>", autoRoute ?: @"<缺省YES>",
                      wechatSupport ?: @"<缺省YES>", (unsigned long)policyLines.count];
        if (policyLines.count) {
            [self axs_log:@"设备策略:\n%@", [policyLines componentsJoinedByString:@"\n"]];
        } else {
            [self axs_log:@"设备策略为空（尚未在设置页勾选任何设备）。"];
        }
    } @catch (NSException *e) {
        [self axs_log:@"读取偏好异常: %@", e];
    }
}

#pragma mark - 轮询与通话判定

- (void)axs_pollTick {
    // 通话判定：PlayAndRecord + VoiceChat/VideoChat，或 currentRoute 出现通话端口。
    BOOL callActive = [self axs_isCallActive];
    if (callActive && !self.lastCallActive) {
        [self axs_log:@"★★★ 检测到微信通话/视频建立 ★★★"];
        self.sessionDumpLogged = NO;
        self.routingDumpLogged = NO;
        [self axs_dumpAudioSession:@"通话建立"];
        [self axs_probeWeChatVoIPClasses];
        // 私有路由控制器枚举延迟 0.6s，等通话音频链路稳定后再做，避免在通话建立瞬间触碰私有类。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self axs_dumpRoutingController:@"通话建立"];
        });
    } else if (!callActive && self.lastCallActive) {
        [self axs_log:@"★★★ 微信通话/视频结束 ★★★"];
        [self axs_dumpAudioSession:@"通话结束"];
        self.lastRouteSignature = nil;
    }
    self.lastCallActive = callActive;

    // 通话期间：路由签名变化时记录（用户手动切蓝牙/扬声器、系统自动切换都会触发）。
    if (callActive) {
        NSString *sig = [self axs_routeSignature];
        if (sig.length && ![sig isEqualToString:self.lastRouteSignature]) {
            [self axs_log:@"[路由变化] %@", sig];
            [self axs_dumpAudioSession:@"通话中路由变化"];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [self axs_dumpRoutingController:@"通话中路由变化"];
            });
            self.lastRouteSignature = sig;
        }
    }
}

- (BOOL)axs_isCallActive {
    @try {
        AVAudioSession *s = [AVAudioSession sharedInstance];
        NSString *cat = s.category ?: @"";
        NSString *mode = s.mode ?: @"";
        if ([cat isEqualToString:AVAudioSessionCategoryPlayAndRecord] &&
            ([mode isEqualToString:AVAudioSessionModeVoiceChat] ||
             [mode isEqualToString:AVAudioSessionModeVideoChat])) {
            return YES;
        }
        // 兜底：当前输出含蓝牙 HFP / 听筒 / 扬声器且处于 PlayAndRecord。
        if ([cat isEqualToString:AVAudioSessionCategoryPlayAndRecord]) {
            for (AVAudioSessionPortDescription *out in s.currentRoute.outputs) {
                NSString *pt = out.portType ?: @"";
                if ([pt isEqualToString:AVAudioSessionPortBuiltInReceiver] ||
                    [pt isEqualToString:AVAudioSessionPortBuiltInSpeaker] ||
                    [pt isEqualToString:AVAudioSessionPortBluetoothHFP] ||
                    [pt isEqualToString:AVAudioSessionPortBluetoothA2DP]) {
                    return YES;
                }
            }
        }
    } @catch (__unused NSException *e) {}
    return NO;
}

#pragma mark - 通知

- (void)axs_onRouteChange:(NSNotification *)note {
    @try {
        NSUInteger reason = [note.userInfo[AVAudioSessionRouteChangeReasonKey] unsignedIntegerValue];
        NSString *reasonText = [self axs_routeChangeReasonText:reason];
        [self axs_log:@"[系统通知] AVAudioSessionRouteChange reason=%lu(%@) previousRoute=%@",
                      (unsigned long)reason, reasonText,
                      [self axs_routeDescriptionFromRoute:note.userInfo[AVAudioSessionRouteChangePreviousRouteKey]]];
        // 通知到达时延迟一点点，等系统路由稳定后再快照。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self axs_dumpAudioSession:[NSString stringWithFormat:@"通知后 reason=%@", reasonText]];
        });
    } @catch (NSException *e) {
        [self axs_log:@"routeChange 处理异常: %@", e];
    }
}

- (void)axs_onInterruption:(NSNotification *)note {
    @try {
        NSUInteger type = [note.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
        [self axs_log:@"[系统通知] AVAudioSessionInterruption type=%lu(%@)",
                      (unsigned long)type, type == 1 ? @"Began" : @"Ended"];
    } @catch (__unused NSException *e) {}
}

- (void)axs_onMediaServicesReset:(NSNotification *)note {
    [self axs_log:@"[系统通知] MediaServicesWereReset（音频服务重启，路由可能重建）"];
}

#pragma mark - AVAudioSession 完整快照

- (void)axs_dumpAudioSession:(NSString *)tag {
    @try {
        AVAudioSession *s = [AVAudioSession sharedInstance];
        NSMutableArray *lines = [NSMutableArray array];
        [lines addObject:[NSString stringWithFormat:@"──── AVAudioSession 快照【%@】────", tag]];
        [lines addObject:[NSString stringWithFormat:@"category=%@ mode=%@ options=0x%lx",
                          s.category ?: @"<nil>", s.mode ?: @"<nil>", (unsigned long)s.categoryOptions]];
        [lines addObject:[NSString stringWithFormat:@"categoryOptions 明细: %@", [self axs_categoryOptionsText:s.categoryOptions]]];
        BOOL active = NO;
        @try {
            id v = [s valueForKey:@"isActive"];
            if ([v respondsToSelector:@selector(boolValue)]) active = [v boolValue];
        } @catch (__unused NSException *e) {}
        [lines addObject:[NSString stringWithFormat:@"isActive=%d sampleRate=%.0f IOBufferDuration=%.4f outputLatency=%.4f",
                          active, s.sampleRate, s.IOBufferDuration, s.outputLatency]];
        [lines addObject:[NSString stringWithFormat:@"preferredInput=%@", [self axs_portDescription:s.preferredInput]]];
        [lines addObject:[NSString stringWithFormat:@"currentRoute: %@", [self axs_routeDescription:s.currentRoute]]];

        NSMutableArray *outs = [NSMutableArray array];
        for (AVAudioSessionPortDescription *p in s.currentRoute.outputs) {
            [outs addObject:[self axs_portDescription:p]];
        }
        [lines addObject:[NSString stringWithFormat:@"currentRoute.outputs(%lu):\n%@",
                          (unsigned long)outs.count, outs.count ? [outs componentsJoinedByString:@"\n"] : @"  <空>"]];

        NSMutableArray *ins = [NSMutableArray array];
        for (AVAudioSessionPortDescription *p in s.currentRoute.inputs) {
            [ins addObject:[self axs_portDescription:p]];
        }
        [lines addObject:[NSString stringWithFormat:@"currentRoute.inputs(%lu):\n%@",
                          (unsigned long)ins.count, ins.count ? [ins componentsJoinedByString:@"\n"] : @"  <空>"]];

        NSMutableArray *availIn = [NSMutableArray array];
        for (AVAudioSessionPortDescription *p in s.availableInputs) {
            [availIn addObject:[self axs_portDescription:p]];
        }
        [lines addObject:[NSString stringWithFormat:@"availableInputs(%lu):\n%@",
                          (unsigned long)availIn.count, availIn.count ? [availIn componentsJoinedByString:@"\n"] : @"  <空>"]];

        // 系统是否认为有蓝牙输出可用（不强制，仅读取）。isBluetoothAvailable 为高版本/私有属性，KVC 容错读取。
        BOOL btAvailable = NO;
        @try {
            id v = [s valueForKey:@"isBluetoothAvailable"];
            if ([v respondsToSelector:@selector(boolValue)]) btAvailable = [v boolValue];
        } @catch (__unused NSException *e) {}
        [lines addObject:[NSString stringWithFormat:@"isBluetoothAvailable=%d isOtherAudioPlaying=%d",
                          btAvailable, s.otherAudioPlaying]];

        [self axs_log:@"%@", [lines componentsJoinedByString:@"\n"]];
    } @catch (NSException *e) {
        [self axs_log:@"dumpAudioSession 异常: %@", e];
    }
}

- (NSString *)axs_routeSignature {
    @try {
        AVAudioSession *s = [AVAudioSession sharedInstance];
        NSMutableArray *parts = [NSMutableArray array];
        for (AVAudioSessionPortDescription *p in s.currentRoute.outputs) {
            [parts addObject:[NSString stringWithFormat:@"%@/%@/%@",
                              p.portType ?: @"", p.portName ?: @"", p.UID ?: @""]];
        }
        return [parts componentsJoinedByString:@"|"];
    } @catch (__unused NSException *e) {
        return nil;
    }
}

- (NSString *)axs_routeDescription:(AVAudioSessionRouteDescription *)route {
    if (!route) return @"<nil>";
    NSMutableArray *parts = [NSMutableArray array];
    for (AVAudioSessionPortDescription *p in route.outputs) {
        [parts addObject:[self axs_portDescription:p]];
    }
    for (AVAudioSessionPortDescription *p in route.inputs) {
        [parts addObject:[NSString stringWithFormat:@"[in]%@", [self axs_portDescription:p]]];
    }
    return parts.count ? [parts componentsJoinedByString:@" ; "] : @"<空路由>";
}

- (NSString *)axs_routeDescriptionFromRoute:(AVAudioSessionRouteDescription *)route {
    return [self axs_routeDescription:route];
}

- (NSString *)axs_portDescription:(AVAudioSessionPortDescription *)p {
    if (!p) return @"<nil>";
    NSMutableString *s = [NSMutableString string];
    [s appendFormat:@"    - type=%@ name=%@ UID=%@", p.portType ?: @"<nil>", p.portName ?: @"<nil>", p.UID ?: @"<nil>"];
    // 蓝牙端口额外信息（如果系统提供）。bluetoothPortName 为高版本属性，KVC 容错读取。
    @try {
        if ([p.portType isEqualToString:AVAudioSessionPortBluetoothHFP] ||
            [p.portType isEqualToString:AVAudioSessionPortBluetoothA2DP] ||
            [p.portType isEqualToString:AVAudioSessionPortBluetoothLE]) {
            id btName = [p valueForKey:@"bluetoothPortName"];
            if ([btName isKindOfClass:[NSString class]] && [(NSString *)btName length]) {
                [s appendFormat:@" bluetoothPortName=%@", btName];
            }
        }
    } @catch (__unused NSException *e) {}
    return s;
}

- (NSString *)axs_categoryOptionsText:(AVAudioSessionCategoryOptions)opts {
    NSMutableArray *names = [NSMutableArray array];
    if (opts & AVAudioSessionCategoryOptionMixWithOthers) [names addObject:@"MixWithOthers"];
    if (opts & AVAudioSessionCategoryOptionDuckOthers) [names addObject:@"DuckOthers"];
    if (opts & AVAudioSessionCategoryOptionAllowBluetooth) [names addObject:@"AllowBluetooth"];
    if (opts & AVAudioSessionCategoryOptionAllowBluetoothA2DP) [names addObject:@"AllowBluetoothA2DP"];
    if (opts & AVAudioSessionCategoryOptionAllowAirPlay) [names addObject:@"AllowAirPlay"];
    if (opts & AVAudioSessionCategoryOptionDefaultToSpeaker) [names addObject:@"DefaultToSpeaker"];
    if (opts & AVAudioSessionCategoryOptionInterruptSpokenAudioAndMixWithOthers) [names addObject:@"InterruptSpokenAudio"];
    return names.count ? [names componentsJoinedByString:@"|"] : @"<none>";
}

- (NSString *)axs_routeChangeReasonText:(NSUInteger)reason {
    switch (reason) {
        case AVAudioSessionRouteChangeReasonUnknown: return @"Unknown";
        case AVAudioSessionRouteChangeReasonNewDeviceAvailable: return @"NewDeviceAvailable";
        case AVAudioSessionRouteChangeReasonOldDeviceUnavailable: return @"OldDeviceUnavailable";
        case AVAudioSessionRouteChangeReasonCategoryChange: return @"CategoryChange";
        case AVAudioSessionRouteChangeReasonOverride: return @"Override";
        case AVAudioSessionRouteChangeReasonWakeFromSleep: return @"WakeFromSleep";
        case AVAudioSessionRouteChangeReasonNoSuitableRouteForCategory: return @"NoSuitableRoute";
        case AVAudioSessionRouteChangeReasonRouteConfigurationChange: return @"RouteConfigurationChange";
        default: return [NSString stringWithFormat:@"Other(%lu)", (unsigned long)reason];
    }
}

#pragma mark - MPAVRoutingController 系统路由面板背后的控制器（只读枚举）

- (void)axs_dumpRoutingController:(NSString *)tag {
    if (!kAxsWXEnableRoutingControllerDump) {
        [self axs_log:@"──── MPAVRoutingController 快照【%@】：已被开关关闭 ────", tag];
        return;
    }
    // 仅在通话建立后由主线程调用（见 axs_pollTick）。私有类初始化/枚举在主线程做，
    // 避免后台线程与音频主 runloop 竞争；类型安全读取已修复，整体 @try 兜底。
    @try {
        Class cls = NSClassFromString(@"MPAVRoutingController");
        if (!cls) {
            [self axs_log:@"──── MPAVRoutingController 快照【%@】：类不存在（MediaPlayer 未加载）────", tag];
            return;
        }
        id controller = nil;
        // 优先 init，失败再试 initWithName:。
        if ([cls instancesRespondToSelector:@selector(init)]) {
            controller = [[cls alloc] init];
        }
        if (!controller && [cls instancesRespondToSelector:@selector(initWithName:)]) {
            controller = [[cls alloc] initWithName:@"AxsWXDiag"];
        }
        if (!controller) {
            [self axs_log:@"MPAVRoutingController 无法初始化。"];
            return;
        }

        NSMutableArray *lines = [NSMutableArray array];
        [lines addObject:[NSString stringWithFormat:@"──── MPAVRoutingController 快照【%@】────", tag]];

        // category 与 discoveryMode（若可写）。
        @try {
            if ([controller respondsToSelector:@selector(setCategory:)]) {
                [controller setCategory:AVAudioSessionCategoryPlayAndRecord];
            }
        } @catch (__unused NSException *e) {}

        // 同步刷新路由（私有方法，存在才调；用 objc_msgSend 避免 ARC performSelector 泄漏告警）。
        @try {
            SEL refreshSel = @selector(updateAvailableRoutes);
            if ([controller respondsToSelector:refreshSel]) {
                ((void (*)(id, SEL))objc_msgSend)(controller, refreshSel);
            }
        } @catch (__unused NSException *e) {}

        NSArray *routes = nil;
        @try {
            if ([controller respondsToSelector:@selector(availableRoutes)]) {
                routes = [controller valueForKey:@"availableRoutes"];
            }
        } @catch (__unused NSException *e) {}

        [lines addObject:[NSString stringWithFormat:@"availableRoutes(%lu):", (unsigned long)routes.count]];
        NSUInteger idx = 0;
        for (id route in routes) {
            [lines addObject:[self axs_describeMPRoute:route index:idx++]];
        }

        // 当前选中路由。
        @try {
            if ([controller respondsToSelector:@selector(pickedRoute)]) {
                id picked = [controller valueForKey:@"pickedRoute"];
                [lines addObject:[NSString stringWithFormat:@"pickedRoute: %@", [self axs_describeMPRoute:picked index:NSNotFound]]];
            }
        } @catch (__unused NSException *e) {}
        @try {
            if ([controller respondsToSelector:@selector(pickedRoutes)]) {
                NSArray *picked = [controller valueForKey:@"pickedRoutes"];
                NSMutableArray *names = [NSMutableArray array];
                for (id r in picked) {
                    id nm = [self axs_mpRouteObject:r key:@"routeName"];
                    [names addObject:[nm isKindOfClass:[NSString class]] ? nm : @"<无名>"];
                }
                [lines addObject:[NSString stringWithFormat:@"pickedRoutes: %@", names.count ? [names componentsJoinedByString:@", "] : @"<空>"]];
            }
        } @catch (__unused NSException *e) {}

        // 便捷布尔状态（系统自带的路由判定）。
        NSMutableArray *flags = [NSMutableArray array];
        for (NSString *sel in @[@"handsetRouteIsPicked", @"speakerRouteIsPicked",
                                @"receiverRouteIsPicked", @"airtunesRouteIsPicked",
                                @"wirelessDisplayRouteIsPicked", @"routeOtherThanHandsetAvailable",
                                @"routeOtherThanHandsetAndSpeakerAvailable"]) {
            @try {
                SEL s = NSSelectorFromString(sel);
                if ([controller respondsToSelector:s]) {
                    BOOL v = ((BOOL (*)(id, SEL))objc_msgSend)(controller, s);
                    [flags addObject:[NSString stringWithFormat:@"%@=%d", sel, v]];
                }
            } @catch (__unused NSException *e) {}
        }
        if (flags.count) [lines addObject:[NSString stringWithFormat:@"状态: %@", [flags componentsJoinedByString:@" "]]];

        [self axs_log:@"%@", [lines componentsJoinedByString:@"\n"]];
    } @catch (NSException *e) {
        [self axs_log:@"dumpRoutingController 异常: %@", e];
    }
}

- (NSString *)axs_describeMPRoute:(id)route index:(NSUInteger)index {
    if (!route) return @"  <nil>";
    NSMutableString *s = [NSMutableString string];
    if (index != NSNotFound) [s appendFormat:@"  [%lu] ", (unsigned long)index];
    [s appendFormat:@"class=%@", NSStringFromClass([route class])];
    // 注意：routeName/routeUID 是对象；routeType/routeSubtype 是 long long；
    // isPickable/isPicked/isAirPlayRoute 等是 bool。必须按真实类型读取，
    // 绝不能把基本类型当 id 用 %@ 打印（小整数会被当成野指针导致 EXC_BAD_ACCESS）。
    [s appendFormat:@" name=%@", [self axs_mpRouteObject:route key:@"routeName"]];
    [s appendFormat:@" UID=%@", [self axs_mpRouteObject:route key:@"routeUID"]];
    [s appendFormat:@" type=%lld", [self axs_mpRouteInteger:route key:@"routeType"]];
    [s appendFormat:@" subtype=%lld", [self axs_mpRouteInteger:route key:@"routeSubtype"]];
    [s appendFormat:@" pickable=%d", [self axs_mpRouteBool:route key:@"isPickable"]];
    [s appendFormat:@" picked=%d", [self axs_mpRouteBool:route key:@"isPicked"]];
    [s appendFormat:@" airPlay=%d", [self axs_mpRouteBool:route key:@"isAirPlayRoute"]];
    [s appendFormat:@" airpods=%d", [self axs_mpRouteBool:route key:@"isAirpodsRoute"]];
    [s appendFormat:@" carPlay=%d", [self axs_mpRouteBool:route key:@"isCarplayRoute"]];
    [s appendFormat:@" phoneLocal=%d", [self axs_mpRouteBool:route key:@"isPhoneLocalRoute"]];
    return s;
}

/// 仅用于对象类型属性（NSString/NSArray 等）。
- (id)axs_mpRouteObject:(id)route key:(NSString *)key {
    @try {
        SEL sel = NSSelectorFromString(key);
        if ([route respondsToSelector:sel]) {
            id value = ((id (*)(id, SEL))objc_msgSend)(route, sel);
            return value ?: @"<nil>";
        }
    } @catch (__unused NSException *e) {}
    return @"<n/a>";
}

/// 用于 long long / NSInteger 类型属性。
- (long long)axs_mpRouteInteger:(id)route key:(NSString *)key {
    @try {
        SEL sel = NSSelectorFromString(key);
        if ([route respondsToSelector:sel]) {
            return ((long long (*)(id, SEL))objc_msgSend)(route, sel);
        }
    } @catch (__unused NSException *e) {}
    return LLONG_MIN;
}

/// 用于 bool 类型属性。
- (BOOL)axs_mpRouteBool:(id)route key:(NSString *)key {
    @try {
        SEL sel = NSSelectorFromString(key);
        if ([route respondsToSelector:sel]) {
            return ((BOOL (*)(id, SEL))objc_msgSend)(route, sel);
        }
    } @catch (__unused NSException *e) {}
    return NO;
}

#pragma mark - 微信 VoIP 私有类探测（只看类是否存在，不 hook）

- (void)axs_probeWeChatVoIPClasses {
    @try {
        NSArray<NSString *> *classes = @[
            // 参考插件 wxcallmute / wcallrecorder 已确认存在的类
            @"WXVoIPAudioDeviceAppleImpl",
            @"VoipUIManager",
            @"VoIPilinkMgr",
            @"VoipmpCtrl",
            @"Voipmp",
            @"VOIPMgr",
            @"VoIPViewController",
            @"VoIPTalkingView",
            @"WCPCallSessionModel",
            @"IlinkMgr",
            // 常见微信音频/通话类（不同版本命名差异，仅探测）
            @"WCAudioSession",
            @"WCAudioSessionMgr",
            @"VoipCXMgr",
            @"VoipCXCall",
            @"MMVoIPCall",
            @"VoipAudioDevice",
            @"WXVoIPAudioDevice",
            @"VoIPAudioDevice"
        ];
        NSMutableArray *present = [NSMutableArray array];
        NSMutableArray *missing = [NSMutableArray array];
        for (NSString *name in classes) {
            if (NSClassFromString(name)) [present addObject:name];
            else [missing addObject:name];
        }
        [self axs_log:@"微信 VoIP 类探测：存在(%lu)=[%@]",
                      (unsigned long)present.count, present.count ? [present componentsJoinedByString:@", "] : @"无"];
        [self axs_log:@"微信 VoIP 类探测：缺失(%lu)=[%@]",
                      (unsigned long)missing.count, missing.count ? [missing componentsJoinedByString:@", "] : @"无"];

        // 对最关键的音频设备类，枚举其方法名，帮助正式版定位路由/听筒/扬声器 selector。
        Class audioCls = NSClassFromString(@"WXVoIPAudioDeviceAppleImpl");
        if (audioCls) {
            NSMutableArray *methods = [NSMutableArray array];
            unsigned int count = 0;
            Method *list = class_copyMethodList(audioCls, &count);
            for (unsigned int i = 0; i < count; i++) {
                SEL sel = method_getName(list[i]);
                NSString *n = NSStringFromSelector(sel);
                if ([n.lowercaseString containsString:@"route"] ||
                    [n.lowercaseString containsString:@"speaker"] ||
                    [n.lowercaseString containsString:@"ear"] ||
                    [n.lowercaseString containsString:@"receiver"] ||
                    [n.lowercaseString containsString:@"output"] ||
                    [n.lowercaseString containsString:@"audio"] ||
                    [n.lowercaseString containsString:@"port"] ||
                    [n.lowercaseString containsString:@"bluetooth"] ||
                    [n.lowercaseString containsString:@"mode"]) {
                    [methods addObject:n];
                }
            }
            free(list);
            [self axs_log:@"WXVoIPAudioDeviceAppleImpl 音频相关方法(%lu):\n%@",
                          (unsigned long)methods.count,
                          methods.count ? [methods componentsJoinedByString:@"\n"] : @"  <无匹配>"];
        }
    } @catch (NSException *e) {
        [self axs_log:@"probeWeChatVoIPClasses 异常: %@", e];
    }
}

#pragma mark - 日志（全局路径 + 微信沙盒双写，确保真机可取）

- (NSArray<NSString *> *)axs_logCandidates {
    NSString *home = NSHomeDirectory();
    // 顺序：先尝试与主 dylib 合并的全局路径（越狱环境通常可写），
    // 再兜底微信沙盒内 Documents/tmp（沙盒一定可写，Filza 可直接进入微信容器取）。
    return @[
        @"/var/mobile/Library/BtCallSpeaker.log",
        @"/var/mobile/Media/BtCallSpeaker.log",
        @"/var/mobile/BtCallSpeaker.log",
        [home stringByAppendingPathComponent:@"Documents/BtCallSpeakerWX.log"],
        [home stringByAppendingPathComponent:@"tmp/BtCallSpeakerWX.log"],
        NSTemporaryDirectory() ? [NSTemporaryDirectory() stringByAppendingPathComponent:kAxsWXLogFileName] : @"",
    ];
}

- (void)axs_openLog {
    NSArray<NSString *> *candidates = [self axs_logCandidates];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSString *path in candidates) {
        if (path.length == 0 || [seen containsObject:path]) continue;
        [seen addObject:path];
        @try {
            NSString *dir = [path stringByDeletingLastPathComponent];
            [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
            if (![fm fileExistsAtPath:path]) {
                [[NSData data] writeToFile:path options:NSDataWritingAtomic error:nil];
            }
            NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:path];
            if (h) {
                // 每个可写路径都保留一个句柄，实现双写；不提前 return。
                [self.logHandles addObject:h];
                [self.logPaths addObject:path];
            }
        } @catch (__unused NSException *e) {}
    }
}

- (void)axs_log:(NSString *)format, ... {
    if (!format) return;
    va_list args;
    va_start(args, format);
    NSString *body = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);

    NSString *proc = [NSProcessInfo processInfo].processName ?: @"?";
    NSString *line = [NSString stringWithFormat:@"[%@][%@][微信诊断] %@\n",
                       [NSDateFormatter localizedStringFromDate:[NSDate date]
                                                      dateStyle:NSDateFormatterNoStyle
                                                      timeStyle:NSDateFormatterMediumStyle],
                       proc, body];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    @try {
        [self.logLock lock];
        for (NSFileHandle *h in self.logHandles) {
            @try {
                [h seekToEndOfFile];
                [h writeData:data];
            } @catch (__unused NSException *e) {}
        }
        [self.logLock unlock];
    } @catch (__unused NSException *e) {
        @try { [self.logLock unlock]; } @catch (__unused NSException *e2) {}
    }
    NSLog(@"[BtCallSpeakerWX] %@", body);
}

- (NSString *)axs_machineName {
    size_t size = 0;
    sysctlbyname("hw.machine", NULL, &size, NULL, 0);
    char *buf = calloc(1, size);
    if (sysctlbyname("hw.machine", buf, &size, NULL, 0) == 0) {
        NSString *m = [NSString stringWithCString:buf encoding:NSUTF8StringEncoding];
        free(buf);
        return m ?: @"?";
    }
    free(buf);
    return @"?";
}

@end
