#import "AxsBtCallSpeakerManager.h"
#import "AxsBtCallSpeakerConfig.h"

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CallKit/CallKit.h>
#import <objc/runtime.h>
#import <mach-o/dyld.h>
#import <sys/sysctl.h>

// TUCallCenter 通话状态通知（TelephonyUtilities 导出的通知名常量，
// 直接按字符串监听即可，无需链接私有框架）。
static NSString *const kAxsTUCallConnectedNotification = @"TUCallCenterCallConnectedNotification";
static NSString *const kAxsTUCallStatusChangedNotification = @"TUCallCenterCallStatusChangedNotification";
static NSString *const kAxsTUCallStartedConnectingNotification = @"TUCallCenterCallStartedConnectingNotification";
static NSString *const kAxsTUCallCenterResetNotification = @"TUCallCenterResetCallStateNotification";

static NSString *const kAxsLogFileName = @"BtCallSpeaker.log";

@interface AxsBtCallSpeakerManager () <CXCallObserverDelegate>
@property (nonatomic, strong) NSFileHandle *logHandle;
@property (nonatomic, strong) NSLock *logLock;
@property (nonatomic, copy) NSString *logPath;
@property (nonatomic, strong) dispatch_queue_t workQueue;
@property (nonatomic, strong) CXCallObserver *callObserver;

@property (nonatomic, assign) BOOL started;
@property (nonatomic, assign) BOOL callActive;          // 通话进行中（接通后到结束）
@property (nonatomic, assign) BOOL speakerForced;      // 本轮通话是否已执行过强制
@property (nonatomic, assign) NSInteger routeGuardCount;
@property (nonatomic, strong) NSTimer *routeGuardTimer;
@property (nonatomic, strong) NSDate *lastOverrideAt;
@property (atomic, strong) NSDate *lastBluetoothSeenAt; // 最近一次检测到蓝牙音频设备的时间
@end

@implementation AxsBtCallSpeakerManager

+ (void)axs_start {
    static AxsBtCallSpeakerManager *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
        [instance axs_bootstrap];
    });
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _logLock = [[NSLock alloc] init];
        _workQueue = dispatch_queue_create("com.axs.btcallspeaker.work", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

#pragma mark - 启动

- (void)axs_bootstrap {
    [self axs_openLog];
    [self axs_log:@"================ 蓝牙通话免提 启动 ================"];
    [self axs_log:[NSString stringWithFormat:@"日志文件路径=%@", self.logPath ?: @"<无法创建，将尝试兜底>"]];
    [self axs_log:[NSString stringWithFormat:@"进程=%@  iOS=%@  设备=%@  可执行=%s",
                  [NSProcessInfo processInfo].processName ?: @"?",
                  [UIDevice currentDevice].systemVersion ?: @"?",
                  [self axs_machineName],
                  _dyld_get_image_name(0) ?: "?"]];

    // 配置快照（默认 enabled=YES；未来设置面板写入同一偏好域即可生效）。
    BOOL enabled = [[AxsBtCallSpeakerConfig axs_btcallspeaker_shared] axs_btcallspeaker_isEnabled];
    [self axs_log:[NSString stringWithFormat:@"功能开关 enabled=%d", enabled]];
    if (!enabled) {
        [self axs_log:@"功能已关闭，仅保留日志，不安装监听。"];
        return;
    }

    [self axs_installNotifications];
    [self axs_installCallObserver];

    // 启动时先记录一次当前路由（便于判断蓝牙是否已连接）。
    dispatch_async(self.workQueue, ^{
        [self axs_logRoute:@"启动时路由"];
    });
    [self axs_log:@"监听已安装：TUCallCenter 通知 + CXCallObserver + AVAudioSession 路由变化。"];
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

#pragma mark - 日志（多路径兜底，确保真机一定能取到）

- (void)axs_openLog {
    NSArray<NSString *> *candidates = @[
        @"/var/mobile/Library/BtCallSpeaker.log",
        @"/var/mobile/Media/BtCallSpeaker.log",
        @"/var/mobile/BtCallSpeaker.log",
    ];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *path in candidates) {
        @try {
            NSString *dir = [path stringByDeletingLastPathComponent];
            [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
            if ([[NSData data] writeToFile:path atomically:YES]) {
                self.logPath = path;
                self.logHandle = [NSFileHandle fileHandleForWritingAtPath:path];
                break;
            }
        } @catch (__unused NSException *e) {}
    }
}

- (void)axs_log:(NSString *)text {
    if (!text) return;
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n",
                       [NSDateFormatter localizedStringFromDate:[NSDate date]
                                                      dateStyle:NSDateFormatterNoStyle
                                                      timeStyle:NSDateFormatterMediumStyle],
                       text];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    @try {
        [self.logLock lock];
        if (self.logHandle) {
            [self.logHandle writeData:data];
        } else if (self.logPath) {
            NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:self.logPath];
            [h seekToEndOfFile];
            [h writeData:data];
            [h closeFile];
        }
        [self.logLock unlock];
    } @catch (__unused NSException *e) {
        @try { [self.logLock unlock]; } @catch (__unused NSException *e2) {}
    }
    // 同时输出到系统日志，方便用 Console.app / 真机日志工具查看。
    NSLog(@"[BtCallSpeaker] %@", text);
}

