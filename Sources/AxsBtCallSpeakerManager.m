#import "AxsBtCallSpeakerManager.h"
#import "AxsBtCallSpeakerConfig.h"
#import "AxsBtCallSpeakerPreferences.h"
#import "AxsBtCallSpeakerBluetooth.h"
#import "AxsBtCallSpeakerDeviceStore.h"
#import "AxsBtCallSpeakerCallRoute.h"
#import "AxsBtCallSpeakerLockUnlock.h"

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CallKit/CallKit.h>
#import <objc/runtime.h>
#import <mach-o/dyld.h>
#import <sys/sysctl.h>

// TUCallCenter 通话状态通知（TelephonyUtilities 导出的通知名常量，按字符串监听即可，
// 无需链接私有框架）。
static NSString *const kAxsTUCallConnectedNotification = @"TUCallCenterCallConnectedNotification";
static NSString *const kAxsTUCallStatusChangedNotification = @"TUCallCenterCallStatusChangedNotification";
static NSString *const kAxsTUCallStartedConnectingNotification = @"TUCallCenterCallStartedConnectingNotification";
static NSString *const kAxsTUCallCenterResetNotification = @"TUCallCenterResetCallStateNotification";

static NSString *const kAxsLogFileName = @"BtCallSpeaker.log";

// 插件版本（与 control / Info.plist / build.yml 保持一致），启动日志打印以便真机核对实际运行版本。
static NSString *const kAxsVersion = @"1.7.0";

// 面板打开“选择蓝牙设备”页时 post，让常驻 SpringBoard 立即刷新实时连接缓存。
static NSString *const kAxsRefreshDevicesNotification = @"com.axs.btcallspeaker.refresh-devices";

// 策略取值
static NSString *const kAxsPolicySpeaker = @"speaker";
static NSString *const kAxsPolicyEarpiece = @"earpiece";

// Darwin 通知回调（跨进程）：面板请求刷新设备缓存。
static void axs_refreshDevicesDarwinCallback(CFNotificationCenterRef center,
                                             void *observer,
                                             CFStringRef name,
                                             const void *object,
                                             CFDictionaryRef userInfo) {
    id mgr = (__bridge id)observer;
    if (!mgr) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([mgr respondsToSelector:@selector(axs_onRefreshDevicesRequest)]) {
            [mgr performSelector:@selector(axs_onRefreshDevicesRequest)];
        }
    });
}

// Darwin 通知回调（跨进程）：微信进程读不到配置时请求 SpringBoard 重新镜像。
static void axs_requestConfigMirrorDarwinCallback(CFNotificationCenterRef center,
                                                  void *observer,
                                                  CFStringRef name,
                                                  const void *object,
                                                  CFDictionaryRef userInfo) {
    id mgr = (__bridge id)observer;
    if (!mgr) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([mgr respondsToSelector:@selector(axs_onRequestConfigMirror)]) {
            [mgr performSelector:@selector(axs_onRequestConfigMirror)];
        }
    });
}

@interface AxsBtCallSpeakerManager () <CXCallObserverDelegate>
@property (nonatomic, strong) NSFileHandle *logHandle;
@property (nonatomic, strong) NSLock *logLock;
@property (nonatomic, copy) NSString *logPath;
@property (nonatomic, strong) dispatch_queue_t workQueue;
@property (nonatomic, strong) CXCallObserver *callObserver;

@property (nonatomic, assign) BOOL started;
@property (nonatomic, assign) BOOL callActive;
@property (nonatomic, copy) NSString *targetPolicy;   // 本轮通话目标策略 speaker/earpiece（贴耳时为“拿开后恢复”的策略）
@property (nonatomic, copy) NSString *lockedPolicy;   // 本轮通话首次命中后锁定的策略，不被 HFP 协商/端口消失/匹配失败覆盖
@property (nonatomic, assign) NSInteger routeGuardCount;
@property (nonatomic, strong) NSTimer *routeGuardTimer;
@property (nonatomic, strong) NSDate *lastOverrideAt;
@property (atomic, strong) NSDate *lastBluetoothSeenAt;
@property (nonatomic, strong) NSDate *lastCacheRefreshAt;
@property (nonatomic, strong) AxsBtCallSpeakerCallRoute *callRoute;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableDictionary *> *connectionState; // addr -> 连接状态/时间/来源
@property (nonatomic, assign) BOOL cacheRefreshPending;

// 贴耳自动切听筒（接近传感器）
@property (nonatomic, assign) BOOL proximityMonitoring;   // 传感器是否已启用
@property (nonatomic, assign) BOOL proximityCovered;       // 当前是否贴耳
@property (nonatomic, assign) BOOL proximityObserverInstalled;

// 微信进程内通话检测（微信不走系统 TU 蜂窝通道，用 CXCall + AVAudioSession 模式轮询）
@property (nonatomic, assign) BOOL wechatProcess;
@property (nonatomic, strong) NSTimer *wechatMonitorTimer;
@property (nonatomic, assign) BOOL wechatCallActive;        // 微信侧检测到的通话状态（去重）
@property (nonatomic, assign) BOOL wechatDiagnosticsLogged;
@property (nonatomic, assign) BOOL bootMirrorDone;           // 启动延迟镜像是否已读到非空偏好并完成
@end

@implementation AxsBtCallSpeakerManager

#pragma mark - 启动

+ (void)axs_start {
    static AxsBtCallSpeakerManager *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
        [instance axs_bootstrap];
    });
}

+ (NSString *)axs_currentLogPath {
    // 与 axs_openLog 的候选顺序保持一致，返回首个可写路径。
    NSArray<NSString *> *candidates = [self axs_logCandidates];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *path in candidates) {
        if ([fm fileExistsAtPath:path]) return path;
    }
    return candidates.firstObject;
}

+ (NSArray<NSString *> *)axs_logCandidates {
    NSString *home = NSHomeDirectory();
    return @[
        @"/var/mobile/Library/BtCallSpeaker.log",
        @"/var/mobile/Media/BtCallSpeaker.log",
        @"/var/mobile/BtCallSpeaker.log",
        [home stringByAppendingPathComponent:@"Documents/BtCallSpeaker.log"],
        [home stringByAppendingPathComponent:@"tmp/BtCallSpeaker.log"],
        NSTemporaryDirectory() ? [NSTemporaryDirectory() stringByAppendingPathComponent:kAxsLogFileName] : @"",
    ];
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _logLock = [[NSLock alloc] init];
        _workQueue = dispatch_queue_create("com.axs.btcallspeaker.work", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (AxsBtCallSpeakerCallRoute *)callRoute {
    if (!_callRoute) _callRoute = [AxsBtCallSpeakerCallRoute shared];
    return _callRoute;
}

- (BOOL)axs_isWeChatProcess {
    if (self.wechatProcess) return YES;
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
    NSString *pname = [NSProcessInfo processInfo].processName ?: @"";
    BOOL isWX = [bid isEqualToString:@"com.tencent.xin"] || [pname isEqualToString:@"WeChat"];
    if (isWX) self.wechatProcess = YES;
    return isWX;
}

- (BOOL)axs_isSpringBoardProcess {
    // 主 dylib filter 注入 com.apple.springboard；SB 的 bundleIdentifier 即 com.apple.springboard，
    // 进程名通常为 SpringBoard。InCallService/电话进程不会命中，避免在错误进程调用解锁 API。
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
    NSString *pname = [NSProcessInfo processInfo].processName ?: @"";
    return [bid isEqualToString:@"com.apple.springboard"] || [pname isEqualToString:@"SpringBoard"];
}

- (void)axs_bootstrap {
    // 1) ctor 阶段只做安全的文件日志与进程信息记录，确保能判断 dylib 是否注入。
    [self axs_openLog];
    [self axs_log:[NSString stringWithFormat:@"================ 蓝牙通话免提 v%@ 启动 ================", kAxsVersion]];
    [self axs_log:[NSString stringWithFormat:@"进程类型=%@", [self axs_isWeChatProcess] ? @"微信(WeChat)" : @"系统/电话进程"]];
    [self axs_log:[NSString stringWithFormat:@"日志文件路径=%@", self.logPath ?: @"<所有候选路径均不可写>"]];
    [self axs_log:[NSString stringWithFormat:@"进程=%@ PID=%d 注入镜像=%s",
                  [NSProcessInfo processInfo].processName ?: @"?",
                  [NSProcessInfo processInfo].processIdentifier,
                  _dyld_get_image_name(0) ?: "?"]];
    [self axs_log:[NSString stringWithFormat:@"主Bundle id=%@ 可执行=%@",
                  [[NSBundle mainBundle] bundleIdentifier] ?: @"<无>",
                  [[NSBundle mainBundle] executablePath] ?: @"<无>"]];
    [self axs_log:[NSString stringWithFormat:@"iOS=%@ 设备=%@ 沙盒Home=%@",
                  [UIDevice currentDevice].systemVersion ?: @"?",
                  [self axs_machineName], NSHomeDirectory()]];
    [self axs_log:[NSString stringWithFormat:@"BluetoothManager 可用=%d", [AxsBtCallSpeakerBluetooth axs_isAvailable]]];

    // 2) 重活（配置读取、CallKit、通知）延迟到主 runloop 就绪后，避免 ctor 过早初始化。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @try {
            [self axs_install];
        } @catch (NSException *e) {
            // 启动阶段任何异常都只记录，绝不让 SpringBoard 崩溃进入安全模式。
            [self axs_log:[NSString stringWithFormat:@"axs_install 启动异常(已捕获): %@", e]];
        }
    });
}

