#import "AxsBtCallSpeakerDeviceListController.h"
#import "AxsBtCallSpeakerDeviceEnumerator.h"
#import "AxsBtCallSpeakerPreferences.h"
#import "AxsBtCallSpeakerAddress.h"
#import "AxsBtCallSpeakerDeviceStore.h"

static NSString *const kAxsPolicySpeaker = @"speaker";
static NSString *const kAxsPolicyEarpiece = @"earpiece";

@interface AxsBtCallSpeakerDeviceListController ()
@property (nonatomic, strong) NSArray<AxsBtCallSpeakerDeviceInfo *> *devices;
@property (nonatomic, strong) NSDictionary<NSString *, NSString *> *policies;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *names;
@property (nonatomic, strong) NSDate *lastRefreshPostAt;
@property (nonatomic, strong) NSTimer *cachePollTimer;
@property (nonatomic, strong) NSDate *lastCacheMtime;
@end

@implementation AxsBtCallSpeakerDeviceListController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"选择蓝牙设备";
    self.tableView = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStyleInsetGrouped];
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    self.tableView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    UIBarButtonItem *refresh = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
                                                                             target:self
                                                                             action:@selector(axs_refresh)];
    self.navigationItem.rightBarButtonItem = refresh;

    UILabel *header = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, self.view.bounds.size.width, 72)];
    header.numberOfLines = 0;
    header.textAlignment = NSTextAlignmentCenter;
    header.font = [UIFont systemFontOfSize:13];
    header.textColor = [UIColor secondaryLabelColor];
    header.text = @"勾选设备并选择来电方式。\n列表读取系统“设置 → 蓝牙”的配对设备并自动刷新连接状态；设备连接后，来电接通会按所选方式切换音频。";
    self.tableView.tableHeaderView = header;

    [self axs_reload];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 进入页面：通知常驻 SpringBoard 立即刷新实时连接缓存，并在其写回后多次读取。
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

/// 轮询 tweak 缓存文件修改时间：SpringBoard 事件驱动刷新并原子写回后，面板无需手动刷新即可更新连接状态。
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

- (void)axs_refresh {
    [self axs_refreshFromUser:YES];
}

/// 通知常驻进程刷新设备缓存并重新加载列表；userInitiated=YES 时绕过节流（手动点刷新）。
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

    // SpringBoard 收到 Darwin 通知后异步刷新并写缓存；除文件轮询外，再在多个时间点补读，
    // 覆盖 BM 事件 / 逐设备查询耗时较长的情况。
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

    // 兼容 v1.1.0 旧配置：已选设备但缺少 deviceNames 时，用本次枚举到的名称静默补全并落盘，
    // 这样通话进程即使拿不到 BluetoothManager 的 MAC，也能用设备名匹配 AVAudioSession 端口。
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
}

#pragma mark - Table

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return MAX(self.devices.count, 1);
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *idf = @"device";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:idf];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:idf];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    cell.textLabel.text = nil;
    cell.detailTextLabel.text = nil;
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;

    if (self.devices.count == 0) {
        cell.textLabel.text = @"未读取到蓝牙设备";
        cell.textLabel.textColor = [UIColor secondaryLabelColor];
        cell.detailTextLabel.text = @"请先在系统“设置 → 蓝牙”中配对/连接设备，再点右上角刷新；仍为空请在“查看运行日志”里把 Preferences 诊断发回。";
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }

    AxsBtCallSpeakerDeviceInfo *d = self.devices[indexPath.row];
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.textLabel.text = d.name.length ? d.name : @"未知蓝牙设备";

    NSMutableArray<NSString *> *sub = [NSMutableArray array];
    [sub addObject:axs_btcallspeaker_formatAddress(d.address)];
    [sub addObject:d.connected ? @"已连接" : (d.paired ? @"已配对未连接" : @"未配对")];
    if (d.audioDevice) [sub addObject:@"音频设备"];
    cell.detailTextLabel.text = [sub componentsJoinedByString:@" · "];

    NSString *policy = self.policies[d.address];
    if ([policy isEqualToString:kAxsPolicySpeaker]) {
        cell.accessoryView = [self axs_badge:@"来电免提" color:[UIColor systemBlueColor]];
    } else if ([policy isEqualToString:kAxsPolicyEarpiece]) {
        cell.accessoryView = [self axs_badge:@"来电听筒" color:[UIColor systemGreenColor]];
    } else {
        cell.accessoryView = [self axs_badge:@"未启用" color:[UIColor tertiaryLabelColor]];
    }
    return cell;
}

- (UILabel *)axs_badge:(NSString *)text color:(UIColor *)color {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    label.textColor = color;
    [label sizeToFit];
    return label;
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
        [self axs_setPolicy:kAxsPolicySpeaker forAddress:d.address];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"来电听筒（手机听筒）"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        [self axs_setPolicy:kAxsPolicyEarpiece forAddress:d.address];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"不使用此设备"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *a) {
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
        // 同步保存设备名，供通话进程在拿不到 MAC 时用 AVAudioSession 端口名匹配。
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
    [self.tableView reloadData];
}

- (void)axs_showSaveError:(NSError *)error {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"设置未保存"
                                                                   message:error.localizedDescription ?: @"请检查配置文件写入权限。"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
