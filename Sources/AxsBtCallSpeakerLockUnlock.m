#import "AxsBtCallSpeakerLockUnlock.h"
#import "AxsBtCallSpeakerPasscodeCrypto.h"
#import "AxsBtCallSpeakerPreferences.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>

NSString *const AxsLockVideoIncomingNotification = @"com.axs.btcallspeaker.lock-video-incoming";
NSString *const AxsLockVideoAcceptNotification    = @"com.axs.btcallspeaker.lock-video-accept";
NSString *const AxsLockUnlockResultNotification   = @"com.axs.btcallspeaker.lock-unlock-result";

// 系统锁屏状态 Darwin（SB 一定能收到，见 springboard-event-hooks 2.19）。
static NSString *const kAxsDarwinLockState = @"com.apple.springboard.lockstate";
static NSString *const kAxsDarwinBlankScreen = @"com.apple.springboard.hasBlankedScreen";

@interface AxsBtCallSpeakerLockUnlock ()
@property (nonatomic, assign) BOOL started;
@property (nonatomic, assign) BOOL darwinLocked;      // 由 lockstate 维护
@property (nonatomic, assign) BOOL lastUnlockSucceeded;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDate *> *dedup;
@end

@implementation AxsBtCallSpeakerLockUnlock

+ (instancetype)shared {
    static AxsBtCallSpeakerLockUnlock *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _queue = dispatch_queue_create("com.axs.btcallspeaker.lockunlock", DISPATCH_QUEUE_SERIAL);
        _dedup = [NSMutableDictionary dictionary];
        _darwinLocked = NO;
    }
    return self;
}

#pragma mark - 日志（复用主日志文件，避免再开一路）

- (void)axs_log:(NSString *)format, ... {
    if (!format) return;
    va_list args;
    va_start(args, format);
    NSString *body = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSString *line = [NSString stringWithFormat:@"[%@][锁屏解锁] %@\n",
                      [NSDateFormatter localizedStringFromDate:[NSDate date]
                                                     dateStyle:NSDateFormatterNoStyle
                                                     timeStyle:NSDateFormatterMediumStyle],
                      body];
    NSLog(@"[BtCallSpeakerLock] %@", body);
    @try {
        // 主日志固定在 /var/mobile/Library/BtCallSpeaker.log（与 Manager 同一文件，0666 权限）；
        // 同时写面板日志，方便从设置页 Filza 直达。
        NSArray<NSString *> *candidates = @[
            @"/var/mobile/Library/BtCallSpeaker.log",
            @"/var/mobile/Library/BtCallSpeaker.prefs.log",
        ];
        NSFileManager *fm = [NSFileManager defaultManager];
        for (NSString *p in candidates) {
            @try {
                if (![fm fileExistsAtPath:p]) {
                    [fm createFileAtPath:p contents:nil attributes:@{NSFilePosixPermissions: @0666}];
                }
                NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:p];
                if (h) {
                    [h seekToEndOfFile];
                    [h writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
                    [h closeFile];
                }
            } @catch (__unused NSException *e) {}
        }
    } @catch (__unused NSException *e) {}
}

#pragma mark - 启动

- (void)axs_startInSpringBoard {
    if (self.started) return;
    self.started = YES;

    [self axs_log:@"锁屏解锁模块启动（探针版 1.7.0-40）。"];
    [self axs_enumerateLockScreenManager];
    [self axs_installDarwinObservers];

    // 启动后延迟读一次真实锁屏状态（SB 启动早期 SBLockScreenManager 可能未就绪）。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), self.queue, ^{
        [self axs_refreshLockStateWithReason:@"启动2s"];
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)), self.queue, ^{
        [self axs_refreshLockStateWithReason:@"启动6s"];
    });
}

#pragma mark - 枚举 SBLockScreenManager（确认真机方法签名，只读不调用）

