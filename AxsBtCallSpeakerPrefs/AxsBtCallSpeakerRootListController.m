#import "AxsBtCallSpeakerRootListController.h"
#import "AxsBtCallSpeakerPreferences.h"
#import "AxsBtCallSpeakerDeviceListController.h"
#import "AxsBtCallSpeakerLogViewController.h"
#import "AxsBtCallSpeakerUI.h"
#import "AxsBtCallSpeakerDeviceStore.h"
#import "AxsBtCallSpeakerAddress.h"
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>

static NSString *const kAxsPanelVersion = @"1.5.3";

#pragma mark - 面板诊断日志（与 DeviceEnumerator 写同一个 prefs.log，每次落盘）

static NSString *axs_panelLogPath(void) {
    NSString *home = NSHomeDirectory();
    NSArray<NSString *> *candidates = @[
        @"/var/mobile/Library/BtCallSpeaker.prefs.log",
        @"/var/mobile/Media/BtCallSpeaker.prefs.log",
        @"/var/mobile/BtCallSpeaker.prefs.log",
        [home stringByAppendingPathComponent:@"Documents/BtCallSpeaker.prefs.log"],
        [home stringByAppendingPathComponent:@"tmp/BtCallSpeaker.prefs.log"],
    ];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *path in candidates) {
        @try {
            NSString *dir = [path stringByDeletingLastPathComponent];
            [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
            if (![fm fileExistsAtPath:path]) {
                if (![[NSData data] writeToFile:path options:NSDataWritingAtomic error:nil]) continue;
            }
            NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:path];
            if (h) { [h closeFile]; return path; }
        } @catch (__unused NSException *e) {}
    }
    return nil;
}

static void axs_panelLog(NSString *message) {
    if (message.length == 0) return;
    NSString *path = axs_panelLogPath();
    if (path.length == 0) return;
    NSString *line = [NSString stringWithFormat:@"[%@][Preferences][v%@] %@\n",
                      [NSDateFormatter localizedStringFromDate:[NSDate date]
                                                     dateStyle:NSDateFormatterNoStyle
                                                     timeStyle:NSDateFormatterMediumStyle],
                      kAxsPanelVersion, message];
    @try {
        NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:path];
        [h seekToEndOfFile];
        [h writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        [h synchronizeFile];
        [h closeFile];
    } @catch (__unused NSException *e) {}
}

#pragma mark - 顶部品牌头部（图标 + 名称 + 实时状态卡片）

@interface AxsBtCallSpeakerHeaderView : UIView
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *subtitleLabel;
@property (nonatomic, strong) UIView *cardView;
@property (nonatomic, strong) UIView *dotView;
@property (nonatomic, strong) UILabel *summaryLabel;
@property (nonatomic, strong) UILabel *detailLabel;
@property (nonatomic, strong) UIImageView *chevronView;
@property (nonatomic, copy) void (^onTapCard)(void);
- (void)axs_updateSelected:(NSUInteger)selected
                     online:(NSUInteger)online
                    speaker:(NSUInteger)speaker
                   earpiece:(NSUInteger)earpiece
                    enabled:(BOOL)enabled;
+ (CGFloat)axs_heightForWidth:(CGFloat)width;
@end

@implementation AxsBtCallSpeakerHeaderView

