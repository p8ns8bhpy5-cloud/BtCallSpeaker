#import "AxsBtCallSpeakerRootListController.h"
#import "AxsBtCallSpeakerDeviceEnumerator.h"
#import "AxsBtCallSpeakerDeviceDetailController.h"
#import "AxsBtCallSpeakerLogViewController.h"
#import "AxsBtCallSpeakerPreferences.h"
#import "AxsBtCallSpeakerDeviceStore.h"
#import "AxsBtCallSpeakerAddress.h"
#import "AxsBtCallSpeakerUI.h"
#import "AxsBtCallSpeakerGearIcon.h"
#import <UIKit/UIKit.h>

static NSString *const kAxsPanelVersion = @"1.5.2";
static NSString *const kAxsHomeSpeaker = @"speaker";
static NSString *const kAxsHomeEarpiece = @"earpiece";
static NSString *const kAxsHomeSpeakerProximity = @"speaker_proximity";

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

#pragma mark - 顶部总开关卡片（仿系统蓝牙页顶部“蓝牙”开关）

@interface AxsBtCallSpeakerMasterSwitchCard : UIView
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UISwitch *toggle;
@property (nonatomic, copy) void (^onToggle)(BOOL on);
- (void)axs_setOn:(BOOL)on animated:(BOOL)animated;
@end

@implementation AxsBtCallSpeakerMasterSwitchCard

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
        self.layer.cornerRadius = 14;
        self.layer.masksToBounds = YES;

        _titleLabel = [[UILabel alloc] init];
        _titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightRegular];
        _titleLabel.textColor = [UIColor labelColor];
        _titleLabel.text = @"蓝牙通话免提";
        [self addSubview:_titleLabel];

        _toggle = [[UISwitch alloc] init];
        [_toggle addTarget:self action:@selector(axs_toggleChanged) forControlEvents:UIControlEventValueChanged];
        [self addSubview:_toggle];
    }
    return self;
}

- (void)axs_toggleChanged {
    if (self.onToggle) self.onToggle(self.toggle.isOn);
}

- (void)axs_setOn:(BOOL)on animated:(BOOL)animated {
    [self.toggle setOn:on animated:animated];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat h = self.bounds.size.height;
    CGFloat w = self.bounds.size.width;
    CGFloat side = 20;
    CGFloat sw = 51, sh = 31;
    self.toggle.frame = CGRectMake(w - side - sw, (h - sh) / 2.0, sw, sh);
    self.titleLabel.frame = CGRectMake(side, 0, w - side * 2 - sw - 12, h);
}

+ (CGFloat)height { return 56; }

@end

#pragma mark - 设备行 Cell（名称 + 灰色状态 + 蓝色齿轮）

@interface AxsBtCallSpeakerHomeDeviceCell : UITableViewCell
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIImageView *gearView;
- (void)axs_configureWithName:(NSString *)name configured:(BOOL)configured;
@end

@implementation AxsBtCallSpeakerHomeDeviceCell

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
        _statusLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightRegular];
        _statusLabel.textColor = [UIColor secondaryLabelColor];
        _statusLabel.textAlignment = NSTextAlignmentRight;
        _statusLabel.numberOfLines = 1;
        [self.contentView addSubview:_statusLabel];

        _gearView = [[UIImageView alloc] init];
        UIImage *gear = [AxsBtCallSpeakerGearIcon axs_gearImageWithSize:28];
        _gearView.image = gear;
        _gearView.contentMode = UIViewContentModeScaleAspectFit;
        [self.contentView addSubview:_gearView];
    }
    return self;
}

- (void)axs_configureWithName:(NSString *)name configured:(BOOL)configured {
    self.nameLabel.text = name.length ? name : @"未知蓝牙设备";
    self.statusLabel.text = configured ? @"已设置" : @"未设置";
    self.statusLabel.textColor = [UIColor secondaryLabelColor];
    [self.statusLabel sizeToFit];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.contentView.bounds.size.width;
    CGFloat h = self.contentView.bounds.size.height;
    CGFloat side = 20;
    CGFloat gearSize = 28;
    CGFloat gearRight = 16;
    CGFloat statusGap = 12;

    self.gearView.frame = CGRectMake(w - gearRight - gearSize, (h - gearSize) / 2.0, gearSize, gearSize);

    CGFloat statusW = self.statusLabel.bounds.size.width;
    CGFloat statusH = 22;
    CGFloat statusRight = gearRight + gearSize + statusGap;
    self.statusLabel.frame = CGRectMake(w - statusRight - statusW, (h - statusH) / 2.0, statusW, statusH);

    CGFloat textW = w - side - statusRight - statusW - 12;
    self.nameLabel.frame = CGRectMake(side, 0, MAX(textW, 40), h);
}

