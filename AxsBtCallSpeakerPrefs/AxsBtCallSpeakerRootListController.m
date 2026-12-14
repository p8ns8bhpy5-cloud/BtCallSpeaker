#import "AxsBtCallSpeakerRootListController.h"
#import "AxsBtCallSpeakerPreferences.h"
#import "AxsBtCallSpeakerDeviceRowCell.h"
#import "AxsBtCallSpeakerUI.h"
#import "AxsBtCallSpeakerDeviceStore.h"
#import "AxsBtCallSpeakerAddress.h"
#import "AxsBtCallSpeakerDeviceEnumerator.h"
#import "AxsBtCallSpeakerPasscodeCrypto.h"
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>

static NSString *const kAxsDeviceGroupID = @"axsDeviceGroup";
static NSString *const kAxsMacKey = @"axs_mac";
static NSString *const kAxsNameKey = @"axs_name";
static NSString *const kAxsStatusKey = @"axs_status";
static NSString *const kAxsPolicySpeaker = @"speaker";
static NSString *const kAxsMainLogRowID = @"axsMainLogRow";
static NSString *const kAxsWXLogRowID = @"axsWXLogRow";
static NSString *const kAxsPasscodeRowID = @"axsPasscodeRow";
static NSString *const kAxsClearPasscodeRowID = @"axsClearPasscodeRow";

// 插件主运行日志（SpringBoard/主 dylib 实际写入的第一候选，与 Sources/AxsBtCallSpeakerManager.m 对齐）。
static NSString *const kAxsMainLogPrimaryPath = @"/var/mobile/Library/BtCallSpeaker.log";
// 微信进程日志的固定全局候选（与 WXSources/AxsBtCallSpeakerWXDiagnostic.m 的 axs_logCandidates 对齐，顺序即优先级）。
static NSArray<NSString *> *axs_wxLogFixedCandidates(void) {
    return @[
        @"/var/mobile/Documents/BtCallSpeakerWX.log",
        @"/var/mobile/Library/Logs/BtCallSpeakerWX.log",
        @"/var/jb/tmp/BtCallSpeakerWX.log",
        @"/tmp/BtCallSpeakerWX.log",
        @"/var/mobile/Library/BtCallSpeakerWX.log",
        @"/var/mobile/Media/BtCallSpeakerWX.log",
        @"/var/mobile/BtCallSpeakerWX.log",
    ];
}

#pragma mark - 面板生命周期诊断日志（写 BtCallSpeaker.prefs.log，全程 @try，绝不影响 UI）

static NSString *axs_rootLogPath(void) {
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

static void axs_rootLog(NSString *message) {
    if (message.length == 0) return;
    @try {
        NSString *path = axs_rootLogPath();
        if (path.length == 0) return;
        NSString *line = [NSString stringWithFormat:@"[%@][Root] %@\n",
                          [NSDateFormatter localizedStringFromDate:[NSDate date]
                                                         dateStyle:NSDateFormatterNoStyle
                                                         timeStyle:NSDateFormatterMediumStyle],
                          message];
        NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:path];
        [h seekToEndOfFile];
        [h writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        [h closeFile];
    } @catch (__unused NSException *e) {}
}

#pragma mark - Root List Controller

@interface AxsBtCallSpeakerRootListController ()
@property (nonatomic, strong) NSArray<AxsBtCallSpeakerDeviceInfo *> *axs_devices;
@property (nonatomic, strong) NSDictionary<NSString *, NSString *> *axs_policies;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *axs_names;
@property (nonatomic, strong) NSMutableArray<PSSpecifier *> *axs_deviceSpecifiers;
@property (nonatomic, strong) NSDate *axs_lastRefreshPostAt;
@end

@implementation AxsBtCallSpeakerRootListController

- (NSMutableArray *)specifiers {
    if (!_specifiers) {
        // 与真机验证稳定的 v1.4.1 完全一致：只走 plist 原生加载，不重写 init/loadView。
        axs_rootLog(@"specifiers getter：开始加载 Root.plist");
        _specifiers = [[self loadSpecifiersFromPlistName:@"AxsBtCallSpeakerRoot" target:self] mutableCopy];
        axs_rootLog([NSString stringWithFormat:@"specifiers getter：加载完成，共 %lu 项", (unsigned long)_specifiers.count]);
    }
    return _specifiers;
}

- (void)viewDidLoad {
    axs_rootLog(@"viewDidLoad 开始");
    [super viewDidLoad];
    self.title = @"蓝牙通话免提";
    self.navigationItem.title = @"蓝牙通话免提";

    // 右上角手动刷新设备列表（设备枚举依赖系统蓝牙/常驻进程缓存）。
    UIBarButtonItem *refresh = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
                                                                             target:self
                                                                             action:@selector(axs_refreshDevices)];
    self.navigationItem.rightBarButtonItem = refresh;
    axs_rootLog(@"viewDidLoad 完成");
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    axs_rootLog(@"viewWillAppear 开始");
    // 此时 tableView 已完成首次加载，动态增删设备行安全（与 YinCamera 真机验证的时机一致）。
    [self axs_ensureBuiltinSwitches];
    [self axs_refreshPasscodeRowLabel];
    [self axs_reloadDeviceData];
    [self axs_rebuildDeviceSection];
    axs_rootLog([NSString stringWithFormat:@"viewWillAppear 完成：设备 %lu 台，设备行 %lu 个",
                 (unsigned long)self.axs_devices.count, (unsigned long)self.axs_deviceSpecifiers.count]);
}