+ (CGFloat)axs_heightForWidth:(CGFloat)width {
    // 精简高度：上排图标/标题 44 + 间距 12 + 状态卡 58 + 上下边距 24
    return 138;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = [UIColor clearColor];
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth;

        _iconView = [[UIImageView alloc] init];
        _iconView.contentMode = UIViewContentModeScaleAspectFill;
        _iconView.layer.cornerRadius = 13;
        _iconView.layer.masksToBounds = YES;
        _iconView.layer.shadowColor = [UIColor blackColor].CGColor;
        _iconView.layer.shadowOpacity = 0.18;
        _iconView.layer.shadowOffset = CGSizeMake(0, 4);
        _iconView.layer.shadowRadius = 8;
        @try {
            UIImage *icon = [AxsBtCallSpeakerUI axs_pluginIcon];
            if (icon) _iconView.image = icon;
        } @catch (__unused NSException *e) {}
        [self addSubview:_iconView];

        _titleLabel = [[UILabel alloc] init];
        _titleLabel.font = [UIFont systemFontOfSize:19 weight:UIFontWeightBold];
        _titleLabel.textColor = [UIColor labelColor];
        _titleLabel.text = @"蓝牙通话免提";
        [self addSubview:_titleLabel];

        _subtitleLabel = [[UILabel alloc] init];
        _subtitleLabel.font = [UIFont systemFontOfSize:12];
        _subtitleLabel.textColor = [UIColor secondaryLabelColor];
        _subtitleLabel.numberOfLines = 1;
        _subtitleLabel.adjustsFontSizeToFitWidth = YES;
        _subtitleLabel.minimumScaleFactor = 0.8;
        _subtitleLabel.text = @"连接指定蓝牙，来电接通自动免提或听筒";
        [self addSubview:_subtitleLabel];

        _cardView = [[UIView alloc] init];
        _cardView.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
        _cardView.layer.cornerRadius = 16;
        _cardView.layer.masksToBounds = YES;
        _cardView.userInteractionEnabled = YES;
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self
                                                                              action:@selector(axs_cardTapped)];
        [_cardView addGestureRecognizer:tap];
        [self addSubview:_cardView];

        _dotView = [[UIView alloc] init];
        _dotView.layer.cornerRadius = 4.5;
        _dotView.layer.masksToBounds = YES;
        _dotView.backgroundColor = [UIColor systemGray3Color];
        [_cardView addSubview:_dotView];

        _summaryLabel = [[UILabel alloc] init];
        _summaryLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        _summaryLabel.textColor = [UIColor labelColor];
        [_cardView addSubview:_summaryLabel];

        _detailLabel = [[UILabel alloc] init];
        _detailLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
        _detailLabel.textColor = [UIColor secondaryLabelColor];
        _detailLabel.textAlignment = NSTextAlignmentRight;
        [_cardView addSubview:_detailLabel];

        _chevronView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chevron.right"]];
        _chevronView.tintColor = [UIColor tertiaryLabelColor];
        _chevronView.contentMode = UIViewContentModeScaleAspectFit;
        [_cardView addSubview:_chevronView];
    }
    return self;
}

- (void)axs_cardTapped {
    if (self.onTapCard) self.onTapCard();
}

- (void)axs_updateSelected:(NSUInteger)selected
                     online:(NSUInteger)online
                    speaker:(NSUInteger)speaker
                   earpiece:(NSUInteger)earpiece
                    enabled:(BOOL)enabled {
    @try {
        if (!enabled) {
            self.dotView.backgroundColor = [UIColor systemGray3Color];
            self.summaryLabel.text = @"功能已关闭";
            self.detailLabel.text = @"点此开启";
            return;
        }
        if (selected == 0) {
            self.dotView.backgroundColor = [UIColor systemGray3Color];
            self.summaryLabel.text = @"尚未选择蓝牙设备";
            self.detailLabel.text = @"去选择";
        } else {
            self.dotView.backgroundColor = online > 0 ? [UIColor systemGreenColor] : [UIColor systemOrangeColor];
            self.summaryLabel.text = [NSString stringWithFormat:@"已选 %lu 台 · 在线 %lu 台",
                                      (unsigned long)selected, (unsigned long)online];
            self.detailLabel.text = [NSString stringWithFormat:@"免提 %lu · 听筒 %lu",
                                     (unsigned long)speaker, (unsigned long)earpiece];
        }
    } @catch (__unused NSException *e) {}
}

