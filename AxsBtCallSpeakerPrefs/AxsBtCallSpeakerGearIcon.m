#import "AxsBtCallSpeakerGearIcon.h"

@implementation AxsBtCallSpeakerGearIcon

+ (UIImage *)axs_gearImageWithSize:(CGFloat)size color:(UIColor *)color lineWidth:(CGFloat)lineWidth {
    if (size <= 0) size = 28;
    if (!color) color = [UIColor systemBlueColor];
    if (lineWidth <= 0) lineWidth = size * 0.075;

    CGFloat scale = [UIScreen mainScreen].scale;
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(size, size), NO, scale);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return nil;

    CGContextSetStrokeColorWithColor(ctx, color.CGColor);
    CGContextSetLineWidth(ctx, lineWidth);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    CGContextSetLineCap(ctx, kCGLineCapRound);

    CGFloat cx = size / 2.0;
    CGFloat cy = size / 2.0;

    // 外轮廓：12 个圆润波浪瓣（参考图三的花形齿轮）。
    // 用高密度正弦采样得到平滑的波峰/波谷，避免贝塞尔控制点在瓣尖产生棱角。
    NSUInteger lobes = 12;
    CGFloat outerR = size * 0.46;   // 波峰半径
    CGFloat innerR = size * 0.385; // 波谷半径
    NSUInteger samples = lobes * 24;

    UIBezierPath *wave = [UIBezierPath bezierPath];
    for (NSUInteger i = 0; i <= samples; i++) {
        CGFloat angle = (CGFloat)i / (CGFloat)samples * (CGFloat)M_PI * 2.0 - (CGFloat)M_PI_2;
        // 每瓣一个余弦周期：波峰 outerR、波谷 innerR，过渡圆润。
        CGFloat r = (outerR + innerR) / 2.0 +
                    (outerR - innerR) / 2.0 * cos((CGFloat)lobes * (angle + (CGFloat)M_PI_2));
        CGFloat x = cx + r * cos(angle);
        CGFloat y = cy + r * sin(angle);
        if (i == 0) [wave moveToPoint:CGPointMake(x, y)];
        else [wave addLineToPoint:CGPointMake(x, y)];
    }
    [wave closePath];
    [wave stroke];

    // 内圆环（图三中心的空心圆）。
    CGFloat ringR = size * 0.245;
    UIBezierPath *ring = [UIBezierPath bezierPathWithArcCenter:CGPointMake(cx, cy)
                                                       radius:ringR
                                                   startAngle:0
                                                     endAngle:(CGFloat)M_PI * 2.0
                                                    clockwise:YES];
    [ring stroke];

    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return img;
}

+ (UIImage *)axs_gearImageWithSize:(CGFloat)size {
    return [self axs_gearImageWithSize:size color:[UIColor systemBlueColor] lineWidth:size * 0.075];
}

@end