#pragma mark - 内置行为默认开启（UI 不再暴露开关，这里做一次幂等校正，兼容旧版存过 NO 的用户）

- (void)axs_ensureBuiltinSwitches {
    @try {
        NSDictionary *prefs = axs_btcallspeaker_readPreferences();
        NSMutableDictionary *patch = [NSMutableDictionary dictionary];
        if (![prefs[@"autoRoute"] isKindOfClass:[NSNumber class]] ||
            ![prefs[@"autoRoute"] boolValue]) {
            patch[@"autoRoute"] = @YES;
        }
        if (![prefs[@"proximityToEarpiece"] isKindOfClass:[NSNumber class]] ||
            ![prefs[@"proximityToEarpiece"] boolValue]) {
            patch[@"proximityToEarpiece"] = @YES;
        }
        for (NSString *key in patch) {
            NSError *error = nil;
            axs_btcallspeaker_writePreference(key, patch[key], &error);
        }
    } @catch (__unused NSException *e) {}
}

#pragma mark - 设备数据加载（复用已真机验证的枚举器与偏好读写）

- (void)axs_reloadDeviceData {
    @try {
        NSDictionary *prefs = axs_btcallspeaker_readPreferences();
        self.axs_policies = [prefs[@"devicePolicies"] isKindOfClass:[NSDictionary class]]
            ? prefs[@"devicePolicies"] : @{};
        NSDictionary *storedNames = [prefs[@"deviceNames"] isKindOfClass:[NSDictionary class]]
            ? prefs[@"deviceNames"] : @{};
        self.axs_names = [storedNames mutableCopy] ?: [NSMutableDictionary dictionary];

        @try {
            self.axs_devices = [AxsBtCallSpeakerDeviceEnumerator axs_enumerateDevices];
        } @catch (__unused NSException *e) {
            self.axs_devices = @[];
        }
        if (![self.axs_devices isKindOfClass:[NSArray class]]) self.axs_devices = @[];

        // 补全设备名缓存（与设备子页同一套逻辑）。
        BOOL changed = NO;
        for (NSString *address in self.axs_policies) {
            if (![address isKindOfClass:[NSString class]] || address.length == 0) continue;
            id existing = self.axs_names[address];
            if ([existing isKindOfClass:[NSString class]] && [(NSString *)existing length] > 0) continue;
            for (AxsBtCallSpeakerDeviceInfo *d in self.axs_devices) {
                if ([d.address isEqualToString:address] && d.name.length) {
                    self.axs_names[address] = d.name;
                    changed = YES;
                    break;
                }
            }
        }
        if (changed) {
            NSError *error = nil;
            axs_btcallspeaker_writePreference(@"deviceNames", [self.axs_names copy], &error);
        }
    } @catch (__unused NSException *e) {
        self.axs_policies = @{};
        self.axs_names = [NSMutableDictionary dictionary];
        self.axs_devices = @[];
    }
}

#pragma mark - 动态构建“我的设备”分组（PSListController 原生 specifier，不嵌套 tableView）

- (PSSpecifier *)axs_deviceGroupSpecifier {
    for (PSSpecifier *s in self.specifiers) {
        if ([[s propertyForKey:PSIDKey] isEqualToString:kAxsDeviceGroupID]) return s;
    }
    return nil;
}