@end

#pragma mark - 入口控制器（PSViewController 自持独立 tableView，无嵌套）

@interface AxsBtCallSpeakerRootListController () <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UITableView *homeTableView;
@property (nonatomic, strong) NSArray<AxsBtCallSpeakerDeviceInfo *> *devices;
@property (nonatomic, strong) NSDictionary<NSString *, NSString *> *policies;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *names;
@property (nonatomic, strong) AxsBtCallSpeakerMasterSwitchCard *switchCard;
@property (nonatomic, strong) UIView *headerContainer;
@property (nonatomic, strong) UILabel *hintLabel;
@property (nonatomic, strong) NSTimer *cachePollTimer;
@property (nonatomic, strong) NSDate *lastCacheMtime;
@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, assign) BOOL didLogFirstCell;
@end

@implementation AxsBtCallSpeakerRootListController

#pragma mark - 最早生命周期埋点（用于定位“装没装上 / 崩在哪一步”）

+ (void)load {
    axs_panelLog(@"+load 类已加载（bundle 已被 PreferenceLoader 加载）");
}

+ (void)initialize {
    if (self == [AxsBtCallSpeakerRootListController class]) {
        axs_panelLog(@"+initialize 入口类首次收到消息");
    }
}

- (instancetype)init {
    axs_panelLog(@"init 进入");
    self = [super init];
    if (self) {
        axs_panelLog(@"init 完成");
    }
    return self;
}

- (instancetype)initForContentSize:(CGSize)contentSize {
    axs_panelLog([NSString stringWithFormat:@"initForContentSize:%@", NSStringFromCGSize(contentSize)]);
    self = [super initForContentSize:contentSize];
    if (self) {
        axs_panelLog(@"initForContentSize 完成");
    }
    return self;
}

- (void)loadView {
    axs_panelLog(@"loadView 进入");
    [super loadView];
    // PSViewController 默认 self.view 为普通 UIView（非 UITableView），这里显式给一个底色。
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    axs_panelLog([NSString stringWithFormat:@"loadView 完成，view=%@", NSStringFromClass([self.view class])]);
}

- (void)viewDidLoad {
    axs_panelLog(@"viewDidLoad 进入");
    [super viewDidLoad];

    self.title = @"蓝牙通话免提";
    self.navigationItem.title = @"蓝牙通话免提";

    // 独立的 InsetGrouped tableView，直接铺在普通 UIView 上，不存在嵌套 UITableView。
    self.homeTableView = [[UITableView alloc] initWithFrame:self.view.bounds
                                                      style:UITableViewStyleInsetGrouped];
    self.homeTableView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.homeTableView.dataSource = self;
    self.homeTableView.delegate = self;
    self.homeTableView.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.homeTableView.rowHeight = 56;
    self.homeTableView.estimatedRowHeight = 56;
    self.homeTableView.separatorInset = UIEdgeInsetsMake(0, 20, 0, 16);
    if (@available(iOS 11.0, *)) {
        self.homeTableView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentAutomatic;
    }
    [self.homeTableView registerClass:[AxsBtCallSpeakerHomeDeviceCell class] forCellReuseIdentifier:@"homeDevice"];
    [self.homeTableView registerClass:[UITableViewCell class] forCellReuseIdentifier:@"homeAction"];
    [self.view addSubview:self.homeTableView];
    axs_panelLog(@"homeTableView 已创建并添加");

    [self axs_buildHeader];
    axs_panelLog(@"buildHeader 完成，开始首次 reload");
    [self axs_reload];
    axs_panelLog(@"viewDidLoad 完成");
}

