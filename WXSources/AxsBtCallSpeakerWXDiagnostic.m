#import "AxsBtCallSpeakerWXDiagnostic.h"
#import "AxsBtCallSpeakerPreferences.h"

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <mach-o/dyld.h>
#import <sys/sysctl.h>

// 微信版版本号（仅日志展示，不影响 control/CI 版本）。
static NSString *const kAxsWXDiagVersion = @"1.7.0-42-banner-robust";
static NSString *const kAxsWXLogFileName = @"BtCallSpeaker.log";

// 私有 MPAVRoutingController 枚举总开关。
// 该类为系统私有、跨进程 XPC，虽已按真实类型安全读取，仍保留开关以便在真机异常时一键关闭。
static const BOOL kAxsWXEnableRoutingControllerDump = YES;

// 微信通话免提守护参数。
static const NSTimeInterval kAxsWXGuardInterval = 0.8;   // 守护轮询间隔
static const NSTimeInterval kAxsWXMinOverrideGap = 0.4;  // 两次 override 最小间隔，避免抖动
static const NSInteger kAxsWXMaxGuardCorrections = 160; // 单次通话最多纠正次数（约 128s），防止死循环

// 省电：轮询间隔按“是否通话 / 前后台”自适应。
// 通话中保持 1s 高频守护（功能不降级）；前台空闲降到 3s；后台空闲降到 10s（微信无通话时基本被系统挂起）。
// 通话建立瞬间由 AVAudioSessionRouteChange 通知即时唤醒检测，不依赖空闲轮询间隔，故降频不影响接通响应。
static const NSTimeInterval kAxsWXActivePollInterval = 1.0;
static const NSTimeInterval kAxsWXIdlePollInterval = 3.0;
static const NSTimeInterval kAxsWXBackgroundIdlePollInterval = 10.0;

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

// —— 微信通话免提控制 ——
@property (nonatomic, assign) BOOL proximityMonitoring;   // 接近传感器是否启用
@property (nonatomic, assign) BOOL proximityCovered;      // 当前是否贴耳
@property (nonatomic, assign) BOOL proximityObserverInstalled;
@property (nonatomic, assign) BOOL speakerForced;         // 当前是否已强制扬声器（用于日志去重）
@property (nonatomic, assign) BOOL earpieceForced;        // 当前是否已强制听筒
@property (nonatomic, assign) NSInteger guardCorrections;  // 本轮通话已纠正次数
@property (nonatomic, strong) NSDate *lastOverrideAt;     // 上次 override 时间
@property (nonatomic, copy) NSString *lockedMatchedName;  // 本轮通话命中的已设置蓝牙设备名（粘性）
@property (nonatomic, assign) BOOL noMatchLoggedThisCall; // 本轮通话是否已记录过“未命中蓝牙”原因
@property (nonatomic, strong) NSDictionary *axs_cachedConfig;   // 多级读取后的配置缓存
@property (nonatomic, strong) NSDate *axs_configCachedAt;        // 缓存时间（1s 内复用，避免高频文件 IO）
@property (nonatomic, copy) NSString *axs_configSource;          // 最终命中的配置来源（日志用）
@property (nonatomic, copy) NSString *axs_configSourceDetail;    // 各候选路径命中/失败明细（日志用）
@property (nonatomic, assign) BOOL voipClassesProbed;            // 微信 VoIP 私有类/方法探测每进程只做一次
@property (nonatomic, assign) NSInteger configHealToken;        // 通话中配置自愈代际：新通话使旧延迟块失效
@property (nonatomic, assign) BOOL lockVideoHookInstalled;     // 锁屏视频来电/接听观察 hook 只装一次
@property (nonatomic, assign) NSUInteger lockVideoHookCount;   // 实际安装的观察 hook 数量（bootstrap 后落盘）
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDate *> *lockVideoDedup; // 来电/接听 Darwin 去重
@property (nonatomic, assign) BOOL axs_autoAnswering;          // 自动接听流程中：抑制观察 hook 回环 post
@property (nonatomic, assign) NSInteger axs_answerToken;       // 自动接听代际：新指令使旧轮询失效
@property (nonatomic, assign) BOOL axs_answerPolling;          // 已有一轮接听按钮轮询在跑（SB 重发不打断）
@property (nonatomic, assign) BOOL axs_answerSucceeded;        // 本轮已成功点击接听（后续重复指令直接回执）

// 锁屏视频自动接听内部方法（显式声明，避免 CI 严格前向引用告警）
- (void)axs_installLockVideoAcceptObserver;
- (void)axs_handleLockVideoAcceptCommand;
- (BOOL)axs_tryTapAnswerButton;
- (void)axs_collectAnswerCandidatesInView:(UIView *)view
                               candidates:(NSMutableArray<NSDictionary *> *)candidates
                            allTextViews:(NSMutableArray<NSString *> *)allTextViews
                                    seen:(NSMutableSet<UIView *> *)seen
                                    depth:(NSUInteger)depth;
- (NSString *)axs_semanticTextForView:(UIView *)view;
- (void)axs_collectTextInView:(UIView *)view into:(NSMutableArray<NSString *> *)parts depth:(NSUInteger)depth;
- (BOOL)axs_fireTapGestureOnView:(UIView *)view;
- (void)axs_dumpVoipViewControllersForAnswer;
- (void)axs_dumpWeChatKeyWindowHierarchyForAnswer;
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
    // 锁屏视频来电“观察 hook”必须尽早安装：锁屏来电由 PushKit 唤醒微信，来电 UI 可能在进程
    // 启动后 1s 内出现，若等 1.5s 完整 bootstrap 会错过接听方法。该 hook 是纯 runtime 观察
    // （只记录 + post Darwin + 无条件放行原 IMP），不读配置、不碰 UI/音频/文件，零行为改变，
    // 故在 0.1s 主队列立即安装；真正的“自动解锁”由 SpringBoard 侧按开关门控。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @autoreleasepool {
            @try {
                [self axs_installLockVideoObserver];
            } @catch (NSException *e) {
                NSLog(@"[BtCallSpeakerWX] 早期锁屏视频 hook 异常(已捕获): %@", e);
            }
        }
    });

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
    [self axs_writeBootMarker];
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

    // 前后台切换：回前台立即提前唤醒一次轮询，保证通话建立/路由状态被快速感知（省电降频的补偿）。
    [nc addObserver:self
           selector:@selector(axs_onAppDidBecomeActive:)
               name:UIApplicationDidBecomeActiveNotification
             object:nil];

    // 1.5) 贴耳接近传感器：不在微信启动时常开，改为“语音通话建立时按需开启、结束即关”。
    //      真机实证（v1.7.0-38）：进程启动即常开时，微信 VoIP 音频会话在通话建立瞬间切换，
    //      已处于 YES 的传感器不会重新走 NO→YES 激活，导致整通电话收不到
    //      UIDeviceProximityStateDidChangeNotification（贴耳无反应、不熄屏）；而 v1.7.0-37
    //      “通话建立才开”在多通电话上都能稳定收到 covered 事件。故恢复按需开启，
    //      并在通话中由 routeGuardTick 每秒保活 + 轮询 proximityState 兜底（见 axs_ensure...）。
    //      视频通话（VideoChat）不启用贴耳，保持微信默认免提（用户确认视频贴耳不熄屏即可）。

    // 2) 启动基线只做公开 API 的 AVAudioSession 快照（微信自身也在用，安全）。
    //    私有 MPAVRoutingController 枚举与微信私有类方法枚举延后到“通话建立后”，
    //    避免在微信启动早期、音频子系统未就绪时触碰私有类导致闪退。
    [self axs_dumpAudioSession:@"启动基线"];

    // 3) 自适应轮询：初始按“前台空闲 3s”，每次 tick 末尾按通话/前后台动态 setFireDate 调整。
    //    通话中 1s 守护；后台空闲 10s；通话建立瞬间另有路由通知即时唤醒，不依赖轮询间隔。
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:kAxsWXIdlePollInterval
                                                     repeats:YES
                                                       block:^(NSTimer *t) {
        @try {
            [AxsBtCallSpeakerWXDiagnostic.shared axs_pollTick];
        } @catch (NSException *e) {
            [AxsBtCallSpeakerWXDiagnostic.shared axs_log:@"pollTick 异常: %@", e];
        }
    }];
    [[NSRunLoop mainRunLoop] addTimer:self.pollTimer forMode:NSRunLoopCommonModes];
    [self axs_log:@"省电轮询已启用：前台空闲 %.0fs / 后台空闲 %.0fs / 通话中 %.0fs（路由通知即时唤醒）。",
                  kAxsWXIdlePollInterval, kAxsWXBackgroundIdlePollInterval, kAxsWXActivePollInterval];

    // 4) 锁屏微信视频来电/接听观察 hook 已在 axs_start 的 0.1s 早期任务安装（幂等）。
    //    此时日志文件已打开，补做一次 VoIP 类/方法枚举并落盘（早期安装时日志句柄尚未就绪）。
    [self axs_installLockVideoObserver];
    [self axs_logLockVideoHookSummary];
    [self axs_enumerateVoipClassesForLockVideo];

    // 5) 监听 SpringBoard 解锁成功后发来的“接听”指令（跨进程 Darwin），在微信进程内模拟点击接听按钮。
    [self axs_installLockVideoAcceptObserver];

    [self axs_log:@"诊断监听已安装：AVAudioSession 路由通知 + 1s 轮询（只读，不切换路由）。"];
}

#pragma mark - 锁屏微信视频来电/接听观察（1.7.0-40 探针）

// 跨进程 Darwin 通知名（必须与 SB 侧 AxsBtCallSpeakerLockUnlock.h 完全一致）。
// 方向：WX->SB incoming/answer-done；SB->WX accept。
static NSString *const kAxsWXLockVideoIncoming   = @"com.axs.btcallspeaker.lock-video-incoming";
static NSString *const kAxsWXLockVideoAccept     = @"com.axs.btcallspeaker.lock-video-accept";
static NSString *const kAxsWXLockVideoAnswerDone = @"com.axs.btcallspeaker.lock-video-answer-done";