- (void)axs_install {
    // 启动即镜像一次当前配置到 /tmp 与微信沙盒：/tmp 重启会清空，SpringBoard 常驻负责重建，
    // 保证微信进程在用户尚未打开设置页时也能读到最新设备策略。
    [self axs_mirrorAndLogWithReason:@"启动配置镜像"];

    // 跨进程配置镜像请求观察者必须无条件安装（与总开关解耦）：即使 enabled=0 或启动早期
    // 误判为关闭，微信进程的自愈镜像请求也必须有人响应，否则微信会一直读到空配置。
    [self axs_installConfigMirrorObserver];

    // SpringBoard 启动早期 cfprefsd/全局偏好可能尚未就绪（真机日志显示最长约 10s 内
    // readPreferences 短暂返回空）。空配置保护不会覆盖旧镜像，这里再延迟重试，直到读到
    // 非空偏好后把好配置稳定镜像到 /tmp，避免微信在 SB 刚重启后立刻打电话时读到空。
    [self axs_scheduleBootMirrorRetryWithDelay:1.0 attempt:1];

    BOOL enabled = [[AxsBtCallSpeakerConfig axs_btcallspeaker_shared] axs_btcallspeaker_isEnabled];
    BOOL autoRoute = [self axs_boolConfig:@"autoRoute" default:YES];
    [self axs_log:[NSString stringWithFormat:@"配置 enabled=%d autoRoute=%d", enabled, autoRoute]];

    if (!enabled) {
        [self axs_log:@"总开关关闭，仅写诊断日志，不安装通话监听（配置镜像观察者仍保留，供微信自愈）。"];
        return;
    }

    [self axs_installNotifications];
    [self axs_installCallObserver];

    // 锁屏微信视频来电自动解锁：仅 SpringBoard 进程启动（解锁 API 与锁屏 UI 都在 SB）。
    // 与总开关解耦——即使免提总开关关闭，只要用户在面板单独开启锁屏视频功能，SB 仍需工作。
    if ([self axs_isSpringBoardProcess]) {
        BOOL lockVideoEnabled = [self axs_boolConfig:@"lockVideoAutoAnswer" default:NO];
        [self axs_log:[NSString stringWithFormat:@"锁屏视频自动接听开关=%d（SpringBoard 进程）。", lockVideoEnabled]];
        if (lockVideoEnabled) {
            [[AxsBtCallSpeakerLockUnlock shared] axs_startInSpringBoard];
        }
    }

    // 微信进程：启动通话状态轮询（微信语音/视频不走系统 TU 蜂窝通道）。
    if ([self axs_isWeChatProcess]) {
        [self axs_startWeChatMonitor];
        [self axs_logWeChatDiagnostics];
    }

    dispatch_async(self.workQueue, ^{
        @try {
            [self axs_logRoute:@"启动时路由"];
            [self axs_logBluetoothDevices:@"启动时蓝牙"];
            // 启动 BluetoothManager 连接/断开事件监听（轻量 NSNotification，不碰 TU、不做全类遍历）。
            [self axs_startBluetoothMonitor];
            // 关键：启动阶段绝不触碰 TUCallCenter/TelephonyUtilities。
            // 其类解析（NSClassFromString/dlopen）在 SpringBoard 启动早期后台线程执行，
            // 曾导致崩溃进入安全模式；TU 通话路由通道延迟到“电话接通后”惰性使用。
            // 常驻进程读取系统蓝牙历史并写缓存，供设置面板在读不到系统组容器时兜底。
            [self axs_refreshDeviceCache];
        } @catch (NSException *e) {
            [self axs_log:[NSString stringWithFormat:@"启动后台任务异常(已捕获，不影响 SpringBoard): %@", e]];
        }
    });
    [self axs_log:@"监听已安装：TUCallCenter 通知 + CXCallObserver + AVAudioSession 路由。"];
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

#pragma mark - 配置读取

- (id)axs_configValue:(NSString *)key default:(id)fallback {
    id v = [[AxsBtCallSpeakerConfig axs_btcallspeaker_shared] axs_btcallspeaker_valueForKey:key defaultValue:fallback];
    return v ?: fallback;
}

- (BOOL)axs_boolConfig:(NSString *)key default:(BOOL)fallback {
    id v = [self axs_configValue:key default:@(fallback)];
    return [v isKindOfClass:[NSNumber class]] ? [v boolValue] : fallback;
}

- (NSDictionary<NSString *, NSString *> *)axs_devicePolicies {
    id v = [self axs_configValue:@"devicePolicies" default:@{}];
    if ([v isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *out = [NSMutableDictionary dictionary];
        [v enumerateKeysAndObjectsUsingBlock:^(id k, id obj, BOOL *stop) {
            if ([k isKindOfClass:[NSString class]] && [obj isKindOfClass:[NSString class]]) {
                out[k] = obj;
            }
        }];
        return out;
    }
    return @{};
}

/// 面板写入的 address -> 设备显示名（v1.1.1 起），用于 BluetoothManager 拿不到 MAC 时按名称匹配。
- (NSDictionary<NSString *, NSString *> *)axs_deviceNames {
    id v = [self axs_configValue:@"deviceNames" default:@{}];
    if ([v isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *out = [NSMutableDictionary dictionary];
        [v enumerateKeysAndObjectsUsingBlock:^(id k, id obj, BOOL *stop) {
            if ([k isKindOfClass:[NSString class]] && [obj isKindOfClass:[NSString class]] &&
                [(NSString *)obj length] > 0) {
                out[k] = obj;
            }
        }];
        return out;
    }
    return @{};
}

#pragma mark - 日志（多路径兜底，确保真机一定能取到）

- (void)axs_openLog {
    NSArray<NSString *> *candidates = [AxsBtCallSpeakerManager axs_logCandidates];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *path in candidates) {
        if (path.length == 0) continue;
        @try {
            NSString *dir = [path stringByDeletingLastPathComponent];
            NSError *dirErr = nil;
            [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:&dirErr];
            // 用“创建空文件并可写”作为可写性探测；已存在则直接尝试打开追加。
            if (![fm fileExistsAtPath:path]) {
                NSError *writeErr = nil;
                BOOL ok = [[NSData data] writeToFile:path options:NSDataWritingAtomic error:&writeErr];
                if (!ok) {
                    [self axs_rawNSLog:[NSString stringWithFormat:@"日志路径不可写 %@ err=%@", path, writeErr.localizedDescription]];
                    continue;
                }
            }
            NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:path];
            if (h) {
                self.logPath = path;
                self.logHandle = h;
                return;
            }
        } @catch (NSException *e) {
            [self axs_rawNSLog:[NSString stringWithFormat:@"日志路径异常 %@: %@", path, e]];
        }
    }
}

- (void)axs_rawNSLog:(NSString *)text {
    NSLog(@"[BtCallSpeaker] %@", text);
}

- (void)axs_log:(NSString *)text {
    if (!text) return;
    NSString *proc = [NSProcessInfo processInfo].processName ?: @"?";
    NSString *line = [NSString stringWithFormat:@"[%@][%@] %@\n",
                       [NSDateFormatter localizedStringFromDate:[NSDate date]
                                                      dateStyle:NSDateFormatterNoStyle
                                                      timeStyle:NSDateFormatterMediumStyle],
                       proc, text];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    @try {
        [self.logLock lock];
        if (self.logHandle) {
            [self.logHandle seekToEndOfFile];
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
    [self axs_rawNSLog:text];
}

#pragma mark - 通知监听

- (void)axs_installNotifications {
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(axs_onCallConnected:)
               name:kAxsTUCallConnectedNotification object:nil];
    [nc addObserver:self selector:@selector(axs_onCallStatusChanged:)
               name:kAxsTUCallStatusChangedNotification object:nil];
    [nc addObserver:self selector:@selector(axs_onCallStartedConnecting:)
               name:kAxsTUCallStartedConnectingNotification object:nil];
    [nc addObserver:self selector:@selector(axs_onCallReset:)
               name:kAxsTUCallCenterResetNotification object:nil];
    [nc addObserver:self selector:@selector(axs_onRouteChanged:)
               name:AVAudioSessionRouteChangeNotification object:nil];
    // Config 单例在收到 Darwin 偏好变更并 reload 后，会在主队列 post 同名 NSNotification；
    // 总开关 / 自动切换 / 设备策略均在各读取点实时生效，这里仅保留通知入口（无需额外同步）。
    [nc addObserver:self selector:@selector(axs_onPreferencesChanged:)
               name:AxsBtCallSpeakerPreferencesChanged object:nil];

    // 面板请求刷新设备缓存（Darwin 跨进程）。
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    (__bridge const void *)self,
                                    axs_refreshDevicesDarwinCallback,
                                    (__bridge CFStringRef)kAxsRefreshDevicesNotification,
                                    NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
    // 注意：request-config-mirror 观察者在 axs_install 开头无条件安装（见 axs_installConfigMirrorObserver），
    // 不随 enabled 开关卸载，保证总开关关闭/启动误判窗口内微信仍能请求到配置镜像。
}

/// 无条件安装“微信请求重新镜像”Darwin 观察者（与总开关解耦）。
- (void)axs_installConfigMirrorObserver {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        (__bridge const void *)self,
                                        axs_requestConfigMirrorDarwinCallback,
                                        CFSTR("com.axs.btcallspeaker.request-config-mirror"),
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
    });
}

/// 读当前偏好并镜像到 /tmp 与微信沙盒，统一记录写入/保留明细（空配置保护会保留旧镜像）。
- (void)axs_mirrorAndLogWithReason:(NSString *)reason {
    @try {
        NSDictionary *prefs = axs_btcallspeaker_readPreferences();
        NSDictionary *result = axs_btcallspeaker_mirrorConfig(prefs);
        NSArray *written = [result[@"written"] isKindOfClass:[NSArray class]] ? result[@"written"] : @[];
        NSArray *kept = [result[@"kept"] isKindOfClass:[NSArray class]] ? result[@"kept"] : @[];
        NSMutableString *msg = [NSMutableString stringWithFormat:@"%@：写入 %lu 个位置",
                                reason, (unsigned long)written.count];
        if (written.count) {
            [msg appendFormat:@" %@", [written componentsJoinedByString:@" | "]];
        }
        if (kept.count) {
            [msg appendFormat:@"；空配置保护保留旧镜像 %lu 个：%@",
             (unsigned long)kept.count, [kept componentsJoinedByString:@" | "]];
        }
        if (!written.count && !kept.count) {
            [msg appendString:@"（无可用目标，可能权限不足）"];
        }
        [self axs_log:msg];
    } @catch (NSException *e) {
        [self axs_log:[NSString stringWithFormat:@"%@异常(已捕获): %@", reason, e]];
    }
}

- (void)axs_onRequestConfigMirror {
    [self axs_mirrorAndLogWithReason:@"收到微信镜像请求，已重新镜像"];
}