#pragma mark - 通知监听

- (void)axs_installNotifications {
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];

    // 通话接通（主触发）。
    [nc addObserver:self selector:@selector(axs_onCallConnected:)
               name:kAxsTUCallConnectedNotification object:nil];
    // 通话状态变化（辅助日志 + 结束兜底）。
    [nc addObserver:self selector:@selector(axs_onCallStatusChanged:)
               name:kAxsTUCallStatusChangedNotification object:nil];
    [nc addObserver:self selector:@selector(axs_onCallStartedConnecting:)
               name:kAxsTUCallStartedConnectingNotification object:nil];
    [nc addObserver:self selector:@selector(axs_onCallReset:)
               name:kAxsTUCallCenterResetNotification object:nil];

    // 音频路由变化（蓝牙连接/断开、系统把路由拉回蓝牙时用于守护）。
    [nc addObserver:self selector:@selector(axs_onRouteChanged:)
               name:AVAudioSessionRouteChangeNotification object:nil];
}

- (void)axs_installCallObserver {
    @try {
        self.callObserver = [[CXCallObserver alloc] init];
        [self.callObserver setDelegate:self queue:self.workQueue];
        [self axs_log:@"CXCallObserver 已注册。"];
    } @catch (NSException *e) {
        [self axs_log:[NSString stringWithFormat:@"CXCallObserver 注册失败: %@", e]];
    }
}

#pragma mark - CXCallObserverDelegate（第二路接通检测）

- (void)callObserver:(CXCallObserver *)callObserver callChanged:(CXCall *)call {
    @try {
        [self axs_log:[NSString stringWithFormat:@"CXCall 变化: uuid=%@ outgoing=%d connected=%d ended=%d",
                       call.UUID.UUIDString ?: @"?", call.isOutgoing, call.hasConnected, call.hasEnded]];
        if (call.hasConnected && !call.hasEnded) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self axs_handleCallConnectedWithSource:@"CXCallObserver"];
            });
        }
        if (call.hasEnded) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self axs_handleCallEndedWithSource:@"CXCallObserver"];
            });
        }
    } @catch (NSException *e) {
        [self axs_log:[NSString stringWithFormat:@"CXCall 回调异常: %@", e]];
    }
}

#pragma mark - TUCallCenter 通知处理

- (void)axs_onCallConnected:(NSNotification *)note {
    [self axs_log:[NSString stringWithFormat:@"收到 TUCallCenterCallConnectedNotification userInfo=%@",
                   note.userInfo ?: @{}]];
    dispatch_async(dispatch_get_main_queue(), ^{
        [self axs_handleCallConnectedWithSource:@"TUCallCenter"];
    });
}

