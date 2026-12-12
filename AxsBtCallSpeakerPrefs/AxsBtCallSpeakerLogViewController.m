#import "AxsBtCallSpeakerLogViewController.h"
#import "AxsBtCallSpeakerUI.h"

@interface AxsBtCallSpeakerLogViewController ()
@property (nonatomic, strong) UITextView *textView;
@property (nonatomic, strong) UIView *toolbar;
@property (nonatomic, strong) UILabel *statsLabel;
@property (nonatomic, strong) UIButton *autoScrollButton;
@property (nonatomic, strong) UIButton *clipboardButton;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, copy) NSString *rawText;
@property (nonatomic, assign) BOOL autoScroll;
@property (nonatomic, assign) BOOL loading;
@end

@implementation AxsBtCallSpeakerLogViewController

+ (NSArray<NSString *> *)axs_logCandidates {
    NSString *home = NSHomeDirectory();
    NSArray<NSString *> *dirs = @[
        @"/var/mobile/Library",
        @"/var/mobile/Media",
        @"/var/mobile",
        [home stringByAppendingPathComponent:@"Documents"],
        [home stringByAppendingPathComponent:@"tmp"],
    ];
    NSArray<NSString *> *names = @[@"BtCallSpeaker.log", @"BtCallSpeaker.prefs.log"];
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    for (NSString *dir in dirs) {
        for (NSString *name in names) {
            [paths addObject:[dir stringByAppendingPathComponent:name]];
        }
    }
    return paths;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"运行日志";
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.autoScroll = YES;

    self.textView = [[UITextView alloc] init];
    self.textView.editable = NO;
    self.textView.font = [UIFont fontWithName:@"Menlo" size:11] ?: [UIFont systemFontOfSize:11];
    self.textView.alwaysBounceVertical = YES;
    self.textView.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    self.textView.layer.cornerRadius = 12;
    self.textView.textContainerInset = UIEdgeInsetsMake(12, 12, 12, 12);
    self.textView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.textView];

    [self axs_setupToolbar];

    UIBarButtonItem *refresh = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
                                                                             target:self action:@selector(axs_load)];
    self.navigationItem.rightBarButtonItem = refresh;

    self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.spinner.hidesWhenStopped = YES;
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithCustomView:self.spinner];

    [NSLayoutConstraint activateConstraints:@[
        [self.textView.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:12],
        [self.textView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:12],
        [self.textView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-12],
        [self.textView.bottomAnchor constraintEqualToAnchor:self.toolbar.topAnchor constant:-10],
    ]];

    [self axs_load];
}

- (void)axs_setupToolbar {
    self.toolbar = [[UIView alloc] init];
    self.toolbar.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    self.toolbar.layer.cornerRadius = 14;
    self.toolbar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.toolbar];

    self.statsLabel = [[UILabel alloc] init];
    self.statsLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
    self.statsLabel.textColor = [UIColor secondaryLabelColor];
    self.statsLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.toolbar addSubview:self.statsLabel];

    self.autoScrollButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.autoScrollButton setTitle:@"自动滚动 开" forState:UIControlStateNormal];
    self.autoScrollButton.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    [self.autoScrollButton addTarget:self action:@selector(axs_toggleAutoScroll) forControlEvents:UIControlEventTouchUpInside];
    self.autoScrollButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.toolbar addSubview:self.autoScrollButton];

    self.clipboardButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.clipboardButton setTitle:@"复制日志" forState:UIControlStateNormal];
    self.clipboardButton.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [self.clipboardButton addTarget:self action:@selector(axs_copy) forControlEvents:UIControlEventTouchUpInside];
    self.clipboardButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.toolbar addSubview:self.clipboardButton];

    [NSLayoutConstraint activateConstraints:@[
        [self.toolbar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:12],
        [self.toolbar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-12],
        [self.toolbar.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-10],
        [self.toolbar.heightAnchor constraintEqualToConstant:52],

        [self.statsLabel.leadingAnchor constraintEqualToAnchor:self.toolbar.leadingAnchor constant:14],
        [self.statsLabel.centerYAnchor constraintEqualToAnchor:self.toolbar.centerYAnchor],
        [self.statsLabel.widthAnchor constraintLessThanOrEqualToConstant:150],

        [self.clipboardButton.trailingAnchor constraintEqualToAnchor:self.toolbar.trailingAnchor constant:-14],
        [self.clipboardButton.centerYAnchor constraintEqualToAnchor:self.toolbar.centerYAnchor],
        [self.clipboardButton.widthAnchor constraintEqualToConstant:76],

        [self.autoScrollButton.trailingAnchor constraintEqualToAnchor:self.clipboardButton.leadingAnchor constant:-10],
        [self.autoScrollButton.centerYAnchor constraintEqualToAnchor:self.toolbar.centerYAnchor],
        [self.autoScrollButton.widthAnchor constraintEqualToConstant:96],
    ]];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self axs_load];
}

#pragma mark - 加载与着色

