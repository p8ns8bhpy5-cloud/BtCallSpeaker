#import "AxsBtCallSpeakerLockUnlock.h"
#import "AxsBtCallSpeakerPasscodeCrypto.h"
#import "AxsBtCallSpeakerPreferences.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>

NSString *const AxsLockVideoIncomingNotification   = @"com.axs.btcallspeaker.lock-video-incoming";
NSString *const AxsLockVideoAcceptNotification     = @"com.axs.btcallspeaker.lock-video-accept";
NSString *const AxsLockVideoAnswerDoneNotification = @"com.axs.btcallspeaker.lock-video-answer-done";
NSString *const AxsLockUnlockResultNotification    = @"com.axs.btcallspeaker.lock-unlock-result";

// 系统锁屏状态 Darwin（SB 一定能收到，见 springboard-event-hooks 2.19）。
static NSString *const kAxsDarwinLockState = @"com.apple.springboard.lockstate";
static NSString *const kAxsDarwinBlankScreen = @"com.apple.springboard.hasBlankedScreen";

// 卡片 window 层级：必须高于锁屏 SBCoverSheetWindow(1050)/状态栏(1070)，
// 又低于系统 alert SBAlertItemWindow(2000)，保证卡片在锁屏最上层可见且不压过系统密码错误弹窗。
static const CGFloat kAxsCardWindowLevel = 1999.0;
// 来电卡片自动隐藏时长（秒），避免无人操作时常驻。
static const NSTimeInterval kAxsCardAutoHideInterval = 30.0;
// 解锁后等待多源确认解锁的最长时间与轮询间隔。
static const NSTimeInterval kAxsUnlockWaitTimeout = 4.5;
static const NSTimeInterval kAxsUnlockPollInterval = 0.2;
// SB 解锁后重发“接听指令”的间隔与最大次数：微信冷启动 + tweak 注入注册 Darwin 监听需要数秒，
// 单次发送会因微信进程尚未注册而丢失，故周期重发直到收到 WX 的 answer-done 回执。
static const NSTimeInterval kAxsAcceptResendInterval = 0.7;
static const NSInteger kAxsAcceptResendMax = 18; // 18*0.7 ≈ 12.6s，与 WX 12s 找按钮轮询对齐
// 锁屏状态周期对账间隔（维护稳定状态机，避免单一 isUILocked 瞬时值污染）。
static const NSTimeInterval kAxsLockPollInterval = 2.5;

#pragma mark - 锁屏来电卡片 Window（穿透 + 不抢键盘/焦点）

@interface AxsLockVideoCardWindow : UIWindow
@property (nonatomic, weak) UIView *axs_cardContainer;
@end

@implementation AxsLockVideoCardWindow

- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeFirstResponder { return NO; }

// 只让卡片容器区域接收触摸，卡片外全部穿透给下层（锁屏滑动/系统通知点击不受影响）。
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *container = self.axs_cardContainer;
    if (container) {
        CGPoint p = [self convertPoint:point toView:container];
        if (![container pointInside:p withEvent:event]) {
            return nil;
        }
    }
    return [super hitTest:point withEvent:event];
}

@end

#pragma mark - 主类

@interface AxsBtCallSpeakerLockUnlock ()
@property (nonatomic, assign) BOOL started;
@property (nonatomic, assign) BOOL darwinLocked;      // 经多源稳定判定后的锁屏状态
@property (nonatomic, assign) BOOL lastUnlockSucceeded;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDate *> *dedup;

// 锁屏状态机诊断
@property (nonatomic, strong) NSDate *lastLockStateChangeDate;
@property (nonatomic, copy) NSDictionary *lastLockStateUserInfo;

// 系统通知横幅 hook
@property (nonatomic, assign) BOOL bannerHookInstalled;

// 锁屏卡片
@property (nonatomic, strong) AxsLockVideoCardWindow *cardWindow;
@property (nonatomic, strong) UIView *cardContainer;
@property (nonatomic, strong) UILabel *cardTitleLabel;
@property (nonatomic, strong) UILabel *cardSubtitleLabel;
@property (nonatomic, strong) UILabel *cardStatusLabel;
@property (nonatomic, strong) UIButton *cardAcceptButton;
@property (nonatomic, strong) UIButton *cardCloseButton;
@property (nonatomic, assign) BOOL cardVisible;
@property (nonatomic, assign) BOOL unlockInProgress;
@property (nonatomic, copy) NSString *cardTitle;
@property (nonatomic, copy) NSString *cardSubtitle;
@property (nonatomic, strong) NSDate *lastIncomingDate;
@property (nonatomic, strong) NSDate *lastCardShowDate;
@property (nonatomic, copy) NSString *lastIncomingCaller;
@property (nonatomic, copy) dispatch_block_t cardTimeoutBlock;

// 接听指令重发
@property (nonatomic, assign) NSInteger acceptResendToken;
@property (nonatomic, assign) NSInteger acceptResendCount;

// 内部方法声明（保证 C replacement 与方法间互调在 -Werror 下可见）
- (BOOL)axs_lockVideoEnabled;
- (void)axs_startPeriodicLockPolling;
- (NSNumber *)axs_boolNumberFrom:(id)obj sel:(SEL)sel;
- (BOOL)axs_signalBool:(NSDictionary *)signals key:(NSString *)key def:(BOOL)def;
- (NSDictionary *)axs_collectLockSignals;
- (BOOL)axs_evaluateLockedWithSignals:(NSDictionary *)signals reason:(NSString **)reason;
- (BOOL)axs_isDeviceUnlockedRobustWithSignals:(NSDictionary *)signals;
- (void)axs_reconcileLockStateWithReason:(NSString *)reason verbose:(BOOL)verbose;
- (void)axs_handleLockDarwin:(NSString *)name userInfo:(NSDictionary *)userInfo;
- (void)axs_installNotificationBannerHook;
- (void)axs_handleBannerRequest:(id)request destination:(id)dest source:(NSString *)source;
- (NSArray<NSString *> *)axs_bannerBundleIDCandidatesFromRequest:(id)request;
- (NSString *)axs_bannerBundleIDFromRequest:(id)request;
- (NSDictionary *)axs_bannerTextFromRequest:(id)request;
- (BOOL)axs_isWeChatVideoCallBannerWithBundleID:(NSString *)bid
                                            title:(NSString *)title
                                          message:(NSString *)message
                                         subtitle:(NSString *)subtitle;
- (void)axs_onWeChatVideoBannerWithBundleID:(NSString *)bid
                                      title:(NSString *)title
                                    message:(NSString *)message
                                   subtitle:(NSString *)subtitle
                                     notifID:(NSString *)notifID
                                     source:(NSString *)source
                               destUILocked:(BOOL)destUILocked
                          destAuthenticated:(BOOL)destAuthenticated;
- (void)axs_dispatchIncomingWithCaller:(NSString *)caller source:(NSString *)source;
- (void)axs_handleAnswerDone;
- (void)axs_updateCardTextWithTitle:(NSString *)title subtitle:(NSString *)subtitle;
- (void)axs_startAcceptResend;
- (void)axs_stopAcceptResend;
- (void)axs_attemptUnlockOnManager:(id)mgr
                          passcode:(NSString *)passcode
                        completion:(void (^)(BOOL success, NSInteger code))completion;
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
        // 同时写面板日志，方便从设置页 Filza 直达。加 @synchronized 避免多线程写交错。
        NSArray<NSString *> *candidates = @[
            @"/var/mobile/Library/BtCallSpeaker.log",
            @"/var/mobile/Library/BtCallSpeaker.prefs.log",
        ];
        NSFileManager *fm = [NSFileManager defaultManager];
        @synchronized (self) {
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
        }
    } @catch (__unused NSException *e) {}
}

#pragma mark - 开关读取

- (BOOL)axs_lockVideoEnabled {
    @try {
        NSDictionary *prefs = axs_btcallspeaker_readPreferences();
        id v = prefs[@"lockVideoAutoAnswer"];
        if ([v isKindOfClass:[NSNumber class]]) return [v boolValue];
    } @catch (__unused NSException *e) {}
    return NO;
}

#pragma mark - 启动

