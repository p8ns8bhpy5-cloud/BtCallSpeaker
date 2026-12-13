#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 微信前台通话路由诊断器（1.7.0-beta 诊断版）。
///
/// 只注入 com.tencent.xin，只做“只读诊断 + 写日志”，不 hook 任何微信方法、
/// 不调用任何路由切换 API，因此不会改变微信行为、不会因 hook 导致封号或闪退。
/// 正式版将依据本类采集到的真机路由数据，再实现精准强制切换。
@interface AxsBtCallSpeakerWXDiagnostic : NSObject

+ (instancetype)shared;

/// 由 %ctor 调用：立即写一条加载日志，并延迟启动轮询/通知监听。
- (void)axs_start;

@end

NS_ASSUME_NONNULL_END
