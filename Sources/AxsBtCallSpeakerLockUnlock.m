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

// 卡片 window 层级：必须高于锁屏 SBCoverSheetWindow(1050)/状态栏(1070)，
// 又低于系统 alert SBAlertItemWindow(2000)，保证卡片在锁屏最上层可见且不压过系统密码错误弹窗。
static const CGFloat kAxsCardWindowLevel = 1999.0;
// 来电卡片自动隐藏时长（秒），避免无人操作时常驻。
static const NSTimeInterval kAxsCardAutoHideInterval = 30.0;
// 解锁后等待 isUILocked 变 NO 的最长时间与轮询间隔。
static const NSTimeInterval kAxsUnlockWaitTimeout = 4.0;
static const NSTimeInterval kAxsUnlockPollInterval = 0.2;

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
@property (nonatomic, assign) BOOL darwinLocked;      // 由 lockstate 维护
@property (nonatomic, assign) BOOL lastUnlockSucceeded;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDate *> *dedup;

// 锁屏卡片
@property (nonatomic, strong) AxsLockVideoCardWindow *cardWindow;
@property (nonatomic, strong) UIView *cardContainer;
@property (nonatomic, strong) UILabel *cardStatusLabel;
@property (nonatomic, strong) UIButton *cardAcceptButton;
@property (nonatomic, strong) UIButton *cardCloseButton;
@property (nonatomic, assign) BOOL cardVisible;
@property (nonatomic, assign) BOOL unlockInProgress;
@property (nonatomic, copy) NSString *cardTitle;
@property (nonatomic, copy) NSString *cardSubtitle;
@property (nonatomic, strong) NSDate *lastIncomingDate;
@property (nonatomic, copy) dispatch_block_t cardTimeoutBlock;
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

    [self axs_log:@"锁屏解锁模块启动（1.7.0-41 卡片闭环版）。"];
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
            // 用户手动解锁（非本插件解锁流程）时，收起仍在显示的来电卡片。
            if (self.cardVisible && !self.unlockInProgress) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self axs_hideCard];
                });
            }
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

    // 3 秒去重，避免微信多次 post 造成重复弹卡/解锁尝试。
    NSString *dedupKey = isIncoming ? @"incoming" : @"accept";
    NSDate *now = [NSDate date];
    NSDate *last = self.dedup[dedupKey];
    if (last && [now timeIntervalSinceDate:last] < 3.0) {
        [self axs_log:@"收到 %@ 但 3s 内已处理，去重跳过。", isIncoming ? @"视频来电" : @"接听"];
        return;
    }
    self.dedup[dedupKey] = now;

    BOOL locked = [self axs_isLocked];
    BOOL hasPasscode = [AxsBtCallSpeakerPasscodeCrypto axs_hasPasscode];
    [self axs_log:@"收到微信%@信号，当前锁屏=%d，已配置密码=%d。",
                  isIncoming ? @"视频来电" : @"接听", locked, hasPasscode];

    if (isIncoming) {
        // 来电瞬间 dump 锁屏 UI，看清是微信自绘全屏还是系统通知。
        dispatch_async(dispatch_get_main_queue(), ^{
            [self axs_dumpLockScreenHierarchyWithTag:@"微信视频来电"];
        });

        // 开关门控：Manager 仅在开关开启时启动本模块，这里再实时读一次，运行时关闭则不弹卡。
        BOOL enabled = NO;
        @try {
            NSDictionary *prefs = axs_btcallspeaker_readPreferences();
            id v = prefs[@"lockVideoAutoAnswer"];
            if ([v isKindOfClass:[NSNumber class]]) enabled = [v boolValue];
        } @catch (__unused NSException *e) {}
        if (!enabled) {
            [self axs_log:@"锁屏视频开关当前为关，不弹卡片（仅记录）。"];
            return;
        }
        if (!locked) {
            [self axs_log:@"来电时设备未锁屏，不弹锁屏卡片（用户可直接在微信接听）。"];
            return;
        }

        // 锁屏且开启：弹自定义来电卡片（卡片外触摸穿透，不影响系统通知与滑动）。
        self.lastIncomingDate = now;
        dispatch_async(dispatch_get_main_queue(), ^{
            [self axs_showCardWithTitle:@"微信视频通话" subtitle:@"邀请你视频通话"];
        });
        return;
    }

    if (isAccept) {
        // 该 Darwin 来自“用户手动在微信里点了接听”（WX 观察 hook 上报），
        // 或本插件解锁后主动 post 的接听指令回环（WX 自动接听期间会抑制回环，正常不会到这）。
        // 若卡片还在，说明用户已手动解锁并接听，收起卡片即可，不再重复解锁。
        if (self.cardVisible) {
            [self axs_log:@"收到接听信号且卡片仍在，判定用户已手动接听，收起卡片。"];
            dispatch_async(dispatch_get_main_queue(), ^{
                [self axs_hideCard];
            });
        } else {
            [self axs_log:@"收到接听信号（卡片未显示），无需处理。"];
        }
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
    // 已显示则只更新文案，不重复创建。
    if (self.cardVisible && self.cardWindow) {
        self.cardTitle = title;
        self.cardSubtitle = subtitle;
        [self axs_updateCardText];
        [self axs_scheduleCardAutoHide];
        return;
    }

    UIWindowScene *scene = [self axs_currentWindowScene];
    if (!scene) {
        [self axs_log:@"⚠️ 无法获取 UIWindowScene，卡片无法显示（不影响解锁逻辑）。"];
        return;
    }

    CGRect bounds = [UIScreen mainScreen].bounds;
    CGFloat cardW = MIN(CGRectGetWidth(bounds) - 32.0, 380.0);
    CGFloat cardH = 176.0;
    CGFloat cardX = (CGRectGetWidth(bounds) - cardW) / 2.0;
    // 放在屏幕中下部、系统锁屏通知横幅（iOS17 约在 0.72H）上方，避免完全遮挡系统横幅兜底。
    CGFloat cardY = CGRectGetHeight(bounds) * 0.54 - cardH / 2.0;
    if (cardY < 80.0) cardY = 80.0;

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

    UILabel *subLabel = [[UILabel alloc] initWithFrame:CGRectMake(76, 48, cardW - 94, 18)];
    subLabel.text = subtitle;
    subLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.55];
    subLabel.font = [UIFont systemFontOfSize:13];
    [card addSubview:subLabel];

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

    [self axs_log:@"锁屏来电卡片已显示（level=%.0f，frame=%@）。", kAxsCardWindowLevel, NSStringFromCGRect(card.frame)];
    // 显示后 dump 一次 window 列表，确认卡片 window 真正加入且未被遮挡。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self axs_dumpWindowListWithTag:@"卡片显示后"];
    });
    [self axs_scheduleCardAutoHide];
}