- (void)axs_onCallStatusChanged:(NSNotification *)note {
    [self axs_log:[NSString stringWithFormat:@"TUCallCenterCallStatusChanged userInfo=%@", note.userInfo ?: @{}]];
    // 状态变化里也可能携带“已接通”，作为兜底触发。
    NSDictionary *ui = note.userInfo;
    if ([ui isKindOfClass:[NSDictionary class]]) {
        for (id value in ui.allValues) {
            if ([value respondsToSelector:@selector(isConnected)] &&
                [value respondsToSelector:@selector(isOnHold)]) {
                @try {
                    if ([value isConnected]) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            [self axs_handleCallConnectedWithSource:@"TUCallStatus"];
                        });
                    }
                } @catch (__unused NSException *e) {}
            }
        }
    }
}

- (void)axs_onCallStartedConnecting:(NSNotification *)note {
    [self axs_log:@"通话开始连接（StartedConnecting），等待接通。"];
}

- (void)axs_onCallReset:(NSNotification *)note {
    [self axs_log:@"收到 TUCallCenterResetCallState，按通话结束处理。"];
    dispatch_async(dispatch_get_main_queue(), ^{
        [self axs_handleCallEndedWithSource:@"TUCallReset"];
    });
}

#pragma mark - 路由变化

- (void)axs_onRouteChanged:(NSNotification *)note {
    NSDictionary *ui = note.userInfo;
    NSUInteger reason = [ui[AVAudioSessionRouteChangeReasonKey] unsignedIntegerValue];
    [self axs_log:[NSString stringWithFormat:@"AVAudioSession 路由变化 reason=%lu", (unsigned long)reason]];
    dispatch_async(self.workQueue, ^{
        [self axs_logRoute:@"路由变化后"];
    });

    // 通话中且已强制过：若系统把输出拉回蓝牙/听筒，做有限次守护，重新切回扬声器。
    if (self.callActive && self.speakerForced) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self axs_routeGuardTick];
        });
    }
}

#pragma mark - 蓝牙检测

/// 判定一个端口类型是否为蓝牙音频端口（HFP 通话 / A2DP 音乐 / BLE）。
- (BOOL)axs_isBluetoothPortType:(NSString *)type {
    if (!type.length) return NO;
    return [type isEqualToString:AVAudioSessionPortBluetoothHFP] ||
           [type isEqualToString:AVAudioSessionPortBluetoothA2DP] ||
           [type isEqualToString:AVAudioSessionPortBluetoothLE];
}

/// 读取 availableOutputs（该属性在部分 SDK 头文件未声明，用 KVC 运行时安全访问）。
- (NSArray<AVAudioSessionPortDescription *> *)axs_availableOutputs {
    @try {
        id value = [[AVAudioSession sharedInstance] valueForKey:@"availableOutputs"];
        if ([value isKindOfClass:[NSArray class]]) return value;
    } @catch (__unused NSException *e) {}
    return nil;
}

/// 当前是否有蓝牙音频设备连接：综合“当前输出路由 / 可用输出 / 可用输入”三处，
/// 覆盖通话中走 HFP、纯音箱 A2DP 未占通话路由、以及路由尚未切换的时序。
- (BOOL)axs_isBluetoothConnected {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSMutableArray<AVAudioSessionPortDescription *> *ports = [NSMutableArray array];
    [ports addObjectsFromArray:session.currentRoute.outputs];
    [ports addObjectsFromArray:session.currentRoute.inputs];
    [ports addObjectsFromArray:session.availableInputs];
    NSArray *availOut = [self axs_availableOutputs];
    if (availOut) [ports addObjectsFromArray:availOut];

    for (AVAudioSessionPortDescription *port in ports) {
        if ([port isKindOfClass:[AVAudioSessionPortDescription class]] &&
            [self axs_isBluetoothPortType:port.portType]) {
            self.lastBluetoothSeenAt = [NSDate date];
            return YES;
        }
    }
    return NO;
}

