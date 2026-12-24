#import <UIKit/UIKit.h>
#import <Vision/Vision.h>

// ============================================================
//  TikTok 自动上下播 —— 定时关播/重开 + 违规熔断（中/英/泰三语通用版）
//
//  用法：注入一次后，屏幕右侧有个小圆图标，点它展开精致面板：
//        填「多少分钟后下播」「多少分钟后重开」（分钟，须大于下播），
//        点保存后按右上角 × 收起面板。
//        你自己手动开播 → 到点自动下播 → 到点自动重开 → 循环。
//        一旦屏幕出现违规字样 → 点确定 → 立即下播并彻底停止，
//        不再自动上播，直到你点小图标手动重新启用。
//
//  平时每 15 分钟只扫一次中间弹窗区查违规，几乎不占资源。
// ============================================================

#pragma mark - 可调参数（真机调试主要改这里）

static NSTimeInterval kSNHeartbeat      = 1.0;    // 心跳：每秒刷新倒计时/判断到点，不 OCR
static NSTimeInterval kSNViolationGap   = 900.0;  // 违规检测：每 15 分钟扫一次（只扫中间弹窗区）
static NSTimeInterval kSNTapGap         = 1.5;    // 两次点击最小间隔，防连点
static double kSNDefaultCloseMin      = 120.0;   // 默认下播：120 分钟后
static double kSNDefaultReopenGapMin  = 6.0;     // 默认重开比下播晚 6 分钟

static NSString * const kSNCloseKey   = @"sn_close_min";
static NSString * const kSNReopenKey  = @"sn_reopen_min";
static NSString * const kSNFusedKey   = @"sn_fused";

// 纯图标按钮的归一化坐标 (x,y)：0=左/上，1=右/下。真机若点不准，微调这几个数
static CGPoint const kSNPointPower    = {0.95, 0.095};  // 直播中右上角电源开关
static CGPoint const kSNPointCloseX   = {0.06, 0.105};  // 总结页左上角 X
static CGPoint const kSNPointPlus     = {0.50, 0.945};  // 主页底部中间 +
static CGPoint const kSNPointDot      = {0.085, 0.25};  // 商品集 A 左边红色圆点
static CGPoint const kSNPointBack     = {0.05, 0.085};  // 左上角 ＜
static CGPoint const kSNPointOutside  = {0.50, 0.25};   // 白色商品框外的空白背景
// 关播确认弹窗右下「立即结束 / จบตอนนี้」按钮的兜底坐标（仅 OCR 完全认不出时用）
static CGPoint const kSNPointEndNow   = {0.70, 0.59};

// 违规关键词（出现即熔断）—— 中/英/泰三语
static NSArray<NSString *> *SNViolationWords(void) {
    return @[@"การละเมิด", @"ถูกยกเลิก", @"แนวทางปฏิบัติ",
             @"违规", @"违反", @"已被取消", @"直播已结束", @"社区准则", @"政策",
             @"violation", @"policy", @"violated", @"canceled", @"cancelled"];
}
// 「已被取消」类（点确定后系统已自动下播，不用再点下播）—— 中/英/泰三语
static NSArray<NSString *> *SNCancelledWords(void) {
    return @[@"ถูกยกเลิก", @"LIVE ถูกยกเลิกแล้ว", @"ถูกยกเลิกแล้ว",
             @"已被取消", @"直播已被取消", @"LIVE 已被取消",
             @"has been canceled", @"has been cancelled", @"live ended"];
}
// 弹窗里的「确定」类按钮 —— 中/英/泰三语
static NSArray<NSString *> *SNConfirmWords(void) {
    return @[@"ตกลง", @"ยืนยัน", @"ดูรายละเอียด",
             @"确定", @"确认", @"知道了", @"我明白了", @"好的",
             @"OK", @"Confirm", @"Got it", @"Understood"];
}

