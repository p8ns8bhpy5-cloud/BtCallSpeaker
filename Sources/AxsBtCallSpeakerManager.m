#import "AxsBtCallSpeakerManager.h"
#import "AxsBtCallSpeakerConfig.h"
#import "AxsBtCallSpeakerPreferences.h"
#import "AxsBtCallSpeakerBluetooth.h"
#import "AxsBtCallSpeakerDeviceStore.h"

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CallKit/CallKit.h>
#import <CoreMotion/CoreMotion.h>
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

// 策略取值
static NSString *const kAxsPolicySpeaker = @"speaker";
static NSString *const kAxsPolicyEarpiece = @"earpiece";

@interface AxsBtCallSpeakerManager () <CXCallObserverDelegate>
@property (nonatomic, strong) NSFileHandle *logHandle;
@property (nonatomic, strong) NSLock *logLock;
@property (nonatomic, copy) NSString *logPath;
@property (nonatomic, strong) dispatch_queue_t workQueue;
@property (nonatomic, strong) CXCallObserver *callObserver;
@property (nonatomic, strong) CMMotionManager *motionManager;

@property (nonatomic, assign) BOOL started;
@property (nonatomic, assign) BOOL callActive;
@property (nonatomic, copy) NSString *targetPolicy;   // 本轮通话目标策略 speaker/earpiece
@property (nonatomic, assign) NSInteger routeGuardCount;
@property (nonatomic, strong) NSTimer *routeGuardTimer;
@property (nonatomic, strong) NSDate *lastOverrideAt;
@property (nonatomic, strong) NSDate *lastShakeAt;
@property (atomic, strong) NSDate *lastBluetoothSeenAt;
@property (nonatomic, strong) NSDate *lastCacheRefreshAt;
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

- (void)axs_bootstrap {
    // 1) ctor 阶段只做安全的文件日志与进程信息记录，确保能判断 dylib 是否注入。
    [self axs_openLog];
    [self axs_log:@"================ 蓝牙通话免提 启动 ================"];
    [self axs_log:[NSString stringWithFormat:@"日志文件路径=%@", self.logPath ?: @"<所有候选路径均不可写>"]];
    [self axs_log:[NSString stringWithFormat:@"进程=%@ PID=%d 可执行=%s",
                  [NSProcessInfo processInfo].processName ?: @"?",
                  [NSProcessInfo processInfo].processIdentifier,
                  _dyld_get_image_name(0) ?: "?"]];
    [self axs_log:[NSString stringWithFormat:@"iOS=%@ 设备=%@ 沙盒Home=%@",
                  [UIDevice currentDevice].systemVersion ?: @"?",
                  [self axs_machineName], NSHomeDirectory()]];
    [self axs_log:[NSString stringWithFormat:@"BluetoothManager 可用=%d", [AxsBtCallSpeakerBluetooth axs_isAvailable]]];

    // 2) 重活（配置读取、CallKit、CoreMotion、通知）延迟到主 runloop 就绪后，避免 ctor 过早初始化。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self axs_install];
    });
}

- (void)axs_install {
    BOOL enabled = [[AxsBtCallSpeakerConfig axs_btcallspeaker_shared] axs_btcallspeaker_isEnabled];
    BOOL autoRoute = [self axs_boolConfig:@"autoRoute" default:YES];
    BOOL shake = [self axs_boolConfig:@"shakeToToggle" default:NO];
    [self axs_log:[NSString stringWithFormat:@"配置 enabled=%d autoRoute=%d shakeToToggle=%d",
                  enabled, autoRoute, shake]];

    if (!enabled) {
        [self axs_log:@"总开关关闭，仅写诊断日志，不安装监听。"];
        return;
    }

    [self axs_installNotifications];
    [self axs_installCallObserver];
    [self axs_updateMotion];

    dispatch_async(self.workQueue, ^{
        [self axs_logRoute:@"启动时路由"];
        [self axs_logBluetoothDevices:@"启动时蓝牙"];
        // 常驻进程读取系统蓝牙历史并写缓存，供设置面板在读不到系统组容器时兜底。
        [self axs_refreshDeviceCache];
    });
    [self axs_log:@"监听已安装：TUCallCenter 通知 + CXCallObserver + AVAudioSession 路由 + CoreMotion。"];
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
    // 这里据此实时同步摇一摇开关，用户在面板切换后无需重启电话 App。
    [nc addObserver:self selector:@selector(axs_onPreferencesChanged:)
               name:AxsBtCallSpeakerPreferencesChanged object:nil];
}