- (void)axs_startInSpringBoard {
    if (self.started) return;
    self.started = YES;

    [self axs_log:@"锁屏解锁模块启动（1.7.0-42 横幅触发+多源锁屏+稳定密钥+接听重发版）。"];
    [self axs_enumerateLockScreenManager];
    [self axs_installDarwinObservers];
    [self axs_installNotificationBannerHook];

    // 启动后延迟读一次真实锁屏状态（SB 启动早期 SBLockScreenManager 可能未就绪）。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self axs_reconcileLockStateWithReason:@"启动2s" verbose:YES];
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self axs_reconcileLockStateWithReason:@"启动6s" verbose:YES];
    });

    // 周期对账：用多源信号持续修正状态机，避免单一 isUILocked 在切换器/横幅过渡态瞬时翻转。
    [self axs_startPeriodicLockPolling];
}

- (void)axs_startPeriodicLockPolling {
    __weak typeof(self) weakSelf = self;
    __block void (^poll)(void) = nil;
    void (^pollInner)(void) = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        // 主动解锁流程中不做状态对账，避免与解锁轮询互相干扰。
        if (!strongSelf.unlockInProgress) {
            [strongSelf axs_reconcileLockStateWithReason:@"周期轮询" verbose:NO];
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kAxsLockPollInterval * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), poll);
    };
    poll = pollInner;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kAxsLockPollInterval * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), poll);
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

        NSArray<NSString *> *keySels = @[
            @"sharedInstance", @"isUILocked",
            @"_isPasscodeVisible", @"isPasscodeEntryTransientOverlayVisible",
            @"isUIUnlocking", @"isWaitingToLockUI", @"_lockUI",
            @"_setPasscodeVisible:animated:",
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
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge const void *)self, axs_lockDarwinCallback,
        (__bridge CFStringRef)kAxsDarwinLockState, NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge const void *)self, axs_lockDarwinCallback,
        (__bridge CFStringRef)kAxsDarwinBlankScreen, NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately);

    // 微信视频来电（WX -> SB）
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge const void *)self, axs_wxVideoCallback,
        (__bridge CFStringRef)AxsLockVideoIncomingNotification, NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately);
    // 微信接听完成回执（WX -> SB）。注意：SB 不再监听自己发出的 accept，避免自发自收回环。
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge const void *)self, axs_wxVideoCallback,
        (__bridge CFStringRef)AxsLockVideoAnswerDoneNotification, NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately);

    [self axs_log:@"Darwin 观察者已安装：lockstate/hasBlankedScreen + incoming + answer-done。"];
}

static void axs_lockDarwinCallback(CFNotificationCenterRef center, void *observer,
                                   CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    AxsBtCallSpeakerLockUnlock *mgr = (__bridge AxsBtCallSpeakerLockUnlock *)observer;
    NSString *nameStr = (__bridge NSString *)name;
    NSDictionary *ui = userInfo ? (__bridge NSDictionary *)userInfo : nil;
    // 锁屏状态/窗口遍历必须在主线程。
    dispatch_async(dispatch_get_main_queue(), ^{
        [mgr axs_handleLockDarwin:nameStr userInfo:ui];
    });
}

static void axs_wxVideoCallback(CFNotificationCenterRef center, void *observer,
                               CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    AxsBtCallSpeakerLockUnlock *mgr = (__bridge AxsBtCallSpeakerLockUnlock *)observer;
    NSString *nameStr = (__bridge NSString *)name;
    dispatch_async(dispatch_get_main_queue(), ^{
        [mgr axs_handleWXVideoDarwin:nameStr];
    });
}

- (void)axs_handleLockDarwin:(NSString *)name userInfo:(NSDictionary *)userInfo {
    self.lastLockStateChangeDate = [NSDate date];
    self.lastLockStateUserInfo = userInfo;
    [self axs_log:@"收到锁屏 Darwin：%@ userInfo=%@", name, userInfo ?: @"(nil)"];
    // 切换器/通知横幅/解锁过渡期间 isUILocked 会瞬时翻转，延迟两次用多源信号稳定判定。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self axs_reconcileLockStateWithReason:[NSString stringWithFormat:@"%@+0.35s", name] verbose:YES];
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.1 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self axs_reconcileLockStateWithReason:[NSString stringWithFormat:@"%@+1.1s", name] verbose:YES];
    });
}

#pragma mark - 多源锁屏状态采集与判定（主线程）

// 安全读取一个返回 BOOL 的私有方法；方法不存在返回 nil（区别于 NO）。
- (NSNumber *)axs_boolNumberFrom:(id)obj sel:(SEL)sel {
    if (!obj || !sel || ![obj respondsToSelector:sel]) return nil;
    @try {
        BOOL v = ((BOOL (*)(id, SEL))objc_msgSend)(obj, sel);
        return @(v);
    } @catch (__unused NSException *e) {
        return nil;
    }
}

- (BOOL)axs_signalBool:(NSDictionary *)signals key:(NSString *)key def:(BOOL)def {
    id v = signals[key];
    if ([v isKindOfClass:[NSNumber class]]) return [v boolValue];
    return def;
}

// 采集全部锁屏相关原始信号（必须主线程，因遍历 UIWindow）。
- (NSDictionary *)axs_collectLockSignals {
    NSMutableDictionary *s = [NSMutableDictionary dictionary];

    @try {
        Class cls = NSClassFromString(@"SBLockScreenManager");
        id mgr = nil;
        if (cls && [cls respondsToSelector:@selector(sharedInstance)]) {
            mgr = ((id (*)(id, SEL))objc_msgSend)(cls, @selector(sharedInstance));
        }
        if (mgr) {
            s[@"mgrExists"] = @YES;
            NSNumber *v;
            if ((v = [self axs_boolNumberFrom:mgr sel:@selector(isUILocked)])) s[@"uiLocked"] = v;
            if ((v = [self axs_boolNumberFrom:mgr sel:NSSelectorFromString(@"_isPasscodeVisible")])) s[@"passcodeVisible"] = v;
            if ((v = [self axs_boolNumberFrom:mgr sel:@selector(isPasscodeEntryTransientOverlayVisible)])) s[@"transientPasscode"] = v;
            if ((v = [self axs_boolNumberFrom:mgr sel:@selector(isUIUnlocking)])) s[@"uiUnlocking"] = v;
            if ((v = [self axs_boolNumberFrom:mgr sel:@selector(isWaitingToLockUI)])) s[@"waitingToLockUI"] = v;
            if ((v = [self axs_boolNumberFrom:mgr sel:NSSelectorFromString(@"_lockUI")])) s[@"lockUI"] = v;
        } else {
            s[@"mgrExists"] = @NO;
        }
    } @catch (NSException *e) {
        s[@"mgrError"] = e.reason ?: @"";
    }

    @try {
        BOOL coverExists = NO, coverHidden = YES;
        BOOL switcherExists = NO, switcherHidden = YES;
        NSString *coverRoot = @"(nil)";
        NSString *keyWindowClass = @"(nil)";
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            UIWindowScene *ws = (UIWindowScene *)scene;
            for (UIWindow *w in ws.windows) {
                NSString *cn = NSStringFromClass([w class]);
                if ([cn isEqualToString:@"SBCoverSheetWindow"]) {
                    coverExists = YES;
                    coverHidden = w.hidden;
                    coverRoot = w.rootViewController ? NSStringFromClass([w.rootViewController class]) : @"(nil)";
                } else if ([cn isEqualToString:@"SBMainSwitcherWindow"]) {
                    switcherExists = YES;
                    switcherHidden = w.hidden;
                }
                if (w.isKeyWindow) keyWindowClass = cn;
            }
        }
        s[@"coverExists"] = @(coverExists);
        s[@"coverHidden"] = @(coverHidden);
        s[@"coverRoot"] = coverRoot;
        s[@"switcherExists"] = @(switcherExists);
        s[@"switcherHidden"] = @(switcherHidden);
        s[@"inSwitcher"] = @(switcherExists && !switcherHidden);
        s[@"keyWindowClass"] = keyWindowClass;
    } @catch (NSException *e) {
        s[@"windowError"] = e.reason ?: @"";
    }

    s[@"darwinLocked"] = @(self.darwinLocked);
    if (self.lastLockStateChangeDate) {
        s[@"lastLockEventAge"] = @([[NSDate date] timeIntervalSinceDate:self.lastLockStateChangeDate]);
    } else {
        s[@"lastLockEventAge"] = @(-1);
    }
    return s;
}

