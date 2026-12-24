#import <UIKit/UIKit.h>
#import <Vision/Vision.h>

// ============================================================
//  TikTok 自动上下播 —— 手机点浮条自设时间 + 到点执行（泰文版）
//
//  用法：注入一次后，屏幕顶部会出现一条 [SN] 浮条，
//        点它 → 输入「每隔几小时执行一次」（如 2 = 每2小时，0.5 = 半小时）
//        → 到点自动点一次开播按钮，之后按同样间隔循环。
//        以后想改时间，随时点浮条重新输入，无需重新编译注入。
//
//  平时只安静看屏幕（每 10 秒识别一次，绝不乱点），
//  只有到点了才真正点击一次。
// ============================================================

static double kSNDefaultIntervalHours = 3.0;      // 首次默认间隔（可点浮条改）
static NSTimeInterval kSNScanInterval = 10.0;     // 每 10 秒看一眼屏幕（只识别，不点击）
static NSString * const kSNIntervalKey = @"sn_interval_hours";

static NSArray<NSDictionary *> *SNRules(void) {
    return @[
        // 开播红色大按钮「เริ่ม LIVE」：位于屏幕下半部、宽按钮
        @{ @"keyword": @"เริ่ม LIVE", @"action": @"tap",
           @"minY": @0.50, @"maxY": @0.92, @"minW": @0.20 },
        @{ @"keyword": @"เริ่มไลฟ์",  @"action": @"tap",
           @"minY": @0.50, @"maxY": @0.92, @"minW": @0.20 },
        // 兜底：只认出 LIVE 时，用"下半部大按钮"条件锁定开播键
        @{ @"keyword": @"LIVE", @"action": @"tap",
           @"minY": @0.55, @"maxY": @0.90, @"minW": @0.25 }
    ];
}

#pragma mark - 日志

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

#pragma mark - 穿透容器：只有浮条按钮能点，其余区域穿透给 TikTok

@interface SNOverlayView : UIView
@property (nonatomic, weak) UIView *tapTarget;
@end

@implementation SNOverlayView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.tapTarget && !self.tapTarget.hidden &&
        CGRectContainsPoint(self.tapTarget.frame, point)) {
        return self.tapTarget;
    }
    return nil;   // 其余地方不拦截，交给下面的 TikTok
}
@end

#pragma mark - 引擎

@interface SNAutomationEngine : NSObject
@property (nonatomic, strong) NSTimer   *timer;
@property (nonatomic, strong) NSDate    *fireDate;   // 下一次执行时刻
@property (nonatomic, assign) NSInteger  tapCount;
@property (nonatomic, strong) UIWindow  *overlayWindow;
@property (nonatomic, strong) UIButton  *overlayBtn;
@property (nonatomic, strong) UILabel   *overlayLabel;
+ (instancetype)shared;
- (void)scheduleScan;
@end

@implementation SNAutomationEngine

+ (instancetype)shared {
    static SNAutomationEngine *e = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        e = [[self alloc] init];
        e.tapCount = 0;
    });
    return e;
}

- (double)intervalHours {
    double h = [NSUserDefaults.standardUserDefaults doubleForKey:kSNIntervalKey];
    return h > 0 ? h : kSNDefaultIntervalHours;
}

- (NSTimeInterval)actionInterval {
    return [self intervalHours] * 3600.0;
}

- (void)scheduleScan {
    if (self.timer.valid) return;
    if (!self.fireDate) {
        self.fireDate = [NSDate dateWithTimeIntervalSinceNow:[self actionInterval]];
    }
    [self ensureOverlay];
    self.timer = [NSTimer scheduledTimerWithTimeInterval:kSNScanInterval
                                                 target:self
                                               selector:@selector(scanOnce)
                                               userInfo:nil
                                                repeats:YES];
    SNWriteLog([NSString stringWithFormat:@"已启动：每 %.1f 小时执行一次（点顶部浮条可改时间）", [self intervalHours]]);
}

#pragma mark 浮条 UI