- (void)axs_enumerateLockScreenManager {
    @try {
        Class cls = NSClassFromString(@"SBLockScreenManager");
        if (!cls) {
            [self axs_log:@"⚠️ 未找到 SBLockScreenManager 类（SpringBoard 私有框架未加载？）"];
            return;
        }
        [self axs_log:@"SBLockScreenManager 类已找到：%@", cls];

        // 类方法
        unsigned int classCount = 0;
        Method *classMethods = class_copyMethodList(object_getClass(cls), &classCount);
        NSMutableArray<NSString *> *classSels = [NSMutableArray array];
        for (unsigned int i = 0; i < classCount; i++) {
            SEL sel = method_getName(classMethods[i]);
            NSString *name = NSStringFromSelector(sel);
            if ([name.lowercaseString containsString:@"unlock"] ||
                [name.lowercaseString containsString:@"lock"] ||
                [name.lowercaseString containsString:@"passcode"]) {
                [classSels addObject:name];
            }
        }
        free(classMethods);
        [self axs_log:@"类方法(解锁/锁屏/密码)：%@", classSels.count ? [classSels sortedArrayUsingSelector:@selector(compare:)] : @"(无)"];

        // 实例方法
        unsigned int instCount = 0;
        Method *instMethods = class_copyMethodList(cls, &instCount);
        NSMutableArray<NSString *> *instSels = [NSMutableArray array];
        for (unsigned int i = 0; i < instCount; i++) {
            SEL sel = method_getName(instMethods[i]);
            NSString *name = NSStringFromSelector(sel);
            if ([name.lowercaseString containsString:@"unlock"] ||
                [name.lowercaseString containsString:@"passcode"] ||
                [name.lowercaseString containsString:@"uislocked"] ||
                [name.lowercaseString containsString:@"lockui"]) {
                const char *type = method_getTypeEncoding(instMethods[i]);
                NSString *typeStr = type ? [NSString stringWithUTF8String:type] : @"?";
                [instSels addObject:[NSString stringWithFormat:@"%@  [%@]", name, typeStr]];
            }
        }
        free(instMethods);
        [self axs_log:@"实例方法(解锁/锁屏/密码)：\n%@",
            instSels.count ? [[instSels sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@"\n"] : @"(无)"];

        // 关键方法是否存在
        NSArray<NSString *> *keySels = @[
            @"sharedInstance", @"isUILocked",
            @"attemptUnlockWithPasscode:",
            @"attemptUnlockWithPasscode:finishUIUnlock:completion:",
            @"_attemptUnlockWithPasscode:finishUIUnlock:",
            @"_attemptUnlockWithPasscode:mesa:finishUIUnlock:completion:",
            @"unlockUIFromSource:withOptions:",
            @"startUIUnlockFromSource:withOptions:",
            @"unlockWithRequest:completion:",
        ];
        NSMutableArray<NSString *> *present = [NSMutableArray array];
        NSMutableArray<NSString *> *missing = [NSMutableArray array];
        for (NSString *selName in keySels) {
            SEL sel = NSSelectorFromString(selName);
            BOOL isClass = [selName isEqualToString:@"sharedInstance"];
            Method m = isClass ? class_getClassMethod(cls, sel) : class_getInstanceMethod(cls, sel);
            if (m) [present addObject:selName]; else [missing addObject:selName];
        }
        [self axs_log:@"关键方法存在：%@", present];
        if (missing.count) [self axs_log:@"关键方法缺失：%@", missing];
    } @catch (NSException *e) {
        [self axs_log:@"枚举 SBLockScreenManager 异常：%@ reason=%@", e.class, e.reason];
    }
}

#pragma mark - Darwin 监听

- (void)axs_installDarwinObservers {
    // 系统锁屏状态
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge const void *)self, axs_lockDarwinCallback,
        (__bridge CFStringRef)kAxsDarwinLockState, NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge const void *)self, axs_lockDarwinCallback,
        (__bridge CFStringRef)kAxsDarwinBlankScreen, NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately);

    // 微信视频来电 / 接听（跨进程）
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge const void *)self, axs_wxVideoCallback,
        (__bridge CFStringRef)AxsLockVideoIncomingNotification, NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge const void *)self, axs_wxVideoCallback,
        (__bridge CFStringRef)AxsLockVideoAcceptNotification, NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately);

    [self axs_log:@"Darwin 观察者已安装：lockstate/hasBlankedScreen + 微信视频来电/接听。"];
}