/// 幂等重建：先移除当前所有带 axs_mac 的设备行，再按最新枚举结果插入到“我的设备”组之后。
- (void)axs_rebuildDeviceSection {
    @try {
        PSSpecifier *group = [self axs_deviceGroupSpecifier];
        if (!group) {
            axs_rootLog(@"rebuild：未找到 axsDeviceGroup，跳过");
            return;
        }

        // 1) 清理旧设备行（无论是否由本方法插入，按 axs_mac 标记识别，保证可重复调用）。
        NSMutableArray<PSSpecifier *> *oldRows = [NSMutableArray array];
        for (PSSpecifier *s in [self.specifiers copy]) {
            if ([s propertyForKey:kAxsMacKey]) [oldRows addObject:s];
        }
        for (PSSpecifier *s in oldRows) {
            @try { [self removeSpecifier:s animated:NO]; } @catch (__unused NSException *e) {}
        }
        self.axs_deviceSpecifiers = [NSMutableArray array];
        axs_rootLog([NSString stringWithFormat:@"rebuild：清理旧行 %lu 个，当前枚举设备 %lu 台",
                     (unsigned long)oldRows.count, (unsigned long)self.axs_devices.count]);

        // 2) 构建新设备行。已设置（启动）的排前面、未设置的排后面，同组内保持枚举原顺序（稳定排序），
        //    方便一眼区分哪些设备已配置；点“启动/关闭”保存后 rebuild 会实时把该行移动到对应分组。
        NSMutableArray<PSSpecifier *> *configuredRows = [NSMutableArray array];
        NSMutableArray<PSSpecifier *> *unconfiguredRows = [NSMutableArray array];
        NSUInteger configured = 0;
        for (AxsBtCallSpeakerDeviceInfo *d in self.axs_devices) {
            if (![d isKindOfClass:[AxsBtCallSpeakerDeviceInfo class]]) continue;
            NSString *mac = d.address ?: @"";
            if (mac.length == 0) continue;

            NSString *cachedName = self.axs_names[mac];
            NSString *displayName = d.name.length ? d.name
                : ([cachedName isKindOfClass:[NSString class]] && cachedName.length ? cachedName : @"未知蓝牙设备");

            NSString *policy = self.axs_policies[mac];
            if (![policy isKindOfClass:[NSString class]] || policy.length == 0) {
                policy = self.axs_policies[axs_btcallspeaker_normalizeAddress(mac)];
            }
            BOOL isSet = [policy isKindOfClass:[NSString class]] && policy.length > 0;
            if (isSet) configured++;
            NSString *status = isSet ? @"已设置" : @"未设置";

            // 第一个参数是 identifier（用唯一 MAC，避免同名设备 id 冲突）；
            // 显示名通过 name / PSNameKey 单独设置。cellType 用 PSTitleValueCell，
            // 与 YinCamera 真机验证过的“自定义 PSTableCell + cellClass”组合一致；
            // 整行点击由本类重写的 tableView:didSelectRowAtIndexPath: 接管，不依赖 PS 对自定义 cell 的 action 分发。
            PSSpecifier *row =
                [PSSpecifier preferenceSpecifierNamed:mac
                                                target:self
                                                   set:nil
                                                   get:nil
                                                detail:nil
                                                  cell:PSTitleValueCell
                                                  edit:nil];
            row.name = displayName;
            [row setProperty:[AxsBtCallSpeakerDeviceRowCell class] forKey:PSCellClassKey];
            [row setProperty:mac forKey:kAxsMacKey];
            [row setProperty:displayName forKey:kAxsNameKey];
            [row setProperty:status forKey:kAxsStatusKey];
            if (isSet) {
                [configuredRows addObject:row];
            } else {
                [unconfiguredRows addObject:row];
            }
        }
        // 已设置在前、未设置在后，拼接成最终插入顺序。
        NSMutableArray<PSSpecifier *> *newRows = [NSMutableArray arrayWithArray:configuredRows];
        [newRows addObjectsFromArray:unconfiguredRows];

        // 3) 逐个插入到“我的设备”组之后（after 上一个，保持顺序；用 YinCamera 真机验证过的 API）。
        PSSpecifier *anchor = group;
        for (PSSpecifier *row in newRows) {
            @try {
                [self insertSpecifier:row afterSpecifier:anchor animated:NO];
                anchor = row;
                [self.axs_deviceSpecifiers addObject:row];
            } @catch (__unused NSException *e) {}
        }

        // 4) 直接把“我的设备”分组标题更新为“已设置 X 台”（用户要求：不再在旁边叠加，
        //    原生 section header 渲染，字体/颜色/位置与系统完全一致，最稳）。
        [self axs_updateDeviceGroupTitle:group configuredCount:configured];
        axs_rootLog([NSString stringWithFormat:@"rebuild：插入新行 %lu 个，已设置 %lu 台",
                     (unsigned long)newRows.count, (unsigned long)configured]);
    } @catch (NSException *e) {
        axs_rootLog([NSString stringWithFormat:@"rebuild 异常：%@", e]);
    }
}

#pragma mark - “我的设备”分组标题直接显示“已设置 X 台”（原生 header，不叠加自定义 view）