- (void)axs_onPreferencesChanged:(NSNotification *)note {
    [self axs_log:@"收到偏好变更通知，同步摇一摇检测状态。"];
    [self axs_updateMotion];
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
        // 蓝牙连接/断开时刷新一次设备缓存（3 秒节流），让面板能读到最新连接状态。
        if ([self axs_isBluetoothConnectedViaAudioSession]) {
            NSDate *now = [NSDate date];
            if (!self.lastCacheRefreshAt || [now timeIntervalSinceDate:self.lastCacheRefreshAt] > 3.0) {
                self.lastCacheRefreshAt = now;
                [self axs_refreshDeviceCache];
            }
        }
    });
    if (self.callActive && self.targetPolicy.length) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self axs_routeGuardTick];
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
- (void)axs_refreshDeviceCache {
    @try {
        NSMutableArray<NSDictionary *> *devices = [NSMutableArray array];
        NSMutableSet<NSString *> *seen = [NSMutableSet set];

        void (^addBTDevice)(AxsBtCallSpeakerBluetoothDevice *) = ^(AxsBtCallSpeakerBluetoothDevice *d) {
            if (!d.address.length || [seen containsObject:d.address]) return;
            [seen addObject:d.address];
            NSMutableDictionary *item = [NSMutableDictionary dictionary];
            item[kAxsBtcsDeviceAddress] = d.address;
            item[kAxsBtcsDeviceName] = d.name ?: @"";
            item[kAxsBtcsDevicePaired] = @(d.paired);
            item[kAxsBtcsDeviceConnected] = @(d.connected);
            item[kAxsBtcsDeviceSource] = @"BluetoothManager";
            [devices addObject:item];
        };
        for (AxsBtCallSpeakerBluetoothDevice *d in [AxsBtCallSpeakerBluetooth axs_pairedDevices]) addBTDevice(d);
        for (AxsBtCallSpeakerBluetoothDevice *d in [AxsBtCallSpeakerBluetooth axs_connectedDevices]) addBTDevice(d);

        for (NSDictionary *d in axs_btcs_storedBluetoothDevices()) {
            NSString *addr = d[kAxsBtcsDeviceAddress];
            if (![addr isKindOfClass:[NSString class]] || addr.length == 0 || [seen containsObject:addr]) continue;
            [seen addObject:addr];
            [devices addObject:d];
        }

        NSError *error = nil;
        BOOL ok = axs_btcs_writeDeviceCache(devices, &error);
        [self axs_log:[NSString stringWithFormat:@"设备缓存已刷新：%lu 台，写入=%d%@",
                       (unsigned long)devices.count, ok,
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

    // 3) 降级：私有蓝牙栈与名称都无法匹配，但音频会话显示有蓝牙。
    //    仅当用户只配置了一台设备时才采用其策略（此时连的蓝牙大概率就是它）；
    //    配置了多台时无法区分具体是哪一台，保守不干预，避免把本该听筒的切到免提（反之亦然）。
    if ([self axs_isBluetoothConnectedViaAudioSession]) {
        if (policies.count == 1) {
            NSString *first = policies.allValues.firstObject;
            if ([first isKindOfClass:[NSString class]] && first.length) {
                [self axs_log:[NSString stringWithFormat:@"BluetoothManager 未精确匹配，音频会话检测到蓝牙，仅配置一台，降级采用策略=%@", first]];
                return first;
            }
        } else {
            [self axs_log:[NSString stringWithFormat:@"BluetoothManager 未精确匹配，音频会话虽有蓝牙，但已配置 %lu 台设备无法区分，保守不干预。",
                          (unsigned long)policies.count]];
        }
    }

    [self axs_log:@"当前没有“已勾选”的蓝牙设备连接，保持系统默认路由，不干预。"];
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
    self.routeGuardCount = 0;
    [self axs_log:[NSString stringWithFormat:@"★ 通话接通（来源 %@），开始判断蓝牙设备与策略。", source]];

    // 先解析一次策略并记录；随后在多个时间点重试，覆盖蓝牙 HFP 路由建立时序。
    NSArray<NSNumber *> *delays = @[@(0.25), @(0.7), @(1.4), @(2.4), @(3.6)];
    for (NSNumber *d in delays) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(d.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self axs_applyPolicyWithReason:[NSString stringWithFormat:@"接通后 %.2fs", d.doubleValue]];
        });
    }
    [self axs_startRouteGuard];
}