// 多源稳健判定：设备是否仍处于“需要认证/锁屏”状态。
// 关键修复：iOS17 锁屏上滑进入多任务切换器（SBCoverSheetWindow 隐藏、keyWindow=SBMainSwitcherWindow）
// 时 isUILocked 会瞬时返回 NO，但设备实际仍锁定（随后要求面容/密码）。因此把“锁屏切换器在前台”
// 作为锁定强证据；物理信号优先，Darwin 状态仅在 SBLockScreenManager 取不到时兜底。
- (BOOL)axs_evaluateLockedWithSignals:(NSDictionary *)s reason:(NSString **)reason {
    if ([self axs_signalBool:s key:@"uiUnlocking" def:NO]) {
        if (reason) *reason = @"解锁动画中(isUIUnlocking=1)";
        return NO;
    }
    if ([self axs_signalBool:s key:@"uiLocked" def:NO]) {
        if (reason) *reason = @"isUILocked=1";
        return YES;
    }
    if ([self axs_signalBool:s key:@"passcodeVisible" def:NO] ||
        [self axs_signalBool:s key:@"transientPasscode" def:NO]) {
        if (reason) *reason = @"密码/面容输入UI可见";
        return YES;
    }
    BOOL coverExists = [self axs_signalBool:s key:@"coverExists" def:NO];
    BOOL coverHidden = [self axs_signalBool:s key:@"coverHidden" def:YES];
    if (coverExists && !coverHidden) {
        if (reason) *reason = @"SBCoverSheetWindow 可见";
        return YES;
    }
    if ([self axs_signalBool:s key:@"inSwitcher" def:NO]) {
        if (reason) *reason = @"锁屏切换器在前台(SBMainSwitcherWindow)";
        return YES;
    }
    // 物理信号都表明未锁。若 SBLockScreenManager 异常取不到，才回退 Darwin 稳定状态。
    if (![self axs_signalBool:s key:@"mgrExists" def:YES]) {
        if (reason) *reason = @"SBLockScreenManager 不可用，回退 Darwin 状态";
        return self.darwinLocked;
    }
    if (reason) *reason = @"多源物理信号均显示已解锁";
    return NO;
}

// 主动解锁后的“真正解锁”确认：要求 UI 不锁、无密码 UI、不在切换器、coverSheet 不可见。
- (BOOL)axs_isDeviceUnlockedRobustWithSignals:(NSDictionary *)s {
    if ([self axs_signalBool:s key:@"uiUnlocking" def:NO]) return NO;
    if ([self axs_signalBool:s key:@"uiLocked" def:NO]) return NO;
    if ([self axs_signalBool:s key:@"passcodeVisible" def:NO] ||
        [self axs_signalBool:s key:@"transientPasscode" def:NO]) return NO;
    if ([self axs_signalBool:s key:@"inSwitcher" def:NO]) return NO;
    if ([self axs_signalBool:s key:@"coverExists" def:NO] &&
        ![self axs_signalBool:s key:@"coverHidden" def:YES]) return NO;
    return YES;
}

- (void)axs_reconcileLockStateWithReason:(NSString *)reason verbose:(BOOL)verbose {
    NSDictionary *s = [self axs_collectLockSignals];
    NSString *evalReason = nil;
    BOOL locked = [self axs_evaluateLockedWithSignals:s reason:&evalReason];

    if (locked != self.darwinLocked) {
        self.darwinLocked = locked;
        [self axs_log:@"锁屏稳定状态变化：%@ -> %@（触发=%@；依据=%@）\n  信号=%@",
                      locked ? @"已锁定" : @"已解锁",
                      locked ? @"锁定" : @"解锁", reason, evalReason, s];
        if (!locked) {
            // 用户手动解锁（非本插件解锁流程）时，收起仍在显示的来电卡片。
            if (self.cardVisible && !self.unlockInProgress) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self axs_hideCard];
                });
            }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [self axs_dumpLockScreenHierarchyWithTag:@"解锁后0.8s"];
            });
        }
    } else if (verbose) {
        [self axs_log:@"锁屏状态维持：%@（触发=%@；依据=%@）",
                      locked ? @"锁定" : @"解锁", reason, evalReason];
    }
}

#pragma mark - 对外兼容接口

- (BOOL)axs_isLocked {
    if ([NSThread isMainThread]) {
        return [self axs_evaluateLockedWithSignals:[self axs_collectLockSignals] reason:nil];
    }
    // 非主线程兜底：只查线程安全的 SBLockScreenManager 简单属性。
    @try {
        Class cls = NSClassFromString(@"SBLockScreenManager");
        id mgr = [cls respondsToSelector:@selector(sharedInstance)]
            ? ((id (*)(id, SEL))objc_msgSend)(cls, @selector(sharedInstance)) : nil;
        if (mgr && [mgr respondsToSelector:@selector(isUILocked)]) {
            return ((BOOL (*)(id, SEL))objc_msgSend)(mgr, @selector(isUILocked));
        }
    } @catch (__unused NSException *e) {}
    return self.darwinLocked;
}

#pragma mark - 系统通知横幅 hook（锁屏来电主触发源，先快照后放行，绝不阻断）

static IMP g_axsBannerOrigPostRequest = NULL;
static IMP g_axsBannerOrigPostModify = NULL;
static IMP g_axsBannerOrigPostInternal = NULL;

// Darwin C callback 前向声明（定义在本文件后文，安装方法需先引用）。
static void axs_lockDarwinCallback(CFNotificationCenterRef center, void *observer,
                                   CFStringRef name, const void *object, CFDictionaryRef userInfo);
static void axs_wxVideoCallback(CFNotificationCenterRef center, void *observer,
                                CFStringRef name, const void *object, CFDictionaryRef userInfo);

// C replacement 前向声明（定义在本文件后文，安装方法需先引用）。
static void axs_bannerPostRequestIMP(id self, SEL _cmd, id request);
static void axs_bannerModifyRequestIMP(id self, SEL _cmd, id request);
static void axs_bannerPostInternalIMP(id self, SEL _cmd, id request, BOOL modal, id completion);

- (void)axs_installNotificationBannerHook {
    if (self.bannerHookInstalled) return;
    Class cls = NSClassFromString(@"SBNotificationBannerDestination");
    if (!cls) {
        [self axs_log:@"⚠️ 未找到 SBNotificationBannerDestination，横幅 hook 未安装（将仅依赖微信 Darwin 信号）。"];
        return;
    }

    Method m1 = class_getInstanceMethod(cls, @selector(postNotificationRequest:));
    if (m1) {
        g_axsBannerOrigPostRequest = method_getImplementation(m1);
        method_setImplementation(m1, (IMP)axs_bannerPostRequestIMP);
    } else {
        [self axs_log:@"⚠️ SBNotificationBannerDestination 无 postNotificationRequest: 方法。"];
    }

    // modifyNotificationRequest:（通知更新/替换，同单参签名；部分 iOS 版本来电横幅经此入口刷新）。
    Method m1b = class_getInstanceMethod(cls, @selector(modifyNotificationRequest:));
    if (m1b) {
        g_axsBannerOrigPostModify = method_getImplementation(m1b);
        method_setImplementation(m1b, (IMP)axs_bannerModifyRequestIMP);
    }

    SEL sel2 = NSSelectorFromString(@"_postNotificationRequest:modal:completion:");
    Method m2 = class_getInstanceMethod(cls, sel2);
    if (m2) {
        g_axsBannerOrigPostInternal = method_getImplementation(m2);
        method_setImplementation(m2, (IMP)axs_bannerPostInternalIMP);
    }

    self.bannerHookInstalled = YES;
    [self axs_log:@"系统通知横幅 hook 安装完成：post=%d modify=%d _postInternal=%d。",
                  m1 != NULL, m1b != NULL, m2 != NULL];
}

// C replacement：postNotificationRequest:（单参）。先快照，再无条件放行原 IMP。
static void axs_bannerPostRequestIMP(id self, SEL _cmd, id request) {
    @try {
        [[AxsBtCallSpeakerLockUnlock shared] axs_handleBannerRequest:request
                                                         destination:self
                                                              source:@"postNotificationRequest:"];
    } @catch (__unused NSException *e) {}
    if (g_axsBannerOrigPostRequest) {
        ((void (*)(id, SEL, id))g_axsBannerOrigPostRequest)(self, _cmd, request);
    }
}