// 汇总三语关键词的小工具
static NSArray<NSString *> *SNWords(NSArray<NSString *> *th, NSArray<NSString *> *zh, NSArray<NSString *> *en) {
    NSMutableArray *all = [NSMutableArray array];
    if (th) [all addObjectsFromArray:th];
    if (zh) [all addObjectsFromArray:zh];
    if (en) [all addObjectsFromArray:en];
    return all;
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
@property (nonatomic, strong) NSDate  *lastViolationScan; // 上次违规检测时刻（15 分钟一次）
@property (nonatomic, assign) BOOL     scanning;         // 防重入：上一轮 OCR 没完不启动下一轮
@property (nonatomic, weak)   UIWindow *hostWindow;       // 挂载浮层的主窗口（弱引用）
@property (nonatomic, strong) UIButton *iconBtn;          // 收起态小圆图标（尺寸刚好 36x36）
@property (nonatomic, strong) UIView   *panel;            // 展开态精致面板
@property (nonatomic, strong) UILabel  *statusLabel;      // 面板里的倒计时/状态
@property (nonatomic, strong) UILabel  *stepLabel;        // 面板里的执行进度
@property (nonatomic, strong) UILabel  *diagLabel;        // 诊断：最近 OCR + 最近点击
@property (nonatomic, copy)   NSString *lastOcrText;      // 诊断：最近识别文字
@property (nonatomic, copy)   NSString *lastTapInfo;      // 诊断：最近点击详情
@property (nonatomic, strong) UITextField *closeField;    // 下播分钟输入
@property (nonatomic, strong) UITextField *reopenField;   // 重开分钟输入
@property (nonatomic, strong) UIButton *saveBtn;          // 保存并开始
@property (nonatomic, strong) UIButton *reenableBtn;      // 熔断后重新启用
@property (nonatomic, strong) UIButton *testBtn;          // 手动「立即测识别」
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

- (double)closeMin {
    double m = [NSUserDefaults.standardUserDefaults doubleForKey:kSNCloseKey];
    return m > 0 ? m : kSNDefaultCloseMin;
}
- (double)reopenMin {
    double m = [NSUserDefaults.standardUserDefaults doubleForKey:kSNReopenKey];
    double c = [self closeMin];
    return m > c ? m : c + kSNDefaultReopenGapMin;   // 保证重开晚于下播
}

- (void)scheduleScan {
    if (self.timer.valid) return;
    if (!self.cycleStart) self.cycleStart = [NSDate date];
    if (!self.nextFireDate) {
        self.nextFireDate = [self.cycleStart dateByAddingTimeInterval:[self closeMin] * 60.0];
        self.nextIsClose = YES;
    }
    [self ensureOverlay];
    self.timer = [NSTimer scheduledTimerWithTimeInterval:kSNHeartbeat
                                                 target:self selector:@selector(scanOnce)
                                               userInfo:nil repeats:YES];
    SNWriteLog([NSString stringWithFormat:@"启动：%.0f 分钟后下播 / %.0f 分钟后重开%s",
                [self closeMin], [self reopenMin], self.fused ? "（当前已熔断）" : ""]);
}

#pragma mark - 浮条 UI

// 找 TikTok 主窗口（优先复用已挂载的，避免临时弹窗导致浮层反复重建）
- (UIWindow *)baseWindow {
    if (self.hostWindow && !self.hostWindow.hidden) return self.hostWindow;
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w.isKeyWindow && !w.hidden) return w;
    }
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (!w.hidden) return w;
    }
    return nil;
}

- (void)dismissKeyboard {
    [self.panel endEditing:YES];
}