/// SB 启动后 cfprefsd/全局偏好可能短暂未就绪，readPreferences 返回空。递归延迟重试，
/// 一旦读到非空配置即镜像并停止；空读取时 mirrorConfig 的空配置保护会保留旧镜像不被破坏。
- (void)axs_scheduleBootMirrorRetryWithDelay:(NSTimeInterval)delay attempt:(NSUInteger)attempt {
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || self.bootMirrorDone) return;
        @try {
            NSDictionary *prefs = axs_btcallspeaker_readPreferences();
            if ([prefs isKindOfClass:[NSDictionary class]] && prefs.count > 0) {
                self.bootMirrorDone = YES;
                [self axs_mirrorAndLogWithReason:
                    [NSString stringWithFormat:@"启动延迟镜像(第%lu次/%.0fs，偏好已就绪)",
                     (unsigned long)attempt, delay]];
                return;
            }
            [self axs_log:[NSString stringWithFormat:
                           @"启动延迟镜像(第%lu次/%.0fs)：偏好仍为空，保留现有镜像并继续重试。",
                           (unsigned long)attempt, delay]];
            // 递增退避：1 → 2 → 4 → 8 秒，最多 4 次（覆盖真机观测到的约 10s 就绪窗口）。
            if (attempt < 4) {
                [self axs_scheduleBootMirrorRetryWithDelay:delay * 2.0 attempt:attempt + 1];
            } else {
                [self axs_log:@"启动延迟镜像：已达最大重试次数仍读到空偏好，等待微信请求或偏好变更触发镜像。"];
            }
        } @catch (NSException *e) {
            [self axs_log:[NSString stringWithFormat:@"启动延迟镜像(第%lu次)异常(已捕获): %@",
                           (unsigned long)attempt, e]];
        }
    });
}

- (void)axs_onPreferencesChanged:(NSNotification *)note {
    // 偏好变更（总开关 / 自动切换 / 设备策略）均由各读取点实时生效。
    // 额外职责：面板写入后把最新配置镜像到 /tmp 与微信沙盒，供微信进程读取（微信沙盒读不到全局偏好）。
    [self axs_mirrorAndLogWithReason:@"偏好变更，已镜像配置"];

    // 锁屏视频自动接听：用户在面板打开开关后，SpringBoard 常驻进程需免 respring 立即启动解锁模块。
    if ([self axs_isSpringBoardProcess]) {
        BOOL lockVideoEnabled = [self axs_boolConfig:@"lockVideoAutoAnswer" default:NO];
        if (lockVideoEnabled) {
            [[AxsBtCallSpeakerLockUnlock shared] axs_startInSpringBoard];
        }
    }
}

- (void)axs_onRefreshDevicesRequest {
    // 面板打开设备页时触发；1.5 秒节流，避免反复刷新。
    NSDate *now = [NSDate date];
    if (self.lastCacheRefreshAt && [now timeIntervalSinceDate:self.lastCacheRefreshAt] < 1.5) return;
    self.lastCacheRefreshAt = now;
    dispatch_async(self.workQueue, ^{
        [self axs_refreshDeviceCache];
    });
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

#pragma mark - CXCallObserverDelegate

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

#pragma mark - TUCallCenter 通知

- (void)axs_onCallConnected:(NSNotification *)note {
    [self axs_log:[NSString stringWithFormat:@"收到 TUCallCenterCallConnectedNotification userInfo=%@",
                   note.userInfo ?: @{}]];
    dispatch_async(dispatch_get_main_queue(), ^{
        [self axs_handleCallConnectedWithSource:@"TUCallCenter"];
    });
}

- (void)axs_onCallStatusChanged:(NSNotification *)note {
    [self axs_log:[NSString stringWithFormat:@"TUCallCenterCallStatusChanged userInfo=%@", note.userInfo ?: @{}]];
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
        // 蓝牙连接/断开都会触发路由变化；无论当前是否检测到蓝牙端口都刷新缓存（3 秒节流），
        // 这样断开时也能把 connected 校正为 NO，避免面板残留“已连接”。
        NSDate *now = [NSDate date];
        if (!self.lastCacheRefreshAt || [now timeIntervalSinceDate:self.lastCacheRefreshAt] > 3.0) {
            self.lastCacheRefreshAt = now;
            [self axs_refreshDeviceCache];
        }
    });
    if (self.callActive) {
        dispatch_async(dispatch_get_main_queue(), ^{
            // 已锁定：直接守护纠正；未锁定：借这次路由变化（常见于 HFP 端口建立）立即重新评估并尝试锁定。
            if (self.lockedPolicy.length) {
                [self axs_routeGuardTick];
            } else {
                [self axs_applyPolicyWithReason:@"路由变化重评估"];
            }
        });
    }
}

#pragma mark - 蓝牙检测

- (BOOL)axs_isBluetoothPortType:(NSString *)type {
    if (!type.length) return NO;
    return [type isEqualToString:AVAudioSessionPortBluetoothHFP] ||
           [type isEqualToString:AVAudioSessionPortBluetoothA2DP] ||
           [type isEqualToString:AVAudioSessionPortBluetoothLE];
}

- (NSArray<AVAudioSessionPortDescription *> *)axs_availableOutputs {
    @try {
        id value = [[AVAudioSession sharedInstance] valueForKey:@"availableOutputs"];
        if ([value isKindOfClass:[NSArray class]]) return value;
    } @catch (__unused NSException *e) {}
    return nil;
}

- (BOOL)axs_isBluetoothConnectedViaAudioSession {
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
    [self axs_log:[NSString stringWithFormat:@"%@：%@ 蓝牙(音频会话)=%d",
                  tag, [self axs_routeDescription], [self axs_isBluetoothConnectedViaAudioSession]]];
}

- (void)axs_logBluetoothDevices:(NSString *)tag {
    NSArray *connected = [AxsBtCallSpeakerBluetooth axs_connectedDevices];
    NSMutableArray<NSString *> *desc = [NSMutableArray array];
    for (AxsBtCallSpeakerBluetoothDevice *d in connected) {
        [desc addObject:[NSString stringWithFormat:@"%@<%@>%@",
                         d.name.length ? d.name : @"?", d.address,
                         d.audioDevice ? @"(音频)" : @""]];
    }
    [self axs_log:[NSString stringWithFormat:@"%@ BluetoothManager.connectedDevices=[%@]",
                  tag, desc.count ? [desc componentsJoinedByString:@", "] : @"空"]];

    // 同时记录系统蓝牙历史 plist 与当前音频端口名，便于判断“列表为空/匹配失败”的真实原因。
    NSArray<NSDictionary *> *stored = axs_btcs_storedBluetoothDevices();
    NSMutableArray<NSString *> *storedDesc = [NSMutableArray array];
    for (NSDictionary *d in stored) {
        NSString *storedName = d[kAxsBtcsDeviceName];
        if (![storedName isKindOfClass:[NSString class]] || storedName.length == 0) storedName = @"?";
        [storedDesc addObject:[NSString stringWithFormat:@"%@<%@>",
                                storedName, d[kAxsBtcsDeviceAddress]]];
    }
    [self axs_log:[NSString stringWithFormat:@"%@ 系统蓝牙历史 plist=[%@] 共%lu台；当前蓝牙端口名=[%@]",
                  tag,
                  storedDesc.count ? [storedDesc componentsJoinedByString:@", "] : @"空",
                  (unsigned long)stored.count,
                  [[self axs_currentBluetoothPortNames] componentsJoinedByString:@", "] ?: @"空"]];
}

/// 当前 AVAudioSession 中所有蓝牙端口（HFP/A2DP/LE）的 portName，去重。
- (NSArray<NSString *> *)axs_currentBluetoothPortNames {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSMutableArray<AVAudioSessionPortDescription *> *ports = [NSMutableArray array];
    [ports addObjectsFromArray:session.currentRoute.outputs];
    [ports addObjectsFromArray:session.currentRoute.inputs];
    NSArray *availOut = [self axs_availableOutputs];
    if (availOut) [ports addObjectsFromArray:availOut];

    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (AVAudioSessionPortDescription *p in ports) {
        if (![p isKindOfClass:[AVAudioSessionPortDescription class]]) continue;
        if (![self axs_isBluetoothPortType:p.portType]) continue;
        if (p.portName.length && ![names containsObject:p.portName]) [names addObject:p.portName];
    }
    return names;
}

/// 名称匹配：把“已配置设备名 + 系统 plist 中的显示名/出厂名”与当前蓝牙端口名比对。
- (NSString *)axs_policyByDeviceNameWithPolicies:(NSDictionary<NSString *, NSString *> *)policies
                                           names:(NSDictionary<NSString *, NSString *> *)names
                                     matchedName:(NSString * _Nullable * _Nullable)matchedName {
    NSArray<NSString *> *portNames = [self axs_currentBluetoothPortNames];
    if (portNames.count == 0 || policies.count == 0) return nil;

    // 实时读取系统蓝牙历史，补充每个 address 的显示名与出厂名（面板未存 defaultName 时也能匹配）。
    NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *candidatesByAddr = [NSMutableDictionary dictionary];
    for (NSDictionary *d in axs_btcs_storedBluetoothDevices()) {
        NSString *addr = d[kAxsBtcsDeviceAddress];
        if (![addr isKindOfClass:[NSString class]] || addr.length == 0) continue;
        NSMutableArray<NSString *> *cands = candidatesByAddr[addr] ?: [NSMutableArray array];
        NSString *n = d[kAxsBtcsDeviceName];
        NSString *dn = d[kAxsBtcsDeviceDefaultName];
        if ([n isKindOfClass:[NSString class]] && n.length) [cands addObject:n];
        if ([dn isKindOfClass:[NSString class]] && dn.length) [cands addObject:dn];
        candidatesByAddr[addr] = cands;
    }

    for (NSString *address in policies) {
        if (![address isKindOfClass:[NSString class]] || address.length == 0) continue;
        NSString *policy = policies[address];
        if (![policy isKindOfClass:[NSString class]] || policy.length == 0) continue;

        NSMutableArray<NSString *> *candidates = [NSMutableArray array];
        NSString *configured = names[address];
        if ([configured isKindOfClass:[NSString class]] && configured.length) [candidates addObject:configured];
        [candidates addObjectsFromArray:candidatesByAddr[address] ?: @[]];
        if (candidates.count == 0) continue;

        for (NSString *portName in portNames) {
            for (NSString *candidate in candidates) {
                if (axs_btcs_deviceNameMatches(candidate, portName)) {
                    if (matchedName) *matchedName = portName;
                    return policy;
                }
            }
        }
    }
    return nil;
}

/// 合并 BluetoothManager 与系统 plist 的设备，写入面板可读的缓存文件（/var/mobile/Library）。
/// 面板进程若读不到系统组容器，可直接读这份由常驻 SpringBoard 写入的缓存。
#pragma mark - 蓝牙连接事件监控与粘性状态