// C replacement：modifyNotificationRequest:（单参，通知更新/替换）。同样先快照后放行。
static void axs_bannerModifyRequestIMP(id self, SEL _cmd, id request) {
    @try {
        [[AxsBtCallSpeakerLockUnlock shared] axs_handleBannerRequest:request
                                                         destination:self
                                                              source:@"modifyNotificationRequest:"];
    } @catch (__unused NSException *e) {}
    if (g_axsBannerOrigPostModify) {
        ((void (*)(id, SEL, id))g_axsBannerOrigPostModify)(self, _cmd, request);
    }
}

// C replacement：_postNotificationRequest:modal:completion:（三参内部入口）。
static void axs_bannerPostInternalIMP(id self, SEL _cmd, id request, BOOL modal, id completion) {
    @try {
        [[AxsBtCallSpeakerLockUnlock shared] axs_handleBannerRequest:request
                                                         destination:self
                                                              source:@"_postNotificationRequest:"];
    } @catch (__unused NSException *e) {}
    if (g_axsBannerOrigPostInternal) {
        ((void (*)(id, SEL, id, BOOL, id))g_axsBannerOrigPostInternal)(self, _cmd, request, modal, completion);
    }
}

// 安全 KVC 取值（私有对象字段，任何异常都返回 nil，绝不影响系统横幅）。
- (id)axs_safeValue:(id)obj key:(NSString *)key {
    if (!obj || key.length == 0) return nil;
    @try {
        return [obj valueForKey:key];
    } @catch (__unused NSException *e) {
        return nil;
    }
}

- (NSString *)axs_stringValue:(id)obj key:(NSString *)key {
    id v = [self axs_safeValue:obj key:key];
    if ([v isKindOfClass:[NSString class]]) return v;
    if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v stringValue];
    return nil;
}

// 按 skill 2.24 实测优先级收集“全部”候选 bundleID（去重、保序）。
// 不能只取第一个非空值：sectionIdentifier 可能是通知聚合 section（非 com.tencent.xin），
// 而真实来源 bundleID 在 content/userNotification 等字段里，只取首个会被聚合 ID 遮蔽导致漏判。
- (NSArray<NSString *> *)axs_bannerBundleIDCandidatesFromRequest:(id)request {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    void (^add)(NSString *) = ^(NSString *v) {
        if ([v isKindOfClass:[NSString class]] && v.length && ![out containsObject:v]) {
            [out addObject:v];
        }
    };
    add([self axs_stringValue:request key:@"sectionIdentifier"]);
    add([self axs_stringValue:request key:@"bundleIdentifier"]);
    id content = [self axs_safeValue:request key:@"content"];
    add([self axs_stringValue:content key:@"bundleIdentifier"]);
    id section = [self axs_safeValue:request key:@"section"];
    add([self axs_stringValue:section key:@"identifier"]);
    id source = [self axs_safeValue:request key:@"source"];
    add([self axs_stringValue:source key:@"bundleIdentifier"]);
    id userNotif = [self axs_safeValue:request key:@"userNotification"];
    id req = [self axs_safeValue:userNotif key:@"request"];
    add([self axs_stringValue:req key:@"bundleIdentifier"]);
    id reqContent = [self axs_safeValue:req key:@"content"];
    add([self axs_stringValue:reqContent key:@"bundleIdentifier"]);
    return out;
}

// 第一个候选（仅用于日志展示）。
- (NSString *)axs_bannerBundleIDFromRequest:(id)request {
    return [self axs_bannerBundleIDCandidatesFromRequest:request].firstObject;
}

- (NSDictionary *)axs_bannerTextFromRequest:(id)request {
    NSMutableDictionary *r = [NSMutableDictionary dictionary];
    id content = [self axs_safeValue:request key:@"content"];
    NSString *title = [self axs_stringValue:content key:@"title"];
    NSString *message = [self axs_stringValue:content key:@"message"];
    if (message.length == 0) message = [self axs_stringValue:content key:@"body"];
    NSString *subtitle = [self axs_stringValue:content key:@"subtitle"];

    if (title.length == 0 || message.length == 0) {
        id userNotif = [self axs_safeValue:request key:@"userNotification"];
        id req = [self axs_safeValue:userNotif key:@"request"];
        id uc = [self axs_safeValue:req key:@"content"];
        if (title.length == 0) title = [self axs_stringValue:uc key:@"title"];
        if (message.length == 0) message = [self axs_stringValue:uc key:@"body"];
        if (subtitle.length == 0) subtitle = [self axs_stringValue:uc key:@"subtitle"];
    }
    r[@"title"] = title ?: @"";
    r[@"message"] = message ?: @"";
    r[@"subtitle"] = subtitle ?: @"";
    NSString *notifID = [self axs_stringValue:request key:@"notificationIdentifier"];
    if (notifID.length == 0) notifID = [self axs_stringValue:request key:@"identifier"];
    r[@"notifID"] = notifID ?: @"";
    return r;
}

// 识别“微信视频通话”系统通知横幅（截图实测文案：标题=来电人，正文=“邀请你视频通话”）。
- (BOOL)axs_isWeChatVideoCallBannerWithBundleID:(NSString *)bid
                                            title:(NSString *)title
                                          message:(NSString *)message
                                         subtitle:(NSString *)subtitle {
    NSString *text = [NSString stringWithFormat:@"%@ %@ %@", title ?: @"", message ?: @"", subtitle ?: @""];
    NSString *low = text.lowercaseString;
    BOOL isWX = [bid.lowercaseString containsString:@"tencent.xin"];
    // bundleID 取不到时，用微信视频通话固定强文案兜底（避免漏判）。
    BOOL strongText = ([low containsString:@"邀请你视频通话"] ||
                       [low containsString:@"视频通话邀请"] ||
                       ([low containsString:@"视频通话"] && [low containsString:@"邀请"]));
    if (!isWX && !strongText) return NO;

    BOOL video = ([low containsString:@"视频通话"] ||
                  [low containsString:@"视频邀请"] ||
                  [low containsString:@"邀请你视频"] ||
                  [low containsString:@"视频聊天"] ||
                  ([low containsString:@"视频"] &&
                   ([low containsString:@"邀请"] || [low containsString:@"通话"] ||
                    [low containsString:@"呼叫"] || [low containsString:@"来电"])) ||
                  ([low containsString:@"video"] &&
                   ([low containsString:@"call"] || [low containsString:@"invite"])));
    return video;
}

// hook 入口（可能在任意线程）：先同步提取不可变快照，再回主线程决策，绝不阻塞原 IMP。
- (void)axs_handleBannerRequest:(id)request destination:(id)dest source:(NSString *)source {
    if (!request) return;

    // 收集全部候选 bundleID（任一命中 tencent.xin 即认定微信，避免聚合 section 遮蔽）。
    NSArray<NSString *> *bids = [self axs_bannerBundleIDCandidatesFromRequest:request];
    BOOL hasWXBundle = NO;
    NSString *wxBundle = nil;
    for (NSString *candidate in bids) {
        if ([candidate.lowercaseString containsString:@"tencent.xin"]) {
            hasWXBundle = YES;
            wxBundle = candidate;
            break;
        }
    }

    // 快速路径：若已取到明确的 bundleID 且都不是微信，立即放行，零额外开销。
    if (bids.count > 0 && !hasWXBundle) {
        return;
    }

    NSDictionary *text = [self axs_bannerTextFromRequest:request];
    NSString *title = text[@"title"];
    NSString *message = text[@"message"];
    NSString *subtitle = text[@"subtitle"];
    NSString *notifID = text[@"notifID"];

    // bundleID 全空时，靠微信视频通话固定强文案兜底；有微信 bundleID 时仍需确认是“视频通话”而非普通消息。
    if (![self axs_isWeChatVideoCallBannerWithBundleID:wxBundle
                                                 title:title
                                               message:message
                                              subtitle:subtitle]) {
        // 有微信 bundleID 但文本不像视频通话（如普通微信消息），放行不弹卡。
        return;
    }

    NSString *bidForLog = wxBundle ?: (bids.firstObject ?: @"(bundleID缺失)");

    // destination 自带的权威认证/锁屏状态（简单 BOOL，可在当前线程读取快照）。
    BOOL destUILocked = -1;
    BOOL destAuthenticated = -1;
    @try {
        if ([dest respondsToSelector:@selector(_isUILocked)]) {
            destUILocked = ((BOOL (*)(id, SEL))objc_msgSend)(dest, @selector(_isUILocked));
        }
        if ([dest respondsToSelector:@selector(_isDeviceAuthenticated)]) {
            destAuthenticated = ((BOOL (*)(id, SEL))objc_msgSend)(dest, @selector(_isDeviceAuthenticated));
        }
    } @catch (__unused NSException *e) {}

    dispatch_async(dispatch_get_main_queue(), ^{
        [self axs_onWeChatVideoBannerWithBundleID:bidForLog
                                            title:title
                                          message:message
                                         subtitle:subtitle
                                           notifID:notifID
                                           source:source
                                     destUILocked:destUILocked
                                destAuthenticated:destAuthenticated];
    });
}