- (void)buildOverlayUIInWindow:(UIWindow *)win {
    // 只创建「尺寸刚好」的小 view，不覆盖全屏、不做自定义 hitTest，
    // 其余屏幕区域天然是 TikTok 原生界面，绝不吃触摸
    // ---- 收起态：右上角小圆图标 36x36 ----
    UIButton *icon = [UIButton buttonWithType:UIButtonTypeCustom];
    icon.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.45];
    icon.layer.cornerRadius = 18;
    icon.layer.borderWidth = 1;
    icon.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.5].CGColor;
    icon.titleLabel.font = [UIFont boldSystemFontOfSize:12];
    [icon setTitle:@"SN" forState:UIControlStateNormal];
    [icon setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [icon addTarget:self action:@selector(togglePanel) forControlEvents:UIControlEventTouchUpInside];
    [win addSubview:icon];
    self.iconBtn = icon;

    // ---- 展开态：白色圆角精致面板 ----
    UIView *panel = [[UIView alloc] init];
    panel.backgroundColor = [UIColor whiteColor];
    panel.layer.cornerRadius = 20;
    panel.layer.shadowColor = [UIColor blackColor].CGColor;
    panel.layer.shadowOpacity = 0.28;
    panel.layer.shadowRadius = 16;
    panel.layer.shadowOffset = CGSizeMake(0, 6);
    panel.hidden = YES;
    [win addSubview:panel];
    self.panel = panel;

    // 左上角标题
    UILabel *title = [[UILabel alloc] init];
    title.tag = 100;
    title.text = @"自动上下播";
    title.font = [UIFont boldSystemFontOfSize:14];
    title.textColor = [UIColor colorWithRed:0.35 green:0.38 blue:0.44 alpha:1];
    [panel addSubview:title];

    // 右上角 X 关闭
    UIButton *xbtn = [UIButton buttonWithType:UIButtonTypeCustom];
    xbtn.tag = 101;
    xbtn.backgroundColor = [UIColor colorWithRed:1 green:0.38 blue:0.36 alpha:0.14];
    xbtn.layer.cornerRadius = 15;
    [xbtn setTitle:@"×" forState:UIControlStateNormal];
    [xbtn setTitleColor:[UIColor colorWithRed:0.93 green:0.25 blue:0.25 alpha:1] forState:UIControlStateNormal];
    xbtn.titleLabel.font = [UIFont boldSystemFontOfSize:22];
    [xbtn addTarget:self action:@selector(closePanel) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:xbtn];

    // 状态条（倒计时 / 熔断）
    UILabel *status = [[UILabel alloc] init];
    status.backgroundColor = [UIColor colorWithRed:0.96 green:0.98 blue:0.96 alpha:1];
    status.layer.cornerRadius = 10;
    status.font = [UIFont boldSystemFontOfSize:12];
    status.numberOfLines = 2;   // 两行：下播倒计时 + 重开倒计时
    status.textColor = [UIColor colorWithRed:0.12 green:0.52 blue:0.28 alpha:1];
    status.textAlignment = NSTextAlignmentCenter;
    [panel addSubview:status];
    self.statusLabel = status;

    // 输入区浅灰卡片
    UIView *card = [[UIView alloc] init];
    card.tag = 102;
    card.backgroundColor = [UIColor colorWithRed:0.96 green:0.97 blue:0.98 alpha:1];
    card.layer.cornerRadius = 14;
    [panel addSubview:card];

    // 下播行
    UILabel *l1 = [[UILabel alloc] init];
    l1.tag = 103;
    l1.text = @"分钟后下播";
    l1.font = [UIFont systemFontOfSize:14];
    l1.textColor = [UIColor colorWithRed:0.22 green:0.25 blue:0.30 alpha:1];
    [card addSubview:l1];
    UITextField *f1 = [[UITextField alloc] init];
    f1.tag = 104;
    f1.keyboardType = UIKeyboardTypeDecimalPad;
    f1.textAlignment = NSTextAlignmentCenter;
    f1.font = [UIFont boldSystemFontOfSize:16];
    f1.backgroundColor = [UIColor colorWithRed:0.66 green:0.88 blue:0.68 alpha:1];
    f1.layer.cornerRadius = 10;
    f1.textColor = [UIColor colorWithRed:0.10 green:0.40 blue:0.20 alpha:1];
    f1.placeholder = @"分钟";
    [card addSubview:f1];
    self.closeField = f1;

    // 重开行
    UILabel *l2 = [[UILabel alloc] init];
    l2.tag = 105;
    l2.text = @"分钟后重开";
    l2.font = [UIFont systemFontOfSize:14];
    l2.textColor = [UIColor colorWithRed:0.22 green:0.25 blue:0.30 alpha:1];
    [card addSubview:l2];
    UITextField *f2 = [[UITextField alloc] init];
    f2.tag = 106;
    f2.keyboardType = UIKeyboardTypeDecimalPad;
    f2.textAlignment = NSTextAlignmentCenter;
    f2.font = [UIFont boldSystemFontOfSize:16];
    f2.backgroundColor = [UIColor colorWithRed:0.99 green:0.80 blue:0.48 alpha:1];
    f2.layer.cornerRadius = 10;
    f2.textColor = [UIColor colorWithRed:0.50 green:0.28 blue:0.02 alpha:1];
    f2.placeholder = @"分钟";
    [card addSubview:f2];
    self.reopenField = f2;

    // 键盘「完成」工具条
    UIToolbar *tb = [[UIToolbar alloc] initWithFrame:CGRectMake(0, 0, 0, 40)];
    UIBarButtonItem *flex = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil];
    UIBarButtonItem *done = [[UIBarButtonItem alloc] initWithTitle:@"完成" style:UIBarButtonItemStyleDone target:self action:@selector(dismissKeyboard)];
    tb.items = @[flex, done];
    f1.inputAccessoryView = tb;
    f2.inputAccessoryView = tb;

    // 提示小字
    UILabel *tip = [[UILabel alloc] init];
    tip.tag = 107;
    tip.text = @"重开须晚于下播，可填小数；从现在计时";
    tip.font = [UIFont systemFontOfSize:11];
    tip.textColor = [UIColor colorWithRed:0.55 green:0.58 blue:0.63 alpha:1];
    tip.textAlignment = NSTextAlignmentCenter;
    [card addSubview:tip];

    // 绿色「保存并开始」按钮
    UIButton *save = [UIButton buttonWithType:UIButtonTypeCustom];
    save.backgroundColor = [UIColor colorWithRed:0.62 green:0.86 blue:0.63 alpha:1];
    save.layer.cornerRadius = 12;
    [save setTitle:@"保存并开始" forState:UIControlStateNormal];
    [save setTitleColor:[UIColor colorWithRed:0.10 green:0.40 blue:0.18 alpha:1] forState:UIControlStateNormal];
    save.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    [save addTarget:self action:@selector(saveSettings) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:save];
    self.saveBtn = save;

    // 橙色「重新启用」按钮（熔断时显示）
    UIButton *reenable = [UIButton buttonWithType:UIButtonTypeCustom];
    reenable.backgroundColor = [UIColor colorWithRed:0.97 green:0.65 blue:0.28 alpha:1];
    reenable.layer.cornerRadius = 12;
    [reenable setTitle:@"重新启用" forState:UIControlStateNormal];
    [reenable setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    reenable.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    [reenable addTarget:self action:@selector(reenableAutomation) forControlEvents:UIControlEventTouchUpInside];
    reenable.hidden = YES;
    [panel addSubview:reenable];
    self.reenableBtn = reenable;

    // 执行进度小字
    UILabel *step = [[UILabel alloc] init];
    step.font = [UIFont systemFontOfSize:11];
    step.textColor = [UIColor colorWithRed:0.42 green:0.46 blue:0.52 alpha:1];
    step.textAlignment = NSTextAlignmentCenter;
    step.hidden = YES;
    [panel addSubview:step];
    self.stepLabel = step;

    // 「立即测识别」按钮：点一下当场抓当前屏幕认一次中文，3 秒看结果，不用等定时/真下播
    UIButton *test = [UIButton buttonWithType:UIButtonTypeCustom];
    test.backgroundColor = [UIColor colorWithRed:0.86 green:0.91 blue:0.99 alpha:1];
    test.layer.cornerRadius = 10;
    [test setTitle:@"立即测识别（点一下看认出什么字）" forState:UIControlStateNormal];
    [test setTitleColor:[UIColor colorWithRed:0.16 green:0.36 blue:0.72 alpha:1] forState:UIControlStateNormal];
    test.titleLabel.font = [UIFont boldSystemFontOfSize:12];
    [test addTarget:self action:@selector(testRecognizeNow) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:test];
    self.testBtn = test;

    // 诊断信息：引擎 + 最近一次 OCR 文字 + 最近一次点击，方便真机定位
    UILabel *diag = [[UILabel alloc] init];
    diag.font = [UIFont systemFontOfSize:10];
    diag.numberOfLines = 4;
    diag.textColor = [UIColor colorWithRed:0.35 green:0.38 blue:0.44 alpha:1];
    diag.backgroundColor = [UIColor colorWithRed:0.96 green:0.97 blue:0.99 alpha:1];
    diag.layer.cornerRadius = 6;
    diag.textAlignment = NSTextAlignmentLeft;
    diag.lineBreakMode = NSLineBreakByTruncatingTail;
    [panel addSubview:diag];
    self.diagLabel = diag;
}