/// 启动 BluetoothManager 连接/断开事件监听。
/// 关键：即使普通进程里 connectedDevices 主动查询返回空，系统在设备连接/断开时仍会在本进程
/// post NSNotification，事件回调是不依赖音频流的实时链路状态来源。
- (void)axs_startBluetoothMonitor {
    @try {
        __weak typeof(self) weakSelf = self;
        [AxsBtCallSpeakerBluetooth axs_startConnectionMonitorWithHandler:
         ^(AxsBtCallSpeakerBTEventKind kind, NSString *address, NSString *name, BOOL connected, NSString *raw) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            // 回调在主队列；统一切到串行 workQueue，保证 connectionState 无并发访问。
            dispatch_async(strongSelf.workQueue, ^{
                [strongSelf axs_handleBluetoothEventKind:kind address:address name:name connected:connected raw:raw];
            });
        }];
        [self axs_log:@"蓝牙连接事件监听已启动（BluetoothManager 连接/断开通知）。"];
    } @catch (NSException *e) {
        [self axs_log:[NSString stringWithFormat:@"蓝牙事件监听启动异常(已捕获): %@", e]];
    }
}

/// 首次使用时从缓存文件加载持久化的连接状态（跨 SpringBoard 重启保留粘性时间）。
- (void)axs_ensureConnectionStateLoaded {
    if (self.connectionState) return;
    self.connectionState = [NSMutableDictionary dictionary];
    @try {
        NSDictionary *root = [NSDictionary dictionaryWithContentsOfFile:axs_btcs_deviceCachePath()];
        NSDictionary *map = root[@"connectedMap"];
        if ([map isKindOfClass:[NSDictionary class]]) {
            for (NSString *key in map) {
                id value = map[key];
                if ([key isKindOfClass:[NSString class]] && [value isKindOfClass:[NSDictionary class]]) {
                    self.connectionState[key] = [value mutableCopy];
                }
            }
        }
    } @catch (__unused NSException *e) {}
}

- (void)axs_handleBluetoothEventKind:(AxsBtCallSpeakerBTEventKind)kind
                              address:(NSString *)address
                                 name:(NSString *)name
                            connected:(BOOL)connected
                                  raw:(NSString *)raw {
    @try {
        [self axs_ensureConnectionStateLoaded];
        if (address.length) {
            NSMutableDictionary *st = self.connectionState[address];
            if (!st) {
                st = [NSMutableDictionary dictionary];
                self.connectionState[address] = st;
            }
            if (name.length) st[@"name"] = name;
            NSDate *now = [NSDate date];
            if (connected) {
                st[@"connected"] = @YES;
                st[@"lastPositiveAt"] = now;
                st[@"source"] = @"BM连接事件";
            } else {
                st[@"connected"] = @NO;
                st[@"lastNegativeAt"] = now;
                st[@"source"] = @"BM断开事件";
            }
        }
        [self axs_log:[NSString stringWithFormat:@"蓝牙事件 kind=%ld addr=%@ name=%@ connected=%d %@",
                      (long)kind, address ?: @"?", name ?: @"?", connected, raw ?: @""]];
        [self axs_scheduleCacheRefreshSoon];
    } @catch (NSException *e) {
        [self axs_log:[NSString stringWithFormat:@"蓝牙事件处理异常(已捕获): %@", e]];
    }
}

/// 事件后合并刷新（0.6s 内的连续事件只刷新一次）。
- (void)axs_scheduleCacheRefreshSoon {
    if (self.cacheRefreshPending) return;
    self.cacheRefreshPending = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), self.workQueue, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.cacheRefreshPending = NO;
        [strongSelf axs_refreshDeviceCache];
    });
}

- (void)axs_refreshDeviceCache {
    @try {
        [self axs_ensureConnectionStateLoaded];

        NSMutableArray<NSDictionary *> *devices = [NSMutableArray array];
        NSMutableSet<NSString *> *seen = [NSMutableSet set];

        void (^addDevice)(NSString *, NSString *, NSString *, BOOL, NSString *) =
        ^(NSString *addr, NSString *name, NSString *defaultName, BOOL paired, NSString *source) {
            if (!addr.length || [seen containsObject:addr]) return;
            [seen addObject:addr];
            NSMutableDictionary *item = [NSMutableDictionary dictionary];
            item[kAxsBtcsDeviceAddress] = addr;
            item[kAxsBtcsDeviceName] = name ?: @"";
            if (defaultName.length) item[kAxsBtcsDeviceDefaultName] = defaultName;
            item[kAxsBtcsDevicePaired] = @(paired);
            item[kAxsBtcsDeviceConnected] = @NO; // 稍后统一融合
            item[kAxsBtcsDeviceSource] = source;
            [devices addObject:item];
        };

        // 1) BluetoothManager：已配对 / 已连接 / 连接中。
        for (AxsBtCallSpeakerBluetoothDevice *d in [AxsBtCallSpeakerBluetooth axs_pairedDevices])
            addDevice(d.address, d.name, nil, d.paired, @"BluetoothManager");
        for (AxsBtCallSpeakerBluetoothDevice *d in [AxsBtCallSpeakerBluetooth axs_connectedDevices])
            addDevice(d.address, d.name, nil, d.paired, @"BluetoothManager");
        for (AxsBtCallSpeakerBluetoothDevice *d in [AxsBtCallSpeakerBluetooth axs_connectingDevices])
            addDevice(d.address, d.name, nil, d.paired, @"BluetoothManager");

        // 2) 系统蓝牙历史 plist（13 台配对设备的可靠来源）。
        for (NSDictionary *d in axs_btcs_storedBluetoothDevices()) {
            NSString *addr = d[kAxsBtcsDeviceAddress];
            if (![addr isKindOfClass:[NSString class]] || addr.length == 0 || [seen containsObject:addr]) continue;
            [seen addObject:addr];
            [devices addObject:[d mutableCopy]];
        }

        // 3) 收集本轮实时信号。
        NSMutableSet<NSString *> *positiveAddr = [NSMutableSet set];
        NSMutableSet<NSString *> *negativeAddr = [NSMutableSet set];
        NSMutableDictionary<NSString *, NSString *> *positiveSource = [NSMutableDictionary dictionary];
        NSMutableSet<NSString *> *liveNames = [NSMutableSet set];

        // 3a) BM 批量 connectedDevices（部分进程为空，作为补充）。
        for (AxsBtCallSpeakerBluetoothDevice *d in [AxsBtCallSpeakerBluetooth axs_connectedDevices]) {
            if (d.address.length) {
                [positiveAddr addObject:d.address];
                positiveSource[d.address] = @"BM连接数组";
            }
        }
        // 3b) AVAudioSession 当前蓝牙端口名（A2DP/HFP，放音/通话时可靠；空闲时可能为空）。
        for (NSString *n in [self axs_currentBluetoothPortNames]) {
            if ([n isKindOfClass:[NSString class]] && n.length) [liveNames addObject:n];
        }
        // 3c) 逐设备 deviceFromAddressString:（对每台已知设备查询，比批量数组更可能拿到状态）。
        for (NSMutableDictionary *item in devices) {
            NSString *addr = item[kAxsBtcsDeviceAddress];
            if (![addr isKindOfClass:[NSString class]] || addr.length == 0) continue;
            AxsBtCallSpeakerBluetoothDevice *dev = [AxsBtCallSpeakerBluetooth axs_deviceForAddress:addr];
            if (!dev) continue; // 查询返回 nil = 未知，不算负面
            if (dev.connected) {
                [positiveAddr addObject:addr];
                if (!positiveSource[addr]) positiveSource[addr] = @"BM逐设备查询";
            } else {
                [negativeAddr addObject:addr]; // 查到对象且明确未连接
            }
        }
        // 3d) 音频端口名按设备名匹配 → 正面信号。
        for (NSMutableDictionary *item in devices) {
            NSString *addr = item[kAxsBtcsDeviceAddress];
            if (!addr.length || [positiveAddr containsObject:addr]) continue;
            NSString *name = item[kAxsBtcsDeviceName];
            NSString *defaultName = item[kAxsBtcsDeviceDefaultName];
            for (NSString *liveName in liveNames) {
                if (([name isKindOfClass:[NSString class]] && name.length &&
                     axs_btcs_deviceNameMatches(name, liveName)) ||
                    ([defaultName isKindOfClass:[NSString class]] && defaultName.length &&
                     axs_btcs_deviceNameMatches(defaultName, liveName))) {
                    [positiveAddr addObject:addr];
                    positiveSource[addr] = @"音频端口";
                    break;
                }
            }
        }

        // 4) 粘性融合：本轮强信号优先；无明确信号时，60s 内的连接证据保留为“已连接”，
        //    避免“音频暂停导致 AVAudioSession 端口消失”被误判为蓝牙断开。
        NSDate *now = [NSDate date];
        const NSTimeInterval kStickyWindow = 60.0;
        NSUInteger liveCount = 0;
        for (NSMutableDictionary *item in devices) {
            NSString *addr = item[kAxsBtcsDeviceAddress];
            if (!addr.length) continue;
            NSMutableDictionary *st = self.connectionState[addr];
            if (!st) {
                st = [NSMutableDictionary dictionary];
                self.connectionState[addr] = st;
            }
            if ([item[kAxsBtcsDeviceName] isKindOfClass:[NSString class]] &&
                [(NSString *)item[kAxsBtcsDeviceName] length] && !st[@"name"]) {
                st[@"name"] = item[kAxsBtcsDeviceName];
            }

            BOOL connected = NO;
            NSString *source = nil;

            if ([positiveAddr containsObject:addr]) {
                connected = YES;
                source = positiveSource[addr] ?: @"实时信号";
                st[@"lastPositiveAt"] = now;
                st[@"connected"] = @YES;
                st[@"source"] = source;
            } else if ([negativeAddr containsObject:addr]) {
                connected = NO;
                source = @"BM查询未连接";
                st[@"lastNegativeAt"] = now;
                st[@"connected"] = @NO;
                st[@"source"] = source;
            } else {
                NSDate *lastPos = [st[@"lastPositiveAt"] isKindOfClass:[NSDate class]] ? st[@"lastPositiveAt"] : nil;
                NSDate *lastNeg = [st[@"lastNegativeAt"] isKindOfClass:[NSDate class]] ? st[@"lastNegativeAt"] : nil;
                BOOL posFresh = lastPos && [now timeIntervalSinceDate:lastPos] <= kStickyWindow;
                BOOL negNewer = lastNeg && (!lastPos || [lastNeg timeIntervalSinceDate:lastPos] > 0);
                if (posFresh && !negNewer) {
                    connected = YES;
                    source = @"粘性记忆";
                    st[@"connected"] = @YES;
                    st[@"source"] = source;
                } else {
                    connected = NO;
                    source = st[@"source"] ?: @"未连接";
                    st[@"connected"] = @NO;
                }
            }

            item[kAxsBtcsDeviceConnected] = @(connected);
            item[@"connectedSource"] = source ?: @"";
            if (st[@"lastPositiveAt"]) item[@"lastConnectedAt"] = st[@"lastPositiveAt"];
            if (connected) liveCount++;
        }

        // 5) 清理已不在设备列表的状态，避免无限增长。
        NSMutableSet<NSString *> *validAddrs = [NSMutableSet set];
        for (NSDictionary *item in devices) {
            if ([item[kAxsBtcsDeviceAddress] isKindOfClass:[NSString class]])
                [validAddrs addObject:item[kAxsBtcsDeviceAddress]];
        }
        for (NSString *addr in self.connectionState.allKeys) {
            if (![validAddrs containsObject:addr]) [self.connectionState removeObjectForKey:addr];
        }

        // 6) 写缓存 v2：devices + connectedMap + BM 全局状态 + 当前端口，供面板读取。
        BOOL bmAudio = [AxsBtCallSpeakerBluetooth axs_audioConnected];
        BOOL bmMgr = [AxsBtCallSpeakerBluetooth axs_managerConnected];
        NSMutableDictionary *root = [NSMutableDictionary dictionary];
        root[@"version"] = @2;
        root[@"updatedAt"] = now;
        root[@"devices"] = devices;
        root[@"connectedMap"] = self.connectionState;
        root[@"bmAudioConnected"] = @(bmAudio);
        root[@"bmManagerConnected"] = @(bmMgr);
        root[@"livePortNames"] = liveNames.allObjects ?: @[];

        NSError *error = nil;
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:root
                                                                 format:NSPropertyListBinaryFormat_v1_0
                                                                options:0 error:&error];
        BOOL ok = NO;
        if (data) ok = [data writeToFile:axs_btcs_deviceCachePath() options:NSDataWritingAtomic error:&error];

        [self axs_log:[NSString stringWithFormat:
                       @"设备缓存已刷新：%lu 台（已连接 %lu），实时端口=[%@]，BM音频=%d BM连接=%d，事件状态=%lu，写入=%d%@",
                       (unsigned long)devices.count, (unsigned long)liveCount,
                       liveNames.count ? [[liveNames allObjects] componentsJoinedByString:@", "] : @"空",
                       bmAudio, bmMgr, (unsigned long)self.connectionState.count, ok,
                       ok ? @"" : [NSString stringWithFormat:@" err=%@", error.localizedDescription ?: @""]]];
    } @catch (NSException *e) {
        [self axs_log:[NSString stringWithFormat:@"刷新设备缓存异常: %@", e]];
    }
}

