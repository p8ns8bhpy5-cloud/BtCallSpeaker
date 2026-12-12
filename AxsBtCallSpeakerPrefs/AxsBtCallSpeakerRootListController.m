#import "AxsBtCallSpeakerRootListController.h"
#import "AxsBtCallSpeakerPreferences.h"
#import "AxsBtCallSpeakerDeviceListController.h"
#import "AxsBtCallSpeakerLogViewController.h"
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>

@interface AxsBtCallSpeakerRootListController ()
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
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self axs_btcs_refreshDynamicTitles];
    [self reloadSpecifiers];
}

#pragma mark - 动态标题（已选设备数 / 灵敏度当前值）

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
        } else if ([key isEqualToString:@"shakeSensitivity"]) {
            NSString *s = prefs[@"shakeSensitivity"];
            if (![s isKindOfClass:[NSString class]] || s.length == 0) s = @"normal";
            NSString *display = @{@"high": @"灵敏", @"normal": @"标准", @"low": @"迟钝"}[s] ?: @"标准";
            [spec setName:[NSString stringWithFormat:@"摇一摇灵敏度：%@", display]];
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
    [self axs_btcs_refreshDynamicTitles];
}

#pragma mark - Actions

- (void)axs_btcs_openDevices:(PSSpecifier *)spec {
    AxsBtCallSpeakerDeviceListController *vc = [[AxsBtCallSpeakerDeviceListController alloc] init];
    [self.navigationController pushViewController:vc animated:YES];
}

- (void)axs_btcs_chooseSensitivity:(PSSpecifier *)spec {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"摇一摇灵敏度"
                                                                   message:@"数值越低越灵敏，越容易触发。"
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    if (sheet.popoverPresentationController) {
        sheet.popoverPresentationController.sourceView = self.view;
        sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds),
                                                                   CGRectGetMidY(self.view.bounds), 1, 1);
        sheet.popoverPresentationController.permittedArrowDirections = 0;
    }
    NSArray *choices = @[@[@"灵敏", @"high"], @[@"标准", @"normal"], @[@"迟钝", @"low"]];
    for (NSArray *pair in choices) {
        [sheet addAction:[UIAlertAction actionWithTitle:pair[0] style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            NSError *error = nil;
            if (axs_btcallspeaker_writePreference(@"shakeSensitivity", pair[1], &error)) {
                [self axs_btcs_refreshDynamicTitles];
                [self reloadSpecifiers];
            } else {
                [self axs_btcs_showError:error];
            }
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)axs_btcs_openLog:(PSSpecifier *)spec {
    AxsBtCallSpeakerLogViewController *vc = [[AxsBtCallSpeakerLogViewController alloc] init];
    [self.navigationController pushViewController:vc animated:YES];
}

- (void)axs_btcs_openFilza:(PSSpecifier *)spec {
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
