#import <UIKit/UIKit.h>
#import <Vision/Vision.h>

// ============================================================
//  simNote 自动化 —— 傻瓜练手版
//  做什么：每隔 2 秒截一次 simNote 画面 -> 识别上面所有文字 -> 写进日志文件
//  默认只记录、不点击（安全）。等拿到日志确定关键词后，再开启自动点击。
// ============================================================

static BOOL  kSNEnabled      = YES;   // 总开关
static NSTimeInterval kSNScanInterval = 2.0;  // 扫描间隔（秒）
static NSTimeInterval kSNActionCooldown = 3.0; // 点击冷却（秒）

// 点击规则：keyword = 要识别的文字；action = @"tap"（点击）或 @"log"（只记录）
// 一开始全部是 log，不会乱点。确认关键词后把 action 改成 tap 即可。
static NSArray<NSDictionary *> *SNRules(void) {
    return @[
        @{ @"keyword": @"保存", @"action": @"log" },
        @{ @"keyword": @"完成", @"action": @"log" },
        @{ @"keyword": @"确定", @"action": @"log" }
    ];
}

#pragma mark - 日志（写到 App 自己的 Documents，可在"文件"或电脑助手里导出）

static void SNWriteLog(NSString *line) {
    NSString *ts = [NSDateFormatter localizedStringFromDate:[NSDate date]
                                                dateStyle:NSDateFormatterShortStyle
                                                timeStyle:NSDateFormatterMediumStyle];
    NSString *full = [NSString stringWithFormat:@"[%@] %@\n", ts, line];
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *doc = paths.firstObject;
    if (doc) {
        NSString *p = [doc stringByAppendingPathComponent:@"sn_automation.log"];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:p];
        if (!fh) {
            [[NSData data] writeToFile:p atomically:YES];
            fh = [NSFileHandle fileHandleForWritingAtPath:p];
        }
        [fh seekToEndOfFile];
        [fh writeData:[full dataUsingEncoding:NSUTF8StringEncoding]];
        [fh closeFile];
    }
    NSLog(@"[SN] %@", line);
}

// 屏幕浮层：把识别到的文字直接显示在顶部，截屏即可发回，无需连电脑导日志
static UIWindow *kSNOverlayWindow = nil;
static UILabel  *kSNOverlayLabel  = nil;

static void SNShowOnScreen(NSString *text) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!kSNOverlayWindow) {
            UIWindow *win = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
            win.windowLevel = UIWindowLevelStatusBar + 100.0;
            win.userInteractionEnabled = NO;   // 不拦截任何点击
            win.backgroundColor = [UIColor clearColor];

            UIView *bg = [[UIView alloc] initWithFrame:CGRectMake(10, 44,
                                win.bounds.size.width - 20, 110)];
            bg.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.72];
            bg.layer.cornerRadius = 8;

            UILabel *lab = [[UILabel alloc] initWithFrame:CGRectInset(bg.bounds, 10, 8)];
            lab.textColor = [UIColor whiteColor];
            lab.font = [UIFont systemFontOfSize:13];
            lab.numberOfLines = 0;
            lab.lineBreakMode = NSLineBreakByWordWrapping;
            [bg addSubview:lab];
            [win addSubview:bg];

            kSNOverlayLabel = lab;
            kSNOverlayWindow = win;
            win.hidden = NO;   // 只显示，不抢 keyWindow，避免截屏抓错窗口
        }
        kSNOverlayLabel.text = [@"[SN 识别] " stringByAppendingString:text];
    });
}

#pragma mark - 引擎

@interface SNAutomationEngine : NSObject
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDate *> *lastFire;
+ (instancetype)shared;
- (void)scheduleScan;
@end

@implementation SNAutomationEngine

+ (instancetype)shared {
    static SNAutomationEngine *e = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        e = [[self alloc] init];
        e.lastFire = [NSMutableDictionary dictionary];
    });
    return e;
}

- (void)scheduleScan {
    if (!kSNEnabled) return;
    if (self.timer.valid) return;
    self.timer = [NSTimer scheduledTimerWithTimeInterval:kSNScanInterval
                                                 target:self
                                               selector:@selector(scanOnce)
                                               userInfo:nil
                                                repeats:YES];
    SNWriteLog(@"自动化引擎已启动");
}