/// 更新分组 specifier 的 name（即 section header 标题），并刷新对应 section 的 header。
- (void)axs_updateDeviceGroupTitle:(PSSpecifier *)group configuredCount:(NSUInteger)configured {
    @try {
        NSString *title = [NSString stringWithFormat:@"已设置 %lu 台", (unsigned long)configured];
        // PSSpecifier.name 即 section header 标题（PS 内部通过 name 渲染 header）。
        group.name = title;

        // 刷新该 group 对应的 section header（indexPathForSpecifier 给出 group 所在 indexPath，
        // 其 section 即分组 section）。优先 reloadSpecifier，再用 reloadSections 兜底确保标题重绘。
        @try { [self reloadSpecifier:group]; } @catch (__unused NSException *e) {}

        UITableView *tv = nil;
        @try {
            id table = [self table];
            if ([table isKindOfClass:[UITableView class]]) tv = table;
        } @catch (__unused NSException *e) {}
        if (tv) {
            @try {
                NSIndexPath *ip = [self indexPathForSpecifier:group];
                if (ip) {
                    NSIndexSet *sec = [NSIndexSet indexSetWithIndex:ip.section];
                    [tv reloadSections:sec withRowAnimation:UITableViewRowAnimationNone];
                }
            } @catch (__unused NSException *e) {}
        }
    } @catch (NSException *e) {
        axs_rootLog([NSString stringWithFormat:@"更新分组标题异常：%@", e]);
    }
}

#pragma mark - 自定义设备行：注入 ⓘ 点击回调（照搬 YinCamera 真机验证的 willDisplayCell 模式）

- (void)tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell
forRowAtIndexPath:(NSIndexPath *)indexPath {
    if ([PSListController instancesRespondToSelector:_cmd]) {
        [super tableView:tableView willDisplayCell:cell forRowAtIndexPath:indexPath];
    }
    @try {
        PSSpecifier *spec = [self specifierAtIndexPath:indexPath];
        NSString *rowID = [spec propertyForKey:PSIDKey];

        // 日志直达行：系统 PSTitleValueCell，右侧显示“Filza”+ 箭头，明确可点。
        if ([rowID isEqualToString:kAxsMainLogRowID] || [rowID isEqualToString:kAxsWXLogRowID]) {
            cell.detailTextLabel.text = @"Filza";
            cell.detailTextLabel.textColor = [AxsBtCallSpeakerUI axs_themeColor];
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            return;
        }

        if ([cell isKindOfClass:[AxsBtCallSpeakerDeviceRowCell class]]) {
            AxsBtCallSpeakerDeviceRowCell *rowCell = (AxsBtCallSpeakerDeviceRowCell *)cell;
            NSString *mac = [spec propertyForKey:kAxsMacKey];
            NSString *name = [spec propertyForKey:kAxsNameKey];
            if (![mac isKindOfClass:[NSString class]]) mac = @"";
            if (![name isKindOfClass:[NSString class]]) name = @"";
            __weak typeof(self) weakSelf = self;
            rowCell.onInfoTapped = ^{
                [weakSelf axs_presentDeviceSheetForMAC:mac name:name];
            };
            static NSUInteger axs_loggedRows = 0;
            if (axs_loggedRows < 3) {
                axs_loggedRows++;
                axs_rootLog([NSString stringWithFormat:@"willDisplayCell 设备行 #%lu：%@ (%@)",
                             (unsigned long)indexPath.row, name, mac]);
            }
        }
    } @catch (NSException *e) {
        axs_rootLog([NSString stringWithFormat:@"willDisplayCell 异常：%@", e]);
    }
}

#pragma mark - 设备行点击：整行 / ⓘ 都弹“启动 / 关闭”操作表

// 整行点击由本类接管：设备行弹操作表（不调 super，避免 PS 对自定义 cell 的默认行为）；
// 其余行（启动开关、版本）原样交给 PSListController，保持原生行为。
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    @try {
        PSSpecifier *spec = [self specifierAtIndexPath:indexPath];
        NSString *rowID = [spec propertyForKey:PSIDKey];

        // 日志直达行：自己处理，不调 super（避免 PS 对无 action 行的默认分发）。
        if ([rowID isEqualToString:kAxsMainLogRowID]) {
            [tableView deselectRowAtIndexPath:indexPath animated:YES];
            [self axs_openMainLogInFilza];
            return;
        }
        if ([rowID isEqualToString:kAxsWXLogRowID]) {
            [tableView deselectRowAtIndexPath:indexPath animated:YES];
            [self axs_openWXLogInFilza];
            return;
        }

        // 设置/修改锁屏密码：弹系统安全输入框（绕开 PSTextFieldSpecifier 在 iOS17 上的输入打断问题）。
        if ([rowID isEqualToString:kAxsPasscodeRowID]) {
            [tableView deselectRowAtIndexPath:indexPath animated:YES];
            [self axs_presentPasscodeInputAlert];
            return;
        }

        // 清除已保存的锁屏密码（二次确认，避免误触）。
        if ([rowID isEqualToString:kAxsClearPasscodeRowID]) {
            [tableView deselectRowAtIndexPath:indexPath animated:YES];
            [self axs_confirmClearPasscode];
            return;
        }

        NSString *mac = [spec propertyForKey:kAxsMacKey];
        if ([mac isKindOfClass:[NSString class]] && mac.length > 0) {
            [tableView deselectRowAtIndexPath:indexPath animated:YES];
            NSString *name = [spec propertyForKey:kAxsNameKey];
            if (![name isKindOfClass:[NSString class]]) name = @"";
            axs_rootLog([NSString stringWithFormat:@"didSelect 设备行：%@ (%@)", name, mac]);
            [self axs_presentDeviceSheetForMAC:mac name:name];
            return;
        }
    } @catch (NSException *e) {
        axs_rootLog([NSString stringWithFormat:@"didSelect 异常：%@", e]);
    }

    if ([PSListController instancesRespondToSelector:_cmd]) {
        [super tableView:tableView didSelectRowAtIndexPath:indexPath];
    }
}

