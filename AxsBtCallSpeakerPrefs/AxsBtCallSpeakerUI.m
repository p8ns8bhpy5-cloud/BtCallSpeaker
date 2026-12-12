#import "AxsBtCallSpeakerUI.h"

#pragma mark - 胶囊 Label（带内边距 + 全圆角）

@interface AxsBtCallSpeakerPillLabel : UILabel
@property (nonatomic, assign) UIEdgeInsets axs_insets;
@end

@implementation AxsBtCallSpeakerPillLabel

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _axs_insets = UIEdgeInsetsMake(4, 10, 4, 10);
        self.layer.masksToBounds = YES;
        self.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
        self.textAlignment = NSTextAlignmentCenter;
        self.numberOfLines = 1;
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.layer.cornerRadius = CGRectGetHeight(self.bounds) / 2.0;
}

- (CGRect)textRectForBounds:(CGRect)bounds limitedToNumberOfLines:(NSInteger)numberOfLines {
    CGRect textRect = [super textRectForBounds:UIEdgeInsetsInsetRect(bounds, self.axs_insets)
                         limitedToNumberOfLines:numberOfLines];
    textRect.origin.x -= self.axs_insets.left;
    textRect.origin.y -= self.axs_insets.top;
    textRect.size.width += self.axs_insets.left + self.axs_insets.right;
    textRect.size.height += self.axs_insets.top + self.axs_insets.bottom;
    return textRect;
}

- (void)drawTextInRect:(CGRect)rect {
    [super drawTextInRect:UIEdgeInsetsInsetRect(rect, self.axs_insets)];
}

@end

#pragma mark - AxsBtCallSpeakerUI

@implementation AxsBtCallSpeakerUI

+ (UIColor *)axs_themeColor {
    return [UIColor systemBlueColor];
}

+ (BOOL)axs_containsAny:(NSString *)s keywords:(NSArray<NSString *> *)keys {
    if (s.length == 0) return NO;
    for (NSString *k in keys) {
        if (k.length && [s containsString:k.lowercaseString]) return YES;
    }
    return NO;
}

+ (NSString *)axs_symbolNameForDeviceName:(NSString *)name {
    NSString *s = name.lowercaseString ?: @"";
    if (s.length == 0) return @"bluetooth";

    if ([self axs_containsAny:s keywords:@[
        @"airpod", @"freebuds", @"buds", @"earbud", @"earphone", @"headphone", @"headset",
        @"耳机", @"耳塞", @"beats", @"wf-", @"wh-1000", @"soundcore", @"e6 pro", @"redmi buds"]]) {
        return @"headphones";
    }
    if ([self axs_containsAny:s keywords:@[
        @"speaker", @"soundbar", @"homepod", @"音箱", @"音响", @"电视", @"tv", @"客厅"]]) {
        return @"tv.fill";
    }
    if ([self axs_containsAny:s keywords:@[
        @"gamepad", @"controller", @"newgamepad", @"手柄"]]) {
        return @"gamecontroller.fill";
    }
    if ([self axs_containsAny:s keywords:@[
        @"band", @"watch", @"手环", @"手表"]]) {
        return @"applewatch";
    }
    if ([self axs_containsAny:s keywords:@[
        @"iphone", @"phone", @"手机", @"android"]]) {
        return @"iphone";
    }
    if ([self axs_containsAny:s keywords:@[
        @"car", @"车载"]]) {
        return @"car.fill";
    }
    if ([self axs_containsAny:s keywords:@[@"keyboard", @"键盘"]]) {
        return @"keyboard";
    }
    if ([self axs_containsAny:s keywords:@[@"mouse", @"鼠标"]]) {
        return @"computermouse";
    }
    return @"bluetooth";
}

+ (UIColor *)axs_tintColorForDeviceName:(NSString *)name {
    NSString *sym = [self axs_symbolNameForDeviceName:name];
    if ([sym isEqualToString:@"headphones"]) return [UIColor systemBlueColor];
    if ([sym isEqualToString:@"tv.fill"]) return [UIColor systemPurpleColor];
    if ([sym isEqualToString:@"gamecontroller.fill"]) return [UIColor systemGreenColor];
    if ([sym isEqualToString:@"applewatch"]) return [UIColor systemOrangeColor];
    if ([sym isEqualToString:@"iphone"]) return [UIColor systemTealColor];
    if ([sym isEqualToString:@"car.fill"]) return [UIColor systemIndigoColor];
    if ([sym isEqualToString:@"keyboard"] || [sym isEqualToString:@"computermouse"]) return [UIColor systemPinkColor];
    return [UIColor systemGrayColor];
}

+ (NSString *)axs_categoryNameForDeviceName:(NSString *)name {
    NSString *sym = [self axs_symbolNameForDeviceName:name];
    NSDictionary<NSString *, NSString *> *map = @{
        @"headphones": @"耳机",
        @"tv.fill": @"影音",
        @"gamecontroller.fill": @"手柄",
        @"applewatch": @"穿戴",
        @"iphone": @"手机",
        @"car.fill": @"车载",
        @"keyboard": @"键盘",
        @"computermouse": @"鼠标",
        @"bluetooth": @"蓝牙设备",
    };
    return map[sym] ?: @"蓝牙设备";
}