// 无条件安装观察 hook（纯只读、零行为改变）；是否真正解锁由 SB 侧 lockVideoAutoAnswer 门控。
- (void)axs_installLockVideoObserver {
    if (self.lockVideoHookInstalled) return;
    self.lockVideoHookInstalled = YES;
    self.lockVideoDedup = [NSMutableDictionary dictionary];

    // 注意：本方法可能在 ctor 后 0.1s 早期执行（日志文件尚未打开），这里只做纯 runtime hook 安装，
    // 不做文件日志枚举；VoIP 类/方法枚举改在 bootstrap（axs_openLog 之后）由 axs_logLockVideoVoipClasses 执行。

    // 安装“观察型” hook：仅对签名简单的单 id 参数方法替换 IMP，replacement 只记录并无条件放行原 IMP。
    NSArray<NSString *> *incomingSels = @[
        @"onInviteMultiTalk:",
        @"onEnterMultiTalk:",
        @"onAcceptSubCallMultiTalk:",
        @"onMultiTalkMainViewControllerAcceptWithGroup:",
        @"reallyStartVideoVoipWithContact:",
        @"reallyStartVoiceVoipWithContact:",
        @"startVoipWithUsrName:",
        @"openVideoWindowWithContext:",
    ];
    NSArray<NSString *> *acceptSels = @[
        @"onAcceptSubCallMultiTalk:",
        @"onMultiTalkMainViewControllerAcceptWithGroup:",
        @"reallyStartVideoVoipWithContact:",
        @"ilinkOpenWindowWithContact:msgWrap:isCaller:from:startInApp:isEarMode:isAudioMode:",
    ];
    NSSet<NSString *> *incomingSet = [NSSet setWithArray:incomingSels];
    NSSet<NSString *> *acceptSet = [NSSet setWithArray:acceptSels];

    NSArray<NSString *> *targetClasses = @[
        @"VoipUIManager", @"VoIPViewController", @"VoIPTalkingView", @"VOIPMgr",
        @"VoIPilinkMgr", @"VoipmpCoreNativeController", @"VOIPPluginEntryHelper",
        @"WXVoIPAudioDeviceAppleImpl", @"MultiTalkViewController", @"MultiTalkMainViewController",
        @"VoIPMainViewController", @"VoipVideoViewController",
    ];

    NSUInteger installed = 0;
    for (NSString *className in targetClasses) {
        Class cls = NSClassFromString(className);
        if (!cls) continue;
        unsigned int count = 0;
        Method *methods = class_copyMethodList(cls, &count);
        for (unsigned int i = 0; i < count; i++) {
            Method m = methods[i];
            SEL sel = method_getName(m);
            NSString *selName = NSStringFromSelector(sel);
            BOOL isIncoming = [incomingSet containsObject:selName];
            BOOL isAccept = [acceptSet containsObject:selName];
            if (!isIncoming && !isAccept) continue;

            // 安全校验：只 hook 单参数（self/_cmd 之外恰好 1 个对象参数）的方法，
            // 多参数方法（如 ilinkOpenWindowWithContact:... 7 参）签名复杂，探针版不 hook，仅枚举。
            unsigned int argc = method_getNumberOfArguments(m);
            if (argc != 3) {
                [self axs_log:@"[锁屏视频] 跳过多参/非对象方法 %@ %@（argc=%u，探针不 hook）。",
                    className, selName, argc];
                continue;
            }
            char *type = method_copyArgumentType(m, 2);
            NSString *argType = type ? [NSString stringWithUTF8String:type] : @"?";
            if (type) free(type);
            if (![argType hasPrefix:@"@"]) {
                [self axs_log:@"[锁屏视频] 跳过非对象参数方法 %@ %@（argType=%@）。", className, selName, argType];
                continue;
            }

            if ([self axs_installObservationHookForClass:cls selector:sel
                                              className:className selName:selName
                                               incoming:isIncoming accept:isAccept]) {
                installed++;
            }
        }
        free(methods);
    }
    self.lockVideoHookCount = installed;
    // 早期 0.1s 安装时日志文件可能未打开，这里先 NSLog；bootstrap 后会再落盘一条汇总。
    NSLog(@"[BtCallSpeakerWX] [锁屏视频] 观察 hook 安装完成，共 %lu 个方法。", (unsigned long)installed);
}

- (void)axs_logLockVideoHookSummary {
    [self axs_log:@"[锁屏视频] 观察 hook 已安装 %lu 个方法（只记录+放行，不改变微信行为）；来电/接听将发 Darwin 给 SpringBoard。",
                  (unsigned long)self.lockVideoHookCount];
}

// 通用观察 hook 安装：为每个 (类,selector) 保存独立 orig IMP，replacement 统一走 C 函数并沿继承链反查。
// 由于 replacement 需要携带“该方法属于来电还是接听”的标记，这里用关联对象 + 全局注册表管理。
static NSMutableDictionary<NSString *, NSValue *> *axs_lockVideoOrigMap(void) {
    static NSMutableDictionary *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ map = [NSMutableDictionary dictionary]; });
    return map;
}

- (BOOL)axs_installObservationHookForClass:(Class)cls selector:(SEL)sel
                                  className:(NSString *)className selName:(NSString *)selName
                                   incoming:(BOOL)incoming accept:(BOOL)accept {
    @try {
        NSString *key = [NSString stringWithFormat:@"%@|%@", className, selName];
        if (axs_lockVideoOrigMap()[key]) return YES; // 已装

        Method m = class_getInstanceMethod(cls, sel);
        if (!m) return NO;
        IMP origIMP = method_getImplementation(m);
        // 用 block 无法直接作为 IMP；这里用一个带上下文的 C 函数，通过 key 反查 orig 与标记。
        // 为避免为每个方法动态生成函数，统一使用同一个 C replacement，orig 从 map 取，
        // 标记从 selector 名推断（incoming/accept 集合在回调里再判一次）。
        axs_lockVideoOrigMap()[key] = [NSValue valueWithPointer:origIMP];

        IMP newIMP = (IMP)axs_lockVideoObservationIMP;
        method_setImplementation(m, newIMP);

        [self axs_log:@"[锁屏视频] 已 hook %@ %@（来电=%d 接听=%d）。", className, selName, incoming, accept];
        return YES;
    } @catch (NSException *e) {
        [self axs_log:@"[锁屏视频] hook 安装异常 %@ %@：%@", className, selName, e.reason];
        return NO;
    }
}

// 沿继承链查找 (class,sel) 对应的原始 IMP（兼容子类继承父类方法、[self class] 为子类的情况）。
static IMP axs_lockVideoFindOrigIMP(Class cls, SEL sel) {
    NSString *selName = NSStringFromSelector(sel);
    Class c = cls;
    while (c) {
        NSString *key = [NSString stringWithFormat:@"%@|%@", NSStringFromClass(c), selName];
        NSValue *v = axs_lockVideoOrigMap()[key];
        if (v) return [v pointerValue];
        c = class_getSuperclass(c);
    }
    return NULL;
}

// 观察处理串行队列：微信 VoIP 回调可能来自任意线程，dedup/日志/Darwin 统一串行化，避免字典并发崩溃。
static dispatch_queue_t axs_lockVideoObservationQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("com.axs.btcallspeaker.lockvideo-observe", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

// 统一 replacement：签名 (id self, SEL _cmd, id arg)，仅适用于 argc==3、第 3 参为对象的方法。
static void axs_lockVideoObservationIMP(id self, SEL _cmd, id arg) {
    // 1) 先做只读快照 + 发 Darwin（异步到串行队列，绝不阻塞原方法；arg 由 ARC block 持有）。
    @try {
        NSString *selName = NSStringFromSelector(_cmd);
        NSString *clsName = NSStringFromClass([self class]);
        dispatch_async(axs_lockVideoObservationQueue(), ^{
            @autoreleasepool {
                @try {
                    [AxsBtCallSpeakerWXDiagnostic.shared axs_handleLockVideoObservedClass:clsName
                                                                                 selector:selName
                                                                                      arg:arg];
                } @catch (__unused NSException *e) {}
            }
        });
    } @catch (__unused NSException *e) {}

    // 2) 无条件放行原 IMP（沿继承链找到安装时保存的 orig，避免错调/漏调）。
    IMP origIMP = axs_lockVideoFindOrigIMP(object_getClass(self), _cmd);
    if (origIMP) {
        ((void (*)(id, SEL, id))origIMP)(self, _cmd, arg);
    } else {
        // 极端情况下找不到 orig（理论上不会发生）：记录，避免方法丢失无感知。
        @try {
            [AxsBtCallSpeakerWXDiagnostic.shared axs_log:@"[锁屏视频] ⚠️ 未找到 %@ 的 orig IMP，已跳过放行（请反馈日志）。",
                NSStringFromSelector(_cmd)];
        } @catch (__unused NSException *e) {}
    }
}

- (void)axs_handleLockVideoObservedClass:(NSString *)clsName selector:(NSString *)selName arg:(id)arg {
    // 去重：同一方法 2s 内只记录/通知一次（微信可能连续回调）。
    if (!self.lockVideoDedup) self.lockVideoDedup = [NSMutableDictionary dictionary];
    NSString *dedupKey = [NSString stringWithFormat:@"%@|%@", clsName, selName];
    NSDate *now = [NSDate date];
    NSDate *last = self.lockVideoDedup[dedupKey];
    if (last && [now timeIntervalSinceDate:last] < 2.0) return;
    self.lockVideoDedup[dedupKey] = now;

    BOOL isAccept = [selName containsString:@"Accept"] ||
                     [selName containsString:@"reallyStartVideoVoip"] ||
                     [selName containsString:@"startVoipWithUsrName"];
    BOOL isIncoming = [selName containsString:@"Invite"] ||
                      [selName containsString:@"EnterMultiTalk"] ||
                      [selName containsString:@"onAcceptSubCall"];

    NSString *argDesc = @"";
    @try {
        if ([arg isKindOfClass:[NSString class]]) {
            argDesc = [NSString stringWithFormat:@" arg=%@", arg];
        } else if (arg) {
            argDesc = [NSString stringWithFormat:@" argClass=%@", NSStringFromClass([arg class])];
        }
    } @catch (__unused NSException *e) {}

    NSString *kind = isAccept ? @"接听/发起" : (isIncoming ? @"来电/邀请" : @"其他");
    [self axs_log:@"[锁屏视频] ★观测到 %@ %@%@（判定：%@）",
                  clsName, selName, argDesc, kind];

    // 1) 观测到微信“接听/发起”方法：无论自动轮询点击成功，还是用户抢先手动接听，都回执
    //    answer-done 给 SB。answer-done 方向是 WX->SB，且 SB 已不再监听 accept，故不会形成
    //    “SB发accept→WX点击→观测accept→又发accept”的回环；用 succeeded 标志去重。
    if (isAccept) {
        BOOL wasAuto = self.axs_autoAnswering;
        if (!self.axs_answerSucceeded) {
            self.axs_answerSucceeded = YES;
            self.axs_answerPolling = NO;
            self.axs_autoAnswering = NO;
            [self axs_log:@"[锁屏视频] 观测到微信接听方法（%@），发送 answer-done 回执给 SpringBoard。",
                          wasAuto ? @"自动流程触发" : @"手动/其他"];
            CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                (__bridge CFStringRef)kAxsWXLockVideoAnswerDone, NULL, NULL, TRUE);
        } else {
            [self axs_log:@"[锁屏视频] 再次观测到接听方法，已回执过 answer-done，忽略重复。"];
        }
        return;
    }

    // 3) 真正的来电邀请/进入多人通话：发 incoming 给 SB（SB 侧多源判定是否锁屏弹卡）。
    if (isIncoming) {
        // 新一轮来电：重置上一轮自动接听状态。
        self.axs_answerSucceeded = NO;
        self.axs_answerPolling = NO;
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge CFStringRef)kAxsWXLockVideoIncoming, NULL, NULL, TRUE);
        return;
    }

    // 4) 其余方法（如 openVideoWindowWithContext: 可能是用户点横幅后的窗口打开/去电/接听后）
    //    只记录、不 post incoming：避免在“用户已操作、锁屏过渡态”误触发 SB 弹卡。
    //    锁屏来电的主触发源已改为 SB 侧系统通知横幅 hook（SBNotificationBannerDestination）。
}