- (void)layoutSubviews {
    [super layoutSubviews];
    @try {
        CGFloat w = self.bounds.size.width;
        if (w <= 0) return;
        CGFloat side = 16;
        CGFloat top = 12;
        CGFloat iconSize = 44;

        self.iconView.frame = CGRectMake(side, top, iconSize, iconSize);
        self.iconView.layer.cornerRadius = 10;

        CGFloat textX = side + iconSize + 12;
        CGFloat textW = MAX(w - textX - side, 40);
        self.titleLabel.frame = CGRectMake(textX, top + 1, textW, 22);
        self.subtitleLabel.frame = CGRectMake(textX, top + 25, textW, 20);

        CGFloat cardY = top + iconSize + 12;
        CGFloat cardH = 58;
        CGFloat cardW = w - side * 2;
        self.cardView.frame = CGRectMake(side, cardY, cardW, cardH);

        CGFloat dot = 9;
        self.dotView.frame = CGRectMake(16, (cardH - dot) / 2.0, dot, dot);

        [self.detailLabel sizeToFit];
        CGFloat detailW = MIN(self.detailLabel.bounds.size.width, cardW * 0.45);
        CGFloat chevW = 12, chevH = 14;
        self.chevronView.frame = CGRectMake(cardW - 16 - chevW, (cardH - chevH) / 2.0, chevW, chevH);
        self.detailLabel.frame = CGRectMake(cardW - 16 - chevW - 8 - detailW, 0, detailW, cardH);

        CGFloat sumX = 16 + dot + 10;
        CGFloat sumW = MAX(cardW - sumX - 16 - chevW - 8 - detailW - 8, 40);
        self.summaryLabel.frame = CGRectMake(sumX, 0, sumW, cardH);
    } @catch (__unused NSException *e) {}
}

@end

#pragma mark - Root List Controller

@interface AxsBtCallSpeakerRootListController ()
@property (nonatomic, strong) AxsBtCallSpeakerHeaderView *headerView;
@property (nonatomic, strong) NSTimer *headerTimer;
@property (nonatomic, assign) BOOL headerInstalled;
@end

@implementation AxsBtCallSpeakerRootListController

+ (void)load {
    axs_panelLog(@"+load 类已加载（bundle 已被 PreferenceLoader 加载，v1.5.3 稳定骨架）");
}

+ (void)initialize {
    if (self == [AxsBtCallSpeakerRootListController class]) {
        axs_panelLog(@"+initialize 入口类首次收到消息");
    }
}

- (NSMutableArray *)specifiers {
    if (!_specifiers) {
        axs_panelLog(@"specifiers getter 首次构建（loadSpecifiersFromPlistName）");
        _specifiers = [[self loadSpecifiersFromPlistName:@"AxsBtCallSpeakerRoot" target:self] mutableCopy];
        [self axs_btcs_refreshDynamicTitles];
        axs_panelLog([NSString stringWithFormat:@"specifiers 构建完成，%lu 项",
                      (unsigned long)_specifiers.count]);
    }
    return _specifiers;
}

- (void)viewDidLoad {
    axs_panelLog(@"viewDidLoad 进入");
    [super viewDidLoad];
    self.title = @"蓝牙通话免提";
    self.navigationItem.title = @"蓝牙通话免提";
    [self axs_installHeaderOnce];
    axs_panelLog([NSString stringWithFormat:@"viewDidLoad 完成，tableView=%@",
                  NSStringFromClass([self.tableView class])]);
}

/// 一次性安装顶部头部：只在 viewDidLoad 执行，避免在 viewDidLayoutSubviews 反复回写 tableHeaderView
/// 与 PSListController 私有布局冲突。
- (void)axs_installHeaderOnce {
    if (self.headerInstalled) return;
    self.headerInstalled = YES;
    @try {
        CGFloat w = CGRectGetWidth(self.tableView.bounds);
        if (w <= 0) w = [UIScreen mainScreen].bounds.size.width;
        CGFloat h = [AxsBtCallSpeakerHeaderView axs_heightForWidth:w];
        AxsBtCallSpeakerHeaderView *header = [[AxsBtCallSpeakerHeaderView alloc] initWithFrame:CGRectMake(0, 0, w, h)];
        __weak typeof(self) weakSelf = self;
        header.onTapCard = ^{
            [weakSelf axs_btcs_openDevices:nil];
        };
        self.headerView = header;
        self.tableView.tableHeaderView = header;
        [self axs_refreshHeader];
    } @catch (__unused NSException *e) {
        self.headerView = nil;
    }
}

