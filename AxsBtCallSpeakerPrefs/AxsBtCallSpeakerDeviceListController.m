#import "AxsBtCallSpeakerDeviceListController.h"
#import "AxsBtCallSpeakerDeviceEnumerator.h"
#import "AxsBtCallSpeakerPreferences.h"
#import "AxsBtCallSpeakerAddress.h"

static NSString *const kAxsPolicySpeaker = @"speaker";
static NSString *const kAxsPolicyEarpiece = @"earpiece";

@interface AxsBtCallSpeakerDeviceListController ()
@property (nonatomic, strong) NSArray<AxsBtCallSpeakerDeviceInfo *> *devices;
@property (nonatomic, strong) NSDictionary<NSString *, NSString *> *policies;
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

    UILabel *header = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, self.view.bounds.size.width, 56)];
    header.numberOfLines = 0;
    header.textAlignment = NSTextAlignmentCenter;
    header.font = [UIFont systemFontOfSize:13];
    header.textColor = [UIColor secondaryLabelColor];
    header.text = @"勾选设备并选择来电方式。\n当该蓝牙设备连接时，来电接通会按所选方式切换音频。";
    self.tableView.tableHeaderView = header;

    [self axs_reload];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self axs_reload];
}

- (void)axs_refresh {
    [self axs_reload];
    [self.tableView reloadData];
}

- (void)axs_reload {
    self.policies = axs_btcallspeaker_readPreferences()[@"devicePolicies"];
    if (![self.policies isKindOfClass:[NSDictionary class]]) self.policies = @{};
    self.devices = [AxsBtCallSpeakerDeviceEnumerator axs_enumerateDevices];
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
        cell.textLabel.text = @"未发现已配对蓝牙设备";
        cell.textLabel.textColor = [UIColor secondaryLabelColor];
        cell.detailTextLabel.text = @"请先在系统“设置 → 蓝牙”中配对设备，再点右上角刷新。";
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
    if (policy.length) policies[address] = policy;
    else [policies removeObjectForKey:address];

    NSError *error = nil;
    if (!axs_btcallspeaker_writePreference(@"devicePolicies", policies, &error)) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"设置未保存"
                                                                       message:error.localizedDescription ?: @"请检查配置文件写入权限。"
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    self.policies = policies;
    [self.tableView reloadData];
}

@end