- (void)viewWillAppear:(BOOL)animated {
    axs_panelLog(@"viewWillAppear 进入");
    [super viewWillAppear:animated];
    self.navigationItem.title = @"蓝牙通话免提";
    [self axs_reload];
    [self axs_startCachePolling];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    axs_panelLog([NSString stringWithFormat:@"viewDidAppear，tableView=%@ 设备数=%lu",
                  NSStringFromClass([self.homeTableView class]), (unsigned long)self.devices.count]);
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    [self axs_stopCachePolling];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (!self.homeTableView) return;
    if (!CGRectEqualToRect(self.homeTableView.frame, self.view.bounds)) {
        self.homeTableView.frame = self.view.bounds;
    }
    // 宽度变化时校正头部宽度（不重复 set tableHeaderView，避免布局抖动）。
    CGFloat w = self.homeTableView.bounds.size.width;
    if (w <= 0 || !self.headerContainer) return;
    CGRect f = self.headerContainer.frame;
    if (f.size.width != w) {
        f.size.width = w;
        self.headerContainer.frame = f;
        CGRect cardF = self.switchCard.frame;
        cardF.size.width = w - 32;
        self.switchCard.frame = cardF;
        CGRect hintF = self.hintLabel.frame;
        hintF.size.width = w - 40;
        self.hintLabel.frame = hintF;
    }
}

- (void)dealloc {
    [self axs_stopCachePolling];
    axs_panelLog(@"dealloc");
}

#pragma mark - 顶部头部（总开关卡片 + 说明）

- (void)axs_buildHeader {
    CGFloat w = [UIScreen mainScreen].bounds.size.width;
    CGFloat cardH = [AxsBtCallSpeakerMasterSwitchCard height];
    CGFloat hintH = 38;
    CGFloat topPad = 12;
    CGFloat gap = 10;
    CGFloat headerH = topPad + cardH + gap + hintH + 8;

    UIView *container = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, headerH)];
    container.backgroundColor = [UIColor clearColor];

    self.switchCard = [[AxsBtCallSpeakerMasterSwitchCard alloc] initWithFrame:CGRectMake(16, topPad, w - 32, cardH)];
    __weak typeof(self) weakSelf = self;
    self.switchCard.onToggle = ^(BOOL on) {
        [weakSelf axs_setEnabled:on];
    };
    [container addSubview:self.switchCard];

    self.hintLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, topPad + cardH + gap, w - 40, hintH)];
    self.hintLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightRegular];
    self.hintLabel.textColor = [UIColor secondaryLabelColor];
    self.hintLabel.numberOfLines = 0;
    self.hintLabel.text = @"开启后，勾选的蓝牙设备来电接通时自动切换音频；点设备可设置免提、听筒或贴耳自动听筒。";
    [container addSubview:self.hintLabel];

    self.headerContainer = container;
    self.homeTableView.tableHeaderView = container;
}

#pragma mark - 数据加载

