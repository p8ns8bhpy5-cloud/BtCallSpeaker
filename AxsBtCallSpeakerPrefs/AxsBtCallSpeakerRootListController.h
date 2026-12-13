#pragma once

#import <Preferences/PSViewController.h>

/// PreferenceLoader 入口控制器（PreferenceLoader plist 的 detail 指向本类，
/// isController=true）。
///
/// 基类必须是 PSViewController 子类：PreferenceLoader 的
/// controllerForSpecifier: 会校验 detailClass isSubclassOfClass:PSViewController，
/// 否则返回 nil 并在 setRootController:/setParentController: 处崩溃，
/// 因此不能改成纯 UIViewController / UITableViewController。
///
/// v1.5.2 关键修复：不再继承 PSListController。PSListController 的 self.view
/// 本身就是它的 UITableView（头文件 @property UITableView *view），v1.5.0/v1.5.1
/// 把另一个 UITableViewController 的 tableView 作为子视图 addSubview 到 self.view，
/// 形成两个 UITableView 嵌套，在 iOS 17 设置进程里会原生崩溃（@try 无法捕获
/// EXC_BAD_ACCESS）。改为 PSViewController（普通 UIViewController，self.view 是
/// 普通 UIView）后，由本类自持一个独立的 InsetGrouped UITableView 铺满，
/// 数据源/代理都由本类实现，彻底消除嵌套。
@interface AxsBtCallSpeakerRootListController : PSViewController
@end
