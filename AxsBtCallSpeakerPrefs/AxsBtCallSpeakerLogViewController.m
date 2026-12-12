#import "AxsBtCallSpeakerLogViewController.h"

@interface AxsBtCallSpeakerLogViewController ()
@property (nonatomic, strong) UITextView *textView;
@property (nonatomic, copy) NSString *logPath;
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
    self.view.backgroundColor = [UIColor systemBackgroundColor];

    self.textView = [[UITextView alloc] initWithFrame:self.view.bounds];
    self.textView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.textView.editable = NO;
    self.textView.font = [UIFont fontWithName:@"Menlo" size:11] ?: [UIFont systemFontOfSize:11];
    self.textView.alwaysBounceVertical = YES;
    [self.view addSubview:self.textView];

    UIBarButtonItem *refresh = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
                                                                             target:self action:@selector(axs_load)];
    UIBarButtonItem *copy = [[UIBarButtonItem alloc] initWithTitle:@"复制"
                                                              style:UIBarButtonItemStylePlain
                                                             target:self action:@selector(axs_copy)];
    self.navigationItem.rightBarButtonItems = @[copy, refresh];

    [self axs_load];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self axs_load];
}

- (void)axs_load {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *sections = [NSMutableArray array];
    NSString *firstPath = nil;

    for (NSString *p in [AxsBtCallSpeakerLogViewController axs_logCandidates]) {
        if (![fm fileExistsAtPath:p]) continue;
        NSError *error = nil;
        NSString *content = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:&error];
        if (!content.length) continue;
        if (!firstPath) firstPath = p;
        [sections addObject:[NSString stringWithFormat:@"========== %@ ==========\n%@", p, content]];
    }
    self.logPath = firstPath;

    if (sections.count == 0) {
        self.textView.text = @"暂无日志文件。\n\n请先：\n1. 确认已安装并启用本插件；\n2. 打开“选择蓝牙设备”页（会生成面板诊断日志）；\n3. 把“电话”App 从后台划掉后重新打开，等待约 2 秒；\n4. 回到本页点右上角刷新。\n\n若仍无日志，说明 dylib 未注入或日志不可写，请把安装方式与越狱环境反馈给作者。";
        return;
    }

    NSString *combined = [sections componentsJoinedByString:@"\n\n"];
    // 只展示最后约 24000 字符，避免超长卡顿。
    if (combined.length > 24000) {
        combined = [@"…（仅显示最后部分）…\n" stringByAppendingString:[combined substringFromIndex:combined.length - 24000]];
    }
    self.textView.text = combined;
    [self.textView scrollRangeToVisible:NSMakeRange(self.textView.text.length, 0)];
}

- (void)axs_copy {
    if (self.textView.text.length == 0) return;
    [UIPasteboard generalPasteboard].string = self.textView.text;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"已复制"
                                                                   message:@"日志内容已复制到剪贴板，可粘贴发送给作者。"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
