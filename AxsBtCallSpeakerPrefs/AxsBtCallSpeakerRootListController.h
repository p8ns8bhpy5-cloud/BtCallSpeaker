#pragma once

#import <Preferences/PSListController.h>

/// PreferenceLoader 入口控制器（PreferenceLoader plist 的 detail 指向本类，
/// isController=true）。PreferenceLoader 的 controllerForSpecifier: 强制要求
/// detail 是 PSViewController 子类（PSListController 即其子类），否则返回 nil
/// 并在 setRootController:/setParentController: 处崩溃，因此不能改成纯 UITableViewController。
///
/// 本类只做薄容器：提供非空 specifiers（PSListController 生命周期依赖它，
/// v1.5.0-16 空壳未加载 specifiers 导致“打开就闪退”），隐藏自带 tableView，
/// 把仿系统蓝牙的全部 UI 交给 AxsBtCallSpeakerHomeViewController（UITableViewController）承载。
@interface AxsBtCallSpeakerRootListController : PSListController
@end
