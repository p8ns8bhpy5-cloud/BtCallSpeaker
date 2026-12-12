#import "AxsBtCallSpeakerRootListController.h"
#import "AxsBtCallSpeakerPreferences.h"
#import "AxsBtCallSpeakerDeviceListController.h"
#import "AxsBtCallSpeakerLogViewController.h"
#import "AxsBtCallSpeakerUI.h"
#import "AxsBtCallSpeakerDeviceStore.h"
#import "AxsBtCallSpeakerAddress.h"
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>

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
- (CGFloat)axs_preferredHeightForWidth:(CGFloat)width;
@end

@implementation AxsBtCallSpeakerHeaderView

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = [UIColor clearColor];

        _iconView = [[UIImageView alloc] init];
        _iconView.contentMode = UIViewContentModeScaleAspectFill;
        _iconView.layer.cornerRadius = 13;
        _iconView.layer.masksToBounds = YES;
        _iconView.layer.shadowColor = [UIColor blackColor].CGColor;
        _iconView.layer.shadowOpacity = 0.18;
        _iconView.layer.shadowOffset = CGSizeMake(0, 4);
        _iconView.layer.shadowRadius = 8;
        UIImage *icon = [AxsBtCallSpeakerUI axs_pluginIcon];
        if (icon) _iconView.image = icon;
        [self addSubview:_iconView];

        _titleLabel = [[UILabel alloc] init];
        _titleLabel.font = [UIFont systemFontOfSize:21 weight:UIFontWeightBold];
        _titleLabel.textColor = [UIColor labelColor];
        _titleLabel.text = @"蓝牙通话免提";
        [self addSubview:_titleLabel];

        _subtitleLabel = [[UILabel alloc] init];
        _subtitleLabel.font = [UIFont systemFontOfSize:13];
        _subtitleLabel.textColor = [UIColor secondaryLabelColor];
        _subtitleLabel.numberOfLines = 0;
        _subtitleLabel.text = @"连接指定蓝牙后，来电接通自动切到手机扬声器免提或听筒";
        [self addSubview:_subtitleLabel];

        _cardView = [AxsBtCallSpeakerUI axs_cardView];
        _cardView.userInteractionEnabled = YES;
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self
                                                                              action:@selector(axs_cardTapped)];
        [_cardView addGestureRecognizer:tap];
        [self addSubview:_cardView];

        _dotView = [AxsBtCallSpeakerUI axs_statusDotConnected:NO];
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
}

- (CGFloat)axs_preferredHeightForWidth:(CGFloat)width {
    return 162;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    CGFloat side = 16;
    CGFloat top = 14;
    CGFloat iconSize = 56;

    self.iconView.frame = CGRectMake(side, top, iconSize, iconSize);

    CGFloat textX = side + iconSize + 14;
    CGFloat textW = w - textX - side;
    self.titleLabel.frame = CGRectMake(textX, top + 2, textW, 26);
    CGFloat subH = [self.subtitleLabel sizeThatFits:CGSizeMake(textW, CGFLOAT_MAX)].height;
    self.subtitleLabel.frame = CGRectMake(textX, top + 32, textW, subH);

    CGFloat cardY = top + iconSize + 14;
    CGFloat cardH = 62;
    CGFloat cardW = w - side * 2;
    self.cardView.frame = CGRectMake(side, cardY, cardW, cardH);

    CGFloat dot = 9;
    self.dotView.frame = CGRectMake(16, (cardH - dot) / 2.0, dot, dot);

    [self.detailLabel sizeToFit];
    CGFloat detailW = self.detailLabel.bounds.size.width;
    CGFloat chevW = 12, chevH = 14;
    self.chevronView.frame = CGRectMake(cardW - 16 - chevW, (cardH - chevH) / 2.0, chevW, chevH);
    self.detailLabel.frame = CGRectMake(cardW - 16 - chevW - 8 - detailW, 0, detailW, cardH);

    CGFloat sumX = 16 + dot + 10;
    CGFloat sumW = cardW - sumX - 16 - chevW - 8 - detailW - 8;
    self.summaryLabel.frame = CGRectMake(sumX, 0, MAX(sumW, 40), cardH);
}

@end

#pragma mark - Root List Controller

@interface AxsBtCallSpeakerRootListController ()
@property (nonatomic, strong) AxsBtCallSpeakerHeaderView *headerView;
@property (nonatomic, strong) NSTimer *headerTimer;
@end

@implementation AxsBtCallSpeakerRootListController

- (NSMutableArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [[self loadSpecifiersFromPlistName:@"AxsBtCallSpeakerRoot" target:self] mutableCopy];
        [self axs_btcs_refreshDynamicTitles];
    }
    return _specifiers;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"蓝牙通话免提";
    self.navigationItem.title = @"蓝牙通话免提";
    [self axs_setupHeader];
}

- (void)axs_setupHeader {
    self.headerView = [[AxsBtCallSpeakerHeaderView alloc]
                       initWithFrame:CGRectMake(0, 0, self.tableView.bounds.size.width, 162)];
    __weak typeof(self) weakSelf = self;
    self.headerView.onTapCard = ^{
        [weakSelf axs_btcs_openDevices:nil];
    };
    self.tableView.tableHeaderView = self.headerView;
    [self axs_refreshHeader];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (self.tableView.tableHeaderView == self.headerView) {
        CGFloat w = self.tableView.bounds.size.width;
        CGFloat h = [self.headerView axs_preferredHeightForWidth:w];
        CGRect f = self.headerView.frame;
        if (f.size.width != w || f.size.height != h) {
            f.size.width = w;
            f.size.height = h;
            self.headerView.frame = f;
            self.tableView.tableHeaderView = self.headerView;
        }
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self axs_btcs_refreshDynamicTitles];
    [self reloadSpecifiers];
    [self axs_refreshHeader];
    [self axs_startHeaderTimer];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    [self axs_stopHeaderTimer];
}

- (void)dealloc {
    [self axs_stopHeaderTimer];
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
    [AxsBtCallSpeakerUI axs_hapticLight];
    AxsBtCallSpeakerDeviceListController *vc = [[AxsBtCallSpeakerDeviceListController alloc] init];
    [self.navigationController pushViewController:vc animated:YES];
}

- (void)axs_btcs_openLog:(PSSpecifier *)spec {
    [AxsBtCallSpeakerUI axs_hapticLight];
    AxsBtCallSpeakerLogViewController *vc = [[AxsBtCallSpeakerLogViewController alloc] init];
    [self.navigationController pushViewController:vc animated:YES];
}

- (void)axs_btcs_openFilza:(PSSpecifier *)spec {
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
