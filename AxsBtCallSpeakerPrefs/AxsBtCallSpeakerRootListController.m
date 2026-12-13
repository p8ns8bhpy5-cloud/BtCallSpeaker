#import "AxsBtCallSpeakerRootListController.h"
#import "AxsBtCallSpeakerPreferences.h"
#import "AxsBtCallSpeakerDeviceRowCell.h"
#import "AxsBtCallSpeakerLogViewController.h"
#import "AxsBtCallSpeakerUI.h"
#import "AxsBtCallSpeakerDeviceStore.h"
#import "AxsBtCallSpeakerAddress.h"
#import "AxsBtCallSpeakerDeviceEnumerator.h"
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>

static NSString *const kAxsDeviceGroupID = @"axsDeviceGroup";
static NSString *const kAxsMacKey = @"axs_mac";
static NSString *const kAxsNameKey = @"axs_name";
static NSString *const kAxsStatusKey = @"axs_status";
static NSString *const kAxsPolicySpeaker = @"speaker";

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

        // 2) 构建新设备行。
        NSMutableArray<PSSpecifier *> *newRows = [NSMutableArray array];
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
            [newRows addObject:row];
        }

        // 3) 逐个插入到“我的设备”组之后（after 上一个，保持顺序；用 YinCamera 真机验证过的 API）。
        PSSpecifier *anchor = group;
        for (PSSpecifier *row in newRows) {
            @try {
                [self insertSpecifier:row afterSpecifier:anchor animated:NO];
                anchor = row;
                [self.axs_deviceSpecifiers addObject:row];
            } @catch (__unused NSException *e) {}
        }

        // 4) 分组 footer 统计 / 空状态引导。
        NSString *footer;
        if (self.axs_devices.count == 0) {
            footer = @"未读取到蓝牙设备，请先在系统“设置 → 蓝牙”中配对或连接设备，再点右上角刷新。";
        } else {
            footer = [NSString stringWithFormat:@"共 %lu 台 · 已设置 %lu 台。点设备或右侧 ⓘ 选择“启动 / 关闭”。",
                      (unsigned long)self.axs_devices.count, (unsigned long)configured];
        }
        [group setProperty:footer forKey:PSFooterTextGroupKey];
        @try { [self reloadSpecifier:group]; } @catch (__unused NSException *e) {}
        axs_rootLog([NSString stringWithFormat:@"rebuild：插入新行 %lu 个，已设置 %lu 台",
                     (unsigned long)newRows.count, (unsigned long)configured]);
    } @catch (NSException *e) {
        axs_rootLog([NSString stringWithFormat:@"rebuild 异常：%@", e]);
    }
}

#pragma mark - 自定义设备行：注入 ⓘ 点击回调（照搬 YinCamera 真机验证的 willDisplayCell 模式）

- (void)tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell
forRowAtIndexPath:(NSIndexPath *)indexPath {
    if ([PSListController instancesRespondToSelector:_cmd]) {
        [super tableView:tableView willDisplayCell:cell forRowAtIndexPath:indexPath];
    }
    @try {
        if ([cell isKindOfClass:[AxsBtCallSpeakerDeviceRowCell class]]) {
            AxsBtCallSpeakerDeviceRowCell *rowCell = (AxsBtCallSpeakerDeviceRowCell *)cell;
            PSSpecifier *spec = [self specifierAtIndexPath:indexPath];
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
// 其余行（启动开关、日志、Filza、版本）原样交给 PSListController，保持原生行为。
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    @try {
        PSSpecifier *spec = [self specifierAtIndexPath:indexPath];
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

#pragma mark - Actions（日志 / Filza）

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

- (void)axs_showSaveError:(NSError *)error {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"设置未保存"
                                                                   message:error.localizedDescription ?: @"请检查配置文件写入权限。"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