- (UIImage *)captureScreen {
    UIWindow *window = nil;
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w.isKeyWindow && !w.hidden) { window = w; break; }
    }
    if (!window) window = UIApplication.sharedApplication.windows.firstObject;
    if (!window) return nil;
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithBounds:window.bounds format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext * _Nonnull ctx) {
        [window drawViewHierarchyInRect:window.bounds afterScreenUpdates:NO];
    }];
}

- (void)ocrImage:(UIImage *)image
      completion:(void (^)(NSArray<NSDictionary *> *items))completion {
    CGImageRef cg = image.CGImage;
    if (!cg) { completion(@[]); return; }
    VNRecognizeTextRequest *req = [[VNRecognizeTextRequest alloc] initWithCompletionHandler:
        ^(VNRequest * _Nonnull request, NSError * _Nullable error) {
            NSMutableArray *items = [NSMutableArray array];
            for (VNRecognizedTextObservation *obs in request.results) {
                VNRecognizedText *top = [[obs topCandidates:1] firstObject];
                if (!top) continue;
                [items addObject:@{ @"text": top.string,
                                    @"box": [NSValue valueWithCGRect:obs.boundingBox] }];
            }
            completion(items);
        }];
    req.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
    req.recognitionLanguages = @[@"zh-Hans", @"en-US"];
    req.usesLanguageCorrection = YES;
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:cg options:@{}];
    NSError *err = nil;
    [handler performRequests:@[req] error:&err];
    if (err) SNWriteLog([NSString stringWithFormat:@"OCR 失败: %@", err.localizedDescription]);
}

- (void)matchRulesWithItems:(NSArray<NSDictionary *> *)items inSize:(CGSize)size {
    for (NSDictionary *rule in SNRules()) {
        NSString *keyword = rule[@"keyword"];
        NSString *action  = rule[@"action"];
        NSDate *last = self.lastFire[keyword];
        if (last && [[NSDate date] timeIntervalSinceDate:last] < kSNActionCooldown) continue;

        for (NSDictionary *item in items) {
            NSString *text = item[@"text"];
            if (![text containsString:keyword]) continue;
            CGRect norm = [item[@"box"] CGRectValue];
            CGFloat x = norm.origin.x * size.width;
            CGFloat y = (1.0f - norm.origin.y - norm.size.height) * size.height;
            CGRect box = CGRectMake(x, y, norm.size.width * size.width, norm.size.height * size.height);
            SNWriteLog([NSString stringWithFormat:@"命中「%@」->「%@」 坐标 %@",
                        keyword, text, NSStringFromCGRect(box)]);
            self.lastFire[keyword] = [NSDate date];
            if ([action isEqualToString:@"tap"]) [self tapAtText:keyword nearBox:box];
            break;
        }
    }
}

- (void)tapAtText:(NSString *)keyword nearBox:(CGRect)box {
    UIWindow *win = UIApplication.sharedApplication.windows.firstObject;
    __block UIControl *target = nil;
    [self walkView:win.rootViewController.view block:^(UIView *v) {
        if (target || v.hidden || v.alpha < 0.01) return;
        if (![v isKindOfClass:UIControl.class]) return;
        if (!CGRectIntersectsRect(v.frame, CGRectInset(box, -30, -30))) return;
        target = (UIControl *)v;
    }];
    if (target) {
        SNWriteLog([NSString stringWithFormat:@"点击控件: %@", NSStringFromClass(target.class)]);
        [target sendActionsForControlEvents:UIControlEventTouchUpInside];
    } else {
        SNWriteLog([NSString stringWithFormat:@"「%@」附近没找到按钮，需改用坐标注入", keyword]);
    }
}

- (void)walkView:(UIView *)v block:(void (^)(UIView *))block {
    block(v);
    for (UIView *sub in v.subviews) [self walkView:sub block:block];
}

- (void)scanOnce {
    @autoreleasepool {
        UIImage *img = [self captureScreen];
        if (!img) return;
        __weak typeof(self) weakSelf = self;
        [self ocrImage:img completion:^(NSArray<NSDictionary *> *items) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NSMutableArray *texts = [NSMutableArray array];
                for (NSDictionary *i in items) [texts addObject:i[@"text"]];
                if (texts.count) {
                    NSString *joined = [texts componentsJoinedByString:@" | "];
                    SNWriteLog([@"识别: " stringByAppendingString:joined]);
                    SNShowOnScreen(joined);   // 显示在屏幕上，截屏发回即可
                }
                [weakSelf matchRulesWithItems:items inSize:img.size];
            });
        }];
    }
}
@end

%hook UIViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [[SNAutomationEngine shared] scheduleScan];
    });
}
%end
