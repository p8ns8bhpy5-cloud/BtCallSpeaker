#pragma once

#import <Preferences/PSListController.h>

/// PreferenceLoader 入口控制器（isController=true，detail 指向本类）。
/// 保留 PSListController 父类以完全兼容 PreferenceLoader 的实例化与导航栈；
/// 实际界面由纯 UIKit 的 AxsBtCallSpeakerHomeViewController 承载（见 .m 容器）。
@interface AxsBtCallSpeakerRootListController : PSListController
@end
