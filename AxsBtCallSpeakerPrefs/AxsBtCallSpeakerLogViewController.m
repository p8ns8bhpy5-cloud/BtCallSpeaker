#import "AxsBtCallSpeakerLogViewController.h"

@interface AxsBtCallSpeakerLogViewController ()
@property (nonatomic, strong) UITextView *textView;
@property (nonatomic, copy) NSString *logPath;
@end

@implementation AxsBtCallSpeakerLogViewController

+ (NSArray<NSString *> *)axs_logCandidates {
    NSString *home = NSHomeDirectory();
    return @[
        @"/var/mobile/Library/BtCallSpeaker.log",
        @"/var/mobile/Media/BtCallSpeaker.log",
        @"/var/mobile/BtCallSpeaker.log",
        [home stringByAppendingPathComponent:@"Documents/BtCallSpeaker.log"],
        [home stringByAppendingPathComponent:@"tmp/BtCallSpeaker.log"],
    ];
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
    NSString *found = nil;
    for (NSString *p in [AxsBtCallSpeakerLogViewController axs_logCandidates]) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:p]) { found = p; break; }
    }
    self.logPath = found;

    if (!found) {
        self.textView.text = @"暂无日志文件。\n\n请先：\n1. 确认已安装并启用本插件；\n2. 把“电话”App 从后台划掉后重新打开，等待约 2 秒；\n3. 回到本页点右上角刷新。\n\n若仍无日志，说明 dylib 未注入或日志不可写，请把安装方式与越狱环境反馈给作者。";
        return;
    }

    NSError *error = nil;
    NSString *content = [NSString stringWithContentsOfFile:found
                                                   encoding:NSUTF8StringEncoding
                                                      error:&error];
    if (!content) {
        self.textView.text = [NSString stringWithFormat:@"读取日志失败：%@\n路径：%@",
                              error.localizedDescription ?: @"未知错误", found];
        return;
    }
    // 只展示最后约 20000 字符，避免超长卡顿。
    if (content.length > 20000) {
        content = [@"…（仅显示最后部分）…\n" stringByAppendingString:[content substringFromIndex:content.length - 20000]];
    }
    self.textView.text = [NSString stringWithFormat:@"路径：%@\n\n%@", found, content];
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