- (void)layoutOverlayUI {
    UIWindow *win = [self baseWindow];
    if (!win) return;
    CGFloat w = win.bounds.size.width;
    CGFloat h = win.bounds.size.height;

    // 小圆图标：右侧靠上
    self.iconBtn.frame = CGRectMake(w - 50, h * 0.22, 36, 36);

    // 面板：居中，宽 w-40，高 470（增高容纳「立即测识别」按钮与诊断区）
    CGFloat pw = w - 40;
    CGFloat ph = 470;
    self.panel.frame = CGRectMake(20, (h - ph) * 0.38, pw, ph);

    [self.panel viewWithTag:100].frame = CGRectMake(18, 16, 160, 24);       // 标题
    [self.panel viewWithTag:101].frame = CGRectMake(pw - 48, 12, 32, 32);   // X
    self.statusLabel.frame = CGRectMake(16, 50, pw - 32, 48);   // 两行倒计时

    UIView *card = [self.panel viewWithTag:102];
    card.frame = CGRectMake(16, 108, pw - 32, 140);
    CGFloat fieldW = 108;
    CGFloat fx = pw - 32 - fieldW - 12;
    [card viewWithTag:103].frame = CGRectMake(14, 16, fx - 22, 28);   // 下播标签
    [card viewWithTag:104].frame = CGRectMake(fx, 10, fieldW, 34);    // 下播输入框
    [card viewWithTag:105].frame = CGRectMake(14, 68, fx - 22, 28);   // 重开标签
    [card viewWithTag:106].frame = CGRectMake(fx, 62, fieldW, 34);    // 重开输入框
    [card viewWithTag:107].frame = CGRectMake(10, 110, pw - 52, 22);  // 提示

    self.saveBtn.frame = CGRectMake(16, 256, pw - 32, 44);
    self.reenableBtn.frame = CGRectMake(16, 256, pw - 32, 44);
    self.testBtn.frame = CGRectMake(16, 308, pw - 32, 34);
    self.stepLabel.frame = CGRectMake(16, 348, pw - 32, 20);
    self.diagLabel.frame = CGRectMake(16, 372, pw - 32, 86);
}

- (void)ensureOverlay {
    UIWindow *base = [self baseWindow];
    if (!base) return;

    // 挂载到 TikTok 主窗口：只加两个尺寸刚好的小 view，不建独立窗口、不覆盖全屏。
    // 若主窗口切换（TikTok 重建窗口）或浮层被移除，重新挂载。
    if (!self.iconBtn || self.iconBtn.superview != base) {
        [self.iconBtn removeFromSuperview];
        [self.panel removeFromSuperview];
        [self buildOverlayUIInWindow:base];
        self.hostWindow = base;
        [self layoutOverlayUI];
    }
    // 每次都把小图标和面板提到最前，避免被 TikTok 后续视图盖住
    [base bringSubviewToFront:self.iconBtn];
    [base bringSubviewToFront:self.panel];
}

// 统一用总秒数向下拆分，避免出现「1分59秒」这种 59.9 秒却显示 119 秒的错误
- (NSString *)formatRemain:(NSTimeInterval)remain {
    if (remain < 0) remain = 0;
    long totalSec = (long)floor(remain);
    long h = totalSec / 3600;
    long m = (totalSec % 3600) / 60;
    long s = totalSec % 60;
    if (h > 0) {
        return [NSString stringWithFormat:@"%ld小时%02ld分%02ld秒", h, m, s];
    }
    return [NSString stringWithFormat:@"%02ld:%02ld", m, s];
}

- (NSString *)stateLine {
    if (self.fused) return @"已因违规停止\n不再自动开播";
    NSDate *now = [NSDate date];
    // 状态必须由「真实流程」驱动，绝不能按过了下播时间就报「已下播」（图1 的 bug）
    if (self.chain.count > 0) {
        // 正在执行关播 / 重开链
        NSString *act = self.nextIsClose ? @"正在下播" : @"正在重开";
        NSString *step = self.stepIndex < self.chain.count ? self.chain[self.stepIndex][@"name"] : @"";
        NSString *line1 = [NSString stringWithFormat:@"%@… (%ld/%lu)", act,
            (long)self.stepIndex + 1, (unsigned long)self.chain.count];
        return [NSString stringWithFormat:@"%@\n%@", line1, step];
    }
    NSTimeInterval closeRemain = [[self.cycleStart dateByAddingTimeInterval:[self closeMin] * 60.0] timeIntervalSinceDate:now];
    NSTimeInterval reopenRemain = [[self.cycleStart dateByAddingTimeInterval:[self reopenMin] * 60.0] timeIntervalSinceDate:now];
    if (self.nextIsClose) {
        // 还没下播：下播倒计时 + 重开倒计时（都从 T0 算）
        NSString *line1 = closeRemain > 0
            ? [NSString stringWithFormat:@"下播倒计时 %@", [self formatRemain:closeRemain]]
            : @"准备下播…";
        NSString *line2 = [NSString stringWithFormat:@"重开倒计时 %@", [self formatRemain:reopenRemain]];
        return [NSString stringWithFormat:@"%@\n%@", line1, line2];
    }
    // 已确认关播流程完成，等待重开
    NSString *line2 = reopenRemain > 0
        ? [NSString stringWithFormat:@"重开倒计时 %@", [self formatRemain:reopenRemain]]
        : @"即将重开";
    return [NSString stringWithFormat:@"已下播，等待重开\n%@", line2];
}

