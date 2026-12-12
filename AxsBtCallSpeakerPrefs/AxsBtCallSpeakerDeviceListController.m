#import "AxsBtCallSpeakerDeviceListController.h"
#import "AxsBtCallSpeakerDeviceEnumerator.h"
#import "AxsBtCallSpeakerPreferences.h"
#import "AxsBtCallSpeakerAddress.h"
#import "AxsBtCallSpeakerDeviceStore.h"
#import "AxsBtCallSpeakerUI.h"

static NSString *const kAxsPolicySpeaker = @"speaker";
static NSString *const kAxsPolicyEarpiece = @"earpiece";

#pragma mark - 设备行 Cell（分类图标 + 名称/MAC + 状态 + 策略胶囊）

@interface AxsBtCallSpeakerDeviceCell : UITableViewCell
@property (nonatomic, strong) UIImageView *catIconView;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *subLabel;
@property (nonatomic, strong) UILabel *badgeLabel;
@property (nonatomic, strong) UIView *selectionRing;
- (void)axs_configureWithDevice:(AxsBtCallSpeakerDeviceInfo *)device policy:(NSString *)policy;
@end

@implementation AxsBtCallSpeakerDeviceCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    if ((self = [super initWithStyle:UITableViewCellStyleDefault reuseIdentifier:reuseIdentifier])) {
        self.selectionStyle = UITableViewCellSelectionStyleDefault;
        self.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
        self.contentView.backgroundColor = [UIColor clearColor];

        _catIconView = [[UIImageView alloc] init];
        _catIconView.contentMode = UIViewContentModeScaleAspectFit;
        [self.contentView addSubview:_catIconView];

        _nameLabel = [[UILabel alloc] init];
        _nameLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
        _nameLabel.textColor = [UIColor labelColor];
        [self.contentView addSubview:_nameLabel];

        _subLabel = [[UILabel alloc] init];
        _subLabel.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
        _subLabel.textColor = [UIColor secondaryLabelColor];
        [self.contentView addSubview:_subLabel];

        _badgeLabel = [[UILabel alloc] init];
        _badgeLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
        _badgeLabel.textAlignment = NSTextAlignmentCenter;
        _badgeLabel.layer.cornerRadius = 11;
        _badgeLabel.layer.masksToBounds = YES;
        [self.contentView addSubview:_badgeLabel];

        _selectionRing = [[UIView alloc] init];
        _selectionRing.layer.cornerRadius = 13;
        _selectionRing.layer.borderWidth = 2;
        _selectionRing.hidden = YES;
        [self.contentView addSubview:_selectionRing];
    }
    return self;
}