- (void)axs_load {
    if (self.loading) return;
    self.loading = YES;
    [self.spinner startAnimating];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSMutableArray<NSString *> *sections = [NSMutableArray array];
        NSUInteger fileCount = 0;
        NSUInteger totalBytes = 0;

        for (NSString *p in [AxsBtCallSpeakerLogViewController axs_logCandidates]) {
            if (![fm fileExistsAtPath:p]) continue;
            NSError *error = nil;
            NSString *content = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:&error];
            if (!content.length) continue;
            fileCount++;
            totalBytes += content.length;
            [sections addObject:[NSString stringWithFormat:@"========== %@ ==========\n%@", p, content]];
        }

        NSString *combined = [sections componentsJoinedByString:@"\n\n"];
        BOOL truncated = NO;
        if (combined.length > 24000) {
            truncated = YES;
            combined = [@"…（仅显示最后部分）…\n" stringByAppendingString:[combined substringFromIndex:combined.length - 24000]];
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            self.loading = NO;
            [self.spinner stopAnimating];
            self.rawText = combined;
            if (sections.count == 0) {
                self.textView.attributedText = nil;
                self.textView.text = @"暂无日志文件。\n\n请先：\n1. 确认已安装并启用本插件；\n2. 打开“选择蓝牙设备”页（会生成面板诊断日志）；\n3. 把“电话”App 从后台划掉后重新打开，等待约 2 秒；\n4. 回到本页点右上角刷新。\n\n若仍无日志，说明 dylib 未注入或日志不可写，请把安装方式与越狱环境反馈给作者。";
                self.statsLabel.text = @"无日志";
                return;
            }
            self.textView.attributedText = [self axs_attributedLog:combined];
            NSUInteger lines = [combined componentsSeparatedByString:@"\n"].count;
            self.statsLabel.text = [NSString stringWithFormat:@"%lu 文件 · %lu 行 · %lu 字符%@",
                                    (unsigned long)fileCount, (unsigned long)lines,
                                    (unsigned long)totalBytes,
                                    truncated ? @" · 已截断" : @""];
            if (self.autoScroll) {
                [self.textView scrollRangeToVisible:NSMakeRange(self.textView.text.length, 0)];
            }
        });
    });
}

/// 按关键字给日志行上色：错误红、警告橙、成功/接通绿、标题蓝、普通灰。
- (NSAttributedString *)axs_attributedLog:(NSString *)text {
    NSMutableAttributedString *attr = [[NSMutableAttributedString alloc] initWithString:text];
    UIFont *font = [UIFont fontWithName:@"Menlo" size:11] ?: [UIFont systemFontOfSize:11];
    UIColor *base = [UIColor labelColor];
    [attr addAttribute:NSFontAttributeName value:font range:NSMakeRange(0, attr.length)];
    [attr addAttribute:NSForegroundColorAttributeName value:base range:NSMakeRange(0, attr.length)];

    NSArray<NSDictionary *> *rules = @[
        @{@"kw": @"==========", @"color": [UIColor systemBlueColor]},
        @{@"kw": @"[ERROR]", @"color": [UIColor systemRedColor]},
        @{@"kw": @"error", @"color": [UIColor systemRedColor]},
        @{@"kw": @"失败", @"color": [UIColor systemRedColor]},
        @{@"kw": @"崩溃", @"color": [UIColor systemRedColor]},
        @{@"kw": @"[WARN]", @"color": [UIColor systemOrangeColor]},
        @{@"kw": @"警告", @"color": [UIColor systemOrangeColor]},
        @{@"kw": @"接通", @"color": [UIColor systemGreenColor]},
        @{@"kw": @"成功", @"color": [UIColor systemGreenColor]},
        @{@"kw": @"已连接", @"color": [UIColor systemGreenColor]},
        @{@"kw": @"强制 pickRoute", @"color": [UIColor systemGreenColor]},
    ];

    // 逐行扫描，按关键字给整行着色
    NSUInteger idx = 0;
    NSUInteger length = text.length;
    while (idx < length) {
        NSRange lineRange = [text rangeOfString:@"\n" options:0 range:NSMakeRange(idx, length - idx)];
        NSUInteger lineEnd = (lineRange.location == NSNotFound) ? length : lineRange.location;
        NSRange r = NSMakeRange(idx, lineEnd - idx);
        NSString *line = [text substringWithRange:r];
        for (NSDictionary *rule in rules) {
            if ([line rangeOfString:rule[@"kw"] options:NSCaseInsensitiveSearch].location != NSNotFound) {
                [attr addAttribute:NSForegroundColorAttributeName value:rule[@"color"] range:r];
                break;
            }
        }
        idx = lineEnd + 1;
        if (lineRange.location == NSNotFound) break;
    }
    return attr;
}

#pragma mark - 工具条动作

- (void)axs_toggleAutoScroll {
    self.autoScroll = !self.autoScroll;
    [self.autoScrollButton setTitle:self.autoScroll ? @"自动滚动 开" : @"自动滚动 关"
                           forState:UIControlStateNormal];
    self.autoScrollButton.tintColor = self.autoScroll ? [AxsBtCallSpeakerUI axs_themeColor] : [UIColor secondaryLabelColor];
    if (self.autoScroll && self.textView.text.length) {
        [self.textView scrollRangeToVisible:NSMakeRange(self.textView.text.length, 0)];
    }
    [AxsBtCallSpeakerUI axs_hapticSelection];
}

- (void)axs_copy {
    if (self.rawText.length == 0) {
        [AxsBtCallSpeakerUI axs_showToast:@"暂无日志可复制"];
        return;
    }
    [UIPasteboard generalPasteboard].string = self.rawText;
    [AxsBtCallSpeakerUI axs_hapticSuccess];
    [AxsBtCallSpeakerUI axs_showToast:@"日志已复制，可粘贴发送"];
}

@end
