#import "AxsBtCallSpeakerDeviceRowCell.h"
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>

@interface AxsBtCallSpeakerDeviceRowCell ()
@property (nonatomic, strong) UILabel *axs_statusLabel;
@property (nonatomic, strong) UIButton *axs_infoButton;
@end

@implementation AxsBtCallSpeakerDeviceRowCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style
              reuseIdentifier:(NSString *)reuseIdentifier
                     specifier:(PSSpecifier *)specifier {
    self = [super initWithStyle:UITableViewCellStyleDefault
               reuseIdentifier:reuseIdentifier
                    specifier:specifier];
    if (self) {
        // 整行可点（由控制器重写 didSelectRowAtIndexPath 接管）；ⓘ 按钮单独消费点击。
        self.selectionStyle = UITableViewCellSelectionStyleDefault;
        self.backgroundColor = [UIColor clearColor];
        self.contentView.backgroundColor = [UIColor clearColor];

        // 设备名使用 PSTableCell 自带 textLabel（PS 会统一字体/颜色/截断）。
        self.textLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightRegular];
        self.textLabel.textColor = [UIColor labelColor];
        self.textLabel.numberOfLines = 1;
        self.textLabel.lineBreakMode = NSLineBreakByTruncatingTail;

        _axs_statusLabel = [[UILabel alloc] init];
        _axs_statusLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightRegular];
        _axs_statusLabel.textColor = [UIColor secondaryLabelColor]; // 原生灰
        _axs_statusLabel.textAlignment = NSTextAlignmentRight;
        _axs_statusLabel.numberOfLines = 1;
        [self.contentView addSubview:_axs_statusLabel];

        _axs_infoButton = [UIButton buttonWithType:UIButtonTypeSystem];
        UIImage *infoImg = nil;
        if ([UIImage respondsToSelector:@selector(systemImageNamed:)]) {
            infoImg = [UIImage systemImageNamed:@"info.circle"];
        }
        if (!infoImg) {
            // 兜底：用系统内置 info 图标（iOS 17 实际走 SF Symbol，此分支仅为防御）。
            infoImg = [UIImage imageNamed:@"info"];
        }
        [_axs_infoButton setImage:infoImg forState:UIControlStateNormal];
        _axs_infoButton.tintColor = [UIColor systemBlueColor];
        _axs_infoButton.contentMode = UIViewContentModeScaleAspectFit;
        // 扩大点击热区到 36pt（视觉图标仍为 28pt，由 layoutSubviews 控制 imageView 尺寸）。
        _axs_infoButton.frame = CGRectMake(0, 0, 36, 36);
        [_axs_infoButton addTarget:self
                             action:@selector(axs_infoTapped)
                   forControlEvents:UIControlEventTouchUpInside];
        [self.contentView addSubview:_axs_infoButton];

        [self axs_refreshFromSpecifier:specifier];
    }
    return self;
}

- (void)refreshCellContentsWithSpecifier:(PSSpecifier *)specifier {
    [super refreshCellContentsWithSpecifier:specifier];
    [self axs_refreshFromSpecifier:specifier];
}

- (void)prepareForReuse {
    [super prepareForReuse];
    self.onInfoTapped = nil;
}

- (void)axs_refreshFromSpecifier:(PSSpecifier *)specifier {
    if (![specifier isKindOfClass:[PSSpecifier class]]) return;

    NSString *name = [specifier propertyForKey:@"axs_name"];
    if ([name isKindOfClass:[NSString class]] && name.length) {
        self.textLabel.text = name;
    } else {
        self.textLabel.text = specifier.name ?: @"";
    }

    NSString *status = [specifier propertyForKey:@"axs_status"];
    self.axs_statusLabel.text = [status isKindOfClass:[NSString class]] && status.length
        ? status : @"未设置";
    [self.axs_statusLabel sizeToFit];
}

- (void)axs_infoTapped {
    if (self.onInfoTapped) {
        self.onInfoTapped();
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];

    CGFloat w = CGRectGetWidth(self.contentView.bounds);
    CGFloat h = CGRectGetHeight(self.contentView.bounds);
    if (w <= 0 || h <= 0) return;

    const CGFloat side = 20.0;
    const CGFloat infoVisual = 28.0; // 视觉图标尺寸
    const CGFloat infoHit = 36.0;    // 按钮点击热区
    const CGFloat infoRight = 12.0;  // 热区右缘距屏幕边
    const CGFloat gap = 10.0;

    // ⓘ 热区固定最右并垂直居中；图标在热区内居中（UIButton 自动处理 imageView）。
    self.axs_infoButton.frame = CGRectMake(w - infoRight - infoHit,
                                           (h - infoHit) / 2.0,
                                           infoHit, infoHit);

    // 状态文字在 ⓘ 热区左侧。
    CGFloat statusW = CGRectGetWidth(self.axs_statusLabel.bounds);
    CGFloat statusH = 20.0;
    CGFloat statusRight = infoRight + infoHit + gap;
    self.axs_statusLabel.frame = CGRectMake(w - statusRight - statusW,
                                            (h - statusH) / 2.0,
                                            statusW, statusH);

    // 设备名占据左侧到状态文字之间；super 已布局 textLabel，这里按可用宽度修正。
    CGFloat textX = side;
    CGFloat textW = w - textX - statusRight - statusW - gap;
    self.textLabel.frame = CGRectMake(textX, 0, MAX(textW, 40.0), h);
    // 让图标视觉尺寸保持 28pt（按钮热区 36pt，imageView 居中）。
    self.axs_infoButton.imageView.contentMode = UIViewContentModeScaleAspectFit;
    self.axs_infoButton.imageView.frame = CGRectMake((infoHit - infoVisual) / 2.0,
                                                     (infoHit - infoVisual) / 2.0,
                                                     infoVisual, infoVisual);
}

@end