- (void)refreshPanelInfo {
    self.statusLabel.text = [self stateLine];
    if (self.fused) {
        self.statusLabel.textColor = [UIColor colorWithRed:0.85 green:0.20 blue:0.20 alpha:1];
        self.statusLabel.backgroundColor = [UIColor colorWithRed:1 green:0.94 blue:0.94 alpha:1];
        self.saveBtn.hidden = YES;
        self.reenableBtn.hidden = NO;
    } else {
        self.statusLabel.textColor = [UIColor colorWithRed:0.12 green:0.52 blue:0.28 alpha:1];
        self.statusLabel.backgroundColor = [UIColor colorWithRed:0.96 green:0.98 blue:0.96 alpha:1];
        self.saveBtn.hidden = NO;
        self.reenableBtn.hidden = YES;
    }
    if (self.chain.count && self.stepIndex < self.chain.count) {
        self.stepLabel.text = [NSString stringWithFormat:@"执行中：%@(%ld/%lu)",
            self.chain[self.stepIndex][@"name"], (long)self.stepIndex + 1,
            (unsigned long)self.chain.count];
        self.stepLabel.hidden = NO;
    } else {
        self.stepLabel.hidden = YES;
    }
    // 诊断行：把「最近识别」和「最近点击」显示出来，真机截图即可定位问题
    NSString *ocr = self.lastOcrText.length > 140
        ? [self.lastOcrText substringToIndex:140] : (self.lastOcrText ?: @"(尚未识别)");
    NSString *tap = self.lastTapInfo ?: @"(尚未点击)";
    self.diagLabel.text = [NSString stringWithFormat:@"引擎:中文优先\n识别:%@\n点击:%@", ocr, tap];
    self.diagLabel.hidden = NO;
}

- (void)updateOverlayWithText:(NSString *)ocrText {
    (void)ocrText;   // 不显示识别原文，避免遮挡与自识别
    dispatch_async(dispatch_get_main_queue(), ^{
        [self ensureOverlay];
        [self refreshPanelInfo];
    });
}

#pragma mark - 小图标 / 面板交互

- (void)togglePanel {
    [self ensureOverlay];
    BOOL willOpen = self.panel.hidden;
    self.panel.hidden = !willOpen;
    self.iconBtn.hidden = willOpen;
    if (willOpen) {
        self.closeField.text = [NSString stringWithFormat:@"%g", [self closeMin]];
        self.reopenField.text = [NSString stringWithFormat:@"%g", [self reopenMin]];
        [self refreshPanelInfo];
    } else {
        [self dismissKeyboard];
    }
}

- (void)closePanel {
    self.panel.hidden = YES;
    self.iconBtn.hidden = NO;
    [self dismissKeyboard];
}

// 用户点「立即测识别」：当场抓当前屏幕 OCR 一次，把认出的中文写进诊断行
- (void)testRecognizeNow {
    [self dismissKeyboard];
    // 面板保持打开，captureScreenOnMain 抓屏时会自动隐藏浮层，抓的是面板背后的真实界面；
    // 识别完直接刷新诊断行，用户当场就能看到认出的中文，不用反复点小图标。
    self.lastOcrText = @"(正在识别当前屏幕…)";
    [self refreshPanelInfo];
    UIImage *img = [self captureScreenOnMain];
    if (!img) {
        self.lastOcrText = @"(抓屏失败)";
        [self refreshPanelInfo];
        return;
    }
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [weakSelf ocrImage:img centerOnly:NO completion:^(NSArray<NSDictionary *> *items) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NSMutableArray *texts = [NSMutableArray array];
                for (NSDictionary *i in items) [texts addObject:i[@"text"]];
                NSString *joined = texts.count ? [texts componentsJoinedByString:@" | "] : @"(没认出任何文字)";
                weakSelf.lastOcrText = joined;
                SNWriteLog([@"【手动测识别】" stringByAppendingString:joined]);
                [weakSelf refreshPanelInfo];
            });
        }];
    });
}

- (void)saveSettings {
    double c = [self.closeField.text doubleValue];
    double r = [self.reopenField.text doubleValue];
    if (c <= 0 || r <= c) {
        self.statusLabel.text = @"无效：重开须大于下播，且都大于 0";
        self.statusLabel.textColor = [UIColor colorWithRed:0.85 green:0.20 blue:0.20 alpha:1];
        SNWriteLog(@"时间无效：需满足 重开 > 下播 > 0（分钟）");
        return;
    }
    [NSUserDefaults.standardUserDefaults setDouble:c forKey:kSNCloseKey];
    [NSUserDefaults.standardUserDefaults setDouble:r forKey:kSNReopenKey];
    [NSUserDefaults.standardUserDefaults synchronize];
    self.chain = nil;
    self.fuseAfterClose = NO;
    self.cycleStart = [NSDate date];
    self.nextFireDate = [self.cycleStart dateByAddingTimeInterval:c * 60.0];
    self.nextIsClose = YES;
    [self dismissKeyboard];
    [self refreshPanelInfo];
    SNWriteLog([NSString stringWithFormat:@"用户设定：%.0f 分钟后下播 / %.0f 分钟后重开，从现在计时", c, r]);
}

