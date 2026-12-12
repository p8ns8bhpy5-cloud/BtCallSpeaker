#import "AxsBtCallSpeakerConfig.h"
#import "AxsBtCallSpeakerPreferences.h"

@interface AxsBtCallSpeakerConfig ()
@property (atomic, copy) NSDictionary *snapshot;
@property (nonatomic, strong) dispatch_queue_t reloadQueue;
@end

static void axs_btcallspeaker_preferencesDidChange(CFNotificationCenterRef center, void *observer,
                                          CFStringRef name, const void *object, CFDictionaryRef info) {
    AxsBtCallSpeakerConfig *config = (__bridge AxsBtCallSpeakerConfig *)observer;
    dispatch_async(config.reloadQueue, ^{
        [config axs_btcallspeaker_reload];
    });
}

@implementation AxsBtCallSpeakerConfig

+ (instancetype)axs_btcallspeaker_shared {
    static AxsBtCallSpeakerConfig *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _reloadQueue = dispatch_queue_create("com.axs.btcallspeaker.preferences", DISPATCH_QUEUE_SERIAL);
        [self axs_btcallspeaker_reload];
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge const void *)self, axs_btcallspeaker_preferencesDidChange,
            (__bridge CFStringRef)AxsBtCallSpeakerPreferencesChanged, NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
        // Close the window between the first read and observer registration.
        dispatch_async(_reloadQueue, ^{ [self axs_btcallspeaker_reload]; });
    }
    return self;
}

- (void)axs_btcallspeaker_reload {
    self.snapshot = axs_btcallspeaker_readPreferences();
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:AxsBtCallSpeakerPreferencesChanged object:self];
    });
}

- (id)axs_btcallspeaker_valueForKey:(NSString *)key defaultValue:(id)defaultValue {
    return self.snapshot[key] ?: defaultValue;
}

- (BOOL)axs_btcallspeaker_isEnabled {
    id value = [self axs_btcallspeaker_valueForKey:@"enabled" defaultValue:@(YES)];
    return [value isKindOfClass:[NSNumber class]] ? [value boolValue] : YES;
}

- (void)dealloc {
    CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                            (__bridge const void *)self);
}

@end