- (void)axs_handleCallEndedWithSource:(NSString *)source {
    if (!self.callActive) return;
    [self axs_log:[NSString stringWithFormat:@"通话结束（来源 %@），恢复系统默认路由。", source]];
    self.callActive = NO;
    self.targetPolicy = nil;
    [self axs_stopRouteGuard];
    [self axs_restoreDefaultRoute];
}

/// 按当前配置解析策略并应用（自动接通与摇一摇共用）。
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
    NSString *policy = [self axs_resolvePolicy];
    if (!policy) return;
    self.targetPolicy = policy;
    [self axs_log:[NSString stringWithFormat:@"[%@] 应用策略：%@", reason,
                  [policy isEqualToString:kAxsPolicySpeaker] ? @"免提(扬声器)" : @"听筒"]];
    if ([policy isEqualToString:kAxsPolicySpeaker]) {
        [self axs_forceSpeaker];
    } else {
        [self axs_forceEarpiece];
    }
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

- (void)axs_forceSpeaker {
    [self axs_configureSessionForSpeaker];
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError *err = nil;
    BOOL ok = [session overrideOutputAudioPort:AVAudioSessionPortOverrideSpeaker error:&err];
    if (err) [self axs_log:[NSString stringWithFormat:@"[扬声器] override 失败: %@", err]];
    else [self axs_log:@"[扬声器] overrideOutputAudioPort(Speaker) 调用成功。"];
    self.lastOverrideAt = [NSDate date];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self axs_logRoute:@"[扬声器] override 后验证"];
        if (![self axs_isSpeakerOutputActive]) {
            [self axs_log:@"[扬声器] 公开 API 未生效，启用 UI 按钮兜底。"];
            [self axs_forceSpeakerViaUIButton];
        }
    });
}

- (void)axs_forceEarpiece {
    [self axs_configureSessionForEarpiece];
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError *err = nil;
    // None = 清除扬声器覆盖，回到 category 默认路由（options 不含蓝牙 => 听筒）。
    BOOL ok = [session overrideOutputAudioPort:AVAudioSessionPortOverrideNone error:&err];
    if (err) [self axs_log:[NSString stringWithFormat:@"[听筒] overrideNone 失败: %@", err]];
    else [self axs_log:@"[听筒] overrideOutputAudioPort(None) 调用成功。"];
    self.lastOverrideAt = [NSDate date];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self axs_logRoute:@"[听筒] override 后验证"];
        if (![self axs_isReceiverOutputActive]) {
            [self axs_log:@"[听筒] 公开 API 未落到听筒，启用 UI 兜底（关闭扬声器/选听筒）。"];
            [self axs_forceEarpieceViaUIButton];
        }
    });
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
    if (!self.callActive || !self.targetPolicy.length) { [self axs_stopRouteGuard]; return; }
    if (self.routeGuardCount >= 10) {
        [self axs_stopRouteGuard];
        [self axs_log:@"路由守护达到上限 10 次，停止（避免反复切换）。"];
        return;
    }
    if (self.lastOverrideAt && [[NSDate date] timeIntervalSinceDate:self.lastOverrideAt] < 1.0) return;

    BOOL satisfied = [self.targetPolicy isEqualToString:kAxsPolicySpeaker]
                         ? [self axs_isSpeakerOutputActive]
                         : [self axs_isReceiverOutputActive];
    if (satisfied) return;

    // 仅当蓝牙仍连接时才需要对抗拉回；若蓝牙已断开，系统默认路由本身即合理。
    BOOL bt = [self axs_isBluetoothConnectedViaAudioSession] ||
              [AxsBtCallSpeakerBluetooth axs_connectedDevices].count > 0;
    if (!bt) return;

    self.routeGuardCount++;
    [self axs_log:[NSString stringWithFormat:@"守护：输出偏离目标(%@)（第 %ld 次），重新应用。",
                  self.targetPolicy, (long)self.routeGuardCount]];
    if ([self.targetPolicy isEqualToString:kAxsPolicySpeaker]) {
        [self axs_forceSpeaker];
        [self axs_forceSpeakerViaUIButton];
    } else {
        [self axs_forceEarpiece];
        [self axs_forceEarpieceViaUIButton];
    }
}