// 枚举当前微信版本的 VoIP 相关类与方法（只读，确认真机 selector 与参考插件是否一致）。
- (void)axs_enumerateVoipClassesForLockVideo {
    @try {
        NSArray<NSString *> *probeClasses = @[
            @"VoipUIManager", @"VoIPViewController", @"VoIPTalkingView", @"VOIPMgr",
            @"VoIPilinkMgr", @"VoipmpCoreNativeController", @"VOIPPluginEntryHelper",
            @"WXVoIPAudioDeviceAppleImpl", @"MultiTalkViewController", @"MultiTalkMainViewController",
        ];
        NSMutableString *report = [NSMutableString stringWithString:@"[锁屏视频] 微信 VoIP 类/方法枚举：\n"];
        for (NSString *className in probeClasses) {
            Class cls = NSClassFromString(className);
            if (!cls) {
                [report appendFormat:@"  ✗ %@ 不存在\n", className];
                continue;
            }
            [report appendFormat:@"  ✓ %@\n", className];
            unsigned int count = 0;
            Method *methods = class_copyMethodList(cls, &count);
            NSMutableArray<NSString *> *names = [NSMutableArray array];
            for (unsigned int i = 0; i < count; i++) {
                NSString *sel = NSStringFromSelector(method_getName(methods[i]));
                if ([sel.lowercaseString containsString:@"accept"] ||
                    [sel.lowercaseString containsString:@"invite"] ||
                    [sel.lowercaseString containsString:@"answer"] ||
                    [sel.lowercaseString containsString:@"video"] ||
                    [sel.lowercaseString containsString:@"voip"] ||
                    [sel.lowercaseString containsString:@"multitalk"] ||
                    [sel.lowercaseString containsString:@"hangup"] ||
                    [sel.lowercaseString containsString:@"start"]) {
                    [names addObject:sel];
                }
            }
            free(methods);
            for (NSString *n in [names sortedArrayUsingSelector:@selector(compare:)]) {
                [report appendFormat:@"      - %@\n", n];
            }
        }
        [self axs_log:@"%@", report];
    } @catch (NSException *e) {
        [self axs_log:@"[锁屏视频] 枚举异常：%@", e.reason];
    }
}

#pragma mark - 锁屏视频：接收 SB 解锁后的“接听”指令并模拟点击接听按钮（1.7.0-41）

- (void)axs_installLockVideoAcceptObserver {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge const void *)self, axs_lockVideoAcceptDarwinCallback,
            (__bridge CFStringRef)kAxsWXLockVideoAccept, NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
        [self axs_log:@"[锁屏视频] 已注册接听指令 Darwin 监听（lock-video-accept）。"];
    });
}

static void axs_lockVideoAcceptDarwinCallback(CFNotificationCenterRef center, void *observer,
                                              CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    AxsBtCallSpeakerWXDiagnostic *mgr = (__bridge AxsBtCallSpeakerWXDiagnostic *)observer;
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            @try {
                [mgr axs_handleLockVideoAcceptCommand];
            } @catch (NSException *e) {
                [mgr axs_log:@"[锁屏视频] 接听指令处理异常：%@", e.reason];
            }
        }
    });
}

- (void)axs_handleLockVideoAcceptCommand {
    // SB 解锁后会每 0.7s 重发一次 accept 直到收到 answer-done。这里必须幂等：
    //  - 已成功点击过：直接回执，不重复点击；
    //  - 已有一轮轮询在跑：忽略重复指令，避免重发打断/重启 12s 找按钮轮询。
    if (self.axs_answerSucceeded) {
        [self axs_log:@"[锁屏视频] 收到重复接听指令，但本轮已成功接听，直接回 answer-done。"];
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge CFStringRef)kAxsWXLockVideoAnswerDone, NULL, NULL, TRUE);
        return;
    }
    if (self.axs_answerPolling) {
        [self axs_log:@"[锁屏视频] 接听按钮轮询进行中，忽略 SB 的重复指令（不重启轮询）。"];
        return;
    }

    // 代际 token：新指令使上一轮轮询失效，避免多轮叠加。
    self.axs_answerToken += 1;
    NSInteger token = self.axs_answerToken;
    self.axs_autoAnswering = YES;
    self.axs_answerPolling = YES;
    [self axs_log:@"[锁屏视频] ★收到 SB 解锁后的接听指令，开始在微信界面查找并点击“接听”按钮（token=%ld）。", (long)token];

    // 先 dump 一次当前 VoIP 相关 VC 实例，帮助定位真实接听界面。
    [self axs_dumpVoipViewControllersForAnswer];

    // 轮询：每 0.3s 找一次接听按钮，持续约 12s（等待微信被拉起、来电界面加载）。
    __block NSInteger ticks = 0;
    const NSInteger maxTicks = 40; // 40 * 0.3 = 12s
    __weak typeof(self) weakSelf = self;
    __block void (^tick)(void) = nil;
    void (^tickInner)(void) = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || strongSelf.axs_answerToken != token) return; // 已被新指令取代
        ticks++;

        // 微信尚未前台时只等待（SB 解锁后会拉起微信）。
        UIApplicationState state = [UIApplication sharedApplication].applicationState;
        if (state != UIApplicationStateActive) {
            if (ticks % 5 == 0) {
                [strongSelf axs_log:@"[锁屏视频] 等待微信进入前台（state=%ld），继续查找接听按钮…", (long)state];
            }
        } else {
            BOOL tapped = [strongSelf axs_tryTapAnswerButton];
            if (tapped) {
                [strongSelf axs_log:@"[锁屏视频] ✅ 已模拟点击接听按钮，结束轮询（第 %ld 次）。", (long)ticks];
                strongSelf.axs_answerSucceeded = YES;
                strongSelf.axs_answerPolling = NO;
                strongSelf.axs_autoAnswering = NO;
                // 回执给 SB：停止重发、收起卡片。
                CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                    (__bridge CFStringRef)kAxsWXLockVideoAnswerDone, NULL, NULL, TRUE);
                return;
            }
        }

        if (ticks >= maxTicks) {
            [strongSelf axs_log:@"[锁屏视频] ⚠️ 12s 内未找到可点击的接听按钮，需手动接听；dump 一次界面层级。"];
            [strongSelf axs_dumpWeChatKeyWindowHierarchyForAnswer];
            strongSelf.axs_answerPolling = NO;
            strongSelf.axs_autoAnswering = NO;
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), tick);
    };
    tick = tickInner;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), tick);
}

/// 遍历所有 window 找“接听”控件并模拟点击；找到并点击返回 YES。
/// 42 增强：不只认 UIButton 自身标题，而是递归收集每个可触发控件（UIControl / 带点击手势的
/// UIView/UIImageView）子树内的全部文本（UILabel/UIButton/accessibility），兼容微信自绘圆形按钮。
- (BOOL)axs_tryTapAnswerButton {
    @try {
        NSMutableArray<NSDictionary *> *candidates = [NSMutableArray array];
        NSMutableArray<NSString *> *allTextViews = [NSMutableArray array];
        NSMutableSet<UIView *> *seen = [NSMutableSet set];

        // 汇总所有 window：connectedScenes.windows + 旧 API windows，去重。
        NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (![windows containsObject:w]) [windows addObject:w];
            }
        }
        for (UIWindow *w in [UIApplication sharedApplication].windows) {
            if (![windows containsObject:w]) [windows addObject:w];
        }

        for (UIWindow *window in windows) {
            if (window.hidden || window.alpha < 0.05) continue;
            [self axs_collectAnswerCandidatesInView:window
                                         candidates:candidates
                                      allTextViews:allTextViews
                                              seen:seen
                                              depth:0];
        }

        // 记录所有可见带文本视图（前 40 个），即使本次没点中也能据日志精准定位微信控件。
        if (allTextViews.count > 0) {
            NSUInteger show = MIN(allTextViews.count, 40);
            [self axs_log:@"[锁屏视频] 当前可见文本视图 %lu 个，前 %lu 个：%@",
                          (unsigned long)allTextViews.count, (unsigned long)show,
                          [allTextViews subarrayWithRange:NSMakeRange(0, show)]];
        }
        [self axs_log:@"[锁屏视频] 可触发且带文本的候选控件 %lu 个。", (unsigned long)candidates.count];

        // 评分筛选“接听”控件，严格排除拒绝/挂断/取消/关闭。
        UIView *best = nil;
        NSString *bestKind = nil;
        NSString *bestText = nil;
        NSInteger bestScore = NSIntegerMin;
        CGFloat screenH = [UIScreen mainScreen].bounds.size.height;
        for (NSDictionary *c in candidates) {
            UIView *v = c[@"view"];
            NSString *text = c[@"text"];
            NSString *kind = c[@"kind"];
            if (!v || text.length == 0) continue;
            NSString *lower = text.lowercaseString;
            BOOL isReject = [lower containsString:@"拒绝"] || [lower containsString:@"挂断"] ||
                            [lower containsString:@"取消"] || [lower containsString:@"关闭"] ||
                            [lower containsString:@"reject"] || [lower containsString:@"decline"] ||
                            [lower containsString:@"hangup"] || [lower containsString:@"hang up"] ||
                            [lower containsString:@"拒接"];
            if (isReject) continue;
            BOOL isAnswer = [lower containsString:@"接听"] || [lower containsString:@"接受"] ||
                             [lower containsString:@"answer"] || [lower containsString:@"accept"];
            if (!isAnswer) continue;

            NSInteger score = 0;
            if ([lower isEqualToString:@"接听"] || [lower isEqualToString:@"接受"] ||
                [lower isEqualToString:@"answer"] || [lower isEqualToString:@"accept"] ||
                [lower isEqualToString:@"接听视频"] || [lower isEqualToString:@"视频接听"] ||
                [lower isEqualToString:@"视频通话接听"]) {
                score += 100;
            }
            if ([lower containsString:@"视频接听"] || [lower containsString:@"接听视频"]) score += 80;
            if ([lower containsString:@"接听"] || [lower containsString:@"接受"] ||
                [lower containsString:@"answer"] || [lower containsString:@"accept"]) score += 50;
            if ([kind isEqualToString:@"control"]) score += 10; // 标准 UIControl 优先
            if (text.length <= 12) score += 5;                    // 短文本更像按钮标题
            CGRect b = v.bounds;
            CGFloat side = MAX(b.size.width, b.size.height);
            if (side >= 40.0 && side <= 150.0) score += 5;       // 圆形/常规按钮尺寸
            @try {
                CGPoint center = [v convertPoint:CGPointMake(CGRectGetMidX(b), CGRectGetMidY(b)) toView:nil];
                if (center.y > screenH * 0.45) score += 3;       // 接听键通常在屏幕下半部
            } @catch (__unused NSException *e) {}

            if (score > bestScore) {
                bestScore = score;
                best = v;
                bestKind = kind;
                bestText = text;
            }
        }

        if (best) {
            CGRect frame = [best convertRect:best.bounds toView:nil];
            [self axs_log:@"[锁屏视频] 选中接听控件：class=%@ kind=%@ text=%@ frame=%@ score=%ld，执行触发。",
                          NSStringFromClass([best class]), bestKind, bestText,
                          NSStringFromCGRect(frame), (long)bestScore];
            BOOL fired = NO;
            if ([best isKindOfClass:[UIControl class]]) {
                UIControl *control = (UIControl *)best;
                if (control.enabled) {
                    [control sendActionsForControlEvents:UIControlEventTouchUpInside];
                    fired = YES;
                }
            }
            if (!fired) {
                // 自定义手势控件：直接调用其 UITapGestureRecognizer 的 target-action。
                fired = [self axs_fireTapGestureOnView:best];
            }
            if (fired) {
                [self axs_log:@"[锁屏视频] ✅ 已触发接听控件（%@）。", bestKind];
                return YES;
            }
            [self axs_log:@"[锁屏视频] 选中控件但无法触发（无可用事件/手势），继续等待下一轮。"];
        }
        return NO;
    } @catch (NSException *e) {
        [self axs_log:@"[锁屏视频] 查找接听按钮异常：%@ reason=%@", e.class, e.reason];
        return NO;
    }
}

