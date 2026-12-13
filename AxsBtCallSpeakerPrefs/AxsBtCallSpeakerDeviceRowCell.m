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

        // 设备名直接复用 PSTableCell 自带的 textLabel：
        // 字体/字重/颜色全部交给 Preferences 原生布局（与“启动”等系统行完全一致），
        // 不新建 label、不手动设字号、不隐藏系统标题——彻底避免 iOS17 现代布局下
        // titleTextLabel 与自建 label 重叠导致的“字偏大/发粗”。
        self.textLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        self.textLabel.numberOfLines = 1;

        // 状态：15pt 原生灰（对应系统蓝牙“未连接/已连接”的字号/颜色）。
        _axs_statusLabel = [[UILabel alloc] init];
        _axs_statusLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightRegular];
        _axs_statusLabel.textColor = [UIColor secondaryLabelColor];
        _axs_statusLabel.textAlignment = NSTextAlignmentRight;
        _axs_statusLabel.numberOfLines = 1;
        _axs_statusLabel.backgroundColor = [UIColor clearColor];
        [self.contentView addSubview:_axs_statusLabel];

        // ⓘ：系统蓝牙原生即蓝色 #007AFF；视觉直径 22pt，点击热区保持 36pt。
        _axs_infoButton = [UIButton buttonWithType:UIButtonTypeSystem];
        UIImage *infoImg = nil;
        if ([UIImage respondsToSelector:@selector(systemImageNamed:)]) {
            infoImg = [UIImage systemImageNamed:@"info.circle"];
        }
        if (!infoImg) {
            infoImg = [UIImage imageNamed:@"info"];
        }
        [_axs_infoButton setImage:infoImg forState:UIControlStateNormal];
        _axs_infoButton.tintColor = [UIColor systemBlueColor];
        _axs_infoButton.contentMode = UIViewContentModeScaleAspectFit;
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
    // super 会按 specifier 重新配置 textLabel 文本/字体，这里只同步右侧状态。
    [self axs_refreshFromSpecifier:specifier];
}

- (void)prepareForReuse {
    [super prepareForReuse];
    self.onInfoTapped = nil;
}

- (void)axs_refreshFromSpecifier:(PSSpecifier *)specifier {
    if (![specifier isKindOfClass:[PSSpecifier class]]) return;

    // 设备名交给系统 textLabel（PS 已在 refresh 时用 specifier.name 填充）；
    // 这里仅在极端情况下兜底，保证文本一定存在。
    NSString *name = [specifier propertyForKey:@"axs_name"];
    if ([name isKindOfClass:[NSString class]] && name.length) {
        self.textLabel.text = name;
    } else if (!self.textLabel.text.length) {
        self.textLabel.text = specifier.name ?: @"";
    }

    NSString *status = [specifier propertyForKey:@"axs_status"];
    self.axs_statusLabel.text = ([status isKindOfClass:[NSString class]] && status.length)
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

    const CGFloat side = 16.0;        // 设备名距卡片左缘（iOS 标准 cell 内容边距）
    const CGFloat infoVisual = 22.0;  // 原生 ⓘ 视觉直径（真机截图实测约 21.5pt）
    const CGFloat infoHit = 36.0;     // 按钮点击热区
    const CGFloat infoRight = 14.0;   // 热区右缘距 contentView 右缘
    const CGFloat gap = 10.0;

    // ⓘ 热区固定最右并垂直居中；图标在热区内居中（UIButton 自动处理 imageView）。
    self.axs_infoButton.frame = CGRectMake(w - infoRight - infoHit,
                                           (h - infoHit) / 2.0,
                                           infoHit, infoHit);
    self.axs_infoButton.imageView.contentMode = UIViewContentModeScaleAspectFit;
    self.axs_infoButton.imageView.frame = CGRectMake((infoHit - infoVisual) / 2.0,
                                                     (infoHit - infoVisual) / 2.0,
                                                     infoVisual, infoVisual);

    // 状态文字在 ⓘ 热区左侧。
    CGFloat statusW = CGRectGetWidth(self.axs_statusLabel.bounds);
    CGFloat statusH = 20.0;
    CGFloat statusRight = infoRight + infoHit + gap;
    self.axs_statusLabel.frame = CGRectMake(w - statusRight - statusW,
                                           (h - statusH) / 2.0,
                                           statusW, statusH);

    // 设备名（系统 textLabel）占据左侧到状态文字之间；垂直铺满，文字默认垂直居中。
    CGFloat textX = side;
    CGFloat textW = w - textX - statusRight - statusW - gap;
    self.textLabel.frame = CGRectMake(textX, 0, MAX(textW, 40.0), h);
}

@end