- (void)reenableAutomation {
    self.fused = NO;
    [NSUserDefaults.standardUserDefaults setBool:NO forKey:kSNFusedKey];
    [NSUserDefaults.standardUserDefaults synchronize];
    self.fuseAfterClose = NO;
    self.chain = nil;
    self.cycleStart = [NSDate date];
    self.nextFireDate = [self.cycleStart dateByAddingTimeInterval:[self closeMin] * 60.0];
    self.nextIsClose = YES;
    self.lastViolationScan = [NSDate date];
    [self refreshPanelInfo];
    SNWriteLog(@"用户重新启用自动化，重新从现在计时");
}

#pragma mark - 阶段链定义

- (NSArray<NSDictionary *> *)closeChain {
    // 关播：电源 → 确认结束 → 关总结页 → 回主页点+
    // 所有文字条件都用「中/英/泰」三语，无论 TikTok 显示哪种语言都能认
    // 只放「按钮专属词」，绝不能放「结束直播/结束」这种会出现在弹窗标题里的词，
    // 否则会点到「结束直播？分享你的直播…」这行标题上，而不是「立即结束」按钮。
    NSArray *endNow = SNWords(@[@"จบตอนนี้"], @[@"立即结束", @"现在结束", @"马上结束"], @[@"End now"]);
    NSArray *endDlg = SNWords(@[@"จบ LIVE หรือไม่"], @[@"结束直播", @"确定要结束"], @[@"End LIVE"]);
    NSArray *summary = SNWords(@[@"เยี่ยมมาก"], @[@"直播总结", @"太棒了", @"完成", @"数据"], @[@"LIVE summary", @"Great", @"Summary"]);
    return @[
        @{ @"name": @"点右上电源", @"tapPoint": [NSValue valueWithCGPoint:kSNPointPower],
           @"avoid": endDlg },
        // 主路径：OCR 识别结束按钮文字点命中框中心（弹窗挪动也能自适应）；
        // 认不出时才用实测坐标兜底，绝不放弃识别
        @{ @"name": @"确认结束直播",
           @"tapKeyword": endNow,
           @"fallbackPoint": [NSValue valueWithCGPoint:kSNPointEndNow] },
        @{ @"name": @"关闭总结页", @"wait": summary, @"tapPoint": [NSValue valueWithCGPoint:kSNPointCloseX] },
        @{ @"name": @"回主页点+", @"avoid": SNWords(nil, @[@"结束直播", @"现在结束"], @[@"End now"]),
           @"tapPoint": [NSValue valueWithCGPoint:kSNPointPlus] }
    ];
}

- (NSArray<NSDictionary *> *)openChain {
    // 重开：LIVE → 添加产品入口(ร้านค้า/ธุรกิจ / 购物 / Business) → ... → เริ่ม LIVE / 开始直播
    NSArray *liveTab = @[@"LIVE"];
    NSArray *shopBtn = SNWords(@[@"ร้านค้า"], @[@"购物", @"商店"], @[@"Shopping"]);
    NSArray *bizBtn = SNWords(@[@"ธุรกิจ"], @[@"商家", @"商业"], @[@"Business"]);
    NSArray *addProduct = SNWords(@[@"เพิ่มสินค้า"], @[@"添加商品", @"添加产品", @"选品"], @[@"Add product", @"Add items"]);
    NSArray *selectForLive = SNWords(@[@"เลือกสินค้าสำหรับ LIVE"], @[@"选择商品", @"为直播选品"], @[@"Select products"]);
    NSArray *productSet = SNWords(@[@"ชุดสินค้าสำหรับ LIVE"], @[@"商品集", @"商品组"], @[@"Product set"]);
    NSArray *productSetRow = SNWords(@[@"ชุดสินค้า LIVE", @"เพิ่มทั้งหมด"], @[@"商品集", @"全部添加"], @[@"Add all"]);
    NSArray *addAll = SNWords(@[@"เพิ่มทั้งหมด"], @[@"添加全部", @"全部添加", @"添加所有"], @[@"Add all"]);
    NSArray *startLive = SNWords(@[@"เริ่ม LIVE"], @[@"开始直播", @"开启直播", @"开播"], @[@"Go LIVE", @"Start LIVE"]);
    return @[
        @{ @"name": @"点底部LIVE", @"wait": liveTab, @"tapKeyword": liveTab,
           @"minY": @0.85 },
        @{ @"name": @"添加产品入口",
           @"choices": @[
               @{ @"keyword": shopBtn, @"tapKeyword": shopBtn, @"goto": @3 },
               @{ @"keyword": bizBtn, @"tapKeyword": bizBtn, @"goto": @2 }
           ] },
        @{ @"name": @"点TikTok Shop", @"wait": @[@"TikTok Shop"], @"tapKeyword": @[@"TikTok Shop"] },
        @{ @"name": @"点添加商品", @"wait": selectForLive,
           @"tapKeyword": addProduct, @"minY": @0.80 },
        @{ @"name": @"选商品集行", @"wait": productSet,
           @"tapKeyword": productSet, @"tapX": @0.10 },
        @{ @"name": @"商品集选红点", @"wait": productSetRow,
           @"tapPoint": [NSValue valueWithCGPoint:kSNPointDot] },
        @{ @"name": @"点添加全部", @"wait": addAll,
           @"tapKeyword": addAll, @"minY": @0.80 },
        @{ @"name": @"返回第1次", @"tapPoint": [NSValue valueWithCGPoint:kSNPointBack] },
        @{ @"name": @"返回第2次", @"tapPoint": [NSValue valueWithCGPoint:kSNPointBack] },
        @{ @"name": @"点白框外空白", @"tapPoint": [NSValue valueWithCGPoint:kSNPointOutside] },
        @{ @"name": @"点开始直播", @"wait": startLive,
           @"tapKeyword": startLive, @"minY": @0.70 }
    ];
}