/// 接通瞬间的判定：当前已连接，或最近 60 秒内检测到过蓝牙（覆盖路由建立延迟）。
- (BOOL)axs_isBluetoothRecentlyConnected {
    if ([self axs_isBluetoothConnected]) return YES;
    NSDate *last = self.lastBluetoothSeenAt;
    if (last && [[NSDate date] timeIntervalSinceDate:last] <= 60.0) return YES;
    return NO;
}

- (NSString *)axs_routeDescription {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSMutableArray<NSString *> *outs = [NSMutableArray array];
    for (AVAudioSessionPortDescription *p in session.currentRoute.outputs) {
        [outs addObject:[NSString stringWithFormat:@"%@(%@)", p.portType, p.portName]];
    }
    NSMutableArray<NSString *> *ins = [NSMutableArray array];
    for (AVAudioSessionPortDescription *p in session.currentRoute.inputs) {
        [ins addObject:[NSString stringWithFormat:@"%@(%@)", p.portType, p.portName]];
    }
    return [NSString stringWithFormat:@"outputs=[%@] inputs=[%@]",
            [outs componentsJoinedByString:@", "], [ins componentsJoinedByString:@", "]];
}

- (void)axs_logRoute:(NSString *)tag {
    [self axs_log:[NSString stringWithFormat:@"%@：%@ 蓝牙=%d",
                  tag, [self axs_routeDescription], [self axs_isBluetoothConnected]]];
}

#pragma mark - 通话接通 / 结束主流程

- (void)axs_handleCallConnectedWithSource:(NSString *)source {
    if (self.callActive) {
        [self axs_log:[NSString stringWithFormat:@"接通事件(%@)重复，忽略（本轮已处理）。", source]];
        return;
    }
    self.callActive = YES;
    self.speakerForced = NO;
    self.routeGuardCount = 0;
    [self axs_log:[NSString stringWithFormat:@"★ 通话接通（来源 %@），开始判断蓝牙并切免提。", source]];

    // 等音频会话/蓝牙路由稳定后再判断与切换；分多个时间点重试，覆盖路由建立时序。
    NSArray<NSNumber *> *delays = @[@(0.25), @(0.7), @(1.4), @(2.4)];
    for (NSNumber *d in delays) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(d.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self axs_attemptForceSpeakerWithReason:[NSString stringWithFormat:@"接通后 %.2fs", d.doubleValue]];
        });
    }
    // 启动路由守护定时器（每 1.2s 检查一次，最多 8 次，约 10s）。
    [self axs_startRouteGuard];
}

- (void)axs_handleCallEndedWithSource:(NSString *)source {
    if (!self.callActive) return;
    [self axs_log:[NSString stringWithFormat:@"通话结束（来源 %@），恢复系统默认路由。", source]];
    self.callActive = NO;
    self.speakerForced = NO;
    [self axs_stopRouteGuard];
    [self axs_restoreDefaultRoute];
}

#pragma mark - 强制扬声器

- (void)axs_attemptForceSpeakerWithReason:(NSString *)reason {
    if (!self.callActive) return;

    BOOL bt = [self axs_isBluetoothRecentlyConnected];
    [self axs_log:[NSString stringWithFormat:@"[%@] 蓝牙检测(含60s记忆)=%d，当前路由：%@",
                  reason, bt, [self axs_routeDescription]]];

    // 需求：仅蓝牙连接时才强制免提。若当前既没有蓝牙输出也没有蓝牙输入，
    // 说明蓝牙设备未参与本次通话，保持系统默认（听筒），不做干预。
    if (!bt) {
        [self axs_log:@"未检测到蓝牙音频设备，保持系统默认路由，不切免提。"];
        return;
    }

    BOOL ok = [self axs_forceSpeakerViaAudioSession];
    self.speakerForced = YES;

    // 切换后短暂等待，读取真实路由验证。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self axs_logRoute:[NSString stringWithFormat:@"[%@] override 后验证", reason]];
        BOOL nowSpeaker = [self axs_isSpeakerOutputActive];
        [self axs_log:[NSString stringWithFormat:@"override 返回=%d，当前是否扬声器=%d", ok, nowSpeaker]];
        if (!nowSpeaker) {
            // 公开 API 未生效（常见于系统电话音频会话仲裁），用 UI 按钮兜底。
            [self axs_forceSpeakerViaUIButton];
        }
    });
}