- (void)axs_onWeChatVideoBannerWithBundleID:(NSString *)bid
                                      title:(NSString *)title
                                    message:(NSString *)message
                                   subtitle:(NSString *)subtitle
                                     notifID:(NSString *)notifID
                                     source:(NSString *)source
                               destUILocked:(BOOL)destUILocked
                          destAuthenticated:(BOOL)destAuthenticated {
    if (![self axs_lockVideoEnabled]) {
        [self axs_log:@"[横幅] 命中微信视频通知但开关为关，不弹卡（仅记录）。bid=%@ title=%@", bid, title];
        return;
    }

    NSDictionary *signals = [self axs_collectLockSignals];
    NSString *reason = nil;
    BOOL robustLocked = [self axs_evaluateLockedWithSignals:signals reason:&reason];

    // 决策：destination 的“设备是否已认证”是系统权威信号（未认证=锁定），优先采用；
    // 取不到时回退多源判定。宽进：只要不是明确已解锁且在前台，就弹卡。
    BOOL shouldShow;
    if (destAuthenticated == 0) {
        shouldShow = YES;
    } else if (destAuthenticated == 1) {
        shouldShow = robustLocked;
    } else {
        shouldShow = robustLocked;
    }

    [self axs_log:@"[横幅] ★命中微信视频通话 source=%@ bid=%@ title=%@ message=%@ notifID=%@\n"
                  "  destUILocked=%d destAuthenticated=%d 多源锁定=%d（依据=%@）shouldShow=%d\n  信号=%@",
                  source, bid, title, message, notifID,
                  destUILocked, destAuthenticated, robustLocked, reason, shouldShow, signals];

    if (!shouldShow) {
        [self axs_log:@"[横幅] 设备已认证解锁，不弹锁屏卡片（用户可直接在微信接听）。"];
        return;
    }
    [self axs_dispatchIncomingWithCaller:title source:[NSString stringWithFormat:@"横幅:%@", source]];
}

#pragma mark - 微信视频来电 / 接听处理（Darwin 入口，主线程）

- (void)axs_handleWXVideoDarwin:(NSString *)name {
    BOOL isIncoming = [name isEqualToString:AxsLockVideoIncomingNotification];
    BOOL isAnswerDone = [name isEqualToString:AxsLockVideoAnswerDoneNotification];

    if (isAnswerDone) {
        [self axs_handleAnswerDone];
        return;
    }
    if (!isIncoming) return;

    // 3 秒去重，避免微信多次 post 造成重复弹卡/解锁尝试。
    NSDate *now = [NSDate date];
    NSDate *last = self.dedup[@"incoming"];
    if (last && [now timeIntervalSinceDate:last] < 3.0) {
        [self axs_log:@"收到微信视频来电信号但 3s 内已处理，去重跳过。"];
        return;
    }
    self.dedup[@"incoming"] = now;

    if (![self axs_lockVideoEnabled]) {
        [self axs_log:@"微信视频来电信号到达，但锁屏视频开关为关，不弹卡。"];
        return;
    }

    NSDictionary *signals = [self axs_collectLockSignals];
    NSString *reason = nil;
    BOOL locked = [self axs_evaluateLockedWithSignals:signals reason:&reason];
    BOOL hasPasscode = [AxsBtCallSpeakerPasscodeCrypto axs_hasPasscode];
    [self axs_log:@"收到微信视频来电信号（WX），多源锁定=%d（依据=%@），已配置密码=%d。\n  信号=%@",
                  locked, reason, hasPasscode, signals];

    if (!locked) {
        [self axs_log:@"[WX] 多源判定未锁定，不弹卡。若实际处于锁屏切换器/横幅过渡态，请回传本日志信号明细。"];
        return;
    }
    [self axs_dispatchIncomingWithCaller:nil source:@"微信信号"];
}

// 统一来电弹卡入口（横幅主源 / WX 兜底源汇聚）。
- (void)axs_dispatchIncomingWithCaller:(NSString *)caller source:(NSString *)source {
    // 卡片已显示：仅更新来电人，不重复创建。
    if (self.cardVisible && self.cardWindow) {
        [self axs_log:@"[%@] 卡片已在显示，更新来电人=%@（不重复创建）。", source, caller ?: @"(无)"];
        if (caller.length) {
            self.cardTitle = caller;
            [self axs_updateCardTextWithTitle:caller subtitle:@"邀请你视频通话"];
        }
        [self axs_scheduleCardAutoHide];
        return;
    }

    // 4s 内已弹过卡（横幅与 WX 双源可能几乎同时到达），跳过。
    NSDate *now = [NSDate date];
    if (self.lastCardShowDate && [now timeIntervalSinceDate:self.lastCardShowDate] < 4.0) {
        [self axs_log:@"[%@] 4s 内已弹卡，去重跳过。", source];
        return;
    }
    self.lastCardShowDate = now;
    self.lastIncomingDate = now;
    self.lastIncomingCaller = caller;

    NSString *displayTitle = caller.length ? caller : @"微信视频通话";
    NSString *displaySub = caller.length ? @"邀请你视频通话" : @"邀请你视频通话";
    [self axs_log:@"[%@] 弹出锁屏来电卡片：%@ / %@", source, displayTitle, displaySub];

    dispatch_async(dispatch_get_main_queue(), ^{
        [self axs_showCardWithTitle:displayTitle subtitle:displaySub];
    });
    dispatch_async(dispatch_get_main_queue(), ^{
        [self axs_dumpLockScreenHierarchyWithTag:[NSString stringWithFormat:@"来电:%@", source]];
    });
}

#pragma mark - 接听完成回执（WX -> SB）

- (void)axs_handleAnswerDone {
    [self axs_log:@"收到微信接听完成回执（answer-done），停止接听指令重发并收卡。"];
    [self axs_stopAcceptResend];
    self.unlockInProgress = NO;
    if (self.cardVisible) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self axs_hideCard];
        });
    }
}

#pragma mark - 锁屏卡片 UI

- (UIWindowScene *)axs_currentWindowScene {
    @try {
        UIWindow *keyWindow = nil;
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            UIWindowScene *ws = (UIWindowScene *)scene;
            if (ws.keyWindow) { keyWindow = ws.keyWindow; break; }
            for (UIWindow *w in ws.windows) {
                if (w.isKeyWindow) { keyWindow = w; break; }
            }
            if (keyWindow) break;
        }
        if (keyWindow.windowScene) return keyWindow.windowScene;

        UIWindowScene *fallback = nil;
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) {
                UIWindowScene *ws = (UIWindowScene *)scene;
                if (ws.activationState == UISceneActivationStateForegroundActive) return ws;
                if (!fallback) fallback = ws;
            }
        }
        return fallback;
    } @catch (__unused NSException *e) {
        return nil;
    }
}