static void axs_lockDarwinCallback(CFNotificationCenterRef center, void *observer,
                                   CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    AxsBtCallSpeakerLockUnlock *mgr = (__bridge AxsBtCallSpeakerLockUnlock *)observer;
    NSString *nameStr = (__bridge NSString *)name;
    dispatch_async(mgr.queue, ^{
        [mgr axs_handleLockDarwin:nameStr];
    });
}

static void axs_wxVideoCallback(CFNotificationCenterRef center, void *observer,
                                CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    AxsBtCallSpeakerLockUnlock *mgr = (__bridge AxsBtCallSpeakerLockUnlock *)observer;
    NSString *nameStr = (__bridge NSString *)name;
    dispatch_async(mgr.queue, ^{
        [mgr axs_handleWXVideoDarwin:nameStr];
    });
}

- (void)axs_handleLockDarwin:(NSString *)name {
    [self axs_refreshLockStateWithReason:[NSString stringWithFormat:@"Darwin:%@", name]];
}

- (void)axs_refreshLockStateWithReason:(NSString *)reason {
    BOOL locked = [self axs_isLocked];
    if (locked != self.darwinLocked) {
        self.darwinLocked = locked;
        [self axs_log:@"锁屏状态变化：%@ -> %@（%@）", locked ? @"已锁定" : @"已解锁",
                      locked ? @"锁定" : @"解锁", reason];
        if (!locked) {
            // 解锁后 dump 一次，便于确认来电界面是否随解锁消失/进入微信通话。
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [self axs_dumpLockScreenHierarchyWithTag:@"解锁后0.8s"];
            });
        }
    } else {
        [self axs_log:@"锁屏状态轮询：%@（%@）", locked ? @"锁定" : @"解锁", reason];
    }
}

#pragma mark - 锁屏状态

- (BOOL)axs_isLocked {
    @try {
        Class cls = NSClassFromString(@"SBLockScreenManager");
        if (cls) {
            id mgr = nil;
            if ([cls respondsToSelector:@selector(sharedInstance)]) {
                mgr = ((id (*)(id, SEL))objc_msgSend)(cls, @selector(sharedInstance));
            }
            if (mgr && [mgr respondsToSelector:@selector(isUILocked)]) {
                BOOL v = ((BOOL (*)(id, SEL))objc_msgSend)(mgr, @selector(isUILocked));
                return v;
            }
        }
    } @catch (__unused NSException *e) {}
    return self.darwinLocked; // 回退到 Darwin 维护的状态
}

#pragma mark - 微信视频来电 / 接听处理

- (void)axs_handleWXVideoDarwin:(NSString *)name {
    BOOL isIncoming = [name isEqualToString:AxsLockVideoIncomingNotification];
    BOOL isAccept = [name isEqualToString:AxsLockVideoAcceptNotification];

    // 3 秒去重，避免微信多次 post 造成重复解锁尝试。
    NSString *dedupKey = isIncoming ? @"incoming" : @"accept";
    NSDate *now = [NSDate date];
    NSDate *last = self.dedup[dedupKey];
    if (last && [now timeIntervalSinceDate:last] < 3.0) {
        [self axs_log:@"收到 %@ 但 3s 内已处理，去重跳过。", isIncoming ? @"视频来电" : @"接听"];
        return;
    }
    self.dedup[dedupKey] = now;

    BOOL locked = [self axs_isLocked];
    [self axs_log:@"收到微信%@信号，当前锁屏=%d，已配置密码=%d。",
                  isIncoming ? @"视频来电" : @"接听", locked, [AxsBtCallSpeakerPasscodeCrypto axs_hasPasscode]];

    if (isIncoming) {
        // 来电瞬间 dump 锁屏 UI，看清是微信自绘全屏还是系统通知。
        dispatch_async(dispatch_get_main_queue(), ^{
            [self axs_dumpLockScreenHierarchyWithTag:@"微信视频来电"];
        });
        return;
    }

    if (isAccept) {
        // 用户点了接听：若锁屏则尝试自动解锁（探针版真实调用，验证 API）。
        // 解锁涉及锁屏 UI，必须在主线程调用；这里把状态快照后切主线程执行。
        if (!locked) {
            [self axs_log:@"接听时设备已解锁，无需自动解锁（微信应已直接进入通话）。"];
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            NSInteger result = [self axs_attemptUnlockWithReason:@"微信视频接听"];
            [self axs_log:@"自动解锁结果码=%ld（1=成功/已解锁，0=调用失败，-1=未配置/API不可用）", (long)result];
            // 解锁后再 dump 一次，观察微信是否需要二次接听。
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [self axs_dumpLockScreenHierarchyWithTag:@"接听解锁后1.2s"];
            });
        });
    }
}

