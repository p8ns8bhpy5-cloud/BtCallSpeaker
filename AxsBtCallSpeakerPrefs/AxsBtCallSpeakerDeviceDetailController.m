#import "AxsBtCallSpeakerDeviceDetailController.h"
#import "AxsBtCallSpeakerDeviceEnumerator.h"
#import "AxsBtCallSpeakerPreferences.h"
#import "AxsBtCallSpeakerUI.h"

static NSString *const kAxsDetailSpeaker = @"speaker";
static NSString *const kAxsDetailEarpiece = @"earpiece";
static NSString *const kAxsDetailSpeakerProximity = @"speaker_proximity";

@interface AxsBtCallSpeakerDeviceDetailController ()
@property (nonatomic, strong) AxsBtCallSpeakerDeviceInfo *device;
@property (nonatomic, copy) NSString *policy;
@property (nonatomic, copy) void (^onChanged)(NSString *_Nullable policy);
@end

@implementation AxsBtCallSpeakerDeviceDetailController

- (instancetype)initWithDevice:(AxsBtCallSpeakerDeviceInfo *)device
                        policy:(NSString *)policy
                     onChanged:(void (^)(NSString *_Nullable))onChanged {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _device = device;
        _policy = [policy copy];
        _onChanged = [onChanged copy];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.device.name.length ? self.device.name : @"蓝牙设备";
    self.tableView.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.tableView.rowHeight = 52;
    self.tableView.separatorInset = UIEdgeInsetsMake(0, 20, 0, 16);
    [self.tableView registerClass:[UITableViewCell class] forCellReuseIdentifier:@"detail"];
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 3;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 1;  // 设备类型
    if (section == 1) return 3;  // 三种通话方式
    return 1;                     // 清除此设备设置
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return section == 1 ? @"来电通话方式" : nil;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 1) {
        return @"免提：接通后自动切到手机扬声器；听筒：接通后自动切到手机听筒；免提贴耳听筒：默认免提，贴耳时自动切听筒，拿开恢复免提。";
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"detail" forIndexPath:indexPath];
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.textLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightRegular];
    cell.textLabel.textColor = [UIColor labelColor];
    cell.detailTextLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightRegular];
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];

    if (indexPath.section == 0) {
        // 设备类型：只读展示系统识别结果（不提供修改）。
        cell.textLabel.text = @"设备类型";
        cell.detailTextLabel.text = self.device.deviceType.length ? self.device.deviceType : @"蓝牙设备";
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }

    if (indexPath.section == 2) {
        // 清除该设备的策略（等价于旧版“不使用此设备”）。
        cell.textLabel.text = @"清除此设备设置";
        cell.textLabel.textColor = [UIColor systemRedColor];
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        return cell;
    }

    NSArray<NSDictionary *> *options = @[
        @{@"value": kAxsDetailSpeaker, @"title": @"免提"},
        @{@"value": kAxsDetailEarpiece, @"title": @"听筒"},
        @{@"value": kAxsDetailSpeakerProximity, @"title": @"免提贴耳听筒"},
    ];
    NSDictionary *opt = options[indexPath.row];
    cell.textLabel.text = opt[@"title"];
    NSString *value = opt[@"value"];
    if ([self.policy isEqualToString:value]) {
        cell.accessoryType = UITableViewCellAccessoryCheckmark;
        cell.tintColor = [UIColor systemBlueColor];
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    if (indexPath.section == 2) {
        // 清除该设备策略并返回列表（axs_savePolicy:nil 内部会回调 onChanged 刷新列表）。
        [AxsBtCallSpeakerUI axs_hapticWarning];
        self.policy = nil;
        [self axs_savePolicy:nil];
        [self.navigationController popViewControllerAnimated:YES];
        return;
    }

    if (indexPath.section != 1) return;

    NSArray<NSString *> *values = @[kAxsDetailSpeaker, kAxsDetailEarpiece, kAxsDetailSpeakerProximity];
    NSString *value = values[indexPath.row];
    if ([self.policy isEqualToString:value]) return;

    [AxsBtCallSpeakerUI axs_hapticSelection];
    self.policy = value;
    [self axs_savePolicy:value];
    [tableView reloadSections:[NSIndexSet indexSetWithIndex:1] withRowAnimation:UITableViewRowAnimationNone];
}

#pragma mark - 保存

- (void)axs_savePolicy:(NSString *)policy {
    NSDictionary *prefs = axs_btcallspeaker_readPreferences();
    NSMutableDictionary *policies = [prefs[@"devicePolicies"] isKindOfClass:[NSDictionary class]]
        ? [prefs[@"devicePolicies"] mutableCopy] : [NSMutableDictionary dictionary];
    NSMutableDictionary *names = [prefs[@"deviceNames"] isKindOfClass:[NSDictionary class]]
        ? [prefs[@"deviceNames"] mutableCopy] : [NSMutableDictionary dictionary];

    if (policy.length) {
        policies[self.device.address] = policy;
        if (self.device.name.length) names[self.device.address] = self.device.name;
    } else {
        [policies removeObjectForKey:self.device.address];
        [names removeObjectForKey:self.device.address];
    }

    NSError *error = nil;
    if (!axs_btcallspeaker_writePreference(@"devicePolicies", policies, &error)) {
        [self axs_showSaveError:error];
        return;
    }
    axs_btcallspeaker_writePreference(@"deviceNames", names, nil);

    if (self.onChanged) self.onChanged(policy);
}

- (void)axs_showSaveError:(NSError *)error {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"设置未保存"
                                                                   message:error.localizedDescription ?: @"请检查配置文件写入权限。"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