// 设备行给一个确定的 52pt 高度（容纳 28pt ⓘ 与两行文字）；其余行沿用 PS 原生高度。
- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    @try {
        PSSpecifier *spec = [self specifierAtIndexPath:indexPath];
        NSString *mac = [spec propertyForKey:kAxsMacKey];
        if ([mac isKindOfClass:[NSString class]] && mac.length > 0) {
            return 52.0;
        }
    } @catch (__unused NSException *e) {}

    if ([PSListController instancesRespondToSelector:_cmd]) {
        return [super tableView:tableView heightForRowAtIndexPath:indexPath];
    }
    return UITableViewAutomaticDimension;
}

- (void)axs_presentDeviceSheetForMAC:(NSString *)mac name:(NSString *)name {
    if (mac.length == 0) return;
    axs_rootLog([NSString stringWithFormat:@"弹出设备操作表：%@ (%@)", name, mac]);
    [AxsBtCallSpeakerUI axs_hapticLight];

    NSString *title = name.length ? name : mac;
    UIAlertController *sheet =
        [UIAlertController alertControllerWithTitle:title
                                            message:@"启动后，该设备通话时自动免提，贴耳自动听筒。"
                                     preferredStyle:UIAlertControllerStyleActionSheet];
    if (sheet.popoverPresentationController) {
        sheet.popoverPresentationController.sourceView = self.view;
        sheet.popoverPresentationController.sourceRect =
            CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
        sheet.popoverPresentationController.permittedArrowDirections = 0;
    }

    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"启动"
                                              style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *action) {
        [AxsBtCallSpeakerUI axs_hapticSuccess];
        [weakSelf axs_setDevicePolicy:kAxsPolicySpeaker mac:mac name:name];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"关闭"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(__unused UIAlertAction *action) {
        [AxsBtCallSpeakerUI axs_hapticWarning];
        [weakSelf axs_setDevicePolicy:nil mac:mac name:name];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)axs_setDevicePolicy:(NSString *)policy mac:(NSString *)mac name:(NSString *)name {
    NSMutableDictionary *policies = [self.axs_policies mutableCopy] ?: [NSMutableDictionary dictionary];
    NSMutableDictionary *names = [self.axs_names mutableCopy] ?: [NSMutableDictionary dictionary];

    if (policy.length) {
        policies[mac] = policy;
        if (name.length) names[mac] = name;
    } else {
        [policies removeObjectForKey:mac];
        // 保留设备名缓存，便于设备暂时枚举不到时仍能按名称匹配；状态只看 policy。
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

    self.axs_policies = policies;
    self.axs_names = names;
    axs_rootLog([NSString stringWithFormat:@"设备策略已保存：%@ -> %@（%@）",
                 mac, policy.length ? policy : @"<移除>", name]);
    [self axs_rebuildDeviceSection];

    [AxsBtCallSpeakerUI axs_showToast:policy.length ? @"已启动" : @"已关闭"];
}

#pragma mark - 手动刷新（通知常驻进程重写蓝牙缓存，随后多次补读）

- (void)axs_refreshDevices {
    [AxsBtCallSpeakerUI axs_hapticLight];
    NSDate *now = [NSDate date];
    if (!self.axs_lastRefreshPostAt ||
        [now timeIntervalSinceDate:self.axs_lastRefreshPostAt] > 1.5) {
        self.axs_lastRefreshPostAt = now;
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                               (__bridge CFStringRef)@"com.axs.btcallspeaker.refresh-devices",
                                               NULL, NULL, YES);
    }
    [self axs_reloadDeviceData];
    [self axs_rebuildDeviceSection];

    for (NSNumber *delay in @[@0.3, @0.9, @1.8]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self axs_reloadDeviceData];
            [self axs_rebuildDeviceSection];
        });
    }
}

#pragma mark - 偏好读写（面板是唯一写入方，原子写 plist 并广播）

- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:PSKeyNameKey];
    if (key.length == 0) return nil;

    id value = axs_btcallspeaker_readPreferences()[key] ?: [specifier propertyForKey:PSDefaultValueKey];
    return value;
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:PSKeyNameKey];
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
}

#pragma mark - 锁屏密码：弹窗输入（系统安全文本框，绕开 PSTextFieldSpecifier 输入打断）