#pragma mark - 自动解锁（核心，严格校验 + 不打印密码）

- (NSInteger)axs_attemptUnlockWithReason:(NSString *)reason {
    @try {
        if (![AxsBtCallSpeakerPasscodeCrypto axs_hasPasscode]) {
            [self axs_log:@"[解锁] 未配置锁屏密码，跳过（reason=%@）。", reason];
            return -1;
        }
        NSString *passcode = [AxsBtCallSpeakerPasscodeCrypto axs_storedPasscode];
        if (passcode.length == 0) {
            [self axs_log:@"[解锁] 密码解密为空（密文损坏或设备不匹配），跳过，不尝试任何密码。"];
            return -1;
        }
        [self axs_log:@"[解锁] 开始尝试（reason=%@，密码长度=%lu，内容已脱敏）。",
                      reason, (unsigned long)passcode.length];

        Class cls = NSClassFromString(@"SBLockScreenManager");
        if (!cls) {
            [self axs_log:@"[解锁] SBLockScreenManager 不存在，无法解锁。"];
            return -1;
        }
        id mgr = nil;
        if ([cls respondsToSelector:@selector(sharedInstance)]) {
            mgr = ((id (*)(id, SEL))objc_msgSend)(cls, @selector(sharedInstance));
        }
        if (!mgr) {
            [self axs_log:@"[解锁] sharedInstance 返回 nil。"];
            return -1;
        }

        // 优先用带返回值的内部方法 _attemptUnlockWithPasscode:finishUIUnlock:（bool 可判成败）。
        SEL selBool = NSSelectorFromString(@"_attemptUnlockWithPasscode:finishUIUnlock:");
        if ([mgr respondsToSelector:selBool]) {
            BOOL ok = ((BOOL (*)(id, SEL, id, BOOL))objc_msgSend)(mgr, selBool, passcode, YES);
            self.lastUnlockSucceeded = ok;
            [self axs_log:@"[解锁] _attemptUnlockWithPasscode:finishUIUnlock: 返回=%d。", ok];
            if (ok) {
                [self axs_postUnlockResult:YES];
                return 1;
            }
            // 内部方法返回 NO 时，再尝试公开 void 版本作为交叉验证（不重复用错误密码轰炸：
            // 仅当第一次调用本身未触发系统校验时才会走到这里；若密码错误系统已计数，这里不再重试）。
            [self axs_log:@"[解锁] 内部方法返回 NO，不再用同一密码重复尝试，避免失败计数。"];
            [self axs_postUnlockResult:NO];
            return 0;
        }

        // 退而求其次：公开 void 版本 attemptUnlockWithPasscode:（无法直接拿返回值，靠后续 isUILocked 判断）。
        SEL selVoid = NSSelectorFromString(@"attemptUnlockWithPasscode:");
        if ([mgr respondsToSelector:selVoid]) {
            ((void (*)(id, SEL, id))objc_msgSend)(mgr, selVoid, passcode);
            [self axs_log:@"[解锁] 已调用 attemptUnlockWithPasscode:（void 版本），1.5s 后复核锁屏状态。"];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), self.queue, ^{
                BOOL stillLocked = [self axs_isLocked];
                [self axs_log:@"[解锁] void 版本复核：1.5s 后 isUILocked=%d（0=已解锁）。", stillLocked];
                [self axs_postUnlockResult:!stillLocked];
            });
            return 1; // 已发起调用
        }

        [self axs_log:@"[解锁] 真机上既无 _attemptUnlock... 也无 attemptUnlockWithPasscode:，API 不可用。"];
        return -1;
    } @catch (NSException *e) {
        [self axs_log:@"[解锁] 异常(已捕获，不影响系统)：%@ reason=%@", e.class, e.reason];
        return 0;
    }
}