- (void)axs_showCardWithTitle:(NSString *)title subtitle:(NSString *)subtitle {
    if (self.cardVisible && self.cardWindow) {
        self.cardTitle = title;
        self.cardSubtitle = subtitle;
        [self axs_updateCardTextWithTitle:title subtitle:subtitle];
        [self axs_scheduleCardAutoHide];
        return;
    }

    UIWindowScene *scene = [self axs_currentWindowScene];
    if (!scene) {
        [self axs_log:@"⚠️ 无法获取 UIWindowScene，卡片无法显示（不影响解锁逻辑）。"];
        return;
    }

    CGRect bounds = [UIScreen mainScreen].bounds;
    if (bounds.size.width <= 0.0 || bounds.size.height <= 0.0) {
        bounds = CGRectMake(0, 0, 390.0, 844.0); // 极端情况下 SB 取屏失败的兜底尺寸
    }
    CGFloat cardW = MIN(CGRectGetWidth(bounds) - 32.0, 380.0);
    CGFloat cardH = 176.0;
    CGFloat cardX = (CGRectGetWidth(bounds) - cardW) / 2.0;
    // 放在“大时钟”与“系统通知横幅”之间的空白区（实测 iPhone13 截图：大时钟底约 0.25H、
    // 微信横幅顶约 0.65H），卡片中心约 0.45H，避免压住系统横幅而挡住用户点系统通知兜底。
    CGFloat cardY = CGRectGetHeight(bounds) * 0.45 - cardH / 2.0;
    if (cardY < 90.0) cardY = 90.0;
    // 底部留出系统通知横幅 + home 指示条空间，防止卡片下沿压到电话/微信系统横幅。
    CGFloat maxCardY = CGRectGetHeight(bounds) - 128.0 - cardH;
    if (cardY > maxCardY) cardY = maxCardY;

    AxsLockVideoCardWindow *window = [[AxsLockVideoCardWindow alloc] initWithWindowScene:scene];
    window.frame = bounds;
    window.windowLevel = kAxsCardWindowLevel;
    window.backgroundColor = [UIColor clearColor];
    window.userInteractionEnabled = YES;

    UIViewController *rootVC = [[UIViewController alloc] init];
    rootVC.view.backgroundColor = [UIColor clearColor];
    rootVC.view.userInteractionEnabled = YES;
    window.rootViewController = rootVC;

    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(cardX, cardY, cardW, cardH)];
    card.backgroundColor = [UIColor colorWithWhite:0.10 alpha:0.96];
    card.layer.cornerRadius = 22.0;
    card.layer.masksToBounds = YES;
    card.layer.borderWidth = 0.5;
    card.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.12].CGColor;
    card.alpha = 0.0;
    [rootVC.view addSubview:card];
    window.axs_cardContainer = card;

    // 微信图标（绿色圆角方块 + 白色“微信”，避免依赖微信 bundle 资源）。
    UIView *icon = [[UIView alloc] initWithFrame:CGRectMake(18, 18, 46, 46)];
    icon.backgroundColor = [UIColor colorWithRed:0.07 green:0.76 blue:0.39 alpha:1.0]; // #07C160
    icon.layer.cornerRadius = 12.0;
    icon.layer.masksToBounds = YES;
    UILabel *iconLabel = [[UILabel alloc] initWithFrame:icon.bounds];
    iconLabel.text = @"微信";
    iconLabel.textColor = [UIColor whiteColor];
    iconLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    iconLabel.textAlignment = NSTextAlignmentCenter;
    [icon addSubview:iconLabel];
    [card addSubview:icon];

    UILabel *titleLabel = [[UILabel alloc] initWithFrame:CGRectMake(76, 20, cardW - 94, 24)];
    titleLabel.text = title;
    titleLabel.textColor = [UIColor whiteColor];
    titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    titleLabel.adjustsFontSizeToFitWidth = YES;
    titleLabel.minimumScaleFactor = 0.8;
    [card addSubview:titleLabel];
    self.cardTitleLabel = titleLabel;

    UILabel *subLabel = [[UILabel alloc] initWithFrame:CGRectMake(76, 48, cardW - 94, 18)];
    subLabel.text = subtitle;
    subLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.55];
    subLabel.font = [UIFont systemFontOfSize:13];
    [card addSubview:subLabel];
    self.cardSubtitleLabel = subLabel;

    UILabel *status = [[UILabel alloc] initWithFrame:CGRectMake(18, 76, cardW - 36, 16)];
    status.textColor = [UIColor colorWithWhite:1.0 alpha:0.75];
    status.font = [UIFont systemFontOfSize:12];
    status.text = @"";
    status.hidden = YES;
    [card addSubview:status];
    self.cardStatusLabel = status;

    CGFloat btnY = cardH - 58.0;
    CGFloat btnH = 42.0;
    CGFloat btnW = (cardW - 36.0 - 12.0) / 2.0;

    UIButton *accept = [UIButton buttonWithType:UIButtonTypeSystem];
    accept.frame = CGRectMake(18, btnY, btnW, btnH);
    [accept setTitle:@"接听" forState:UIControlStateNormal];
    [accept setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    accept.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    accept.backgroundColor = [UIColor colorWithRed:0.07 green:0.76 blue:0.39 alpha:1.0];
    accept.layer.cornerRadius = 12.0;
    accept.layer.masksToBounds = YES;
    [accept addTarget:self action:@selector(axs_cardAcceptTapped) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:accept];
    self.cardAcceptButton = accept;

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.frame = CGRectMake(18 + btnW + 12.0, btnY, btnW, btnH);
    [close setTitle:@"关闭" forState:UIControlStateNormal];
    [close setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
    close.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
    close.layer.cornerRadius = 12.0;
    close.layer.masksToBounds = YES;
    [close addTarget:self action:@selector(axs_cardCloseTapped) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:close];
    self.cardCloseButton = close;

    self.cardWindow = window;
    self.cardContainer = card;
    self.cardTitle = title;
    self.cardSubtitle = subtitle;
    self.cardVisible = YES;

    window.hidden = NO;
    [UIView animateWithDuration:0.22 animations:^{
        card.alpha = 1.0;
    }];

    [self axs_log:@"锁屏来电卡片已显示（level=%.0f，frame=%@，来电人=%@）。",
                  kAxsCardWindowLevel, NSStringFromCGRect(card.frame), title];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self axs_dumpWindowListWithTag:@"卡片显示后"];
    });
    [self axs_scheduleCardAutoHide];
}

- (void)axs_updateCardTextWithTitle:(NSString *)title subtitle:(NSString *)subtitle {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (title.length) self.cardTitleLabel.text = title;
        if (subtitle.length) self.cardSubtitleLabel.text = subtitle;
    });
}

- (void)axs_setCardStatus:(NSString *)status busy:(BOOL)busy {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.cardStatusLabel.text = status ?: @"";
        self.cardStatusLabel.hidden = (status.length == 0);
        self.cardAcceptButton.enabled = !busy;
        self.cardCloseButton.enabled = !busy;
        self.cardAcceptButton.alpha = busy ? 0.6 : 1.0;
        self.cardCloseButton.alpha = busy ? 0.6 : 1.0;
    });
}

- (void)axs_scheduleCardAutoHide {
    [self axs_cancelCardAutoHide];
    __weak typeof(self) weakSelf = self;
    dispatch_block_t block = dispatch_block_create(0, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        if (strongSelf.cardVisible && !strongSelf.unlockInProgress) {
            [strongSelf axs_log:@"卡片显示超过 %.0fs 无操作，自动隐藏。", kAxsCardAutoHideInterval];
            [strongSelf axs_hideCard];
        }
    });
    self.cardTimeoutBlock = block;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kAxsCardAutoHideInterval * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), block);
}

- (void)axs_cancelCardAutoHide {
    if (self.cardTimeoutBlock) {
        dispatch_block_cancel(self.cardTimeoutBlock);
        self.cardTimeoutBlock = nil;
    }
}

- (void)axs_hideCard {
    [self axs_cancelCardAutoHide];
    AxsLockVideoCardWindow *window = self.cardWindow;
    UIView *card = self.cardContainer;
    self.cardVisible = NO;
    self.cardWindow = nil;
    self.cardContainer = nil;
    self.cardTitleLabel = nil;
    self.cardSubtitleLabel = nil;
    self.cardStatusLabel = nil;
    self.cardAcceptButton = nil;
    self.cardCloseButton = nil;
    if (!window) return;
    [UIView animateWithDuration:0.18 animations:^{
        card.alpha = 0.0;
    } completion:^(__unused BOOL finished) {
        window.hidden = YES;
        window.rootViewController = nil;
    }];
}

#pragma mark - 卡片按钮动作

- (void)axs_cardCloseTapped {
    [self axs_log:@"用户点卡片“关闭”，收起卡片（不影响系统通知与来电）。"];
    [self axs_hideCard];
}