+ (UIImageView *)axs_deviceIconViewForName:(NSString *)name size:(CGFloat)size {
    UIColor *tint = [self axs_tintColorForDeviceName:name];
    NSString *sym = [self axs_symbolNameForDeviceName:name];
    UIImage *img = [UIImage systemImageNamed:sym];
    if (!img) img = [UIImage systemImageNamed:@"bluetooth"];

    UIImageView *iv = [[UIImageView alloc] initWithImage:img];
    iv.contentMode = UIViewContentModeScaleAspectFit;
    iv.tintColor = tint;
    iv.backgroundColor = [tint colorWithAlphaComponent:0.14];
    iv.layer.cornerRadius = size * 0.26;
    iv.layer.masksToBounds = YES;
    iv.frame = CGRectMake(0, 0, size, size);
    return iv;
}

+ (UILabel *)axs_pillWithText:(NSString *)text bgColor:(UIColor *)bg fgColor:(UIColor *)fg {
    AxsBtCallSpeakerPillLabel *label = [[AxsBtCallSpeakerPillLabel alloc] init];
    label.text = text;
    label.backgroundColor = bg;
    label.textColor = fg;
    [label sizeToFit];
    return label;
}

+ (UIView *)axs_statusDotConnected:(BOOL)connected {
    UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 8, 8)];
    dot.layer.cornerRadius = 4;
    dot.layer.masksToBounds = YES;
    dot.backgroundColor = connected ? [UIColor systemGreenColor] : [UIColor systemGray3Color];
    return dot;
}

+ (UIView *)axs_cardView {
    UIView *v = [[UIView alloc] init];
    v.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    v.layer.cornerRadius = 16;
    v.layer.masksToBounds = YES;
    return v;
}

+ (void)axs_showToast:(NSString *)text {
    if (text.length == 0) return;
    @try {
        UIWindow *window = nil;
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            UIWindowScene *ws = (UIWindowScene *)scene;
            if (ws.keyWindow) { window = ws.keyWindow; break; }
            for (UIWindow *w in ws.windows) {
                if (w.isKeyWindow) { window = w; break; }
            }
            if (!window && ws.windows.count) window = ws.windows.firstObject;
            if (window) break;
        }
        if (!window) window = [UIApplication sharedApplication].keyWindow;
        if (!window) return;

        UILabel *toast = [[UILabel alloc] init];
        toast.text = text;
        toast.numberOfLines = 0;
        toast.textAlignment = NSTextAlignmentCenter;
        toast.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
        toast.textColor = [UIColor whiteColor];
        toast.backgroundColor = [UIColor colorWithWhite:0.10 alpha:0.92];
        toast.layer.cornerRadius = 14;
        toast.layer.masksToBounds = YES;
        toast.alpha = 0;
        toast.userInteractionEnabled = NO;

        CGFloat maxW = window.bounds.size.width - 64;
        CGSize fit = [toast sizeThatFits:CGSizeMake(maxW, CGFLOAT_MAX)];
        CGFloat padH = 18, padV = 12;
        CGFloat w = MIN(maxW, ceil(fit.width) + padH * 2);
        CGFloat h = ceil(fit.height) + padV * 2;
        CGFloat x = (window.bounds.size.width - w) / 2.0;
        CGFloat y = window.bounds.size.height - h - 110;
        toast.frame = CGRectMake(x, y, w, h);
        [window addSubview:toast];

        [UIView animateWithDuration:0.22 animations:^{
            toast.alpha = 1;
        } completion:^(BOOL finished) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [UIView animateWithDuration:0.30 animations:^{
                    toast.alpha = 0;
                } completion:^(BOOL f) {
                    [toast removeFromSuperview];
                }];
            });
        }];
    } @catch (__unused NSException *e) {}
}

+ (void)axs_hapticSelection {
    @try { [[[UISelectionFeedbackGenerator alloc] init] selectionChanged]; }
    @catch (__unused NSException *e) {}
}

+ (void)axs_hapticLight {
    @try { [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred]; }
    @catch (__unused NSException *e) {}
}

+ (void)axs_hapticSuccess {
    @try { [[[UINotificationFeedbackGenerator alloc] init] notificationOccurred:UINotificationFeedbackTypeSuccess]; }
    @catch (__unused NSException *e) {}
}

+ (void)axs_hapticWarning {
    @try { [[[UINotificationFeedbackGenerator alloc] init] notificationOccurred:UINotificationFeedbackTypeWarning]; }
    @catch (__unused NSException *e) {}
}

+ (UIImage *)axs_pluginIcon {
    @try {
        NSBundle *bundle = [NSBundle bundleForClass:[self class]];
        return [UIImage imageNamed:@"icon" inBundle:bundle compatibleWithTraitCollection:nil];
    } @catch (__unused NSException *e) {
        return nil;
    }
}

@end