- (BOOL)axs_forceSpeakerViaAudioSession {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError *err = nil;

    // 电话通话使用 PlayAndRecord + VoiceChat；允许蓝牙但我们随后 override 到扬声器。
    BOOL catOk = [session setCategory:AVAudioSessionCategoryPlayAndRecord
                                 mode:AVAudioSessionModeVoiceChat
                              options:AVAudioSessionCategoryOptionAllowBluetooth
                                error:&err];
    if (!catOk) {
        [self axs_log:[NSString stringWithFormat:@"setCategory 失败: %@", err]];
    }

    NSError *activeErr = nil;
    BOOL activeOk = [session setActive:YES error:&activeErr];
    if (!activeOk) {
        [self axs_log:[NSString stringWithFormat:@"setActive 失败: %@", activeErr]];
    }

    NSError *ovErr = nil;
    BOOL ovOk = [session overrideOutputAudioPort:AVAudioSessionPortOverrideSpeaker error:&ovErr];
    if (!ovOk) {
        [self axs_log:[NSString stringWithFormat:@"overrideOutputAudioPort(Speaker) 失败: %@", ovErr]];
    } else {
        [self axs_log:@"overrideOutputAudioPort(Speaker) 调用成功。"];
    }
    self.lastOverrideAt = [NSDate date];
    return ovOk;
}

- (BOOL)axs_isSpeakerOutputActive {
    for (AVAudioSessionPortDescription *p in [AVAudioSession sharedInstance].currentRoute.outputs) {
        if ([p.portType isEqualToString:AVAudioSessionPortBuiltInSpeaker]) return YES;
    }
    return NO;
}

- (void)axs_restoreDefaultRoute {
    @try {
        AVAudioSession *session = [AVAudioSession sharedInstance];
        NSError *err = nil;
        [session overrideOutputAudioPort:AVAudioSessionPortOverrideNone error:&err];
        if (err) [self axs_log:[NSString stringWithFormat:@"恢复 overrideNone 失败: %@", err]];
        [session setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:nil];
        [self axs_log:@"已恢复系统默认音频路由。"];
    } @catch (NSException *e) {
        [self axs_log:[NSString stringWithFormat:@"恢复路由异常: %@", e]];
    }
}

#pragma mark - 路由守护（有限次，避免抖动）

- (void)axs_startRouteGuard {
    [self axs_stopRouteGuard];
    self.routeGuardTimer = [NSTimer scheduledTimerWithTimeInterval:1.2
                                                            target:self
                                                          selector:@selector(axs_routeGuardTick)
                                                          userInfo:nil
                                                           repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.routeGuardTimer forMode:NSRunLoopCommonModes];
}

- (void)axs_stopRouteGuard {
    [self.routeGuardTimer invalidate];
    self.routeGuardTimer = nil;
}

- (void)axs_routeGuardTick {
    if (!self.callActive) { [self axs_stopRouteGuard]; return; }
    if (self.routeGuardCount >= 8) {
        [self axs_stopRouteGuard];
        [self axs_log:@"路由守护达到上限 8 次，停止（避免反复切换）。"];
        return;
    }
    // 冷却：距上次 override 至少 1 秒。
    if (self.lastOverrideAt && [[NSDate date] timeIntervalSinceDate:self.lastOverrideAt] < 1.0) return;

    if ([self axs_isSpeakerOutputActive]) return; // 已在扬声器，无需动作。

    // 通话中且蓝牙仍连接、输出却不是扬声器：重新切回。
    if ([self axs_isBluetoothConnected]) {
        self.routeGuardCount++;
        [self axs_log:[NSString stringWithFormat:@"守护：检测到输出离开扬声器（第 %ld 次），重新强制。",
                      (long)self.routeGuardCount]];
        [self axs_forceSpeakerViaAudioSession];
        [self axs_forceSpeakerViaUIButton];
    }
}