- (void)axs_cardAcceptTapped {
    if (self.unlockInProgress) {
        [self axs_log:@"解锁流程进行中，忽略重复点击。"];
        return;
    }
    [self axs_log:@"用户点卡片“接听”，开始自动解锁流程。"];
    [self axs_cancelCardAutoHide];

    if (![AxsBtCallSpeakerPasscodeCrypto axs_hasPasscode]) {
        [self axs_setCardStatus:@"未绑定锁屏密码，请先到设置中绑定" busy:NO];
        [self axs_log:@"卡片接听：未配置有效密码。\n  诊断=%@\n  解密诊断=%@",
                      [AxsBtCallSpeakerPasscodeCrypto axs_diagnosticInfo],
                      [AxsBtCallSpeakerPasscodeCrypto axs_lastDecryptDiagnostic]];
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakSelf axs_setCardStatus:@"" busy:NO];
        });
        [self axs_scheduleCardAutoHide];
        return;
    }

    self.unlockInProgress = YES;
    [self axs_setCardStatus:@"正在解锁…" busy:YES];

    __weak typeof(self) weakSelf = self;
    [self axs_performUnlockWithCompletion:^(BOOL success, NSInteger code) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        if (success) {
            [strongSelf axs_log:@"自动解锁成功（code=%ld），拉起微信并开始重发接听指令。", (long)code];
            [strongSelf axs_setCardStatus:@"解锁成功，正在接听…" busy:YES];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [strongSelf axs_launchWeChat];
            });
            [strongSelf axs_startAcceptResend];
            // 兜底：重发窗口结束后若仍未收到回执，收卡并解除 busy，避免卡片常驻。
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (strongSelf.cardVisible) {
                    [strongSelf axs_log:@"[接听指令] 15s 兜底收卡（未收到 answer-done）。"];
                    [strongSelf axs_stopAcceptResend];
                    strongSelf.unlockInProgress = NO;
                    [strongSelf axs_hideCard];
                }
            });
        } else {
            [strongSelf axs_log:@"自动解锁失败（code=%ld），不重复尝试密码，提示用户手动解锁。", (long)code];
            [strongSelf axs_setCardStatus:@"解锁失败，请手动解锁后接听" busy:NO];
            strongSelf.unlockInProgress = NO;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (strongSelf.cardVisible && !strongSelf.unlockInProgress) [strongSelf axs_hideCard];
            });
        }
    }];
}

#pragma mark - 接听指令重发（SB -> WX，直到收到 answer-done）

- (void)axs_startAcceptResend {
    [self axs_stopAcceptResend];
    self.acceptResendToken += 1;
    NSInteger token = self.acceptResendToken;
    self.acceptResendCount = 0;

    __weak typeof(self) weakSelf = self;
    __block void (^send)(void) = nil;
    void (^sendInner)(void) = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || strongSelf.acceptResendToken != token) return;
        strongSelf.acceptResendCount += 1;
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge CFStringRef)AxsLockVideoAcceptNotification, NULL, NULL, TRUE);
        [strongSelf axs_log:@"[接听指令] 第 %ld/%ld 次发送 lock-video-accept。",
                          (long)strongSelf.acceptResendCount, (long)kAxsAcceptResendMax];
        if (strongSelf.acceptResendCount >= kAxsAcceptResendMax) {
            [strongSelf axs_log:@"[接听指令] 已达最大重发次数，停止（若微信仍未接听，请手动操作）。"];
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kAxsAcceptResendInterval * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), send);
    };
    send = sendInner;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), send);
}

- (void)axs_stopAcceptResend {
    // 递增 token 使在途递归 block 下次执行时自行退出。
    self.acceptResendToken += 1;
}

#pragma mark - 自动解锁（核心，严格校验 + 不打印密码）

- (void)axs_performUnlockWithCompletion:(void (^)(BOOL success, NSInteger code))completion {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self axs_performUnlockWithCompletion:completion];
        });
        return;
    }

    @try {
        if (![AxsBtCallSpeakerPasscodeCrypto axs_hasPasscode]) {
            [self axs_log:@"[解锁] 未配置有效密码，跳过。\n  诊断=%@\n  解密诊断=%@",
                          [AxsBtCallSpeakerPasscodeCrypto axs_diagnosticInfo],
                          [AxsBtCallSpeakerPasscodeCrypto axs_lastDecryptDiagnostic]];
            if (completion) completion(NO, -1);
            return;
        }
        NSString *passcode = [AxsBtCallSpeakerPasscodeCrypto axs_storedPasscode];
        if (passcode.length == 0) {
            [self axs_log:@"[解锁] 密码解密为空（密文损坏/密钥不匹配/明文不合理），不尝试任何密码。\n  诊断=%@\n  解密诊断=%@",
                          [AxsBtCallSpeakerPasscodeCrypto axs_diagnosticInfo],
                          [AxsBtCallSpeakerPasscodeCrypto axs_lastDecryptDiagnostic]];
            if (completion) completion(NO, -1);
            return;
        }
        [self axs_log:@"[解锁] 开始尝试（密码长度=%lu，内容已脱敏）。\n  密钥诊断=%@",
                      (unsigned long)passcode.length,
                      [AxsBtCallSpeakerPasscodeCrypto axs_diagnosticInfo]];

        Class cls = NSClassFromString(@"SBLockScreenManager");
        if (!cls) {
            [self axs_log:@"[解锁] SBLockScreenManager 不存在。"];
            if (completion) completion(NO, -1);
            return;
        }
        id mgr = nil;
        if ([cls respondsToSelector:@selector(sharedInstance)]) {
            mgr = ((id (*)(id, SEL))objc_msgSend)(cls, @selector(sharedInstance));
        }
        if (!mgr) {
            [self axs_log:@"[解锁] sharedInstance 返回 nil。"];
            if (completion) completion(NO, -1);
            return;
        }

        NSDictionary *before = [self axs_collectLockSignals];
        [self axs_log:@"[解锁] 解锁前信号=%@", before];

        // 若密码键盘未弹出，先唤起（部分 iOS17 状态下直接调用内部解锁 API 可能不生效），
        // 等待 0.45s 让密码 UI 就绪后再尝试；只唤起一次，不重复输入密码。
        BOOL passVisible = [self axs_signalBool:before key:@"passcodeVisible" def:NO] ||
                           [self axs_signalBool:before key:@"transientPasscode" def:NO];
        __weak typeof(self) weakSelf = self;
        void (^doAttempt)(void) = ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf axs_attemptUnlockOnManager:mgr passcode:passcode completion:completion];
        };

        SEL setVisSel = NSSelectorFromString(@"_setPasscodeVisible:animated:");
        if (!passVisible && [mgr respondsToSelector:setVisSel]) {
            BOOL setOk = ((BOOL (*)(id, SEL, BOOL, BOOL))objc_msgSend)(mgr, setVisSel, YES, NO);
            [self axs_log:@"[解锁] 密码键盘未显示，已调用 _setPasscodeVisible:YES 返回=%d，0.45s 后尝试解锁。", setOk];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), doAttempt);
        } else {
            doAttempt();
        }
    } @catch (NSException *e) {
        [self axs_log:@"[解锁] 异常(已捕获，不影响系统)：%@ reason=%@", e.class, e.reason];
        if (completion) completion(NO, 0);
    }
}