#pragma mark - 策略匹配（选中的蓝牙设备 -> speaker/earpiece）

/// 计算本轮通话应采用的策略；未命中任何“已勾选且已连接”的蓝牙设备时返回 nil（不干预）。
- (NSString *)axs_resolvePolicy {
    NSDictionary *policies = [self axs_devicePolicies];
    if (policies.count == 0) {
        [self axs_log:@"未配置任何蓝牙设备（devicePolicies 为空），不干预。"];
        return nil;
    }

    // 0) 粘性连接状态匹配（最高优先级）：
    //    通话接通瞬间蓝牙 HFP 音频通道往往还在协商（1~3s），此时 AVAudioSession 没有蓝牙端口、
    //    BluetoothManager 批量查询在 SpringBoard 也可能返回空；但通话前耳机可能已通过 A2DP/事件
    //    处于连接状态。self.connectionState 由 BM 连接/断开事件与设备缓存维护，是跨 HFP 协商的
    //    粘性事实来源。这里对“已勾选且近期仍处于连接态”的设备直接采用其策略，避免接通初期漏判。
    NSString *stickyPolicy = [self axs_policyFromStickyConnectionState:policies];
    if (stickyPolicy.length) return stickyPolicy;

    // 1) 精确匹配：BluetoothManager.connectedDevices 的地址命中配置。
    NSString *matchedName = nil;
    NSString *policy = [AxsBtCallSpeakerBluetooth axs_policyForConnectedDevicesWithPolicies:policies
                                                                              matchedDevice:&matchedName];
    if (policy.length) {
        [self axs_log:[NSString stringWithFormat:@"MAC 精确命中已选蓝牙设备：%@ -> %@",
                      matchedName ?: @"?", policy]];
        return policy;
    }

    // 2) 名称匹配：BluetoothManager 在普通进程可能返回空（拿不到 MAC），
    //    但 AVAudioSession 能可靠给出当前蓝牙端口名（如 HUAWEI FreeBuds Pro 2）。
    //    用面板保存的 deviceNames，以及实时读取的系统蓝牙 plist 中的 Name/DefaultName 一起比对。
    NSString *nameMatched = nil;
    NSString *namePolicy = [self axs_policyByDeviceNameWithPolicies:policies
                                                             names:[self axs_deviceNames]
                                                      matchedName:&nameMatched];
    if (namePolicy.length) {
        [self axs_log:[NSString stringWithFormat:@"设备名命中已选蓝牙设备：%@ -> %@",
                      nameMatched ?: @"?", namePolicy]];
        return namePolicy;
    }

    // 3) 降级：仅在“当前蓝牙标识完全读不到”（BluetoothManager 空、音频会话端口名也为空）时才兜底。
    //    若能读到端口名，但与已配置设备的名称/地址均不匹配，说明当前连接的蓝牙并非配置的那台，
    //    不能套用其策略——历史多设备残留配置会误把免提/听筒套到另一台正在连接的蓝牙上。
    if ([self axs_isBluetoothConnectedViaAudioSession]) {
        NSArray<NSString *> *portNames = [self axs_currentBluetoothPortNames];
        if (portNames.count == 0 && policies.count == 1) {
            NSString *first = policies.allValues.firstObject;
            if ([first isKindOfClass:[NSString class]] && first.length) {
                [self axs_log:[NSString stringWithFormat:@"蓝牙标识不可读，仅配置一台，降级采用策略=%@", first]];
                return first;
            }
        } else {
            [self axs_log:[NSString stringWithFormat:@"当前蓝牙端口[%@]与已配置设备名称/地址均不匹配，保守不干预（已配置 %lu 台）。",
                          [portNames componentsJoinedByString:@", "], (unsigned long)policies.count]];
        }
    }

    [self axs_log:@"当前没有“已勾选”的蓝牙设备连接，保持系统默认路由，不干预。"];
    return nil;
}

/// 基于粘性连接状态（BM 事件 + 设备缓存）匹配已勾选设备的策略。
/// 只信任“近期有正向连接证据”的设备：connected=YES 且 lastPositiveAt 在 120s 内，
/// 或缓存/事件明确记录 connected=YES（无时间戳时也接受，由断开事件负责翻转为 NO）。
/// 多台同时连接时优先音频设备、其次最近连接；无法区分时取最近正向连接的一台。
- (NSString *)axs_policyFromStickyConnectionState:(NSDictionary<NSString *, NSString *> *)policies {
    [self axs_ensureConnectionStateLoaded];

    // 磁盘 connectedMap 兜底：SB 可能刚重启、内存状态尚未刷新，直接读最近一次落盘的粘性连接表。
    NSDictionary *diskMap = nil;
    @try {
        NSDictionary *root = [NSDictionary dictionaryWithContentsOfFile:axs_btcs_deviceCachePath()];
        id m = root[@"connectedMap"];
        if ([m isKindOfClass:[NSDictionary class]]) diskMap = m;
    } @catch (__unused NSException *e) {}

    if (self.connectionState.count == 0 && diskMap.count == 0) return nil;

    NSDate *now = [NSDate date];
    const NSTimeInterval kStickyWindow = 300.0; // 5 分钟内的正向连接证据都可信（耳机可能空闲无音频）。
    NSString *bestAddr = nil;
    NSString *bestPolicy = nil;
    NSDate *bestPositiveAt = nil;
    BOOL bestAudio = NO;

    for (NSString *addr in policies) {
        if (![addr isKindOfClass:[NSString class]] || addr.length == 0) continue;
        NSString *policy = policies[addr];
        if (![policy isKindOfClass:[NSString class]] || policy.length == 0) continue;

        NSDictionary *st = self.connectionState[addr];
        if (![st isKindOfClass:[NSDictionary class]]) st = diskMap[addr];
        if (![st isKindOfClass:[NSDictionary class]]) continue;
        if (![st[@"connected"] boolValue]) continue;

        NSDate *positiveAt = nil;
        id ts = st[@"lastPositiveAt"];
        if ([ts isKindOfClass:[NSDate class]]) positiveAt = ts;
        // 有时间戳则要求近期（300s）内仍有正向连接，避免拿到早已断开的陈旧缓存；
        // 无时间戳（旧版缓存/事件）时只要 connected=YES 也接受，由断开事件负责翻转。
        if (positiveAt && [now timeIntervalSinceDate:positiveAt] > kStickyWindow) continue;

        BOOL isAudio = NO;
        id audioFlag = st[@"audioConnected"];
        if ([audioFlag isKindOfClass:[NSNumber class]]) isAudio = [audioFlag boolValue];

        // 选择优先级：音频设备 > 非音频；同级取最近正向连接。
        BOOL better = NO;
        if (!bestAddr) {
            better = YES;
        } else if (isAudio != bestAudio) {
            better = isAudio;
        } else if (positiveAt && bestPositiveAt) {
            better = [positiveAt compare:bestPositiveAt] == NSOrderedDescending;
        }
        if (better) {
            bestAddr = addr;
            bestPolicy = policy;
            bestPositiveAt = positiveAt;
            bestAudio = isAudio;
        }
    }

    if (bestPolicy.length) {
        NSString *name = self.connectionState[bestAddr][@"name"];
        if (!name.length) name = diskMap[bestAddr][@"name"];
        [self axs_log:[NSString stringWithFormat:@"粘性连接状态命中已选蓝牙设备：%@(%@) -> %@",
                      name.length ? name : bestAddr, bestAddr,
                      [bestPolicy isEqualToString:kAxsPolicySpeaker] ? @"speaker" : @"earpiece"]];
        return bestPolicy;
    }
    return nil;
}

#pragma mark - 通话接通 / 结束