// 递归收集可触发控件候选 + 所有带文本视图（用于 dump）。
- (void)axs_collectAnswerCandidatesInView:(UIView *)view
                               candidates:(NSMutableArray<NSDictionary *> *)candidates
                            allTextViews:(NSMutableArray<NSString *> *)allTextViews
                                    seen:(NSMutableSet<UIView *> *)seen
                                    depth:(NSUInteger)depth {
    if (!view || depth > 16 || [seen containsObject:view]) return;
    [seen addObject:view];
    if (!view.hidden && view.alpha > 0.05) {
        NSString *semantic = [self axs_semanticTextForView:view];
        if (semantic.length) {
            [allTextViews addObject:[NSString stringWithFormat:@"%@[%@]",
                                     NSStringFromClass([view class]), semantic]];
        }
        BOOL isControl = [view isKindOfClass:[UIControl class]];
        BOOL hasTapGesture = NO;
        for (UIGestureRecognizer *g in view.gestureRecognizers) {
            if ([g isKindOfClass:[UITapGestureRecognizer class]]) { hasTapGesture = YES; break; }
        }
        if ((isControl || hasTapGesture) && semantic.length) {
            [candidates addObject:@{
                @"view": view,
                @"text": semantic,
                @"kind": isControl ? @"control" : @"gesture",
            }];
        }
    }
    for (UIView *sub in view.subviews) {
        [self axs_collectAnswerCandidatesInView:sub
                                     candidates:candidates
                                  allTextViews:allTextViews
                                          seen:seen
                                          depth:depth + 1];
    }
}

// 递归收集一个视图子树内的全部可读文本（自身 + 子 UILabel/UIButton + accessibility）。
- (NSString *)axs_semanticTextForView:(UIView *)view {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    [self axs_collectTextInView:view into:parts depth:0];
    return [parts componentsJoinedByString:@" "];
}

- (void)axs_collectTextInView:(UIView *)view into:(NSMutableArray<NSString *> *)parts depth:(NSUInteger)depth {
    if (!view || depth > 16) return;
    @try {
        if ([view isKindOfClass:[UILabel class]]) {
            NSString *t = ((UILabel *)view).text;
            if (t.length) [parts addObject:t];
        } else if ([view isKindOfClass:[UIButton class]]) {
            NSString *t = ((UIButton *)view).titleLabel.text;
            if (t.length) [parts addObject:t];
        }
        NSString *a = view.accessibilityLabel;
        if (a.length) [parts addObject:a];
        NSString *v = view.accessibilityValue;
        if (v.length) [parts addObject:v];
    } @catch (__unused NSException *e) {}
    for (UIView *sub in view.subviews) {
        [self axs_collectTextInView:sub into:parts depth:depth + 1];
    }
}

// 对带 UITapGestureRecognizer 的自定义控件，直接调用其私有 target-action（等价点击）。
- (BOOL)axs_fireTapGestureOnView:(UIView *)view {
    for (UIGestureRecognizer *g in view.gestureRecognizers) {
        if (![g isKindOfClass:[UITapGestureRecognizer class]]) continue;
        @try {
            NSArray *targets = [g valueForKey:@"_targets"];
            for (id targetEntry in targets) {
                @try {
                    Ivar targetIvar = class_getInstanceVariable(object_getClass(targetEntry), "_target");
                    Ivar actionIvar = class_getInstanceVariable(object_getClass(targetEntry), "_action");
                    if (!targetIvar || !actionIvar) continue;
                    id target = object_getIvar(targetEntry, targetIvar);
                    ptrdiff_t offset = ivar_getOffset(actionIvar);
                    SEL action = NULL;
                    memcpy(&action, (__bridge void *)targetEntry + offset, sizeof(SEL));
                    if (target && action && [target respondsToSelector:action]) {
                        ((void (*)(id, SEL, id))objc_msgSend)(target, action, g);
                        [self axs_log:@"[锁屏视频] 已通过手势 target-action 触发：%@ %@",
                            NSStringFromClass([target class]), NSStringFromSelector(action)];
                        return YES;
                    }
                } @catch (__unused NSException *e) {}
            }
        } @catch (__unused NSException *e) {}
    }
    return NO;
}

- (void)axs_collectButtonsInView:(UIView *)view
                      candidates:(NSMutableArray<UIButton *> *)candidates
                      allButtons:(NSMutableArray<NSString *> *)allButtons
                           depth:(NSUInteger)depth {
    if (!view || depth > 12) return;
    if ([view isKindOfClass:[UIButton class]]) {
        UIButton *btn = (UIButton *)view;
        if (btn.enabled && !btn.hidden && btn.alpha > 0.05) {
            [candidates addObject:btn];
            NSString *text = [self axs_buttonText:btn];
            if (text.length) [allButtons addObject:[NSString stringWithFormat:@"%@[%@]", NSStringFromClass([btn class]), text]];
        }
    }
    for (UIView *sub in view.subviews) {
        [self axs_collectButtonsInView:sub candidates:candidates allButtons:allButtons depth:depth + 1];
    }
}

- (NSString *)axs_buttonText:(UIButton *)btn {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    @try {
        NSString *t = btn.titleLabel.text;
        if (t.length) [parts addObject:t];
    } @catch (__unused NSException *e) {}
    @try {
        NSString *a = btn.accessibilityLabel;
        if (a.length) [parts addObject:a];
    } @catch (__unused NSException *e) {}
    @try {
        NSString *h = btn.accessibilityHint;
        if (h.length) [parts addObject:h];
    } @catch (__unused NSException *e) {}
    return [parts componentsJoinedByString:@" "];
}

/// dump 当前所有 VoIP 相关视图控制器实例（帮助 42 精准调用私有接听方法）。
- (void)axs_dumpVoipViewControllersForAnswer {
    @try {
        NSMutableArray<NSString *> *found = [NSMutableArray array];
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                UIViewController *vc = window.rootViewController;
                [self axs_collectVCs:vc into:found depth:0];
            }
        }
        if (found.count) {
            [self axs_log:@"[锁屏视频] 当前 VoIP 相关 VC：\n%@", [found componentsJoinedByString:@"\n"]];
        } else {
            [self axs_log:@"[锁屏视频] 当前未发现 VoIP 相关 VC（来电界面可能尚未加载）。"];
        }
    } @catch (NSException *e) {
        [self axs_log:@"[锁屏视频] dump VC 异常：%@", e.reason];
    }
}

- (void)axs_collectVCs:(UIViewController *)vc into:(NSMutableArray<NSString *> *)found depth:(NSUInteger)depth {
    if (!vc || depth > 8) return;
    NSString *cls = NSStringFromClass([vc class]);
    if ([cls.lowercaseString containsString:@"voip"] ||
        [cls.lowercaseString containsString:@"multitalk"] ||
        [cls.lowercaseString containsString:@"voicetalk"] ||
        [cls.lowercaseString containsString:@"video"]) {
        [found addObject:[NSString stringWithFormat:@"  - %@ view=%@", cls, NSStringFromCGRect(vc.view.frame)]];
    }
    for (UIViewController *child in vc.childViewControllers) {
        [self axs_collectVCs:child into:found depth:depth + 1];
    }
    if (vc.presentedViewController) {
        [self axs_collectVCs:vc.presentedViewController into:found depth:depth + 1];
    }
}

/// 找不到按钮时 dump 微信 keyWindow 层级（限深 8 层），供 42 定位真实接听控件。
- (void)axs_dumpWeChatKeyWindowHierarchyForAnswer {
    @try {
        UIWindow *keyWindow = nil;
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (w.isKeyWindow) { keyWindow = w; break; }
            }
            if (keyWindow) break;
        }
        if (!keyWindow) return;
        NSMutableString *out = [NSMutableString stringWithFormat:@"\n===== 微信接听失败 dump keyWindow=%@ =====\n",
                                NSStringFromClass([keyWindow class])];
        [self axs_appendViewForAnswer:keyWindow depth:0 maxDepth:8 into:out];
        [self axs_log:@"%@", out];
    } @catch (NSException *e) {
        [self axs_log:@"[锁屏视频] dump 微信层级异常：%@", e.reason];
    }
}