- (void)ensureOverlay {
    if (self.overlayWindow) return;
    UIWindow *win = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    win.windowLevel = UIWindowLevelStatusBar + 100.0;
    win.backgroundColor = [UIColor clearColor];
    win.hidden = NO;   // 不 makeKeyAndVisible，避免抢 TikTok 的 keyWindow

    SNOverlayView *root = [[SNOverlayView alloc] initWithFrame:win.bounds];
    root.backgroundColor = [UIColor clearColor];

    CGFloat w = win.bounds.size.width;
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    btn.frame = CGRectMake(10, 44, w - 20, 34);
    btn.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.78];
    btn.layer.cornerRadius = 8;
    btn.titleLabel.font = [UIFont systemFontOfSize:12];
    btn.titleLabel.numberOfLines = 1;
    [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [btn addTarget:self action:@selector(openTimePicker)
          forControlEvents:UIControlEventTouchUpInside];
    [root addSubview:btn];
    root.tapTarget = btn;

    UILabel *lab = [[UILabel alloc] initWithFrame:CGRectMake(10, 82, w - 20, 76)];
    lab.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.65];
    lab.layer.cornerRadius = 8;
    lab.textColor = [UIColor whiteColor];
    lab.font = [UIFont systemFontOfSize:11];
    lab.numberOfLines = 0;
    lab.lineBreakMode = NSLineBreakByWordWrapping;
    lab.userInteractionEnabled = NO;
    [root addSubview:lab];

    [win addSubview:root];
    self.overlayBtn = btn;
    self.overlayLabel = lab;
    self.overlayWindow = win;
}

- (NSString *)countdownText {
    NSTimeInterval remain = [self.fireDate timeIntervalSinceDate:[NSDate date]];
    if (remain < 0) remain = 0;
    long totalMin = (long)remain / 60;
    long h = totalMin / 60;
    long m = totalMin % 60;
    return [NSString stringWithFormat:@"下次执行：%ld小时%02ld分后", h, m];
}

- (void)updateOverlayWithText:(NSString *)ocrText {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self ensureOverlay];
        double hours = [self intervalHours];
        NSString *btnTitle = [NSString stringWithFormat:@"[SN] %@ · 点此改时间", [self countdownText]];
        [self.overlayBtn setTitle:btnTitle forState:UIControlStateNormal];
        self.overlayLabel.text = [NSString stringWithFormat:@"每 %.1f 小时执行一次\n%@", hours, ocrText];
    });
}

#pragma mark 点浮条 → 弹出输入时间

- (UIViewController *)topViewController {
    UIWindow *key = UIApplication.sharedApplication.keyWindow;
    if (!key) key = UIApplication.sharedApplication.windows.firstObject;
    UIViewController *vc = key.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

- (void)openTimePicker {
    UIViewController *presenter = [self topViewController];
    if (!presenter) return;

    UIAlertController *ac = [UIAlertController
        alertControllerWithTitle:@"设置执行时间"
        message:@"每隔几小时点一次开播？\n例如 2 = 每2小时，0.5 = 半小时（填小数可快速测试）"
        preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField * _Nonnull tf) {
        tf.keyboardType = UIKeyboardTypeDecimalPad;
        tf.placeholder = @"小时数";
        tf.text = [NSString stringWithFormat:@"%g", [self intervalHours]];
    }];
    UIAlertAction *cancel = [UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil];
    UIAlertAction *ok = [UIAlertAction actionWithTitle:@"确定"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull a) {
            double h = [ac.textFields.firstObject.text doubleValue];
            if (h <= 0) {
                SNWriteLog(@"输入的时间无效，已忽略");
                return;
            }
            [NSUserDefaults.standardUserDefaults setDouble:h forKey:kSNIntervalKey];
            [NSUserDefaults.standardUserDefaults synchronize];
            self.fireDate = [NSDate dateWithTimeIntervalSinceNow:h * 3600.0];
            SNWriteLog([NSString stringWithFormat:@"用户设定：每 %.2f 小时执行一次，下次 %.0f 分钟后", h, h * 60.0]);
        }];
    [ac addAction:cancel];
    [ac addAction:ok];
    [presenter presentViewController:ac animated:YES completion:nil];
}

#pragma mark 截屏 + OCR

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
    req.recognitionLanguages = @[@"th-TH", @"en-US", @"zh-Hans"];
    req.usesLanguageCorrection = YES;
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:cg options:@{}];
    NSError *err = nil;
    [handler performRequests:@[req] error:&err];
    if (err) SNWriteLog([NSString stringWithFormat:@"OCR 失败: %@", err.localizedDescription]);
}