- (void)axs_handleCallConnectedWithSource:(NSString *)source {
    if (self.callActive) {
        [self axs_log:[NSString stringWithFormat:@"接通事件(%@)重复，忽略（本轮已处理）。", source]];
        return;
    }
    self.callActive = YES;
    self.targetPolicy = nil;
    self.lockedPolicy = nil;
    self.routeGuardCount = 0;
    [self axs_log:[NSString stringWithFormat:@"★ 通话接通（来源 %@），开始判断蓝牙设备与策略。", source]];

    // 接通瞬间先做一次粘性匹配：若通话前耳机已连接（A2DP/BM 事件），立即锁定策略，
    // 不必等待 HFP 音频端口建立。锁定后本轮通话不再因端口暂时消失而丢失目标。
    @try {
        NSString *early = [self axs_resolvePolicy];
        if (early.length) {
            self.lockedPolicy = early;
            self.targetPolicy = early;
            [self axs_log:[NSString stringWithFormat:@"接通瞬间锁定策略：%@（%@）",
                          [early isEqualToString:kAxsPolicySpeaker] ? @"免提(扬声器)" : @"听筒", source]];
        }
    } @catch (__unused NSException *e) {}

    // 接通后立即异步刷新一次设备缓存（BM 逐设备查询 + 音频端口），尽快把 HFP 建立后的
    // 实时连接状态写入 connectionState，供 0.05s 起的重试与守护补锁使用。
    dispatch_async(self.workQueue, ^{
        @try { [self axs_refreshDeviceCache]; } @catch (__unused NSException *e) {}
    });

    // 接通后前 ~9 秒是系统 HFP 路由协商/回拉窗口（微信视频通话的 HFP 建立可能更慢）：
    // 首次立即（0.05s），随后密集强制重试，每次都以 AVAudioSession 实际输出为准，
    // 尽快把实际路由切到目标，避免等守护数秒才生效。
    NSArray<NSNumber *> *delays = @[@(0.05), @(0.15), @(0.30), @(0.50), @(0.80),
                                   @(1.20), @(1.70), @(2.30), @(3.00), @(4.00),
                                   @(5.50), @(7.00), @(9.00)];
    for (NSNumber *d in delays) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(d.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self axs_applyPolicyWithReason:[NSString stringWithFormat:@"接通后 %.2fs", d.doubleValue]];
        });
    }
    [self axs_startRouteGuard];

    // 贴耳自动切听筒：通话接通后启用接近传感器（开关默认开）。
    [self axs_startProximityMonitoring];

    // 通话路由控制器通常在接通后才就绪，延迟打印一次完整路由表，便于真机确认 TU 通道。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @try {
            [self axs_log:[NSString stringWithFormat:@"TU 通话路由诊断：\n%@", [self.callRoute diagnosticDescription]]];
        } @catch (NSException *e) {
            [self axs_log:[NSString stringWithFormat:@"TU 诊断异常(已捕获): %@", e]];
        }
    });
}

- (void)axs_handleCallEndedWithSource:(NSString *)source {
    if (!self.callActive) return;
    [self axs_log:[NSString stringWithFormat:@"通话结束（来源 %@），恢复系统默认路由。", source]];
    self.callActive = NO;
    self.targetPolicy = nil;
    self.lockedPolicy = nil;
    self.wechatCallActive = NO;
    [self axs_stopRouteGuard];
    [self axs_stopProximityMonitoring];
    [self axs_restoreDefaultRoute];
}

/// 按当前配置解析策略并应用（接通快速重试序列与路由守护共用）。
- (void)axs_applyPolicyWithReason:(NSString *)reason {
    if (!self.callActive) return;
    if (![[AxsBtCallSpeakerConfig axs_btcallspeaker_shared] axs_btcallspeaker_isEnabled]) {
        [self axs_log:[NSString stringWithFormat:@"[%@] 总开关已关闭，跳过。", reason]];
        return;
    }
    if (![self axs_boolConfig:@"autoRoute" default:YES]) {
        [self axs_log:[NSString stringWithFormat:@"[%@] 自动切换已关闭，跳过。", reason]];
        return;
    }
    // 贴耳期间由接近传感器接管为听筒，快速重试序列不得把它覆盖回蓝牙策略；
    // 仅更新“拿开后要恢复的目标策略”，不立即切换。
    if (self.proximityMonitoring && self.proximityCovered) {
        // 已锁定策略时直接沿用，避免贴耳导致蓝牙端口消失、resolve 返回 nil 而丢失恢复目标。
        NSString *resolved = self.lockedPolicy.length ? self.lockedPolicy : [self axs_resolvePolicy];
        if (resolved.length) {
            self.targetPolicy = resolved;
            if (!self.lockedPolicy.length) self.lockedPolicy = resolved;
        }
        [self axs_log:[NSString stringWithFormat:@"[%@] 贴耳中，保持听筒；已记录拿开后恢复策略=%@。",
                      reason, resolved ?: @"<无>"]];
        return;
    }

    // 已锁定策略：本轮通话直接沿用，不再因 HFP 协商/端口暂时消失而重新解析或放弃。
    NSString *policy = self.lockedPolicy.length ? self.lockedPolicy : [self axs_resolvePolicy];
    if (!policy) {
        // 尚未锁定（接通初期蓝牙确实未连接）：不干预，等待后续重试或路由变化事件再次评估。
        return;
    }
    if (!self.lockedPolicy.length) {
        self.lockedPolicy = policy;
        [self axs_log:[NSString stringWithFormat:@"[%@] 锁定本轮策略：%@", reason,
                      [policy isEqualToString:kAxsPolicySpeaker] ? @"免提(扬声器)" : @"听筒"]];
    }
    self.targetPolicy = policy;
    [self axs_log:[NSString stringWithFormat:@"[%@] 应用策略：%@", reason,
                  [policy isEqualToString:kAxsPolicySpeaker] ? @"免提(扬声器)" : @"听筒"]];
    [self axs_ensureRouteForPolicy:policy reason:reason];
}

#pragma mark - 路由切换：扬声器 / 听筒

- (void)axs_configureSessionForSpeaker {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError *err = nil;
    [session setCategory:AVAudioSessionCategoryPlayAndRecord
                     mode:AVAudioSessionModeVoiceChat
                  options:AVAudioSessionCategoryOptionAllowBluetooth | AVAudioSessionCategoryOptionDefaultToSpeaker
                    error:&err];
    if (err) [self axs_log:[NSString stringWithFormat:@"[扬声器] setCategory 失败: %@", err]];
    [session setActive:YES error:nil];
}

- (void)axs_configureSessionForEarpiece {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError *err = nil;
    // 关键：options 不含 AllowBluetooth，系统不会把蓝牙作为通话输出，默认落到内置听筒。
    [session setCategory:AVAudioSessionCategoryPlayAndRecord
                     mode:AVAudioSessionModeVoiceChat
                  options:0
                    error:&err];
    if (err) [self axs_log:[NSString stringWithFormat:@"[听筒] setCategory 失败: %@", err]];
    [session setActive:YES error:nil];
}

/// 按目标策略确保“实际音频输出”切换到位（接通快速重试序列与路由守护共用）。
/// 关键：成功判据是 AVAudioSession.currentRoute 的真实输出端口，而不是 TU pickedRoute——
/// 真机日志显示通话建立初期 TU 已 picked=扬声器，但底层输出仍停在 BluetoothHFP，
/// 系统会在 HFP 协商窗口反复把路由拉回蓝牙；因此只要实际输出未到位，就强制再 pickRoute，
/// 直到 AVAudioSession 报告目标端口。
- (void)axs_ensureRouteForPolicy:(NSString *)policy reason:(NSString *)reason {
    if (!self.callActive || policy.length == 0) return;

    // 微信进程：TUCallCenter 蜂窝通道不可用，走进程内 AVAudioSession 强制路由（见专用方法）。
    if ([self axs_isWeChatProcess]) {
        [self axs_ensureWeChatRouteForPolicy:policy reason:reason];
        return;
    }

    BOOL wantSpeaker = [policy isEqualToString:kAxsPolicySpeaker];
    NSString *tag = wantSpeaker ? @"扬声器" : @"听筒";

    // 1) 实际输出已到位则直接返回，不做 session 重配 / pick，避免到位后重复扰动（AVAudioSession 是最终事实来源）。
    BOOL avOk = wantSpeaker ? [self axs_isSpeakerOutputActive] : [self axs_isReceiverOutputActive];
    if (avOk) return;

    // 2) 未到位：先把本进程音频会话配置到通话模式（辅助系统进入 VoiceChat 路由上下文）。
    if (wantSpeaker) [self axs_configureSessionForSpeaker];
    else [self axs_configureSessionForEarpiece];

    // 3) 实际未到位：强制 TU pickRoute（绕过“TU 已 picked 就跳过”的短路），对抗系统回拉。
    if ([self.callRoute tuAvailable] && [self.callRoute routeControllerReady]) {
        NSString *tuMessage = nil;
        if (wantSpeaker) [self.callRoute forcePickSpeakerWithMessage:&tuMessage];
        else [self.callRoute forcePickReceiverWithMessage:&tuMessage];
        if (tuMessage.length) [self axs_log:[NSString stringWithFormat:@"[%@] %@", tag, tuMessage]];
        self.lastOverrideAt = [NSDate date];
    } else if (![self.callRoute tuAvailable]) {
        // TU 类在该进程完全不可用（极端注入进程）：回退进程内 override + UI 按钮兜底。
        [self axs_log:[NSString stringWithFormat:@"[%@] TUCallCenter 不可用，回退 AVAudioSession override + UI 兜底。", tag]];
        if (wantSpeaker) {
            [self axs_forceSpeakerViaAVSession];
            [self axs_forceSpeakerViaUIButton];
        } else {
            [self axs_forceEarpieceViaAVSession];
            [self axs_forceEarpieceViaUIButton];
        }
        self.lastOverrideAt = [NSDate date];
    } else {
        // TU 可用但 routeController 尚未就绪：不刷 UI，交给后续快速重试 / 守护在就绪后 pick。
        [self axs_log:[NSString stringWithFormat:@"[%@] routeController 尚未就绪，等待下一次重试。", tag]];
    }

    // 4) 0.35s 后仅做诊断记录（不做短路决策），便于从日志核对 TU 状态与实际输出是否一致。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @try {
            BOOL tuPicked = wantSpeaker ? [self.callRoute isSpeakerPicked] : [self.callRoute isReceiverPicked];
            BOOL avNow = wantSpeaker ? [self axs_isSpeakerOutputActive] : [self axs_isReceiverOutputActive];
            [self axs_log:[NSString stringWithFormat:@"[%@] 验证(%@) TU picked=%d AVAudioSession目标=%d",
                          tag, reason, tuPicked, avNow]];
        } @catch (__unused NSException *e) {}
    });
}