- (void)axs_appendViewForAnswer:(UIView *)view depth:(NSUInteger)depth maxDepth:(NSUInteger)maxDepth into:(NSMutableString *)out {
    if (!view || depth > maxDepth) return;
    NSString *indent = [@"" stringByPaddingToLength:depth * 2 withString:@" " startingAtIndex:0];
    NSString *extra = @"";
    @try {
        if ([view isKindOfClass:[UIButton class]]) {
            extra = [NSString stringWithFormat:@" btn=%@", [self axs_buttonText:(UIButton *)view]];
        } else if ([view isKindOfClass:[UILabel class]]) {
            NSString *t = ((UILabel *)view).text;
            if (t.length) extra = [NSString stringWithFormat:@" text=%@", t];
        }
    } @catch (__unused NSException *e) {}
    [out appendFormat:@"%@%@ frame=%@%@\n", indent, NSStringFromClass([view class]),
        NSStringFromCGRect(view.frame), extra];
    for (UIView *sub in view.subviews) {
        [self axs_appendViewForAnswer:sub depth:depth + 1 maxDepth:maxDepth into:out];
    }
}

#pragma mark - 配置快照

- (void)axs_logConfigSnapshot {
    @try {
        NSDictionary *prefs = [self axs_readConfigForce:YES];
        [self axs_log:@"配置读取来源: %@", self.axs_configSource ?: @"?"];
        [self axs_log:@"配置通道明细: %@", self.axs_configSourceDetail ?: @"?"];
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
            [self axs_log:@"设备策略为空（尚未在设置页勾选任何设备，或微信进程暂时读不到镜像）。"];
            // 读不到策略时，请 SpringBoard 补镜像一次（可能是 /tmp 被清空或装完未注销）。
            [self axs_requestConfigMirrorFromSpringBoard];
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
        self.guardCorrections = 0;
        self.lockedMatchedName = nil;
        self.noMatchLoggedThisCall = NO;
        self.speakerForced = NO;
        self.earpieceForced = NO;
        // 每通电话建立时强制重读配置（绕过 1s 缓存），确保用户刚在设置页改的设备策略立即生效。
        NSDictionary *callPrefs = [self axs_readConfigForce:YES];
        NSUInteger callPolicyCount = [callPrefs[@"devicePolicies"] isKindOfClass:[NSDictionary class]]
                                      ? [(NSDictionary *)callPrefs[@"devicePolicies"] count] : 0;
        [self axs_log:@"通话建立时配置来源: %@（已设置设备 %lu 台）",
                      self.axs_configSource ?: @"?", (unsigned long)callPolicyCount];
        // 通话建立也打印各候选通道明细，消除“为何读到空”的日志盲区。
        [self axs_log:@"通话建立配置通道明细: %@", self.axs_configSourceDetail ?: @"?"];
        [self axs_dumpAudioSession:@"通话建立"];
        [self axs_logBluetoothMatchDiagnostic];
        // 贴耳传感器：仅语音通话在通话音频会话建立后按需激活。
        // 立即开一次，并在 0.3s/1.0s 后保活——微信 VoIP 模块在通话建立后才完成初始化，
        // 可能把 proximityMonitoringEnabled 覆盖回 NO，延迟重开可对抗该时序。
        // 视频通话（VideoChat）不启用贴耳，保持免提现状（用户确认视频贴耳不熄屏即可）。
        if ([self axs_isVideoCall]) {
            [self axs_log:@"[贴耳] 当前为视频通话（VideoChat），不启用贴耳切换，保持免提。"];
        } else {
            [self axs_ensureProximityMonitoringForCall];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                // 延迟块内复核：若 mode 已稳定为视频则不再保活（routeGuardTick 会负责关闭）。
                if (![self axs_isVideoCall]) [self axs_ensureProximityMonitoringForCall];
            });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (![self axs_isVideoCall]) [self axs_ensureProximityMonitoringForCall];
            });
        }
        // 若通话建立时配置仍为空（SpringBoard 刚重启 / /tmp 被空镜像覆盖 / 沙盒未就绪），
        // 启动通话内自愈：反复请求镜像并延迟重读，镜像到达后立即重新匹配并免提。
        if (callPolicyCount == 0) {
            [self axs_startConfigSelfHealForCall];
        }
        // 微信 VoIP 私有类/方法在同一版本内不变，整个进程只探测一次，避免每通电话重复遍历。
        if (!self.voipClassesProbed) {
            self.voipClassesProbed = YES;
            [self axs_probeWeChatVoIPClasses];
        }
        // 私有路由控制器枚举延迟 0.6s，等通话音频链路稳定后再做，避免在通话建立瞬间触碰私有类。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self axs_dumpRoutingController:@"通话建立"];
        });
        // 通话建立后立即尝试一次免提（此时蓝牙 HFP 可能还在协商，守护会持续补）。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self axs_routeGuardTick];
        });
        // HFP 协商窗口（1.5s）后再补一次蓝牙匹配诊断 + 守护，覆盖端口晚到的情况。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self axs_logBluetoothMatchDiagnostic];
            [self axs_routeGuardTick];
        });
    } else if (!callActive && self.lastCallActive) {
        [self axs_log:@"★★★ 微信通话/视频结束 ★★★"];
        [self axs_dumpAudioSession:@"通话结束"];
        self.lastRouteSignature = nil;
        // 通话结束：恢复系统默认路由，复位守护状态；关闭贴耳传感器并移除通知（省电，且让下一通
        // 语音通话重新走干净的 NO→YES 激活，规避“常开导致通话中收不到事件”的问题）。
        // 同时递增代际，使本通电话未完成的自愈延迟块失效。
        self.configHealToken++;
        [self axs_stopProximityMonitoring];
        [self axs_restoreRouteAfterCallEnd];
    }
    self.lastCallActive = callActive;

    // 按当前通话/前后台状态动态调整下一次轮询间隔（省电核心）。
    [self axs_reschedulePoll];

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
        // 持续守护：对抗微信/系统在 HFP 协商窗口把路由拉回蓝牙。
        [self axs_routeGuardTick];
    }
}

#pragma mark - 自适应轮询节奏（省电）

- (NSTimeInterval)axs_desiredPollInterval {
    if (self.lastCallActive) return kAxsWXActivePollInterval;       // 通话中：1s 高频守护
    UIApplicationState state = [UIApplication sharedApplication].applicationState;
    if (state == UIApplicationStateBackground) return kAxsWXBackgroundIdlePollInterval; // 后台空闲：10s
    return kAxsWXIdlePollInterval;                                  // 前台空闲：3s
}

- (void)axs_reschedulePoll {
    @try {
        NSTimeInterval interval = [self axs_desiredPollInterval];
        [self.pollTimer setFireDate:[NSDate dateWithTimeIntervalSinceNow:interval]];
    } @catch (__unused NSException *e) {}
}

- (void)axs_onAppDidBecomeActive:(NSNotification *)note {
    @try {
        // 回前台立即提前唤醒一次：若通话刚建立/路由刚变化，尽快进入高频守护。
        [self.pollTimer setFireDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    } @catch (__unused NSException *e) {}
}

#pragma mark - 微信通话免提控制（蓝牙为触发，强制手机扬声器；贴耳回听筒）

/// 微信进程专用多级配置读取。
/// 背景：微信沙盒进程读不到 /var/mobile/Library/Preferences/com.axs.btcallspeaker.plist，
/// cfprefsd 跨域 NSUserDefaults 也可能返回空；面板/SpringBoard 会把配置镜像到 /tmp 与微信沙盒。
/// 优先级：全局 plist → /tmp 镜像 → 微信沙盒 Documents 镜像 → 微信沙盒 Library/Preferences → NSUserDefaults。
/// 带 1s 缓存（通话建立时用 force 强制刷新），并记录每个候选的命中/失败明细供日志定位。
- (NSDictionary *)axs_readConfigForce:(BOOL)force {
    if (!force && self.axs_cachedConfig && self.axs_configCachedAt &&
        [[NSDate date] timeIntervalSinceDate:self.axs_configCachedAt] < 1.0) {
        return self.axs_cachedConfig;
    }

    NSString *home = NSHomeDirectory() ?: @"";
    NSArray<NSString *> *paths = @[
        @"/var/mobile/Library/Preferences/com.axs.btcallspeaker.plist",
        @"/tmp/BtCallSpeaker.config.plist",
        [home stringByAppendingPathComponent:@"Documents/BtCallSpeaker.config.plist"],
        [home stringByAppendingPathComponent:@"Library/Preferences/com.axs.btcallspeaker.plist"],
    ];

    NSMutableArray<NSString *> *detail = [NSMutableArray array];
    NSDictionary *chosen = nil;
    NSString *chosenSource = nil;
    NSFileManager *fm = [NSFileManager defaultManager];

    for (NSString *p in paths) {
        if (p.length == 0) continue;
        @try {
            BOOL exists = [fm fileExistsAtPath:p];
            unsigned long long size = 0;
            if (exists) {
                NSDictionary *attr = [fm attributesOfItemAtPath:p error:nil];
                size = [attr fileSize];
            }
            NSDictionary *d = exists ? [NSDictionary dictionaryWithContentsOfFile:p] : nil;
            if ([d isKindOfClass:[NSDictionary class]] && d.count > 0) {
                chosen = d;
                chosenSource = p;
                [detail addObject:[NSString stringWithFormat:@"✓%@(%lluB,%lu键)",
                                   p, size, (unsigned long)d.count]];
                break;
            } else {
                [detail addObject:[NSString stringWithFormat:@"✗%@(exists=%d,size=%llu,%@)",
                                   p, exists, size,
                                   (!exists ? @"不存在" : (d ? @"空字典" : @"读取失败"))]];
            }
        } @catch (NSException *e) {
            [detail addObject:[NSString stringWithFormat:@"!%@(%@)", p, e.name]];
        }
    }

    // 最后兜底：NSUserDefaults 跨域 suite（cfprefsd）。
    if (!chosen) {
        @try {
            NSUserDefaults *ud = [[NSUserDefaults alloc] initWithSuiteName:@"com.axs.btcallspeaker"];
            [ud synchronize];
            NSDictionary *pd = [ud persistentDomainForName:@"com.axs.btcallspeaker"];
            if ([pd isKindOfClass:[NSDictionary class]] && pd.count > 0) {
                chosen = pd;
                chosenSource = @"NSUserDefaults-suite";
                [detail addObject:[NSString stringWithFormat:@"✓NSUserDefaults(%lu键)", (unsigned long)pd.count]];
            } else {
                [detail addObject:@"✗NSUserDefaults-suite(空)"];
            }
        } @catch (NSException *e) {
            [detail addObject:[NSString stringWithFormat:@"!NSUserDefaults(%@)", e.name]];
        }
    }

    self.axs_cachedConfig = chosen ?: @{};
    self.axs_configCachedAt = [NSDate date];
    self.axs_configSource = chosenSource ?: @"<全部通道均失败，使用空配置>";
    self.axs_configSourceDetail = [detail componentsJoinedByString:@"  "];
    return self.axs_cachedConfig;
}

- (NSDictionary *)axs_readConfig {
    return [self axs_readConfigForce:NO];
}

/// 微信读不到配置时，发 Darwin 通知请常驻的 SpringBoard 主 dylib 立即把全局配置镜像到 /tmp 与微信沙盒，
/// 然后延迟 1.2s 强制重读一次。覆盖“装完未注销 / /tmp 被清空 / 面板未重新写入”等情况。
- (void)axs_requestConfigMirrorFromSpringBoard {
    @try {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge CFStringRef)@"com.axs.btcallspeaker.request-config-mirror",
            NULL, NULL, YES);
        [self axs_log:@"[配置] 已请求 SpringBoard 重新镜像配置，1.2s 后重读"];
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            NSDictionary *p = [weakSelf axs_readConfigForce:YES];
            NSUInteger n = [p[@"devicePolicies"] isKindOfClass:[NSDictionary class]]
                ? [(NSDictionary *)p[@"devicePolicies"] count] : 0;
            [weakSelf axs_log:@"[配置] 镜像请求后重读：来源=%@，已设置设备 %lu 台",
                              weakSelf.axs_configSource ?: @"?", (unsigned long)n];
        });
    } @catch (NSException *e) {
        [self axs_log:@"[配置] 请求镜像异常: %@", e];
    }
}

