#import <UIKit/UIKit.h>
#import <Vision/Vision.h>

// ============================================================
//  TikTok 自动上下播 —— 定时关播/重开 + 违规熔断（泰文版）
//
//  用法：注入一次后，顶部出现 [SN] 浮条，点它可以填两个时间：
//        关播（几小时后）、重开（几小时后，须大于关播）。
//        你自己手动开播 → 到点自动关播 → 到点自动重开 → 循环。
//        一旦屏幕出现违规字样 → 点确定 → 立即下播并彻底停止，
//        不再自动上播，直到你点浮条手动重新启用。
//
//  平时每 3 秒安静看一眼屏幕，只在到点或违规时才动作。
// ============================================================

#pragma mark - 可调参数（真机调试主要改这里）

static NSTimeInterval kSNScanInterval   = 3.0;    // 每几秒识别一次
static NSTimeInterval kSNTapGap         = 1.5;    // 两次点击最小间隔，防连点
static double kSNDefaultCloseHours      = 2.0;    // 默认关播：2 小时后

static NSString * const kSNCloseKey   = @"sn_close_hours";
static NSString * const kSNReopenKey  = @"sn_reopen_hours";
static NSString * const kSNFusedKey   = @"sn_fused";

// 纯图标按钮的归一化坐标 (x,y)：0=左/上，1=右/下。真机若点不准，微调这几个数
static CGPoint const kSNPointPower    = {0.95, 0.095};  // 直播中右上角电源开关
static CGPoint const kSNPointCloseX   = {0.06, 0.105};  // 总结页左上角 X
static CGPoint const kSNPointPlus     = {0.50, 0.945};  // 主页底部中间 +
static CGPoint const kSNPointDot      = {0.085, 0.25};  // 商品集 A 左边红色圆点
static CGPoint const kSNPointBack     = {0.05, 0.085};  // 左上角 ＜
static CGPoint const kSNPointOutside  = {0.50, 0.25};   // 白色商品框外的空白背景

// 违规关键词（出现即熔断）
static NSArray<NSString *> *SNViolationWords(void) {
    return @[@"การละเมิด", @"ถูกยกเลิก", @"แนวทางปฏิบัติ", @"violation", @"policy"];
}
// 「已被取消」类（点确定后系统已自动下播，不用再点下播）
static NSArray<NSString *> *SNCancelledWords(void) {
    return @[@"ถูกยกเลิก", @"LIVE ถูกยกเลิกแล้ว", @"ถูกยกเลิกแล้ว"];
}
// 弹窗里的「确定」类按钮
static NSArray<NSString *> *SNConfirmWords(void) {
    return @[@"ตกลง", @"ยืนยัน", @"ดูรายละเอียด", @"OK", @"Confirm"];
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
    return nil;
}
@end

#pragma mark - 引擎

@interface SNAutomationEngine : NSObject
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, strong) NSDate  *cycleStart;      // 本轮开播时刻 T0
@property (nonatomic, strong) NSDate  *nextFireDate;    // 下一次关播/重开时刻
@property (nonatomic, assign) BOOL     nextIsClose;     // YES=下一次关播, NO=下一次重开
@property (nonatomic, assign) BOOL     fused;           // 违规熔断标志
@property (nonatomic, assign) BOOL     fuseAfterClose;  // 违规下播完成后是否熔断
@property (nonatomic, strong) NSArray<NSDictionary *> *chain;
@property (nonatomic, assign) NSInteger stepIndex;
@property (nonatomic, strong) NSDate  *stepEnterTime;
@property (nonatomic, strong) NSDate  *lastTapTime;
@property (nonatomic, strong) NSDate  *lastViolationTime;
@property (nonatomic, strong) UIWindow *overlayWindow;
@property (nonatomic, strong) UIButton *overlayBtn;
@property (nonatomic, strong) UILabel  *overlayLabel;
+ (instancetype)shared;
- (void)scheduleScan;
@end

@implementation SNAutomationEngine

+ (instancetype)shared {
    static SNAutomationEngine *e = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        e = [[self alloc] init];
        e.fused = [NSUserDefaults.standardUserDefaults boolForKey:kSNFusedKey];
    });
    return e;
}

- (double)closeHours {
    double h = [NSUserDefaults.standardUserDefaults doubleForKey:kSNCloseKey];
    return h > 0 ? h : kSNDefaultCloseHours;
}
- (double)reopenHours {
    double h = [NSUserDefaults.standardUserDefaults doubleForKey:kSNReopenKey];
    double c = [self closeHours];
    return h > c ? h : c + 0.1;   // 保证重开晚于关播
}