/// 旧的进程内 AVAudioSession override（仅在 TU 通道不可用时兜底；SpringBoard 对通话路由通常无效）。
- (void)axs_forceSpeakerViaAVSession {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError *err = nil;
    [session overrideOutputAudioPort:AVAudioSessionPortOverrideSpeaker error:&err];
    if (err) [self axs_log:[NSString stringWithFormat:@"[扬声器] override 失败: %@", err]];
    else [self axs_log:@"[扬声器] overrideOutputAudioPort(Speaker) 调用成功（进程内，可能不影响通话路由）。"];
}

- (void)axs_forceEarpieceViaAVSession {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError *err = nil;
    [session overrideOutputAudioPort:AVAudioSessionPortOverrideNone error:&err];
    if (err) [self axs_log:[NSString stringWithFormat:@"[听筒] overrideNone 失败: %@", err]];
    else [self axs_log:@"[听筒] overrideOutputAudioPort(None) 调用成功（进程内，可能不影响通话路由）。"];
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

#pragma mark - 路由守护（按目标策略，有限次）

- (void)axs_startRouteGuard {
    [self axs_stopRouteGuard];
    self.routeGuardTimer = [NSTimer scheduledTimerWithTimeInterval:0.6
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

/// 守护实际应保持的策略：贴耳时强制听筒，拿开后回到本轮锁定/目标策略。
- (NSString *)axs_effectiveGuardPolicy {
    if (self.proximityMonitoring && self.proximityCovered) return kAxsPolicyEarpiece;
    // 优先用锁定策略（粘性），避免贴耳/端口抖动期间 targetPolicy 被临时置空。
    if (self.lockedPolicy.length) return self.lockedPolicy;
    return self.targetPolicy;
}

- (void)axs_routeGuardTick {
    @try {
    if (!self.callActive) { [self axs_stopRouteGuard]; return; }

    // 尚未锁定策略：每次守护都尝试补解析（覆盖 HFP 慢建立、BM 事件晚到），命中即锁定。
    if (!self.lockedPolicy.length) {
        NSString *resolved = [self axs_resolvePolicy];
        if (resolved.length) {
            self.lockedPolicy = resolved;
            self.targetPolicy = resolved;
            [self axs_log:[NSString stringWithFormat:@"守护补锁策略：%@",
                          [resolved isEqualToString:kAxsPolicySpeaker] ? @"免提(扬声器)" : @"听筒"]];
        } else {
            return; // 仍无已勾选设备，不干预，继续等下一次 tick / 路由变化。
        }
    }

    NSString *guardPolicy = [self axs_effectiveGuardPolicy];
    if (!guardPolicy.length) return;

    // 守护只在“实际纠正”时计数；通话稳定后 satisfied=YES 直接返回，不会耗尽上限。
    // 上限放宽到 120 次（0.6s/tick，约 72s 内的反复拉回都能对抗），覆盖微信视频通话 HFP 反复回拉。
    if (self.routeGuardCount >= 120) {
        [self axs_stopRouteGuard];
        [self axs_log:@"路由守护达到纠正上限 120 次，停止（避免反复切换）。"];
        return;
    }
    // 与快速重试序列共享最小间隔，避免同一时刻叠加 pick。
    if (self.lastOverrideAt && [[NSDate date] timeIntervalSinceDate:self.lastOverrideAt] < 0.35) return;

    BOOL wantSpeaker = [guardPolicy isEqualToString:kAxsPolicySpeaker];
    // 以 AVAudioSession 实际输出为唯一判据（TU pickedRoute 在通话建立初期可能与实际不一致）。
    BOOL satisfied = wantSpeaker ? [self axs_isSpeakerOutputActive] : [self axs_isReceiverOutputActive];
    if (satisfied) return;

    // 贴耳切听筒时不受“蓝牙是否连接”限制（用户主动贴耳，必须落到听筒）。
    BOOL proximityOverride = (self.proximityMonitoring && self.proximityCovered);
    // 已锁定策略时，即使此刻实时蓝牙端口检测为 NO（HFP 协商/贴耳会让端口短暂消失），
    // 也继续守护到目标路由——策略基于通话前的粘性连接状态锁定，不能因瞬时端口消失而放弃。
    BOOL locked = self.lockedPolicy.length > 0;
    BOOL bt = [self axs_isBluetoothConnectedViaAudioSession] ||
              [AxsBtCallSpeakerBluetooth axs_connectedDevices].count > 0;
    if (!proximityOverride && !locked && !bt) return;

    self.routeGuardCount++;
    BOOL tuPicked = wantSpeaker ? [self.callRoute isSpeakerPicked] : [self.callRoute isReceiverPicked];
    [self axs_log:[NSString stringWithFormat:@"守护：实际输出偏离目标(%@%@)（第 %ld 次，TU picked=%d），强制重新 pick。",
                  guardPolicy, proximityOverride ? @"/贴耳" : @"", (long)self.routeGuardCount, tuPicked]];
    [self axs_ensureRouteForPolicy:guardPolicy reason:@"守护"];
    } @catch (NSException *e) {
        [self axs_log:[NSString stringWithFormat:@"路由守护异常(已捕获): %@", e]];
    }
}

#pragma mark - 贴耳自动切听筒（接近传感器）

- (void)axs_startProximityMonitoring {
    if (![self axs_boolConfig:@"proximityToEarpiece" default:YES]) {
        [self axs_log:@"贴耳功能已关闭（proximityToEarpiece=0），不启用传感器。"];
        return;
    }
    if (self.proximityMonitoring) return;
    @try {
        UIDevice *device = [UIDevice currentDevice];
        device.proximityMonitoringEnabled = YES;
        // 部分进程/设备上设置后 isProximityMonitoringEnabled 仍为 NO（传感器不可用），记录但不报错。
        if (!device.isProximityMonitoringEnabled) {
            [self axs_log:@"贴耳：接近传感器在本进程不可用（isProximityMonitoringEnabled=NO），跳过。"];
            return;
        }
        self.proximityMonitoring = YES;
        if (!self.proximityObserverInstalled) {
            [[NSNotificationCenter defaultCenter] addObserver:self
                                                     selector:@selector(axs_onProximityStateChanged:)
                                                         name:UIDeviceProximityStateDidChangeNotification
                                                       object:nil];
            self.proximityObserverInstalled = YES;
        }
        [self axs_log:[NSString stringWithFormat:@"贴耳监控已启动，当前 proximityState=%d", device.proximityState]];
    } @catch (NSException *e) {
        [self axs_log:[NSString stringWithFormat:@"贴耳监控启动异常(已捕获): %@", e]];
    }
}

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
}

- (void)axs_onProximityStateChanged:(NSNotification *)note {
    BOOL covered = NO;
    @try {
        covered = [UIDevice currentDevice].proximityState;
    } @catch (__unused NSException *e) {}
    self.proximityCovered = covered;
    [self axs_log:[NSString stringWithFormat:@"贴耳状态变化：%@", covered ? @"贴耳 → 强制听筒" : @"拿开 → 恢复所选策略"]];
    if (!self.callActive) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (covered) {
            // 贴耳：无论蓝牙策略是免提还是听筒，都强制落到内置听筒。
            [self axs_ensureRouteForPolicy:kAxsPolicyEarpiece reason:@"贴耳"];
        } else {
            // 拿开：恢复本轮锁定/目标策略（speaker 则回免提，earpiece 则保持听筒）。
            // 优先 lockedPolicy（粘性），其次 targetPolicy，最后才重新解析（此时蓝牙可能尚未恢复）。
            NSString *policy = self.lockedPolicy.length ? self.lockedPolicy
                              : (self.targetPolicy.length ? self.targetPolicy : [self axs_resolvePolicy]);
            if (policy.length) {
                if (!self.lockedPolicy.length) self.lockedPolicy = policy;
                [self axs_ensureRouteForPolicy:policy reason:@"拿开恢复"];
            } else {
                [self axs_log:@"拿开恢复：暂无锁定策略且未匹配到蓝牙设备，保持系统默认。"];
            }
        }
    });
}

#pragma mark - 微信通话支持（进程内 AVAudioSession 路由 + 通话检测）

- (void)axs_startWeChatMonitor {
    [self axs_stopWeChatMonitor];
    __weak typeof(self) weakSelf = self;
    self.wechatMonitorTimer = [NSTimer scheduledTimerWithTimeInterval:1.2
                                                               repeats:YES
                                                                 block:^(NSTimer *t) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf axs_weChatMonitorTick];
    }];
    [[NSRunLoop mainRunLoop] addTimer:self.wechatMonitorTimer forMode:NSRunLoopCommonModes];
    [self axs_log:@"微信通话监控已启动（1.2s 轮询 CXCall + 音频会话模式）。"];
}

- (void)axs_stopWeChatMonitor {
    [self.wechatMonitorTimer invalidate];
    self.wechatMonitorTimer = nil;
}

- (void)axs_weChatMonitorTick {
    if (![self axs_boolConfig:@"wechatSupport" default:YES]) return;
    BOOL inCall = [self axs_weChatCallActive];
    if (inCall && !self.callActive) {
        self.wechatCallActive = YES;
        [self axs_log:@"★ 检测到微信通话（CXCall/VoiceChat），开始判断蓝牙策略。"];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self axs_handleCallConnectedWithSource:@"WeChat检测"];
        });
    } else if (!inCall && self.callActive && self.wechatCallActive) {
        self.wechatCallActive = NO;
        dispatch_async(dispatch_get_main_queue(), ^{
            [self axs_handleCallEndedWithSource:@"WeChat检测结束"];
        });
    }
}

/// 微信通话判定：CallKit CXCall 有 connected 且未结束，或音频会话处于 VoiceChat 通话模式。
- (BOOL)axs_weChatCallActive {
    @try {
        // 1) CallKit 通话（微信若走 CallKit 会出现在这里）。
        NSArray<CXCall *> *calls = self.callObserver.calls;
        for (CXCall *c in calls) {
            if ([c isKindOfClass:[CXCall class]] && c.hasConnected && !c.hasEnded) return YES;
        }
        // 2) 音频会话进入 PlayAndRecord + VoiceChat（微信 VoIP 通话的典型模式）。
        AVAudioSession *s = [AVAudioSession sharedInstance];
        if ([s.category isEqualToString:AVAudioSessionCategoryPlayAndRecord] &&
            [s.mode isEqualToString:AVAudioSessionModeVoiceChat]) {
            return YES;
        }
    } @catch (__unused NSException *e) {}
    return NO;
}

