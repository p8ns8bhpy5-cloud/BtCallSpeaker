#import "AxsBtCallSpeakerDeviceListController.h"
#import "AxsBtCallSpeakerDeviceEnumerator.h"
#import "AxsBtCallSpeakerPreferences.h"
#import "AxsBtCallSpeakerAddress.h"
#import "AxsBtCallSpeakerDeviceStore.h"
#import "AxsBtCallSpeakerUI.h"

static NSString *const kAxsPolicySpeaker = @"speaker";
static NSString *const kAxsPolicyEarpiece = @"earpiece";

#pragma mark - 设备行 Cell（仿系统蓝牙：左侧名称，右侧状态 + 蓝色 ⓘ 按钮）

@interface AxsBtCallSpeakerDeviceCell : UITableViewCell
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIButton *infoButton;
@property (nonatomic, copy) void (^onInfoTapped)(void);
- (void)axs_configureWithDevice:(AxsBtCallSpeakerDeviceInfo *)device policy:(NSString *)policy;
@end

@implementation AxsBtCallSpeakerDeviceCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    if ((self = [super initWithStyle:UITableViewCellStyleDefault reuseIdentifier:reuseIdentifier])) {
        self.selectionStyle = UITableViewCellSelectionStyleDefault;
        self.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
        self.contentView.backgroundColor = [UIColor clearColor];

        _nameLabel = [[UILabel alloc] init];
        _nameLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightRegular];
        _nameLabel.textColor = [UIColor labelColor];
        _nameLabel.numberOfLines = 1;
        [self.contentView addSubview:_nameLabel];

        _statusLabel = [[UILabel alloc] init];
        _statusLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightRegular];
        _statusLabel.textAlignment = NSTextAlignmentRight;
        _statusLabel.numberOfLines = 1;
        [self.contentView addSubview:_statusLabel];

        _infoButton = [UIButton buttonWithType:UIButtonTypeSystem];
        UIImage *infoImg = [UIImage systemImageNamed:@"info.circle"];
        [_infoButton setImage:infoImg forState:UIControlStateNormal];
        _infoButton.tintColor = [UIColor systemBlueColor];
        _infoButton.contentMode = UIViewContentModeScaleAspectFit;
        [_infoButton addTarget:self action:@selector(axs_infoTapped) forControlEvents:UIControlEventTouchUpInside];
        [self.contentView addSubview:_infoButton];
    }
    return self;
}

- (void)axs_infoTapped {
    if (self.onInfoTapped) self.onInfoTapped();
}