/// 通话建立时若设备策略为空，启动通话内自愈：周期性请 SpringBoard 重新镜像并强制重读，
/// 覆盖“SpringBoard 刚重启 / cfprefsd 未就绪 / Darwin 通知丢失 / /tmp 被空镜像覆盖”等窗口。
/// 一旦读到非空设备策略，立即重置粘性匹配并补一次蓝牙诊断 + 守护，让免提/贴耳自动补上。
- (void)axs_startConfigSelfHealForCall {
    self.configHealToken++;
    NSInteger token = self.configHealToken;
    __block BOOL healed = NO;   // 用 __block 标志在异步块间共享，避免写 enumerate 的 stop 悬空指针
    __weak typeof(self) weakSelf = self;
    [self axs_log:@"[配置自愈] 通话建立时设备策略为空，开始通话内自愈（最多 4 次，覆盖 SB 重启窗口）。"];
    NSArray<NSNumber *> *delays = @[@0.8, @1.8, @3.2, @5.0];
    [delays enumerateObjectsUsingBlock:^(NSNumber *delayNum, NSUInteger idx, BOOL *stop) {
        (void)stop;
        NSTimeInterval delay = delayNum.doubleValue;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || healed) return;
            @try {
                if (token != self.configHealToken) return; // 已进入下一通/通话已结束
                if (![self axs_isCallActive]) return;
                // 每次都请 SpringBoard 补镜像（它可能刚重启、观察者刚注册，Darwin 通知不持久）。
                @try {
                    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                        (__bridge CFStringRef)@"com.axs.btcallspeaker.request-config-mirror",
                        NULL, NULL, YES);
                } @catch (__unused NSException *e) {}
                NSDictionary *p = [self axs_readConfigForce:YES];
                NSUInteger n = [p[@"devicePolicies"] isKindOfClass:[NSDictionary class]]
                    ? [(NSDictionary *)p[@"devicePolicies"] count] : 0;
                [self axs_log:@"[配置自愈] 第 %lu/4 次重读（%.1fs）：来源=%@，已设置设备 %lu 台；明细=%@",
                            (unsigned long)(idx + 1), delay,
                            self.axs_configSource ?: @"?", (unsigned long)n,
                            self.axs_configSourceDetail ?: @"?"];
                if (n > 0) {
                    // 镜像到达：重置本轮匹配状态，立即重新诊断并守护（免提/贴耳自动补上）。
                    healed = YES;
                    self.lockedMatchedName = nil;
                    self.noMatchLoggedThisCall = NO;
                    [self axs_log:@"[配置自愈] 已读到 %lu 台设备策略，立即重新匹配并守护。", (unsigned long)n];
                    [self axs_logBluetoothMatchDiagnostic];
                    [self axs_routeGuardTick];
                }
            } @catch (NSException *e) {
                [self axs_log:@"[配置自愈] 第 %lu 次异常: %@", (unsigned long)(idx + 1), e];
            }
        });
    }];
}

/// 读取布尔偏好（缺省默认值）。
- (BOOL)axs_boolPref:(NSString *)key default:(BOOL)def {
    @try {
        NSDictionary *p = [self axs_readConfig];
        id v = p[key];
        if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v boolValue];
        if ([v isKindOfClass:[NSString class]]) return [(NSString *)v boolValue];
    } @catch (__unused NSException *e) {}
    return def;
}

/// 规范化设备名用于匹配：去空格/标点/大小写，只保留字母数字（中文保留）。
- (NSString *)axs_normalizeName:(NSString *)raw {
    if (![raw isKindOfClass:[NSString class]]) return @"";
    NSMutableString *out = [NSMutableString stringWithCapacity:raw.length];
    for (NSUInteger i = 0; i < raw.length; i++) {
        unichar c = [raw characterAtIndex:i];
        // 保留字母、数字、中文等非空白非标点字符；去掉空格、连字符、括号等。
        if (![[NSCharacterSet whitespaceAndNewlineCharacterSet] characterIsMember:c] &&
            ![[NSCharacterSet punctuationCharacterSet] characterIsMember:c]) {
            [out appendFormat:@"%C", c];
        }
    }
    return [out lowercaseString];
}

/// 当前 AVAudioSession 中所有蓝牙端口（HFP/A2DP/LE）的 portName，去重。
- (NSArray<NSString *> *)axs_currentBluetoothPortNames {
    NSMutableArray<AVAudioSessionPortDescription *> *ports = [NSMutableArray array];
    @try {
        AVAudioSession *s = [AVAudioSession sharedInstance];
        [ports addObjectsFromArray:s.currentRoute.outputs];
        [ports addObjectsFromArray:s.currentRoute.inputs];
        [ports addObjectsFromArray:s.availableInputs];
        id availOut = [s valueForKey:@"availableOutputs"];
        if ([availOut isKindOfClass:[NSArray class]]) [ports addObjectsFromArray:availOut];
    } @catch (__unused NSException *e) {}

    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (AVAudioSessionPortDescription *p in ports) {
        if (![p isKindOfClass:[AVAudioSessionPortDescription class]]) continue;
        NSString *t = p.portType ?: @"";
        BOOL isBT = [t isEqualToString:AVAudioSessionPortBluetoothHFP] ||
                    [t isEqualToString:AVAudioSessionPortBluetoothA2DP] ||
                    [t isEqualToString:AVAudioSessionPortBluetoothLE];
        if (isBT && p.portName.length && ![names containsObject:p.portName]) {
            [names addObject:p.portName];
        }
    }
    return names;
}

/// 判断端口是否为蓝牙类型。
- (BOOL)axs_isBluetoothPortType:(NSString *)t {
    if (!t.length) return NO;
    return [t isEqualToString:AVAudioSessionPortBluetoothHFP] ||
           [t isEqualToString:AVAudioSessionPortBluetoothA2DP] ||
           [t isEqualToString:AVAudioSessionPortBluetoothLE];
}

/// 命中“已设置”的蓝牙设备：返回命中的端口显示名（用于日志/粘性），未命中返回 nil。
/// 匹配规则：当前蓝牙端口名 与 偏好 deviceNames 中任一显示名 规范化后相等或互相包含；
/// 若只配置了一台设备，则降级为“任意蓝牙端口即命中”（覆盖端口名与面板名不一致）。
- (NSString *)axs_matchConfiguredBluetoothDevice {
    NSDictionary *prefs = [self axs_readConfig];
    NSDictionary *policies = [prefs[@"devicePolicies"] isKindOfClass:[NSDictionary class]] ? prefs[@"devicePolicies"] : nil;
    NSDictionary *names = [prefs[@"deviceNames"] isKindOfClass:[NSDictionary class]] ? prefs[@"deviceNames"] : nil;
    if (policies.count == 0) return nil;

    NSArray<NSString *> *portNames = [self axs_currentBluetoothPortNames];
    if (portNames.count == 0) return nil;

    // 收集所有已设置设备的显示名（deviceNames 的 value）。
    NSMutableArray<NSString *> *configuredNames = [NSMutableArray array];
    for (id key in policies) {
        id nm = names[key];
        if ([nm isKindOfClass:[NSString class]] && [(NSString *)nm length]) {
            [configuredNames addObject:nm];
        }
    }

    // 1) 名称精确/包含匹配。
    for (NSString *portName in portNames) {
        NSString *pn = [self axs_normalizeName:portName];
        if (pn.length == 0) continue;
        for (NSString *cfg in configuredNames) {
            NSString *cn = [self axs_normalizeName:cfg];
            if (cn.length == 0) continue;
            if ([pn isEqualToString:cn] || [pn containsString:cn] || [cn containsString:pn]) {
                return portName;
            }
        }
    }

    // 2) 只配置一台时降级：任意蓝牙端口都视为它（HFP 协商期端口名可能缺失/变化）。
    if (policies.count == 1) {
        return portNames.firstObject;
    }
    return nil;
}

- (BOOL)axs_isSpeakerOutputActive {
    for (AVAudioSessionPortDescription *p in [AVAudioSession sharedInstance].currentRoute.outputs) {
        if ([p.portType isEqualToString:AVAudioSessionPortBuiltInSpeaker]) return YES;
    }
    return NO;
}

- (BOOL)axs_isReceiverOutputActive {
    for (AVAudioSessionPortDescription *p in [AVAudioSession sharedInstance].currentRoute.outputs) {
        if ([p.portType isEqualToString:AVAudioSessionPortBuiltInReceiver]) return YES;
    }
    return NO;
}

