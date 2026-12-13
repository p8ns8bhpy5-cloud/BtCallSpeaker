#pragma once

#import <UIKit/UIKit.h>

/// 插件主界面（纯 UIKit，仿系统“设置 → 蓝牙”）：
/// 顶部总开关卡片 + “我的设备”列表（名称 + 未设置/已设置 + 蓝色齿轮），
/// 点设备进入详情页选择 免提 / 听筒 / 免提贴耳听筒。
/// 由 AxsBtCallSpeakerRootListController（PSListController 入口）作为子控制器承载，
/// 以同时满足 PreferenceLoader 入口基类惯例与完全自控布局。
@interface AxsBtCallSpeakerHomeViewController : UITableViewController
@end