- (void)axs_reload {
    axs_panelLog(@"axs_reload 开始");
    // 整体保护：偏好读取 / 一次性迁移 / 蓝牙枚举任一环节在设置进程异常，都不能让面板闪退，
    // 最坏情况是显示空设备列表与默认开关。
    @try {
        NSDictionary *prefs = axs_btcallspeaker_readPreferences();
        if (![prefs isKindOfClass:[NSDictionary class]]) prefs = @{};
        axs_panelLog([NSString stringWithFormat:@"读取偏好完成，键=%lu", (unsigned long)prefs.count]);

        // 一次性迁移（v1.5.0）：旧版“免提(speaker)”配合全局贴耳开关（默认开）等价于新版第三模式
        // “免提贴耳听筒(speaker_proximity)”。仅在迁移标记缺失时执行一次，避免覆盖用户之后的手动选择。
        [self axs_migrateLegacyPoliciesIfNeeded:prefs];
        prefs = axs_btcallspeaker_readPreferences();
        if (![prefs isKindOfClass:[NSDictionary class]]) prefs = @{};

        self.enabled = prefs[@"enabled"] ? [prefs[@"enabled"] boolValue] : YES;
        self.policies = [prefs[@"devicePolicies"] isKindOfClass:[NSDictionary class]] ? prefs[@"devicePolicies"] : @{};
        NSDictionary *storedNames = [prefs[@"deviceNames"] isKindOfClass:[NSDictionary class]] ? prefs[@"deviceNames"] : @{};
        self.names = [storedNames mutableCopy] ?: [NSMutableDictionary dictionary];

        axs_panelLog(@"开始枚举设备");
        @try {
            self.devices = [AxsBtCallSpeakerDeviceEnumerator axs_enumerateDevices];
        } @catch (NSException *e) {
            axs_panelLog([NSString stringWithFormat:@"枚举抛异常: %@", e]);
            self.devices = @[];
        }
        if (![self.devices isKindOfClass:[NSArray class]]) self.devices = @[];
        axs_panelLog([NSString stringWithFormat:@"枚举完成，设备数=%lu", (unsigned long)self.devices.count]);

        // 补全设备名缓存。
        BOOL changed = NO;
        for (NSString *address in self.policies) {
            if (![address isKindOfClass:[NSString class]] || address.length == 0) continue;
            if (self.names[address].length) continue;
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
    } @catch (NSException *e) {
        axs_panelLog([NSString stringWithFormat:@"axs_reload 外层异常: %@", e]);
        self.enabled = YES;
        self.policies = @{};
        self.names = [NSMutableDictionary dictionary];
        self.devices = @[];
    }

    @try {
        [self.switchCard axs_setOn:self.enabled animated:NO];
        [self.homeTableView reloadData];
        axs_panelLog(@"reloadData 完成");
    } @catch (NSException *e) {
        axs_panelLog([NSString stringWithFormat:@"reloadData 异常: %@", e]);
    }
}

/// v1.5.0 一次性策略迁移：旧 speaker + 全局贴耳开 → speaker_proximity。
- (void)axs_migrateLegacyPoliciesIfNeeded:(NSDictionary *)prefs {
    NSInteger version = [prefs[@"policyMigrationVersion"] integerValue];
    if (version >= 1) return;

    BOOL proximityMasterOn = prefs[@"proximityToEarpiece"] ? [prefs[@"proximityToEarpiece"] boolValue] : YES;
    NSMutableDictionary *policies = [prefs[@"devicePolicies"] isKindOfClass:[NSDictionary class]]
        ? [prefs[@"devicePolicies"] mutableCopy] : [NSMutableDictionary dictionary];
    BOOL changed = NO;
    if (proximityMasterOn) {
        for (NSString *key in policies.allKeys) {
            if ([policies[key] isEqualToString:kAxsHomeSpeaker]) {
                policies[key] = kAxsHomeSpeakerProximity;
                changed = YES;
            }
        }
    }
    NSError *error = nil;
    if (changed) {
        axs_btcallspeaker_writePreference(@"devicePolicies", policies, &error);
    }
    // 无论是否有设备需要迁移，都写入标记，保证只执行一次。
    axs_btcallspeaker_writePreference(@"policyMigrationVersion", @(1), &error);
}

- (void)axs_setEnabled:(BOOL)on {
    NSError *error = nil;
    if (!axs_btcallspeaker_writePreference(@"enabled", @(on), &error)) {
        [self axs_showSaveError:error];
        [self.switchCard axs_setOn:!on animated:YES];
        return;
    }
    self.enabled = on;
    [AxsBtCallSpeakerUI axs_hapticLight];
    [self.homeTableView reloadData];
}

#pragma mark - 缓存轮询（SB 刷新设备缓存后自动更新连接/类型）

- (void)axs_startCachePolling {
    [self axs_stopCachePolling];
    self.lastCacheMtime = [self axs_cacheMtime];
    __weak typeof(self) weakSelf = self;
    self.cachePollTimer = [NSTimer scheduledTimerWithTimeInterval:0.8
                                                         repeats:YES
                                                           block:^(NSTimer *t) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        NSDate *mtime = [strongSelf axs_cacheMtime];
        if (mtime && (!strongSelf.lastCacheMtime ||
                      [mtime timeIntervalSinceDate:strongSelf.lastCacheMtime] > 0.05)) {
            strongSelf.lastCacheMtime = mtime;
            [strongSelf axs_reload];
        }
    }];
    [[NSRunLoop mainRunLoop] addTimer:self.cachePollTimer forMode:NSRunLoopCommonModes];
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

#pragma mark - TableView DataSource / Delegate

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2; // 0=我的设备，1=诊断与日志
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return MAX(self.devices.count, 1); // 无设备时给一行提示
    return 3; // 运行日志 / Filza / 版本
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return self.devices.count > 0 ? @"我的设备" : nil;
    return @"诊断与日志";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        if (self.devices.count == 0) return @"未读取到蓝牙设备，请先在系统“设置 → 蓝牙”中配对设备，然后返回本页。";
        // 只统计当前列表内、且确实有策略的设备，避免历史 MAC 造成计数虚高。
        NSUInteger setCount = 0;
        for (AxsBtCallSpeakerDeviceInfo *d in self.devices) {
            if ([self.policies[d.address] isKindOfClass:[NSString class]] &&
                [(NSString *)self.policies[d.address] length] > 0) {
                setCount++;
            }
        }
        return [NSString stringWithFormat:@"共 %lu 台设备，已设置 %lu 台。点设备可设置来电通话方式。",
                (unsigned long)self.devices.count, (unsigned long)setCount];
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (!self.didLogFirstCell) {
        self.didLogFirstCell = YES;
        axs_panelLog([NSString stringWithFormat:@"首次 cellForRow section=%ld row=%ld 设备数=%lu",
                      (long)indexPath.section, (long)indexPath.row, (unsigned long)self.devices.count]);
    }
    if (indexPath.section == 0) {
        if (self.devices.count == 0) {
            UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"homeAction" forIndexPath:indexPath];
            cell.textLabel.text = @"暂无蓝牙设备";
            cell.textLabel.font = [UIFont systemFontOfSize:17];
            cell.textLabel.textColor = [UIColor secondaryLabelColor];
            cell.accessoryType = UITableViewCellAccessoryNone;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            return cell;
        }
        AxsBtCallSpeakerHomeDeviceCell *cell = [tableView dequeueReusableCellWithIdentifier:@"homeDevice" forIndexPath:indexPath];
        AxsBtCallSpeakerDeviceInfo *d = self.devices[indexPath.row];
        NSString *policy = self.policies[d.address];
        [cell axs_configureWithName:d.name configured:policy.length > 0];
        return cell;
    }

    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"homeAction" forIndexPath:indexPath];
    cell.textLabel.font = [UIFont systemFontOfSize:17];
    cell.textLabel.textColor = [UIColor labelColor];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;

    if (indexPath.row == 0) {
        cell.textLabel.text = @"查看运行日志";
    } else if (indexPath.row == 1) {
        cell.textLabel.text = @"在 Filza 中打开日志";
    } else {
        cell.textLabel.text = @"版本";
        cell.detailTextLabel.text = kAxsPanelVersion;
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    axs_panelLog([NSString stringWithFormat:@"didSelect section=%ld row=%ld", (long)indexPath.section, (long)indexPath.row]);
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    if (indexPath.section == 0) {
        if (self.devices.count == 0) return;
        AxsBtCallSpeakerDeviceInfo *d = self.devices[indexPath.row];
        [AxsBtCallSpeakerUI axs_hapticLight];
        __weak typeof(self) weakSelf = self;
        AxsBtCallSpeakerDeviceDetailController *vc =
            [[AxsBtCallSpeakerDeviceDetailController alloc] initWithDevice:d
                                                                   policy:self.policies[d.address]
                                                                onChanged:^(NSString *policy) {
            [weakSelf axs_reload];
        }];
        axs_panelLog(@"准备 push 设备详情页");
        [self.navigationController pushViewController:vc animated:YES];
        axs_panelLog(@"push 设备详情页完成");
        return;
    }

    if (indexPath.row == 0) {
        [AxsBtCallSpeakerUI axs_hapticLight];
        AxsBtCallSpeakerLogViewController *vc = [[AxsBtCallSpeakerLogViewController alloc] init];
        [self.navigationController pushViewController:vc animated:YES];
    } else if (indexPath.row == 1) {
        [AxsBtCallSpeakerUI axs_hapticLight];
        [self axs_openFilza];
    }
}