- (void)scheduleScan {
    if (self.timer.valid) return;
    if (!self.cycleStart) self.cycleStart = [NSDate date];
    if (!self.nextFireDate) {
        self.nextFireDate = [self.cycleStart dateByAddingTimeInterval:[self closeHours] * 3600.0];
        self.nextIsClose = YES;
    }
    [self ensureOverlay];
    self.timer = [NSTimer scheduledTimerWithTimeInterval:kSNScanInterval
                                                 target:self selector:@selector(scanOnce)
                                               userInfo:nil repeats:YES];
    SNWriteLog([NSString stringWithFormat:@"启动：关播 %.2f 小时后 / 重开 %.2f 小时后%s",
                [self closeHours], [self reopenHours], self.fused ? "（当前已熔断）" : ""]);
}

#pragma mark - 浮条 UI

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
    btn.titleLabel.font = [UIFont systemFontOfSize:11];
    btn.titleLabel.numberOfLines = 1;
    [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [btn addTarget:self action:@selector(openSettings) forControlEvents:UIControlEventTouchUpInside];
    [root addSubview:btn];
    root.tapTarget = btn;

    UILabel *lab = [[UILabel alloc] initWithFrame:CGRectMake(10, 82, w - 20, 76)];
    lab.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.62];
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

- (NSString *)stateLine {
    if (self.fused) return @"已违规熔断，不再自动开播";
    NSTimeInterval remain = [self.nextFireDate timeIntervalSinceDate:[NSDate date]];
    if (remain < 0) remain = 0;
    long m = (long)remain / 60;
    long h = m / 60;
    NSString *act = self.nextIsClose ? @"关播" : @"重开";
    return [NSString stringWithFormat:@"%@倒计时 %ld小时%02ld分", act, h, m % 60];
}

- (void)updateOverlayWithText:(NSString *)ocrText {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self ensureOverlay];
        NSString *btnTitle;
        if (self.fused) {
            btnTitle = @"[SN] 已违规熔断 · 点此重新启用";
        } else {
            btnTitle = [NSString stringWithFormat:@"[SN] 关播%.2fh / 重开%.2fh · %@ · 点此设置",
                        [self closeHours], [self reopenHours], [self stateLine]];
        }
        [self.overlayBtn setTitle:btnTitle forState:UIControlStateNormal];
        NSString *chainName = (self.chain.count && self.stepIndex < self.chain.count)
                              ? [NSString stringWithFormat:@"执行中：%@(%ld/%lu)\n",
                                self.chain[self.stepIndex][@"name"], (long)self.stepIndex + 1,
                                (unsigned long)self.chain.count] : @"";
        self.overlayLabel.text = [NSString stringWithFormat:@"%@%@", chainName, ocrText];
    });
}

- (UIViewController *)topViewController {
    UIWindow *key = nil;
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w.isKeyWindow) { key = w; break; }
    }
    if (!key) key = UIApplication.sharedApplication.windows.firstObject;
    UIViewController *vc = key.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

#pragma mark - 点浮条 → 设置时间 / 重新启用

- (void)openSettings {
    UIViewController *presenter = [self topViewController];
    if (!presenter) return;

    if (self.fused) {
        UIAlertController *ac = [UIAlertController
            alertControllerWithTitle:@"已因违规停止"
            message:@"之前检测到违规并已停止自动开播。要重新启用吗？"
            preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [ac addAction:[UIAlertAction actionWithTitle:@"重新启用" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction * _Nonnull a) {
                self.fused = NO;
                [NSUserDefaults.standardUserDefaults setBool:NO forKey:kSNFusedKey];
                [NSUserDefaults.standardUserDefaults synchronize];
                self.fuseAfterClose = NO;
                self.chain = nil;
                self.cycleStart = [NSDate date];
                self.nextFireDate = [self.cycleStart dateByAddingTimeInterval:[self closeHours] * 3600.0];
                self.nextIsClose = YES;
                SNWriteLog(@"用户重新启用自动化，重新从现在计时");
            }]];
        [presenter presentViewController:ac animated:YES completion:nil];
        return;
    }

    UIAlertController *ac = [UIAlertController
        alertControllerWithTitle:@"设置自动关播 / 重开时间"
        message:@"填小时数，可填小数。\n重开必须晚于关播，例如 关播 2、重开 2.1 = 开播 2 小时后关，再过约 6 分钟重开。\n设置后从现在开始计时。"
        preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField * _Nonnull tf) {
        tf.keyboardType = UIKeyboardTypeDecimalPad;
        tf.placeholder = @"几小时后关播";
        tf.text = [NSString stringWithFormat:@"%g", [self closeHours]];
    }];
    [ac addTextFieldWithConfigurationHandler:^(UITextField * _Nonnull tf) {
        tf.keyboardType = UIKeyboardTypeDecimalPad;
        tf.placeholder = @"几小时后重开（须大于关播）";
        tf.text = [NSString stringWithFormat:@"%g", [self reopenHours]];
    }];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction * _Nonnull a) {
            double c = [ac.textFields[0].text doubleValue];
            double r = [ac.textFields[1].text doubleValue];
            if (c <= 0 || r <= c) {
                SNWriteLog(@"时间无效：需满足 重开 > 关播 > 0");
                return;
            }
            [NSUserDefaults.standardUserDefaults setDouble:c forKey:kSNCloseKey];
            [NSUserDefaults.standardUserDefaults setDouble:r forKey:kSNReopenKey];
            [NSUserDefaults.standardUserDefaults synchronize];
            self.chain = nil;
            self.fuseAfterClose = NO;
            self.cycleStart = [NSDate date];
            self.nextFireDate = [self.cycleStart dateByAddingTimeInterval:c * 3600.0];
            self.nextIsClose = YES;
            SNWriteLog([NSString stringWithFormat:@"用户设定：关播 %.2f 小时后 / 重开 %.2f 小时后，从现在计时", c, r]);
        }]];
    [presenter presentViewController:ac animated:YES completion:nil];
}