- (void)axs_updateCardText {
    // 标题/副标题在创建时已设置；这里预留动态更新（来电人等）。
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
        [self axs_log:@"卡片接听：未配置密码，提示用户先绑定。"];
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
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
            [strongSelf axs_log:@"自动解锁成功（code=%ld），准备拉起微信并发送接听指令。", (long)code];
            [strongSelf axs_setCardStatus:@"解锁成功，正在接听…" busy:YES];
            // 解锁动画/微信唤起需要一点时间：先拉起微信，再延迟发接听 Darwin。
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [strongSelf axs_launchWeChat];
            });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.1 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [strongSelf axs_log:@"向微信进程发送接听指令（lock-video-accept）。"];
                CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                    (__bridge CFStringRef)AxsLockVideoAcceptNotification, NULL, NULL, TRUE);
                [strongSelf axs_hideCard];
                strongSelf.unlockInProgress = NO;
            });
        } else {
            [strongSelf axs_log:@"自动解锁失败（code=%ld），不重复尝试密码，提示用户手动解锁。", (long)code];
            [strongSelf axs_setCardStatus:@"解锁失败，请手动解锁后接听" busy:NO];
            strongSelf.unlockInProgress = NO;
            // 失败后保留卡片 4s 再自动隐藏，给用户看提示；不重新调解锁 API（避免失败计数）。
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (strongSelf.cardVisible && !strongSelf.unlockInProgress) [strongSelf axs_hideCard];
            });
        }
    }];
}