- (void)axs_attemptUnlockOnManager:(id)mgr
                          passcode:(NSString *)passcode
                        completion:(void (^)(BOOL, NSInteger))completion {
    SEL selBool = NSSelectorFromString(@"_attemptUnlockWithPasscode:finishUIUnlock:");
    BOOL apiReturnedYES = NO;
    BOOL apiCalled = NO;

    if ([mgr respondsToSelector:selBool]) {
        apiCalled = YES;
        apiReturnedYES = ((BOOL (*)(id, SEL, id, BOOL))objc_msgSend)(mgr, selBool, passcode, YES);
        self.lastUnlockSucceeded = apiReturnedYES;
        [self axs_log:@"[解锁] _attemptUnlockWithPasscode:finishUIUnlock: 同步返回=%d。", apiReturnedYES];
    } else {
        SEL selVoid = @selector(attemptUnlockWithPasscode:);
        if ([mgr respondsToSelector:selVoid]) {
            apiCalled = YES;
            ((void (*)(id, SEL, id))objc_msgSend)(mgr, selVoid, passcode);
            [self axs_log:@"[解锁] 已调用 void 版 attemptUnlockWithPasscode:，靠轮询确认。"];
        }
    }

    if (!apiCalled) {
        [self axs_log:@"[解锁] 真机上无可用解锁 API。"];
        if (completion) completion(NO, -1);
        return;
    }

    __block NSInteger ticks = 0;
    NSInteger maxTicks = (NSInteger)(kAxsUnlockWaitTimeout / kAxsUnlockPollInterval);
    __weak typeof(self) weakSelf = self;
    __block void (^poll)(void) = nil;
    void (^pollInner)(void) = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        ticks++;
        NSDictionary *s = [strongSelf axs_collectLockSignals];
        BOOL unlocked = [strongSelf axs_isDeviceUnlockedRobustWithSignals:s];
        if (unlocked) {
            [strongSelf axs_log:@"[解锁] 轮询第 %ld 次确认已解锁（多源一致）。", (long)ticks];
            [strongSelf axs_postUnlockResult:YES];
            if (completion) completion(YES, 1);
            return;
        }
        // 同步返回 NO 时只给 1.6s 异步窗口，避免长时间等待；绝不重复提交密码（避免失败计数）。
        if (!apiReturnedYES && ticks >= 8) {
            [strongSelf axs_log:@"[解锁] 同步返回 NO 且 1.6s 后仍锁定，判定失败（不重试密码）。信号=%@", s];
            [strongSelf axs_postUnlockResult:NO];
            if (completion) completion(NO, 0);
            return;
        }
        if (ticks >= maxTicks) {
            [strongSelf axs_log:@"[解锁] 轮询 %ld 次（%.1fs）后仍锁定；API 同步返回=%d。信号=%@",
                               (long)ticks, kAxsUnlockWaitTimeout, apiReturnedYES, s];
            [strongSelf axs_postUnlockResult:NO];
            if (completion) completion(NO, 0);
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kAxsUnlockPollInterval * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), poll);
    };
    poll = pollInner;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kAxsUnlockPollInterval * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), poll);
}

/// 兼容旧接口：同步尝试一次解锁并返回结果码（供 .h 声明与潜在外部调用）。
- (NSInteger)axs_attemptUnlockWithReason:(NSString *)reason {
    @try {
        if (![AxsBtCallSpeakerPasscodeCrypto axs_hasPasscode]) {
            [self axs_log:@"[解锁] 未配置锁屏密码，跳过（reason=%@）。", reason];
            return -1;
        }
        NSString *passcode = [AxsBtCallSpeakerPasscodeCrypto axs_storedPasscode];
        if (passcode.length == 0) return -1;

        Class cls = NSClassFromString(@"SBLockScreenManager");
        if (!cls) return -1;
        id mgr = [cls respondsToSelector:@selector(sharedInstance)]
            ? ((id (*)(id, SEL))objc_msgSend)(cls, @selector(sharedInstance)) : nil;
        if (!mgr) return -1;

        SEL selBool = NSSelectorFromString(@"_attemptUnlockWithPasscode:finishUIUnlock:");
        if ([mgr respondsToSelector:selBool]) {
            BOOL ok = ((BOOL (*)(id, SEL, id, BOOL))objc_msgSend)(mgr, selBool, passcode, YES);
            self.lastUnlockSucceeded = ok;
            [self axs_log:@"[解锁] 旧接口 _attemptUnlock 返回=%d（reason=%@）。", ok, reason];
            return ok ? 1 : 0;
        }
        SEL selVoid = NSSelectorFromString(@"attemptUnlockWithPasscode:");
        if ([mgr respondsToSelector:selVoid]) {
            ((void (*)(id, SEL, id))objc_msgSend)(mgr, selVoid, passcode);
            return 1;
        }
        return -1;
    } @catch (__unused NSException *e) {
        return 0;
    }
}

- (void)axs_postUnlockResult:(BOOL)success {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)AxsLockUnlockResultNotification, NULL, NULL, TRUE);
    [self axs_log:@"[解锁] 结果通知已 post：success=%d。", success];
}

#pragma mark - 解锁后拉起微信（多重兜底，全部动态调用 + @try）

- (void)axs_launchWeChat {
    // 1) LSApplicationWorkspace（最标准的启动 App 方式，SB 进程可用）。
    @try {
        Class wsCls = NSClassFromString(@"LSApplicationWorkspace");
        if (!wsCls) {
            dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_NOW);
            wsCls = NSClassFromString(@"LSApplicationWorkspace");
        }
        if (wsCls && [wsCls respondsToSelector:@selector(defaultWorkspace)]) {
            id ws = ((id (*)(id, SEL))objc_msgSend)(wsCls, @selector(defaultWorkspace));
            if (ws) {
                SEL sel = NSSelectorFromString(@"openApplicationWithBundleID:");
                if ([ws respondsToSelector:sel]) {
                    BOOL ok = ((BOOL (*)(id, SEL, id))objc_msgSend)(ws, sel, @"com.tencent.xin");
                    [self axs_log:@"[拉起微信] LSApplicationWorkspace openApplicationWithBundleID 返回=%d。", ok];
                    if (ok) return;
                }
                SEL sel2 = NSSelectorFromString(@"openApplicationWithBundleID:withOptions:completionHandler:");
                if ([ws respondsToSelector:sel2]) {
                    void (^completion)(NSError *) = ^(__unused NSError *err) {};
                    ((void (*)(id, SEL, id, id, id))objc_msgSend)(ws, sel2, @"com.tencent.xin", nil, completion);
                    [self axs_log:@"[拉起微信] 已调用 openApplicationWithBundleID:withOptions:completionHandler:。"];
                    return;
                }
            }
        }
    } @catch (NSException *e) {
        [self axs_log:@"[拉起微信] LSApplicationWorkspace 异常：%@", e.reason];
    }

    // 2) SBApplicationController（SpringBoard 私有，SB 进程一定有）。
    @try {
        Class sbAppCtrl = NSClassFromString(@"SBApplicationController");
        if (sbAppCtrl && [sbAppCtrl respondsToSelector:@selector(sharedInstance)]) {
            id ctrl = ((id (*)(id, SEL))objc_msgSend)(sbAppCtrl, @selector(sharedInstance));
            if (ctrl) {
                SEL selApp = NSSelectorFromString(@"applicationWithBundleIdentifier:");
                if ([ctrl respondsToSelector:selApp]) {
                    id app = ((id (*)(id, SEL, id))objc_msgSend)(ctrl, selApp, @"com.tencent.xin");
                    if (app) {
                        SEL launchSel = NSSelectorFromString(@"launch");
                        if ([app respondsToSelector:launchSel]) {
                            BOOL ok = ((BOOL (*)(id, SEL))objc_msgSend)(app, launchSel);
                            [self axs_log:@"[拉起微信] SBApplication launch 返回=%d。", ok];
                            if (ok) return;
                        }
                        SEL launchOpt = NSSelectorFromString(@"launchWithOptions:");
                        if ([app respondsToSelector:launchOpt]) {
                            ((void (*)(id, SEL, id))objc_msgSend)(app, launchOpt, nil);
                            [self axs_log:@"[拉起微信] 已调用 SBApplication launchWithOptions:。"];
                            return;
                        }
                    }
                }
            }
        }
    } @catch (NSException *e) {
        [self axs_log:@"[拉起微信] SBApplicationController 异常：%@", e.reason];
    }

    // 3) UIApplication openURL weixin://（最公开的兜底）。
    @try {
        NSURL *url = [NSURL URLWithString:@"weixin://"];
        if (url && [[UIApplication sharedApplication] canOpenURL:url]) {
            [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:^(BOOL success) {
                [self axs_log:@"[拉起微信] openURL weixin:// completion success=%d。", success];
            }];
            [self axs_log:@"[拉起微信] 已调用 openURL weixin://。"];
            return;
        }
        [self axs_log:@"[拉起微信] 所有方式均不可用（canOpenURL=0 或类缺失）。"];
    } @catch (NSException *e) {
        [self axs_log:@"[拉起微信] openURL 异常：%@", e.reason];
    }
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

        [self axs_dumpWindowListWithTag:tag];
    } @catch (NSException *e) {
        [self axs_log:@"[UI层级][%@] dump 异常：%@ reason=%@", tag, e.class, e.reason];
    }
}

- (void)axs_dumpWindowListWithTag:(NSString *)tag {
    @try {
        NSMutableString *wins = [NSMutableString stringWithFormat:@"[UI层级][%@] 全部 window：\n", tag];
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
    } @catch (__unused NSException *e) {}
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