#pragma mark - 阶段链定义

- (NSArray<NSDictionary *> *)closeChain {
    // 关播：电源 → 确认结束 → 关总结页 → 回主页点+
    return @[
        @{ @"name": @"点右上电源", @"tapPoint": [NSValue valueWithCGPoint:kSNPointPower],
           @"avoid": @[@"เยี่ยมมาก", @"จบ LIVE หรือไม่"] },
        @{ @"name": @"确认结束直播", @"wait": @[@"จบตอนนี้"], @"tapKeyword": @"จบตอนนี้" },
        @{ @"name": @"关闭总结页", @"wait": @[@"เยี่ยมมาก"], @"tapPoint": [NSValue valueWithCGPoint:kSNPointCloseX] },
        @{ @"name": @"回主页点+", @"avoid": @[@"เยี่ยมมาก", @"จบตอนนี้"],
           @"tapPoint": [NSValue valueWithCGPoint:kSNPointPlus] }
    ];
}

- (NSArray<NSDictionary *> *)openChain {
    // 重开：LIVE → 添加产品入口(ร้านค้า/ธุรกิจ) → ... → เริ่ม LIVE
    return @[
        @{ @"name": @"点底部LIVE", @"wait": @[@"LIVE"], @"tapKeyword": @"LIVE",
           @"minY": @0.85 },
        @{ @"name": @"添加产品入口",
           @"choices": @[
               @{ @"keyword": @"ร้านค้า", @"tapKeyword": @"ร้านค้า", @"goto": @3 },
               @{ @"keyword": @"ธุรกิจ", @"tapKeyword": @"ธุรกิจ", @"goto": @2 }
           ] },
        @{ @"name": @"点TikTok Shop", @"wait": @[@"TikTok Shop"], @"tapKeyword": @"TikTok Shop" },
        @{ @"name": @"点添加商品", @"wait": @[@"เลือกสินค้าสำหรับ LIVE"],
           @"tapKeyword": @"เพิ่มสินค้า", @"minY": @0.80 },
        @{ @"name": @"选商品集行", @"wait": @[@"ชุดสินค้าสำหรับ LIVE"],
           @"tapKeyword": @"ชุดสินค้าสำหรับ LIVE", @"tapX": @0.10 },
        @{ @"name": @"商品集选红点", @"wait": @[@"ชุดสินค้า LIVE", @"เพิ่มทั้งหมด"],
           @"tapPoint": [NSValue valueWithCGPoint:kSNPointDot] },
        @{ @"name": @"点添加全部", @"wait": @[@"เพิ่มทั้งหมด"],
           @"tapKeyword": @"เพิ่มทั้งหมด", @"minY": @0.80 },
        @{ @"name": @"返回第1次", @"tapPoint": [NSValue valueWithCGPoint:kSNPointBack] },
        @{ @"name": @"返回第2次", @"tapPoint": [NSValue valueWithCGPoint:kSNPointBack] },
        @{ @"name": @"点白框外空白", @"tapPoint": [NSValue valueWithCGPoint:kSNPointOutside] },
        @{ @"name": @"点开始直播", @"wait": @[@"เริ่ม LIVE"],
           @"tapKeyword": @"เริ่ม LIVE", @"minY": @0.70 }
    ];
}