- (void)axs_configureWithDevice:(AxsBtCallSpeakerDeviceInfo *)d policy:(NSString *)policy {
    // 分类图标（圆角浅色底 + SF Symbol）
    UIImageView *icon = [AxsBtCallSpeakerUI axs_deviceIconViewForName:d.name size:44];
    self.catIconView.image = icon.image;
    self.catIconView.backgroundColor = icon.backgroundColor;
    self.catIconView.layer.cornerRadius = 11;
    self.catIconView.layer.masksToBounds = YES;
    self.catIconView.tintColor = icon.tintColor;

    self.nameLabel.text = d.name.length ? d.name : @"未知蓝牙设备";

    NSString *mac = axs_btcallspeaker_formatAddress(d.address);
    NSString *state = d.connected ? @"已连接" : (d.paired ? @"已配对 · 未连接" : @"未配对");
    NSMutableArray<NSString *> *sub = [NSMutableArray arrayWithObject:mac];
    if (d.audioDevice) [sub addObject:@"音频设备"];
    self.subLabel.text = [sub componentsJoinedByString:@"  ·  "];

    // 连接状态已并入副标题（绿色仅用于在线语义，这里保留 state 供后续扩展）
    (void)state;

    // 策略胶囊 + 选中描边
    BOOL selected = policy.length > 0;
    self.selectionRing.hidden = !selected;
    if ([policy isEqualToString:kAxsPolicySpeaker]) {
        self.badgeLabel.text = @"  来电免提  ";
        self.badgeLabel.textColor = [UIColor systemBlueColor];
        self.badgeLabel.backgroundColor = [[UIColor systemBlueColor] colorWithAlphaComponent:0.14];
        self.selectionRing.layer.borderColor = [UIColor systemBlueColor].CGColor;
    } else if ([policy isEqualToString:kAxsPolicyEarpiece]) {
        self.badgeLabel.text = @"  来电听筒  ";
        self.badgeLabel.textColor = [UIColor systemGreenColor];
        self.badgeLabel.backgroundColor = [[UIColor systemGreenColor] colorWithAlphaComponent:0.14];
        self.selectionRing.layer.borderColor = [UIColor systemGreenColor].CGColor;
    } else {
        self.badgeLabel.text = @"  未启用  ";
        self.badgeLabel.textColor = [UIColor tertiaryLabelColor];
        self.badgeLabel.backgroundColor = [[UIColor tertiaryLabelColor] colorWithAlphaComponent:0.12];
    }
    [self.badgeLabel sizeToFit];
    self.badgeLabel.layer.cornerRadius = 11;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.contentView.bounds.size.width;
    CGFloat h = self.contentView.bounds.size.height;
    CGFloat side = 16;

    CGFloat iconSize = 44;
    self.catIconView.frame = CGRectMake(side, (h - iconSize) / 2.0, iconSize, iconSize);

    CGFloat badgeW = self.badgeLabel.bounds.size.width;
    CGFloat badgeH = 22;
    self.badgeLabel.frame = CGRectMake(w - side - badgeW, (h - badgeH) / 2.0, badgeW, badgeH);

    CGFloat textX = side + iconSize + 12;
    CGFloat textW = w - textX - side - badgeW - 10;
    self.nameLabel.frame = CGRectMake(textX, 11, textW, 20);
    self.subLabel.frame = CGRectMake(textX, 33, textW, 15);

    // 选中描边环（包住图标）
    self.selectionRing.frame = CGRectMake(side - 3, (h - iconSize) / 2.0 - 3, iconSize + 6, iconSize + 6);
}

@end

#pragma mark - 设备列表控制器

@interface AxsBtCallSpeakerDeviceListController ()
@property (nonatomic, strong) NSArray<AxsBtCallSpeakerDeviceInfo *> *devices;
@property (nonatomic, strong) NSDictionary<NSString *, NSString *> *policies;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *names;
@property (nonatomic, strong) NSDate *lastRefreshPostAt;
@property (nonatomic, strong) NSTimer *cachePollTimer;
@property (nonatomic, strong) NSDate *lastCacheMtime;
@property (nonatomic, strong) UIView *summaryHeader;
@property (nonatomic, strong) UILabel *summaryLabel;
@property (nonatomic, strong) UIView *emptyView;
@end

@implementation AxsBtCallSpeakerDeviceListController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"选择蓝牙设备";
    self.tableView = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStyleInsetGrouped];
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    self.tableView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.tableView.rowHeight = 68;
    self.tableView.estimatedRowHeight = 68;
    self.tableView.separatorInset = UIEdgeInsetsMake(0, 72, 0, 16);
    self.tableView.backgroundColor = [UIColor systemGroupedBackgroundColor];

    UIBarButtonItem *refresh = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
                                                                             target:self
                                                                             action:@selector(axs_refresh)];
    self.navigationItem.rightBarButtonItem = refresh;

    // 下拉刷新（与右上角刷新走同一套通知 + 补读）
    UIRefreshControl *rc = [[UIRefreshControl alloc] init];
    [rc addTarget:self action:@selector(axs_pullToRefresh) forControlEvents:UIControlEventValueChanged];
    self.tableView.refreshControl = rc;

    [self axs_setupSummaryHeader];
    [self axs_setupEmptyView];
    [self axs_reload];
}