#pragma mark - 截屏 + OCR

// 必须在主线程调用（UIKit 绘图）
- (UIImage *)captureScreenOnMain {
    UIWindow *window = [self baseWindow];
    if (!window) return nil;
    BOOL iconWas = self.iconBtn.hidden;
    BOOL panelWas = self.panel.hidden;
    CGFloat iconAlpha = self.iconBtn.alpha;
    CGFloat panelAlpha = self.panel.alpha;
    // 抓屏时彻底隐藏小图标/面板，避免把自己的「1 / 1.5 / 4/11」抓进去自识别。
    // 关键：afterScreenUpdates:YES 才会强制提交 hidden/alpha 变化；
    // 之前用 NO 导致隐藏没生效，面板文字混进 OCR 变成乱码。
    self.iconBtn.hidden = YES;
    self.panel.hidden = YES;
    self.iconBtn.alpha = 0;
    self.panel.alpha = 0;
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.opaque = NO;
    fmt.scale = 2.0;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithBounds:window.bounds format:fmt];
    UIImage *img = [renderer imageWithActions:^(UIGraphicsImageRendererContext * _Nonnull ctx) {
        [window drawViewHierarchyInRect:window.bounds afterScreenUpdates:YES];
    }];
    self.iconBtn.hidden = iconWas;
    self.panel.hidden = panelWas;
    self.iconBtn.alpha = iconAlpha;
    self.panel.alpha = panelAlpha;
    return img;
}

- (void)ocrImage:(UIImage *)image
     centerOnly:(BOOL)centerOnly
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
    // 真机诊断图实证：en-US 排第一 → 用英文模型认中文 → 全变 EIE/IRRU/SEH 乱码。
    // Apple 规定：中文只能与英文搭配，且 Accurate 模式下**第一种语言决定识别模型**。
    // 所以 zh-Hans 必须排第一，用中文模型认中文，英文 LIVE/TikTok Shop 依然能认。
    // 另外：Vision 不支持泰文 th-TH，混进去会让整个请求报错 results 为空，绝不能加。
    // 注意：刻意不用 @available / supportedRecognitionLanguagesAndReturnError:，
    // 因为云端 Linux 交叉工具链不链接 ___isOSVersionAtLeast，会报 undefined symbol。
    req.recognitionLanguages = @[@"zh-Hans", @"en-US"];
    req.usesLanguageCorrection = YES;
    // 违规检测只看中间弹窗区（归一化，原点左下）；执行链时全屏识别按钮
    if (centerOnly) {
        req.regionOfInterest = CGRectMake(0.08, 0.22, 0.84, 0.56);
    }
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

// 找命中某个关键词（或任意候选词数组）的框，返回点击点（tapX: 0=左边缘, 0.5=中心, 1=右边缘）
- (BOOL)items:(NSArray<NSDictionary *> *)items
   hitKeyword:(id)keyword
         size:(CGSize)size
         tapX:(CGFloat)tapX
       minY:(CGFloat)minY
       point:(CGPoint *)outPoint {
    NSArray<NSString *> *kws = [keyword isKindOfClass:[NSArray class]]
        ? keyword : @[keyword];
    // 命中多条时优先选「文字最短」的框：按钮一般 2~4 字，弹窗标题是一长句，
    // 这样就算标题里恰好含有相同词，也不会错点到标题上。
    NSDictionary *best = nil;
    NSUInteger bestLen = NSUIntegerMax;
    for (NSDictionary *item in items) {
        NSString *t = item[@"text"];
        BOOL matched = NO;
        for (NSString *kw in kws) {
            if ([t containsString:kw]) { matched = YES; break; }
        }
        if (!matched) continue;
        CGRect norm = [item[@"box"] CGRectValue];
        CGFloat cy = (1.0f - norm.origin.y - norm.size.height * 0.5) * size.height;
        if (minY > 0 && cy / size.height < minY) continue;
        if (t.length < bestLen) { bestLen = t.length; best = item; }
    }
    if (!best) return NO;
    CGRect norm = [best[@"box"] CGRectValue];
    CGFloat x = norm.origin.x * size.width;
    CGFloat y = (1.0f - norm.origin.y - norm.size.height) * size.height;
    CGFloat w = norm.size.width * size.width;
    CGFloat h = norm.size.height * size.height;
    *outPoint = CGPointMake(x + w * tapX, y + h * 0.5);
    return YES;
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
    if (self.scanning) return;   // 上一轮没跑完，直接跳过，绝不堆积
    // 每次心跳只刷新浮条倒计时（纯 UI，不抓屏不 OCR，几乎零开销）
    [self updateOverlayWithText:nil];
    if (self.fused) return;

    BOOL chainActive = self.chain.count > 0;   // 正在执行关播/重开/违规下播链
    BOOL dueViolation = !self.lastViolationScan ||
        [[NSDate date] timeIntervalSinceDate:self.lastViolationScan] >= kSNViolationGap;
    BOOL dueFire = [[NSDate date] timeIntervalSinceDate:self.nextFireDate] >= 0;

    // 平时：没到违规检测时间、也没到开关播时间 → 完全不 OCR，不占资源
    if (!chainActive && !dueViolation && !dueFire) return;

    // 只有「空闲 + 违规检测到期 + 没到开关播时间」才只扫中间弹窗区；执行链时全屏识别按钮
    BOOL centerOnly = (!chainActive && !dueFire && dueViolation);
    if (centerOnly) self.lastViolationScan = [NSDate date];

    self.scanning = YES;
    @autoreleasepool {
        // 主线程只做抓屏（快），OCR 放到后台，避免卡住 TikTok 主线程
        UIImage *img = [self captureScreenOnMain];
        if (!img) { self.scanning = NO; return; }
        CGSize imgSize = img.size;
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
            @autoreleasepool {
                [weakSelf ocrImage:img centerOnly:centerOnly completion:^(NSArray<NSDictionary *> *items) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        // 过滤掉浮层自身可能出现的中文词，双保险，防止自识别
                        NSArray *overlayWords = @[@"[SN]", @"点这里", @"自动关播", @"倒计时",
                                                  @"重新启用", @"执行中", @"已因违规", @"设置自动"];
                        NSMutableArray *clean = [NSMutableArray array];
                        for (NSDictionary *i in items) {
                            NSString *t = i[@"text"];
                            BOOL isSelf = NO;
                            for (NSString *w in overlayWords) {
                                if ([t containsString:w]) { isSelf = YES; break; }
                            }
                            if (!isSelf) [clean addObject:i];
                        }
                        NSMutableArray *texts = [NSMutableArray array];
                        for (NSDictionary *i in clean) [texts addObject:i[@"text"]];
                        NSString *joined = texts.count ? [texts componentsJoinedByString:@" | "] : @"(无文字)";
                        weakSelf.lastOcrText = joined;
                        SNWriteLog([@"识别: " stringByAppendingString:joined]);
                        [weakSelf handleItems:clean text:joined size:imgSize];
                        [weakSelf updateOverlayWithText:joined];
                        weakSelf.scanning = NO;
                    });
                }];
            }
        });
    }
}