#pragma mark - 截屏 + OCR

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

#pragma mark - 工具

- (BOOL)text:(NSString *)joined containsAny:(NSArray<NSString *> *)words {
    for (NSString *w in words) {
        if ([joined containsString:w]) return YES;
    }
    return NO;
}

// 找命中某个关键词的框，返回点击点（tapX: 0=左边缘, 0.5=中心, 1=右边缘）
- (BOOL)items:(NSArray<NSDictionary *> *)items
   hitKeyword:(NSString *)keyword
         size:(CGSize)size
         tapX:(CGFloat)tapX
       minY:(CGFloat)minY
       point:(CGPoint *)outPoint {
    for (NSDictionary *item in items) {
        if (![item[@"text"] containsString:keyword]) continue;
        CGRect norm = [item[@"box"] CGRectValue];
        CGFloat x = norm.origin.x * size.width;
        CGFloat y = (1.0f - norm.origin.y - norm.size.height) * size.height;
        CGFloat w = norm.size.width * size.width;
        CGFloat h = norm.size.height * size.height;
        CGFloat cy = y + h * 0.5;
        if (minY > 0 && cy / size.height < minY) continue;
        *outPoint = CGPointMake(x + w * tapX, cy);
        return YES;
    }
    return NO;
}

- (BOOL)canTap {
    if (!self.lastTapTime) return YES;
    return [[NSDate date] timeIntervalSinceDate:self.lastTapTime] >= kSNTapGap;
}

- (void)markTap {
    self.lastTapTime = [NSDate date];
}

- (void)fuseNow {
    self.fused = YES;
    [NSUserDefaults.standardUserDefaults setBool:YES forKey:kSNFusedKey];
    [NSUserDefaults.standardUserDefaults synchronize];
    self.chain = nil;
    self.fuseAfterClose = NO;
    SNWriteLog(@"【熔断】已彻底停止自动开播，直到手动重新启用");
}

#pragma mark - 主循环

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
                [weakSelf handleItems:items text:joined size:img.size];
                [weakSelf updateOverlayWithText:joined];
            });
        }];
    }
}

- (void)handleItems:(NSArray<NSDictionary *> *)items text:(NSString *)joined size:(CGSize)size {
    if (self.fused) return;   // 熔断后什么都不做

    // 1) 违规检测（最高优先级）
    if ([self text:joined containsAny:SNViolationWords()]) {
        if (self.lastViolationTime &&
            [[NSDate date] timeIntervalSinceDate:self.lastViolationTime] < 12.0) return;
        self.lastViolationTime = [NSDate date];
        SNWriteLog([@"【检测到违规】" stringByAppendingString:joined]);

        // 点弹窗里的「确定」
        for (NSString *cw in SNConfirmWords()) {
            CGPoint p;
            if ([self items:items hitKeyword:cw size:size tapX:0.5 minY:0 point:&p]) {
                [self tapAtPoint:p];
                [self markTap];
                break;
            }
        }
        // 已被取消：已自动下播，直接熔断；否则：立即执行下播再熔断
        if ([self text:joined containsAny:SNCancelledWords()]) {
            [self fuseNow];
        } else {
            self.chain = [self closeChain];
            self.stepIndex = 0;
            self.stepEnterTime = [NSDate date];
            self.fuseAfterClose = YES;
            SNWriteLog(@"【违规下播】点确定后执行关播，完成后熔断");
        }
        return;
    }

    // 2) 正在执行某条链
    if (self.chain.count) {
        [self runCurrentStepWithItems:items text:joined size:size];
        return;
    }

    // 3) 空闲：检查是否到关播/重开时间
    if ([[NSDate date] timeIntervalSinceDate:self.nextFireDate] >= 0) {
        if (self.nextIsClose) {
            self.chain = [self closeChain];
            SNWriteLog(@"到点：开始执行关播流程");
        } else {
            self.chain = [self openChain];
            SNWriteLog(@"到点：开始执行重开流程");
        }
        self.stepIndex = 0;
        self.stepEnterTime = [NSDate date];
        [self runCurrentStepWithItems:items text:joined size:size];
    }
}