#pragma mark - 自动解锁（核心，严格校验 + 不打印密码）

/// 主线程执行：调用系统私有解锁 API，并轮询 isUILocked 确认结果。
/// completion 在主线程回调；success=YES 表示已确认解锁。
- (void)axs_performUnlockWithCompletion:(void (^)(BOOL success, NSInteger code))completion {
    // 解锁涉及锁屏 UI，必须在主线程。
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self axs_performUnlockWithCompletion:completion];
        });
        return;
    }

    @try {
        if (![AxsBtCallSpeakerPasscodeCrypto axs_hasPasscode]) {
            [self axs_log:@"[解锁] 未配置锁屏密码，跳过。"];
            if (completion) completion(NO, -1);
            return;
        }
        NSString *passcode = [AxsBtCallSpeakerPasscodeCrypto axs_storedPasscode];
        if (passcode.length == 0) {
            [self axs_log:@"[解锁] 密码解密为空（密文损坏或设备不匹配），不尝试任何密码。"];
            if (completion) completion(NO, -1);
            return;
        }
        [self axs_log:@"[解锁] 开始尝试（密码长度=%lu，内容已脱敏）。", (unsigned long)passcode.length];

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

        // 优先用带返回值的内部方法 _attemptUnlockWithPasscode:finishUIUnlock:（bool 可判成败）。
        SEL selBool = NSSelectorFromString(@"_attemptUnlockWithPasscode:finishUIUnlock:");
        BOOL apiReturnedYES = NO;
        BOOL apiCalled = NO;
        if ([mgr respondsToSelector:selBool]) {
            apiCalled = YES;
            BOOL ok = ((BOOL (*)(id, SEL, id, BOOL))objc_msgSend)(mgr, selBool, passcode, YES);
            apiReturnedYES = ok;
            self.lastUnlockSucceeded = ok;
            [self axs_log:@"[解锁] _attemptUnlockWithPasscode:finishUIUnlock: 同步返回=%d。", ok];
        } else {
            // 退而求其次：公开 void 版本 attemptUnlockWithPasscode:（无返回值，靠轮询判断）。
            SEL selVoid = NSSelectorFromString(@"attemptUnlockWithPasscode:");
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

        // 轮询 isUILocked：API 同步返回 YES 也可能解锁动画未完成，统一轮询确认。
        __block NSInteger ticks = 0;
        NSInteger maxTicks = (NSInteger)(kAxsUnlockWaitTimeout / kAxsUnlockPollInterval);
        __weak typeof(self) weakSelf = self;
        __block void (^poll)(void) = nil;
        void (^pollInner)(void) = ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            ticks++;
            BOOL locked = [strongSelf axs_isLocked];
            if (!locked) {
                [strongSelf axs_log:@"[解锁] 轮询第 %ld 次确认：已解锁（isUILocked=0）。", (long)ticks];
                [strongSelf axs_postUnlockResult:YES];
                if (completion) completion(YES, 1);
                return;
            }
            if (ticks >= maxTicks) {
                [strongSelf axs_log:@"[解锁] 轮询 %ld 次（%.1fs）后仍锁定；API 同步返回=%d。",
                                   (long)ticks, kAxsUnlockWaitTimeout, apiReturnedYES];
                [strongSelf axs_postUnlockResult:NO];
                // code=0：API 调用了但未确认解锁（可能密码错误/需先上滑/密码键盘未就绪）。
                if (completion) completion(NO, 0);
                return;
            }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kAxsUnlockPollInterval * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), poll);
        };
        poll = pollInner;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kAxsUnlockPollInterval * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), poll);
    } @catch (NSException *e) {
        [self axs_log:@"[解锁] 异常(已捕获，不影响系统)：%@ reason=%@", e.class, e.reason];
        if (completion) completion(NO, 0);
    }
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
    // 回传微信侧（可选），仅带成功与否，不带密码。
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
                // 带 options/completion 的版本兜底。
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