- (void)axs_setupSummaryHeader {
    self.summaryHeader = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.view.bounds.size.width, 86)];
    self.summaryHeader.backgroundColor = [UIColor clearColor];

    UIView *card = [AxsBtCallSpeakerUI axs_cardView];
    card.frame = CGRectMake(16, 8, self.view.bounds.size.width - 32, 62);
    [self.summaryHeader addSubview:card];

    UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"waveform"]];
    icon.tintColor = [AxsBtCallSpeakerUI axs_themeColor];
    icon.contentMode = UIViewContentModeScaleAspectFit;
    icon.frame = CGRectMake(16, 19, 24, 24);
    [card addSubview:icon];

    self.summaryLabel = [[UILabel alloc] init];
    self.summaryLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    self.summaryLabel.textColor = [UIColor secondaryLabelColor];
    self.summaryLabel.numberOfLines = 0;
    self.summaryLabel.frame = CGRectMake(50, 10, self.view.bounds.size.width - 32 - 50 - 16, 44);
    [card addSubview:self.summaryLabel];

    self.tableView.tableHeaderView = self.summaryHeader;
}

- (void)axs_setupEmptyView {
    self.emptyView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.view.bounds.size.width, 300)];
    self.emptyView.backgroundColor = [UIColor clearColor];
    self.emptyView.hidden = YES;

    UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"bluetooth"]];
    icon.tintColor = [UIColor systemGray3Color];
    icon.contentMode = UIViewContentModeScaleAspectFit;
    icon.frame = CGRectMake((self.view.bounds.size.width - 56) / 2.0, 40, 56, 56);
    [self.emptyView addSubview:icon];

    UILabel *title = [[UILabel alloc] init];
    title.text = @"未读取到蓝牙设备";
    title.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    title.textColor = [UIColor labelColor];
    title.textAlignment = NSTextAlignmentCenter;
    title.frame = CGRectMake(24, 108, self.view.bounds.size.width - 48, 24);
    [self.emptyView addSubview:title];

    UILabel *msg = [[UILabel alloc] init];
    msg.text = @"请先在系统“设置 → 蓝牙”中配对/连接设备，再点下方按钮重新读取。";
    msg.font = [UIFont systemFontOfSize:13];
    msg.textColor = [UIColor secondaryLabelColor];
    msg.textAlignment = NSTextAlignmentCenter;
    msg.numberOfLines = 0;
    msg.frame = CGRectMake(32, 138, self.view.bounds.size.width - 64, 40);
    [self.emptyView addSubview:msg];

    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    [btn setTitle:@"重新读取设备" forState:UIControlStateNormal];
    btn.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    btn.backgroundColor = [AxsBtCallSpeakerUI axs_themeColor];
    [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    btn.layer.cornerRadius = 12;
    btn.frame = CGRectMake((self.view.bounds.size.width - 180) / 2.0, 192, 180, 44);
    [btn addTarget:self action:@selector(axs_refresh) forControlEvents:UIControlEventTouchUpInside];
    [self.emptyView addSubview:btn];

    self.tableView.backgroundView = self.emptyView;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat w = self.tableView.bounds.size.width;
    if (self.summaryHeader.bounds.size.width != w) {
        CGRect f = self.summaryHeader.frame;
        f.size.width = w;
        self.summaryHeader.frame = f;
        UIView *card = self.summaryHeader.subviews.firstObject;
        card.frame = CGRectMake(16, 8, w - 32, 62);
        self.summaryLabel.frame = CGRectMake(50, 10, w - 32 - 50 - 16, 44);
        self.tableView.tableHeaderView = self.summaryHeader;
    }
    self.emptyView.frame = CGRectMake(0, 0, w, 300);
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self axs_refreshFromUser:NO];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self axs_startCachePolling];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    [self axs_stopCachePolling];
}