- (void)chainDone {
    NSString *tag = self.fuseAfterClose ? @"违规下播" : (self.nextIsClose ? @"关播" : @"重开");
    SNWriteLog([NSString stringWithFormat:@"【%@流程完成】", tag]);
    self.chain = nil;
    if (self.fuseAfterClose) {
        [self fuseNow];
        return;
    }
    if (self.nextIsClose) {
        // 关播完成 → 等重开时间（仍从 T0 算起）
        self.nextIsClose = NO;
        self.nextFireDate = [self.cycleStart dateByAddingTimeInterval:[self reopenHours] * 3600.0];
    } else {
        // 重开完成 → 新的一轮，T0 = 现在
        self.cycleStart = [NSDate date];
        self.nextIsClose = YES;
        self.nextFireDate = [self.cycleStart dateByAddingTimeInterval:[self closeHours] * 3600.0];
    }
}

- (void)runCurrentStepWithItems:(NSArray<NSDictionary *> *)items text:(NSString *)joined size:(CGSize)size {
    if (self.stepIndex >= self.chain.count) { [self chainDone]; return; }
    NSDictionary *step = self.chain[self.stepIndex];

    // 等待文字条件
    NSArray *wait = step[@"wait"];
    if (wait.count && ![self text:joined containsAny:wait]) {
        [self stepTimeoutCheck:step];
        return;
    }
    // 排除文字条件
    NSArray *avoid = step[@"avoid"];
    if (avoid.count && [self text:joined containsAny:avoid]) {
        [self stepTimeoutCheck:step];
        return;
    }

    if (![self canTap]) return;

    // 分支选择
    NSArray *choices = step[@"choices"];
    if (choices.count) {
        for (NSDictionary *ch in choices) {
            if ([joined containsString:ch[@"keyword"]]) {
                CGPoint p;
                if ([self items:items hitKeyword:ch[@"tapKeyword"] size:size tapX:0.5 minY:0 point:&p]) {
                    SNWriteLog([NSString stringWithFormat:@"分支命中「%@」→ 点「%@」", ch[@"keyword"], ch[@"tapKeyword"]]);
                    [self tapAtPoint:p]; [self markTap];
                    NSInteger go = [ch[@"goto"] integerValue];
                    self.stepIndex = (go >= 0 && go < self.chain.count) ? go : self.stepIndex + 1;
                    self.stepEnterTime = [NSDate date];
                    return;
                }
            }
        }
        [self stepTimeoutCheck:step];
        return;
    }

    // 点固定坐标
    NSValue *pv = step[@"tapPoint"];
    if (pv) {
        CGPoint norm = [pv CGPointValue];
        CGPoint p = CGPointMake(norm.x * size.width, norm.y * size.height);
        SNWriteLog([NSString stringWithFormat:@"步骤「%@」→ 点坐标(%.0f,%.0f)", step[@"name"], p.x, p.y]);
        [self tapAtPoint:p]; [self markTap];
        self.stepIndex++;
        self.stepEnterTime = [NSDate date];
        return;
    }

    // 点关键词命中框
    NSString *kw = step[@"tapKeyword"];
    if (kw) {
        CGPoint p;
        CGFloat tapX = step[@"tapX"] ? [step[@"tapX"] floatValue] : 0.5;
        CGFloat minY = step[@"minY"] ? [step[@"minY"] floatValue] : 0;
        if ([self items:items hitKeyword:kw size:size tapX:tapX minY:minY point:&p]) {
            SNWriteLog([NSString stringWithFormat:@"步骤「%@」→ 点「%@」(%.0f,%.0f)", step[@"name"], kw, p.x, p.y]);
            [self tapAtPoint:p]; [self markTap];
            self.stepIndex++;
            self.stepEnterTime = [NSDate date];
            return;
        }
    }
    [self stepTimeoutCheck:step];
}

// 某一步卡住太久就跳过，避免整个流程死锁
- (void)stepTimeoutCheck:(NSDictionary *)step {
    if (!self.stepEnterTime) { self.stepEnterTime = [NSDate date]; return; }
    NSTimeInterval waited = [[NSDate date] timeIntervalSinceDate:self.stepEnterTime];
    NSTimeInterval limit = step[@"choices"] ? 20.0 : 45.0;
    if (waited >= limit) {
        SNWriteLog([NSString stringWithFormat:@"步骤「%@」等待超时，跳过", step[@"name"]]);
        self.stepIndex++;
        self.stepEnterTime = [NSDate date];
    }
}

#pragma mark - 进程内点击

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

    UIView *v = hit;
    while (v) {
        if ([v isKindOfClass:[UIControl class]]) {
            UIControl *c = (UIControl *)v;
            [c sendActionsForControlEvents:UIControlEventTouchUpInside];
            return;
        }
        v = v.superview;
    }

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
    } @catch (NSException *ex) {
        SNWriteLog([NSString stringWithFormat:@"合成触摸失败: %@", ex.reason]);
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
