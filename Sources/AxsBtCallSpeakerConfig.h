#pragma once

#import <Foundation/Foundation.h>

@interface AxsBtCallSpeakerConfig : NSObject
+ (instancetype)axs_btcallspeaker_shared;
- (BOOL)axs_btcallspeaker_isEnabled;
- (id)axs_btcallspeaker_valueForKey:(NSString *)key defaultValue:(id)defaultValue;
- (void)axs_btcallspeaker_reload;
@end