- (void)axs_startCachePolling {
    [self axs_stopCachePolling];
    self.lastCacheMtime = [self axs_cacheMtime];
    __weak typeof(self) weakSelf = self;
    self.cachePollTimer = [NSTimer scheduledTimerWithTimeInterval:0.6
                                                           repeats:YES
                                                             block:^(NSTimer *t) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        NSDate *mtime = [strongSelf axs_cacheMtime];
        if (mtime && (!strongSelf.lastCacheMtime ||
                      [mtime timeIntervalSinceDate:strongSelf.lastCacheMtime] > 0.05)) {
            strongSelf.lastCacheMtime = mtime;
            [strongSelf axs_reload];
            [strongSelf.tableView reloadData];
        }
    }];
}

- (void)axs_stopCachePolling {
    [self.cachePollTimer invalidate];
    self.cachePollTimer = nil;
}

- (NSDate *)axs_cacheMtime {
    NSString *path = axs_btcs_deviceCachePath();
    NSDictionary *attr = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    id mtime = attr[NSFileModificationDate];
    return [mtime isKindOfClass:[NSDate class]] ? mtime : nil;
}

- (void)axs_pullToRefresh {
    [self axs_refreshFromUser:YES];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf.tableView.refreshControl endRefreshing];
    });
}

- (void)axs_refresh {
    [AxsBtCallSpeakerUI axs_hapticLight];
    [self axs_refreshFromUser:YES];
}

- (void)axs_refreshFromUser:(BOOL)userInitiated {
    NSDate *now = [NSDate date];
    if (userInitiated || !self.lastRefreshPostAt ||
        [now timeIntervalSinceDate:self.lastRefreshPostAt] > 2.0) {
        self.lastRefreshPostAt = now;
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                               (__bridge CFStringRef)@"com.axs.btcallspeaker.refresh-devices",
                                               NULL, NULL, YES);
    }

    [self axs_reload];
    [self.tableView reloadData];

    for (NSNumber *delay in @[@0.3, @0.9, @1.8]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self axs_reload];
            [self.tableView reloadData];
        });
    }
}

- (void)axs_reload {
    NSDictionary *prefs = axs_btcallspeaker_readPreferences();
    self.policies = [prefs[@"devicePolicies"] isKindOfClass:[NSDictionary class]] ? prefs[@"devicePolicies"] : @{};
    NSDictionary *storedNames = [prefs[@"deviceNames"] isKindOfClass:[NSDictionary class]] ? prefs[@"deviceNames"] : @{};
    self.names = [storedNames mutableCopy] ?: [NSMutableDictionary dictionary];

    self.devices = [AxsBtCallSpeakerDeviceEnumerator axs_enumerateDevices];

    BOOL changed = NO;
    for (NSString *address in self.policies) {
        if (![address isKindOfClass:[NSString class]] || address.length == 0) continue;
        NSString *existing = self.names[address];
        if ([existing isKindOfClass:[NSString class]] && existing.length) continue;
        for (AxsBtCallSpeakerDeviceInfo *d in self.devices) {
            if ([d.address isEqualToString:address] && d.name.length) {
                self.names[address] = d.name;
                changed = YES;
                break;
            }
        }
    }
    if (changed) {
        NSError *error = nil;
        axs_btcallspeaker_writePreference(@"deviceNames", [self.names copy], &error);
    }

    [self axs_updateSummary];
    self.emptyView.hidden = self.devices.count > 0;
}