- (void)viewWillAppear:(BOOL)animated {
    axs_panelLog(@"viewWillAppear 进入");
    [super viewWillAppear:animated];
    [self axs_installHeaderOnce];
    [self axs_btcs_refreshDynamicTitles];
    [self reloadSpecifiers];
    [self axs_refreshHeader];
    [self axs_startHeaderTimer];
    axs_panelLog(@"viewWillAppear 完成");
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    axs_panelLog(@"viewDidAppear");
    // 首次布局完成后，若宽度从 0 变为实际值，仅校正一次 header 宽度（不重复 set tableHeaderView）。
    [self axs_syncHeaderWidthOnce];
}

- (void)axs_syncHeaderWidthOnce {
    @try {
        if (!self.headerView) return;
        CGFloat w = CGRectGetWidth(self.tableView.bounds);
        if (w <= 0) return;
        CGFloat h = [AxsBtCallSpeakerHeaderView axs_heightForWidth:w];
        CGRect f = self.headerView.frame;
        if (f.size.width != w || f.size.height != h) {
            f.size.width = w;
            f.size.height = h;
            self.headerView.frame = f;
            // 仅在高度变化时重新赋值以触发 tableView 重新计算 header 占位。
            if (self.tableView.tableHeaderView == self.headerView) {
                self.tableView.tableHeaderView = self.headerView;
            }
        }
    } @catch (__unused NSException *e) {}
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    [self axs_stopHeaderTimer];
}

- (void)dealloc {
    [self axs_stopHeaderTimer];
    axs_panelLog(@"dealloc");
}

#pragma mark - 顶部状态卡片实时刷新

- (void)axs_startHeaderTimer {
    [self axs_stopHeaderTimer];
    self.headerTimer = [NSTimer scheduledTimerWithTimeInterval:0.8
                                                        target:self
                                                      selector:@selector(axs_refreshHeader)
                                                      userInfo:nil
                                                       repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.headerTimer forMode:NSRunLoopCommonModes];
}

- (void)axs_stopHeaderTimer {
    [self.headerTimer invalidate];
    self.headerTimer = nil;
}

- (void)axs_refreshHeader {
    if (!self.headerView) return;
    @try {
        NSDictionary *prefs = axs_btcallspeaker_readPreferences();
        BOOL enabled = prefs[@"enabled"] ? [prefs[@"enabled"] boolValue] : YES;

        NSDictionary *policies = [prefs[@"devicePolicies"] isKindOfClass:[NSDictionary class]] ? prefs[@"devicePolicies"] : @{};
        NSUInteger selected = policies.count;
        NSUInteger speaker = 0, earpiece = 0;
        for (NSString *key in policies) {
            NSString *value = policies[key];
            if ([value isEqualToString:@"speaker"]) speaker++;
            else if ([value isEqualToString:@"earpiece"]) earpiece++;
        }

        NSUInteger online = 0;
        @try {
            NSString *cachePath = axs_btcs_deviceCachePath();
            NSDictionary *root = [NSDictionary dictionaryWithContentsOfFile:cachePath];
            NSDictionary *cmap = [root[@"connectedMap"] isKindOfClass:[NSDictionary class]] ? root[@"connectedMap"] : nil;
            for (NSString *addr in policies) {
                NSString *norm = axs_btcallspeaker_normalizeAddress(addr);
                NSDictionary *st = cmap[addr];
                if (![st isKindOfClass:[NSDictionary class]] && norm.length) st = cmap[norm];
                if ([st isKindOfClass:[NSDictionary class]] && [st[@"connected"] boolValue]) online++;
            }
        } @catch (__unused NSException *e) {}

        [self.headerView axs_updateSelected:selected online:online speaker:speaker earpiece:earpiece enabled:enabled];
    } @catch (__unused NSException *e) {}
}