/// 动态刷新“设置/修改锁屏密码”行的标题，让用户一眼看出是否已绑定。
- (void)axs_refreshPasscodeRowLabel {
    @try {
        PSSpecifier *row = nil;
        for (PSSpecifier *s in self.specifiers) {
            if ([[s propertyForKey:PSIDKey] isEqualToString:kAxsPasscodeRowID]) { row = s; break; }
        }
        if (!row) return;
        BOOL has = [AxsBtCallSpeakerPasscodeCrypto axs_hasPasscode];
        NSString *label = has ? @"修改锁屏密码（已绑定）" : @"设置锁屏密码";
        row.name = label;
        @try { [self reloadSpecifier:row]; } @catch (__unused NSException *e) {}
    } @catch (__unused NSException *e) {}
}

/// 点“设置/修改锁屏密码”：弹系统 UIAlertController，内含 secureTextEntry 输入框。
/// 这是 iOS 上最稳的密码录入方式（标准组件、键盘正常、不依赖 PS 文本框 cell 生命周期）。
- (void)axs_presentPasscodeInputAlert {
    [AxsBtCallSpeakerUI axs_hapticLight];
    BOOL has = [AxsBtCallSpeakerPasscodeCrypto axs_hasPasscode];

    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:has ? @"修改锁屏密码" : @"设置锁屏密码"
                                            message:@"输入手机当前的锁屏密码，仅以 AES 加密保存在本机，用于锁屏来电时自动解锁。不会写入任何日志。"
                                     preferredStyle:UIAlertControllerStyleAlert];

    __weak typeof(self) weakSelf = self;
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.secureTextEntry = YES;
        tf.placeholder = @"输入锁屏密码";
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.keyboardType = UIKeyboardTypeDefault; // 兼容数字/字母数字混合密码
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];

    UIAlertAction *save = [UIAlertAction actionWithTitle:@"保存"
                                                   style:UIAlertActionStyleDefault
                                                 handler:^(__unused UIAlertAction *action) {
        UITextField *tf = alert.textFields.firstObject;
        NSString *plain = [tf.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (plain.length == 0) {
            [weakSelf axs_showPasscodeAlertWithTitle:@"密码为空"
                                             message:@"请输入锁屏密码；若要清除已保存的密码，请点下方“清除已保存密码”。"];
            return;
        }
        NSError *error = nil;
        BOOL ok = [AxsBtCallSpeakerPasscodeCrypto axs_savePasscode:plain error:&error];
        if (!ok) {
            axs_rootLog([NSString stringWithFormat:@"锁屏密码保存失败：%@；诊断=%@",
                         error.localizedDescription ?: @"未知错误",
                         [AxsBtCallSpeakerPasscodeCrypto axs_diagnosticInfo]]);
            [weakSelf axs_showPasscodeAlertWithTitle:@"密码未保存"
                                             message:error.localizedDescription ?: @"加密写入失败，请重试。"];
            return;
        }
        NSDictionary *saveDiag = [AxsBtCallSpeakerPasscodeCrypto axs_lastSaveDiagnostic];
        axs_rootLog([NSString stringWithFormat:
                     @"锁屏密码已加密保存（密文长度=%@，明文长度=%@，同进程回读成功=%@，v2密钥指纹=%@）。\n  进程诊断=%@",
                     saveDiag[@"cipherLength"] ?: @"?",
                     saveDiag[@"plainLength"] ?: @"?",
                     saveDiag[@"readbackOk"] ?: @"?",
                     saveDiag[@"v2keyFP"] ?: @"?",
                     [AxsBtCallSpeakerPasscodeCrypto axs_diagnosticInfo]]);
        [AxsBtCallSpeakerUI axs_hapticSuccess];
        [weakSelf axs_refreshPasscodeRowLabel];
        [AxsBtCallSpeakerUI axs_showToast:@"锁屏密码已保存"];
    }];
    [alert addAction:save];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    // 让保存按钮在输入为空时也可点（点击后给提示），避免用户以为卡死；不做 enabled 绑定。
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)axs_showPasscodeAlertWithTitle:(NSString *)title message:(NSString *)message {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:message
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

#pragma mark - 清除锁屏密码（二次确认）

- (void)axs_confirmClearPasscode {
    if (![AxsBtCallSpeakerPasscodeCrypto axs_hasPasscode]) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"提示"
                                                                       message:@"当前还没有保存锁屏密码。"
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"清除锁屏密码"
                                                                   message:@"确定删除已保存的锁屏密码吗？删除后锁屏视频自动接听将无法解锁。"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"清除" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        [AxsBtCallSpeakerPasscodeCrypto axs_clearPasscode];
        [AxsBtCallSpeakerUI axs_hapticLight];
        axs_rootLog(@"锁屏密码已由用户清除（密文已删除）。");
        [self reloadSpecifiers];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Filza 一键直达日志（插件主日志 + 微信通话日志）

/// 确保文件存在：不存在则创建并写入一行占位说明，保证 Filza 一定能定位到具体文件。
/// 同时把文件/目录权限放宽到 0666/0777，确保 SpringBoard、微信等不同进程都能追加写入。
- (BOOL)axs_ensureFileAtPath:(NSString *)path {
    if (path.length == 0) return NO;
    NSFileManager *fm = [NSFileManager defaultManager];
    @try {
        NSString *dir = [path stringByDeletingLastPathComponent];
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES
                      attributes:@{NSFilePosixPermissions: @0777} error:nil];
        [fm setAttributes:@{NSFilePosixPermissions: @0777} ofItemAtPath:dir error:nil];
        if (![fm fileExistsAtPath:path]) {
            NSString *note = [NSString stringWithFormat:
                              @"[BtCallSpeaker] 该日志文件由设置页于 %@ 创建；插件运行后会在此追加日志。\n",
                              [NSDate date]];
            NSError *err = nil;
            BOOL ok = [note writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&err];
            if (!ok) {
                axs_rootLog([NSString stringWithFormat:@"创建日志文件失败 %@：%@", path, err.localizedDescription]);
                return NO;
            }
        }
        // 无论新建还是已存在，都尝试放宽为全局可读写（失败不影响打开）。
        [fm setAttributes:@{NSFilePosixPermissions: @0666} ofItemAtPath:path error:nil];
        return YES;
    } @catch (NSException *e) {
        axs_rootLog([NSString stringWithFormat:@"ensureFile 异常 %@：%@", path, e]);
        return NO;
    }
}

/// 用 Filza 打开并高亮指定文件（官方 scheme：filza://view/<不带前导斜杠的绝对路径>）。
/// 不依赖 canOpenURL 白名单（PreferenceBundle 宿主是 Preferences，改不了其 Info.plist），
/// 直接 openURL，completion 失败再弹兜底（复制路径 / 安装 Filza 提示）。
- (void)axs_openFilzaAtPath:(NSString *)path {
    if (path.length == 0) return;
    [AxsBtCallSpeakerUI axs_hapticLight];

    NSString *rel = [path hasPrefix:@"/"] ? [path substringFromIndex:1] : path;
    NSString *encoded = [rel stringByAddingPercentEncodingWithAllowedCharacters:
                         [NSCharacterSet URLPathAllowedCharacterSet]] ?: rel;
    NSString *urlString = [NSString stringWithFormat:@"filza://view/%@", encoded];
    NSURL *url = [NSURL URLWithString:urlString];

    axs_rootLog([NSString stringWithFormat:@"Filza 跳转：%@", urlString]);
    if (!url) {
        [self axs_showFilzaUnavailableForPath:path];
        return;
    }

    __weak typeof(self) weakSelf = self;
    [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:^(BOOL success) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!success) {
                // 官方简写 scheme 再兜底一次：filza://<绝对路径>
                NSString *alt = [NSString stringWithFormat:@"filza://%@", encoded];
                NSURL *altURL = [NSURL URLWithString:alt];
                if (altURL) {
                    [[UIApplication sharedApplication] openURL:altURL options:@{} completionHandler:^(BOOL altSuccess) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            if (!altSuccess) [weakSelf axs_showFilzaUnavailableForPath:path];
                        });
                    }];
                } else {
                    [weakSelf axs_showFilzaUnavailableForPath:path];
                }
            }
        });
    }];
}