- (void)axs_updateSummary {
    NSUInteger selected = self.policies.count;
    NSUInteger online = 0, speaker = 0, earpiece = 0;
    for (AxsBtCallSpeakerDeviceInfo *d in self.devices) {
        if (d.connected) online++;
        NSString *p = self.policies[d.address];
        if ([p isEqualToString:kAxsPolicySpeaker]) speaker++;
        else if ([p isEqualToString:kAxsPolicyEarpiece]) earpiece++;
    }
    if (self.devices.count == 0) {
        self.summaryLabel.text = @"正在读取系统蓝牙配对记录…";
    } else {
        self.summaryLabel.text = [NSString stringWithFormat:
            @"共 %lu 台设备 · 当前在线 %lu 台\n已选 %lu 台（免提 %lu · 听筒 %lu），连接后来电接通自动切换。",
            (unsigned long)self.devices.count, (unsigned long)online,
            (unsigned long)selected, (unsigned long)speaker, (unsigned long)earpiece];
    }
}

#pragma mark - Table

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.devices.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *idf = @"AxsBtCallSpeakerDeviceCell";
    AxsBtCallSpeakerDeviceCell *cell = [tableView dequeueReusableCellWithIdentifier:idf];
    if (!cell) {
        cell = [[AxsBtCallSpeakerDeviceCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:idf];
    }
    AxsBtCallSpeakerDeviceInfo *d = self.devices[indexPath.row];
    [cell axs_configureWithDevice:d policy:self.policies[d.address]];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.devices.count == 0) return;
    AxsBtCallSpeakerDeviceInfo *d = self.devices[indexPath.row];

    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:d.name.length ? d.name : d.address
                                                                   message:@"该设备连接时，来电接通后的音频方式"
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    if (sheet.popoverPresentationController) {
        sheet.popoverPresentationController.sourceView = self.view;
        sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds),
                                                                   CGRectGetMidY(self.view.bounds), 1, 1);
        sheet.popoverPresentationController.permittedArrowDirections = 0;
    }

    [sheet addAction:[UIAlertAction actionWithTitle:@"来电免提（手机扬声器）"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        [AxsBtCallSpeakerUI axs_hapticSuccess];
        [self axs_setPolicy:kAxsPolicySpeaker forAddress:d.address];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"来电听筒（手机听筒）"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        [AxsBtCallSpeakerUI axs_hapticSuccess];
        [self axs_setPolicy:kAxsPolicyEarpiece forAddress:d.address];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"不使用此设备"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *a) {
        [AxsBtCallSpeakerUI axs_hapticWarning];
        [self axs_setPolicy:nil forAddress:d.address];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)axs_setPolicy:(NSString *)policy forAddress:(NSString *)address {
    NSMutableDictionary *policies = [self.policies mutableCopy] ?: [NSMutableDictionary dictionary];
    NSMutableDictionary *names = [self.names mutableCopy] ?: [NSMutableDictionary dictionary];

    AxsBtCallSpeakerDeviceInfo *device = nil;
    for (AxsBtCallSpeakerDeviceInfo *d in self.devices) {
        if ([d.address isEqualToString:address]) { device = d; break; }
    }

    if (policy.length) {
        policies[address] = policy;
        if (device.name.length) names[address] = device.name;
    } else {
        [policies removeObjectForKey:address];
        [names removeObjectForKey:address];
    }

    NSError *error = nil;
    if (!axs_btcallspeaker_writePreference(@"devicePolicies", policies, &error)) {
        [self axs_showSaveError:error];
        return;
    }
    if (!axs_btcallspeaker_writePreference(@"deviceNames", names, &error)) {
        [self axs_showSaveError:error];
        return;
    }
    self.policies = policies;
    self.names = names;
    [self axs_updateSummary];
    [self.tableView reloadData];

    if (policy.length) {
        [AxsBtCallSpeakerUI axs_showToast:[NSString stringWithFormat:@"已设为%@",
                                           [policy isEqualToString:kAxsPolicySpeaker] ? @"来电免提" : @"来电听筒"]];
    }
}

- (void)axs_showSaveError:(NSError *)error {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"设置未保存"
                                                                   message:error.localizedDescription ?: @"请检查配置文件写入权限。"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