#pragma mark - 动态标题（已选设备数）

- (void)axs_btcs_refreshDynamicTitles {
    NSDictionary *prefs = axs_btcallspeaker_readPreferences();
    NSArray<PSSpecifier *> *allSpecs = self.specifiers;

    for (PSSpecifier *spec in allSpecs) {
        NSString *key = [spec propertyForKey:@"key"];
        if ([key isEqualToString:@"devicePolicies"]) {
            NSDictionary *policies = prefs[@"devicePolicies"];
            NSUInteger count = [policies isKindOfClass:[NSDictionary class]] ? policies.count : 0;
            NSString *base = @"选择蓝牙设备";
            [spec setName:count > 0 ? [NSString stringWithFormat:@"%@（已选 %lu 台）", base, (unsigned long)count] : base];
        }
    }
}

#pragma mark - 偏好读写（面板是唯一写入方，原子写 plist 并广播）

- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (key.length == 0) return nil;
    id value = axs_btcallspeaker_readPreferences()[key] ?: [specifier propertyForKey:@"default"];
    return value;
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (key.length == 0) return;

    NSError *error = nil;
    if (!axs_btcallspeaker_writePreference(key, value, &error)) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"设置未保存"
                                                                       message:error.localizedDescription ?: @"请检查配置文件路径和写入权限。"
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        [self reloadSpecifiers];
        return;
    }
    [AxsBtCallSpeakerUI axs_hapticLight];
    [self axs_btcs_refreshDynamicTitles];
    [self axs_refreshHeader];
}

#pragma mark - Actions

- (void)axs_btcs_openDevices:(PSSpecifier *)spec {
    axs_panelLog(@"action: 打开设备列表页");
    [AxsBtCallSpeakerUI axs_hapticLight];
    AxsBtCallSpeakerDeviceListController *vc = [[AxsBtCallSpeakerDeviceListController alloc] init];
    [self.navigationController pushViewController:vc animated:YES];
}

- (void)axs_btcs_openLog:(PSSpecifier *)spec {
    axs_panelLog(@"action: 打开运行日志页");
    [AxsBtCallSpeakerUI axs_hapticLight];
    AxsBtCallSpeakerLogViewController *vc = [[AxsBtCallSpeakerLogViewController alloc] init];
    [self.navigationController pushViewController:vc animated:YES];
}

- (void)axs_btcs_openFilza:(PSSpecifier *)spec {
    axs_panelLog(@"action: 打开 Filza");
    [AxsBtCallSpeakerUI axs_hapticLight];
    NSString *path = @"/var/mobile/Library/BtCallSpeaker.log";
    NSString *relative = [path hasPrefix:@"/"] ? [path substringFromIndex:1] : path;
    NSString *encoded = [relative stringByAddingPercentEncodingWithAllowedCharacters:
                         [NSCharacterSet URLPathAllowedCharacterSet]] ?: relative;
    NSArray *urls = @[
        [NSString stringWithFormat:@"filza://view/%@", encoded],
        [NSString stringWithFormat:@"filza://%@", encoded],
    ];
    [self axs_btcs_openURLs:urls index:0];
}

- (void)axs_btcs_openURLs:(NSArray<NSString *> *)urls index:(NSUInteger)index {
    if (index >= urls.count) {
        [self axs_btcs_showError:[NSError errorWithDomain:@"btcs" code:1
                                        userInfo:@{NSLocalizedDescriptionKey: @"未检测到 Filza，或无法打开该路径。可使用“查看运行日志”直接复制内容。"}]];
        return;
    }
    NSURL *url = [NSURL URLWithString:urls[index]];
    [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:^(BOOL success) {
        if (!success) [self axs_btcs_openURLs:urls index:index + 1];
    }];
}

- (void)axs_btcs_showError:(NSError *)error {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"操作失败"
                                                                   message:error.localizedDescription ?: @"未知错误"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