/// 强制手机扬声器（微信进程内对微信自己的 AVAudioSession 操作）。
/// 两路兜底：① AllowBluetooth+DefaultToSpeaker + override Speaker；
/// ② 若实际输出仍停在蓝牙，去掉 AllowBluetooth（options:0）再 override，强制系统不把蓝牙作为通话输出。
- (void)axs_forceSpeaker {
    @try {
        AVAudioSession *s = [AVAudioSession sharedInstance];

        // 第一路：保留蓝牙输入，输出强制扬声器。
        NSError *err = nil;
        [s setCategory:AVAudioSessionCategoryPlayAndRecord
                 mode:AVAudioSessionModeVoiceChat
              options:AVAudioSessionCategoryOptionAllowBluetooth | AVAudioSessionCategoryOptionDefaultToSpeaker
                error:&err];
        if (err) [self axs_log:@"[免提] setCategory(扬声器-路1) 失败: %@", err];
        [s setActive:YES error:nil];
        NSError *ovErr = nil;
        BOOL ok = [s overrideOutputAudioPort:AVAudioSessionPortOverrideSpeaker error:&ovErr];
        [self axs_log:@"[免提] 路1 override Speaker ok=%d err=%@ 当前输出=%@",
                      ok, ovErr ?: @"无", [self axs_currentOutputSummary]];

        // 0.5s 后验证；若仍非扬声器，走第二路（去 AllowBluetooth）。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @try {
                if ([self axs_isSpeakerOutputActive]) {
                    [self axs_log:@"[免提] 验证成功：实际输出已是手机扬声器 ✓"];
                    return;
                }
                [self axs_log:@"[免提] 路1 后输出仍非扬声器（%@），尝试路2：去掉 AllowBluetooth 强制扬声器",
                              [self axs_currentOutputSummary]];
                AVAudioSession *s2 = [AVAudioSession sharedInstance];
                NSError *e2 = nil;
                [s2 setCategory:AVAudioSessionCategoryPlayAndRecord
                         mode:AVAudioSessionModeVoiceChat
                      options:AVAudioSessionCategoryOptionDefaultToSpeaker
                        error:&e2];
                if (e2) [self axs_log:@"[免提] setCategory(扬声器-路2) 失败: %@", e2];
                [s2 setActive:YES error:nil];
                NSError *ov2 = nil;
                BOOL ok2 = [s2 overrideOutputAudioPort:AVAudioSessionPortOverrideSpeaker error:&ov2];
                [self axs_log:@"[免提] 路2 override Speaker ok=%d err=%@", ok2, ov2 ?: @"无"];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    [self axs_log:@"[免提] 路2 验证：扬声器=%d 听筒=%d 当前输出=%@",
                                  [self axs_isSpeakerOutputActive], [self axs_isReceiverOutputActive],
                                  [self axs_currentOutputSummary]];
                });
            } @catch (NSException *e) {
                [self axs_log:@"[免提] 验证/路2 异常: %@", e];
            }
        });

        self.lastOverrideAt = [NSDate date];
        self.speakerForced = YES;
        self.earpieceForced = NO;
    } @catch (NSException *e) {
        [self axs_log:@"[免提] forceSpeaker 异常: %@", e];
    }
}

/// 当前输出端口摘要（日志用）。
- (NSString *)axs_currentOutputSummary {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (AVAudioSessionPortDescription *p in [AVAudioSession sharedInstance].currentRoute.outputs) {
        [parts addObject:[NSString stringWithFormat:@"%@(%@)", p.portType ?: @"?", p.portName ?: @"?"]];
    }
    return parts.count ? [parts componentsJoinedByString:@","] : @"<无输出>";
}

/// 贴耳回听筒：清除扬声器 override，让系统在贴耳时落到内置听筒。
- (void)axs_forceEarpiece {
    @try {
        AVAudioSession *s = [AVAudioSession sharedInstance];
        NSError *err = nil;
        [s setCategory:AVAudioSessionCategoryPlayAndRecord
                 mode:AVAudioSessionModeVoiceChat
              options:0
                error:&err];
        if (err) [self axs_log:@"[听筒] setCategory(听筒) 失败: %@", err];
        [s setActive:YES error:nil];
        NSError *ovErr = nil;
        BOOL ok = [s overrideOutputAudioPort:AVAudioSessionPortOverrideNone error:&ovErr];
        if (!ok || ovErr) {
            [self axs_log:@"[听筒] overrideOutputAudioPort(None) 失败 ok=%d err=%@", ok, ovErr];
        } else {
            // 记录 idleTimerDisabled：若微信通话界面禁用了系统自动锁屏，可据此判断“切了听筒仍不熄屏”
            // 是否由微信侧常亮导致；proximityState 确认贴耳硬件状态；输出摘要确认是否真落到 Receiver。
            [self axs_log:@"[听筒] 已切回听筒（override None，贴耳）idleTimerDisabled=%d proximityState=%d 当前输出=%@",
                          [UIApplication sharedApplication].idleTimerDisabled,
                          [UIDevice currentDevice].proximityState,
                          [self axs_currentOutputSummary]];
        }
        self.lastOverrideAt = [NSDate date];
        self.earpieceForced = YES;
        self.speakerForced = NO;
    } @catch (NSException *e) {
        [self axs_log:@"[听筒] forceEarpiece 异常: %@", e];
    }
}

/// 通话结束：恢复系统默认路由。
- (void)axs_restoreRouteAfterCallEnd {
    @try {
        AVAudioSession *s = [AVAudioSession sharedInstance];
        NSError *err = nil;
        [s overrideOutputAudioPort:AVAudioSessionPortOverrideNone error:&err];
        if (err) [self axs_log:@"[恢复] overrideNone 失败: %@", err];
        [s setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:nil];
        self.speakerForced = NO;
        self.earpieceForced = NO;
        self.guardCorrections = 0;
        self.lockedMatchedName = nil;
        self.noMatchLoggedThisCall = NO;
        [self axs_log:@"[恢复] 通话结束，已恢复系统默认音频路由。"];
    } @catch (NSException *e) {
        [self axs_log:@"[恢复] 异常: %@", e];
    }
}

/// 守护 tick：通话中，命中已设置蓝牙则按“贴耳→听筒 / 拿开→扬声器”持续纠正。
- (void)axs_routeGuardTick {
    @try {
        if (![self axs_boolPref:@"enabled" default:YES]) return;
        if (![self axs_boolPref:@"autoRoute" default:YES]) return;
        if (![self axs_boolPref:@"wechatSupport" default:YES]) return;
        if (![self axs_isCallActive]) return;

        // 视频通话（VideoChat）不做贴耳切换，保持微信默认免提（用户确认视频贴耳不熄屏即可）；
        // 语音通话（VoiceChat，含兜底判定的通话）每秒保活传感器并轮询 proximityState。
        BOOL isVideoCall = [self axs_isVideoCall];
        if (isVideoCall) {
            // 上升沿若因 mode 尚未切换而误开传感器，mode 稳定后在此关闭（仅在开着时执行一次，不刷屏）。
            if (self.proximityMonitoring || self.proximityObserverInstalled) {
                [self axs_stopProximityMonitoring];
            }
        } else {
            [self axs_ensureProximityMonitoringForCall];
        }

        // 命中已设置蓝牙设备（粘性：本轮通话一旦命中，即使 HFP 短暂协商消失也保持）。
        NSString *matched = self.lockedMatchedName;
        if (matched.length == 0) {
            matched = [self axs_matchConfiguredBluetoothDevice];
            if (matched.length) {
                self.lockedMatchedName = matched;
                [self axs_log:@"[触发] 命中已设置蓝牙设备：%@ → 微信通话自动免提", matched];
            }
        }
        if (matched.length == 0) {
            // 未连接已设置蓝牙：不干预，但每通电话记录一次原因，
            // 证明微信 dylib 已注入并在守护（否则日志里完全看不到微信进程）。
            if (!self.noMatchLoggedThisCall) {
                self.noMatchLoggedThisCall = YES;
                NSDictionary *prefs = [self axs_readConfig];
                NSDictionary *policies = [prefs[@"devicePolicies"] isKindOfClass:[NSDictionary class]] ? prefs[@"devicePolicies"] : @{};
                NSArray<NSString *> *ports = [self axs_currentBluetoothPortNames];
                [self axs_log:@"[未触发] 未命中已设置蓝牙（已设置 %lu 台，当前蓝牙端口 %lu 个）；"
                              @"未连蓝牙属正常，连接已设置设备后才会免提。",
                              (unsigned long)policies.count, (unsigned long)ports.count];
            }
            return;
        }

        // 贴耳优先（仅语音通话）：贴耳时强制听筒；拿开时强制扬声器。视频通话恒为扬声器方向。
        BOOL wantEarpiece = (!isVideoCall) && (self.proximityMonitoring && self.proximityCovered);
        BOOL satisfied = wantEarpiece ? [self axs_isReceiverOutputActive] : [self axs_isSpeakerOutputActive];
        if (satisfied) return;

        // 最小间隔，避免与系统/微信抖动对抗时高频 override。
        if (self.lastOverrideAt &&
            [[NSDate date] timeIntervalSinceDate:self.lastOverrideAt] < kAxsWXMinOverrideGap) {
            return;
        }
        if (self.guardCorrections >= kAxsWXMaxGuardCorrections) {
            return;
        }
        self.guardCorrections++;
        if (wantEarpiece) {
            [self axs_log:@"[守护] 贴耳，纠正为听筒（第 %ld 次）", (long)self.guardCorrections];
            [self axs_forceEarpiece];
        } else {
            [self axs_log:@"[守护] 拿开/免提，纠正为手机扬声器（第 %ld 次）", (long)self.guardCorrections];
            [self axs_forceSpeaker];
        }
    } @catch (NSException *e) {
        [self axs_log:@"routeGuardTick 异常: %@", e];
    }
}

#pragma mark - 接近传感器（贴耳回听筒）

/// 通话中持续确保接近传感器可用（幂等，可被上升沿/延迟块/每秒守护重复调用）。
/// 真机根因（v1.7.0-38 日志）：微信 VoIP 音频会话建立/扬声器模式下，系统或微信可能把
/// proximityMonitoringEnabled 置回 NO，且 UIDeviceProximityStateDidChangeNotification 停止投递；
/// 本方法每次都核对“实际”开关并在被关时重新 NO→YES 激活，同时主动轮询 proximityState
/// 作为通知丢失时的兜底。正常状态下静默，仅在首次启动/被重开/轮询到变化时写日志。
- (void)axs_ensureProximityMonitoringForCall {
    if (![self axs_boolPref:@"proximityToEarpiece" default:YES]) {
        return;
    }
    @try {
        UIDevice *dev = [UIDevice currentDevice];
        BOOL actualEnabled = dev.isProximityMonitoringEnabled;
        if (!actualEnabled) {
            // 传感器被关闭（首次或被微信/系统覆盖）：重新激活。
            dev.proximityMonitoringEnabled = YES;
            BOOL nowEnabled = dev.isProximityMonitoringEnabled;
            if (nowEnabled) {
                if (!self.proximityMonitoring) {
                    [self axs_log:@"贴耳监控已启动（语音通话按需开启），当前 proximityState=%d", dev.proximityState];
                } else {
                    [self axs_log:@"[贴耳] 通话中检测到传感器被关闭，已重新开启（proximityState=%d）", dev.proximityState];
                }
                self.proximityMonitoring = YES;
            } else {
                [self axs_log:@"[贴耳] 重新开启传感器失败（isProximityMonitoringEnabled 仍为 NO）"];
                return;
            }
        } else if (!self.proximityMonitoring) {
            // 实际已开但本地标志丢失（理论上少见），补齐标志。
            self.proximityMonitoring = YES;
        }

        // 确保通知观察者已注册（双保险，防止历史上被移除）。
        if (!self.proximityObserverInstalled) {
            [[NSNotificationCenter defaultCenter] addObserver:self
                                                     selector:@selector(axs_onProximityStateChanged:)
                                                         name:UIDeviceProximityStateDidChangeNotification
                                                       object:nil];
            self.proximityObserverInstalled = YES;
        }

        // 主动轮询当前贴耳状态：即使系统通知被抑制，每秒守护也能感知并触发切换。
        BOOL state = dev.proximityState;
        if (state != self.proximityCovered) {
            self.proximityCovered = state;
            [self axs_log:@"[贴耳] 轮询检测到状态变化 covered=%d（通知可能被抑制）", state];
            dispatch_async(dispatch_get_main_queue(), ^{
                [self axs_routeGuardTick];
            });
        }
    } @catch (NSException *e) {
        [self axs_log:@"[贴耳] 保活/轮询异常: %@", e];
    }
}