#pragma mark - UI 按钮兜底（运行时动态查找，不写死 iOS17 类名）

- (void)axs_forceSpeakerViaUIButton {
    @try {
        UIWindow *keyWindow = nil;
        if (@available(iOS 13.0, *)) {
            for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                if (![scene isKindOfClass:[UIWindowScene class]]) continue;
                for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                    if (w.isKeyWindow) { keyWindow = w; break; }
                }
                if (keyWindow) break;
            }
        }
        if (!keyWindow) keyWindow = [UIApplication sharedApplication].keyWindow;
        if (!keyWindow) {
            [self axs_log:@"UI 兜底：未找到 keyWindow。"];
            return;
        }

        NSMutableArray<UIControl *> *candidates = [NSMutableArray array];
        [self axs_collectSpeakerButtonsInView:keyWindow candidates:candidates];
        [self axs_log:[NSString stringWithFormat:@"UI 兜底：找到 %lu 个候选音频按钮。",
                      (unsigned long)candidates.count]];

        for (UIControl *btn in candidates) {
            @try {
                NSString *label = [self axs_buttonIdentity:btn];
                BOOL selected = btn.selected;
                [self axs_log:[NSString stringWithFormat:@"  候选按钮 %@ selected=%d enabled=%d",
                              label, selected, btn.enabled]];
                // 扬声器按钮通常 selected=YES 表示已开启；若未选中则点击。
                if (!selected && btn.enabled) {
                    [btn sendActionsForControlEvents:UIControlEventTouchUpInside];
                    [self axs_log:[NSString stringWithFormat:@"  → 已点击扬声器按钮：%@", label]];
                }
            } @catch (__unused NSException *e) {}
        }
    } @catch (NSException *e) {
        [self axs_log:[NSString stringWithFormat:@"UI 兜底异常: %@", e]];
    }
}

- (void)axs_collectSpeakerButtonsInView:(UIView *)view candidates:(NSMutableArray<UIControl *> *)out {
    if (!view || out.count > 60) return;
    @try {
        if ([view isKindOfClass:[UIControl class]]) {
            UIControl *c = (UIControl *)view;
            NSString *identity = [self axs_buttonIdentity:c];
            if ([self axs_isSpeakerLikeIdentity:identity]) {
                [out addObject:c];
            }
        }
        for (UIView *sub in view.subviews) {
            [self axs_collectSpeakerButtonsInView:sub candidates:out];
        }
    } @catch (__unused NSException *e) {}
}

- (NSString *)axs_buttonIdentity:(UIControl *)btn {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    [parts addObject:NSStringFromClass([btn class])];
    if (btn.accessibilityLabel.length) [parts addObject:[NSString stringWithFormat:@"label=%@", btn.accessibilityLabel]];
    if (btn.accessibilityIdentifier.length) [parts addObject:[NSString stringWithFormat:@"id=%@", btn.accessibilityIdentifier]];
    if ([btn isKindOfClass:[UIButton class]]) {
        NSString *title = ((UIButton *)btn).titleLabel.text;
        if (title.length) [parts addObject:[NSString stringWithFormat:@"title=%@", title]];
    }
    return [parts componentsJoinedByString:@" "];
}

- (BOOL)axs_isSpeakerLikeIdentity:(NSString *)identity {
    NSString *s = identity.lowercaseString;
    // 中文“扬声器/免提”、英文 speaker，以及系统音频路由按钮类名。
    if ([s containsString:@"speaker"] || [s containsString:@"扬声器"] ||
        [s containsString:@"免提"] || [s containsString:@"audio route"] ||
        [s containsString:@"audioroute"] || [s containsString:@"audio route button"] ||
        [s containsString:@"speakers"]) {
        return YES;
    }
    return NO;
}

@end
