#import <UIKit/UIKit.h>
#import <Vision/Vision.h>

// ============================================================
//  TikTok 自动上下播 —— 识别文字再点击（泰文版）
//  逻辑：每 2 秒截屏 -> Vision OCR(泰+英+中) -> 命中关键词 ->
//        按识别到的文字位置模拟点击
//  当前规则：识别到「เริ่ม LIVE / LIVE 大按钮」自动点它开播
//  下播规则：等拿到直播中界面截图后再补
// ============================================================

static BOOL kSNEnabled = YES;
static NSTimeInterval kSNScanInterval   = 2.0;
static NSTimeInterval kSNActionCooldown = 8.0;   // 点一次后冷却，防重复点

// 规则表
// keyword : 要识别的文字
// action  : @"tap" 点击 / @"log" 只记录
// minY,maxY : 命中框中心 Y 占屏高的比例范围（0=顶, 1=底），可省略
// minW     : 命中框最小宽度占屏宽比例（用来锁定"大按钮"），可省略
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

#pragma mark - 日志 + 屏幕浮层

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

static UIWindow *kSNOverlayWindow = nil;
static UILabel  *kSNOverlayLabel  = nil;

static void SNShowOnScreen(NSString *text) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!kSNOverlayWindow) {
            UIWindow *win = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
            win.windowLevel = UIWindowLevelStatusBar + 100.0;
            win.userInteractionEnabled = NO;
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
            win.hidden = NO;
        }
        kSNOverlayLabel.text = [@"[SN 识别] " stringByAppendingString:text];
    });
}

#pragma mark - 引擎

@interface SNAutomationEngine : NSObject
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDate *> *lastFire;
@property (nonatomic, assign) NSInteger tapCount;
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
        e.tapCount = 0;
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
    SNWriteLog(@"自动化引擎已启动（泰文识别 + 自动点击开播）");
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
    // 泰文 + 英文 + 中文（TikTok 泰文界面关键）
    req.recognitionLanguages = @[@"th-TH", @"en-US", @"zh-Hans"];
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
            CGFloat w = norm.size.width * size.width;
            CGFloat h = norm.size.height * size.height;
            CGFloat cx = x + w * 0.5;
            CGFloat cy = y + h * 0.5;

            // 位置/宽度条件过滤（锁定大按钮，避免误点顶部标签）
            if (rule[@"minY"] && cy / size.height < [rule[@"minY"] floatValue]) continue;
            if (rule[@"maxY"] && cy / size.height > [rule[@"maxY"] floatValue]) continue;
            if (rule[@"minW"] && w / size.width  < [rule[@"minW"] floatValue]) continue;

            SNWriteLog([NSString stringWithFormat:@"命中「%@」->「%@」 中心(%.0f,%.0f)",
                        keyword, text, cx, cy]);
            self.lastFire[keyword] = [NSDate date];
            if ([action isEqualToString:@"tap"]) {
                [self tapAtPoint:CGPointMake(cx, cy)];
            }
            break;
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
                if (texts.count) {
                    NSString *joined = [texts componentsJoinedByString:@" | "];
                    SNWriteLog([@"识别: " stringByAppendingString:joined]);
                    SNShowOnScreen(joined);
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