- (void)axs_configureWithDevice:(AxsBtCallSpeakerDeviceInfo *)d policy:(NSString *)policy {
    self.nameLabel.text = d.name.length ? d.name : @"未知蓝牙设备";

    // 右侧状态：已设策略优先显示策略（蓝=免提 / 绿=听筒），否则显示连接状态（绿=已连接 / 灰=未连接）。
    if ([policy isEqualToString:kAxsPolicySpeaker]) {
        self.statusLabel.text = @"来电免提";
        self.statusLabel.textColor = [UIColor systemBlueColor];
    } else if ([policy isEqualToString:kAxsPolicyEarpiece]) {
        self.statusLabel.text = @"来电听筒";
        self.statusLabel.textColor = [UIColor systemGreenColor];
    } else if (d.connected) {
        self.statusLabel.text = @"已连接";
        self.statusLabel.textColor = [UIColor systemGreenColor];
    } else {
        self.statusLabel.text = @"未连接";
        self.statusLabel.textColor = [UIColor secondaryLabelColor];
    }
    [self.statusLabel sizeToFit];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.contentView.bounds.size.width;
    CGFloat h = self.contentView.bounds.size.height;
    CGFloat side = 20;
    CGFloat infoSize = 28;
    CGFloat infoRight = 16;

    // ⓘ 按钮固定在最右，保留足够点击热区。
    self.infoButton.frame = CGRectMake(w - infoRight - infoSize, (h - infoSize) / 2.0, infoSize, infoSize);

    CGFloat statusW = self.statusLabel.bounds.size.width;
    CGFloat statusH = 20;
    CGFloat statusRight = infoRight + infoSize + 10;
    self.statusLabel.frame = CGRectMake(w - statusRight - statusW, (h - statusH) / 2.0, statusW, statusH);

    CGFloat textX = side;
    CGFloat textW = w - textX - statusRight - statusW - 12;
    self.nameLabel.frame = CGRectMake(textX, 0, MAX(textW, 40), h);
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
@property (nonatomic, strong) UIView *emptyView;
@property (nonatomic, copy) NSString *footerSummary;
@end

@implementation AxsBtCallSpeakerDeviceListController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"选择蓝牙设备";
    self.tableView = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStyleInsetGrouped];
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    self.tableView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.tableView.rowHeight = 58;
    self.tableView.estimatedRowHeight = 58;
    // 仿系统蓝牙：分割线从设备名左侧对齐，右侧留 16。
    self.tableView.separatorInset = UIEdgeInsetsMake(0, 20, 0, 16);
    self.tableView.backgroundColor = [UIColor systemGroupedBackgroundColor];
    // 不使用 tableHeaderView（避免 PS/自定义布局下宽度异常导致头部溢出屏幕）；统计信息走 section footer。
    self.tableView.tableHeaderView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 8)];

    UIBarButtonItem *refresh = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
                                                                             target:self
                                                                             action:@selector(axs_refresh)];
    self.navigationItem.rightBarButtonItem = refresh;

    // 下拉刷新（与右上角刷新走同一套通知 + 补读）
    UIRefreshControl *rc = [[UIRefreshControl alloc] init];
    [rc addTarget:self action:@selector(axs_pullToRefresh) forControlEvents:UIControlEventValueChanged];
    self.tableView.refreshControl = rc;

    [self axs_setupEmptyView];
    [self axs_reload];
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
    // 只校正空状态视图宽度；本页不使用自定义 tableHeaderView，从根本上避免头部溢出。
    CGFloat w = self.tableView.bounds.size.width;
    if (w > 0) {
        self.emptyView.frame = CGRectMake(0, 0, w, 300);
    }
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
        self.footerSummary = @"正在读取系统蓝牙配对记录…";
    } else {
        self.footerSummary = [NSString stringWithFormat:
            @"共 %lu 台 · 在线 %lu 台 · 已选 %lu 台（免提 %lu / 听筒 %lu）。点设备或右侧 ⓘ 设置连接后的通话方式。",
            (unsigned long)self.devices.count, (unsigned long)online,
            (unsigned long)selected, (unsigned long)speaker, (unsigned long)earpiece];
    }
}

#pragma mark - Table

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.devices.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return self.devices.count > 0 ? @"我的设备" : nil;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return self.footerSummary;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *idf = @"AxsBtCallSpeakerDeviceCell";
    AxsBtCallSpeakerDeviceCell *cell = [tableView dequeueReusableCellWithIdentifier:idf];
    if (!cell) {
        cell = [[AxsBtCallSpeakerDeviceCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:idf];
    }
    AxsBtCallSpeakerDeviceInfo *d = self.devices[indexPath.row];
    [cell axs_configureWithDevice:d policy:self.policies[d.address]];
    __weak typeof(self) weakSelf = self;
    cell.onInfoTapped = ^{
        [weakSelf axs_presentPolicySheetForDevice:d];
    };
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.devices.count == 0) return;
    AxsBtCallSpeakerDeviceInfo *d = self.devices[indexPath.row];
    [self axs_presentPolicySheetForDevice:d];
}

/// 统一的策略选择弹窗（点整行或右侧 ⓘ 都走这里）。
- (void)axs_presentPolicySheetForDevice:(AxsBtCallSpeakerDeviceInfo *)d {
    if (!d) return;
    [AxsBtCallSpeakerUI axs_hapticLight];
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
