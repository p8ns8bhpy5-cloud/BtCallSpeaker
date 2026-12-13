#import "AxsBtCallSpeakerRootListController.h"
#import "AxsBtCallSpeakerHomeViewController.h"
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>

/// PreferenceLoader 入口控制器（PSListController 子类，满足 PreferenceLoader
/// controllerForSpecifier: 对 PSViewController 子类的强制要求）。
///
/// 自身不展示任何 plist specifier（自带 tableView 隐藏），只负责：
/// 1) 提供非空 specifiers，保证 PSListController 生命周期正常（v1.5.0-16 闪退根因：
///    空壳未实现 specifiers getter / 未 loadSpecifiersFromPlistName）；
/// 2) 作为容器承载纯 UIKit 的 AxsBtCallSpeakerHomeViewController（仿系统蓝牙主页）。
@interface AxsBtCallSpeakerRootListController ()
@property (nonatomic, strong) AxsBtCallSpeakerHomeViewController *homeVC;
@end

@implementation AxsBtCallSpeakerRootListController

#pragma mark - PSListController 生命周期（关键：必须返回非空 specifiers）

- (NSMutableArray *)specifiers {
    if (!_specifiers) {
        @try {
            // 与 v1.4.1（真机验证可正常打开）一致：从 Root.plist 加载并 mutableCopy。
            _specifiers = [[self loadSpecifiersFromPlistName:@"AxsBtCallSpeakerRoot" target:self] mutableCopy];
        } @catch (__unused NSException *e) {
            _specifiers = nil;
        }
        // 兜底：即使 plist 加载异常也保证非空，避免 PSListController 内部对 nil specifiers 崩溃。
        if (!_specifiers) {
            _specifiers = [NSMutableArray array];
        }
    }
    return _specifiers;
}

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = @"蓝牙通话免提";
    self.navigationItem.title = @"蓝牙通话免提";

    // PSListController 自带 tableView 仅用于满足其 specifier 数据源/生命周期，
    // 实际界面由 HomeVC 子控制器承载，隐藏它避免空表与触摸拦截。
    self.tableView.hidden = YES;

    AxsBtCallSpeakerHomeViewController *home = [[AxsBtCallSpeakerHomeViewController alloc] init];
    self.homeVC = home;
    [self addChildViewController:home];
    home.view.frame = self.view.bounds;
    home.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:home.view];
    [home didMoveToParentViewController:self];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    // 初始 bounds 可能尚未按导航栏/安全区定稿，布局时显式同步一次子控制器视图。
    if (self.homeVC && !CGRectEqualToRect(self.homeVC.view.frame, self.view.bounds)) {
        self.homeVC.view.frame = self.view.bounds;
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.navigationItem.title = @"蓝牙通话免提";
    // HomeVC 作为子控制器，其 viewWillAppear 由 UIKit 容器自动转发，会自行 axs_reload；
    // 这里不重复调用，避免与自动转发叠加造成多余刷新（axs_reload 本身幂等）。
}

@end