/// 通话结束时关闭接近传感器并移除通知，避免微信空闲时硬件传感器常驻耗电。
- (void)axs_stopProximityMonitoring {
    if (!self.proximityMonitoring && !self.proximityObserverInstalled) return;
    self.proximityMonitoring = NO;
    self.proximityCovered = NO;
    if (self.proximityObserverInstalled) {
        [[NSNotificationCenter defaultCenter] removeObserver:self
                                                        name:UIDeviceProximityStateDidChangeNotification
                                                      object:nil];
        self.proximityObserverInstalled = NO;
    }
    @try {
        [UIDevice currentDevice].proximityMonitoringEnabled = NO;
    } @catch (__unused NSException *e) {}
    [self axs_log:@"贴耳监控已停止（通话结束，关闭传感器省电）。"];
}

- (void)axs_onProximityStateChanged:(NSNotification *)note {
    @try {
        BOOL covered = [UIDevice currentDevice].proximityState;
        self.proximityCovered = covered;
        [self axs_log:@"[贴耳] 状态变化 covered=%d", covered];
        // 立即触发一次守护（贴耳→听筒，拿开→扬声器）。
        dispatch_async(dispatch_get_main_queue(), ^{
            [self axs_routeGuardTick];
        });
    } @catch (__unused NSException *e) {}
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

/// 当前是否为微信语音通话（PlayAndRecord + VoiceChat）。贴耳切听筒/熄屏只对语音生效。
- (BOOL)axs_isVoiceCall {
    @try {
        AVAudioSession *s = [AVAudioSession sharedInstance];
        return [[s category] isEqualToString:AVAudioSessionCategoryPlayAndRecord] &&
               [[s mode] isEqualToString:AVAudioSessionModeVoiceChat];
    } @catch (__unused NSException *e) {
        return NO;
    }
}

/// 当前是否为微信视频通话（PlayAndRecord + VideoChat）。视频保持免提，不做贴耳干预。
- (BOOL)axs_isVideoCall {
    @try {
        AVAudioSession *s = [AVAudioSession sharedInstance];
        return [[s category] isEqualToString:AVAudioSessionCategoryPlayAndRecord] &&
               [[s mode] isEqualToString:AVAudioSessionModeVideoChat];
    } @catch (__unused NSException *e) {
        return NO;
    }
}

#pragma mark - 通知

- (void)axs_onRouteChange:(NSNotification *)note {
    @try {
        NSUInteger reason = [note.userInfo[AVAudioSessionRouteChangeReasonKey] unsignedIntegerValue];
        NSString *reasonText = [self axs_routeChangeReasonText:reason];
        [self axs_log:@"[系统通知] AVAudioSessionRouteChange reason=%lu(%@) previousRoute=%@",
                      (unsigned long)reason, reasonText,
                      [self axs_routeDescriptionFromRoute:note.userInfo[AVAudioSessionRouteChangePreviousRouteKey]]];
        // 省电 + 防重复：通知只做一行摘要，不再每次都 dump 十几行完整快照（一次通话建立会来 4~6 次
        // reason=3/4/8，重复快照是主要 IO/CPU 开销）。完整快照由 pollTick 的“通话建立/结束/路由签名变化”
        // 去重分支统一输出。
        // 1) 立即在主队列跑一次轮询：通话建立瞬间靠系统事件唤醒，不依赖空闲降频后的 3s/10s 间隔。
        dispatch_async(dispatch_get_main_queue(), ^{
            [self axs_pollTick];
        });
        // 2) 延迟 0.3s 等系统路由稳定后再守护一次，对抗微信/系统在 HFP 协商窗口把路由拉回蓝牙。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self axs_routeGuardTick];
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
    // 对齐参考插件 wxcallmute 在微信进程验证过的多路径策略：
    // 越狱环境下微信进程通常可写 /var/mobile/Documents、/var/mobile/Library/Logs、
    // /var/jb/tmp、/tmp；同时兜底微信沙盒 Documents/tmp（一定可写）。
    // 注意：/var/mobile/Library/BtCallSpeaker.log 是主 dylib（SpringBoard）的文件，
    // 微信沙盒进程多半无权写，仅作尝试，不作为唯一来源。
    return @[
        @"/var/mobile/Documents/BtCallSpeakerWX.log",
        @"/var/mobile/Library/Logs/BtCallSpeakerWX.log",
        @"/var/jb/tmp/BtCallSpeakerWX.log",
        @"/tmp/BtCallSpeakerWX.log",
        @"/var/mobile/Library/BtCallSpeakerWX.log",
        @"/var/mobile/Library/BtCallSpeaker.log",
        @"/var/mobile/Media/BtCallSpeakerWX.log",
        @"/var/mobile/BtCallSpeakerWX.log",
        [home stringByAppendingPathComponent:@"Documents/BtCallSpeakerWX.log"],
        [home stringByAppendingPathComponent:@"tmp/BtCallSpeakerWX.log"],
        NSTemporaryDirectory() ? [NSTemporaryDirectory() stringByAppendingPathComponent:kAxsWXLogFileName] : @"",
    ];
}

- (void)axs_openLog {
    NSArray<NSString *> *candidates = [self axs_logCandidates];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSMutableArray<NSString *> *writable = [NSMutableArray array];
    NSMutableArray<NSString *> *failed = [NSMutableArray array];
    for (NSString *path in candidates) {
        if (path.length == 0 || [seen containsObject:path]) continue;
        [seen addObject:path];
        @try {
            NSString *dir = [path stringByDeletingLastPathComponent];
            NSError *dirErr = nil;
            [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:&dirErr];
            if (![fm fileExistsAtPath:path]) {
                NSError *wErr = nil;
                [[NSData data] writeToFile:path options:NSDataWritingAtomic error:&wErr];
                if (wErr) [failed addObject:[NSString stringWithFormat:@"%@(建文件失败:%@)", path, wErr.localizedDescription]];
            }
            NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:path];
            if (h) {
                // 每个可写路径都保留一个句柄，实现多写；不提前 return。
                [self.logHandles addObject:h];
                [self.logPaths addObject:path];
                [writable addObject:path];
            } else {
                [failed addObject:[NSString stringWithFormat:@"%@(无法打开句柄)", path]];
            }
        } @catch (NSException *e) {
            [failed addObject:[NSString stringWithFormat:@"%@(异常:%@)", path, e.name]];
        }
    }
    // 把路径可写性记录到沙盒日志（此时至少沙盒 Documents 一定可写，能看到这条）。
    if (writable.count) {
        NSLog(@"[BtCallSpeakerWX] 可写日志路径: %@", writable);
    }
    if (failed.count) {
        NSLog(@"[BtCallSpeakerWX] 不可写路径: %@", failed);
    }
}

/// 写一个 BOOT 标记文件到多个易找位置，用户用 Filza 看到它即证明微信 dylib 已注入。
- (void)axs_writeBootMarker {
    @try {
        NSString *wxVer = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"?";
        NSString *body = [NSString stringWithFormat:
                          @"BtCallSpeaker WX dylib injected OK\nversion=%@\ntime=%@\npid=%d\nwechat=%@(%@)\nbundle=%@\n",
                          kAxsWXDiagVersion,
                          [NSDate date],
                          [NSProcessInfo processInfo].processIdentifier,
                          wxVer,
                          [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"?",
                          [[NSBundle mainBundle] bundleIdentifier] ?: @"?"];
        NSData *data = [body dataUsingEncoding:NSUTF8StringEncoding];
        NSArray *paths = @[
            @"/var/mobile/Documents/BtCallSpeakerWX_BOOT.txt",
            @"/var/mobile/Library/Logs/BtCallSpeakerWX_BOOT.txt",
            @"/var/jb/tmp/BtCallSpeakerWX_BOOT.txt",
            @"/tmp/BtCallSpeakerWX_BOOT.txt",
            [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/BtCallSpeakerWX_BOOT.txt"],
        ];
        for (NSString *p in paths) {
            @try {
                [[NSFileManager defaultManager] createDirectoryAtPath:[p stringByDeletingLastPathComponent]
                                          withIntermediateDirectories:YES attributes:nil error:nil];
                [data writeToFile:p options:NSDataWritingAtomic error:nil];
            } @catch (__unused NSException *e) {}
        }
    } @catch (__unused NSException *e) {}
}

/// 通话建立时的蓝牙匹配诊断：把“配置了哪些已设置设备”和“当前实际蓝牙端口”都打出来，
/// 即使没命中也能看出是没连蓝牙、名字不匹配、还是偏好没读到。
- (void)axs_logBluetoothMatchDiagnostic {
    @try {
        NSDictionary *prefs = [self axs_readConfig];
        NSDictionary *policies = [prefs[@"devicePolicies"] isKindOfClass:[NSDictionary class]] ? prefs[@"devicePolicies"] : @{};
        NSDictionary *names = [prefs[@"deviceNames"] isKindOfClass:[NSDictionary class]] ? prefs[@"deviceNames"] : @{};

        NSMutableArray<NSString *> *cfg = [NSMutableArray array];
        for (id key in policies) {
            NSString *nm = names[key];
            [cfg addObject:[NSString stringWithFormat:@"%@(%@)=%@",
                            [nm isKindOfClass:[NSString class]] && [(NSString *)nm length] ? nm : @"<无名>",
                            key, policies[key]]];
        }
        NSArray<NSString *> *ports = [self axs_currentBluetoothPortNames];
        NSString *matched = [self axs_matchConfiguredBluetoothDevice];

        [self axs_log:@"[蓝牙诊断] 已设置设备 %lu 台: %@",
                      (unsigned long)policies.count,
                      cfg.count ? [cfg componentsJoinedByString:@"; "] : @"<空——设置页未勾选任何设备>"];
        [self axs_log:@"[蓝牙诊断] 当前 AVAudioSession 蓝牙端口 %lu 个: %@",
                      (unsigned long)ports.count,
                      ports.count ? [ports componentsJoinedByString:@", "] : @"<无——通话时蓝牙未连接或 HFP 未建立>"];
        [self axs_log:@"[蓝牙诊断] 匹配结果: %@", matched.length ? matched : @"未命中（不触发免提）"];
    } @catch (NSException *e) {
        [self axs_log:@"[蓝牙诊断] 异常: %@", e];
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