- (void)matchRulesWithItems:(NSArray<NSDictionary *> *)items inSize:(CGSize)size {
    // 没到设定时间：只看不点
    if ([[NSDate date] timeIntervalSinceDate:self.fireDate] < 0) return;

    for (NSDictionary *rule in SNRules()) {
        NSString *keyword = rule[@"keyword"];
        NSString *action  = rule[@"action"];

        for (NSDictionary *item in items) {
            NSString *text = item[@"text"];
            if (![text containsString:keyword]) continue;

            CGRect norm = [item[@"box"] CGRectValue];
            CGFloat x = norm.origin.x * size.width;
            CGFloat y = (1.0f - norm.origin.y - norm.size.height) * size.height;
            CGFloat w = norm.size.width * size.width;
            CGFloat h = norm.size.height * size.height;
            CGFloat cx = x + w * 0.5;
            CGFloat cy = y + h * 0.5;

            // 位置/宽度条件过滤（锁定大按钮，避免误点顶部标签）
            if (rule[@"minY"] && cy / size.height < [rule[@"minY"] floatValue]) continue;
            if (rule[@"maxY"] && cy / size.height > [rule[@"maxY"] floatValue]) continue;
            if (rule[@"minW"] && w / size.width  < [rule[@"minW"] floatValue]) continue;

            SNWriteLog([NSString stringWithFormat:@"到点触发「%@」->「%@」 中心(%.0f,%.0f)",
                        keyword, text, cx, cy]);
            // 点完排下一次（按同样间隔循环）
            self.fireDate = [NSDate dateWithTimeIntervalSinceNow:[self actionInterval]];
            if ([action isEqualToString:@"tap"]) {
                [self tapAtPoint:CGPointMake(cx, cy)];
            }
            return;   // 一次只点一个
        }
    }
}

// 进程内模拟点击：优先 UIControl，其次合成触摸事件
- (void)tapAtPoint:(CGPoint)point {
    UIWindow *win = nil;
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w.isKeyWindow && !w.hidden) { win = w; break; }
    }
    if (!win) return;
    UIView *hit = [win hitTest:point withEvent:nil];
    if (!hit) {
        SNWriteLog(@"点击位置没有可响应视图");
        return;
    }

    // 1) 沿响应链找 UIControl，直接触发
    UIView *v = hit;
    while (v) {
        if ([v isKindOfClass:[UIControl class]]) {
            UIControl *c = (UIControl *)v;
            SNWriteLog([NSString stringWithFormat:@"点击控件: %@", NSStringFromClass(c.class)]);
            [c sendActionsForControlEvents:UIControlEventTouchUpInside];
            self.tapCount++;
            return;
        }
        v = v.superview;
    }

    // 2) 兜底：合成 UITouch/UIEvent 发给命中视图（支持自定义按钮/手势）
    @try {
        UITouch *touch = [[UITouch alloc] init];
        [touch setValue:win forKey:@"_window"];
        [touch setValue:hit forKey:@"_view"];
        [touch setValue:[NSValue valueWithCGPoint:point] forKey:@"_locationInWindow"];
        [touch setValue:[NSValue valueWithCGPoint:point] forKey:@"_previousLocationInWindow"];
        [touch setValue:@(UITouchPhaseBegan) forKey:@"_phase"];
        [touch setValue:@(1) forKey:@"_tapCount"];
        [touch setValue:[NSDate date] forKey:@"_timestamp"];
        NSSet *touches = [NSSet setWithObject:touch];
        UIEvent *event = [[UIEvent alloc] init];
        [event setValue:touches forKey:@"_allTouches"];
        [event setValue:@(UIEventTypeTouches) forKey:@"_type"];
        [hit touchesBegan:touches withEvent:event];
        [touch setValue:@(UITouchPhaseEnded) forKey:@"_phase"];
        [hit touchesEnded:touches withEvent:event];
        SNWriteLog([NSString stringWithFormat:@"合成触摸点击: %@", NSStringFromClass(hit.class)]);
        self.tapCount++;
    } @catch (NSException *ex) {
        SNWriteLog([NSString stringWithFormat:@"合成触摸失败: %@", ex.reason]);
    }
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
                NSString *joined = texts.count ? [texts componentsJoinedByString:@" | "] : @"(无文字)";
                SNWriteLog([@"识别: " stringByAppendingString:joined]);
                [weakSelf updateOverlayWithText:joined];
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