- (void)axs_postUnlockResult:(BOOL)success {
    // 回传微信侧（可选），仅带成功与否，不带密码。
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)AxsLockUnlockResultNotification, NULL, NULL, TRUE);
    [self axs_log:@"[解锁] 结果通知已 post：success=%d。", success];
}

#pragma mark - 锁屏 UI 层级 dump（诊断来电界面形态）

- (void)axs_dumpLockScreenHierarchyWithTag:(NSString *)tag {
    @try {
        UIWindow *keyWindow = nil;
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            UIWindowScene *ws = (UIWindowScene *)scene;
            for (UIWindow *w in ws.windows) {
                if (w.isKeyWindow) { keyWindow = w; break; }
            }
            if (keyWindow) break;
        }
        if (!keyWindow) {
            // 兜底：取第一个 window
            for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                if ([scene isKindOfClass:[UIWindowScene class]]) {
                    UIWindowScene *ws = (UIWindowScene *)scene;
                    if (ws.windows.count) { keyWindow = ws.windows.firstObject; break; }
                }
            }
        }
        if (!keyWindow) {
            [self axs_log:@"[UI层级][%@] 未找到 keyWindow（SB 进程可能无 UIWindowScene）。", tag];
            return;
        }

        NSMutableString *out = [NSMutableString string];
        [out appendFormat:@"\n===== UI层级 dump [%@] keyWindow=%@ level=%.0f hidden=%d =====\n",
            tag, NSStringFromClass([keyWindow class]), keyWindow.windowLevel, keyWindow.hidden];
        [self axs_appendView:keyWindow depth:0 maxDepth:6 into:out];
        [self axs_log:@"%@", out];

        // 同时列出所有 window（锁屏来电可能在独立 window）。
        NSMutableString *wins = [NSMutableString stringWithString:@"[UI层级] 全部 window：\n"];
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                [wins appendFormat:@"  - %@ level=%.0f hidden=%d frame=%@ rootVC=%@\n",
                    NSStringFromClass([w class]), w.windowLevel, w.hidden,
                    NSStringFromCGRect(w.frame),
                    w.rootViewController ? NSStringFromClass([w.rootViewController class]) : @"(nil)"];
            }
        }
        [self axs_log:@"%@", wins];
    } @catch (NSException *e) {
        [self axs_log:@"[UI层级][%@] dump 异常：%@ reason=%@", tag, e.class, e.reason];
    }
}

- (void)axs_appendView:(UIView *)view depth:(NSUInteger)depth maxDepth:(NSUInteger)maxDepth into:(NSMutableString *)out {
    if (!view || depth > maxDepth) return;
    NSString *indent = [@"" stringByPaddingToLength:depth * 2 withString:@" " startingAtIndex:0];
    NSString *text = @"";
    @try {
        if ([view isKindOfClass:[UILabel class]]) {
            NSString *t = ((UILabel *)view).text;
            if (t.length) text = [NSString stringWithFormat:@" text=%@", t];
        } else if ([view isKindOfClass:[UIButton class]]) {
            NSString *t = ((UIButton *)view).titleLabel.text;
            if (t.length) text = [NSString stringWithFormat:@" btn=%@", t];
        }
    } @catch (__unused NSException *e) {}
    [out appendFormat:@"%@%@ frame=%@%@\n", indent, NSStringFromClass([view class]),
        NSStringFromCGRect(view.frame), text];
    for (UIView *sub in view.subviews) {
        [self axs_appendView:sub depth:depth + 1 maxDepth:maxDepth into:out];
    }
}

@end