/// 微信进程内路由切换：TU 不可用，用 AVAudioSession 类别 + overrideOutputAudioPort 强制。
- (void)axs_ensureWeChatRouteForPolicy:(NSString *)policy reason:(NSString *)reason {
    if (!self.callActive || policy.length == 0) return;
    BOOL wantSpeaker = [policy isEqualToString:kAxsPolicySpeaker];
    NSString *tag = wantSpeaker ? @"微信扬声器" : @"微信听筒";

    BOOL avOk = wantSpeaker ? [self axs_isSpeakerOutputActive] : [self axs_isReceiverOutputActive];
    if (avOk) return;

    if (wantSpeaker) {
        [self axs_configureSessionForSpeaker];
        [self axs_forceSpeakerViaAVSession];
    } else {
        [self axs_configureSessionForEarpiece];
        [self axs_forceEarpieceViaAVSession];
    }
    self.lastOverrideAt = [NSDate date];
    [self axs_log:[NSString stringWithFormat:@"[%@] 已发起进程内路由切换（%@）", tag, reason]];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @try {
            BOOL avNow = wantSpeaker ? [self axs_isSpeakerOutputActive] : [self axs_isReceiverOutputActive];
            [self axs_log:[NSString stringWithFormat:@"[%@] 验证(%@) AVAudioSession目标=%d 当前路由=%@",
                          tag, reason, avNow, [self axs_routeDescription]]];
        } @catch (__unused NSException *e) {}
    });
}

/// 微信进程诊断：版本、音频会话、微信 VoIP 私有类是否存在（供真机回传定位）。
- (void)axs_logWeChatDiagnostics {
    if (self.wechatDiagnosticsLogged) return;
    self.wechatDiagnosticsLogged = YES;
    @try {
        NSString *wxVersion = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"?";
        NSString *wxBuild = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"?";
        [self axs_log:[NSString stringWithFormat:@"微信版本=%@(%@)", wxVersion, wxBuild]];

        AVAudioSession *s = [AVAudioSession sharedInstance];
        [self axs_log:[NSString stringWithFormat:@"微信音频会话 category=%@ mode=%@ route=%@",
                      s.category ?: @"<nil>", s.mode ?: @"<nil>", [self axs_routeDescription]]];

        NSArray<NSString *> *probeClasses = @[@"VoipCXMgr", @"VoipUIManager", @"VoipCXCall",
                                              @"WCAudioSession", @"WCAudioSessionMgr", @"MMVoIPCall"];
        NSMutableArray<NSString *> *present = [NSMutableArray array];
        for (NSString *name in probeClasses) {
            if (NSClassFromString(name)) [present addObject:name];
        }
        [self axs_log:[NSString stringWithFormat:@"微信 VoIP 私有类探测：存在=[%@]（缺失属正常，仅作版本参考）",
                      present.count ? [present componentsJoinedByString:@", "] : @"无"]];
    } @catch (NSException *e) {
        [self axs_log:[NSString stringWithFormat:@"微信诊断异常(已捕获): %@", e]];
    }
}

#pragma mark - UI 按钮兜底（运行时动态查找，不写死 iOS17 类名）

- (NSArray<UIWindow *> *)axs_allWindows {
    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
    @try {
        if (@available(iOS 13.0, *)) {
            for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                if (![scene isKindOfClass:[UIWindowScene class]]) continue;
                for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                    [windows addObject:w];
                }
            }
        }
        if (windows.count == 0) {
            UIWindow *k = [UIApplication sharedApplication].keyWindow;
            if (k) [windows addObject:k];
        }
    } @catch (__unused NSException *e) {}
    return windows;
}

- (void)axs_forceSpeakerViaUIButton {
    @try {
        NSMutableArray<UIControl *> *candidates = [NSMutableArray array];
        for (UIWindow *w in [self axs_allWindows]) {
            [self axs_collectSpeakerButtonsInView:w candidates:candidates];
        }
        [self axs_log:[NSString stringWithFormat:@"UI 兜底(扬声器)：找到 %lu 个候选音频按钮。",
                      (unsigned long)candidates.count]];
        for (UIControl *btn in candidates) {
            @try {
                NSString *label = [self axs_buttonIdentity:btn];
                [self axs_log:[NSString stringWithFormat:@"  候选 %@ selected=%d enabled=%d",
                              label, btn.selected, btn.enabled]];
                if (!btn.selected && btn.enabled) {
                    [btn sendActionsForControlEvents:UIControlEventTouchUpInside];
                    [self axs_log:[NSString stringWithFormat:@"  → 点击开启扬声器：%@", label]];
                }
            } @catch (__unused NSException *e) {}
        }
    } @catch (NSException *e) {
        [self axs_log:[NSString stringWithFormat:@"UI 兜底(扬声器)异常: %@", e]];
    }
}

- (void)axs_forceEarpieceViaUIButton {
    @try {
        NSMutableArray<UIControl *> *candidates = [NSMutableArray array];
        for (UIWindow *w in [self axs_allWindows]) {
            [self axs_collectSpeakerButtonsInView:w candidates:candidates];
        }
        [self axs_log:[NSString stringWithFormat:@"UI 兜底(听筒)：找到 %lu 个候选音频按钮。",
                      (unsigned long)candidates.count]];
        BOOL clicked = NO;
        for (UIControl *btn in candidates) {
            @try {
                NSString *label = [self axs_buttonIdentity:btn];
                [self axs_log:[NSString stringWithFormat:@"  候选 %@ selected=%d enabled=%d",
                              label, btn.selected, btn.enabled]];
                // 扬声器按钮处于选中（开启）状态时，再点一次即关闭，回到听筒。
                if (btn.selected && btn.enabled && [self axs_isSpeakerLikeIdentity:label]) {
                    [btn sendActionsForControlEvents:UIControlEventTouchUpInside];
                    [self axs_log:[NSString stringWithFormat:@"  → 点击关闭扬声器以回到听筒：%@", label]];
                    clicked = YES;
                }
            } @catch (__unused NSException *e) {}
        }
        if (!clicked) {
            // 没有明确的扬声器开关按钮时，尝试点开系统“音频路由”选择器，再选听筒。
            [self axs_openRoutePickerAndChooseReceiver];
        }
    } @catch (NSException *e) {
        [self axs_log:[NSString stringWithFormat:@"UI 兜底(听筒)异常: %@", e]];
    }
}

/// 找到 AudioRoutePickerView（系统音频路由选择器）并点击，随后在弹出的面板里选“听筒/iPhone”。
- (void)axs_openRoutePickerAndChooseReceiver {
    @try {
        UIControl *picker = nil;
        for (UIWindow *w in [self axs_allWindows]) {
            picker = [self axs_findRoutePickerInView:w];
            if (picker) break;
        }
        if (!picker) {
            [self axs_log:@"UI 兜底(听筒)：未找到音频路由选择器。"];
            return;
        }
        [picker sendActionsForControlEvents:UIControlEventTouchUpInside];
        [self axs_log:@"UI 兜底(听筒)：已点开音频路由选择器，等待弹出后选择听筒。"];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self axs_chooseReceiverInPresentedSheet];
        });
    } @catch (NSException *e) {
        [self axs_log:[NSString stringWithFormat:@"路由选择器异常: %@", e]];
    }
}

- (UIControl *)axs_findRoutePickerInView:(UIView *)view {
    if (!view) return nil;
    @try {
        NSString *cls = NSStringFromClass([view class]);
        if ([cls containsString:@"RoutePicker"] || [cls containsString:@"AudioRoute"]) {
            if ([view isKindOfClass:[UIControl class]]) return (UIControl *)view;
        }
        for (UIView *sub in view.subviews) {
            UIControl *found = [self axs_findRoutePickerInView:sub];
            if (found) return found;
        }
    } @catch (__unused NSException *e) {}
    return nil;
}

- (void)axs_chooseReceiverInPresentedSheet {
    @try {
        for (UIWindow *w in [self axs_allWindows]) {
            [self axs_collectReceiverButtonsInView:w candidates:[NSMutableArray array]];
        }
        NSMutableArray<UIControl *> *receivers = [NSMutableArray array];
        for (UIWindow *w in [self axs_allWindows]) {
            [self axs_collectReceiverButtonsInView:w candidates:receivers];
        }
        [self axs_log:[NSString stringWithFormat:@"路由面板中找到 %lu 个听筒候选。", (unsigned long)receivers.count]];
        for (UIControl *btn in receivers) {
            if (btn.enabled) {
                [btn sendActionsForControlEvents:UIControlEventTouchUpInside];
                [self axs_log:[NSString stringWithFormat:@"  → 已选择听筒：%@", [self axs_buttonIdentity:btn]]];
                break;
            }
        }
    } @catch (NSException *e) {
        [self axs_log:[NSString stringWithFormat:@"选择听筒异常: %@", e]];
    }
}

- (void)axs_collectReceiverButtonsInView:(UIView *)view candidates:(NSMutableArray<UIControl *> *)out {
    if (!view || out.count > 80) return;
    @try {
        if ([view isKindOfClass:[UIControl class]]) {
            UIControl *c = (UIControl *)view;
            NSString *identity = [self axs_buttonIdentity:c];
            NSString *s = identity.lowercaseString;
            if ([s containsString:@"receiver"] || [s containsString:@"听筒"] ||
                [s containsString:@"iphone"] || [s containsString:@"earpiece"] ||
                [s containsString:@"内置"]) {
                [out addObject:c];
            }
        }
        for (UIView *sub in view.subviews) {
            [self axs_collectReceiverButtonsInView:sub candidates:out];
        }
    } @catch (__unused NSException *e) {}
}

- (void)axs_collectSpeakerButtonsInView:(UIView *)view candidates:(NSMutableArray<UIControl *> *)out {
    if (!view || out.count > 60) return;
    @try {
        if ([view isKindOfClass:[UIControl class]]) {
            UIControl *c = (UIControl *)view;
            NSString *identity = [self axs_buttonIdentity:c];
            if ([self axs_isSpeakerLikeIdentity:identity]) [out addObject:c];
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
    if ([s containsString:@"speaker"] || [s containsString:@"扬声器"] ||
        [s containsString:@"免提"] || [s containsString:@"audio route"] ||
        [s containsString:@"audioroute"] || [s containsString:@"speakers"]) {
        return YES;
    }
    return NO;
}

@end