- (void)handleItems:(NSArray<NSDictionary *> *)items text:(NSString *)joined size:(CGSize)size {
    if (self.fused) return;   // 熔断后什么都不做

    // 1) 违规检测（最高优先级）：15 分钟低频 + 只扫中间弹窗区，命中即立即处理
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
        self.nextFireDate = [self.cycleStart dateByAddingTimeInterval:[self reopenMin] * 60.0];
    } else {
        // 重开完成 → 新的一轮，T0 = 现在
        self.cycleStart = [NSDate date];
        self.nextIsClose = YES;
        self.nextFireDate = [self.cycleStart dateByAddingTimeInterval:[self closeMin] * 60.0];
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
            id ck = ch[@"keyword"];
            BOOL kwHit = [ck isKindOfClass:[NSArray class]]
                ? [self text:joined containsAny:ck]
                : [joined containsString:ck];
            if (kwHit) {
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

    // 点关键词命中框；认不出但有兜底坐标时直接点兜底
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
        NSValue *fb = step[@"fallbackPoint"];
        if (fb) {
            CGPoint norm = [fb CGPointValue];
            CGPoint fp = CGPointMake(norm.x * size.width, norm.y * size.height);
            SNWriteLog([NSString stringWithFormat:@"步骤「%@」→ OCR 未命中「%@」，用兜底坐标(%.0f,%.0f)", step[@"name"], kw, fp.x, fp.y]);
            [self tapAtPoint:fp]; [self markTap];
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
    UIWindow *win = [self baseWindow];   // 明确排除悬浮窗口，避免误点到浮层
    if (!win) return;
    UIView *hit = [win hitTest:point withEvent:nil];
    CGSize ws = win.bounds.size;
    self.lastTapInfo = [NSString stringWithFormat:@"(%.2f,%.2f)→%@",
        ws.width > 0 ? point.x / ws.width : 0, ws.height > 0 ? point.y / ws.height : 0,
        hit ? NSStringFromClass(hit.class) : @"空"];
    if (!hit) {
        SNWriteLog(@"点击位置没有可响应视图");
        return;
    }

    // 1) 标准 UIControl：直接发 TouchUpInside
    UIView *v = hit;
    while (v) {
        if ([v isKindOfClass:[UIControl class]]) {
            UIControl *c = (UIControl *)v;
            [c sendActionsForControlEvents:UIControlEventTouchUpInside];
            SNWriteLog([NSString stringWithFormat:@"UIControl 点击: %@", NSStringFromClass(c.class)]);
            return;
        }
        v = v.superview;
    }

    // 2) 自定义 view（如 TikTok 弹窗按钮，靠手势识别器）：
    //    直接调 touchesBegan/Ended 不会触发 UIGestureRecognizer，
    //    必须经 UIApplication sendEvent: 走系统完整分发，才能触发手势识别。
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
        [event setValue:win forKey:@"_window"];
        [[UIApplication sharedApplication] sendEvent:event];   // Began：交给系统分发并挂上手势识别器
        [touch setValue:@(UITouchPhaseEnded) forKey:@"_phase"];
        [touch setValue:[NSDate date] forKey:@"_timestamp"];
        [[UIApplication sharedApplication] sendEvent:event];   // Ended：触发 tap 手势识别
        SNWriteLog([NSString stringWithFormat:@"sendEvent 点击(含手势): %@", NSStringFromClass(hit.class)]);
        return;
    } @catch (NSException *ex) {
        SNWriteLog([NSString stringWithFormat:@"sendEvent 失败: %@", ex.reason]);
    }

    // 3) 兜底：直接 touchesBegan/Ended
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
        SNWriteLog([NSString stringWithFormat:@"合成触摸兜底点击: %@", NSStringFromClass(hit.class)]);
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