#pragma mark - Filza

- (void)axs_openFilza {
    NSString *path = @"/var/mobile/Library/BtCallSpeaker.log";
    NSString *relative = [path hasPrefix:@"/"] ? [path substringFromIndex:1] : path;
    NSString *encoded = [relative stringByAddingPercentEncodingWithAllowedCharacters:
                         [NSCharacterSet URLPathAllowedCharacterSet]] ?: relative;
    NSArray<NSString *> *urls = @[
        [NSString stringWithFormat:@"filza://view/%@", encoded],
        [NSString stringWithFormat:@"filza://%@", encoded],
    ];
    [self axs_openURLs:urls index:0];
}

- (void)axs_openURLs:(NSArray<NSString *> *)urls index:(NSUInteger)index {
    if (index >= urls.count) {
        [self axs_showError:[NSError errorWithDomain:@"btcs" code:1
                                    userInfo:@{NSLocalizedDescriptionKey: @"未检测到 Filza，可使用“查看运行日志”复制内容。"}]];
        return;
    }
    NSURL *url = [NSURL URLWithString:urls[index]];
    [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:^(BOOL success) {
        if (!success) [self axs_openURLs:urls index:index + 1];
    }];
}

- (void)axs_showSaveError:(NSError *)error {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"设置未保存"
                                                                   message:error.localizedDescription ?: @"请检查配置文件写入权限。"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)axs_showError:(NSError *)error {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"操作失败"
                                                                   message:error.localizedDescription ?: @"未知错误"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
