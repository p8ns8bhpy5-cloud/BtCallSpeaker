#import "AxsBtCallSpeakerRootListController.h"
#import "AxsBtCallSpeakerHomeViewController.h"

/// PreferenceLoader 入口控制器（PSListController 子类，保证 isController 实例化与导航栈兼容）。
/// 自身不使用任何 plist specifier，只作为容器承载纯 UIKit 的 HomeViewController，
/// 从而既满足 PreferenceLoader 惯例，又完全自控系统蓝牙风格布局。
@interface AxsBtCallSpeakerRootListController ()
@property (nonatomic, strong) AxsBtCallSpeakerHomeViewController *homeVC;
@end

@implementation AxsBtCallSpeakerRootListController

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = @"蓝牙通话免提";
    self.navigationItem.title = @"蓝牙通话免提";

    // 不加载任何 plist specifier；隐藏 PSListController 自带 tableView，
    // 避免它拦截触摸或在底部留空（实际界面由 HomeVC 子控制器承载）。
    self.tableView.hidden = YES;

    AxsBtCallSpeakerHomeViewController *home = [[AxsBtCallSpeakerHomeViewController alloc] init];
    self.homeVC = home;
    [self addChildViewController:home];
    home.view.frame = self.view.bounds;
    home.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:home.view];
    [home didMoveToParentViewController:self];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 容器标题固定；子页面返回时保持。
    self.navigationItem.title = @"蓝牙通话免提";
}

@end