/// Filza 未安装 / 跳转失败兜底：提示并提供复制路径。
- (void)axs_showFilzaUnavailableForPath:(NSString *)path {
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:@"无法打开 Filza"
                                            message:[NSString stringWithFormat:
                                                     @"未检测到 Filza 或跳转被拦截。\n请确认已安装 Filza，或复制路径后在 Filza 中手动粘贴打开：\n%@", path]
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"复制路径"
                                              style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *a) {
        [UIPasteboard generalPasteboard].string = path;
        [AxsBtCallSpeakerUI axs_showToast:@"路径已复制"];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

/// 插件主日志：优先打开“已存在且非空”的候选，否则确保首选文件存在后打开。
- (void)axs_openMainLogInFilza {
    NSArray<NSString *> *candidates = @[
        kAxsMainLogPrimaryPath,
        @"/var/mobile/Media/BtCallSpeaker.log",
        @"/var/mobile/BtCallSpeaker.log",
    ];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *target = nil;
    for (NSString *p in candidates) {
        @try {
            if ([fm fileExistsAtPath:p]) {
                NSDictionary *attr = [fm attributesOfItemAtPath:p error:nil];
                if ([attr fileSize] > 0) { target = p; break; }
            }
        } @catch (__unused NSException *e) {}
    }
    if (!target) {
        target = kAxsMainLogPrimaryPath;
        [self axs_ensureFileAtPath:target];
    }
    [self axs_openFilzaAtPath:target];
}

/// 扫描微信沙盒容器内的 BtCallSpeakerWX.log（通过容器元数据识别 com.tencent.xin）。
- (NSArray<NSString *> *)axs_findWeChatSandboxLogs {
    NSMutableArray<NSString *> *result = [NSMutableArray array];
    NSString *root = @"/var/mobile/Containers/Data/Application";
    NSFileManager *fm = [NSFileManager defaultManager];
    @try {
        NSArray<NSString *> *dirs = [fm contentsOfDirectoryAtPath:root error:nil];
        for (NSString *uuid in dirs) {
            if (uuid.length != 36) continue; // 仅 UUID 形态目录
            NSString *container = [root stringByAppendingPathComponent:uuid];
            NSString *meta = [container stringByAppendingPathComponent:
                              @".com.apple.mobile_container_manager_metadata.plist"];
            NSDictionary *md = [NSDictionary dictionaryWithContentsOfFile:meta];
            NSString *identifier = md[@"MCMMetadataIdentifier"];
            if (![identifier isKindOfClass:[NSString class]] ||
                ![identifier isEqualToString:@"com.tencent.xin"]) {
                continue;
            }
            NSString *log = [container stringByAppendingPathComponent:@"Documents/BtCallSpeakerWX.log"];
            if ([fm fileExistsAtPath:log]) [result addObject:log];
        }
    } @catch (NSException *e) {
        axs_rootLog([NSString stringWithFormat:@"扫描微信沙盒异常：%@", e]);
    }
    return result;
}

/// 微信通话日志：汇总固定全局候选 + 微信沙盒候选，按“存在且非空”筛选。
- (void)axs_openWXLogInFilza {
    [AxsBtCallSpeakerUI axs_hapticLight];

    NSMutableArray<NSString *> *all = [NSMutableArray array];
    [all addObjectsFromArray:axs_wxLogFixedCandidates()];
    [all addObjectsFromArray:[self axs_findWeChatSandboxLogs]];

    // 去重（保持顺序）。
    NSMutableArray<NSString *> *unique = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSString *p in all) {
        if (p.length && ![seen containsObject:p]) {
            [seen addObject:p];
            [unique addObject:p];
        }
    }

    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *existing = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSNumber *> *sizeMap = [NSMutableDictionary dictionary];
    for (NSString *p in unique) {
        @try {
            if ([fm fileExistsAtPath:p]) {
                NSDictionary *attr = [fm attributesOfItemAtPath:p error:nil];
                unsigned long long size = [attr fileSize];
                [existing addObject:p];
                sizeMap[p] = @(size);
            }
        } @catch (__unused NSException *e) {}
    }

    if (existing.count == 1) {
        [self axs_openFilzaAtPath:existing.firstObject];
        return;
    }

    if (existing.count > 1) {
        // 多个位置都有日志（常见于全局与沙盒同时存在）：让用户选最新/最大的一个。
        NSMutableArray<NSString *> *sorted = [existing mutableCopy];
        [sorted sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            return [sizeMap[b] compare:sizeMap[a]]; // 大的在前
        }];
        UIAlertController *sheet =
            [UIAlertController alertControllerWithTitle:@"选择微信日志位置"
                                                message:@"检测到多个日志文件，建议选择最大（最新）的一个。"
                                         preferredStyle:UIAlertControllerStyleActionSheet];
        if (sheet.popoverPresentationController) {
            sheet.popoverPresentationController.sourceView = self.view;
            sheet.popoverPresentationController.sourceRect =
                CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
            sheet.popoverPresentationController.permittedArrowDirections = 0;
        }
        __weak typeof(self) weakSelf = self;
        for (NSString *p in sorted) {
            NSString *title = [NSString stringWithFormat:@"%@（%llu B）", p, [sizeMap[p] unsignedLongLongValue]];
            [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault
                                                  handler:^(__unused UIAlertAction *a) {
                [weakSelf axs_openFilzaAtPath:p];
            }]];
        }
        [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:sheet animated:YES completion:nil];
        return;
    }

    // 一个都不存在：创建首选全局路径并打开，同时提示先打开微信/打一通电话。
    NSString *primary = axs_wxLogFixedCandidates().firstObject;
    BOOL created = [self axs_ensureFileAtPath:primary];
    if (created) {
        [self axs_openFilzaAtPath:primary];
        [AxsBtCallSpeakerUI axs_showToast:@"微信日志将在打开微信通话后写入"];
    } else {
        // 连创建都失败（权限）：退而打开 /var/mobile/Documents 目录。
        NSString *dir = @"/var/mobile/Documents";
        [self axs_openFilzaAtPath:dir];
        [self axs_showFilzaUnavailableForPath:primary];
    }
}

#pragma mark - 保存失败提示（后台仍静默写 BtCallSpeaker.prefs.log 供排查）

- (void)axs_showSaveError:(NSError *)error {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"设置未保存"
                                                                   message:error.localizedDescription ?: @"请检查配置文件写入权限。"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