#pragma mark - 摇一摇切换免提（CoreMotion，无需授权）

- (void)axs_updateMotion {
    // 总开关关闭时一并停止传感器，避免无谓耗电；配置变更通知会触发本方法实时同步。
    BOOL enabled = [[AxsBtCallSpeakerConfig axs_btcallspeaker_shared] axs_btcallspeaker_isEnabled];
    BOOL shake = enabled && [self axs_boolConfig:@"shakeToToggle" default:NO];
    if (shake && !self.motionManager) {
        self.motionManager = [[CMMotionManager alloc] init];
        self.motionManager.deviceMotionUpdateInterval = 0.08;
        self.motionManager.accelerometerUpdateInterval = 0.08;
        __weak typeof(self) weakSelf = self;

        if (self.motionManager.deviceMotionAvailable) {
            // 首选 deviceMotion：userAcceleration 已由系统融合去除重力，静止≈0，阈值稳定。
            [self.motionManager startDeviceMotionUpdatesToQueue:[NSOperationQueue mainQueue] withHandler:^(CMDeviceMotion * _Nullable dm, NSError * _Nullable error) {
                if (!dm) return;
                CMAcceleration u = dm.userAcceleration;
                double magnitude = sqrt(u.x * u.x + u.y * u.y + u.z * u.z);
                [weakSelf axs_handleShakeMagnitude:magnitude source:@"userAcceleration"];
            }];
            [self axs_log:@"摇一摇检测已启动（deviceMotion/userAcceleration）。"];
        } else if (self.motionManager.accelerometerAvailable) {
            // 回退：仅加速度计，用原始加速度模长减约 1g 重力。
            [self.motionManager startAccelerometerUpdatesToQueue:[NSOperationQueue mainQueue] withHandler:^(CMAccelerometerData * _Nullable data, NSError * _Nullable error) {
                if (!data) return;
                CMAcceleration a = data.acceleration;
                double magnitude = fabs(sqrt(a.x * a.x + a.y * a.y + a.z * a.z) - 1.0);
                [weakSelf axs_handleShakeMagnitude:magnitude source:@"accelerometer"];
            }];
            [self axs_log:@"摇一摇检测已启动（accelerometer 回退）。"];
        } else {
            [self axs_log:@"摇一摇检测失败：设备运动与加速度计均不可用。"];
            self.motionManager = nil;
        }
    } else if (!shake && self.motionManager) {
        [self.motionManager stopDeviceMotionUpdates];
        [self.motionManager stopAccelerometerUpdates];
        self.motionManager = nil;
        [self axs_log:@"摇一摇检测已停止。"];
    }
}

- (double)axs_shakeThreshold {
    NSString *s = [self axs_configValue:@"shakeSensitivity" default:@"normal"];
    if ([s isKindOfClass:[NSString class]]) {
        // userAcceleration 已去除重力，静止时模长≈0，摇一摇峰值通常 1.5~3.5g。
        if ([s isEqualToString:@"high"]) return 0.9;    // 灵敏：轻晃即触发
        if ([s isEqualToString:@"low"]) return 2.2;     // 迟钝：需较用力
    }
    return 1.4; // 标准
}

- (void)axs_handleShakeMagnitude:(double)magnitude source:(NSString *)source {
    if (!self.callActive) return;
    // 总开关关闭时不响应摇一摇（即使监听仍在）。
    if (![[AxsBtCallSpeakerConfig axs_btcallspeaker_shared] axs_btcallspeaker_isEnabled]) return;
    if (magnitude < [self axs_shakeThreshold]) return;

    NSDate *now = [NSDate date];
    if (self.lastShakeAt && [now timeIntervalSinceDate:self.lastShakeAt] < 0.8) return;
    self.lastShakeAt = now;

    [self axs_log:[NSString stringWithFormat:@"检测到摇一摇（%@ magnitude=%.2f），切换扬声器/听筒。", source, magnitude]];
    // 当前是扬声器则切听筒，否则切扬声器。
    BOOL currentlySpeaker = [self axs_isSpeakerOutputActive];
    NSString *next = currentlySpeaker ? kAxsPolicyEarpiece : kAxsPolicySpeaker;
    self.targetPolicy = next;
    if ([next isEqualToString:kAxsPolicySpeaker]) [self axs_forceSpeaker];
    else [self axs_forceEarpiece];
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
