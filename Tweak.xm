#import <UIKit/UIKit.h>
#import <Vision/Vision.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <mach-o/dyld.h>
#import <mach/mach_time.h>
#import <dlfcn.h>
#import <stdlib.h>

// 统计进程内加载了几份 simnote dylib（重复注入会导致多个旧版引擎同时抢着点，改新版不生效）
static NSInteger SNSimnoteDylibCount(void) {
    NSInteger cnt = 0;
    uint32_t n = _dyld_image_count();
    for (uint32_t i = 0; i < n; i++) {
        const char *nm = _dyld_get_image_name(i);
        if (nm && strstr(nm, "simnote")) cnt++;
    }
    return cnt;
}

// 标记程序自己合成的 UITouch（触摸透视模式下跳过，只记录用户真实手指的触摸）
static char kSNSyntheticKey = 0;

// ============================================================
//  v1223 底层真实触摸注入（IOHIDEvent → 让 iOS 系统自己生成真实 UITouch）
//
//  背景：v1222 及以前的合成 UITouch 在 UIKit 层能被识别器看到（state=3），
//  但到不了 TikTok Lynx 自研引擎 C++ 元素命中/点击派发层（圆圈/全部添加都不吃）。
//  根本区别：现在是构造系统级 IOHIDEvent（digitizer），经
//  BKSHIDEventSetDigitizerInfo + -[UIApplication _enqueueHIDEvent:] 交给系统，
//  由 iOS 自己转换成完整合法的 UITouch（带 _hidEvent / senderID / path 等私有字段），
//  再走完整响应链，Lynx 底层拿到的就是"真手指"级别的触摸。
//  所有私有符号用 dlsym 动态获取：零头文件依赖、不链接私有符号、零编译风险。
//  参考：TouchSimulator-iOS14、Lessica/UIKit Touch Synthesis（真机验证实现）。
// ============================================================
typedef struct __IOHIDEvent * SNHIDEventRef;

// IOHIDFloat 在 ARM64(LP64) 为 double == CGFloat；Boolean 为 1 字节(unsigned char)
typedef SNHIDEventRef (*SNHIDCreateDigitizerEventFn)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t,
                                                    uint32_t, uint32_t, CGFloat, CGFloat, CGFloat,
                                                    CGFloat, CGFloat, unsigned char, unsigned char, uint32_t);
typedef SNHIDEventRef (*SNHIDCreateDigitizerFingerEventFn)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t,
                                                          CGFloat, CGFloat, CGFloat, CGFloat, CGFloat,
                                                          unsigned char, unsigned char, uint32_t);
typedef void (*SNHIDAppendEventFn)(SNHIDEventRef, SNHIDEventRef);
typedef void (*SNHIDSetIntegerValueFn)(SNHIDEventRef, uint32_t, int);
typedef void (*SNHIDSetFloatValueFn)(SNHIDEventRef, uint32_t, CGFloat);
typedef void (*SNBKSHIDEventSetDigitizerInfoFn)(SNHIDEventRef, uint32_t, unsigned char, unsigned char,
                                                CFStringRef, CFTimeInterval, float);

#define SN_HID_MASK_RANGE    (1u << 0)
#define SN_HID_MASK_TOUCH    (1u << 1)
#define SN_HID_MASK_POSITION (1u << 2)
#define SN_HID_MASK_CANCEL   (1u << 7)

#define SN_HID_FIELD_X                      0xB0000u
#define SN_HID_FIELD_Y                      0xB0001u
#define SN_HID_FIELD_MAJOR_RADIUS           0xB0014u
#define SN_HID_FIELD_MINOR_RADIUS           0xB0015u
#define SN_HID_FIELD_IS_DISPLAY_INTEGRATED  0xB0019u

static SNHIDCreateDigitizerEventFn       snHIDCreateDigitizerEvent = NULL;
static SNHIDCreateDigitizerFingerEventFn snHIDCreateDigitizerFingerEvent = NULL;
static SNHIDAppendEventFn                snHIDAppendEvent = NULL;
static SNHIDSetIntegerValueFn            snHIDSetIntegerValue = NULL;
static SNHIDSetFloatValueFn              snHIDSetFloatValue = NULL;
static SNBKSHIDEventSetDigitizerInfoFn   snBKSHIDEventSetDigitizerInfo = NULL;
static BOOL snHIDSymbolReady = NO;
static SEL snHIDEnqueueSel = NULL;
static uint32_t snHIDCallbackID = 0;
static NSInteger snHIDTapCount = 0;

static void SNWriteLog(NSString *line);  // 前向声明，供启动期 HID 符号自检/常亮保活打诊断

// v1241：常亮保活（主保险）—— 持有 IOKit 显示唤醒断言 + 禁止自动休眠，
// 让 TikTok 在前台自动运行期间屏幕始终点亮、系统不自动锁屏。
// 用 IOPMAssertionCreateWithName（公开 API，非私有符号，无需特殊 entitlement），
// dlsym 动态取，零链接依赖、零编译风险。
typedef int (*SNIOPMAssertionCreateWithNameFn)(CFStringRef, unsigned int, CFStringRef, unsigned int *);
static SNIOPMAssertionCreateWithNameFn snIOPMCreateAssertion = NULL;
static unsigned int snKeepAwakeAssertionID = 0;
static BOOL snKeepAwakeLogged = NO;

static void SNKeepScreenAwake(void) {
    @try {
        UIApplication *app = [UIApplication sharedApplication];
        if (app && !app.idleTimerDisabled) app.idleTimerDisabled = YES;
        if (!snIOPMCreateAssertion) {
            void *io = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
            if (io) snIOPMCreateAssertion = (SNIOPMAssertionCreateWithNameFn)dlsym(io, "IOPMAssertionCreateWithName");
            if (!snIOPMCreateAssertion) snIOPMCreateAssertion = (SNIOPMAssertionCreateWithNameFn)dlsym(RTLD_DEFAULT, "IOPMAssertionCreateWithName");
        }
        if (snIOPMCreateAssertion && snKeepAwakeAssertionID == 0) {
            // kIOPMAssertionTypePreventUserIdleDisplaySleep / kIOPMAssertionLevelOn(255)
            int r = snIOPMCreateAssertion(CFSTR("PreventUserIdleDisplaySleep"), 255,
                                          CFSTR("SNAutomationKeepAwake"), &snKeepAwakeAssertionID);
            if (!snKeepAwakeLogged) {
                snKeepAwakeLogged = YES;
                SNWriteLog([NSString stringWithFormat:@"【v1241 常亮保活】显示唤醒断言 %@（r=%d），自动运行期间不自动锁屏",
                            snKeepAwakeAssertionID ? @"已持有" : @"未取到", r]);
            }
        }
    } @catch (NSException *e) {}
}

// 多路径取符号：优先全局符号表 RTLD_DEFAULT（这些 C 符号常已被系统库加载），
// 找不到再退回 dlopen 指定 framework 的句柄，避免单一路径失败导致整条通道作废。
static void *SNSymbolLookup(void *rtld, void *handle, const char *name) {
    void *p = dlsym(rtld, name);
    if (!p && handle) p = dlsym(handle, name);
    return p;
}

static BOOL SNInitHIDSymbols(void) {
    if (snHIDSymbolReady) return YES;
    void *io = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
    void *bb = dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices", RTLD_NOW);
    snHIDCreateDigitizerEvent       = (SNHIDCreateDigitizerEventFn)SNSymbolLookup(RTLD_DEFAULT, io, "IOHIDEventCreateDigitizerEvent");
    snHIDCreateDigitizerFingerEvent = (SNHIDCreateDigitizerFingerEventFn)SNSymbolLookup(RTLD_DEFAULT, io, "IOHIDEventCreateDigitizerFingerEvent");
    snHIDAppendEvent                = (SNHIDAppendEventFn)SNSymbolLookup(RTLD_DEFAULT, io, "IOHIDEventAppendEvent");
    snHIDSetIntegerValue            = (SNHIDSetIntegerValueFn)SNSymbolLookup(RTLD_DEFAULT, io, "IOHIDEventSetIntegerValue");
    snHIDSetFloatValue              = (SNHIDSetFloatValueFn)SNSymbolLookup(RTLD_DEFAULT, io, "IOHIDEventSetFloatValue");
    snBKSHIDEventSetDigitizerInfo   = (SNBKSHIDEventSetDigitizerInfoFn)SNSymbolLookup(RTLD_DEFAULT, bb, "BKSHIDEventSetDigitizerInfo");
    // v1224 修复 v1223 致命 bug：_enqueueHIDEvent:/_sendHIDEvent: 是 UIApplication 的
    // 实例方法，必须向 sharedApplication 实例查 respondsToSelector；向类对象查询恒为 NO！
    UIApplication *app = [UIApplication sharedApplication];
    SEL enq = NSSelectorFromString(@"_enqueueHIDEvent:");
    if (![app respondsToSelector:enq]) enq = NSSelectorFromString(@"_sendHIDEvent:");
    if (![app respondsToSelector:enq]) enq = NULL;
    snHIDEnqueueSel = enq;
    // 核心必需项：5 个 IOKit digitizer 函数 + UIApplication 实例入队方法。
    // BKSHIDEventSetDigitizerInfo 作为可选增强（取不到也照常 enqueue，只是少了 contextID 配置）。
    snHIDSymbolReady = snHIDCreateDigitizerEvent && snHIDCreateDigitizerFingerEvent &&
                       snHIDAppendEvent && snHIDSetIntegerValue && snHIDSetFloatValue &&
                       snHIDEnqueueSel != NULL;
    SNWriteLog([NSString stringWithFormat:@"【HID符号自检】io=%@ bb=%@ create=%@ finger=%@ append=%@ setInt=%@ setFloat=%@ bks=%@ enq=%@ → %@",
        io ? @"OK" : @"NULL", bb ? @"OK" : @"NULL",
        snHIDCreateDigitizerEvent ? @"OK" : @"NULL",
        snHIDCreateDigitizerFingerEvent ? @"OK" : @"NULL",
        snHIDAppendEvent ? @"OK" : @"NULL",
        snHIDSetIntegerValue ? @"OK" : @"NULL",
        snHIDSetFloatValue ? @"OK" : @"NULL",
        snBKSHIDEventSetDigitizerInfo ? @"OK" : @"NULL",
        enq ? NSStringFromSelector(enq) : @"NULL",
        snHIDSymbolReady ? @"就绪" : @"不可用"]);
    return snHIDSymbolReady;
}

// 构造一帧 digitizer 事件：isDown=YES 按下(Began)，NO 抬起(Ended)
static SNHIDEventRef SNCreateHIDDigitizerEvent(CGPoint pt, BOOL isDown) {
    uint64_t ts = mach_absolute_time();
    uint32_t parentMask = SN_HID_MASK_TOUCH;
    uint32_t fingerMask = SN_HID_MASK_TOUCH | SN_HID_MASK_RANGE;
    unsigned char isRange = isDown ? 1 : 0;
    unsigned char isTouch = isDown ? 1 : 0;
    // parent: transducer=finger(2), index=0, identity=0, buttonMask=0
    SNHIDEventRef parent = snHIDCreateDigitizerEvent(
        kCFAllocatorDefault, ts, 2, 0, 0, parentMask, 0,
        0, 0, 0, 0, 0, 0, isTouch, 0);
    if (!parent) return NULL;
    snHIDSetIntegerValue(parent, SN_HID_FIELD_IS_DISPLAY_INTEGRATED, 1);
    // child finger: identifier 每帧递增（避免被当成同一根手指的重复事件），fingerIndex=2
    uint32_t cid = ++snHIDCallbackID;
    SNHIDEventRef child = snHIDCreateDigitizerFingerEvent(
        kCFAllocatorDefault, ts, cid, 2, fingerMask,
        pt.x, pt.y, 0, 0, 0, isRange, isTouch, 0);
    if (!child) { CFRelease(parent); return NULL; }
    snHIDSetFloatValue(child, SN_HID_FIELD_MAJOR_RADIUS, 0.04f);
    snHIDSetFloatValue(child, SN_HID_FIELD_MINOR_RADIUS, 0.04f);
    snHIDAppendEvent(parent, child);
    CFRelease(child);
    return parent;
}

static BOOL SNPostHIDDigitizerEvent(SNHIDEventRef ev, UIWindow *win) {
    if (!ev || !win) return NO;
    uint32_t ctx = 0;
    @try {
        id cid = [win valueForKey:@"_contextId"];
        if ([cid respondsToSelector:@selector(unsignedIntValue)]) ctx = (uint32_t)[cid unsignedIntValue];
    } @catch (NSException *e) {}
    if (snBKSHIDEventSetDigitizerInfo) snBKSHIDEventSetDigitizerInfo(ev, ctx, 0, 0, NULL, 0, 0);
    if (!snHIDEnqueueSel) return NO;
    ((void (*)(id, SEL, void *))objc_msgSend)([UIApplication sharedApplication], snHIDEnqueueSel, (void *)ev);
    return YES;
}

// ============================================================
//  v1236 滑块验证码：拟人 HID 滑动 + 纯本地缺口识别
//  算法移植自「TK滑块助手 V1.6.6」的 js/sw.js（贝塞尔曲线 + 正弦速度
//  + 手指微颤 + 惯性过头回正），缺口识别改为纯本地像素分析，不联网、不需卡密。
// ============================================================

// 滑动专用的固定手指 ID 帧：整段拖动 fingerID 恒定，让 iOS 识别为同一根手指连续移动。
// 与 SNCreateHIDDigitizerEvent 的区别：不每帧递增 cid（否则会被当成多指/独立点击）。
static SNHIDEventRef SNCreateHIDSliderEvent(CGPoint pt, BOOL isTouch, uint32_t fingerID) {
    uint64_t ts = mach_absolute_time();
    uint32_t parentMask = SN_HID_MASK_TOUCH;
    uint32_t fingerMask = SN_HID_MASK_TOUCH | SN_HID_MASK_RANGE;
    unsigned char isRange = isTouch ? 1 : 0;
    SNHIDEventRef parent = snHIDCreateDigitizerEvent(
        kCFAllocatorDefault, ts, 2, 0, 0, parentMask, 0,
        0, 0, 0, 0, 0, 0, isTouch ? 1 : 0, 0);
    if (!parent) return NULL;
    snHIDSetIntegerValue(parent, SN_HID_FIELD_IS_DISPLAY_INTEGRATED, 1);
    SNHIDEventRef child = snHIDCreateDigitizerFingerEvent(
        kCFAllocatorDefault, ts, fingerID, 2, fingerMask,
        pt.x, pt.y, 0, 0, 0, isRange, isTouch ? 1 : 0, 0);
    if (!child) { CFRelease(parent); return NULL; }
    snHIDSetFloatValue(child, SN_HID_FIELD_MAJOR_RADIUS, 0.04f);
    snHIDSetFloatValue(child, SN_HID_FIELD_MINOR_RADIUS, 0.04f);
    snHIDAppendEvent(parent, child);
    CFRelease(child);
    return parent;
}

// de Casteljau 贝塞尔曲线取点（控制点 n<=8，移植自 js/sw.js calculateBezier）
static CGPoint SNBezierPoint(CGFloat t, const CGPoint pts[], int n) {
    CGPoint tmp[8];
    int m = n > 8 ? 8 : n;
    for (int i = 0; i < m; i++) tmp[i] = pts[i];
    for (int r = m - 1; r > 0; r--) {
        for (int j = 0; j < r; j++) {
            tmp[j].x += (tmp[j + 1].x - tmp[j].x) * t;
            tmp[j].y += (tmp[j + 1].y - tmp[j].y) * t;
        }
    }
    return tmp[0];
}

// 正弦速度分配：中部快、两端慢（移植自 js/sw.js splitNumber）
static void SNSliderDelays(int steps, int totalMs, int outMs[]) {
    if (steps <= 0) return;
    double w[128]; double sum = 0;
    for (int i = 0; i < steps && i < 128; i++) {
        double t = (steps > 1) ? ((double)i / (steps - 1)) * 3.141592653589793 : 0;
        double sv = sin(t);
        if (sv < 0.15) sv = 0.15;
        w[i] = 1.0 / sv;
        sum += w[i];
    }
    double factor = totalMs / (sum > 0 ? sum : 1);
    for (int i = 0; i < steps && i < 128; i++) {
        int d = (int)(w[i] * factor);
        outMs[i] = d < 8 ? 8 : d;
    }
}

// 纯本地滑块缺口检测（无需模板/联网/卡密）：
// 把抓屏缩放到 360 宽，在中部带（y 0.40~0.78）计算每列垂直边缘强度，
// 缺口左右边界形成一对竖直边缘峰，且凹槽内部比两侧更暗；据此定位缺口中心。
// 滑块起点取同一水平行左侧的滑块按钮中心（若找不到则取轨道左侧 12% 处）。
// 所有输出为 UIKit 逻辑坐标（原点左上，单位 points）。
static BOOL SNLocalDetectSliderGap(UIImage *img,
                                    CGPoint *outSlider, CGPoint *outGap,
                                    CGFloat *outConfidence, NSString **outDiag) {
    if (!img) return NO;
    CGFloat sw = img.size.width, sh = img.size.height;
    if (sw < 100 || sh < 100) return NO;
    CGFloat tw = 360.0;
    CGFloat sc = tw / sw;
    CGFloat th = sh * sc;
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1.0;
    fmt.opaque = YES;
    UIImage *small = [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(tw, th) format:fmt]
                      imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [img drawInRect:CGRectMake(0, 0, tw, th)];
    }];
    CGImageRef cg = small.CGImage;
    if (!cg) return NO;
    NSData *data = (__bridge_transfer NSData *)CGDataProviderCopyData(CGImageGetDataProvider(cg));
    const unsigned char *px = (const unsigned char *)data.bytes;
    size_t bpr = CGImageGetBytesPerRow(cg);
    size_t bpp = CGImageGetBitsPerPixel(cg) / 8;
    int W = (int)CGImageGetWidth(cg);
    int H = (int)CGImageGetHeight(cg);
    if (bpp < 3 || W < 100 || H < 100) return NO;

    int y0 = (int)(H * 0.40), y1 = (int)(H * 0.78);
    if (y1 > H - 2) y1 = H - 2;
    // 灰度缓冲用堆分配（iOS 后台线程栈仅 ~512KB，栈上放 1.4MB 会直接爆栈崩溃）
    int *gray = (int *)malloc((size_t)W * (size_t)H * sizeof(int));
    if (!gray) return NO;
    for (int y = y0 - 1; y <= y1; y++) {
        for (int x = 0; x < W; x++) {
            const unsigned char *p = px + y * bpr + x * bpp;
            gray[y * W + x] = (p[0] * 77 + p[1] * 150 + p[2] * 29) >> 8;
        }
    }
    // 每列垂直边缘总和
    float edge[400];
    for (int x = 1; x < W; x++) {
        float s = 0;
        for (int y = y0; y <= y1; y++) s += abs(gray[y * W + x] - gray[y * W + x - 1]);
        edge[x] = s;
    }
    // 3 点平滑
    float sm[400];
    for (int x = 1; x < W - 1; x++) sm[x] = (edge[x - 1] + edge[x] + edge[x + 1]) / 3.0f;
    sm[0] = edge[0]; sm[W - 1] = edge[W - 1];

    // 找局部峰（阈值过滤噪声）
    float peakThr = (y1 - y0) * 6.0f;
    BOOL isPeak[400]; memset(isPeak, 0, sizeof(isPeak));
    for (int x = 3; x < W - 3; x++) {
        if (sm[x] > peakThr && sm[x] >= sm[x-1] && sm[x] >= sm[x+1] &&
            sm[x] > sm[x-2] && sm[x] > sm[x+2]) isPeak[x] = YES;
    }
    // 枚举峰对（间距 22~70，对应缺口块宽度），用「凹槽更暗 + 边缘强度」打分
    float bestScore = 0;
    int bestX1 = -1, bestX2 = -1, bestY = (y0 + y1) / 2;
    for (int x1 = 20; x1 < W - 20; x1++) {
        if (!isPeak[x1]) continue;
        for (int x2 = x1 + 22; x2 <= x1 + 70 && x2 < W - 5; x2++) {
            if (!isPeak[x2]) continue;
            float inLum = 0, outLum = 0;
            int cnt = 0, oc = 0;
            for (int y = y0; y <= y1; y += 2) {
                for (int x = x1 + 3; x < x2 - 3; x++) { inLum += gray[y * W + x]; cnt++; }
                for (int x = x1 - 10; x < x1 - 3; x++) { outLum += gray[y * W + x]; oc++; }
                for (int x = x2 + 3; x < x2 + 10; x++) { outLum += gray[y * W + x]; oc++; }
            }
            float inAvg = cnt ? inLum / cnt : 128;
            float outAvg = oc ? outLum / oc : 128;
            float darkness = (outAvg - inAvg) / 255.0f;   // 凹槽偏暗为正
            float score = (sm[x1] + sm[x2]) / (float)(y1 - y0) * (1.0f + darkness * 2.0f);
            if (score > bestScore) {
                bestScore = score; bestX1 = x1; bestX2 = x2;
                // 轨道 Y：在缺口带内找水平边缘最强的行
                int by = (y0 + y1) / 2; float bs = -1;
                for (int y = y0; y <= y1; y++) {
                    float s = 0;
                    for (int x = x1; x <= x2; x++) s += abs(gray[y * W + x] - gray[(y - 1) * W + x]);
                    if (s > bs) { bs = s; by = y; }
                }
                bestY = by;
            }
        }
    }
    if (bestX1 < 0 || bestScore < 4.0f) {
        if (outDiag) *outDiag = [NSString stringWithFormat:@"未找到可靠缺口峰对(最高分%.1f)", bestScore];
        free(gray);
        return NO;
    }
    CGFloat gapXs = (bestX1 + bestX2) * 0.5f;
    CGFloat gapYs = bestY;
    // 滑块起点：同水平行左侧 5%~28% 区找最亮块中心（滑块按钮通常高亮），否则默认 12% 处
    CGFloat sliderXs = W * 0.12f;
    float bestBright = -1;
    int sx0 = (int)(W * 0.05), sx1 = (int)(W * 0.28);
    for (int x = sx0; x < sx1; x += 2) {
        float lum = 0; int c = 0;
        for (int y = bestY - 12; y <= bestY + 12 && y >= y0 && y <= y1; y += 2) {
            lum += gray[y * W + x]; c++;
        }
        lum = c ? lum / c : 0;
        if (lum > bestBright) { bestBright = lum; sliderXs = x; }
    }
    if (outSlider) *outSlider = CGPointMake(sliderXs / sc, gapYs / sc);
    if (outGap)    *outGap    = CGPointMake(gapXs / sc, gapYs / sc);
    if (outConfidence) *outConfidence = bestScore;
    if (outDiag) *outDiag = [NSString stringWithFormat:
        @"缺口峰对 x=%d~%d(宽%d) y=%d 分=%.1f 滑块起点x=%.0f 距离=%.0f",
        bestX1, bestX2, bestX2 - bestX1, bestY, bestScore, sliderXs, gapXs - sliderXs];
    free(gray);
    return YES;
}

// 点击策略轮换顺序：sendEvent(0) → 手势target直调(3) → 直接touches(1) → Moved+sendEvent(2)
// TikTok 底部「直播」这类自定义 UIView 最吃「手势target直调」，故放在第 2 顺位尽快尝试。
static NSInteger SNNextTapStrategy(NSInteger cur) {
    if (cur == 0) return 3;
    if (cur == 3) return 1;
    if (cur == 1) return 2;
    return 0;   // cur == 2 -> 0
}

// 某类是否真正重写了 touches 方法（而非从 UIView 继承的空实现）。
// 默认 UIView 都 respondsToSelector:touchesBegan:，直接判断会把触摸发给错误的空壳 view。
static BOOL SNClassOverridesTouches(Class cls) {
    SEL b = @selector(touchesBegan:withEvent:);
    SEL e = @selector(touchesEnded:withEvent:);
    Method mb = class_getInstanceMethod(cls, b);
    Method me = class_getInstanceMethod(cls, e);
    Method bb = class_getInstanceMethod([UIView class], b);
    Method be = class_getInstanceMethod([UIView class], e);
    BOOL ovB = (mb && bb && method_getImplementation(mb) != method_getImplementation(bb));
    BOOL ovE = (me && be && method_getImplementation(me) != method_getImplementation(be));
    return ovB || ovE;
}

// ============================================================
//  TikTok 自动循环开播/下播 + 违规熔断 + 商品讲解（中文界面，文字识别自适应）
//
//  【测试版 kSNTestMode = YES】快速验证整条闭环：
//        点「▶ 一键开播」后 10 秒进入开播 → 开播后每轮随机 90~170 分钟（1小时30分~2小时50分）下播 →
//        下播后 30 秒循环重开；开播后点一次讲解，之后每 30 分钟讲解一次。测试通过后把 kSNTestMode 改回 NO 即为正式版。
//
//  【正式版全套功能 v1229】：①~⑥ 全部功能始终启用，与 kSNTestMode 无关；
//        ⑦ 迷路自愈：收紧「TikTok Shop/主页点+」误判，起步区打转超30秒自动强制退回主页重走。
//        kSNTestMode 只决定用哪套时间（YES=测试版快速时间，NO=正式版时间）。
//        ① 每轮上播 3 小时 40~49 分（锁定具体分数并显示、不写「随机」）后下播；
//           下播后 1~3 分自动重新开始开播；循环 99 次（每次重开软件自动回到 99）；
//        ② 点绿色「▶ 一键开播」后自动关掉面板，只留右上角常驻倒计时胶囊；
//           程序按屏幕文字自动走完整套开播流程（点+ → 直播 → 企业/TikTok Shop →
//           加商品 → 选商品集圆圈 → 全部添加 → 返回两次 → 完成 → 开启直播）；
//        ③ 开播成功后自动「商品讲解」：先点讲解，之后每 30~60 分随机重讲一次
//           （重复讲解先点「取消讲解」再点「讲解」→ 点空白收起），面板只显示倒计时；
//        ④ 红色「■ 停止全部」按钮：一键把定时/循环/开播/下播/讲解/检测全停；
//        ⑤ 每 15 分钟扫一次中间弹窗区查违规 → 命中即下播并熔断，显示「违规中·循环停止」；
//           系统「电量低」弹窗出现即点「确定」关掉，避免卡屏；
//        ⑥ 识别不了的页面自动找小于号 < 或 X 关掉继续走。
// ============================================================

#pragma mark - 可调参数（真机调试主要改这里）

// ===== 时间开关：YES=测试版时间（10秒开播/115分下播/30秒重开/开播点一次讲解+之后每30分），NO=正式版时间（3小时40~49分下播/1~3分重开/讲解30~60分）=====
// v1228：正式版全部功能（停止全部/低电量自动确定/点开播关面板/讲解未生效自动重试/兜底找<或X/重开软件回到99次）照常生效，
//        仅把 kSNTestMode 设 YES 用测试版时间连测几十次；测稳定后把这一行改回 NO 即为正式版时间，其余无需改动。
// v1235：下播后「直播结束」页叠加「新粉丝关注」卡片 + 横幅通知框，挡住总结页 X / 主页「+」按钮，
//        HID 真触摸落在横幅上导致点击无效、下播链/循环重开卡住 → 新增 0.6「新粉丝关注/通知横幅」
//        最高优先级自动关闭分支（只点明确「关闭/知道了/X」，绝不点「查看」以免跳走）；
//        同时把歧义词「直播已结束」从违规词表移除，避免正常下播结束提示被误判违规熔断。
// v1234：0042 日志（v1233 跑 5 小时）暴露三处新卡点，全部修复——
//        ①「直播中心」总结页也含「直播旅程」，被成就弹窗分支误当成成就弹窗连点底部「关闭」
//          (0.50,0.91) 四次无效 → 收窄成就词表 + 加总结页排除词 + 必须 OCR 命中「关闭」才点(不兜底)；
//        ②「点企业」时 OCR 把「商店」拆成「商」「店」，回退点 (0.86,0.60) 误点进「直播推广/
//          付款中」付费投流页，卡 40 分钟且有误扣费风险 → tapKeyword 补「商/店」单字、
//          forbidWhen 排除付费页词、兜底点上移 (0.86,0.55)，并新增 0.4 付费推广页紧急退回分支；
//        ③下播后「关闭总结页」等待 15 分钟系锁屏/后台挂起致 timer 停摆（00:19:14~00:33:30 日志中断），
//          非代码逻辑问题，v1234 排除总结页误判后下播链可正常推进。
// v1233：TikTok「直播旅程/恭喜完成进度」正向成就弹窗误判修复——
//        1927 全天日志证实：成就弹窗含「开播 25 次且无任何违规行为」，因带「违规」二字
//        被违规词表误命中 → 93 次【检测到违规】里 91 次误判、误熔断 5 次；
//        且弹窗挡在起步区左上无 X、迷路强制退回只点 (27,76) 点不掉 →【迷路自愈】刷屏 756 次。
//        修法：违规检测前先识别成就弹窗（含成就特征词且无真违规强词），直接点底部「关闭」清掉，
//        绝不判违规、不触发熔断/迷路自愈；真违规强词(直播视频违规/已强制处罚/所有直播商品下架等)
//        仍照常立即下播熔断。
// v1232：①违规词表补全「限流/封禁/被停用/重制内容/预录制/抄袭内容/直播营收准则/处罚」——
//        修 2241/2252「送礼物功能被封禁，且直播被限流」弹窗 46 秒无反应、不自动下播；
//        ②「点企业/商店」改按 OCR 动态定位「商店/企业」按钮坐标（y 会在 0.551~0.632 间漂移），
//        修 22:50~22:51 写死 (0.86,0.55) 连点 9 次点空、商店点不到。
// v1231：系统级「电池电量不足」弹窗自动点「关闭」——用UIDevice电量跨档(20/10/5%)+点击被拦截双判定，
//        直接向系统弹窗左「关闭」坐标发HID真触摸(OCR看不到系统window)；并删除「立即测识别」按钮。
// v1230：迷路自愈加固——强制退回窗口一旦识别已回真首页即结束窗口、当场点+重走，不再空等12秒/白点左上角。
// v1229：迷路自愈——收紧企业抽屉/主页点+误判，起步区打转超30秒强制退回主页重走（只点 X/< 一路杀回主页）。
// v1227：点「讲解」后若 Lynx 偶发未接住（未变「取消讲解/展示中」），等 4 秒自动重试点，最多 5 次，避免干等超时放弃
static BOOL kSNTestMode            = YES;
static NSTimeInterval kSNOpenDelay       = 10.0;  // 测试版：点「一键开播」后延迟 10 秒进入开播
static double kSNCloseMinLo        = 90.0;   // v1249：每轮下播随机下限 90 分钟（1小时30分）
static double kSNCloseMinHi        = 170.0;  // v1249：每轮下播随机上限 170 分钟（2小时50分）
static NSTimeInterval kSNTestReopenSec   = 30.0;  // 测试版：下播后 30 秒循环重开
static NSTimeInterval kSNTestExplainGap  = 1800.0; // 测试版：开播后点一次讲解，之后每 30 分钟（1800秒）讲解一次

static NSTimeInterval kSNHeartbeat      = 1.0;    // 心跳：每秒刷新倒计时/判断到点，不 OCR
static NSTimeInterval kSNViolationGap   = 900.0;  // 违规检测：每 15 分钟扫一次（只扫中间弹窗区）
static NSTimeInterval kSNExplainGapLo   = 1800.0; // 正式版商品讲解间隔下限：30 分钟
static NSTimeInterval kSNExplainGapHi   = 3600.0; // 正式版商品讲解间隔上限：60 分钟（每次随机）
static NSTimeInterval kSNExplainDelay   = 6.0;    // 开播成功后延迟几秒再执行第一次讲解（防连续操作卡）
static NSTimeInterval kSNTapGap         = 1.5;    // 两次点击最小间隔，防连点
static double kSNDefaultCloseHour     = 3.0;     // 默认下播：3 小时
static double kSNDefaultCloseMinLo    = 40.0;    // 默认下播分钟随机下限 40
static double kSNDefaultCloseMinHi    = 49.0;    // 默认下播分钟随机上限 49（3小时40~49分）
static double kSNDefaultReopenLo      = 1.0;     // 下播后自动重开等待随机下限 1 分钟
static double kSNDefaultReopenHi      = 3.0;     // 下播后自动重开等待随机上限 3 分钟（1~3分）
static NSInteger kSNDefaultLoopCount  = 99;      // 默认循环 99 次（每次重新打开软件自动回到 99）

static NSString * const kSNCloseHourKey = @"sn_close_hour";  // 下播小时（默认 3）
static NSString * const kSNCloseMinKey  = @"sn_close_min";   // 下播分钟（留空=随机40~50）
static NSString * const kSNReopenMinKey = @"sn_reopen_min";  // 下播后重开等待分钟（留空=随机1~5）
static NSString * const kSNLoopLeftKey  = @"sn_loop_left";   // 剩余循环次数
static NSString * const kSNFusedKey     = @"sn_fused";
static NSString * const kSNAutoResumeKey = @"sn_auto_resume"; // v1240：上次是否处于「一键开播运行中」，TikTok 被关掉重进后自动续播

// 生成 [lo, hi] 之间的随机整数（用于默认分钟随机）
static double SNRandRange(double lo, double hi) {
    if (hi < lo) hi = lo;
    return lo + (double)arc4random_uniform((uint32_t)(hi - lo + 1));
}

// 纯图标按钮的归一化坐标 (x,y)：0=左/上，1=右/下。真机若点不准，微调这几个数
static CGPoint const kSNPointPower    = {0.95, 0.095};  // 直播中右上角电源开关
static CGPoint const kSNPointCloseX   = {0.068, 0.09};  // 总结页左上角 X（页面图鉴实测 0.068,0.083）
static CGPoint const kSNPointPlus     = {0.50, 0.945};  // 主页底部中间 +（实测命中 AWETabBarPlusButton，勿改）
static CGPoint const kSNPointBack     = {0.068, 0.09};  // 左上角 ＜（页面图鉴实测 0.068,0.083）
// 关播确认弹窗右下「立即结束 / จบตอนนี้」按钮的兜底坐标（仅 OCR 完全认不出时用）
// 页面图鉴 1308 实测：立即结束 x=0.697 y=0.552（取消 x=0.294 y=0.552）
static CGPoint const kSNPointEndNow   = {0.697, 0.552};
// iOS 系统级「电池电量不足·还剩 20% 电量」弹窗的左「关闭」按钮（真机 2051 截图实测）。
// 该弹窗属 SpringBoard 系统 window，不在 TikTok window 内，OCR 抓不到，只能靠坐标+HID真触摸点掉。
// 弹窗居中：左「关闭」≈0.30,0.61；右「低电量模式」≈0.54,0.61。点「关闭」不改系统省电设置。
static CGPoint const kSNPointSysLowClose = {0.30, 0.57};
// 商品讲解：直播画面底部工具栏「购物袋」图标；点弹窗上方空白处收起商品面板
// 真机截图：底部工具栏购物袋中心约 (0.58, 0.935)
static CGPoint const kSNPointBag      = {0.58, 0.935};
static CGPoint const kSNPointOutside  = {0.30, 0.22};

// v1242（v1234 点击基线 + 成就弹窗修复）：
//   真机对比确认：v1234（simnote_automation(53).dylib）点击位置准、能跑通；
//   v1235~v1241 新增的若干「会额外触发点击/拟人滑动/临时隐藏 dycj 浮层」分支，
//   在某些真机界面上会误触发、导致「点了没反应、画面跳到别处」。
//   本开关=YES 时，点击/坐标行为完全对齐已验证的 v1234，只保留 v1237 的成就弹窗
//   自动关闭修复（词表补齐 + snTapModalCloseWithItems 点底部「关闭」）。
//   若日后要启用滑块/新粉丝横幅/收件箱退回/dycj 穿透等分支，把此开关改 NO 即可。
static const BOOL snV1234ClickBaseline = YES;

// v1243：打开 TikTok 自启动即自动点「一键开播」，无需先手动点过一次、也无需远程守护配合。
//   配合远程守护（强杀→冷启动 TikTok）即实现「远程重启 → 自动开播」全链路无人值守。
//   唯一例外：违规熔断后为安全不自动开播（self.fused 从 kSNFusedKey 载入），须手动重新启用。
//   若想临时关闭自启动、回到手动点开播，把此开关改 NO 即可。
static const BOOL snAutoStartOnLaunch = YES;

// v1244：倒计时浮条位置（0=左上 1=右上 2=左下 3=右下），默认 0=左上，
//   避开右上角其它插件的悬浮球（实测与黄色盾牌悬浮按钮重叠、点浮条会误触）。
//   长按浮条可循环切换角落，存 NSUserDefaults 记住。
// v1248：夜间分时协作（带 2 分钟时间差，避免 00:30 还在播就被关掉）：
//   ① 00:30 本 dylib 执行下播动作（走完 closeChain：点电源→确认结束→关总结页），
//      下播完成后停手、不再开播、不循环，但【不自己关闭 TikTok】，把完整画面留给守护；
//   ② 00:32 常驻后台的 SN远程守护 App 强杀关闭 TikTok（见 sn_remote_daemon/main.m 的 closeAt）；
//   ③ 06:00 守护用 LSApplicationWorkspace 冷启动 TikTok → 本 dylib 打开即自动开播。
//   dylib 注入在 TikTok 进程内，TikTok 被关后 dylib 随进程消失，无法自己定时重开。
//   兜底：若守护未在线，00:35~06:00 休眠窗口内 dylib 才自己 exit(0) 关掉 TikTok
//   （给守护 00:32 留出 3 分钟优先权，保证日志里能明确看到是守护执行的关闭）。
static const BOOL snNightLimitEnabled = YES;
static const NSInteger snNightCloseHour = 0;   // 凌晨 00:30 下播（不关 TikTok）
static const NSInteger snNightCloseMin  = 30;
static const NSInteger snNightKillHour  = 0;   // 00:32 守护关闭 TikTok（dylib 关闭兜底从 00:35 起）
static const NSInteger snNightFallbackMin = 35;
static const NSInteger snNightOpenHour  = 6;   // 06:00 重新打开 TikTok 并自动开播
static const NSInteger snNightOpenMin   = 0;

// v1250：零 GMV 提前下播——播满 1 小时，若 OCR 检测到「归因 GMV 0.00」（1 小时零成交），
//   立即提前下播，下播后等 10 分钟再重开，不干耗满随机 90~170 分钟。
//   注意：归因 GMV 通常在下播后「直播中心」总结页出现，直播中是否可见取决于主播端数据看板；
//   抓不到就自动不触发，完全不影响原有随机时长下播，安全无副作用。
static const BOOL snZeroGmvAutoClose = YES;
static NSTimeInterval snZeroGmvCheckAfterSec = 3600.0; // 播满 1 小时（3600 秒）后开始检测
static NSTimeInterval snZeroGmvReopenSec     = 600.0;  // 零 GMV 下播后等 10 分钟重开

// 本地时区「当天 00:30 / 06:00 时刻」与「当前是否在休眠窗口 [00:30, 06:00)」
static NSDate *SNNextNightCloseDate(void) {
    NSCalendar *cal = [NSCalendar currentCalendar];
    NSDate *now = [NSDate date];
    NSDateComponents *c = [cal components:(NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay |
                                           NSCalendarUnitHour | NSCalendarUnitMinute | NSCalendarUnitSecond)
                                 fromDate:now];
    c.hour = snNightCloseHour;
    c.minute = snNightCloseMin;
    c.second = 0;
    NSDate *d = [cal dateFromComponents:c];
    if ([d timeIntervalSinceDate:now] <= 0) {
        d = [cal dateByAddingUnit:NSCalendarUnitDay value:1 toDate:d options:0];
    }
    return d;
}
static BOOL SNInNightSleepWindow(void) {
    NSCalendar *cal = [NSCalendar currentCalendar];
    NSDateComponents *c = [cal components:(NSCalendarUnitHour | NSCalendarUnitMinute) fromDate:[NSDate date]];
    NSInteger m = c.hour * 60 + c.minute;
    return m >= (snNightCloseHour * 60 + snNightCloseMin) &&
           m <  (snNightOpenHour  * 60 + snNightOpenMin);
}
// 守护离线兜底：00:35~06:00 仍未关 TikTok 时，dylib 才自己 exit(0)；
//   00:30~00:35 之间绝不自己关，确保「00:30 下播动作走完、00:32 由守护关闭」的时间差。
static BOOL SNInNightKillFallback(void) {
    NSCalendar *cal = [NSCalendar currentCalendar];
    NSDateComponents *c = [cal components:(NSCalendarUnitHour | NSCalendarUnitMinute) fromDate:[NSDate date]];
    NSInteger m = c.hour * 60 + c.minute;
    return m >= (snNightKillHour * 60 + snNightFallbackMin) &&
           m <  (snNightOpenHour * 60 + snNightOpenMin);
}

// v1250：从 OCR items 判断「归因 GMV」是否显示 0.00（讲解商品页数据看板，1 小时零成交）。
//   页面图鉴实测：讲解商品时直播间页含「归因 GMV」标签(x≈0.126,y≈0.478)，金额在其同列上下邻近；
//   达人中心/总结页也是「归因 GMV」与 $0.00 同列邻近（y 差约 0.03~0.04）。
//   只认「归因GMV」标签（不认「归因成交件数」以免取错行），且邻近金额明确为 0 才返回 YES，
//   宁可漏判也绝不误判提前下播。
static BOOL SNZeroGmvDetected(NSArray<NSDictionary *> *items) {
    CGRect labelBox = CGRectZero;
    BOOL hasGmvLabel = NO;
    for (NSDictionary *it in items) {
        NSString *t = it[@"text"] ?: @"";
        NSString *flat = [[t stringByReplacingOccurrencesOfString:@" " withString:@""]
                          stringByReplacingOccurrencesOfString:@"　" withString:@""];
        if ([flat containsString:@"归因GMV"]) {
            labelBox = [it[@"box"] CGRectValue];
            hasGmvLabel = YES;
            // OCR 把标签和金额粘成一条（如「归因GMV$0.00」「归因GMV0.00」）时，直接判零成交
            NSString *num = [[flat stringByReplacingOccurrencesOfString:@"归因GMV" withString:@""]
                             stringByReplacingOccurrencesOfString:@"＄" withString:@"$"];
            if ([num isEqualToString:@"$0.00"] || [num isEqualToString:@"0.00"] ||
                [num isEqualToString:@"$0"] || [num isEqualToString:@"0"]) return YES;
            break;
        }
    }
    if (!hasGmvLabel) return NO;
    CGFloat lx = CGRectGetMidX(labelBox), ly = CGRectGetMidY(labelBox);
    for (NSDictionary *it in items) {
        NSString *t = it[@"text"] ?: @"";
        NSString *flat = [[[[[t stringByReplacingOccurrencesOfString:@" " withString:@""]
                             stringByReplacingOccurrencesOfString:@"　" withString:@""]
                            stringByReplacingOccurrencesOfString:@"," withString:@""]
                           stringByReplacingOccurrencesOfString:@"＄" withString:@"$"]
                          stringByReplacingOccurrencesOfString:@"¥" withString:@"$"];
        BOOL isZero = [flat isEqualToString:@"$0.00"] || [flat isEqualToString:@"0.00"] ||
                      [flat isEqualToString:@"$0.0"]  || [flat isEqualToString:@"0.0"] ||
                      [flat isEqualToString:@"$0"]    || [flat isEqualToString:@"0"];
        if (!isZero) continue;
        CGRect b = [it[@"box"] CGRectValue];
        CGFloat x = CGRectGetMidX(b), y = CGRectGetMidY(b);
        if (fabs(y - ly) <= 0.07 && fabs(x - lx) <= 0.18) return YES;
    }
    return NO;
}

static NSString * const kSNMiniBarPosKey = @"sn_minibar_pos";
static NSString * const kSNMiniBarPosResetKey = @"sn_minibar_pos_reset_v1246"; // 升级到 v1246 时强制回到左上，避免之前长按换角留在右侧撞其它插件
static BOOL snLongPressFired = NO;   // 长按移位后抑制随后的 togglePanel 误触
static NSInteger SNMiniBarCorner(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    if (![d boolForKey:kSNMiniBarPosResetKey]) {
        [d setInteger:0 forKey:kSNMiniBarPosKey];   // v1246：重置到左上（靠左）
        [d setBool:YES forKey:kSNMiniBarPosResetKey];
        [d synchronize];
    }
    NSInteger c = [d integerForKey:kSNMiniBarPosKey];
    if (c < 0 || c > 3) c = 0;
    return c;
}
static CGRect SNMiniBarFrame(CGFloat w, CGFloat h, CGFloat bw) {
    NSInteger c = SNMiniBarCorner();
    CGFloat x = (c == 1 || c == 3) ? (w - bw - 12) : 8;   // 靠左贴边 x=8，绝不伸到右边其它插件悬浮球
    CGFloat y = (c >= 2) ? (h - 60) : (h * 0.22);
    return CGRectMake(x, y, bw, 28);
}

// 违规关键词（出现即熔断）—— 中/英/泰三语
// v1232：补全「限流/封禁/送礼物功能被封禁/被停用/重制内容/预录制/抄袭内容」等处罚弹窗，
//        2241/2252 日志证实：22:38:03 起 TikTok 弹「送礼物功能被封禁，且直播被限流」
//        因缺词等了 46 秒无动作，直到 22:38:52 弹「直播视频违规」才下播。
//        注意：绝不加「社区自律公约/社区准则」类泛词，开播欢迎语里有「请务必遵守《社区自律公约》」会误熔断。
static NSArray<NSString *> *SNViolationWords(void) {
    return @[@"การละเมิด", @"ถูกยกเลิก", @"แนวทางปฏิบัติ",
             @"违规", @"违反", @"已被取消", @"社区准则", @"政策",
             @"限流", @"封禁", @"被停用", @"重制内容", @"预录制", @"预先录制", @"抄袭内容",
             @"直播营收准则", @"处罚", @"已被封禁", @"功能被封禁",
             @"violation", @"policy", @"violated", @"canceled", @"cancelled",
             @"restricted", @"banned", @"suspended"];
}
// v1233/v1234：TikTok 正向「直播成就/进度」弹窗特征词（含「开播 25 次且无任何违规行为」，
//        不是违规，出现即点底部「关闭」而非熔断）。与 SNViolationWords 的「违规」区分开。
// v1234：去掉过宽的「直播旅程/任务进度/STAGE」——下播后的「直播中心」总结页也含「直播旅程」，
//        会被误当成成就弹窗连点底部「关闭」(0.50,0.91) 而总结页底部根本没有该按钮。
// v1237（关键修复）：1227_2216 日志证实下播后弹的是另一套「下播激励成就」全屏弹窗
//        （视图 GBLAnchorFinishIncentiveAchievmentsView + Lottie + UICollectionView，全屏模态），
//        OCR 文字为「新成就已解锁 | 30 | 你的直播总时长 | 30 /30 | 关闭」「你的直播，成就 | 此刻！| …」。
//        旧词表一个都不含 → 成就分支从不触发 → 下播链「关闭总结页」等待 45 秒超时跳过，
//        循环重开时弹窗仍在并模态挡住所有点击（「拍摄页点直播」连点 7 次无效、
//        迷路强制退回只点左上 (27,76) 连点 5 次全失败），整轮白耗约 5 分钟才开播。
//        补齐这套弹窗的独占特征词（保留 v1234 的总结页排除逻辑不变）。
static NSArray<NSString *> *SNAchievementWords(void) {
    return @[@"恭喜完成进度", @"累计直播", @"无任何违规行为", @"开播 25 次",
             @"开播25次", @"直播成就", @"LIVE Journey", @"Milestone",
             // v1237 下播激励成就弹窗（新成就已解锁 / 你的直播，成就 / 此刻！）
             @"新成就已解锁", @"成就已解锁", @"你的直播，成就", @"直播，成就",
             @"你的直播总时长", @"直播总时长", @"此刻！", @"此刻!",
             @"解锁新成就", @"New achievement", @"Achievement unlocked",
             @"Your LIVE achievement", @"LIVE achievement"];
}
// v1234：直播中心总结页特征词——出现这些就不是成就弹窗，绝不能走成就弹窗的底部「关闭」分支
static NSArray<NSString *> *SNLiveCenterSummaryWords(void) {
    return @[@"直播中心", @"归因 GMV", @"归因成交件数", @"直播数据分析", @"渐进式直播奖励",
             @"直播曝光次数", @"浏览量", @"新粉数", @"太棒了", @"速通卡", @"最高观看时长"];
}
// v1234：误进「直播推广 / 付费投流」页特征词（含「付款中」危险信号）——出现即点左上 X 紧急退回，
//        绝不点「开始/付款/继续」，避免误扣费、更不会卡死 40 分钟。
static NSArray<NSString *> *SNPromotionPageWords(void) {
    return @[@"直播推广", @"设置预算和期限", @"查看价格明细", @"自定义推广",
             @"选择目标", @"更多直播受众", @"更多商品购买", @"服务条款已更新",
             @"付款中", @"获取价值最高", @"Place an order to unlock a reward",
             @"LIVE Promotion", @"Promote"];
}
// v1235：直播结束后弹出的「新粉丝关注 / 通知横幅」浮层特征词（常叠加在总结页/主页上，
//        挡住总结页 X 或主页「+」按钮，导致下播链/循环重开卡住）。只用于识别遮挡浮层，
//        点其明确的「关闭/知道了/X」清掉，绝不点「查看/关注」等会跳走的按钮。
static NSArray<NSString *> *SNFollowNoticeWords(void) {
    return @[@"关注了你", @"关注了你的直播", @"开始关注你", @"新粉丝", @"新增粉丝",
             @"新关注", @"新关注者", @"粉丝关注", @"关注通知", @"通知横幅",
             @"followed you", @"new follower", @"started following you",
             @"ติดตามคุณ", @"ผู้ติดตามใหม่"];
}
// v1237：dycj 面板「强签名」——只有命中这些才认定屏幕上确实叠着 dycj 浮层，
//        避免把 TikTok 自己的「相册/旋转/恢复」等普通词误当成别人插件而误过滤。
static NSArray<NSString *> *SNDycjPanelStrongWords(void) {
    return @[@"当前：直连", @"当前:直连", @"当前：内录", @"当前:内录",
             @"内录开", @"内录关", @"i shu", @"VCamOverlayWindow", @"VCamFloatingPanel",
             @"随便播"];
}
// v1237：dycj 面板上的按钮词（确认叠着 dycj 面板后，把这些词从 OCR 结果里整体剔除）
static NSArray<NSString *> *SNDycjPanelButtonWords(void) {
    return @[@"相册", @"镜像", @"直连", @"旋转", @"内录", @"恢复", @"收起",
             @"当前：直连", @"当前:直连", @"当前：内录", @"当前:内录",
             @"内录开", @"内录关", @"i shu", @"Album", @"Mirror", @"Rotate", @"Restore"];
}
// v1237：误入「收件箱 / 消息」页特征词（2216 日志 14:08:38 下播后识别到
//        「收件箱。| + | 想来点什么？| 创建 | 2026回顾」，属于下播后误触，须退回主页）。
static NSArray<NSString *> *SNInboxPageWords(void) {
    return @[@"想来点什么", @"收件箱", @"全部通知", @"消息通知", @"系统通知",
             @"Inbox", @"Notifications"];
}
// v1233：真违规强特征词——即使同屏混有成就词，出现这些也必须先按违规下播熔断，
//        绝不能被成就弹窗分支吞掉（真违规弹窗不含成就词，这条是双保险）。
static NSArray<NSString *> *SNStrongViolationWords(void) {
    return @[@"直播视频违规", @"直播违规", @"已强制处罚", @"所有直播商品下架",
             @"直播被限流", @"预先录制的内容", @"送礼物功能被封禁", @"直播警告",
             @"降低直播曝光", @"违规行为提出申诉", @"该直播已被", @"被强制结束"];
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
// 系统「电量低」提示 —— 中/英/泰三语（出现即点确定，否则卡住屏幕）
static NSArray<NSString *> *SNLowBatteryWords(void) {
    return @[@"แบตเตอรี่ต่ำ", @"แบตเตอรี่ใกล้หมด", @"ระดับแบตเตอรี่ต่ำ",
             @"电量低", @"低电量", @"电量不足", @"电池电量低", @"电池即将耗尽",
             @"Low Battery", @"Battery Low", @"low battery", @"battery level is low"];
}
// v1236：滑块/图形验证码弹窗特征词（中/英/泰三语）——命中后走本地缺口识别+拟人HID滑动
static NSArray<NSString *> *SNSliderWords(void) {
    return @[@"向右滑动", @"滑动滑块", @"拖动滑块", @"按住滑块", @"滑动完成", @"完成拼图",
             @"拼图验证", @"滑块验证", @"安全验证", @"验证码", @"滑动验证", @"拖动完成",
             @"拉动滑块", @"向右拖动", @"滑至", @"移动到缺口", @"拖动到",
             @"slide to", @"swipe to", @"drag the", @"slide the", @"complete the slide",
             @"security check", @"verify you are human", @"captcha", @"slider",
             @"เลื่อนเพื่อ", @"ลากเพื่อ", @"เลื่อนทางขวา", @"ยืนยันตัวตน"];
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

// 内存环形缓冲：最近 250 条日志，供面板「查看日志」实时显示（不依赖电脑/文件 App）
static NSMutableArray<NSString *> *SNLogRing(void) {
    static NSMutableArray *ring = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ ring = [NSMutableArray arrayWithCapacity:260]; });
    return ring;
}
static NSString *SNRecentLogText(void) {
    NSMutableArray *ring = SNLogRing();
    @synchronized (ring) {
        return [ring componentsJoinedByString:@"\n"];
    }
}
static void SNClearLog(void) {
    NSMutableArray *ring = SNLogRing();
    @synchronized (ring) { [ring removeAllObjects]; }
}
// 导出用：磁盘完整日志 + 内存环形缓冲（去重拼接），保证最新日志都在
static NSString *SNFullLogText(void) {
    NSMutableString *out = [NSMutableString string];
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *doc = paths.firstObject;
    if (doc) {
        NSString *p = [doc stringByAppendingPathComponent:@"sn_automation.log"];
        NSString *disk = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:nil];
        if (disk.length) [out appendString:disk];
    }
    NSString *mem = SNRecentLogText();
    if (mem.length) {
        // 磁盘尾部与内存重叠时，只补内存最后 30 条，避免重复刷两遍
        NSArray *lines = [mem componentsSeparatedByString:@"\n"];
        NSUInteger from = lines.count > 30 ? lines.count - 30 : 0;
        NSString *tail = [[lines subarrayWithRange:NSMakeRange(from, lines.count - from)]
                          componentsJoinedByString:@"\n"];
        NSString *lastLine = lines.lastObject ?: @"";
        if (tail.length && lastLine.length && ![out containsString:lastLine]) {
            if (out.length) [out appendString:@"\n"];
            [out appendString:tail];
        }
    }
    return out.length ? out : @"(暂无日志)";
}
static NSString *SNPageBookPath(void) {
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    return [[paths.firstObject ?: NSTemporaryDirectory() stringByAppendingPathComponent:@"sn_pages.json"] copy];
}

static void SNWriteLog(NSString *line) {
    NSString *ts = [NSDateFormatter localizedStringFromDate:[NSDate date]
                                                dateStyle:NSDateFormatterShortStyle
                                                timeStyle:NSDateFormatterMediumStyle];
    NSString *full = [NSString stringWithFormat:@"[%@] %@", ts, line];
    NSMutableArray *ring = SNLogRing();
    @synchronized (ring) {
        [ring addObject:full];
        while (ring.count > 250) [ring removeObjectAtIndex:0];
    }
    NSString *fileLine = [full stringByAppendingString:@"\n"];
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
        [fh writeData:[fileLine dataUsingEncoding:NSUTF8StringEncoding]];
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
@property (nonatomic, assign) BOOL     didAutoResume;   // v1240：本次启动是否已自动续播过（防重复）
@property (nonatomic, assign) BOOL     fuseAfterClose;  // 违规下播完成后是否熔断
@property (nonatomic, strong) NSArray<NSDictionary *> *chain;
@property (nonatomic, assign) BOOL     adaptiveMode;      // YES=重开用「文字识别自适应」引擎
@property (nonatomic, copy)   NSString *lastRuleTag;      // 自适应：上一条执行的规则名
@property (nonatomic, strong) NSDate  *lastRuleTime;      // 自适应：上一条执行时刻
@property (nonatomic, assign) BOOL     goodsAdded;        // 自适应：本轮重开商品是否已添加完成
@property (nonatomic, assign) BOOL     didAddGoods;       // 自适应：已看到「已加入直播」结果页，商品加好不可逆（直到下次重开）
@property (nonatomic, assign) NSInteger snStage;          // 自适应：当前识别到的页面阶段（自动跟随当前屏幕，吸收手动操作）
@property (nonatomic, strong) NSMutableSet<NSString *> *adaptiveFlags; // 自适应状态标记（如 pickedSet）
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDate *> *ruleLastRun; // 各规则上次执行时刻（防重复点）
@property (nonatomic, strong) NSDate  *lastScanTime;      // 自适应：上次 OCR 时刻（节流防卡）
@property (nonatomic, assign) NSInteger stepIndex;
@property (nonatomic, strong) NSDate  *stepEnterTime;
@property (nonatomic, strong) NSDate  *lastTapTime;
@property (nonatomic, strong) NSDate  *lastViolationTime;
@property (nonatomic, strong) NSDate  *lastViolationScan; // 上次违规检测时刻（15 分钟一次）
@property (nonatomic, strong) NSDate  *lastLowBatteryTime; // 上次处理电量低弹窗时刻（节流防连点）
@property (nonatomic, strong) NSDate  *lastLowScanTime;    // 上次空闲低电量弹窗巡检时刻
@property (nonatomic, assign) NSInteger lastBatteryBucket; // v1231：上次电量档位（20/10/5%，检测跨档弹出的系统低电量弹窗）
@property (nonatomic, strong) NSDate  *lastSysLowCloseTime;// v1231：上次点系统低电量弹窗「关闭」时刻（节流）
@property (nonatomic, strong) NSDate  *lastAchieveCloseTime;// v1233：上次点成就弹窗「关闭」时刻（节流防连点）
@property (nonatomic, strong) NSDate  *lastPromoExitTime;// v1234：上次点付费推广页左上X退回时刻（节流防连点）
@property (nonatomic, strong) NSDate  *lastFollowNoticeTime;// v1235：上次点新粉丝关注/通知横幅关闭时刻（节流防连点）
@property (nonatomic, strong) NSDate  *lastSliderHandleTime; // v1236：上次处理滑块时刻（节流防连滑）
@property (nonatomic, strong) UIImage *lastCapturedImage;    // v1236：本轮抓屏，供滑块本地缺口识别复用
@property (nonatomic, assign) BOOL     sliderRunning;        // v1236：拟人滑动进行中，防重复触发
@property (nonatomic, strong) NSDate  *lastDycjNoticeTime;  // v1237：上次提示 dycj 浮层干扰时刻（节流）
@property (nonatomic, strong) NSDate  *lastInboxExitTime;   // v1237：上次从收件箱页退回时刻（节流）
@property (nonatomic, strong) NSDate  *lastSummaryCloseTime;// v1237：上次点下播弹窗「关闭」时刻（节流）
@property (nonatomic, assign) BOOL     scanning;         // 防重入：上一轮 OCR 没完不启动下一轮
@property (nonatomic, weak)   UIWindow *hostWindow;       // 挂载浮层的主窗口（弱引用）
@property (nonatomic, strong) UIButton *iconBtn;          // 收起态常驻倒计时浮条（显示距下次开播/下播倒计时，点开面板）
@property (nonatomic, strong) UIView   *panel;            // 展开态精致面板
@property (nonatomic, strong) UILabel  *statusLabel;      // 面板里的倒计时/状态
@property (nonatomic, strong) UILabel  *stepLabel;        // 面板里的执行进度
@property (nonatomic, strong) UILabel  *diagLabel;        // 诊断：最近 OCR + 最近点击
@property (nonatomic, copy)   NSString *lastOcrText;      // 诊断：最近识别文字
@property (nonatomic, copy)   NSString *lastLoggedOcr;    // 日志去重：上次写入日志的识别文字
@property (nonatomic, copy)   NSString *lastTapInfo;      // 诊断：最近点击详情
@property (nonatomic, assign) NSInteger tapStrategy;      // 点击策略轮换：0=sendEvent 1=直接touches 2=Moved+sendEvent 3=手势target
@property (nonatomic, copy)   NSString *lastTapOcrText;   // 上次点击时识别的文字（若下一轮不变=点击没生效，换策略）
@property (nonatomic, copy)   NSString *lastAdaptiveTapTag; // 上次点击的规则 tag（同一规则连续点无效才换策略）
@property (nonatomic, assign) NSInteger sameRuleTapCount; // 同一规则连续点击次数（用于快速轮换策略+触发view诊断）
@property (nonatomic, assign) NSInteger loopLeft;          // 剩余循环次数（默认 99，每轮减 1）
@property (nonatomic, assign) double    nextCloseMin;      // 本轮实际下播总分钟（开播成功时锁定，避免随机漂移）
@property (nonatomic, assign) double    nextReopenMin;     // 本轮实际重开等待分钟（下播完成时锁定）
@property (nonatomic, strong) NSDate  *lastGmvScanTime;    // v1250：上次 0 GMV 检测时刻（节流）
@property (nonatomic, assign) BOOL     zeroGmvCutShort;    // v1250：本轮是否因 0 GMV 提前下播（下播后改用 10 分钟重开）
// 商品讲解子流程：0=空闲, 1=待点购物袋, 2=待点序号1「取消讲解」(仅重复), 3=待点序号1「讲解」, 4=待点空白处收起
@property (nonatomic, assign) NSInteger explainPhase;
@property (nonatomic, assign) BOOL     explainFirstDone;   // 本轮直播首次讲解是否已完成（决定下次是否「重复讲解」）
@property (nonatomic, strong) NSDate  *nextExplainDate;    // 下一次讲解时刻（开播 6 秒后首次，之后每 30 分钟/正式版 30~60 分）
@property (nonatomic, strong) NSDate  *explainEnterTime;   // 当前讲解步骤进入时刻（超时保护）
@property (nonatomic, assign) NSInteger explainRetry;      // v1227：点「讲解」未生效时的重试次数
@property (nonatomic, strong) NSDate  *explainLastStartTap; // v1227：上次点「讲解」的时刻（用于延迟重试）
@property (nonatomic, copy)   NSString *explainStatus;     // 面板显示的讲解状态
@property (nonatomic, strong) NSDate  *pendingOpenDate;    // 测试版：点一键开播后延迟 10 秒进入开播的时刻
@property (nonatomic, strong) UITextField *closeHourField; // 下播：小时输入（默认 3）
@property (nonatomic, strong) UITextField *closeField;     // 下播：分钟输入（留空=随机40~50）
@property (nonatomic, strong) UITextField *reopenField;    // 下播后重开等待分钟（留空=随机1~5）
@property (nonatomic, strong) UITextField *loopField;      // 循环次数（默认 99）
@property (nonatomic, strong) UIButton *saveBtn;           // 「▶ 一键开播」（复用旧属性名）
@property (nonatomic, strong) UIButton *stopBtn;           // 「■ 停止全部」：按完全部功能立即停止
@property (nonatomic, assign) BOOL     stoppedByUser;       // 用户点了停止：心跳/定时/讲解/循环全部停机
@property (nonatomic, strong) UIButton *reenableBtn;       // 熔断后重新启用
@property (nonatomic, strong) UIButton *logBtn;            // 面板「查看日志」按钮
@property (nonatomic, strong) UIView   *logPanel;          // 日志查看窗口（可滚动）
@property (nonatomic, strong) UITextView *logTextView;     // 日志文本
@property (nonatomic, copy)   NSString *lastShownLogLine;  // 日志窗口自动刷新：上次显示的最后一行
@property (nonatomic, strong) NSDate  *lastAdaptiveTapTime; // 自适应：上次真实点击时刻（卡住看门狗）
@property (nonatomic, assign) NSInteger stuckRecoverCount;  // 连续卡住自动退回次数
@property (nonatomic, strong) NSDate  *lastGoodStageTime;   // v1229：上次到达「正确流程阶段」的时刻（迷路看门狗）
@property (nonatomic, assign) NSInteger lostRecoverCount;    // v1229：迷路强制退回主页重走次数
@property (nonatomic, strong) NSDate  *forcedBackHomeUntil;  // v1229：强制退回主页窗口（此期间只点X/<，不点+、TikTok Shop）
// 页面图鉴 / 采集模式 / 日志导出
@property (nonatomic, assign) BOOL     collectMode;         // YES=边玩边采集每个页面的文字与按钮坐标（只记不点）
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *pageBook; // 已采集页面库（自动存 sn_pages.json）
@property (nonatomic, copy)   NSString *lastPageInfo;       // 诊断：当前处于哪一页（页面库匹配）
@property (nonatomic, strong) UIButton *collectBtn;         // 面板「页面采集开关」
@property (nonatomic, assign) BOOL     touchSpyMode;        // YES=触摸透视：记录真实手指触摸的命中链/手势/状态（只记不点）
@property (nonatomic, strong) NSDictionary *realTouchTemplate; // 真实手指 UITouch 的全部私有字段快照（用于克隆完整触摸结构，骗过 Lynx 引擎）
@property (nonatomic, strong) UIButton *spyBtn;             // 面板「触摸透视开关」
@property (nonatomic, strong) UIButton *exportBtn;          // 日志窗口「导出日志」
+ (instancetype)shared;
- (void)scheduleScan;
- (BOOL)text:(NSString *)a similarTo:(NSString *)b;
- (void)dumpViewsNearPoint:(CGPoint)point inWindow:(UIWindow *)win;
- (BOOL)snFireBottomLiveGestureInWindow:(UIWindow *)win;
- (BOOL)snTapCollectionCellAtPoint:(CGPoint)point inWindow:(UIWindow *)win hit:(UIView *)hit;
- (BOOL)snTapLynxAtPoint:(CGPoint)point inWindow:(UIWindow *)win hit:(UIView *)hit;
- (BOOL)snTapSetDotAtPoint:(CGPoint)point inWindow:(UIWindow *)win driveLynx:(BOOL)driveLynx;
- (void)captureRealTouchTemplate:(UITouch *)t;
- (BOOL)snRealHIDTapAtPoint:(CGPoint)point inWindow:(UIWindow *)win;
- (BOOL)isLiveRoomScreen:(NSString *)joined;
- (void)enterLiveSessionWithReason:(NSString *)reason;
- (void)toggleTouchSpyMode;
- (void)spyLogTouch:(UITouch *)t phase:(UITouchPhase)ph afterEvent:(BOOL)after;
- (NSInteger)snDetectStage:(NSString *)joined items:(NSArray<NSDictionary *> *)items;
- (BOOL)hasGoodsOnPickPanel:(NSArray<NSDictionary *> *)items joined:(NSString *)joined;
- (BOOL)snDismissSystemLowBatteryIfNeeded;
- (BOOL)snHandleSliderWithImage:(UIImage *)img text:(NSString *)joined size:(CGSize)size;
- (void)snPerformHumanSliderFrom:(CGPoint)from to:(CGPoint)to;
- (BOOL)snHasDycjOverlayWindow;                                   // v1237：屏幕上是否叠着 dycj/VcamTang 浮层窗口
- (NSArray<NSDictionary *> *)snFilterDycjItems:(NSArray<NSDictionary *> *)items; // v1237：剔除 dycj 面板按钮
- (BOOL)snTapModalCloseWithItems:(NSArray<NSDictionary *> *)items size:(CGSize)size reason:(NSString *)reason; // v1237：点弹窗「关闭」
- (void)snAutoResumeIfNeeded;   // v1240：TikTok 被关掉重进后自动点「一键开播」续播
@end

@implementation SNAutomationEngine

+ (instancetype)shared {
    static SNAutomationEngine *e = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        e = [[self alloc] init];
        e.fused = [NSUserDefaults.standardUserDefaults boolForKey:kSNFusedKey];
        // 用户要求：每次重新打开软件，循环自动回到 99 次；不读、不持久化剩余次数
        e.loopLeft = kSNDefaultLoopCount;
    });
    return e;
}

// 默认下播总分钟 = 小时*60 + (填的分钟 或 随机 40~50)
- (double)defaultCloseTotalMin {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    double hour = [d doubleForKey:kSNCloseHourKey];
    if (hour <= 0) hour = kSNDefaultCloseHour;
    double min = [d doubleForKey:kSNCloseMinKey];
    if (min <= 0) min = SNRandRange(kSNDefaultCloseMinLo, kSNDefaultCloseMinHi);
    return hour * 60.0 + min;
}
// 默认下播后重开等待分钟 = 填的分钟 或 随机 1~5
- (double)defaultReopenWaitMin {
    double m = [NSUserDefaults.standardUserDefaults doubleForKey:kSNReopenMinKey];
    return m > 0 ? m : SNRandRange(kSNDefaultReopenLo, kSNDefaultReopenHi);
}
- (double)closeMin { return self.nextCloseMin > 0 ? self.nextCloseMin : [self defaultCloseTotalMin]; }
- (double)reopenMin { return self.nextReopenMin > 0 ? self.nextReopenMin : [self defaultReopenWaitMin]; }

- (void)scheduleScan {
    if (self.timer.valid) return;
    if (!self.cycleStart) self.cycleStart = [NSDate date];
    SNKeepScreenAwake();
    [self ensureOverlay];
    self.timer = [NSTimer scheduledTimerWithTimeInterval:kSNHeartbeat
                                                 target:self selector:@selector(scanOnce)
                                               userInfo:nil repeats:YES];
    NSInteger dylibCnt = SNSimnoteDylibCount();
    BOOL hidOK = SNInitHIDSymbols();
    SNWriteLog(@"【v1250 零GMV提前下播(播满1小时归因GMV=0.00→提前下播·等10分钟重开) + 每轮下播随机90~170分(1小时30分~2小时50分) + 夜间分时00:30下播→00:32守护关TikTok→06:00守护重开 + 纯数字横条靠左 + 打开即自动开播 + v1234 点击基线】坐标常量 21/21 与真机验证过的 v1234 完全一致、一字未改；snV1234ClickBaseline=YES 点击回归 v1234，仅保留成就弹窗自动关；snAutoStartOnLaunch=YES：打开 TikTok 自启动即自动点「一键开播」；v1249 每轮开播重新随机 90~170 分钟下播、时长不固定避免被检测规律(若超过当天00:30仍钳制到00:30)；v1248 夜间分时(snNightLimitEnabled=YES)带 2 分钟时间差：00:30 本 dylib 执行下播动作后停手不再开播（不自己关 TikTok），00:32 常驻后台的 SN远程守护 App 强杀关闭 TikTok（避免 00:30 还在播就被关），06:00 守护冷启动 TikTok 触发本 dylib 自动开播；00:35 后若守护离线才由 dylib 兜底 exit(0)；横条默认左上角、只显示纯倒数秒数(直播中显示「下1.46.03」)；面板三行设置保持隐藏；v1250 零GMV检测(snZeroGmvAutoClose=YES)：播满1小时后每60秒全屏OCR看「归因GMV」标签邻近金额是否0.00，命中即提前下播并等10分钟重开，抓不到则不触发、不影响随机下播");
    SNWriteLog([NSString stringWithFormat:@"【v1241 正式版全套功能·当前用测试版时间连测】新增常亮保活(持有显示唤醒断言+idleTimerDisabled，自动运行期间屏幕常亮不自动锁屏，配合远程守护的唤醒兜底)+重进自动续播(点过一键开播后，TikTok 被关掉重进 3 秒自动点一键开播恢复循环；手动停止/违规熔断则不自动开)+修复添加商品卡住(v1237 的 dycj 浮层整窗放弃点击改为临时隐藏浮层穿透点击，直播商品集/圆圈/全部添加不再被误拦)+面板精简(隐藏下播时间/重开等待/循环次数三行设置，仅保留开播/停止/日志/采集按钮，默认值不变)+HID真实触摸+讲解未生效自动重试+迷路强制退回主页(回到首页即点+重走)+系统级电量不足弹窗自动点关闭+直播成就弹窗自动点关闭不误熔断+下播激励成就全屏弹窗(新成就已解锁/你的直播，成就/你的直播总时长)自动点关闭不再卡循环+误进付费推广页紧急退回+误进收件箱页紧急退回+新粉丝关注/通知横幅自动关闭不挡按钮+停止全部 全部已启用；时间：10 秒开播 / 每轮随机 90~170 分钟(1小时30分~2小时50分)下播 / 下播后 30 秒循环重开 / 开播点一次讲解+之后每 30 分钟讲解 / 每 15 分钟查违规，共 %ld 次，点「一键开播」开始(自动关面板)——测稳定后把 kSNTestMode 改回 NO 即切正式版时间%@",
                (long)self.loopLeft, self.fused ? @"（当前已熔断）" : @""]);
    SNWriteLog(hidOK
        ? @"【HID真实触摸通道就绪】点击改用系统级 IOHIDEvent，iOS 自行生成真实 UITouch，可过 Lynx 底层校验；每步点击会打「HID真实触摸已发」"
        : @"⚠️【HID真实触摸通道不可用】私有符号未取到，自动降级为旧版合成触摸；如圆圈仍选不中请先确认系统版本兼容性");
    if (dylibCnt > 1) {
        SNWriteLog([NSString stringWithFormat:@"⚠️【重复注入警告】检测到进程内加载了 %ld 份 simnote dylib！旧版会抢着点击导致新版改动全部无效，请到 TrollFools 把 TikTok 里所有 simnote 注入全部移除，只重新注入这 1 份最新版，再彻底杀掉 TikTok 后台重开",
                    (long)dylibCnt]);
    } else {
        SNWriteLog([NSString stringWithFormat:@"注入自检正常：进程内仅 %ld 份 simnote dylib", (long)dylibCnt]);
    }
    // v1243：打开 TikTok 自启动即自动点「一键开播」，无需先手动点过、无需远程守护配合；
    //        远程守护强杀→冷启动 TikTok 后也会自动开播，违规熔断时不自动开。
    [self snAutoResumeIfNeeded];
}

// v1240→v1243：打开 TikTok 自启动即自动点「一键开播」。
//        只在本次进程第一次 scheduleScan 时评估一次；延迟 3 秒等首页加载出来再触发，
//        避免抢在 TikTok 启动页上点。v1243 去掉了「上次必须手动点过一键开播」的前提，
//        只要没处于违规熔断(self.fused)就自动开播，无需用户点任何按钮、也无需远程守护配合。
//        违规熔断后为安全不自动开播（尊重「违规中·循环停止」，须手动重新启用）。
- (void)snAutoResumeIfNeeded {
    if (self.didAutoResume) return;
    self.didAutoResume = YES;
    if (!snAutoStartOnLaunch || self.fused) {
        SNWriteLog([NSString stringWithFormat:@"【v1243 自启动】未开启自启动或上次违规熔断（snAutoStartOnLaunch=%d, fused=%d），等待手动点「一键开播」",
                    snAutoStartOnLaunch, self.fused]);
        return;
    }
    // v1248：00:30~06:00 夜间休眠窗口内被误拉起时，不自动开播；
    //   00:30~00:35 停手待守护 00:32 关闭，00:35 后守护仍未关才自己兜底 exit(0)
    if (snNightLimitEnabled && SNInNightSleepWindow()) {
        SNWriteLog(@"【v1248 夜间休眠】当前 00:30~06:00 休眠窗口，不自动开播，等守护 00:32 关闭、06:00 重开");
        if (SNInNightKillFallback()) {
            SNWriteLog(@"【v1248 兜底】已过 00:35 守护仍未关闭 TikTok，dylib 自行关闭");
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ exit(0); });
        }
        return;
    }
    SNWriteLog(@"【v1243 自启动开播】打开 TikTok 自动开播已开启，3 秒后自动点「一键开播」（无需手动点、无需远程指令）");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (self.fused || self.stoppedByUser) return;   // 这 3 秒内若被熔断/停止则不抢跑
        // 启动后用户未点开面板，输入框还是空的；按上次保存的设置填好，再点一键开播
        [self ensureOverlay];
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        double hour = [d doubleForKey:kSNCloseHourKey];
        self.closeHourField.text = hour > 0 ? [NSString stringWithFormat:@"%g", hour] : @"3";
        double cm = [d doubleForKey:kSNCloseMinKey];
        self.closeField.text = cm > 0 ? [NSString stringWithFormat:@"%g", cm] : @"";
        double rw = [d doubleForKey:kSNReopenMinKey];
        self.reopenField.text = rw > 0 ? [NSString stringWithFormat:@"%g", rw] : @"";
        self.loopField.text = [NSString stringWithFormat:@"%ld", (long)kSNDefaultLoopCount]; // 每次重开回到 99 次
        [self startOneClickOpen];
        SNWriteLog(@"【v1243 自启动开播】已自动执行「一键开播」，开始自动循环");
    });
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
    // ---- 收起态：右上角常驻倒计时胶囊（一眼看到程序在跑、距下次开播/下播还有多久）----
    UIButton *icon = [UIButton buttonWithType:UIButtonTypeCustom];
    icon.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.58];
    icon.layer.cornerRadius = 14;
    icon.layer.borderWidth = 1;
    icon.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.45].CGColor;
    icon.titleLabel.font = [UIFont boldSystemFontOfSize:11];
    [icon setTitle:@"0" forState:UIControlStateNormal];   // v1246：起手就是纯秒数，刷新后立刻显示倒计时
    [icon setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [icon addTarget:self action:@selector(togglePanel) forControlEvents:UIControlEventTouchUpInside];
    // v1244：长按浮条 0.6 秒循环切换角落（左上→右上→左下→右下），避开其它插件悬浮球
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(miniBarLongPressed:)];
    lp.minimumPressDuration = 0.6;
    [icon addGestureRecognizer:lp];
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

    // 左上角标题（带版本号水印，方便肉眼确认装的是不是最新版）
    UILabel *title = [[UILabel alloc] init];
    title.tag = 100;
    title.text = @"一键开播 · 随机下播  v1250（零GMV提前下播·90~170分随机）";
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

    // 状态条（正在开播 / 下播倒计时 / 熔断）
    UILabel *status = [[UILabel alloc] init];
    status.backgroundColor = [UIColor colorWithRed:0.96 green:0.98 blue:0.96 alpha:1];
    status.layer.cornerRadius = 10;
    status.font = [UIFont boldSystemFontOfSize:12];
    status.numberOfLines = 2;
    status.textColor = [UIColor colorWithRed:0.12 green:0.52 blue:0.28 alpha:1];
    status.textAlignment = NSTextAlignmentCenter;
    [panel addSubview:status];
    self.statusLabel = status;

    // v1238：下播时间 / 下播后重开等待 / 循环次数 三行设置全部不再展示（用户要求面板精简，
    //        只留开播/停止/日志/采集按钮）。控件对象仍创建并保留，togglePanel 照常填默认值
    //        （3小时 / 随机40-49分 / 随机1-3分 / 99次），startOneClickOpen 读取逻辑零改动，
    //        只是把整块卡片 hidden，展开面板不再占地方。
    UIView *card = [[UIView alloc] init];
    card.tag = 102;
    card.hidden = YES;
    card.backgroundColor = [UIColor colorWithRed:0.96 green:0.97 blue:0.98 alpha:1];
    card.layer.cornerRadius = 14;
    [panel addSubview:card];

    // 标题行「下播时间」
    UILabel *l1 = [[UILabel alloc] init];
    l1.tag = 103;
    l1.text = @"下播时间";
    l1.font = [UIFont boldSystemFontOfSize:14];
    l1.textColor = [UIColor colorWithRed:0.22 green:0.25 blue:0.30 alpha:1];
    [card addSubview:l1];

    // 小时输入
    UITextField *fh = [[UITextField alloc] init];
    fh.tag = 108;
    fh.keyboardType = UIKeyboardTypeNumberPad;
    fh.textAlignment = NSTextAlignmentCenter;
    fh.font = [UIFont boldSystemFontOfSize:16];
    fh.backgroundColor = [UIColor colorWithRed:0.99 green:0.80 blue:0.48 alpha:1];
    fh.layer.cornerRadius = 10;
    fh.textColor = [UIColor colorWithRed:0.50 green:0.28 blue:0.02 alpha:1];
    fh.placeholder = @"时";
    [card addSubview:fh];
    self.closeHourField = fh;

    UILabel *unitH = [[UILabel alloc] init];
    unitH.tag = 109;
    unitH.text = @"小时";
    unitH.font = [UIFont systemFontOfSize:13];
    unitH.textColor = [UIColor colorWithRed:0.35 green:0.38 blue:0.44 alpha:1];
    [card addSubview:unitH];

    // 分钟输入（留空=40~49 分，实际锁定多少分就显示多少分，不写「随机」）
    UITextField *f1 = [[UITextField alloc] init];
    f1.tag = 104;
    f1.keyboardType = UIKeyboardTypeNumberPad;
    f1.textAlignment = NSTextAlignmentCenter;
    f1.font = [UIFont boldSystemFontOfSize:16];
    f1.backgroundColor = [UIColor colorWithRed:0.66 green:0.88 blue:0.68 alpha:1];
    f1.layer.cornerRadius = 10;
    f1.textColor = [UIColor colorWithRed:0.10 green:0.40 blue:0.20 alpha:1];
    f1.placeholder = @"40-49";
    [card addSubview:f1];
    self.closeField = f1;

    UILabel *unitM = [[UILabel alloc] init];
    unitM.tag = 110;
    unitM.text = @"分(默认 40-49 分)";
    unitM.font = [UIFont systemFontOfSize:12];
    unitM.textColor = [UIColor colorWithRed:0.35 green:0.38 blue:0.44 alpha:1];
    [card addSubview:unitM];

    // 第二行：下播后重开等待分钟（留空=1~3 分）
    UILabel *l2 = [[UILabel alloc] init];
    l2.tag = 111;
    l2.text = @"下播后重开等待";
    l2.font = [UIFont boldSystemFontOfSize:13];
    l2.textColor = [UIColor colorWithRed:0.22 green:0.25 blue:0.30 alpha:1];
    [card addSubview:l2];
    UITextField *f2 = [[UITextField alloc] init];
    f2.tag = 106;
    f2.keyboardType = UIKeyboardTypeNumberPad;
    f2.textAlignment = NSTextAlignmentCenter;
    f2.font = [UIFont boldSystemFontOfSize:16];
    f2.backgroundColor = [UIColor colorWithRed:0.99 green:0.80 blue:0.48 alpha:1];
    f2.layer.cornerRadius = 10;
    f2.textColor = [UIColor colorWithRed:0.50 green:0.28 blue:0.02 alpha:1];
    f2.placeholder = @"1-3";
    [card addSubview:f2];
    self.reopenField = f2;
    UILabel *unitR = [[UILabel alloc] init];
    unitR.tag = 112;
    unitR.text = @"分钟后自动循环开播（默认 1-3 分）";
    unitR.font = [UIFont systemFontOfSize:12];
    unitR.textColor = [UIColor colorWithRed:0.35 green:0.38 blue:0.44 alpha:1];
    [card addSubview:unitR];

    // 第三行：循环次数（默认 99，每次重新打开软件自动回到 99）
    UILabel *l3 = [[UILabel alloc] init];
    l3.tag = 113;
    l3.text = @"循环次数";
    l3.font = [UIFont boldSystemFontOfSize:13];
    l3.textColor = [UIColor colorWithRed:0.22 green:0.25 blue:0.30 alpha:1];
    [card addSubview:l3];
    UITextField *f3 = [[UITextField alloc] init];
    f3.tag = 114;
    f3.keyboardType = UIKeyboardTypeNumberPad;
    f3.textAlignment = NSTextAlignmentCenter;
    f3.font = [UIFont boldSystemFontOfSize:16];
    f3.backgroundColor = [UIColor colorWithRed:0.86 green:0.91 blue:0.99 alpha:1];
    f3.layer.cornerRadius = 10;
    f3.textColor = [UIColor colorWithRed:0.16 green:0.36 blue:0.72 alpha:1];
    f3.placeholder = @"99";
    [card addSubview:f3];
    self.loopField = f3;
    UILabel *unitL = [[UILabel alloc] init];
    unitL.tag = 115;
    unitL.text = @"次（每次重开软件自动回到99）";
    unitL.font = [UIFont systemFontOfSize:12];
    unitL.textColor = [UIColor colorWithRed:0.35 green:0.38 blue:0.44 alpha:1];
    [card addSubview:unitL];

    // 键盘「完成」工具条
    UIToolbar *tb = [[UIToolbar alloc] initWithFrame:CGRectMake(0, 0, 0, 40)];
    UIBarButtonItem *flex = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil];
    UIBarButtonItem *done = [[UIBarButtonItem alloc] initWithTitle:@"完成" style:UIBarButtonItemStyleDone target:self action:@selector(dismissKeyboard)];
    tb.items = @[flex, done];
    fh.inputAccessoryView = tb;
    f1.inputAccessoryView = tb;
    f2.inputAccessoryView = tb;
    f3.inputAccessoryView = tb;

    // 绿色「▶ 一键开播」大按钮：点它自动加产品 + 开播 + 循环
    UIButton *save = [UIButton buttonWithType:UIButtonTypeCustom];
    save.backgroundColor = [UIColor colorWithRed:0.20 green:0.72 blue:0.36 alpha:1];
    save.layer.cornerRadius = 12;
    [save setTitle:@"▶ 一键开播（自动循环）" forState:UIControlStateNormal];
    [save setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    save.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    [save addTarget:self action:@selector(startOneClickOpen) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:save];
    self.saveBtn = save;

    // 红色「■ 停止全部」按钮：按下去把定时/循环/讲解/开播/下播/违规检测全部停机
    UIButton *stop = [UIButton buttonWithType:UIButtonTypeCustom];
    stop.backgroundColor = [UIColor colorWithRed:0.86 green:0.25 blue:0.22 alpha:1];
    stop.layer.cornerRadius = 12;
    [stop setTitle:@"■ 停止全部（关闭所有功能）" forState:UIControlStateNormal];
    [stop setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    stop.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    [stop addTarget:self action:@selector(stopAll) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:stop];
    self.stopBtn = stop;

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

    // 「查看日志」按钮：点开可滚动窗口，实时显示程序每一步做了什么（识别/规则/点击/卡住自愈）
    UIButton *logBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    logBtn.backgroundColor = [UIColor colorWithRed:0.99 green:0.93 blue:0.82 alpha:1];
    logBtn.layer.cornerRadius = 10;
    [logBtn setTitle:@"查看运行日志（程序做了什么）" forState:UIControlStateNormal];
    [logBtn setTitleColor:[UIColor colorWithRed:0.62 green:0.38 blue:0.06 alpha:1] forState:UIControlStateNormal];
    logBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12];
    [logBtn addTarget:self action:@selector(openLogPanel) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:logBtn];
    self.logBtn = logBtn;

    // 「页面采集」开关：打开后随便玩 TikTok，程序自动记下每一屏的文字和按钮坐标（只记不点）
    UIButton *collect = [UIButton buttonWithType:UIButtonTypeCustom];
    collect.backgroundColor = [UIColor colorWithRed:0.86 green:0.95 blue:0.90 alpha:1];
    collect.layer.cornerRadius = 10;
    [collect setTitle:@"页面采集：关" forState:UIControlStateNormal];
    [collect setTitleColor:[UIColor colorWithRed:0.10 green:0.48 blue:0.28 alpha:1] forState:UIControlStateNormal];
    collect.titleLabel.font = [UIFont boldSystemFontOfSize:11];
    [collect addTarget:self action:@selector(toggleCollectMode) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:collect];
    self.collectBtn = collect;

    // 「触摸透视」开关：打开后用手指点任意按钮，程序记录真实触摸命中的 view 链、
    // 挂着的手势及状态变化（只记不点）——一次真实点击就能定位程序该用什么方式点
    UIButton *spy = [UIButton buttonWithType:UIButtonTypeCustom];
    spy.backgroundColor = [UIColor colorWithRed:0.86 green:0.95 blue:0.90 alpha:1];
    spy.layer.cornerRadius = 10;
    [spy setTitle:@"触摸透视：关" forState:UIControlStateNormal];
    [spy setTitleColor:[UIColor colorWithRed:0.10 green:0.48 blue:0.28 alpha:1] forState:UIControlStateNormal];
    spy.titleLabel.font = [UIFont boldSystemFontOfSize:11];
    [spy addTarget:self action:@selector(toggleTouchSpyMode) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:spy];
    self.spyBtn = spy;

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

    // 常驻倒计时浮条：默认左上（避开右上角其它插件悬浮球），长按可换角落，宽高由 refreshMiniBar 按文字自适应
    self.iconBtn.frame = SNMiniBarFrame(w, h, 46);

    // 面板：居中，宽 w-40，高 400（v1238 隐藏三行设置后大幅收窄，只留状态 + 开播/停止按钮 + 采集开关 + 诊断 + 日志入口）
    CGFloat pw = w - 40;
    CGFloat ph = 400;
    self.panel.frame = CGRectMake(20, (h - ph) * 0.28, pw, ph);

    [self.panel viewWithTag:100].frame = CGRectMake(18, 16, 240, 24);       // 标题
    [self.panel viewWithTag:101].frame = CGRectMake(pw - 48, 12, 32, 32);   // X
    self.statusLabel.frame = CGRectMake(16, 50, pw - 32, 50);   // 两行状态

    // v1238：tag 102 设置卡片整块隐藏，不再参与布局；内部输入框仍保留供 startOneClickOpen 读默认值
    UIView *card = [self.panel viewWithTag:102];
    card.hidden = YES;
    card.frame = CGRectMake(16, 110, pw - 32, 216);

    self.saveBtn.frame = CGRectMake(16, 112, pw - 32, 48);    // ▶ 一键开播
    self.reenableBtn.frame = CGRectMake(16, 112, pw - 32, 48);
    self.stopBtn.frame = CGRectMake(16, 166, pw - 32, 44);    // ■ 停止全部
    self.logBtn.frame = CGRectMake(16, 216, pw - 32, 32);
    CGFloat halfW = (pw - 32 - 8) / 2.0;   // 采集/透视两个开关并排
    self.collectBtn.frame = CGRectMake(16, 254, halfW, 32);
    self.spyBtn.frame = CGRectMake(16 + halfW + 8, 254, halfW, 32);
    self.stepLabel.frame = CGRectMake(16, 292, pw - 32, 20);
    self.diagLabel.frame = CGRectMake(16, 314, pw - 32, 76);

    // 日志窗口：占屏中央大部分，可上下滚动，带「刷新 / 导出 / 清空 / 关闭」
    CGFloat lw = w - 30;
    CGFloat lh = h * 0.72;
    self.logPanel.frame = CGRectMake(15, (h - lh) * 0.5, lw, lh);
    [self.logPanel viewWithTag:201].frame = CGRectMake(16, 12, lw - 110, 28);      // 标题
    [self.logPanel viewWithTag:202].frame = CGRectMake(lw - 44, 10, 32, 32);       // 关闭 X
    self.logTextView.frame = CGRectMake(12, 48, lw - 24, lh - 100);
    CGFloat bw = (lw - 32 - 16) / 3.0;   // 三按钮均分，间距 8
    [self.logPanel viewWithTag:203].frame = CGRectMake(12, lh - 44, bw, 34);           // 刷新
    self.exportBtn.frame = CGRectMake(12 + bw + 8, lh - 44, bw, 34);                    // 导出
    [self.logPanel viewWithTag:204].frame = CGRectMake(12 + (bw + 8) * 2, lh - 44, bw, 34); // 清空
}

- (void)ensureOverlay {
    UIWindow *base = [self baseWindow];
    if (!base) return;

    // 挂载到 TikTok 主窗口：只加两个尺寸刚好的小 view，不建独立窗口、不覆盖全屏。
    // 若主窗口切换（TikTok 重建窗口）或浮层被移除，重新挂载。
    if (!self.iconBtn || self.iconBtn.superview != base) {
        [self.iconBtn removeFromSuperview];
        [self.panel removeFromSuperview];
        [self.logPanel removeFromSuperview];
        self.logPanel = nil;
        self.logTextView = nil;
        [self buildOverlayUIInWindow:base];
        self.hostWindow = base;
        [self layoutOverlayUI];
    }
    // 每次都把小图标和面板提到最前，避免被 TikTok 后续视图盖住
    [base bringSubviewToFront:self.iconBtn];
    [base bringSubviewToFront:self.panel];
    if (self.logPanel && !self.logPanel.hidden) [base bringSubviewToFront:self.logPanel];
}

// 日志查看窗口：只在实际点「查看日志」时才构建，平时不占资源
- (void)ensureLogPanelInWindow:(UIWindow *)win {
    if (self.logPanel && self.logPanel.superview == win) return;
    UIView *lp = [[UIView alloc] init];
    lp.backgroundColor = [UIColor colorWithRed:0.99 green:0.99 blue:1.0 alpha:1];
    lp.layer.cornerRadius = 16;
    lp.layer.shadowColor = [UIColor blackColor].CGColor;
    lp.layer.shadowOpacity = 0.35;
    lp.layer.shadowRadius = 16;
    lp.layer.shadowOffset = CGSizeMake(0, 6);
    lp.hidden = YES;
    [win addSubview:lp];
    self.logPanel = lp;

    UILabel *lt = [[UILabel alloc] init];
    lt.tag = 201;
    lt.text = @"运行日志（程序做了什么）";
    lt.font = [UIFont boldSystemFontOfSize:14];
    lt.textColor = [UIColor colorWithRed:0.22 green:0.25 blue:0.30 alpha:1];
    [lp addSubview:lt];

    UIButton *lx = [UIButton buttonWithType:UIButtonTypeCustom];
    lx.tag = 202;
    lx.backgroundColor = [UIColor colorWithRed:1 green:0.38 blue:0.36 alpha:0.14];
    lx.layer.cornerRadius = 15;
    [lx setTitle:@"×" forState:UIControlStateNormal];
    [lx setTitleColor:[UIColor colorWithRed:0.93 green:0.25 blue:0.25 alpha:1] forState:UIControlStateNormal];
    lx.titleLabel.font = [UIFont boldSystemFontOfSize:22];
    [lx addTarget:self action:@selector(closeLogPanel) forControlEvents:UIControlEventTouchUpInside];
    [lp addSubview:lx];

    UITextView *tv = [[UITextView alloc] init];
    tv.editable = NO;
    tv.selectable = YES;
    tv.font = [UIFont systemFontOfSize:10];
    tv.textColor = [UIColor colorWithRed:0.15 green:0.18 blue:0.22 alpha:1];
    tv.backgroundColor = [UIColor colorWithRed:0.96 green:0.97 blue:0.99 alpha:1];
    tv.layer.cornerRadius = 8;
    tv.textContainerInset = UIEdgeInsetsMake(6, 6, 6, 6);
    [lp addSubview:tv];
    self.logTextView = tv;

    UIButton *refresh = [UIButton buttonWithType:UIButtonTypeCustom];
    refresh.tag = 203;
    refresh.backgroundColor = [UIColor colorWithRed:0.86 green:0.91 blue:0.99 alpha:1];
    refresh.layer.cornerRadius = 9;
    [refresh setTitle:@"刷新" forState:UIControlStateNormal];
    [refresh setTitleColor:[UIColor colorWithRed:0.16 green:0.36 blue:0.72 alpha:1] forState:UIControlStateNormal];
    refresh.titleLabel.font = [UIFont boldSystemFontOfSize:12];
    [refresh addTarget:self action:@selector(refreshLogPanel) forControlEvents:UIControlEventTouchUpInside];
    [lp addSubview:refresh];

    UIButton *expBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    expBtn.tag = 205;
    expBtn.backgroundColor = [UIColor colorWithRed:0.84 green:0.94 blue:0.99 alpha:1];
    expBtn.layer.cornerRadius = 9;
    [expBtn setTitle:@"导出日志" forState:UIControlStateNormal];
    [expBtn setTitleColor:[UIColor colorWithRed:0.06 green:0.42 blue:0.62 alpha:1] forState:UIControlStateNormal];
    expBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12];
    [expBtn addTarget:self action:@selector(exportLog) forControlEvents:UIControlEventTouchUpInside];
    [lp addSubview:expBtn];
    self.exportBtn = expBtn;

    UIButton *clear = [UIButton buttonWithType:UIButtonTypeCustom];
    clear.tag = 204;
    clear.backgroundColor = [UIColor colorWithRed:0.99 green:0.90 blue:0.88 alpha:1];
    clear.layer.cornerRadius = 9;
    [clear setTitle:@"清空日志" forState:UIControlStateNormal];
    [clear setTitleColor:[UIColor colorWithRed:0.72 green:0.22 blue:0.22 alpha:1] forState:UIControlStateNormal];
    clear.titleLabel.font = [UIFont boldSystemFontOfSize:12];
    [clear addTarget:self action:@selector(clearLogPanel) forControlEvents:UIControlEventTouchUpInside];
    [lp addSubview:clear];
}

- (void)openLogPanel {
    [self dismissKeyboard];
    UIWindow *win = [self baseWindow];
    if (!win) return;
    [self ensureLogPanelInWindow:win];
    [self layoutOverlayUI];
    [self refreshLogPanel];
    self.logPanel.hidden = NO;
    self.panel.hidden = YES;
    self.iconBtn.hidden = YES;
    [win bringSubviewToFront:self.logPanel];
}

- (void)closeLogPanel {
    self.logPanel.hidden = YES;
    self.panel.hidden = NO;
    self.iconBtn.hidden = NO;
    UIWindow *win = [self baseWindow];
    if (win) [win bringSubviewToFront:self.panel];
}

- (void)refreshLogPanel {
    NSString *txt = SNRecentLogText();
    self.logTextView.text = txt.length ? txt : @"(暂无日志)";
    // 滚到底部看最新
    if (self.logTextView.text.length > 0) {
        NSRange bottom = NSMakeRange(self.logTextView.text.length - 1, 1);
        [self.logTextView scrollRangeToVisible:bottom];
    }
    NSMutableArray *ring = SNLogRing();
    @synchronized (ring) { self.lastShownLogLine = ring.lastObject; }
}

- (void)clearLogPanel {
    SNClearLog();
    [self refreshLogPanel];
}

#pragma mark - 日志导出 / 页面采集 / 页面图鉴

// 一键导出：把完整运行日志 + 页面图鉴写成文件，弹系统分享（存文件/发微信/拷贝）
- (void)exportLog {
    NSString *logTxt = SNFullLogText();
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"yyyyMMdd_HHmm";
    NSString *stamp = [df stringFromDate:[NSDate date]];
    NSString *dir = NSTemporaryDirectory();
    NSString *logPath = [dir stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"SN运行日志_%@.txt", stamp]];
    [logTxt writeToFile:logPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    NSMutableArray *items = [NSMutableArray arrayWithObject:[NSURL fileURLWithPath:logPath]];
    NSArray *book = self.pageBook;
    if (book.count) {
        NSString *bookPath = [dir stringByAppendingPathComponent:
                              [NSString stringWithFormat:@"SN页面图鉴_%@.json", stamp]];
        NSData *jd = [NSJSONSerialization dataWithJSONObject:book options:NSJSONWritingPrettyPrinted error:nil];
        [jd writeToFile:bookPath atomically:YES];
        [items addObject:[NSURL fileURLWithPath:bookPath]];
    }
    // 顺便把纯文本也放进分享项，方便直接「拷贝」
    [items addObject:logTxt];

    UIViewController *host = nil;
    UIWindow *win = [self baseWindow];
    UIViewController *root = win.rootViewController;
    while (root.presentedViewController) root = root.presentedViewController;
    host = root;
    if (!host) { SNWriteLog(@"导出失败：找不到可弹出的页面"); return; }
    UIActivityViewController *av = [[UIActivityViewController alloc] initWithActivityItems:items
                                                                    applicationActivities:nil];
    av.popoverPresentationController.sourceView = self.exportBtn ?: self.panel;
    av.popoverPresentationController.sourceRect = (self.exportBtn ?: self.panel).bounds;
    [host presentViewController:av animated:YES completion:nil];
    SNWriteLog([NSString stringWithFormat:@"导出日志：%lu 条页面图鉴 + 完整运行日志（选「存储到文件」或「拷贝」发我）",
                (unsigned long)book.count]);
}

- (void)loadPageBook {
    NSData *d = [NSData dataWithContentsOfFile:SNPageBookPath()];
    if (d) {
        NSArray *arr = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if ([arr isKindOfClass:[NSArray class]]) {
            self.pageBook = [arr mutableCopy];
            return;
        }
    }
    self.pageBook = [NSMutableArray array];
}

- (void)savePageBook {
    NSArray *book = self.pageBook ?: @[];
    NSData *d = [NSJSONSerialization dataWithJSONObject:book options:0 error:nil];
    [d writeToFile:SNPageBookPath() atomically:YES];
}

- (void)toggleCollectMode {
    self.collectMode = !self.collectMode;
    NSString *title = self.collectMode
        ? @"页面采集：开（随便玩，正在记录每个界面）"
        : @"页面采集：关（打开后随便玩，自动记录每个界面）";
    [self.collectBtn setTitle:title forState:UIControlStateNormal];
    self.collectBtn.backgroundColor = self.collectMode
        ? [UIColor colorWithRed:0.78 green:0.92 blue:0.84 alpha:1]
        : [UIColor colorWithRed:0.86 green:0.95 blue:0.90 alpha:1];
    if (self.collectMode) {
        [self loadPageBook];
        SNWriteLog(@"【页面采集已开启】自动运行照常进行，同时每 2 秒顺带记一屏：有哪些文字、按钮和坐标（采集不再中断自动开播）");
    } else {
        SNWriteLog([NSString stringWithFormat:@"【页面采集已关闭】共记录 %lu 个不同界面，已存页面图鉴",
                    (unsigned long)self.pageBook.count]);
    }
}

// 触摸透视开关：记录真实手指触摸的完整底细（命中链/手势/状态），一次点击定位点击方式
- (void)toggleTouchSpyMode {
    self.touchSpyMode = !self.touchSpyMode;
    [self.spyBtn setTitle:self.touchSpyMode ? @"触摸透视：开" : @"触摸透视：关"
                 forState:UIControlStateNormal];
    self.spyBtn.backgroundColor = self.touchSpyMode
        ? [UIColor colorWithRed:0.78 green:0.92 blue:0.84 alpha:1]
        : [UIColor colorWithRed:0.86 green:0.95 blue:0.90 alpha:1];
    SNWriteLog(self.touchSpyMode
        ? @"【触摸透视已开启】现在用手指点一次卡住的按钮（如「添加商品」），真实触摸命中的 view、手势、状态都会写进日志，发给我即可一次定位"
        : @"【触摸透视已关闭】");
    if (self.touchSpyMode) {
        // 自检：确认 sendEvent 钩子能抓到真实触摸，避免「开了没记录」看不到原因
        SNWriteLog(@"【触摸透视自检】钩子已就绪，请随手点一下屏幕，若出现「触摸透视[按下]」即表示工作正常");
    }
}

// 触摸透视记录：真实触摸的命中 view、向上父链、每层挂着的手势及状态（只读不改）
// after=NO：%orig 前记命中链与按下/抬起；after=YES：%orig 后记谁接走了这次点击。
- (void)spyLogTouch:(UITouch *)t phase:(UITouchPhase)ph afterEvent:(BOOL)after {
    UIView *v = t.view;
    UIWindow *win = t.window;
    if (!v || !win) {
        if (!after) SNWriteLog(@"触摸透视: 该触摸无 view/window，跳过");
        return;
    }
    NSString *phStr = (ph == UITouchPhaseBegan) ? @"按下" :
                      (ph == UITouchPhaseEnded) ? @"抬起" : @"其他";
    if (!after) {
        NSMutableString *s = [NSMutableString stringWithFormat:
            @"触摸透视[%@] 坐标 %@ 命中 %@\n",
            phStr, NSStringFromCGPoint([t locationInView:win]), NSStringFromClass(v.class)];
        UIView *c = v;
        int depth = 0;
        while (c && depth < 8) {
            [s appendFormat:@"  L%d %@ frame=%@\n", depth, NSStringFromClass(c.class),
                NSStringFromCGRect(c.frame)];
            for (UIGestureRecognizer *g in c.gestureRecognizers) {
                [s appendFormat:@"      ↳手势 %@ enabled=%d state=%ld\n",
                    NSStringFromClass(g.class), g.enabled ? 1 : 0, (long)g.state];
            }
            c = c.superview;
            depth++;
        }
        SNWriteLog(s);
        return;
    }
    // %orig 后：看手势最终状态，哪个识别器把这次点击接走了
    if (ph != UITouchPhaseEnded) return;
    NSMutableString *s = [NSMutableString stringWithFormat:
        @"触摸透视[抬起后] 坐标 %@ 命中 %@\n",
        NSStringFromCGPoint([t locationInView:win]), NSStringFromClass(v.class)];
    UIView *c = v;
    int depth = 0;
    BOOL any = NO;
    while (c && depth < 8) {
        for (UIGestureRecognizer *g in c.gestureRecognizers) {
            if (g.state == UIGestureRecognizerStateEnded ||
                g.state == UIGestureRecognizerStateChanged) {
                [s appendFormat:@"  ★ %@ 触发成功(state=%ld) on %@\n",
                    NSStringFromClass(g.class), (long)g.state, NSStringFromClass(c.class)];
                any = YES;
            }
        }
        c = c.superview;
        depth++;
    }
    if (!any) [s appendString:@"  （本次无手势识别器触发）\n"];
    SNWriteLog(s);
}

// 页面阶段识别：按当前屏幕文字判断处于开播链路哪一阶段（与历史 flag 无关，
// 因此你手动点了任何一步、或页面跳转顺序和预期不同，程序下一轮都能自动认出来并接上）。
// 1=拍摄页 2=开播准备页 3=企业抽屉 4=选择直播商品 5=添加商品页
// 6=直播商品组合 7=结果页(已加入直播) 8=商品已加好待开播 9=直播间
- (NSInteger)snDetectStage:(NSString *)joined items:(NSArray<NSDictionary *> *)items {
    if ([self isLiveRoomScreen:joined]) return 9;
    if ([self text:joined containsAny:@[@"已加入直播", @"件商品已加入", @"商品已下架"]]) return 7;
    if ([self text:joined containsAny:@[@"直播商品组合", @"全部添加", @"LIVE product set", @"Add all"]]) return 6;
    if ([self text:joined containsAny:@[@"直播商品集"]]) return 5;
    // v1229：真正的「企业抽屉」只有「添加游戏」是独占词，且必然伴随开播准备页特征
    // （渐进式直播奖励/翻转/美颜/添加标题）。个人主页、TikTok Shop 达人中心同样含
    // 「TikTok Shop」字样，但绝不含「添加游戏」——旧版只凭「TikTok Shop」就把它们
    // 误判成企业抽屉，反复点进达人中心，是「迷路打转」的根源。
    if ([self text:joined containsAny:@[@"添加游戏"]] ||
        ([self text:joined containsAny:@[@"TikTok Shop"]] &&
         [self text:joined containsAny:@[@"渐进式直播奖励", @"添加标题", @"直播目标", @"翻转", @"美颜"]])) return 3;
    if ([self text:joined containsAny:@[@"选择直播商品", @"一口价", @"通过一口价发品"]]) return 4;
    if ([self text:joined containsAny:@[@"开启直播", @"开始直播", @"渐进式直播奖励",
                                        @"添加标题", @"直播目标", @"LIVE Manager"]]) {
        return self.didAddGoods ? 8 : 2;
    }
    if ([self text:joined containsAny:@[@"相机", @"创作", @"添加音乐"]]) return 1;
    (void)items;
    return 0;
}

// 页面指纹匹配：用识别到的词集合与页面库求重合度，返回「页面#N 名字」；认不出则新建页面
- (NSString *)matchPageForText:(NSString *)joined
                         items:(NSArray<NSDictionary *> *)items
                          size:(CGSize)size {
    (void)size;
    NSArray *sep = [joined componentsSeparatedByString:@" | "];
    NSMutableSet *cur = [NSMutableSet set];
    for (NSString *s in sep) {
        NSString *t = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (t.length >= 1) [cur addObject:t];
    }
    if (!cur.count) return @"(空屏)";

    NSInteger bestIdx = -1;
    double bestScore = 0;
    for (NSInteger i = 0; i < (NSInteger)self.pageBook.count; i++) {
        NSSet *known = [NSSet setWithArray:self.pageBook[i][@"words"] ?: @[]];
        NSMutableSet *inter = [cur mutableCopy];
        [inter intersectSet:known];
        NSMutableSet *uni = [cur mutableCopy];
        [uni unionSet:known];
        double score = uni.count ? (double)inter.count / (double)uni.count : 0;
        if (score > bestScore) { bestScore = score; bestIdx = i; }
    }
    if (bestIdx >= 0 && bestScore >= 0.45) {
        NSMutableDictionary *p = [self.pageBook[bestIdx] mutableCopy];
        NSInteger cnt = [p[@"count"] integerValue] + 1;
        p[@"count"] = @(cnt);
        self.pageBook[bestIdx] = p;
        if (cnt % 5 == 0) [self savePageBook];   // 低频存盘，避免每轮写磁盘
        return [NSString stringWithFormat:@"页面#%ld %@（重合%.0f%%）",
                (long)bestIdx + 1, p[@"name"], bestScore * 100];
    }
    // 新页面：名字取前 3 个最短且非纯数字的识别词，最具辨识度
    NSMutableArray *cand = [NSMutableArray arrayWithArray:cur.allObjects];
    [cand sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return a.length < b.length ? NSOrderedAscending : (a.length > b.length ? NSOrderedDescending : NSOrderedAscending);
    }];
    NSMutableArray *nameParts = [NSMutableArray array];
    for (NSString *t in cand) {
        if (t.length < 2) continue;
        [nameParts addObject:t];
        if (nameParts.count >= 3) break;
    }
    if (!nameParts.count) [nameParts addObjectsFromArray:[cand subarrayWithRange:NSMakeRange(0, MIN(2, cand.count))]];
    NSString *name = [nameParts componentsJoinedByString:@"/"];
    NSMutableArray *buttons = [NSMutableArray array];
    for (NSDictionary *it in items) {
        NSString *t = it[@"text"];
        CGRect norm = [it[@"box"] CGRectValue];
        CGFloat cx = norm.origin.x + norm.size.width * 0.5;
        CGFloat cy = 1.0f - norm.origin.y - norm.size.height * 0.5;
        [buttons addObject:@{ @"text": t, @"x": @(cx), @"y": @(cy) }];
    }
    [self.pageBook addObject:@{
        @"name": name,
        @"words": cur.allObjects,
        @"buttons": buttons,
        @"count": @1
    }];
    [self savePageBook];
    SNWriteLog([NSString stringWithFormat:@"【新页面 #%lu】%@｜按钮(%lu): %@",
                (unsigned long)self.pageBook.count, name, (unsigned long)buttons.count, joined]);
    return [NSString stringWithFormat:@"页面#%lu %@（新）", (unsigned long)self.pageBook.count, name];
}

// 采集模式：只记录不点击，把当前屏登記进页面库并写一条清晰日志
- (void)recordCollectPageWithItems:(NSArray<NSDictionary *> *)items
                              text:(NSString *)joined
                              size:(CGSize)size {
    (void)size;
    // 从 items 自行拼接（采集模式调用时不依赖外部 text），并过滤浮层自身词
    NSMutableArray *texts = [NSMutableArray array];
    NSArray *overlayWords = @[@"[SN]", @"页面采集", @"点这里", @"自动关播", @"倒计时",
                              @"重新启用", @"执行中", @"已因违规", @"设置自动", @"运行日志",
                              @"导出日志", @"清空日志", @"一键开播", @"立即测识别", @"查看运行日志",
                              @"距下次开播", @"距开播", @"自动开播中", @"即将开播", @"即将循环开播"];
    NSMutableArray *clean = [NSMutableArray array];
    for (NSDictionary *it in items) {
        NSString *t = it[@"text"];
        BOOL selfWord = NO;
        for (NSString *w in overlayWords) { if ([t containsString:w]) { selfWord = YES; break; } }
        if (!selfWord) { [clean addObject:it]; [texts addObject:t]; }
    }
    items = clean;
    joined = texts.count ? [texts componentsJoinedByString:@" | "] : @"(无文字)";
    NSString *info = [self matchPageForText:joined items:items size:size];
    self.lastPageInfo = info;
    // 同一屏不重复刷日志
    if (![joined isEqualToString:self.lastLoggedOcr]) {
        self.lastLoggedOcr = joined;
        SNWriteLog([@"【采集】" stringByAppendingString:info]);
        // 把每个按钮的归一化坐标也列出来，方便后续自动寻点
        NSMutableArray *parts = [NSMutableArray array];
        for (NSDictionary *it in items) {
            NSString *t = it[@"text"];
            CGRect norm = [it[@"box"] CGRectValue];
            CGFloat cx = norm.origin.x + norm.size.width * 0.5;
            CGFloat cy = 1.0f - norm.origin.y - norm.size.height * 0.5;
            [parts addObject:[NSString stringWithFormat:@"%@(%.2f,%.2f)", t, cx, cy]];
        }
        if (parts.count) {
            SNWriteLog([@"  按钮坐标: " stringByAppendingString:[parts componentsJoinedByString:@" | "]]);
        }
    }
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
    NSString *tag = kSNTestMode ? @"【测试版】" : @"";
    if (self.stoppedByUser) return @"已手动停止全部功能\n点「▶ 一键开播」重新开始";
    if (self.fused) return [NSString stringWithFormat:@"%@违规中 · 循环停止\n点「一键开播」重新开始", tag];
    NSDate *now = [NSDate date];
    if (self.pendingOpenDate) {
        NSTimeInterval remain = [self.pendingOpenDate timeIntervalSinceDate:now];
        return [NSString stringWithFormat:@"%@%.0f 秒后进入开播…", tag, remain > 0 ? ceil(remain) : 0];
    }
    // 状态必须由「真实流程」驱动，绝不按时间推算误报
    if (self.adaptiveMode) {
        return [NSString stringWithFormat:@"%@正在自动开播…(循环剩%ld次)\n当前:%@",
                tag, (long)self.loopLeft, self.lastRuleTag ?: @"等待识别"];
    }
    if (self.explainPhase > 0) {
        // 不显示固定讲解时长，只显示距下次讲解的倒计时
        NSString *cd = @"";
        if (self.nextExplainDate) {
            NSTimeInterval er = [self.nextExplainDate timeIntervalSinceDate:now];
            if (er > 0) cd = [NSString stringWithFormat:@"\n下次讲解倒计时 %@", [self formatRemain:er]];
        }
        return [NSString stringWithFormat:@"%@商品讲解中\n%@%@",
                tag, self.explainStatus ?: @"准备中", cd];
    }
    if (self.chain.count > 0) {
        NSString *step = self.stepIndex < self.chain.count ? self.chain[self.stepIndex][@"name"] : @"";
        return [NSString stringWithFormat:@"%@正在下播… (%ld/%lu)\n%@",
            tag, (long)self.stepIndex + 1, (unsigned long)self.chain.count, step];
    }
    if (self.nextIsClose) {
        NSTimeInterval remain = self.nextFireDate ? [self.nextFireDate timeIntervalSinceDate:now] : 0;
        if (remain > 0) {
            // 显示本轮锁定的具体下播分钟数（不显示「随机」字样）+ 倒计时
            return [NSString stringWithFormat:@"%@直播中 · 本轮%.0f分下播(剩%ld次)\n倒计时 %@",
                tag, self.nextCloseMin, (long)self.loopLeft, [self formatRemain:remain]];
        }
        return [NSString stringWithFormat:@"%@准备下播…", tag];
    }
    // 下播完成、等待（测试版 30 秒 / 正式版 1~3 分）重开
    if (self.loopLeft > 0 && self.nextFireDate) {
        NSTimeInterval remain = [self.nextFireDate timeIntervalSinceDate:now];
        if (remain > 0) {
            return [NSString stringWithFormat:@"%@循环开播倒计时(剩%ld次)\n%@",
                tag, (long)self.loopLeft, [self formatRemain:remain]];
        }
        return @"即将循环开播…";
    }
    return @"已停止\n点「▶ 一键开播」再次开始";
}

// v1246：收起态横条只显示数字——
//   直播中显示「下1.46.03」(下 + 时.分.秒)，其它一切状态只显示倒计时秒数(纯数字)，
//   不显示版本号/「测」/「SN待机」/「点此开播」/「直播中」等任何文字，靠左上避免与其它插件重叠。
- (NSString *)miniStatusText {
    NSDate *now = [NSDate date];
    // 直播中：距下播倒计时 → 「下1.46.03」
    if (self.nextIsClose && self.nextFireDate) {
        NSTimeInterval remain = [self.nextFireDate timeIntervalSinceDate:now];
        if (remain < 0) remain = 0;
        long total = (long)ceil(remain);
        long hh = total / 3600;
        long mm = (total % 3600) / 60;
        long ss = total % 60;
        return [NSString stringWithFormat:@"下%ld.%02ld.%02ld", hh, mm, ss];
    }
    // 其余所有状态（待机/即将开播/自动中/讲解中/下播中/待开播/停止/熔断）：
    //   只显示距下一次开播(或重开)的倒计时秒数，纯数字，没有目标就显示 0
    NSDate *target = self.pendingOpenDate ?: (self.loopLeft > 0 ? self.nextFireDate : nil);
    NSTimeInterval remain = target ? [target timeIntervalSinceDate:now] : 0;
    if (remain < 0) remain = 0;
    return [NSString stringWithFormat:@"%ld", (long)ceil(remain)];
}

// 每秒刷新胶囊浮条文字与自适应宽度（心跳里调用，纯 UI，不抓屏不 OCR）
- (void)refreshMiniBar {
    if (!self.iconBtn || self.iconBtn.hidden) return;
    // v1246：横条只显示秒数或「下1.46.03」，绝不显示版本号/测字/状态文字；
    //   仅重复注入多个 dylib 时暂打「⚠N份」标红提示，正常只有纯数字，宽约 40~76，靠左上。
    NSInteger dc = SNSimnoteDylibCount();
    NSString *prefix = dc > 1
        ? [NSString stringWithFormat:@"⚠%ld份 ", (long)dc]
        : @"";
    NSString *txt = [prefix stringByAppendingString:[self miniStatusText]];
    if (![txt isEqualToString:[self.iconBtn titleForState:UIControlStateNormal]]) {
        [self.iconBtn setTitle:txt forState:UIControlStateNormal];
    }
    CGFloat bw = [txt sizeWithAttributes:@{NSFontAttributeName: self.iconBtn.titleLabel.font}].width + 14;
    if (bw < 38) bw = 38;
    if (bw > 78) bw = 78;
    UIView *sup = self.iconBtn.superview;
    CGFloat w = sup ? sup.bounds.size.width : [UIScreen mainScreen].bounds.size.width;
    CGFloat h = sup ? sup.bounds.size.height : [UIScreen mainScreen].bounds.size.height;
    self.iconBtn.frame = SNMiniBarFrame(w, h, bw);
    // 重复注入 / 熔断 红色，运行中绿色，其余黑色，一眼分辨程序死活与是否装对
    if (dc > 1 || self.fused) {
        self.iconBtn.backgroundColor = [[UIColor colorWithRed:0.85 green:0.20 blue:0.20 alpha:1] colorWithAlphaComponent:0.82];
    } else if (self.pendingOpenDate || self.adaptiveMode || self.explainPhase > 0 ||
               self.chain.count > 0 || self.nextFireDate) {
        self.iconBtn.backgroundColor = [[UIColor colorWithRed:0.10 green:0.55 blue:0.30 alpha:1] colorWithAlphaComponent:0.78];
    } else {
        self.iconBtn.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.58];
    }
}

- (void)refreshPanelInfo {
    [self refreshMiniBar];
    self.statusLabel.text = [self stateLine];
    if (self.fused) {
        self.statusLabel.textColor = [UIColor colorWithRed:0.85 green:0.20 blue:0.20 alpha:1];
        self.statusLabel.backgroundColor = [UIColor colorWithRed:1 green:0.94 blue:0.94 alpha:1];
    } else {
        self.statusLabel.textColor = [UIColor colorWithRed:0.12 green:0.52 blue:0.28 alpha:1];
        self.statusLabel.backgroundColor = [UIColor colorWithRed:0.96 green:0.98 blue:0.96 alpha:1];
    }
    // 「一键开播」始终可用：未开始时启动开播，熔断时点它即重新启用
    self.saveBtn.hidden = NO;
    self.reenableBtn.hidden = YES;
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
    NSString *page = self.lastPageInfo ?: @"(未匹配页面)";
    self.diagLabel.text = [NSString stringWithFormat:@"页面:%@\n识别:%@\n点击:%@", page, ocr, tap];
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

// v1244：长按浮条循环切换角落（左上→右上→左下→右下），避开其它插件悬浮球
- (void)miniBarLongPressed:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    snLongPressFired = YES;
    NSInteger c = (SNMiniBarCorner() + 1) % 4;
    [NSUserDefaults.standardUserDefaults setInteger:c forKey:kSNMiniBarPosKey];
    [NSUserDefaults.standardUserDefaults synchronize];
    [self refreshMiniBar];
    NSArray *names = @[@"左上", @"右上", @"左下", @"右下"];
    SNWriteLog([NSString stringWithFormat:@"【v1244 浮条移位】长按已把倒计时浮条移到「%@」角，避开其它插件悬浮球；再长按可继续换角", names[c]]);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        snLongPressFired = NO;
    });
}

- (void)togglePanel {
    if (snLongPressFired) return;   // v1244：长按移位后松手不误开面板
    [self ensureOverlay];
    BOOL willOpen = self.panel.hidden;
    self.panel.hidden = !willOpen;
    self.iconBtn.hidden = willOpen;
    if (willOpen) {
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        double hour = [d doubleForKey:kSNCloseHourKey];
        self.closeHourField.text = hour > 0 ? [NSString stringWithFormat:@"%g", hour] : @"3";
        double cm = [d doubleForKey:kSNCloseMinKey];
        self.closeField.text = cm > 0 ? [NSString stringWithFormat:@"%g", cm] : @"";
        double rw = [d doubleForKey:kSNReopenMinKey];
        self.reopenField.text = rw > 0 ? [NSString stringWithFormat:@"%g", rw] : @"";
        self.loopField.text = [NSString stringWithFormat:@"%ld", (long)self.loopLeft];
        [self refreshPanelInfo];
    } else {
        [self dismissKeyboard];
        [self refreshMiniBar];
    }
}

- (void)closePanel {
    self.panel.hidden = YES;
    self.iconBtn.hidden = NO;
    [self dismissKeyboard];
    [self refreshMiniBar];
}

// 用户点「■ 停止全部」：一次性关掉所有功能（定时/循环/开播/下播/讲解/违规检测/采集/透视/计时器），
// 只保留右上角浮条显示「已手动停止」，再点「▶ 一键开播」才会重新开始。
- (void)stopAll {
    // 保留心跳 timer 仅用于刷新「已手动停止」浮条，绝不 OCR/不点击/不动作；
    // 这样点「▶ 一键开播」只需清 stoppedByUser 即可立即恢复，且不重复打启动日志。
    self.stoppedByUser = YES;
    [NSUserDefaults.standardUserDefaults setBool:NO forKey:kSNAutoResumeKey];  // v1240：手动停止后重进不自动开播
    [NSUserDefaults.standardUserDefaults synchronize];
    self.fused = NO;
    self.fuseAfterClose = NO;
    self.chain = nil;
    self.adaptiveMode = NO;
    self.pendingOpenDate = nil;
    self.nextFireDate = nil;
    self.nextExplainDate = nil;
    self.explainPhase = 0;
    self.explainEnterTime = nil;
    self.nextIsClose = NO;
    self.collectMode = NO;
    self.touchSpyMode = NO;
    self.adaptiveFlags = [NSMutableSet set];
    self.ruleLastRun = [NSMutableDictionary dictionary];
    [self resetExplainState];
    [self dismissKeyboard];
    SNWriteLog(@"【■ 已手动停止全部功能】定时/循环/开播/下播/讲解/违规检测/采集/透视已全部停机，点「▶ 一键开播」重新开始");
    [self refreshPanelInfo];
    [self refreshMiniBar];
}

// 点「▶ 一键开播」：保存设置（下播小时/分、重开等待、循环次数），清除熔断，启动自适应开播
// 引擎按屏幕文字自动加商品 → 检查商品序号 → 点完成 → 点开启直播；开播成功后锁定时长并倒计时下播
- (void)startOneClickOpen {
    double hour = [self.closeHourField.text doubleValue];
    double cmin = [self.closeField.text doubleValue];   // 0 = 随机 40~49
    double rmin = [self.reopenField.text doubleValue];  // 0 = 随机 1~3
    NSInteger loops = self.loopField.text.length ? [self.loopField.text integerValue] : kSNDefaultLoopCount;
    if (loops <= 0) loops = kSNDefaultLoopCount;
    if (hour < 0) hour = kSNDefaultCloseHour;
    if (hour == 0 && cmin <= 0) hour = kSNDefaultCloseHour;  // 全空也按默认 3 小时

    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d setDouble:hour forKey:kSNCloseHourKey];
    [d setDouble:cmin forKey:kSNCloseMinKey];
    [d setDouble:rmin forKey:kSNReopenMinKey];
    [d setBool:NO forKey:kSNFusedKey];
    [d setBool:YES forKey:kSNAutoResumeKey];   // v1240：记住「正在一键开播」，TikTok 被关掉重进后自动续播
    [d synchronize];

    self.fused = NO;
    self.stoppedByUser = NO;   // 重新开播，清除此前的手动停止
    self.fuseAfterClose = NO;
    self.chain = nil;
    self.adaptiveMode = NO;
    self.adaptiveFlags = [NSMutableSet set];
    self.didAddGoods = NO;
    self.snStage = 0;
    self.ruleLastRun = [NSMutableDictionary dictionary];
    self.loopLeft = loops;
    self.nextCloseMin = 0;   // 开播成功时再锁定真实下播分钟（含随机）
    self.nextReopenMin = 0;
    self.nextFireDate = nil;
    self.nextIsClose = YES;
    self.cycleStart = [NSDate date];
    self.lastViolationScan = [NSDate date];
    [self resetExplainState];
    [self dismissKeyboard];
    if (kSNTestMode) {
        // 测试版：点「一键开播」后延迟 10 秒再进入开播（防连续操作卡）
        self.pendingOpenDate = [[NSDate date] dateByAddingTimeInterval:kSNOpenDelay];
        SNWriteLog([NSString stringWithFormat:@"【v1249 一键开播】%.0f 秒后进入开播；每轮随机 %.0f~%.0f 分钟(1小时30分~2小时50分)下播；下播后 %.0f 秒循环重开；讲解每 %.0f 秒一次",
                    kSNOpenDelay, kSNCloseMinLo, kSNCloseMinHi, kSNTestReopenSec, kSNTestExplainGap]);
    } else {
        self.pendingOpenDate = nil;
        [self startAdaptiveReopen];
        SNWriteLog([NSString stringWithFormat:@"【一键开播·正式版】下播 %.0f 小时+%.0f 分钟(0=随机40-49)、下播后 %.0f 分(0=随机1-3)重开、循环 %ld 次、讲解每30~60分随机",
                    hour, cmin, rmin, (long)loops]);
    }
    // 重新拉起心跳 timer（stopAll 会销毁它；scheduleScan 内部有防重复保护）
    [self scheduleScan];
    // 用户要求：点一键开播后立即自动关掉面板窗口，只留右上角常驻倒计时胶囊，不挡直播
    [self closePanel];
    [self refreshMiniBar];
}

- (void)reenableAutomation {
    // 熔断后重新启用 = 按当前面板设置重新走「一键开播」
    [self startOneClickOpen];
}

#pragma mark - 阶段链定义

- (NSArray<NSDictionary *> *)closeChain {
    // 关播：电源 → 确认结束 → 关总结页 → 回主页点+
    // 所有文字条件都用「中/英/泰」三语，无论 TikTok 显示哪种语言都能认
    // 只放「按钮专属词」，绝不能放「结束直播/结束」这种会出现在弹窗标题里的词，
    // 否则会点到「结束直播？分享你的直播…」这行标题上，而不是「立即结束」按钮。
    NSArray *endNow = SNWords(@[@"จบตอนนี้"], @[@"立即结束", @"现在结束", @"马上结束"], @[@"End now"]);
    NSArray *endDlg = SNWords(@[@"จบ LIVE หรือไม่"], @[@"结束直播", @"确定要结束"], @[@"End LIVE"]);
    // v1237：下播后可能出现的两类屏都要在这一步清掉，否则循环重开必卡：
    //   ①「直播中心」总结页（太棒了/直播总结/数据）→ 点左上 X；
    //   ②「新成就已解锁 / 你的直播，成就 / 你的直播总时长 / 此刻！」全屏激励弹窗
    //     （GBLAnchorFinishIncentiveAchievmentsView，只有底部「关闭」、左上无 X）。
    //     旧版 wait 词表不含它 → 干等 45 秒超时跳过，弹窗一直模态挡住后续所有点击。
    NSMutableArray *summary = [SNWords(@[@"เยี่ยมมาก"], @[@"直播总结", @"太棒了", @"完成", @"数据"], @[@"LIVE summary", @"Great", @"Summary"]) mutableCopy];
    [summary addObjectsFromArray:SNAchievementWords()];
    [summary addObjectsFromArray:SNLiveCenterSummaryWords()];
    return @[
        @{ @"name": @"点右上电源", @"tapPoint": [NSValue valueWithCGPoint:kSNPointPower],
           @"avoid": endDlg },
        // 主路径：OCR 识别结束按钮文字点命中框中心（弹窗挪动也能自适应）；
        // 认不出时才用实测坐标兜底，绝不放弃识别
        @{ @"name": @"确认结束直播",
           @"tapKeyword": endNow,
           @"fallbackPoint": [NSValue valueWithCGPoint:kSNPointEndNow] },
        // v1237：先按 OCR 点「关闭/知道了」（成就弹窗只有这个按钮），没有再点左上 X（总结页）
        @{ @"name": @"关闭总结页", @"wait": summary, @"modalClose": @YES,
           @"tapPoint": [NSValue valueWithCGPoint:kSNPointCloseX] },
        @{ @"name": @"回主页点+", @"avoid": SNWords(nil, @[@"结束直播", @"现在结束"], @[@"End now"]),
           @"tapPoint": [NSValue valueWithCGPoint:kSNPointPlus] }
    ];
}

// 自适应规则表：不记步数，每轮看当前屏幕文字判断在哪个页面，命中即执行对应动作。
// 优先级从高到低：条件弹窗 → 各页面动作 → 兜底关 X/<。
// 字段：
//   when          命中任一（all=YES 则全部命中）才认为在本页
//   tapKeyword    OCR 命中文字框点击（可数组，优先最短）；可配 tapX/minY/maxY
//   closeSymbol   优先找屏幕上的 X 或 < 符号点击
//   tapPoint      固定坐标兜底（上面都没命中时用）
//   tag           防重复冷却标识；requireFlag/forbidFlag 状态条件；flagSet/flagClear 执行后改状态
//   finish        YES=这是最后一步「开启直播」，点完重开流程完成
- (NSArray<NSDictionary *> *)adaptiveRules {
    NSValue *pCloseX   = [NSValue valueWithCGPoint:kSNPointCloseX];
    NSValue *pPlus     = [NSValue valueWithCGPoint:kSNPointPlus];
    NSValue *pBack     = [NSValue valueWithCGPoint:kSNPointBack];
    return @[
        // 1) 条件弹窗（不固定，出现就点 X，没出现就自动跳过）
        @{ @"name": @"关优惠券弹窗", @"tag": @"coupon_x", @"cooldown": @6,
           @"when": @[@"创建直播送好礼优惠券", @"送好礼优惠券", @"优惠券作为送好礼"],
           @"closeSymbol": @YES, @"tapPoint": [NSValue valueWithCGPoint:CGPointMake(0.69, 0.46)] },
        @{ @"name": @"关直播竞拍弹窗", @"tag": @"auction_x", @"cooldown": @6,
           @"when": @[@"直播竞拍", @"试试直播拍卖", @"更高成交价"],
           @"closeSymbol": @YES, @"tapPoint": [NSValue valueWithCGPoint:CGPointMake(0.78, 0.18)] },

        // 2) 总结页「太棒了」→ 点左上 X
        @{ @"name": @"关总结页太棒了", @"tag": @"summary_x", @"cooldown": @6,
           @"when": @[@"太棒了"],
           @"closeSymbol": @YES, @"tapPoint": pCloseX },

        // 3) 主页 → 点中间 +
        // 真机截图：个人主页底部「首页 商城 + 收件箱 主页」，只有「首页」没有「推荐」，
        // 之前 all=YES 要求「首页+推荐」同时出现导致永远点不了 +。改为命中「首页」即可。
        // v1229：达人中心底部也有「首页 商品 视频 成长」、相册有「全部 视频 照片」，
        // 若只凭「首页」就点底部 +，会在达人中心/相册里连点无效坐标打转。
        // 主页真特征：底部「首页 商城 收件箱 主页」或「关注/粉丝/赞」个人资料区。
        @{ @"name": @"主页点+", @"tag": @"home_plus", @"cooldown": @6,
           @"when": @[@"首页", @"推荐"],
           @"forbidWhen": @[@"达人中心", @"选品广场", @"你的商店", @"达人活动", @"管理商品",
                            @"最近项目", @"照片", @"实况", @"成长"],
           @"tapPoint": pPlus },

        // 4) 拍摄页「相机 创作 直播」→ 点底部「直播」标签
        // 真机截图：拍摄页底部「相机 创作 直播」，顶部「添加音乐」；
        // 开播准备页顶部「渐进式直播奖励」也含「直播」二字，必须用 forbidWhen 排除，
        // 否则会把开播准备页点回拍摄页来回跳。定位用 OCR「直播」框中心/实测坐标。
        @{ @"name": @"拍摄页点直播", @"tag": @"shoot_live", @"cooldown": @3,
           @"when": @[@"直播"],
           @"forbidWhen": @[@"渐进式直播奖励", @"开启直播", @"直播目标", @"粉丝团", @"添加标题"],
           @"liveTab": @YES,
           @"tapPoint": [NSValue valueWithCGPoint:CGPointMake(0.830, 0.921)] },

        // 5) 企业抽屉 → 点 TikTok Shop（排在「点企业」前，避免混淆）
        // v1229：企业抽屉的独占特征是「添加游戏」，或「TikTok Shop」+ 开播准备页特征词；
        // 个人主页/达人中心也含「TikTok Shop」但绝不是企业抽屉，必须排除，
        // 否则点主页/达人中心里的「TikTok Shop」入口会跳进达人中心越走越偏。
        @{ @"name": @"点TikTok Shop", @"tag": @"tiktok_shop", @"cooldown": @6,
           @"when": @[@"TikTok Shop", @"添加游戏"],
           @"requireAny": @[@"添加游戏", @"渐进式直播奖励", @"添加标题", @"直播目标", @"翻转", @"美颜"],
           @"forbidWhen": @[@"达人中心", @"选品广场", @"你的商店", @"达人活动", @"管理商品",
                            @"收件箱", @"最近项目", @"照片", @"实况"],
           @"tapKeyword": @[@"TikTok Shop"] },

        // 6) 开播准备页 → 点「商店 / 企业」（图2/图4 图标区第二行最右，进入企业抽屉选 TikTok Shop）
        // v1232：2252 图鉴证实「商店」按钮 y 会随布局在 0.551 与 0.632 之间漂移
        //        （页面#10~#17 商店 y=0.632，页面#18/#19 商店 y=0.551），
        //        旧版写死 (0.86,0.55) 导致 22:50~22:51 连点 9 次全点空、商店点不到。
        //        改为 tapKeyword 按 OCR 动态命中「商店/企业」按钮坐标（限制在右侧图标区 minY 0.45~0.72），
        //        OCR 没认出时才回退固定兜底点 (0.86,0.60)（0.55 与 0.632 的中点）。
        //        when 用开播准备页的稳定特征词（翻转/美颜/特效/添加标题/直播目标等），
        //        排除企业抽屉页(TikTok Shop/添加游戏)、主首页(商城/推荐/首页)与已加商品状态。
        // v1234：0042 日志证实 21:41:37 OCR 把「商店」拆成单字「商」「店」，tapKeyword 未命中整词
        //        而回退到 (0.86,0.60)，恰点到旁边的「推/直播推广」入口误进付费投流页(出现"付款中")。
        //        修法：①tapKeyword 补「商」「店」单字（hitKeyword 命中即取该单字框，正好是商店图标），
        //        ②forbidWhen 排除付费推广页特征词，③兜底坐标从 (0.86,0.60) 上移到 (0.86,0.55)
        //        （0.551 实测位，避开 y 更低的「推」入口；命中整词/单字时不走兜底）。
        @{ @"name": @"点企业", @"tag": @"enterprise", @"cooldown": @6,
           @"when": @[@"企业", @"企", @"合作伙伴", @"翻转", @"美颜", @"特效", @"添加标题", @"直播目标", @"LIVE Manager"],
           @"forbidWhen": @[@"TikTok Shop", @"添加游戏", @"商城", @"推荐", @"收件箱", @"你的商店",
                            @"直播推广", @"设置预算和期限", @"付款中", @"服务条款已更新"],
           @"forbidFlag": @"goodsAdded",
           @"tapKeyword": @[@"商店", @"企业", @"商", @"店"], @"tapX": @0.5, @"minY": @0.45, @"maxY": @0.72,
           @"tapPoint": [NSValue valueWithCGPoint:CGPointMake(0.86, 0.55)] },

        // 7) 「选择直播商品 / 一口价」页：商品卡没序号 1 2 3 4 = 没添加成功 → 点「添加商品」(含重新添加)
        @{ @"name": @"无商品→点添加商品", @"tag": @"choose_add", @"cooldown": @6,
           @"when": @[@"选择直播商品", @"通过一口价发品"],
           @"forbidSerial": @YES,
           @"tapKeyword": @[@"添加商品"], @"minY": @0.70,
           @"flagClear": @"goodsAdded" },

        // 8) 「添加商品」页 → 点顶部「直播商品集 (2)」
        // 真机截图：该行在 y≈0.155，之前 minY 0.20 把它排除了 → 点不到商品集。
        @{ @"name": @"点直播商品集", @"tag": @"goods_set", @"cooldown": @6,
           @"when": @[@"直播商品集"],
           @"tapKeyword": @[@"直播商品集"], @"minY": @0.10, @"maxY": @0.35 },

        // 9) 「直播商品组合」页 → 点第一个商品集左侧圆圈选中
        // 商品集名字是随机的，绝不能写死或作为识别依据；
        // 用 firstDot 按通用「件商品」行定位最靠上的第一个商品集，再点其左侧圆圈。
        // 1500 日志决定性对照：同页「点直播商品集」(98,134) 走通用引擎 tapAtPoint 成功
        // （打出「通用点击·驱动识别器成功: LynxTouchHandler state=3 + UITapGestureRecognizer state=3
        // on HybridLynxView」），而圆圈走 setDot 专用通道只发合成触摸、不驱动任何识别器→永远选不中。
        // 故圆圈改回走通用引擎（不再 setDot），坐标已对准圆圈本体 (43,137)，命中 18.67×18.67 UILynxView。
        @{ @"name": @"选商品集圆圈", @"tag": @"pick_dot", @"cooldown": @6,
           @"when": @[@"直播商品组合", @"LIVE product set"],
           @"forbidFlag": @"pickedSet",
           @"firstDot": @YES,
           @"flagSet": @"pickedSet" },

        // 10) 已选中商品集 → 点底部「全部添加」
        //     1214 成功那次「点全部添加」走的是策略3「驱动识别器成功 LynxTouchHandler」；
        //     1234 卡死是因为旧版点完清了 pickedSet，导致下一轮又回到规则9「选商品集圆圈」，
        //     两条规则 tag 交替，sameRuleTapCount 永远到不了2，策略轮换永不触发，
        //     一直停在无效的「策略0 sendEvent」，「全部添加」点不动。
        //     修复：点「全部添加」不清 pickedSet，让它连续执行以触发策略轮换；
        //     pickedSet 只在真正离开「直播商品组合」页(进入阶段6)时重置。
        @{ @"name": @"点全部添加", @"tag": @"add_all", @"cooldown": @6,
           @"when": @[@"全部添加", @"Add all"],
           @"requireFlag": @"pickedSet",
           @"tapKeyword": @[@"全部添加", @"Add all"], @"minY": @0.80 },

        // 11) 「结果 / 多少件商品已加入直播」页 → 点左上 <
        //     命中即视为商品已加好（didAddGoods 不可逆），此后绝不再返回去重加商品。
        @{ @"name": @"结果页点返回", @"tag": @"result_back", @"cooldown": @6,
           @"when": @[@"已加入直播", @"件商品已加入"],
           @"flagSet": @"didAddGoods", @"tapPoint": pBack },

        // 11.5) 结果页返回后回到「直播商品组合」页（商品已加好）→ 点左上 < 退回商品列表，
        //       这是「返回两次」的第二次；绝不再点「选商品集圆圈/全部添加」（此前就是在这里死循环）。
        @{ @"name": @"加好后从商品集返回", @"tag": @"after_add_back", @"cooldown": @6,
           @"when": @[@"直播商品组合", @"全部添加"],
           @"requireFlag": @"didAddGoods",
           @"tapPoint": pBack },

        // 12) 商品半屏「完成」：必须真正走完「全部添加→结果页确认」(didAddGoods=YES) 才点，
        //     v1225 修复：改为 requireFlag=didAddGoods，去掉 requireSerial（孤立的商品价格/数字会被
        //     误当成商品序号），并 forbidWhen 明确排除「0/150 已添加到直播」（0 件=还没加）。
        //     1546 日志就是在这里误点「完成」把「直播商品集」页打退回「选择直播商品」页的。
        @{ @"name": @"确认有商品→点完成", @"tag": @"goods_done", @"cooldown": @6,
           @"when": @[@"完成", @"选择直播商品", @"一口价"],
           @"forbidWhen": @[@"0/150", @"0 / 150", @"选择直播商品", @"通过一口价发品"],
           @"requireFlag": @"didAddGoods",
           @"tapKeyword": @[@"完成"], @"minY": @0.80,
           @"flagSet": @"goodsAdded" },

        // 13) 开播准备页 → 点红色「开播 / 开启直播」（商品加好后才点，避免提前开播）
        @{ @"name": @"点开播", @"tag": @"start_live", @"cooldown": @8,
           @"when": @[@"开启直播", @"开始直播", @"开播"],
           @"requireFlag": @"goodsAdded",
           @"tapKeyword": @[@"开启直播", @"开始直播", @"开播"], @"minY": @0.70,
           @"finish": @YES },

        // 14) 兜底：页面名字对不上时，找孤立的 X 或 < 点掉（冷却更长，避免乱点）
        //     排除开播准备页特征词，绝不能把刚进来的开播准备页 X 掉退回主页
        @{ @"name": @"兜底关X或返回", @"tag": @"fallback_close", @"cooldown": @8,
           @"when": @[],
           @"forbidWhen": @[@"翻转", @"美颜", @"特效", @"添加标题", @"直播目标", @"开启直播", @"LIVE Manager",
                            @"选择直播商品", @"一口价", @"渐进式直播奖励", @"直播商品组合", @"全部添加"],
           @"closeSymbol": @YES },
    ];
}

// 自适应执行：每轮 OCR 只命中并执行一条优先级最高的规则
- (void)runAdaptiveWithItems:(NSArray<NSDictionary *> *)items
                        text:(NSString *)joined
                        size:(CGSize)size {
    NSDate *now = [NSDate date];
    // 自动识别当前处于哪一页（用采集到的页面图鉴比对），显示到面板诊断行
    if (self.pageBook) self.lastPageInfo = [self matchPageForText:joined items:items size:size];

    // 【阶段自动跟随】每轮按当前屏幕文字识别阶段，与历史 flag 无关。
    // 这样你手动点了任何一步、或页面跳转顺序与预期不同，程序下一轮都能认出来并接上，
    // 不会再「走一步停一步 / 帮它按了也不会自己识别」。
    NSInteger stage = [self snDetectStage:joined items:items];
    BOOL goodsOnPanel = [self hasGoodsOnPickPanel:items joined:joined];  // 「一口价」页已有商品卡
    // 商品已加好的两种可靠信号：①「已加入直播」结果页；②「一口价」页出现价格/已售出件数。
    // 任一出现即不可逆锁定，此后绝不再点「＋添加商品/直播商品集/选圆圈/全部添加」。
    if ((stage == 7 || goodsOnPanel) && !self.didAddGoods) {
        self.didAddGoods = YES;
        self.goodsAdded = YES;
        [self.adaptiveFlags addObject:@"didAddGoods"];
        [self.adaptiveFlags addObject:@"goodsAdded"];
        SNWriteLog([NSString stringWithFormat:@"【阶段推进】%@ → 商品已加好，本轮锁定不再重复添加商品",
                    stage == 7 ? @"已看到「已加入直播」结果页" : @"「一口价」页已出现商品卡(价格/已售出)"]);
    }
    if (stage != self.snStage) {
        SNWriteLog([NSString stringWithFormat:@"【页面识别】阶段 #%ld→#%ld（自动跟随当前屏幕，手动操作也能接上）",
                    (long)self.snStage, (long)stage]);
        self.snStage = stage;
        // 每次新进入「直播商品组合」页，从选圆圈重新开始（清 pickedSet，保证顺序：
        // 选圆圈 → 连续点全部添加直至生效/策略轮换，绝不与规则9交替打断轮换）
        if (stage == 6) [self.adaptiveFlags removeObject:@"pickedSet"];
        // 页面变了就重置「同一规则连点」判断，避免误判而疯狂换策略
        self.sameRuleTapCount = 0;
        self.lastTapOcrText = nil;
        self.lastAdaptiveTapTag = nil;
    }

    // v1230 迷路强制退回主页：进入「强制退回窗口」时，只点 X/< 一路杀回主页，
    // 绝不点「+ / TikTok Shop / 直播」等，避免刚退回又被带进达人中心形成来回打转。
    // 加固：一旦识别到已经退回真正的首页（含「首页/推荐」且不含达人中心/相册等排除词），
    // 立即结束退回窗口、当场往下走「主页点+」重新起步，不再空等 12 秒、也不再白点无效左上角。
    if (self.forcedBackHomeUntil && [now timeIntervalSinceDate:self.forcedBackHomeUntil] < 0) {
        BOOL onRealHome = [self text:joined containsAny:@[@"首页", @"推荐"]] &&
                          ![self text:joined containsAny:@[@"达人中心", @"选品广场", @"你的商店",
                                                           @"达人活动", @"管理商品", @"最近项目",
                                                           @"照片", @"实况", @"成长"]];
        if (onRealHome) {
            self.forcedBackHomeUntil = nil;
            self.lastGoodStageTime = now;
            SNWriteLog([NSString stringWithFormat:@"【迷路自愈·已回到主页】结束强制退回，立即重新点+开播｜识别:%@", joined]);
            // 不 return，直接落入下方规则引擎，规则3「主页点+」当场点 + 重走流程
        } else {
            // v1237：强制退回窗口里先试「关闭/知道了」（下播激励成就弹窗只有底部关闭、
            //        左上根本没有 X/<，旧版连点 5 次 (27,76) 全失败白耗 1 分钟），再退回点 X/<。
            if (self.lastSummaryCloseTime &&
                [now timeIntervalSinceDate:self.lastSummaryCloseTime] < 3.0) return;
            if ([self snTapModalCloseWithItems:items size:size reason:@"迷路退回·模态弹窗"]) {
                self.lastGoodStageTime = now;
                return;
            }
            CGPoint bp = CGPointZero;
            if (![self hitCloseSymbol:items size:size point:&bp]) {
                bp = CGPointMake(kSNPointCloseX.x * size.width, kSNPointCloseX.y * size.height);
            }
            [self tapAtPoint:bp];
            [self markTap];
            self.lastAdaptiveTapTime = now;
            SNWriteLog([NSString stringWithFormat:@"【迷路强制退回主页】点 X/< (%.0f,%.0f)｜识别:%@", bp.x, bp.y, joined]);
            return;
        }
    }

    // v1229 迷路看门狗：走到「正确流程阶段」(stage>=2：开播准备页/企业抽屉/商品页) 就刷新 lastGoodStageTime。
    // 若在起步区(stage 0/1：主页/拍摄页，含误判进来的个人主页/达人中心/相册)反复打转超过 30 秒
    // 没能推进到开播准备页，说明迷路了，强制退回主页重走，
    // 而不必等 35 秒「完全无点击」——因为打转时每 2~3 秒就有一次点击，旧看门狗永不触发。
    if (!self.didAddGoods) {
        if (stage >= 2) {
            self.lastGoodStageTime = now;
        } else if (self.lastGoodStageTime &&
                   [now timeIntervalSinceDate:self.lastGoodStageTime] > 30.0) {
            self.lostRecoverCount += 1;
            self.forcedBackHomeUntil = [now dateByAddingTimeInterval:12.0]; // 12 秒内只点 X/< 退回主页
            self.ruleLastRun = [NSMutableDictionary dictionary];
            self.adaptiveFlags = [NSMutableSet set];
            self.sameRuleTapCount = 0;
            self.lastTapOcrText = nil;
            self.lastAdaptiveTapTag = nil;
            self.lastGoodStageTime = now;
            SNWriteLog([NSString stringWithFormat:@"【迷路自愈 #%ld】起步区反复打转超30秒未进商品页，进入12秒强制退回窗口，只点 X/< 杀回主页重走｜识别:%@",
                        (long)self.lostRecoverCount, joined]);
            [self refreshPanelInfo];
            return;
        }
    }

    // 卡住自愈看门狗：自适应开播中若超过 35 秒没有任何真实点击进展
    // （例如卡在相机页、OCR 既认不出「直播」也认不出 X），自动点左上 X 退回、
    // 清空规则冷却与状态标记，重走流程，绝不让程序一直卡着没动作。
    // 注意：结果页/已加好商品时不点 X 退回（避免把加好的商品流程退回重来）。
    if (!self.lastAdaptiveTapTime) self.lastAdaptiveTapTime = now;
    if ([now timeIntervalSinceDate:self.lastAdaptiveTapTime] > 35.0 && !self.didAddGoods) {
        self.stuckRecoverCount += 1;
        // v1237：先试「关闭/知道了」——很多卡死其实是下播激励成就弹窗模态挡住，
        //        它没有左上 X，点 (27,76) 永远无效。
        if ([self snTapModalCloseWithItems:items size:size reason:@"卡住自愈·模态弹窗"]) {
            self.lastAdaptiveTapTime = now;
            self.lastGoodStageTime = now;
            self.ruleLastRun = [NSMutableDictionary dictionary];
            [self refreshPanelInfo];
            return;
        }
        CGPoint ep = CGPointMake(kSNPointCloseX.x * size.width, kSNPointCloseX.y * size.height);
        [self tapAtPoint:ep];
        [self markTap];
        self.lastAdaptiveTapTime = now;
        self.ruleLastRun = [NSMutableDictionary dictionary];
        self.adaptiveFlags = [NSMutableSet set];
        self.lastTapOcrText = nil;
        self.lastAdaptiveTapTag = nil;
        self.tapStrategy = SNNextTapStrategy(self.tapStrategy);   // 自愈后也换一种点击方式再试
        SNWriteLog([NSString stringWithFormat:@"【卡住自愈 #%ld】超过35秒无点击进展，点左上X退回(%.0f,%.0f)重走，并切换点击策略→策略%ld；识别:%@",
                    (long)self.stuckRecoverCount, ep.x, ep.y, (long)self.tapStrategy, joined]);
        [self refreshPanelInfo];
        return;
    }
    // 商品是否已加好：序号 1 2 3 4 / 一口价页有商品卡 / 已不可逆锁定
    BOOL hasSerial = [self hasProductSerial:items] || goodsOnPanel || self.didAddGoods;
    for (NSDictionary *r in [self adaptiveRules]) {
        NSArray *when = r[@"when"];
        if (when.count) {
            BOOL ok = [r[@"all"] boolValue]
                ? [self text:joined containsAll:when]
                : [self text:joined containsAny:when];
            if (!ok) continue;
        }
        // forbidWhen：命中任一排除词则跳过本规则（用于区分长相相似的两个页面）
        if (r[@"forbidWhen"] && [self text:joined containsAny:r[@"forbidWhen"]]) continue;
        // requireAny（v1229）：命中 when 后还必须命中其中任一佐证词，防止共用词误判（如主页/达人中心的「TikTok Shop」）
        if (r[@"requireAny"] && ![self text:joined containsAny:r[@"requireAny"]]) continue;
        if (r[@"requireFlag"] && ![self.adaptiveFlags containsObject:r[@"requireFlag"]]) continue;
        if (r[@"forbidFlag"]  && [self.adaptiveFlags containsObject:r[@"forbidFlag"]])  continue;
        if ([r[@"requireSerial"] boolValue] && !hasSerial && !self.didAddGoods) continue; // 必须有商品序号或已确认加好才点
        if ([r[@"forbidSerial"]  boolValue] && (hasSerial || self.didAddGoods)) continue; // 没商品序号且未确认加好才触发
        NSString *tag = r[@"tag"];
        // 商品加好后 irreversible：绝不再点「添加商品 / 直播商品集 / 选商品集圆圈 / 全部添加」
        if (self.didAddGoods && [@[@"choose_add", @"goods_set", @"pick_dot", @"add_all"] containsObject:tag]) continue;
        NSDate *last = self.ruleLastRun[tag];
        double cd = r[@"cooldown"] ? [r[@"cooldown"] doubleValue] : 6.0;
        if (last && [now timeIntervalSinceDate:last] < cd) continue;
        if (![self canTap]) return;

        CGPoint p = CGPointZero;
        BOOL hit = NO;
        if ([r[@"liveTab"] boolValue]) {
            // 只有底部确实认出「直播」标签才算拍摄页；否则直接跳到下一条规则，
            // 绝不能落到本规则的 tapPoint 去误点别的页面
            if (![self hitBottomLiveTab:items size:size point:&p]) continue;
            hit = YES;
        }
        if (!hit && [r[@"firstDot"] boolValue]) {
            // 按「件商品」行定位第一个商品集左侧圆圈，与商品集名字无关
            if (![self hitFirstSetDot:items size:size point:&p]) continue;
            hit = YES;
        }
        if (!hit && [r[@"closeSymbol"] boolValue]) {
            hit = [self hitCloseSymbol:items size:size point:&p];
        }
        if (!hit && r[@"tapKeyword"]) {
            CGFloat tapX = r[@"tapX"] ? [r[@"tapX"] floatValue] : 0.5;
            CGFloat minY = r[@"minY"] ? [r[@"minY"] floatValue] : 0;
            CGFloat maxY = r[@"maxY"] ? [r[@"maxY"] floatValue] : 1.0;
            hit = [self items:items hitKeyword:r[@"tapKeyword"] size:size
                         tapX:tapX minY:minY maxY:maxY point:&p];
        }
        if (!hit && r[@"tapPoint"]) {
            CGPoint norm = [r[@"tapPoint"] CGPointValue];
            p = CGPointMake(norm.x * size.width, norm.y * size.height);
            hit = YES;
        }
        if (!hit) continue;   // 本规则动作未命中，尝试下一条规则

        // 点击策略轮换：同一条规则、点了之后屏幕文字基本没变 = 上次点击没生效
        // （典型：TikTok 底部「直播」标签不吃 sendEvent 合成触摸）。自动换下一种点击方式。
        // 说明：OCR 每次空格/顺序会微变，不能用整串 isEqualToString，改用「词集合相似度」判断页面是否真变了。
        BOOL samePage = NO;
        if (self.lastTapOcrText && [self.lastAdaptiveTapTag isEqualToString:tag]) {
            samePage = [self text:joined similarTo:self.lastTapOcrText];
        }
        if ([self.lastAdaptiveTapTag isEqualToString:tag]) {
            self.sameRuleTapCount = samePage ? self.sameRuleTapCount + 1 : 1;
        } else {
            self.sameRuleTapCount = 1;
        }
        // 关键自愈：用户明确「必须先点圆圈选中商品集，全部添加才可点；没选中时全部添加是禁用的」。
        // 若「点全部添加」连点多次页面没变，说明圆圈其实没真正选中、按钮处于禁用态，
        // 此时绝不能一直死点禁用的「全部添加」，必须清掉 pickedSet 回到规则9 重新点圆圈。
        if ([tag isEqualToString:@"add_all"] && samePage && self.sameRuleTapCount >= 4) {
            [self.adaptiveFlags removeObject:@"pickedSet"];
            [self.ruleLastRun removeObjectForKey:@"pick_dot"];
            self.lastAdaptiveTapTag = nil;
            self.lastTapOcrText = nil;
            SNWriteLog([NSString stringWithFormat:@"【圆圈未选中自愈】「全部添加」连续%ld次页面未变→判定圆圈未选中/按钮禁用，清 pickedSet 回到「选商品集圆圈」重选",
                        (long)self.sameRuleTapCount]);
            return;
        }
        // v1231：连点页面不变 + 电量≤20% → 极可能是系统级「电池电量不足」弹窗挡住触摸
        // （OCR 看不到系统弹窗），先点弹窗「关闭」放行，而不是白换策略/迷路打转。
        if (samePage && self.sameRuleTapCount >= 2 && [self snDismissSystemLowBatteryIfNeeded]) {
            self.sameRuleTapCount = 0;
            self.lastTapOcrText = nil;
            return;
        }
        if (samePage && self.sameRuleTapCount >= 2) {
            self.tapStrategy = SNNextTapStrategy(self.tapStrategy);
            SNWriteLog([NSString stringWithFormat:@"「%@」连续%ld次点击页面未变，自动切换点击策略→策略%ld",
                        r[@"name"], (long)self.sameRuleTapCount, (long)self.tapStrategy]);
            // 换策略时 dump 点击坐标附近的 view 层级，一次定位真正可点的控件
            [self dumpViewsNearPoint:p inWindow:[self baseWindow]];
        }
        self.lastTapOcrText = joined;
        self.lastAdaptiveTapTag = tag;

        // 选商品集圆圈走专用干净通道： Lynx 单选圆圈靠原生 touch 分发，
        // 通用引擎会去直调/驱动那条 UILongPressGestureRecognizer 把它推到 Failed(5) 反而干扰选中。
        if ([r[@"setDot"] boolValue]) {
            [self snTapSetDotAtPoint:p inWindow:[self baseWindow] driveLynx:[r[@"driveLynx"] boolValue]];
        } else {
            [self tapAtPoint:p];
        }
        [self markTap];
        self.lastAdaptiveTapTime = now;   // 有真实点击，重置看门狗计时
        self.stuckRecoverCount = 0;
        self.ruleLastRun[tag] = now;
        self.lastRuleTag = r[@"name"];
        if (r[@"flagSet"]) {
            [self.adaptiveFlags addObject:r[@"flagSet"]];
            if ([r[@"flagSet"] isEqualToString:@"didAddGoods"]) {
                self.didAddGoods = YES;
                self.goodsAdded = YES;
                SNWriteLog([NSString stringWithFormat:@"【阶段推进】执行「%@」→ 商品已加好，本轮锁定不再重复添加商品", r[@"name"]]);
            }
        }
        if (r[@"flagClear"]) [self.adaptiveFlags removeObject:r[@"flagClear"]];
        SNWriteLog([NSString stringWithFormat:@"自适应「%@」→ (%.0f,%.0f)", r[@"name"], p.x, p.y]);
        [self updateOverlayWithText:nil];
        if ([r[@"finish"] boolValue]) [self chainDone];
        return;   // 一轮只做一个动作，等页面切换后再判断
    }
    // 走到这里 = 本轮所有规则都没命中/被冷却，什么都没做。
    // 节流：距上次真实点击超过 6 秒才写一条，避免刷屏，让用户看到「卡在哪、认到什么」。
    if (self.lastAdaptiveTapTime &&
        [now timeIntervalSinceDate:self.lastAdaptiveTapTime] > 6.0) {
        SNWriteLog([@"自适应：连续无动作（等待/冷却/未匹配）｜当前:" stringByAppendingString:
                    [self.lastPageInfo ?: @"未匹配页面" stringByAppendingString:
                     [@"｜识别:" stringByAppendingString:joined]]]);
        // 把当前屏所有可点按钮的坐标列出来，方便对照页面图鉴补规则
        NSMutableArray *parts = [NSMutableArray array];
        for (NSDictionary *it in items) {
            CGRect norm = [it[@"box"] CGRectValue];
            CGFloat cx = norm.origin.x + norm.size.width * 0.5;
            CGFloat cy = 1.0f - norm.origin.y - norm.size.height * 0.5;
            [parts addObject:[NSString stringWithFormat:@"%@(%.2f,%.2f)", it[@"text"], cx, cy]];
        }
        if (parts.count) {
            SNWriteLog([@"  当前页按钮: " stringByAppendingString:[parts componentsJoinedByString:@" | "]]);
        }
        // 智能寻点兜底：规则没覆盖到的页面，只要认出明确动作词就自动点（低误伤词表）
        // 注意：不把「开启直播/开始直播/立即开播」放进来——开播必须等商品加好由规则13把关，
        // 否则商品还没加就会提前点开播（此前日志里就是这个原因反复点空）。
        // 商品加好后绝不能再触发「全部添加/添加商品/直播商品集」（会掉回死循环），
        // 此时只智能找「完成」收敛到开播。
        // v1225：商品没加好时绝不在智能寻点里点「完成」，否则会把「直播商品集(0/150)」页打退回上一页
        // v1229：去掉「TikTok Shop」——主页/达人中心也含此词，智能寻点会绕过收紧后的规则5
        // 误点达人中心入口造成迷路；正常的进 TikTok Shop 由规则5(带佐证词)负责。
        NSArray *smartWords = self.didAddGoods
            ? @[@"完成"]
            : @[@"全部添加", @"添加商品", @"直播商品集"];
        for (NSString *kw in smartWords) {
            CGPoint sp;
            if ([self items:items hitKeyword:@[kw] size:size tapX:0.5 minY:0.10 maxY:0.98 point:&sp]) {
                [self tapAtPoint:sp];
                [self markTap];
                self.lastAdaptiveTapTime = now;
                self.lastTapOcrText = joined;
                self.lastAdaptiveTapTag = @"smart_find";
                SNWriteLog([NSString stringWithFormat:@"智能寻点：未匹配规则但认出「%@」，自动点(%.0f,%.0f)",
                            kw, sp.x, sp.y]);
                return;
            }
        }
    }
}

- (void)startAdaptiveReopen {
    self.adaptiveMode = YES;
    self.chain = @[@{ @"adaptive": @YES }];   // 占位：让 chainActive=YES 触发全屏 OCR
    self.adaptiveFlags = [NSMutableSet set];
    self.didAddGoods = NO;
    self.snStage = 0;
    self.ruleLastRun = [NSMutableDictionary dictionary];
    self.lastRuleTag = @"等待识别页面";
    self.stepEnterTime = [NSDate date];
    self.lastAdaptiveTapTime = [NSDate date];   // 看门狗从此刻起算
    self.lastGoodStageTime = [NSDate date];     // v1229 迷路看门狗起点
    self.forcedBackHomeUntil = nil;
    self.lastTapOcrText = nil;
    self.lastAdaptiveTapTag = nil;
    self.tapStrategy = 0;
    SNWriteLog(@"一键开播：启动自适应开播（按屏幕文字自动加产品并开播）");
}

#pragma mark - 商品讲解（开播 6 秒后点一次，之后每 30 分钟一次；首次点「讲解」，重复先点「取消讲解」再点「讲解」）

// 讲解重复间隔（开播 6 秒后先点一次首次讲解；之后正式版每次随机 30~60 分钟，测试版固定 30 分钟）
- (NSTimeInterval)explainGap {
    return kSNTestMode ? kSNTestExplainGap : SNRandRange(kSNExplainGapLo, kSNExplainGapHi);
}

// 是否存在独立的商品序号「1」（商品卡左上角黑色方块里的单个 "1"）
- (BOOL)hasSerialOne:(NSArray<NSDictionary *> *)items {
    for (NSDictionary *item in items) {
        NSString *t = [item[@"text"] stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([t isEqualToString:@"1"]) return YES;
    }
    return NO;
}

// 序号「1」的屏幕 y（从上往下像素），找不到返回 -1
- (CGFloat)serialOneY:(NSArray<NSDictionary *> *)items size:(CGSize)size {
    for (NSDictionary *item in items) {
        NSString *t = [item[@"text"] stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (![t isEqualToString:@"1"]) continue;
        CGRect norm = [item[@"box"] CGRectValue];
        return (1.0f - norm.origin.y - norm.size.height * 0.5) * size.height;
    }
    return -1;
}

// 讲解是否已成功打开：按钮由「讲解」变成「取消讲解 / 停止讲解」，或出现「讲解中 / 展示中」
- (BOOL)explainSucceeded:(NSString *)joined {
    return [joined containsString:@"取消讲解"] || [joined containsString:@"讲解中"] ||
           [joined containsString:@"停止讲解"] || [joined containsString:@"展示中"];
}

// 找与序号 1 同一行、符合 wantCancel 的讲解按钮
// wantCancel=YES 找「取消讲解/停止讲解」；NO 找纯「讲解」（排除取消/中）
- (NSDictionary *)explainButtonInItems:(NSArray<NSDictionary *> *)items
                           wantCancel:(BOOL)wantCancel
                             serialOne:(CGFloat)oneY
                                  size:(CGSize)size {
    NSDictionary *best = nil;
    CGFloat bestDy = CGFLOAT_MAX;
    for (NSDictionary *item in items) {
        NSString *t = item[@"text"];
        if (![t containsString:@"讲解"]) continue;
        BOOL isCancel = [t containsString:@"取消"] || [t containsString:@"停止"];
        BOOL isStatus = [t containsString:@"讲解中"];
        if (wantCancel) {
            if (!isCancel) continue;
        } else {
            if (isCancel || isStatus || t.length > 6) continue;
        }
        CGRect norm = [item[@"box"] CGRectValue];
        CGFloat cy = (1.0f - norm.origin.y - norm.size.height * 0.5) * size.height;
        CGFloat dy = fabs(cy - oneY);
        if (dy < bestDy) { bestDy = dy; best = item; }
    }
    // 序号 1 与按钮须在同一商品卡附近：
    // 首次讲解时序号1在商品卡左上角(y≈0.63)、「讲解」按钮在右下角(y≈0.82)，差≈0.19；
    // 讲解中/重复讲解时序号1与「取消讲解」在同排(y≈0.78/0.88)，差≈0.10。
    // 放宽到 0.26 覆盖这两种布局，同时避免跨到下一张商品卡。
    if (best && oneY >= 0 && bestDy > size.height * 0.26) return nil;
    return best;
}

- (void)resetExplainState {
    self.explainPhase = 0;
    self.explainEnterTime = nil;
    self.explainRetry = 0;
    self.explainLastStartTap = nil;
    self.nextExplainDate = nil;
    self.explainStatus = nil;
    self.explainFirstDone = NO;
}

// 讲解状态机：每轮 OCR 推进一步，全程靠认字，必须认准序号 1
//  首次(explainFirstDone=NO)：  1点购物袋 → 3点「讲解」→ 4点空白收起
//  重复(explainFirstDone=YES)： 1点购物袋 → 2点「取消讲解」→ 3点「讲解」→ 4点空白收起
- (void)runExplainWithItems:(NSArray<NSDictionary *> *)items
                       text:(NSString *)joined
                       size:(CGSize)size {
    NSDate *now = [NSDate date];
    // 超时保护：任一步骤超过 25 秒无进展，放弃本轮，过 explainGap 后再试，避免卡死
    if (self.explainEnterTime && [now timeIntervalSinceDate:self.explainEnterTime] > 25.0) {
        SNWriteLog(@"商品讲解：步骤超时，本轮放弃，稍后再试");
        self.explainPhase = 0;
        self.explainEnterTime = nil;
        self.nextExplainDate = [now dateByAddingTimeInterval:[self explainGap]];
        self.explainStatus = @"讲解超时，稍后再试";
        [self refreshPanelInfo];
        return;
    }
    if (![self canTap]) return;

    BOOL isRepeat = self.explainFirstDone;   // 首次讲解后，后续都是「重复讲解」

    if (self.explainPhase == 1) {
        // 商品面板若已打开（认出「一口价 / 讲解 / 取消讲解 / 直播拍卖」），直接进下一步
        BOOL panelOpen = [self text:joined containsAny:@[@"一口价", @"讲解", @"直播拍卖"]];
        if (!panelOpen) {
            CGPoint p = CGPointMake(kSNPointBag.x * size.width, kSNPointBag.y * size.height);
            [self tapAtPoint:p];
            [self markTap];
            SNWriteLog([NSString stringWithFormat:@"商品讲解→点底部购物袋(%.0f,%.0f)", p.x, p.y]);
        }
        // 重复讲解先走「取消讲解」(phase2)，首次直接去点「讲解」(phase3)
        self.explainPhase = isRepeat ? 2 : 3;
        self.explainEnterTime = now;
        self.explainStatus = isRepeat ? @"已点购物袋，找序号1的取消讲解" : @"已点购物袋，找序号1的讲解";
        [self refreshPanelInfo];
        return;
    }

    if (self.explainPhase == 2) {
        // 重复讲解：优先认准商品序号「1」，点它右边的「取消讲解 / 停止讲解」；
        // 无独立序号1 时放宽为直接找任意「取消讲解」，绝不死等序号
        CGFloat oneY = [self serialOneY:items size:size];
        NSDictionary *cancelBtn = (oneY >= 0)
            ? [self explainButtonInItems:items wantCancel:YES serialOne:oneY size:size] : nil;
        if (!cancelBtn) {
            for (NSDictionary *item in items) {
                NSString *t = item[@"text"];
                if ([t containsString:@"取消讲解"] || [t containsString:@"停止讲解"]) {
                    cancelBtn = item; break;
                }
            }
        }
        if (!cancelBtn) {
            // 若序号1右边已经是「讲解」（说明已处于取消状态），直接去点讲解
            NSDictionary *startBtn = [self explainButtonInItems:items wantCancel:NO serialOne:oneY size:size];
            if (startBtn) {
                self.explainPhase = 3;
                self.explainEnterTime = now;
                self.explainStatus = @"序号1已是未讲解，直接点讲解";
                [self refreshPanelInfo];
            } else {
                self.explainStatus = @"认出序号1，待找「取消讲解」";
                [self refreshPanelInfo];
            }
            return;
        }
        CGRect norm = [cancelBtn[@"box"] CGRectValue];
        CGPoint p = CGPointMake((norm.origin.x + norm.size.width * 0.5) * size.width,
                                (1.0f - norm.origin.y - norm.size.height * 0.5) * size.height);
        [self tapAtPoint:p];
        [self markTap];
        SNWriteLog([NSString stringWithFormat:@"商品讲解(重复)→认准序号1，点「取消讲解」(%.0f,%.0f)", p.x, p.y]);
        self.explainPhase = 3;
        self.explainEnterTime = now;
        self.explainStatus = @"已点取消讲解，接着点讲解";
        [self refreshPanelInfo];
        return;
    }

    if (self.explainPhase == 3) {
        // 讲解其实已打开（按钮变「取消讲解/展示中/讲解中」）→ 直接进收起，不卡序号1
        if ([self explainSucceeded:joined]) {
            self.explainPhase = 4;
            self.explainEnterTime = now;
            self.explainStatus = @"讲解已打开，确认后收起";
            [self refreshPanelInfo];
            return;
        }
        // 优先认准商品序号「1」，点它右边纯「讲解」按钮（排除「取消讲解/讲解中」）；
        // 商品卡常无独立序号「1」，此时放宽为直接找任意纯「讲解」按钮，绝不死等序号
        CGFloat oneY = [self serialOneY:items size:size];
        NSDictionary *startBtn = (oneY >= 0)
            ? [self explainButtonInItems:items wantCancel:NO serialOne:oneY size:size] : nil;
        if (!startBtn) {
            for (NSDictionary *item in items) {
                NSString *t = item[@"text"];
                if (![t containsString:@"讲解"]) continue;
                if ([t containsString:@"取消"] || [t containsString:@"停止"] ||
                    [t containsString:@"讲解中"] || t.length > 6) continue;
                startBtn = item;
                break;
            }
        }
        if (!startBtn) {
            self.explainStatus = @"待找「讲解」按钮";
            [self refreshPanelInfo];
            return;
        }
        CGRect norm = [startBtn[@"box"] CGRectValue];
        CGPoint p = CGPointMake((norm.origin.x + norm.size.width * 0.5) * size.width,
                                (1.0f - norm.origin.y - norm.size.height * 0.5) * size.height);
        [self tapAtPoint:p];
        [self markTap];
        SNWriteLog([NSString stringWithFormat:@"商品讲解%@→点「讲解」(%.0f,%.0f)",
                    isRepeat ? @"(重复)" : @"(首次)", p.x, p.y]);
        self.explainRetry = 0;
        self.explainLastStartTap = now;
        self.explainPhase = 4;
        self.explainEnterTime = now;
        self.explainStatus = @"已点讲解，确认成功后收起";
        [self refreshPanelInfo];
        return;
    }

    if (self.explainPhase == 4) {
        // 确认讲解成功（按钮变「取消讲解」或出现「讲解中」），再点空白处收起弹窗
        if (![self explainSucceeded:joined]) {
            // v1227 自愈：点一次「讲解」后若 Lynx 偶发没接住（按钮仍显示「讲解」，
            // 未变「取消讲解/展示中/讲解中」），等 4 秒后用当前 OCR 坐标再点一次，
            // 最多重试 5 次；每次有效重试刷新超时计时，避免干等 25 秒就放弃本轮。
            BOOL canRetry = self.explainRetry < 5 &&
                (!self.explainLastStartTap ||
                 [now timeIntervalSinceDate:self.explainLastStartTap] >= 4.0);
            if (canRetry) {
                NSDictionary *retryBtn = nil;
                for (NSDictionary *item in items) {
                    NSString *t = item[@"text"];
                    if (![t containsString:@"讲解"]) continue;
                    if ([t containsString:@"取消"] || [t containsString:@"停止"] ||
                        [t containsString:@"讲解中"] || t.length > 6) continue;
                    retryBtn = item;
                    break;
                }
                if (retryBtn) {
                    CGRect norm = [retryBtn[@"box"] CGRectValue];
                    CGPoint p = CGPointMake((norm.origin.x + norm.size.width * 0.5) * size.width,
                                            (1.0f - norm.origin.y - norm.size.height * 0.5) * size.height);
                    [self tapAtPoint:p];
                    [self markTap];
                    self.explainRetry += 1;
                    self.explainLastStartTap = now;
                    self.explainEnterTime = now;   // 有效重试刷新超时计时
                    SNWriteLog([NSString stringWithFormat:@"商品讲解→未生效，重试点「讲解」第%ld次(%.0f,%.0f)",
                                (long)self.explainRetry, p.x, p.y]);
                    self.explainStatus = @"讲解未生效，正在重试";
                    [self refreshPanelInfo];
                    return;
                }
            }
            self.explainStatus = @"等待讲解成功标志…";
            [self refreshPanelInfo];
            return;
        }
        CGPoint p = CGPointMake(kSNPointOutside.x * size.width, kSNPointOutside.y * size.height);
        [self tapAtPoint:p];
        [self markTap];
        self.explainRetry = 0;
        self.explainLastStartTap = nil;
        self.explainFirstDone = YES;   // 本次讲解成功后，后续都按「重复讲解」处理
        NSTimeInterval gap = [self explainGap];
        SNWriteLog([NSString stringWithFormat:@"商品讲解→成功，点空白处收起(%.0f,%.0f)，%.0f 秒后再执行",
                    p.x, p.y, gap]);
        self.explainPhase = 0;
        self.explainEnterTime = nil;
        self.nextExplainDate = [now dateByAddingTimeInterval:gap];
        self.explainStatus = @"讲解完成 · 等待下次讲解";
        [self refreshPanelInfo];
    }
}

#pragma mark - 截屏 + OCR

// 必须在主线程调用（UIKit 绘图）
- (UIImage *)captureScreenOnMain {
    UIWindow *window = [self baseWindow];
    if (!window) return nil;
    BOOL iconWas = self.iconBtn.hidden;
    BOOL panelWas = self.panel.hidden;
    BOOL logWas = self.logPanel.hidden;
    CGFloat iconAlpha = self.iconBtn.alpha;
    CGFloat panelAlpha = self.panel.alpha;
    CGFloat logAlpha = self.logPanel.alpha;
    // 抓屏时彻底隐藏小图标/面板/日志窗口，避免把自己的文字抓进去自识别。
    // 关键：afterScreenUpdates:YES 才会强制提交 hidden/alpha 变化；
    // 日志窗口开着时若不隐藏，整屏日志文字会混进 OCR 干扰页面判断。
    self.iconBtn.hidden = YES;
    self.panel.hidden = YES;
    self.logPanel.hidden = YES;
    self.iconBtn.alpha = 0;
    self.panel.alpha = 0;
    self.logPanel.alpha = 0;
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.opaque = NO;
    fmt.scale = 2.0;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithBounds:window.bounds format:fmt];
    UIImage *img = [renderer imageWithActions:^(UIGraphicsImageRendererContext * _Nonnull ctx) {
        [window drawViewHierarchyInRect:window.bounds afterScreenUpdates:YES];
    }];
    self.iconBtn.hidden = iconWas;
    self.panel.hidden = panelWas;
    self.logPanel.hidden = logWas;
    self.iconBtn.alpha = iconAlpha;
    self.panel.alpha = panelAlpha;
    self.logPanel.alpha = logAlpha;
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

- (BOOL)text:(NSString *)joined containsAll:(NSArray<NSString *> *)words {
    for (NSString *w in words) {
        if (![joined containsString:w]) return NO;
    }
    return YES;
}

// 找命中某个关键词（或任意候选词数组）的框，返回点击点
// tapX: 0=左边缘, 0.5=中心, 1=右边缘，可负（相对左边缘再往左，用于点行首圆圈）
// minY/maxY: 归一化纵向范围约束（可选，0 表示不限）
- (BOOL)items:(NSArray<NSDictionary *> *)items
   hitKeyword:(id)keyword
         size:(CGSize)size
         tapX:(CGFloat)tapX
       minY:(CGFloat)minY
       point:(CGPoint *)outPoint {
    return [self items:items hitKeyword:keyword size:size tapX:tapX minY:minY maxY:1.0 point:outPoint];
}

- (BOOL)items:(NSArray<NSDictionary *> *)items
   hitKeyword:(id)keyword
         size:(CGSize)size
         tapX:(CGFloat)tapX
       minY:(CGFloat)minY
       maxY:(CGFloat)maxY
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
        if (maxY < 1.0 && cy / size.height > maxY) continue;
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

// 找屏幕上孤立的「X / ✕ / × / < / ＜」关闭符号框（弹窗右上角 X、返回 <）
- (BOOL)hitCloseSymbol:(NSArray<NSDictionary *> *)items
                  size:(CGSize)size
                 point:(CGPoint *)outPoint {
    NSDictionary *best = nil;
    CGFloat bestScore = -1;
    for (NSDictionary *item in items) {
        NSString *t = [item[@"text"] stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (t.length > 2) continue;
        BOOL isClose = [t isEqualToString:@"X"] || [t isEqualToString:@"x"] ||
                       [t isEqualToString:@"✕"] || [t isEqualToString:@"×"] ||
                       [t isEqualToString:@"✖"] || [t isEqualToString:@"╳"];
        BOOL isBack  = [t isEqualToString:@"<"] || [t isEqualToString:@"＜"] ||
                       [t isEqualToString:@"‹"] || [t isEqualToString:@"〈"];
        if (!isClose && !isBack) continue;
        CGRect norm = [item[@"box"] CGRectValue];
        // 右上角 X：x 越大、y 越小越优先；左上角 <：x 越小、y 越小越优先
        CGFloat cy = 1.0f - norm.origin.y - norm.size.height * 0.5;
        CGFloat cx = norm.origin.x + norm.size.width * 0.5;
        CGFloat score = isClose ? (cx - cy) : ((1.0f - cx) - cy);
        if (score > bestScore) { bestScore = score; best = item; }
    }
    if (!best) return NO;
    CGRect norm = [best[@"box"] CGRectValue];
    *outPoint = CGPointMake((norm.origin.x + norm.size.width * 0.5) * size.width,
                            (1.0f - norm.origin.y - norm.size.height * 0.5) * size.height);
    return YES;
}

// v1237：检测屏幕上是否叠着 dycj / VcamTang（「随便播」）的浮层窗口。
//        2216 日志触摸透视命中链已证实该窗口类名为 VCamOverlayWindow（frame {{80.67,232},{300,420}}），
//        它会拦截 SN 的 HID 真触摸，且它的按钮文字会被 OCR 当成 TikTok 页面。
//        判到就：①把它的按钮从 OCR 结果里剔除；②禁止把点击目标定在它的 frame 内。
- (BOOL)snHasDycjOverlayWindow {
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w.hidden || w.alpha < 0.01) continue;
        NSString *cn = NSStringFromClass(w.class);
        if ([cn containsString:@"VCam"] || [cn containsString:@"Vcam"]) return YES;
        for (UIView *v in w.subviews) {
            NSString *vn = NSStringFromClass(v.class);
            if ([vn containsString:@"VCam"] || [vn containsString:@"Vcam"]) return YES;
        }
    }
    return NO;
}

// v1237：把 dycj 面板上的按钮词从 OCR items 里剔除（只有强签名命中时才剔，避免误删 TikTok 自己的词）
- (NSArray<NSDictionary *> *)snFilterDycjItems:(NSArray<NSDictionary *> *)items {
    if (!items.count) return items;
    NSMutableString *all = [NSMutableString string];
    for (NSDictionary *it in items) {
        NSString *t = it[@"text"];
        if (t) [all appendString:t];
    }
    BOOL strong = NO;
    for (NSString *w in SNDycjPanelStrongWords()) {
        if ([all containsString:w]) { strong = YES; break; }
    }
    if (!strong) return items;
    NSMutableArray *keep = [NSMutableArray array];
    NSArray *btnWords = SNDycjPanelButtonWords();
    for (NSDictionary *it in items) {
        NSString *t = it[@"text"];
        BOOL bad = NO;
        for (NSString *w in btnWords) {
            if ([t containsString:w]) { bad = YES; break; }
        }
        if (!bad) [keep addObject:it];
    }
    return keep;
}

// v1237：点掉「只有底部『关闭』、左上角没有 X/<」的模态弹窗。
//        2216 日志证实：下播激励成就弹窗（GBLAnchorFinishIncentiveAchievmentsView）就是这种形态，
//        迷路强制退回只会点左上 (27,76)，连点 5 次全失败、白耗约 1 分钟。
//        顺序：①OCR 命中「关闭/知道了/Close」按钮（优先底部，再全屏）→ ②X/< 符号 → ③不点。
- (BOOL)snTapModalCloseWithItems:(NSArray<NSDictionary *> *)items
                            size:(CGSize)size
                          reason:(NSString *)reason {
    CGPoint p = CGPointZero;
    NSArray *closeKw = @[@"关闭", @"知道了", @"我知道了", @"好的", @"取消",
                         @"Close", @"Got it", @"OK", @"ปิด", @"ปิดหน้าต่าง"];
    BOOL hit = [self items:items hitKeyword:closeKw size:size tapX:0.5 minY:0.60 maxY:1.0 point:&p];
    if (!hit) hit = [self items:items hitKeyword:closeKw size:size tapX:0.5 minY:0 point:&p];
    BOOL bySymbol = NO;
    if (!hit) {
        bySymbol = [self hitCloseSymbol:items size:size point:&p];
        hit = bySymbol;
    }
    if (!hit) return NO;
    [self tapAtPoint:p];
    [self markTap];
    self.lastSummaryCloseTime = [NSDate date];
    SNWriteLog([NSString stringWithFormat:@"【%@】点%@(%.0f,%.0f)清掉模态弹窗，继续下播/循环重开",
                reason, bySymbol ? @"X/<" : @"「关闭」", p.x, p.y]);
    return YES;
}

// 拍摄页底部「相机 创作 直播」里的「直播」标签精确定位。
// 真机诊断：OCR 能认出「直播」，但常漏认旁边灰色小字「相机/创作」，
// 所以不要求三词全中；只要下半屏认出「直播」就判定在拍摄页。
// 点击位置策略（防点偏）：
//   A) 若单独认出「直播」短框 → 用该框中心（OCR 框是屏幕坐标系，不受斜拍透视影响，最准）；
//   B) 若整行连成一句（如「相机 创作 直播」）→ 用真机像素实测坐标 (0.85, 0.91)。
// 排除「开启直播/开始直播/直播商品/直播竞拍」等其它页面的长按钮词，绝不误点。
- (BOOL)hitBottomLiveTab:(NSArray<NSDictionary *> *)items
                    size:(CGSize)size
                   point:(CGPoint *)outPoint {
    NSArray *exclude = @[@"开播", @"开启", @"开始", @"商品", @"竞拍", @"拍卖",
                         @"总结", @"优惠", @"添加", @"回放", @"结束", @"记录", @"预告"];
    BOOL onShootPage = NO;
    BOOL shootMarker = NO;   // 拍摄页独有特征（相机/创作/添加音乐），即使漏认「直播」也能识别
    NSDictionary *shortBest = nil;
    NSUInteger shortLen = NSUIntegerMax;
    for (NSDictionary *item in items) {
        NSString *t = [item[@"text"] stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([t isEqualToString:@"相机"] || [t isEqualToString:@"创作"] ||
            [t containsString:@"添加音乐"]) shootMarker = YES;
        if (![t containsString:@"直播"]) continue;
        BOOL bad = NO;
        for (NSString *e in exclude) { if ([t containsString:e]) { bad = YES; break; } }
        if (bad) continue;
        CGRect norm = [item[@"box"] CGRectValue];
        // Vision 原点左下 → 转 UIKit 归一化 y（0 顶 1 底）
        CGFloat cy = 1.0f - norm.origin.y - norm.size.height * 0.5;
        if (cy < 0.78) continue;   // 必须是底部标签行，排除顶部/中间的「直播」
        onShootPage = YES;
        // 独立短框（「直播」二字，不含相机/创作、非整行长句）→ 候选用于精确定位
        if (t.length <= 3 && ![t containsString:@"相机"] && ![t containsString:@"创作"] &&
            t.length < shortLen) {
            shortLen = t.length;
            shortBest = item;
        }
    }
    // 规则 4 的 forbidWhen 已排除开播准备页，故认出拍摄页特征即判定在拍摄页
    if (!onShootPage && !shootMarker) return NO;
    if (shortBest) {
        CGRect norm = [shortBest[@"box"] CGRectValue];
        CGFloat cx = norm.origin.x + norm.size.width * 0.5;
        CGFloat cy = 1.0f - norm.origin.y - norm.size.height * 0.5;
        // 夹逼到实测「直播」标签区(x 0.78~0.90, y 0.86~0.96)，防止 OCR 异常框点偏
        if (cx < 0.78) cx = 0.78;
        if (cx > 0.90) cx = 0.90;
        if (cy < 0.86) cy = 0.86;
        if (cy > 0.96) cy = 0.96;
        *outPoint = CGPointMake(cx * size.width, cy * size.height);
        return YES;
    }
    // 整行识别时用真机像素实测坐标：「直播」约在 (0.85, 0.91)
    *outPoint = CGPointMake(0.85 * size.width, 0.91 * size.height);
    return YES;
}

// 「直播商品组合」页：点第一个商品集左侧的圆圈选中。
// 商品集名字是随机的，绝不能写死或作为识别关键词。
// 1131 图鉴 + 1234 触摸透视实证（UIKit 归一化坐标，0=顶、1=底）：
//   「直播商品组合」y=0.0815、「⑦ 2033>」y=0.1549、「21件商品」y=0.1751、
//   「100 件商品」y=0.2696、「全部添加」y=0.9193；
//   真实圆圈是屏幕 (46.7,133.7) 处 18.67×18.67 的 UILynxView ≈ (0.12, 0.155)。
// 圆圈与「⑦ 2033>」商品集名称行同高，在「件商品」描述行上方约 0.020。
// 致命 bug 修复：UIKit 里 cy 越小越靠上！旧版误写「cy 最大=最靠上」，
// 结果选中最下面那行「100 件商品」(0.2696)，减 0.015 后被 clamp 到 0.22，
// 点到 (39,186)，比真实圆圈 (46.7,133.7) 低了 52 像素，永远选不中商品集！
- (BOOL)hitFirstSetDot:(NSArray<NSDictionary *> *)items
                  size:(CGSize)size
                 point:(CGPoint *)outPoint {
    // 1) 优先：带「>」的商品集名称行（如「⑦ 2033>」「◎2033>」），圆圈与该行同高
    CGFloat bestTitleCy = 2.0;
    for (NSDictionary *item in items) {
        NSString *t = [item[@"text"] stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (![t containsString:@">"] && ![t containsString:@"＞"]) continue;
        if (t.length > 20) continue;
        CGRect norm = [item[@"box"] CGRectValue];
        CGFloat cy = 1.0f - norm.origin.y - norm.size.height * 0.5;
        if (cy > 0.10 && cy < 0.30 && cy < bestTitleCy) bestTitleCy = cy;
    }
    // 2) 兜底：取最靠上(cy 最小)的「件商品」描述行，往上推 0.020 对齐圆圈
    CGFloat bestGoodsCy = 2.0;
    for (NSDictionary *item in items) {
        NSString *t = [item[@"text"] stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (![t containsString:@"件商品"]) continue;
        CGRect norm = [item[@"box"] CGRectValue];
        CGFloat cy = 1.0f - norm.origin.y - norm.size.height * 0.5;
        if (cy < bestGoodsCy) bestGoodsCy = cy;
    }
    // 1324 + 1403 两次触摸透视实证（用户手动点中圆圈并让 OCR 从「⑦/2033>」变「◎2033>」）：
    //   1324 手动点中 (34.67,142.67)、1403 手动点中 (47,136.67)，均命中 18.67×18.67 的 UILynxView 圆圈。
    //   两次中点 ≈ (41,140) → 归一化 (0.105,0.166)；取 (0.110,0.162)=(43,137) 稳妥落在圆圈内。
    //   旧版 (0.12,0.155)=(47,131) 偏高、v1219 (0.089,0.169)=(35,143) 偏左下，均略偏。
    // 描述行「21件商品」cy=0.1751、名称行 cy=0.155；
    // 圆圈中心 cy=0.162 = 描述行cy - 0.013 = 名称行cy + 0.007。
    CGFloat dotCy = 0.162;
    if (bestGoodsCy < 1.5)      dotCy = bestGoodsCy - 0.013;   // 最准：描述行上方一点
    else if (bestTitleCy < 1.5) dotCy = bestTitleCy + 0.007;   // 兜底：名称行下方一点
    if (dotCy < 0.14) dotCy = 0.14;
    if (dotCy > 0.20) dotCy = 0.20;
    CGFloat dotX = 0.110 * size.width;
    *outPoint = CGPointMake(dotX, dotCy * size.height);
    SNWriteLog([NSString stringWithFormat:@"选圆圈定位: 商品集行cy=%.3f 件商品行cy=%.3f → 圆圈(%.0f,%.0f)",
                bestTitleCy, bestGoodsCy, dotX, dotCy * size.height]);
    return YES;
}

// 检查识别结果里有没有「商品序号 1 2 3 4」：独立的单个数字 1~9（商品卡左上角序号）。
// 价格(如 ฿299.00)、百分比、件数等不会是孤立个位数，故可用来判断商品是否真的加进来了。
- (BOOL)hasProductSerial:(NSArray<NSDictionary *> *)items {
    for (NSDictionary *item in items) {
        NSString *t = [item[@"text"] stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (t.length != 1) continue;
        unichar c = [t characterAtIndex:0];
        if (c >= '1' && c <= '9') return YES;
    }
    return NO;
}

// 「选择直播商品 / 一口价」页是否已加好商品（不依赖商品序号 1 2 3 4）。
// 1220 日志实证：已加好商品的页面 OCR 是「商品 脚本 | 团购 | 砍价 | 公告板 | 更多 |
// 含商品推介的直播仅对年满18周岁的观众开放 | 一口价 直播拍卖 | 4.71已售出2735件 |
// ＄299.00 | $69.00 | ＋添加商品 | 完成」——没有「选择直播商品」字样，商品卡也没序号，
// 而是价格 +「已售出 N 件」。旧版只认序号 1 2 3 4，导致把已加商品的页当成没商品，
// 疯狂重复点「＋添加商品」陷入死循环。用「价格/已售出」+「本页特征词」准确识别。
- (BOOL)hasGoodsOnPickPanel:(NSArray<NSDictionary *> *)items joined:(NSString *)joined {
    // v1225 关键修复：以下两类「还没加商品」的页面绝不能判为已加好——
    // ①「选择直播商品 / 通过一口价发品」= 选发品方式页，商品还没添加；
    // ②「0/150 已添加到直播」= 明确 0 件。
    // 1546 日志根因：15:45:51 明明在「选择直播商品|一口价 直播拍卖|通过一口价发品|添加商品」
    // 页（0 件），却因本函数把「一口价」误认作已加好页，提前把 didAddGoods 锁 YES，
    // 导致「点添加商品/点直播商品集/选圆圈/全部添加」全被禁，反而放行「点完成」把页面打退回上一页。
    if ([self text:joined containsAny:@[@"选择直播商品", @"通过一口价发品",
                                        @"0/150", @"0 / 150", @"0/150已添加到直播"]]) return NO;
    BOOL onPickPanel = [self text:joined containsAny:@[@"一口价", @"商品 脚本",
                                                       @"团购", @"公告板", @"含商品推介的直播",
                                                       @"直播拍卖"]];
    if (!onPickPanel) return NO;
    // 必须真有「已售出 N 件」或明确价格，才算已加好商品（不再仅凭页面特征词就下结论）
    BOOL hasSold = [joined containsString:@"已售出"];
    BOOL hasPrice = NO;
    for (NSDictionary *item in items) {
        NSString *t = item[@"text"] ?: @"";
        if ([t containsString:@"已售出"] || [t containsString:@"＄"] ||
            [t containsString:@"$"] || [t containsString:@"￥"]) {
            hasPrice = YES;
            break;
        }
    }
    return hasSold || hasPrice;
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
    [NSUserDefaults.standardUserDefaults setBool:NO forKey:kSNAutoResumeKey];  // v1240：违规熔断后重进不自动开播，须手动重新启用
    [NSUserDefaults.standardUserDefaults synchronize];
    self.chain = nil;
    self.fuseAfterClose = NO;
    self.pendingOpenDate = nil;
    [self resetExplainState];
    SNWriteLog(@"【熔断】已彻底停止自动开播，直到手动重新启用");
}

#pragma mark - 主循环

- (void)scanOnce {
    // v1241：每秒刷新常亮保活（显示唤醒断言 + idleTimerDisabled），
    // 只要 TikTok 前台在跑自动程序，屏幕就不会自动熄灭/锁屏，SN 的 OCR 与点击不中断。
    SNKeepScreenAwake();
    // 倒计时浮条每秒都刷新，哪怕 OCR 正在进行也不停，一眼证明程序还活着
    [self refreshMiniBar];
    if (self.scanning) return;   // 上一轮没跑完，直接跳过，绝不堆积
    // 日志窗口开着时，只要有新日志就自动滚动显示（无需手动点刷新，方便直接截图发我）
    if (self.logPanel && !self.logPanel.hidden) {
        NSMutableArray *ring = SNLogRing();
        NSString *newest = nil;
        @synchronized (ring) { newest = ring.lastObject; }
        if (newest && ![newest isEqualToString:self.lastShownLogLine]) {
            [self refreshLogPanel];
        }
    }
    // 每次心跳只刷新浮条倒计时（纯 UI，不抓屏不 OCR，几乎零开销）
    [self updateOverlayWithText:nil];

    // 页面采集模式：以前这里单独 return 把自动运行整个短路（用户开采集后程序就不走了）。
    // 现在改为与自动运行共用同一条 OCR 通路：采集只「顺带记一屏」，绝不 return、绝不抢占，
    // 采集开关开着时自动开播/讲解/下播照常运行，同时每屏都登记进页面图鉴。
    // 熔断或用户点「■ 停止全部」：只刷浮条，绝不 OCR、绝不点任何东西
    if (self.fused || self.stoppedByUser) return;

    // v1248：夜间 00:30~06:00 休眠窗口——绝不在休眠时段循环开播；
    //   00:30~00:35 停手不下播链（给 00:30 下播动作走完、00:32 守护关 TikTok 的时间差），
    //   00:35 后守护仍未在线才兜底关闭 TikTok；06:00 由守护重开后再自动开播
    if (snNightLimitEnabled && SNInNightSleepWindow() && self.chain.count == 0) {
        if (SNInNightKillFallback()) {
            SNWriteLog(@"【v1248 夜间兜底】已过 00:35 守护仍未关 TikTok，dylib 自行关闭等待 06:00 重开");
            exit(0);
        }
        return;
    }

    // v1231：系统级「电池电量不足」弹窗探测（纯读电量，不 OCR，开销极低）。
    // 电量跌破 20/10/5% 档位时 iOS 必弹系统弹窗，它模态挡住所有触摸会导致卡屏；
    // 首次运行只记录档位不点，之后每次跨档下降延迟 1.2 秒点弹窗左「关闭」。
    UIDevice *snDev = [UIDevice currentDevice];
    snDev.batteryMonitoringEnabled = YES;
    float snLvl = snDev.batteryLevel;
    if (snLvl >= 0) {
        NSInteger bucket = snLvl <= 0.05 ? 1 : (snLvl <= 0.10 ? 2 : (snLvl <= 0.20 ? 3 : 4));
        NSInteger prev = self.lastBatteryBucket;
        self.lastBatteryBucket = bucket;
        if (prev > 0 && bucket < prev && bucket <= 3) {
            SNWriteLog([NSString stringWithFormat:@"【系统电量不足弹窗】电量跌至%.0f%%（跨档），1.2秒后自动点系统弹窗「关闭」防卡屏", snLvl * 100]);
            __weak typeof(self) ws = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [ws snDismissSystemLowBatteryIfNeeded];
            });
        }
    }

    // 测试版：点「一键开播」后延迟到点，启动自适应开播
    if (self.pendingOpenDate && [[NSDate date] timeIntervalSinceDate:self.pendingOpenDate] >= 0) {
        self.pendingOpenDate = nil;
        [self startAdaptiveReopen];
        [self refreshPanelInfo];
        SNWriteLog(@"测试版：延迟到点，启动自适应开播");
    }

    BOOL chainActive = self.chain.count > 0;   // 正在执行关播/重开/违规下播链
    NSDate *now = [NSDate date];
    BOOL dueViolation = !self.lastViolationScan ||
        [now timeIntervalSinceDate:self.lastViolationScan] >= kSNViolationGap;
    // 空闲时每 30 秒巡检一次系统「电量低」弹窗（只扫中间区，开销极低，避免卡屏）
    BOOL dueLowScan = !chainActive && !self.adaptiveMode &&
        (!self.lastLowScanTime || [now timeIntervalSinceDate:self.lastLowScanTime] >= 30.0);
    // 到点：不管是「到下播时间」还是「到循环重开时间」，都要全屏 OCR 执行动作
    BOOL dueFire = self.nextFireDate && [now timeIntervalSinceDate:self.nextFireDate] >= 0;
    // 讲解：正在执行讲解子流程，或到了随机讲解时刻（仅在直播中、非下播链时）
    BOOL explainActive = self.explainPhase > 0;
    BOOL dueExplain = !chainActive && !self.adaptiveMode &&
        self.nextExplainDate && [now timeIntervalSinceDate:self.nextExplainDate] >= 0;
    // v1250：零 GMV 巡检——播满 1 小时后、直播中、非下播链/自适应，每 60 秒全屏 OCR 一次看「归因 GMV」是否 0.00
    BOOL dueGmvCheck = snZeroGmvAutoClose && !chainActive && !self.adaptiveMode &&
        self.nextIsClose && self.cycleStart && !self.zeroGmvCutShort && !SNInNightSleepWindow() &&
        [now timeIntervalSinceDate:self.cycleStart] >= snZeroGmvCheckAfterSec &&
        (!self.lastGmvScanTime || [now timeIntervalSinceDate:self.lastGmvScanTime] >= 60.0);

    // 平时：没到违规/电量低巡检、没到开关播时间、也没讲解任务、也没开采集 → 完全不 OCR，不占资源
    if (!chainActive && !dueViolation && !dueLowScan && !dueFire && !explainActive && !dueExplain && !dueGmvCheck && !self.collectMode) return;

    // 自适应重开 / 商品讲解 / 页面采集时每 2 秒 OCR 一次，避免老 iPhone 连续抓屏卡顿
    if ((self.adaptiveMode || explainActive || self.collectMode) && self.lastScanTime &&
        [now timeIntervalSinceDate:self.lastScanTime] < 2.0) return;
    self.lastScanTime = now;

    // 只有「空闲 + 违规/电量低巡检到期 + 没到开关播时间 + 没讲解 + 没开采集」才只扫中间弹窗区；
    // 执行链或采集或零GMV巡检时全屏识别，保证采集能记全每一屏文字、GMV标签和坐标
    BOOL centerOnly = (!chainActive && !dueFire && !explainActive && !dueExplain && !dueGmvCheck && !self.collectMode &&
                       (dueViolation || dueLowScan));
    if (centerOnly) {
        if (dueViolation) self.lastViolationScan = now;
        if (dueLowScan) self.lastLowScanTime = now;
    }
    if (dueGmvCheck) self.lastGmvScanTime = now;

    self.scanning = YES;
    @autoreleasepool {
        // 主线程只做抓屏（快），OCR 放到后台，避免卡住 TikTok 主线程
        UIImage *img = [self captureScreenOnMain];
        if (!img) { self.scanning = NO; return; }
        CGSize imgSize = img.size;
        __weak typeof(self) weakSelf = self;
        weakSelf.lastCapturedImage = img;  // v1236：供滑块分支复用同一张抓屏做本地缺口识别
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
            @autoreleasepool {
                [weakSelf ocrImage:img centerOnly:centerOnly completion:^(NSArray<NSDictionary *> *items) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        // 过滤掉浮层自身可能出现的中文词，双保险，防止自识别
                        NSArray *overlayWords = @[@"[SN]", @"点这里", @"自动关播", @"倒计时",
                                                  @"重新启用", @"执行中", @"已因违规", @"设置自动",
                                                  @"【测试版】", @"秒后进入开播", @"商品讲解(每",
                                                  @"找序号1的讲解", @"找序号1的取消讲解",
                                                  @"讲解完成，", @"讲解超时，", @"待找「讲解」",
                                                  @"待找「取消讲解」", @"认出序号1", @"已点取消讲解",
                                                  @"已点购物袋", @"等待讲解成功标志", @"讲解按钮与序号1"];
                        NSMutableArray *clean = [NSMutableArray array];
                        for (NSDictionary *i in items) {
                            NSString *t = i[@"text"];
                            BOOL isSelf = NO;
                            for (NSString *w in overlayWords) {
                                if ([t containsString:w]) { isSelf = YES; break; }
                            }
                            if (!isSelf) [clean addObject:i];
                        }
                        // v1237：剔除 dycj/VcamTang 浮层面板上的按钮文字（相册/镜像/直连/旋转/内录/恢复），
                        //        否则会被当成 TikTok 页面触发「新页面」与「迷路强制退回主页」去点它的浮层。
                        // v1242：v1234 点击基线模式下不做 dycj OCR 剔除（v1234 无此逻辑、已验证能跑通）
                        BOOL dycjOn = snV1234ClickBaseline ? NO : [weakSelf snHasDycjOverlayWindow];
                        if (!snV1234ClickBaseline && !dycjOn) {
                            NSMutableString *tmp = [NSMutableString string];
                            for (NSDictionary *i in clean) { NSString *t = i[@"text"]; if (t) [tmp appendString:t]; }
                            for (NSString *w in SNDycjPanelStrongWords()) {
                                if ([tmp containsString:w]) { dycjOn = YES; break; }
                            }
                        }
                        if (dycjOn) {
                            NSArray *filtered = [weakSelf snFilterDycjItems:clean];
                            if (filtered.count != clean.count) {
                                SNWriteLog([NSString stringWithFormat:@"【v1237 检测到 dycj 浮层】已从识别结果剔除 %lu 个它的按钮，不当页面/不误点（建议改用 dycj 双按钮版并保持收起）",
                                            (unsigned long)(clean.count - filtered.count)]);
                                clean = [filtered mutableCopy];
                            }
                        }
                        NSMutableArray *texts = [NSMutableArray array];
                        for (NSDictionary *i in clean) [texts addObject:i[@"text"]];
                        NSString *joined = texts.count ? [texts componentsJoinedByString:@" | "] : @"(无文字)";
                        weakSelf.lastOcrText = joined;
                        // 识别文字去重：同一屏连续识别不重复刷日志，避免冲掉关键点击/自愈记录
                        if (![joined isEqualToString:weakSelf.lastLoggedOcr]) {
                            weakSelf.lastLoggedOcr = joined;
                            SNWriteLog([@"识别: " stringByAppendingString:joined]);
                        }
                        // 采集开关开着时，把本屏文字与每个按钮坐标顺带登记进页面图鉴，
                        // 与自动运行共用这一次抓屏/OCR，不再单独 return 把自动运行短路
                        if (weakSelf.collectMode) {
                            [weakSelf recordCollectPageWithItems:clean text:joined size:imgSize];
                            [weakSelf refreshPanelInfo];
                        }
                        [weakSelf handleItems:clean text:joined size:imgSize];
                        [weakSelf updateOverlayWithText:joined];
                        weakSelf.scanning = NO;
                    });
                }];
            }
        });
    }
}

// 直播间稳定特征识别：即使不是按规则13正常点「开启直播」进来的（例如误触/蒙进/手动帮忙），
// 只要屏幕上出现直播间专属文字，就认定「已经开播」，立刻停手并接管下播+讲解，
// 绝不让自适应规则继续把直播间当拍摄页/开播准备页乱点（此前会点到特效、点到结束直播）。
- (BOOL)isLiveRoomScreen:(NSString *)joined {
    NSArray *liveWords = @[@"我们正在通知观众", @"你已开始直播", @"感谢参与 LIVE", @"感謝參與 LIVE",
                           @"继续加油", @"繼續加油", @"以嘉宾身份加入", @"以嘉賓身份加入",
                           @"礼物展馆", @"禮物展館", @"每日排行榜", @"人气直播", @"人氣直播",
                           @"总观看次数", @"總觀看次數", @"结束直播？分享你的直播", @"結束直播？分享你的直播",
                           @"欢迎使用 TikTok 直播", @"主播必须年满", @"主播必领年满", @"LIVE FEST"];
    if (![self text:joined containsAny:liveWords]) return NO;
    // 排除直播总结页（总结页也含「观众/送礼者/新粉丝」，不能误判成还在直播中）
    NSArray *summaryWords = @[@"太棒了", @"向 Livo 提问", @"自动规划下场直播", @"直播总结", @"LIVE summary"];
    if ([self text:joined containsAny:summaryWords]) return NO;
    return YES;
}

// 进入直播状态：锁定下播时长、开始下播倒计时、安排首次商品讲解，并关闭自适应开播（停手）。
// 自适应「蒙进直播间」与「规则13正常点开播」统一走这里，避免两处逻辑漂移。
- (void)enterLiveSessionWithReason:(NSString *)reason {
    self.adaptiveMode = NO;
    self.adaptiveFlags = [NSMutableSet set];
    self.ruleLastRun = [NSMutableDictionary dictionary];
    self.stuckRecoverCount = 0;
    self.lastAdaptiveTapTime = nil;
    self.lastGoodStageTime = nil;
    self.forcedBackHomeUntil = nil;
    self.lastAdaptiveTapTag = nil;
    self.lastTapOcrText = nil;
    // v1249：每轮开播都重新随机 90~170 分钟（1小时30分~2小时50分）下播，时长不固定，避免被系统检测规律
    self.nextCloseMin = SNRandRange(kSNCloseMinLo, kSNCloseMinHi);
    self.cycleStart = [NSDate date];
    self.nextFireDate = [self.cycleStart dateByAddingTimeInterval:self.nextCloseMin * 60.0];
    // v1247：夜间限制——本轮下播时刻绝不晚于当天 00:30，到点下播并关闭 TikTok
    if (snNightLimitEnabled) {
        NSDate *cap = SNNextNightCloseDate();
        if ([cap timeIntervalSinceDate:self.nextFireDate] < 0) {
            self.nextFireDate = cap;
            SNWriteLog(@"【v1247 夜间限制】本轮下播被钳制到凌晨 00:30（到点下播并关闭 TikTok，06:00 由守护重开）");
        }
    }
    self.nextIsClose = YES;
    self.explainPhase = 0;
    self.explainEnterTime = nil;
    self.explainFirstDone = NO;
    self.zeroGmvCutShort = NO;   // v1250：新一轮开播，清零上轮零GMV标记
    self.lastGmvScanTime = nil;
    self.nextExplainDate = [[NSDate date] dateByAddingTimeInterval:kSNExplainDelay];
    self.explainStatus = @"开播后即将点商品讲解";
    SNWriteLog([NSString stringWithFormat:@"【%@】已开播并停手：%.0f 分钟后自动下播（循环剩 %ld 次）；%.0f 秒后首次商品讲解",
                reason, self.nextCloseMin, (long)self.loopLeft, kSNExplainDelay]);
    [self refreshPanelInfo];
}

// v1231：iOS 系统级「电池电量不足」弹窗（SpringBoard 弹出，还剩 20% 电量，按钮「关闭/低电量模式」）
// 不在 TikTok 的 window 里，抓屏只画 TikTok window，OCR 永远看不到它，纯词表识别对它无效。
// 它模态拦截所有触摸，导致 HID 真触摸全被吃掉、页面点不动、连点未变→迷路打转→卡死。
// 解决：用系统电量 API 检测「电量跌破 20/10/5% 档位」或「点击被拦截期间电量≤20%且未充电」，
// 直接向弹窗左「关闭」按钮坐标发 HID 真触摸关掉它（不改系统省电模式、不影响直播）。
// 返回 YES 表示本次已点「关闭」，调用方应跳过本轮其它点击并稍等弹窗消失。
- (BOOL)snDismissSystemLowBatteryIfNeeded {
    UIDevice *dev = [UIDevice currentDevice];
    dev.batteryMonitoringEnabled = YES;
    float level = dev.batteryLevel;   // -1 = 无法获取（如模拟器/充电态未知）
    UIDeviceBatteryState st = dev.batteryState;
    if (level < 0 || level > 0.21) return NO;
    // 正在充电时系统不会弹「电量不足」，避免误点正常页面
    if (st == UIDeviceBatteryStateCharging || st == UIDeviceBatteryStateFull) return NO;
    // 节流：距上次点「关闭」不足 6 秒不再点，防止连点误触
    if (self.lastSysLowCloseTime &&
        [[NSDate date] timeIntervalSinceDate:self.lastSysLowCloseTime] < 6.0) return NO;
    self.lastSysLowCloseTime = [NSDate date];
    CGSize ws = [self baseWindow].bounds.size;
    CGPoint p = CGPointMake(kSNPointSysLowClose.x * ws.width, kSNPointSysLowClose.y * ws.height);
    [self tapAtPoint:p];
    [self markTap];
    SNWriteLog([NSString stringWithFormat:@"【系统电量不足弹窗】电量%.0f%%，弹窗属系统层遮挡触摸，自动点左「关闭」(%.0f,%.0f)避免卡屏（不改低电量模式）",
                level * 100, p.x, p.y]);
    return YES;
}

- (void)handleItems:(NSArray<NSDictionary *> *)items text:(NSString *)joined size:(CGSize)size {
    if (self.fused || self.stoppedByUser) return;   // 熔断或手动停止后什么都不做

    // 0) 系统「电量低」弹窗：不点确定会卡住整个屏幕，导致后面所有自动操作失效。
    //    最高优先级识别，点弹窗里的「确定」关掉它（带 6 秒节流防连点）。
    if ([self text:joined containsAny:SNLowBatteryWords()]) {
        if (self.lastLowBatteryTime &&
            [[NSDate date] timeIntervalSinceDate:self.lastLowBatteryTime] < 6.0) return;
        self.lastLowBatteryTime = [NSDate date];
        BOOL tapped = NO;
        for (NSString *cw in SNConfirmWords()) {
            CGPoint p;
            if ([self items:items hitKeyword:cw size:size tapX:0.5 minY:0 point:&p]) {
                [self tapAtPoint:p];
                [self markTap];
                tapped = YES;
                SNWriteLog([NSString stringWithFormat:@"【电量低提示】点「%@」关闭系统弹窗 (%.0f,%.0f)，避免卡屏", cw, p.x, p.y]);
                break;
            }
        }
        if (!tapped) {
            CGPoint p;
            if ([self hitCloseSymbol:items size:size point:&p]) {
                [self tapAtPoint:p];
                [self markTap];
                SNWriteLog([NSString stringWithFormat:@"【电量低提示】未找到确定，点X关闭 (%.0f,%.0f)", p.x, p.y]);
            }
        }
        [self refreshPanelInfo];
        return;
    }

    // 0.2) v1236 滑块/图形验证码：本地缺口识别 + 拟人 HID 滑动自动过关（不联网、不需卡密）。
    //      滑块弹窗会模态挡住所有正常操作，必须最优先处理；过完再继续开播/讲解/下播链。
    //      v1242：v1234 点击基线模式下关闭（拟人 HID 长距离滑动会误触发「画面跳到别处」）。
    if (!snV1234ClickBaseline && [self text:joined containsAny:SNSliderWords()]) {
        if ([self snHandleSliderWithImage:self.lastCapturedImage text:joined size:size]) {
            [self refreshPanelInfo];
            return;
        }
        // 没识别出可靠缺口不盲滑：交给其它规则（如关闭符号/下播链），下一轮再试
    }

    // 0.4) v1234 误进「直播推广 / 付费投流」页紧急退回（最高优先级，防止误扣费+卡死）：
    //      0042 日志证实 21:41:37「商店」被 OCR 拆成「商」「店」，点企业回退点 (0.86,0.60)
    //      点进了「直播推广 / 设置预算和期限 / 付款中」付费页，卡 40 分钟且出现「付款中」危险信号。
    //      命中付费页特征词时，只点左上 X/返回退回，绝不点「开始/付款/继续」，并清状态重走。
    if ([self text:joined containsAny:SNPromotionPageWords()]) {
        if (self.lastPromoExitTime &&
            [[NSDate date] timeIntervalSinceDate:self.lastPromoExitTime] < 6.0) return;
        self.lastPromoExitTime = [NSDate date];
        CGPoint p = CGPointZero;
        BOOL hit = [self hitCloseSymbol:items size:size point:&p];
        if (!hit) p = CGPointMake(kSNPointCloseX.x * size.width, kSNPointCloseX.y * size.height);
        [self tapAtPoint:p];
        [self markTap];
        // 误进付费页属于迷路：清掉规则冷却与进度标记，下一轮重新起步
        self.ruleLastRun = [NSMutableDictionary dictionary];
        self.lastGoodStageTime = [NSDate date];
        SNWriteLog([NSString stringWithFormat:@"【误进付费推广页·紧急退回】点左上X/返回(%.0f,%.0f)并清状态重走，不点开始/付款｜%@",
                    p.x, p.y, joined]);
        [self refreshPanelInfo];
        return;
    }

    // 0.5) v1233/v1234/v1237 TikTok 正向「成就/进度」弹窗（非违规，最高优先级拦在违规检测前）：
    //      弹窗含「开播 25 次且无任何违规行为」，带「违规」二字会被违规词表误命中而误熔断；
    //      且挡在起步区左上无 X、迷路强制退回只点 (27,76) 点不掉 → 迷路自愈疯狂刷屏。
    //      v1234：必须 OCR 真的命中底部「关闭」按钮才点，找不到就不点（不再兜底点 (0.50,0.91)，
    //      否则会把「直播中心」总结页误当成成就弹窗连点无效坐标）。
    //      v1237：词表补齐「新成就已解锁 / 你的直播，成就 / 你的直播总时长 / 此刻！」这套
    //      下播激励全屏弹窗（2216 日志 20:12:44 起卡了近 5 分钟的真凶）；点关闭改用
    //      snTapModalClose（先底部「关闭」→ 全屏「关闭/知道了」→ X/<），不再只认 minY≥0.75。
    if ([self text:joined containsAny:SNAchievementWords()] &&
        ![self text:joined containsAny:SNStrongViolationWords()] &&
        ![self text:joined containsAny:SNLiveCenterSummaryWords()]) {
        if (self.lastAchieveCloseTime &&
            [[NSDate date] timeIntervalSinceDate:self.lastAchieveCloseTime] < 4.0) return;
        if (![self snTapModalCloseWithItems:items size:size reason:@"成就弹窗·非违规"]) return;
        self.lastAchieveCloseTime = [NSDate date];
        self.lastGoodStageTime = [NSDate date];  // 成就弹窗属正常流程，别让迷路看门狗误判
        // v1237：弹窗清掉后，下播链/自适应都应立刻继续，别停在旧步骤上
        self.sameRuleTapCount = 0;
        self.lastTapOcrText = nil;
        self.lastAdaptiveTapTag = nil;
        [self refreshPanelInfo];
        return;
    }

    // 0.55) v1237 误入「收件箱 / 消息」页紧急退回（2216 日志 14:08:38 下播后误进收件箱页）：
    //       只点左上 X/< 退回，绝不点页面里的「创建/2026回顾」等入口。
    //      v1242：v1234 点击基线模式下关闭（避免误命中后多点左上 X 导致画面跳转）。
    if (!snV1234ClickBaseline &&
        [self text:joined containsAny:SNInboxPageWords()] &&
        ![self text:joined containsAny:@[@"首页", @"推荐", @"关注", @"粉丝"]]) {
        if (self.lastInboxExitTime &&
            [[NSDate date] timeIntervalSinceDate:self.lastInboxExitTime] < 6.0) return;
        self.lastInboxExitTime = [NSDate date];
        CGPoint p = CGPointZero;
        if (![self hitCloseSymbol:items size:size point:&p]) {
            p = CGPointMake(kSNPointCloseX.x * size.width, kSNPointCloseX.y * size.height);
        }
        [self tapAtPoint:p];
        [self markTap];
        self.ruleLastRun = [NSMutableDictionary dictionary];
        self.lastGoodStageTime = [NSDate date];
        SNWriteLog([NSString stringWithFormat:@"【误进收件箱/消息页·紧急退回】点左上X/返回(%.0f,%.0f)并清状态重走｜%@",
                    p.x, p.y, joined]);
        [self refreshPanelInfo];
        return;
    }

    // 0.6) v1235 直播结束后「新粉丝关注 / 通知横幅」浮层自动关闭（挡住总结页 X / 主页「+」按钮）：
    //      直播结束页叠加新粉丝关注卡片 + 横幅通知，HID 真触摸落在横幅上导致按钮点不到、下播链/重开卡住。
    //      命中关注/通知特征且非真违规时，只点明确的「关闭/知道了/X/<」清掉遮挡，
    //      绝不点「查看/关注/查看主页」以免跳转；带 4 秒节流防连点，找不到明确关闭按钮就不盲点。
    //      v1242：v1234 点击基线模式下关闭（避免误命中「关注/新粉丝」后多点关闭导致画面跳转）。
    if (!snV1234ClickBaseline &&
        [self text:joined containsAny:SNFollowNoticeWords()] &&
        ![self text:joined containsAny:SNStrongViolationWords()]) {
        if (self.lastFollowNoticeTime &&
            [[NSDate date] timeIntervalSinceDate:self.lastFollowNoticeTime] < 4.0) return;
        CGPoint p = CGPointZero;
        BOOL hit = [self items:items hitKeyword:@[@"关闭", @"知道了", @"忽略", @"跳过",
                                                  @"Close", @"Dismiss", @"ปิด", @"ปิดหน้าต่าง"]
                          size:size tapX:0.5 minY:0 point:&p];
        BOOL bySymbol = NO;
        if (!hit) {
            bySymbol = [self hitCloseSymbol:items size:size point:&p];
            hit = bySymbol;
        }
        if (!hit) return;   // 没有明确关闭按钮就不盲点，交给其它规则处理
        self.lastFollowNoticeTime = [NSDate date];
        [self tapAtPoint:p];
        [self markTap];
        self.lastGoodStageTime = [NSDate date];  // 清遮挡属正常流程，别让迷路看门狗误判
        SNWriteLog([NSString stringWithFormat:@"【新粉丝关注/通知横幅·自动关闭】点%@(%.0f,%.0f)清掉遮挡，继续下播/重开｜%@",
                    bySymbol ? @"X/<" : @"关闭/知道了", p.x, p.y, joined]);
        [self refreshPanelInfo];
        return;
    }

    // 1) 违规检测（最高优先级）：15 分钟低频 + 只扫中间弹窗区，命中即立即处理
    if ([self text:joined containsAny:SNViolationWords()]) {
        if (self.lastViolationTime &&
            [[NSDate date] timeIntervalSinceDate:self.lastViolationTime] < 12.0) return;
        self.lastViolationTime = [NSDate date];
        SNWriteLog([@"【检测到违规】" stringByAppendingString:joined]);

        // 点弹窗里的「确定」；没找到确定就点 X（按用户要求：点 X 或确定）
        BOOL tappedConfirm = NO;
        for (NSString *cw in SNConfirmWords()) {
            CGPoint p;
            if ([self items:items hitKeyword:cw size:size tapX:0.5 minY:0 point:&p]) {
                [self tapAtPoint:p];
                [self markTap];
                tappedConfirm = YES;
                break;
            }
        }
        if (!tappedConfirm) {
            CGPoint p;
            if ([self hitCloseSymbol:items size:size point:&p]) {
                [self tapAtPoint:p];
                [self markTap];
            }
        }
        // 已被取消：已自动下播，直接熔断；否则：点开关+立即结束再熔断，循环停止
        if ([self text:joined containsAny:SNCancelledWords()]) {
            self.adaptiveMode = NO;
            [self fuseNow];
        } else {
            self.adaptiveMode = NO;   // 切到固定下播链，避免 chainDone 误判为开播完成
            self.chain = [self closeChain];
            self.stepIndex = 0;
            self.stepEnterTime = [NSDate date];
            self.fuseAfterClose = YES;
            SNWriteLog(@"【违规下播】点X/确定后执行关播(开关+立即结束)，完成后熔断、循环停止");
        }
        [self refreshPanelInfo];
        return;
    }

    // 1.5) 直播间识别守卫：只要自适应开播过程中已进入直播间（哪怕是蒙进/误触/手动推进的），
    //      立刻停手、锁定下播与讲解，绝不让规则表继续把直播间当开播准备页乱点。
    //      注意：自适应模式 self.chain 被设为占位数组(@{adaptive:@YES})，count==1 而非 0，
    //      旧版加的 chain.count==0 条件导致这条守卫永远不触发（进直播间后不下播不讲解还乱点）。
    //      下播链执行时 adaptiveMode 必为 NO，故只判 adaptiveMode 即可，不会干扰关播。
    if (self.adaptiveMode && [self isLiveRoomScreen:joined]) {
        [self enterLiveSessionWithReason:@"识别到已在直播间"];
        return;
    }

    // 2) 自适应重开模式：按屏幕文字识别页面决定动作（不依赖固定步数）
    if (self.adaptiveMode) {
        [self runAdaptiveWithItems:items text:joined size:size];
        return;
    }

    // 3) 正在执行固定的下播/违规链
    if (self.chain.count) {
        [self runCurrentStepWithItems:items text:joined size:size];
        return;
    }

    // 3.4) v1250 零 GMV 提前下播：播满 1 小时、直播中、OCR 识别到「归因 GMV 0.00」（1 小时零成交），
    //      立即提前下播，下播后等 10 分钟重开，不干耗满随机 90~170 分钟。
    //      只认「归因 GMV」标签 + 邻近纯 0 金额，判定保守；抓不到就不触发、走原随机时长。
    if (snZeroGmvAutoClose && !self.chain.count && !self.adaptiveMode &&
        self.nextIsClose && self.cycleStart && !self.zeroGmvCutShort &&
        !SNInNightSleepWindow() &&
        [[NSDate date] timeIntervalSinceDate:self.cycleStart] >= snZeroGmvCheckAfterSec &&
        SNZeroGmvDetected(items)) {
        self.zeroGmvCutShort = YES;
        self.lastGmvScanTime = [NSDate date];
        self.nextFireDate = [NSDate date];   // 立刻到点，避免后续巡检又重复触发
        [self resetExplainState];
        self.chain = [self closeChain];
        self.stepIndex = 0;
        self.stepEnterTime = [NSDate date];
        SNWriteLog(@"【v1250 零GMV提前下播】播满1小时且「归因GMV=0.00」（1小时零成交），提前下播，下播后等10分钟重开");
        [self runCurrentStepWithItems:items text:joined size:size];
        return;
    }

    // 3.5) 商品讲解子流程（直播中、空闲、且还没到下播时间时执行；下播优先）
    BOOL beforeClose = self.nextIsClose &&
        (!self.nextFireDate || [[NSDate date] timeIntervalSinceDate:self.nextFireDate] < 0);
    if (beforeClose && (self.explainPhase > 0 ||
        (self.nextExplainDate && [[NSDate date] timeIntervalSinceDate:self.nextExplainDate] >= 0))) {
        if (self.explainPhase == 0) {
            self.explainPhase = 1;
            self.explainEnterTime = [NSDate date];
            SNWriteLog(self.explainFirstDone
                       ? @"到点：开始【重复讲解】（点购物袋→认准序号1→点取消讲解→点讲解→点空白收起）"
                       : @"到点：开始【首次讲解】（点购物袋→认准序号1→点讲解→点空白收起）");
        }
        [self runExplainWithItems:items text:joined size:size];
        return;
    }

    // 4) 空闲：到下播时间 → 执行下播；下播后等 1~5 分 → 自动循环再开播
    if (self.nextFireDate && [[NSDate date] timeIntervalSinceDate:self.nextFireDate] >= 0) {
        if (self.nextIsClose) {
            [self resetExplainState];   // 下播优先，清掉可能残留的讲解步骤
            self.chain = [self closeChain];
            SNWriteLog(@"到点：开始执行下播流程");
            self.stepIndex = 0;
            self.stepEnterTime = [NSDate date];
            [self runCurrentStepWithItems:items text:joined size:size];
        } else if (self.loopLeft > 0) {
            SNWriteLog(@"到点：开始第 N 次循环开播");
            [self startAdaptiveReopen];
            [self runAdaptiveWithItems:items text:joined size:size];
        }
    }
}

- (void)chainDone {
    BOOL wasAdaptiveOpen = self.adaptiveMode;   // YES=自适应开播流程完成（点到了「开启直播」）
    SNWriteLog([NSString stringWithFormat:@"【%@流程完成】",
        self.fuseAfterClose ? @"违规下播" : (wasAdaptiveOpen ? @"一键开播" : @"下播")]);
    self.chain = nil;
    self.adaptiveMode = NO;
    self.adaptiveFlags = [NSMutableSet set];
    self.ruleLastRun = [NSMutableDictionary dictionary];
    if (self.fuseAfterClose) {
        [self fuseNow];
        return;
    }
    if (wasAdaptiveOpen) {
        // 开播成功 → 统一进入直播状态（锁定本轮下播分钟、开始倒计时、安排首次讲解）
        [self enterLiveSessionWithReason:@"自适应点开播成功"];
    } else {
        // 下播完成 → 清讲解状态，循环次数减 1，若还有次数则等（测试版 30 秒 / 正式版 1~5 分）再开播
        [self resetExplainState];
        if (self.loopLeft > 0) {
            self.loopLeft -= 1;   // 仅本次运行内递减，不写盘；重开软件自动回到 99 次
        }
        // v1248：夜间 00:30 这次下播完成后停手、不再循环开播，但【不关闭 TikTok】，
        //   留出时间差让 00:32 的守护去强杀关闭；06:00 由守护重开后自动开播
        if (snNightLimitEnabled && SNInNightSleepWindow()) {
            self.nextIsClose = NO;
            self.nextFireDate = nil;
            SNWriteLog(@"【v1248 夜间下播完成】00:30 已下播并停手（不再开播），等待守护 00:32 关闭 TikTok、06:00 重开");
            [self refreshPanelInfo];
            return;
        }
        if (self.loopLeft <= 0) {
            self.nextIsClose = NO;
            self.nextFireDate = nil;
            self.zeroGmvCutShort = NO;
            SNWriteLog(@"下播完成，循环次数已用完，已停止");
        } else {
            // v1250：零 GMV 提前下播 → 等 10 分钟再重开；其余走原测试版 30 秒 / 正式版 1~5 分
            NSTimeInterval wait = self.zeroGmvCutShort
                ? snZeroGmvReopenSec
                : (kSNTestMode ? kSNTestReopenSec : [self defaultReopenWaitMin] * 60.0);
            BOOL wasZeroGmv = self.zeroGmvCutShort;
            self.zeroGmvCutShort = NO;
            self.nextReopenMin = wait / 60.0;
            self.nextFireDate = [[NSDate date] dateByAddingTimeInterval:wait];
            self.nextIsClose = NO;
            SNWriteLog([NSString stringWithFormat:@"下播完成，%.0f 秒后自动循环再开播（循环剩 %ld 次）%@",
                        wait, (long)self.loopLeft, wasZeroGmv ? @"【零GMV提前下播·等10分钟】" : @""]);
        }
    }
    [self refreshPanelInfo];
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

    // v1237：模态弹窗步骤（只有底部「关闭」、左上无 X）——先按 OCR 点「关闭/知道了」，
    //        命中就前进；都没命中才走下面的固定坐标（总结页左上 X）。
    if ([step[@"modalClose"] boolValue]) {
        if (self.lastSummaryCloseTime &&
            [[NSDate date] timeIntervalSinceDate:self.lastSummaryCloseTime] < 3.0) return;
        if ([self snTapModalCloseWithItems:items size:size
                                    reason:[NSString stringWithFormat:@"下播链·步骤「%@」", step[@"name"]]]) {
            self.stepIndex++;
            self.stepEnterTime = [NSDate date];
            return;
        }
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
    // v1237：模态弹窗步骤只给 12 秒——超时也必须前进，否则弹窗会一直模态挡住后续所有点击
    NSTimeInterval limit = step[@"choices"] ? 20.0 : ([step[@"modalClose"] boolValue] ? 12.0 : 45.0);
    if (waited >= limit) {
        SNWriteLog([NSString stringWithFormat:@"步骤「%@」等待超时，跳过", step[@"name"]]);
        self.stepIndex++;
        self.stepEnterTime = [NSDate date];
    }
}

#pragma mark - 进程内点击

// 构造合成 UITouch：补全 _touchIdentifier 等私有字段，尽量贴近系统真实触摸，
// 否则 TikTok 底部「直播」这类靠手势识别器的自定义 view 会不认合成触摸。
// 抓取真实手指 UITouch 的全部私有字段快照：遍历 UITouch 所有 ivar，
// 对象类型 retain、值类型用 NSValue 包装，供后续克隆出结构完整的合成触摸。
// 根因：圆圈命中链 L0~L7 全是 UILynxView、无任何手势识别器，靠 Lynx 引擎读
// UITouch 底层字段（压力/时间戳/_path/_touchLocation 等）做 hit-test；
// 旧版 [[UITouch alloc] init] 只填 8 个字段，Lynx 读其它 ivar 拿到空值直接丢弃。
- (void)captureRealTouchTemplate:(UITouch *)t {
    if (!t) return;
    NSMutableDictionary *snap = [NSMutableDictionary dictionary];
    unsigned int count = 0;
    Ivar *ivars = class_copyIvarList([UITouch class], &count);
    for (unsigned int i = 0; i < count; i++) {
        const char *name = ivar_getName(ivars[i]);
        const char *enc  = ivar_getTypeEncoding(ivars[i]);
        if (!name || !enc) continue;
        NSString *key = [NSString stringWithUTF8String:name];
        @try {
            if (enc[0] == '@') {
                id obj = object_getIvar(t, ivars[i]);
                if (obj) snap[key] = obj;
            } else {
                // 值类型（CGPoint/CGRect/double/NSInteger 等）用 KVC valueForKey 读出 NSValue/NSNumber
                id val = [t valueForKey:key];
                if (val) snap[key] = val;
            }
        } @catch (NSException *e) {}
    }
    free(ivars);
    if (snap.count) {
        self.realTouchTemplate = snap;
        SNWriteLog([NSString stringWithFormat:@"【真实触摸模板已学习】捕获 %lu 个 UITouch 字段，之后合成点击将克隆完整真实触摸结构",
                    (unsigned long)snap.count]);
    }
}

// v1223 核心：底层真实触摸注入。构造 IOHIDEvent 按下帧 → 0.06s 后抬起帧，
// 交给 iOS 系统转成完整真实 UITouch，走完整响应链（含 Lynx 自研引擎底层）。
- (BOOL)snRealHIDTapAtPoint:(CGPoint)point inWindow:(UIWindow *)win {
    if (!SNInitHIDSymbols()) return NO;
    SNHIDEventRef down = SNCreateHIDDigitizerEvent(point, YES);
    if (!down) return NO;
    BOOL ok = SNPostHIDDigitizerEvent(down, win);
    CFRelease(down);
    if (!ok) return NO;
    snHIDTapCount++;
    CGPoint upPoint = point;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.06 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        SNHIDEventRef up = SNCreateHIDDigitizerEvent(upPoint, NO);
        if (up) {
            SNPostHIDDigitizerEvent(up, win);
            CFRelease(up);
        }
    });
    return YES;
}

// v1236：拟人 HID 滑动（移植自 js/sw.js simulationSlide）。
// 单指不抬起、固定 fingerID：贝塞尔曲线 + 3 个随机控制点 + 50 步正弦速度 + ±2px 微颤
// + 按下停顿 80ms + 惯性过头 20~30px + 5 步回正 + 左右晃动 ±5px + 抬起。
- (void)snPerformHumanSliderFrom:(CGPoint)from to:(CGPoint)to {
    if (!SNInitHIDSymbols()) {
        SNWriteLog(@"【滑块】HID 符号未就绪，放弃拟人滑动");
        self.sliderRunning = NO;
        return;
    }
    UIWindow *win = [self baseWindow];
    if (!win) { self.sliderRunning = NO; return; }
    CGFloat sx = floorf(from.x), sy = floorf(from.y);
    CGFloat ex = floorf(to.x),   ey = floorf(to.y);
    CGFloat dist = ex - sx;
    if (dist < 15) { SNWriteLog([NSString stringWithFormat:@"【滑块】缺口距离过近(%.0f)，不滑", dist]); self.sliderRunning = NO; return; }

    // 3 个中间控制点，Y 轴随机偏移 ±15 / ±15 / ±10，让每次曲线形状不同
    CGPoint ctrl[5];
    ctrl[0] = CGPointMake(sx, sy);
    ctrl[1] = CGPointMake(sx + floorf(dist * 0.25), sy + ((CGFloat)(arc4random_uniform(30)) - 15));
    ctrl[2] = CGPointMake(sx + floorf(dist * 0.50), sy + ((CGFloat)(arc4random_uniform(30)) - 15));
    ctrl[3] = CGPointMake(sx + floorf(dist * 0.75), sy + ((CGFloat)(arc4random_uniform(20)) - 10));
    ctrl[4] = CGPointMake(ex, ey);

    int steps = 50;
    int delays[128];
    SNSliderDelays(steps, 1500, delays);
    CGPoint pos[128];
    for (int i = 0; i <= steps; i++) pos[i] = SNBezierPoint((CGFloat)i / steps, ctrl, 5);

    // 组装帧序列：每帧 = (坐标, 是否按下触摸, 距上一帧的毫秒)
    NSMutableArray<NSValue *> *ptsArr = [NSMutableArray array];
    NSMutableArray<NSNumber *> *dlyArr = [NSMutableArray array];
    NSMutableArray<NSNumber *> *touchArr = [NSMutableArray array];
    #define SN_ADD_FRAME(P, TOUCH, DELAY) do { \
        [ptsArr addObject:[NSValue valueWithCGPoint:(P)]]; \
        [touchArr addObject:@(TOUCH)]; \
        [dlyArr addObject:@(DELAY)]; \
    } while (0)

    // 起点按下 + 停顿 80ms
    SN_ADD_FRAME(pos[0], YES, 80);
    // 主滑动：贝塞尔 + 中间点 ±2px 微颤
    for (int i = 1; i <= steps; i++) {
        CGPoint p = pos[i];
        if (i < steps) {
            if (arc4random_uniform(2)) p.x += (CGFloat)(arc4random_uniform(5)) - 2;
            if (arc4random_uniform(2)) p.y += (CGFloat)(arc4random_uniform(5)) - 2;
        }
        SN_ADD_FRAME(p, YES, delays[i < steps ? i : steps]);
    }
    // 惯性过头 20~30px，分 3 步
    CGFloat over = (CGFloat)(arc4random_uniform(11)) + 20;
    SN_ADD_FRAME(CGPointMake(ex + floorf(over * 0.4), ey), YES, 80);
    SN_ADD_FRAME(CGPointMake(ex + floorf(over * 0.75), ey), YES, 80);
    SN_ADD_FRAME(CGPointMake(ex + over, ey), YES, 100);
    // 5 步慢慢回正到终点
    for (int i = 1; i <= 5; i++) {
        CGFloat rx = (ex + over) + (ex - (ex + over)) * ((CGFloat)i / 5);
        SN_ADD_FRAME(CGPointMake(rx, ey), YES, 120);
    }
    // 左右晃动 ±5px
    SN_ADD_FRAME(CGPointMake(ex - 5, ey), YES, 80);
    SN_ADD_FRAME(CGPointMake(ex, ey),     YES, 80);
    SN_ADD_FRAME(CGPointMake(ex + 5, ey), YES, 80);
    SN_ADD_FRAME(CGPointMake(ex, ey),     YES, 100);
    // 抬起
    SN_ADD_FRAME(CGPointMake(ex, ey), NO, 0);
    #undef SN_ADD_FRAME

    uint32_t fid = ++snHIDCallbackID;  // 整段滑动固定同一 fingerID
    __block NSInteger cumMs = 0;
    NSInteger totalFrames = ptsArr.count;
    SNWriteLog([NSString stringWithFormat:
        @"【滑块·拟人HID滑动】起点(%.0f,%.0f)→缺口(%.0f,%.0f) 距离%.0f 帧数%ld 过头%.0f 指纹ID=%u",
        sx, sy, ex, ey, dist, (long)totalFrames, over, fid]);
    for (NSInteger k = 0; k < totalFrames; k++) {
        CGPoint p = [ptsArr[k] CGPointValue];
        BOOL isTouch = [touchArr[k] boolValue];
        NSInteger d = [dlyArr[k] integerValue];
        cumMs += d;
        NSInteger fireAt = cumMs;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(fireAt * NSEC_PER_MSEC)),
                       dispatch_get_main_queue(), ^{
            SNHIDEventRef ev = SNCreateHIDSliderEvent(p, isTouch, fid);
            if (ev) {
                SNPostHIDDigitizerEvent(ev, win);
                CFRelease(ev);
            }
        });
    }
    NSInteger finishMs = cumMs + 1800;
    __weak typeof(self) ws = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(finishMs * NSEC_PER_MSEC)),
                   dispatch_get_main_queue(), ^{
        ws.sliderRunning = NO;
        ws.lastGoodStageTime = [NSDate date];
        SNWriteLog([NSString stringWithFormat:@"【滑块】拟人滑动完成，%ld毫秒后复查是否过关", (long)finishMs]);
    });
}

// v1236：滑块验证码主处理——本地缺口识别 → 拟人 HID 滑动 → 返回是否已发起滑动
- (BOOL)snHandleSliderWithImage:(UIImage *)img text:(NSString *)joined size:(CGSize)size {
    if (self.sliderRunning) return YES;   // 正在滑，别重复触发
    if (self.lastSliderHandleTime &&
        [[NSDate date] timeIntervalSinceDate:self.lastSliderHandleTime] < 6.0) return NO;
    if (!img) return NO;

    CGPoint slider = CGPointZero, gap = CGPointZero;
    CGFloat conf = 0;
    NSString *diag = nil;
    BOOL found = SNLocalDetectSliderGap(img, &slider, &gap, &conf, &diag);
    SNWriteLog([NSString stringWithFormat:@"【滑块·本地识别】%@｜%@",
                found ? @"命中缺口" : @"未命中", diag ?: @"无诊断"]);
    if (!found) {
        self.lastSliderHandleTime = [NSDate date];  // 节流，避免每 2 秒刷一次日志
        return NO;
    }
    // 缺口距离做合理性夹取（防极端误判滑飞出屏）
    CGFloat maxDist = size.width * 0.72;
    CGFloat dist = gap.x - slider.x;
    if (dist < 20 || dist > maxDist) {
        SNWriteLog([NSString stringWithFormat:@"【滑块】距离%.0f不合理(应20~%.0f)，放弃本次", dist, maxDist]);
        self.lastSliderHandleTime = [NSDate date];
        return NO;
    }
    self.lastSliderHandleTime = [NSDate date];
    self.sliderRunning = YES;
    [self snPerformHumanSliderFrom:slider to:gap];
    return YES;
}

- (UITouch *)snTouchAt:(CGPoint)point
              inWindow:(UIWindow *)win
                  view:(UIView *)hit
                 phase:(UITouchPhase)phase
            identifier:(NSInteger)tid {
    UITouch *touch = [[UITouch alloc] init];
    // 优先克隆真实手指触摸的「值类型」底层字段（force/角度/半径/触摸类型/精度等），
    // 这些是 Lynx 引擎读 UITouch 底层 ivar 时需要的完整结构；对象指针一律跳过避免副作用。
    NSDictionary *tpl = self.realTouchTemplate;
    if (tpl.count) {
        for (NSString *k in tpl) {
            id v = tpl[k];
            if (![v isKindOfClass:[NSValue class]] && ![v isKindOfClass:[NSNumber class]]) continue;
            // 坐标类字段下面按本次落点覆盖，不继承真实模板的旧坐标
            if ([k containsString:@"ocation"] || [k containsString:@"osition"] ||
                [k containsString:@"_phase"] || [k containsString:@"timestamp"]) continue;
            @try { [touch setValue:v forKey:k]; } @catch (NSException *e) {}
        }
    }
    NSDictionary *kv = @{
        @"_window": win,
        @"_view": hit,
        @"_locationInWindow": [NSValue valueWithCGPoint:point],
        @"_previousLocationInWindow": [NSValue valueWithCGPoint:point],
        @"_phase": @(phase),
        @"_tapCount": @(1),
        @"_touchIdentifier": @(tid),
        @"_timestamp": @(NSProcessInfo.processInfo.systemUptime),
    };
    for (NSString *k in kv) {
        @try { [touch setValue:kv[k] forKey:k]; } @catch (NSException *e) {}
    }
    objc_setAssociatedObject(touch, &kSNSyntheticKey, @YES, OBJC_ASSOCIATION_RETAIN);  // 标记为合成触摸
    return touch;
}

- (UIEvent *)snEventWithTouches:(NSSet *)touches inWindow:(UIWindow *)win {
    UIEvent *event = [[UIEvent alloc] init];
    @try {
        [event setValue:touches forKey:@"_allTouches"];
        [event setValue:@(UIEventTypeTouches) forKey:@"_type"];
        [event setValue:win forKey:@"_window"];
    } @catch (NSException *e) {}
    return event;
}

// 判断两次 OCR 文字是否「基本是同一页」：忽略空格/标点/数字微变，用词集合重合度。
// 拍摄页 OCR 每次空格和顺序都在变，不能用整串相等，否则策略轮换永远不触发。
- (BOOL)text:(NSString *)a similarTo:(NSString *)b {
    NSCharacterSet *sep = [NSCharacterSet characterSetWithCharactersInString:
                           @" |，。、！？:：;；/\\()（）[]【】-+•·"];
    NSMutableSet *sa = [NSMutableSet set];
    for (NSString *w in [a componentsSeparatedByCharactersInSet:sep]) {
        NSString *t = [w stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (t.length >= 1) [sa addObject:t];
    }
    NSMutableSet *sb = [NSMutableSet set];
    for (NSString *w in [b componentsSeparatedByCharactersInSet:sep]) {
        NSString *t = [w stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (t.length >= 1) [sb addObject:t];
    }
    if (sa.count == 0 || sb.count == 0) return [a isEqualToString:b];
    NSMutableSet *inter = [sa mutableCopy];
    [inter intersectSet:sb];
    NSMutableSet *uni = [sa mutableCopy];
    [uni unionSet:sb];
    double jaccard = (double)inter.count / (double)uni.count;
    return jaccard >= 0.72;   // 重合度 >=72% 视为同一页（点击没生效）
}

// 点击某坐标始终无反应时，dump 该点命中 view 及其父链 4 层 + 附近子 view 的
// class/frame/手势/target-action，写进日志，让下次可以一次对准真正可点的「直播」tab。
- (void)dumpViewsNearPoint:(CGPoint)point inWindow:(UIWindow *)win {
    if (!win) return;
    UIView *hit = [win hitTest:point withEvent:nil];
    if (!hit) { SNWriteLog(@"view诊断: 点击坐标无命中视图"); return; }
    CGSize ws = win.bounds.size;
    NSMutableArray *lines = [NSMutableArray array];
    UIView *v = hit;
    int depth = 0;
    while (v && depth < 8) {
        CGRect f = [v convertRect:v.bounds toView:win];
        CGFloat nx = ws.width > 0 ? f.origin.x / ws.width : 0;
        CGFloat ny = ws.height > 0 ? f.origin.y / ws.height : 0;
        CGFloat nw = ws.width > 0 ? f.size.width / ws.width : 0;
        CGFloat nh = ws.height > 0 ? f.size.height / ws.height : 0;
        NSMutableString *s = [NSMutableString stringWithFormat:
            @"  L%d %@ frame=(%.2f,%.2f,%.2f,%.2f) inter=%@ tag=%ld",
            depth, NSStringFromClass(v.class), nx, ny, nw, nh,
            v.userInteractionEnabled ? @"Y" : @"N", (long)v.tag];
        NSArray *gs = v.gestureRecognizers;
        if (gs.count) {
            [s appendString:@" 手势:"];
            for (UIGestureRecognizer *g in gs) {
                NSString *actStr = @"";
                NSArray *ts = nil;
                @try { ts = [g valueForKey:@"_targets"]; } @catch (NSException *e) {}
                for (id tObj in ts) {
                    NSString *act = nil;
                    @try { act = [tObj valueForKey:@"_action"]; } @catch (NSException *e) {}
                    if (act) { actStr = act; break; }
                }
                [s appendFormat:@" %@(%@%@)", NSStringFromClass(g.class),
                 g.enabled ? @"开" : @"关", actStr.length ? [NSString stringWithFormat:@":%@", actStr] : @""];
            }
        }
        // 辅助功能元素：自研引擎（Lynx/RN）的可点按钮常挂在这，dump 出来才能定位辅助激活为什么不命中
        NSArray *axEls = nil;
        @try { axEls = v.accessibilityElements; } @catch (NSException *e) {}
        if (axEls.count) {
            [s appendFormat:@" 辅助元素%lu个:", (unsigned long)axEls.count];
            NSInteger shown = 0;
            for (id el in axEls) {
                if (shown >= 3) { [s appendString:@" …"]; break; }
                NSString *lbl = @"";
                @try { lbl = [el accessibilityLabel] ?: @""; } @catch (NSException *e) {}
                CGRect af = CGRectZero;
                @try { af = [el accessibilityFrame]; } @catch (NSException *e) {}
                CGPoint c = af.origin.x || af.origin.y
                    ? [win convertPoint:af.origin fromView:nil] : CGPointZero;
                [s appendFormat:@" %@(%.0f,%.0f)",
                 lbl.length ? lbl : NSStringFromClass([el class]), c.x, c.y];
                shown++;
            }
        }
        [lines addObject:s];
        v = v.superview;
        depth++;
    }
    SNWriteLog([NSString stringWithFormat:@"view诊断(点击 %.0f,%.0f 命中链):\n%@",
                point.x, point.y, [lines componentsJoinedByString:@"\n"]]);
}

// 兜底：全 window 找底部区域带 live/tab 关键字的手势 target/action 并直调。
// TikTok 底部「直播」tab 的手势有时挂在不位于命中父链上的兄弟/容器 view 上。
- (BOOL)snFireBottomLiveGestureInWindow:(UIWindow *)win {
    if (!win) return NO;
    CGSize ws = win.bounds.size;
    NSMutableArray *queue = [NSMutableArray arrayWithObject:win];
    NSInteger visited = 0;
    while (queue.count && visited < 3000) {
        UIView *v = queue.lastObject;
        [queue removeLastObject];
        visited++;
        for (UIView *sub in v.subviews) [queue addObject:sub];
        if (!v.userInteractionEnabled) continue;
        CGRect f = [v convertRect:v.bounds toView:win];
        CGFloat ny = ws.height > 0 ? (f.origin.y + f.size.height * 0.5) / ws.height : 0;
        if (ny < 0.80) continue;   // 只看底部区域
        for (UIGestureRecognizer *g in v.gestureRecognizers) {
            if (!g.enabled) continue;
            NSMutableArray *acts = [NSMutableArray array];
            NSArray *ts = nil;
            @try { ts = [g valueForKey:@"_targets"]; } @catch (NSException *e) {}
            for (id tObj in ts) {
                id tg = nil; NSString *act = nil;
                @try { tg = [tObj valueForKey:@"_target"]; act = [tObj valueForKey:@"_action"]; } @catch (NSException *e) {}
                if (tg && act) [acts addObject:@[tg, act]];
            }
            NSArray *tas = nil;
            @try { tas = [g valueForKey:@"_targetActions"]; } @catch (NSException *e) {}
            for (id ta in tas) {
                id tg = nil; NSString *act = nil;
                @try { tg = [ta valueForKey:@"_target"]; act = [ta valueForKey:@"_action"]; } @catch (NSException *e) {}
                if (tg && act) [acts addObject:@[tg, act]];
            }
            for (NSArray *pair in acts) {
                id tg = pair[0]; NSString *act = pair[1];
                NSString *low = [act lowercaseString];
                NSString *tc = NSStringFromClass([tg class]);
                NSString *tcl = [tc lowercaseString];
                BOOL hitName = ([low containsString:@"live"] || [low containsString:@"tab"] ||
                                [tcl containsString:@"live"] || [tcl containsString:@"tab"] ||
                                [tcl containsString:@"recordmode"] || [tcl containsString:@"switchrecord"] ||
                                [act containsString:@"直播"]);
                if (!hitName) continue;
                SEL sel = NSSelectorFromString(act);
                if (![tg respondsToSelector:sel]) continue;
                NSMethodSignature *sig = [tg methodSignatureForSelector:sel];
                if (!sig) continue;
                NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
                [inv setTarget:tg]; [inv setSelector:sel];
                if (sig.numberOfArguments >= 3) { id arg = g; [inv setArgument:&arg atIndex:2]; }
                @try { [inv invoke]; } @catch (NSException *e) {}
                SNWriteLog([NSString stringWithFormat:@"底部直播手势兜底(策略3): %@ %@ on %@",
                            tc, act, NSStringFromClass(v.class)]);
                return YES;
            }
        }
    }
    return NO;
}

// 字节 Lynx 动态化页面（LynxTextView / UILynxView / HybridLynxView，常见于商品选择页）：
// 不走 UIControl、不挂手势 target、也不是 UICollectionView，触摸由 Lynx 引擎自行 hit-test。
// 1126 日志确认旧实现两个 bug：①策略轮换 0→3→1→2 对 5 取模永远到不了 4，
//   accessibilityActivate 从没执行；②Began/Moved/Ended 用了三个不同 UITouch 对象且缺 _path，
//   手势系统要求同一个 touch 改 phase，故 Lynx 不认。
// 现在每次点击依次走两条最可靠通路：A 辅助功能激活（自研渲染引擎外部激活标准方式），
//   B 单 UITouch 复用 + _path 响应链 + 递增 timestamp 的完整触摸，经 sendEvent 系统分发。
- (BOOL)snTapLynxAtPoint:(CGPoint)point
                inWindow:(UIWindow *)win
                    hit:(UIView *)hit {
    if (!hit) return NO;
    UIView *v = hit;
    UIView *lynxRoot = nil;
    NSMutableArray *chain = [NSMutableArray array];
    while (v) {
        [chain addObject:v];
        NSString *cn = NSStringFromClass(v.class);
        if ([cn containsString:@"Lynx"] && !lynxRoot) lynxRoot = v; // 最近的 Lynx 容器
        v = v.superview;
    }
    if (!lynxRoot) return NO;

    // A) 辅助功能激活（自研渲染引擎最可靠的外部激活，等价于 VoiceOver 双击）：
    //    Lynx/RN 可点按钮常是 UIAccessibilityElement 对象(非 UIView)，存在容器
    //    accessibilityElements 里并带 accessibilityFrame。优先找 frame 覆盖落点的元素激活。
    for (UIView *a in chain) {
        NSArray *axEls = nil;
        @try { axEls = a.accessibilityElements; } @catch (NSException *e) {}
        for (id el in axEls) {
            if (![el respondsToSelector:@selector(accessibilityActivate)]) continue;
            CGRect af = CGRectZero;
            @try { af = [el accessibilityFrame]; } @catch (NSException *e) {}
            // 元素 frame 包含落点（坐标同屏时）或离落点很近才激活，避免误触其它按钮
            BOOL inFrame = !CGRectIsEmpty(af) && CGRectContainsPoint(af, point);
            if (!inFrame) continue;
            BOOL act = NO;
            @try { act = [el accessibilityActivate]; } @catch (NSException *e) {}
            if (act) {
                SNWriteLog([NSString stringWithFormat:@"通用点击·Lynx辅助元素激活: %@ on %@",
                            NSStringFromClass([el class]), NSStringFromClass(a.class)]);
                return YES;
            }
        }
    }
    // A2) 命中链 UIView 自身作为 accessibilityElement 的激活
    for (UIView *a in chain) {
        if (a.isAccessibilityElement &&
            [a respondsToSelector:@selector(accessibilityActivate)]) {
            BOOL act = NO;
            @try { act = [a accessibilityActivate]; } @catch (NSException *e) {}
            if (act) {
                SNWriteLog([NSString stringWithFormat:@"通用点击·Lynx辅助功能激活: %@", NSStringFromClass(a.class)]);
                return YES;
            }
        }
    }

    // B) 完整合成触摸：同一个 UITouch 对象从 Began→Moved→Ended 改 phase，补 _path 响应链
    NSInteger tid = (NSInteger)(arc4random_uniform(100000) + 1);
    double t0 = NSProcessInfo.processInfo.systemUptime;
    UITouch *touch = [self snTouchAt:point inWindow:win view:hit
                               phase:UITouchPhaseBegan identifier:tid];
    NSArray *touchPath = [[chain reverseObjectEnumerator] allObjects]; // window → ... → hit
    @try { [touch setValue:touchPath forKey:@"_path"]; } @catch (NSException *e) {}
    @try { [touch setValue:@(YES) forKey:@"_isTap"]; } @catch (NSException *e) {}
    [touch setValue:@(t0) forKey:@"_timestamp"];
    NSSet *touches = [NSSet setWithObject:touch];
    UIEvent *event = [self snEventWithTouches:touches inWindow:win];
    @try { [event setValue:@{ NSStringFromClass(hit.class): touches } forKey:@"_touchesForView"]; } @catch (NSException *e) {}

    [[UIApplication sharedApplication] sendEvent:event];   // Began
    [touch setValue:@(UITouchPhaseMoved) forKey:@"_phase"];
    [touch setValue:@(t0 + 0.03) forKey:@"_timestamp"];
    [[UIApplication sharedApplication] sendEvent:event];   // Moved
    [touch setValue:@(UITouchPhaseEnded) forKey:@"_phase"];
    [touch setValue:@(t0 + 0.09) forKey:@"_timestamp"];
    [[UIApplication sharedApplication] sendEvent:event];   // Ended

    // B2) 自研引擎常直接在 touches 方法里判定点击（不走手势），对命中链上真正
    //     重写 touches 的 view 补发同一 touch 的完整 Began→Ended
    UIView *tv = hit;
    while (tv) {
        if (tv.userInteractionEnabled && SNClassOverridesTouches(tv.class)) {
            @try {
                [touch setValue:@(UITouchPhaseBegan) forKey:@"_phase"];
                [tv touchesBegan:touches withEvent:event];
                [touch setValue:@(UITouchPhaseEnded) forKey:@"_phase"];
                [tv touchesEnded:touches withEvent:event];
                SNWriteLog([NSString stringWithFormat:@"通用点击·Lynx直调touches: %@",
                            NSStringFromClass(tv.class)]);
            } @catch (NSException *e) {}
            break;
        }
        tv = tv.superview;
    }

    SNWriteLog([NSString stringWithFormat:@"通用点击·Lynx完整触摸(单touch+_path): root=%@ hit=%@",
                NSStringFromClass(lynxRoot.class), NSStringFromClass(hit.class)]);
    // 关键：只有「辅助功能激活」真正触发才算点通；合成触摸/直调 touches 发完不短路，
    // 返回 NO 让后续通用引擎（列表 cell 选中 / 手势 target 直调）和点击策略继续尝试。
    // 此前这里无条件 return YES，把手势直调整条通路挡死，导致 Lynx 页永远点不通。
    return NO;
}

// 「直播商品组合」页的两个关键按钮（商品集圆圈 + 底部「全部添加」）共用可靠点击通道。
// 用户明确业务规则：必须先点圆圈选中商品集，「全部添加」才可点；没选中时全部添加是禁用的。
// 1214 成功那次的决定性证据：「点全部添加」前通用引擎打出
//   「通用点击·驱动识别器成功: LynxTouchHandler state=3 on HybridLynxView」
//   即直接给 HybridLynxView 上的 LynxTouchHandler 喂完整 Began→Ended，让 Lynx 渲染树判定为真实 tap。
// 12:52 失败那次的透视铁证：用户手点后 LynxTouchHandler 残留 state=2(Changed)、
//   UILongPressGestureRecognizer 残留 state=5(Failed)，后续合成点击被卡住，
//   从头到尾没出现「驱动识别器成功 LynxTouchHandler」，圆圈因此始终没选中。
// 本通道确定性复刻成功路径：
//   ① 先复位命中链所有手势的残留状态（清除 Changed/Failed 中间态）
//   ② 发一遍干净合成触摸（Began→Moved→Ended，带 _path/_isTap）
//   ③ 专门驱动 LynxTouchHandler 走到 Ended（不碰会 Failed 的 UILongPress）
//   ④ 辅助功能激活兜底
- (BOOL)snTapSetDotAtPoint:(CGPoint)point inWindow:(UIWindow *)win driveLynx:(BOOL)driveLynx {
    if (!win) return NO;
    BOOL ih = self.iconBtn.hidden, ph = self.panel.hidden, lh = self.logPanel.hidden;
    CGFloat ia = self.iconBtn.alpha, pa = self.panel.alpha, la = self.logPanel.alpha;
    self.iconBtn.hidden = YES; self.panel.hidden = YES; self.logPanel.hidden = YES;
    self.iconBtn.alpha = 0; self.panel.alpha = 0; self.logPanel.alpha = 0;
    @try {
        UIView *hit = [win hitTest:point withEvent:nil];
        if (!hit) { SNWriteLog(@"Lynx按钮通道: 落点无命中view"); return NO; }
        NSMutableArray *chain = [NSMutableArray array];
        UIView *v = hit;
        while (v) { [chain addObject:v]; v = v.superview; }
        NSArray *touchPath = [[chain reverseObjectEnumerator] allObjects];

        // ① 复位命中链所有手势的残留状态（Changed=2 / Failed=5 / Ended=3 等），
        //    否则 LynxTouchHandler 卡在中间态，后续合成触摸无法走完一次完整 tap。
        for (UIView *a in chain) {
            for (UIGestureRecognizer *g in a.gestureRecognizers) {
                if (g.state != UIGestureRecognizerStatePossible) {
                    @try { [g reset]; } @catch (NSException *e) {}
                }
            }
        }

        // ①5 优先辅助功能激活：单选圆圈若是 UIAccessibilityElement，这是最可靠的外部激活，
        //     且不算一次触摸、不会触发「连点两次取消选中」。成功即返回，不再发合成触摸。
        for (UIView *a in chain) {
            NSArray *axEls = nil;
            @try { axEls = a.accessibilityElements; } @catch (NSException *e) {}
            for (id el in axEls) {
                if (![el respondsToSelector:@selector(accessibilityActivate)]) continue;
                CGRect af = CGRectZero;
                @try { af = [el accessibilityFrame]; } @catch (NSException *e) {}
                if (!CGRectIsEmpty(af) && CGRectContainsPoint(af, point)) {
                    BOOL act = NO;
                    @try { act = [el accessibilityActivate]; } @catch (NSException *e) {}
                    if (act) {
                        SNWriteLog([NSString stringWithFormat:@"Lynx按钮·辅助激活成功: %@ on %@ (%.0f,%.0f)",
                                    NSStringFromClass([el class]), NSStringFromClass(a.class), point.x, point.y]);
                        return YES;
                    }
                }
            }
        }

        // ② 1324/1403 触摸透视铁证：圆圈是 18.67×18.67 的 UILynxView，命中链上没有任何
        //    UIGestureRecognizer，靠 Lynx 引擎在 touches 方法里把触摸转成点击。
        //    旧版②去驱动更上层 HybridLynxView 的 LynxTouchHandler，即便 state=3 也
        //    与圆圈无关（点根本没落在圆圈上），还 return YES 短路了真正有效的合成触摸。
        //    现在改为完全复刻真手指的一次按下→抬起：
        //      B) 一次完整合成触摸 Began→Moved→Ended（同一个 UITouch + _path + _isTap）
        //      B2) 对命中链上重写 touches 的 view 补发同一 touch 的 touchesBegan/Ended
        //    这是同一次逻辑点击，绝不发两遍（单选圆圈连点两次会取消选中）。
        NSInteger tid = (NSInteger)(arc4random_uniform(100000) + 1);
        double t0 = NSProcessInfo.processInfo.systemUptime;
        UITouch *touch = [self snTouchAt:point inWindow:win view:hit
                                   phase:UITouchPhaseBegan identifier:tid];
        @try { [touch setValue:touchPath forKey:@"_path"]; } @catch (NSException *e) {}
        @try { [touch setValue:@(YES) forKey:@"_isTap"]; } @catch (NSException *e) {}
        [touch setValue:@(t0) forKey:@"_timestamp"];
        NSSet *touches = [NSSet setWithObject:touch];
        UIEvent *event = [self snEventWithTouches:touches inWindow:win];
        @try { [event setValue:@{ NSStringFromClass(hit.class): touches } forKey:@"_touchesForView"]; } @catch (NSException *e) {}
        [[UIApplication sharedApplication] sendEvent:event];                    // Began
        [touch setValue:@(UITouchPhaseMoved) forKey:@"_phase"];
        [touch setValue:@(t0 + 0.03) forKey:@"_timestamp"];
        [[UIApplication sharedApplication] sendEvent:event];                    // Moved
        [touch setValue:@(UITouchPhaseEnded) forKey:@"_phase"];
        [touch setValue:@(t0 + 0.09) forKey:@"_timestamp"];
        [[UIApplication sharedApplication] sendEvent:event];                    // Ended

        // B2) 补发同一 touch 给真正重写 touches 的 Lynx view（渲染引擎入口）
        UIView *tv = hit;
        while (tv) {
            if (tv.userInteractionEnabled && SNClassOverridesTouches(tv.class)) {
                @try {
                    [touch setValue:@(UITouchPhaseBegan) forKey:@"_phase"];
                    [tv touchesBegan:touches withEvent:event];
                    [touch setValue:@(UITouchPhaseEnded) forKey:@"_phase"];
                    [tv touchesEnded:touches withEvent:event];
                } @catch (NSException *e) {}
                break;
            }
            tv = tv.superview;
        }
        SNWriteLog([NSString stringWithFormat:@"Lynx按钮·真手指式合成触摸已发: hit=%@ frame=%@ (%.0f,%.0f)",
                    NSStringFromClass(hit.class), NSStringFromCGRect(hit.frame), point.x, point.y]);

        // ③ 「全部添加」这类普通按钮（非单选圆圈）：额外驱动命中链上非滚动的 Lynx 识别器，
        //    复刻 1214 成功路径的「驱动识别器成功 LynxTouchHandler state=3 on HybridLynxView」。
        //    圆圈/返回箭头 driveLynx=NO，绝不走这里，避免连点把单选圆圈取消选中。
        if (driveLynx) {
            for (UIView *a in chain) {
                for (UIGestureRecognizer *g in a.gestureRecognizers) {
                    NSString *gcls = NSStringFromClass(g.class);
                    if (!g.enabled) continue;
                    if ([gcls containsString:@"Lynx"] &&
                        ![gcls containsString:@"ScrollView"] &&
                        ![gcls containsString:@"DragAutoScroll"]) {
                        @try { [g reset]; } @catch (NSException *e) {}
                        NSInteger tid2 = (NSInteger)(arc4random_uniform(100000) + 1);
                        double t1 = NSProcessInfo.processInfo.systemUptime;
                        UITouch *gt = [self snTouchAt:point inWindow:win view:hit
                                                phase:UITouchPhaseBegan identifier:tid2];
                        @try { [gt setValue:touchPath forKey:@"_path"]; } @catch (NSException *e) {}
                        NSSet *gts = [NSSet setWithObject:gt];
                        UIEvent *gev = [self snEventWithTouches:gts inWindow:win];
                        @try {
                            [gt setValue:@(t1) forKey:@"_timestamp"];
                            [g touchesBegan:gts withEvent:gev];
                            [gt setValue:@(UITouchPhaseMoved) forKey:@"_phase"];
                            [gt setValue:@(t1 + 0.02) forKey:@"_timestamp"];
                            [g touchesMoved:gts withEvent:gev];
                            [gt setValue:@(UITouchPhaseEnded) forKey:@"_phase"];
                            [gt setValue:@(t1 + 0.08) forKey:@"_timestamp"];
                            [g touchesEnded:gts withEvent:gev];
                        } @catch (NSException *e) { continue; }
                        NSInteger st = g.state;
                        SNWriteLog([NSString stringWithFormat:@"Lynx按钮·驱动识别器%@: %@ state=%ld on %@ (%.0f,%.0f)",
                                    (st == UIGestureRecognizerStateEnded || st == UIGestureRecognizerStateChanged) ? @"成功" : @"未触发",
                                    gcls, (long)st, NSStringFromClass(a.class), point.x, point.y]);
                    }
                }
            }
        }
        return YES;
    } @catch (NSException *ex) {
        SNWriteLog([NSString stringWithFormat:@"Lynx按钮通道异常: %@", ex.reason]);
        return NO;
    } @finally {
        self.iconBtn.hidden = ih; self.panel.hidden = ph; self.logPanel.hidden = lh;
        self.iconBtn.alpha = ia; self.panel.alpha = pa; self.logPanel.alpha = la;
    }
}

// 通用点击引擎：TikTok 开播链路里的自定义按钮（拍摄页「直播」、开播准备页「企业」、
// 后续的 TikTok Shop / 直播商品集 / 全部添加 / 完成 / 开启直播 等）几乎都不是标准 UIButton，
// 而是各种自定义 UICollectionViewCell / UIView + 长按手势，且每个页面类名都不一样。
// 所以不按类名逐个加白名单，而是对任意落点一次试遍全部 iOS 标准点击通路：
//   1) UICollectionView cell 选中 + delegate didSelectItemAtIndexPath
//   2) UITableView cell 选中 + delegate didSelectRowAtIndexPath
//   3) 命中 view 及父链上所有手势(tap/长按/自定义)的 target/action 全量直调(长按先设 state=Ended)
//   4) 命中链上真正重写 touches 的 view 直接补发 touchesBegan/Ended
// 任一路成功即返回 YES；全失败返回 NO，交回 tapAtPoint 的 4 种策略轮换兜底。
- (BOOL)snTapCollectionCellAtPoint:(CGPoint)point
                          inWindow:(UIWindow *)win
                              hit:(UIView *)hit {
    if (!hit) return NO;
    BOOL fired = NO;
    UICollectionViewCell *cell = nil;
    UICollectionView *cv = nil;
    UITableViewCell *tcell = nil;
    UITableView *tv = nil;
    UIView *v = hit;
    int depth = 0;
    while (v && depth < 8) {
        if (!cell  && [v isKindOfClass:[UICollectionViewCell class]]) cell = (UICollectionViewCell *)v;
        if (!cv    && [v isKindOfClass:[UICollectionView class]])     cv = (UICollectionView *)v;
        if (!tcell && [v isKindOfClass:[UITableViewCell class]])      tcell = (UITableViewCell *)v;
        if (!tv    && [v isKindOfClass:[UITableView class]])          tv = (UITableView *)v;
        v = v.superview;
        depth++;
    }
    // 1) 标准 UICollectionView 选中 + delegate 点击回调（模式切换/工具栏通常在这里）
    if (cv) {
        NSIndexPath *ip = nil;
        @try { ip = cell ? [cv indexPathForCell:cell] : nil; } @catch (NSException *e) {}
        if (!ip) {
            @try { ip = [cv indexPathForItemAtPoint:[cv convertPoint:point fromView:win]]; } @catch (NSException *e) {}
        }
        if (ip) {
            @try {
                [cv selectItemAtIndexPath:ip animated:NO scrollPosition:UICollectionViewScrollPositionNone];
            } @catch (NSException *e) {}
            id<UICollectionViewDelegate> del = cv.delegate;
            if (del && [del respondsToSelector:@selector(collectionView:didSelectItemAtIndexPath:)]) {
                @try {
                    [del collectionView:cv didSelectItemAtIndexPath:ip];
                    fired = YES;
                    SNWriteLog([NSString stringWithFormat:@"通用点击·列表选中: %@ delegate=%@ ip=(%ld,%ld)",
                                NSStringFromClass(cv.class), NSStringFromClass([del class]),
                                (long)ip.section, (long)ip.item]);
                } @catch (NSException *e) {
                    SNWriteLog([NSString stringWithFormat:@"列表delegate点击异常: %@", e.reason]);
                }
            }
        }
    }
    // 2) 标准 UITableView 选中 + delegate 点击回调
    if (tv) {
        NSIndexPath *ip = nil;
        @try { ip = tcell ? [tv indexPathForCell:tcell] : nil; } @catch (NSException *e) {}
        if (!ip) {
            @try { ip = [tv indexPathForRowAtPoint:[tv convertPoint:point fromView:win]]; } @catch (NSException *e) {}
        }
        if (ip) {
            @try { [tv selectRowAtIndexPath:ip animated:NO scrollPosition:UITableViewScrollPositionNone]; } @catch (NSException *e) {}
            id del = tv.delegate;
            if (del && [del respondsToSelector:@selector(tableView:didSelectRowAtIndexPath:)]) {
                @try {
                    [del performSelector:@selector(tableView:didSelectRowAtIndexPath:) withObject:tv withObject:ip];
                    fired = YES;
                    SNWriteLog([NSString stringWithFormat:@"通用点击·表格选中: %@ delegate=%@ ip=(%ld,%ld)",
                                NSStringFromClass(tv.class), NSStringFromClass([del class]),
                                (long)ip.section, (long)ip.row]);
                } @catch (NSException *e) {}
            }
        }
    }
    // 3) 命中 view 及父链上手势（含 UILongPressGestureRecognizer）的 target/action 全量直调。
    //    长按类手势会检查 state，先短暂改成 Ended 再调，调完还原。
    UIView *gView = hit;
    int gDepth = 0;
    while (gView && gDepth < 8) {
        for (UIGestureRecognizer *g in gView.gestureRecognizers) {
            if (!g.enabled) continue;
            NSMutableArray *acts = [NSMutableArray array];
            NSArray *ts = nil;
            @try { ts = [g valueForKey:@"_targets"]; } @catch (NSException *e) {}
            for (id tObj in ts) {
                id tg = nil; NSString *act = nil;
                @try { tg = [tObj valueForKey:@"_target"]; act = [tObj valueForKey:@"_action"]; } @catch (NSException *e) {}
                if (tg && act) [acts addObject:@[tg, act]];
            }
            NSArray *tas = nil;
            @try { tas = [g valueForKey:@"_targetActions"]; } @catch (NSException *e) {}
            for (id ta in tas) {
                id tg = nil; NSString *act = nil;
                @try { tg = [ta valueForKey:@"_target"]; act = [ta valueForKey:@"_action"]; } @catch (NSException *e) {}
                if (tg && act) [acts addObject:@[tg, act]];
            }
            NSInteger oldState = g.state;
            if (acts.count) {
                @try { [g setValue:@(UIGestureRecognizerStateEnded) forKey:@"state"]; } @catch (NSException *e) {}
            }
            for (NSArray *pair in acts) {
                id tg = pair[0]; NSString *act = pair[1];
                SEL sel = NSSelectorFromString(act);
                if (![tg respondsToSelector:sel]) continue;
                NSMethodSignature *sig = [tg methodSignatureForSelector:sel];
                if (!sig) continue;
                NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
                [inv setTarget:tg];
                [inv setSelector:sel];
                if (sig.numberOfArguments >= 3) { id arg = g; [inv setArgument:&arg atIndex:2]; }
                @try {
                    [inv invoke];
                    fired = YES;
                    SNWriteLog([NSString stringWithFormat:@"通用点击·手势直调: %@ %@ on %@",
                                NSStringFromClass([tg class]), act, NSStringFromClass(g.class)]);
                } @catch (NSException *e) {}
            }
            if (acts.count) {
                @try { [g setValue:@(oldState) forKey:@"state"]; } @catch (NSException *e) {}
            }
        }
        gView = gView.superview;
        gDepth++;
    }
    // 3.5) 直接驱动手势识别器：喂同一套 Began→Ended 触摸给识别器本身，让它走完
    //      自己的状态机并自动触发内部 target——不依赖 _targets 能否挖到。
    //      LynxTouchHandler 等自研识别器私有结构挖不到 target，只有这条路能通。
    //      1153 日志决定性证据：「添加商品」命中链 L6 HybridLynxView 挂
    //      LynxTouchHandler(开)+UILongPress(开)+UITap(开)，而「手势直调」从未执行过。
    if (!fired) {
        UIView *dView = hit;
        int dDepth = 0;
        // 放宽到 16 层：圆圈的命中链 L0~L7 全是 UILynxView，LynxTouchHandler 挂在更上层
        // HybridLynxView，深度 8 爬不到；15:00:12「点直播商品集」成功正是驱动了它的
        // LynxTouchHandler state=3 + UITapGestureRecognizer state=3。
        while (dView && dDepth < 16 && !fired) {
            for (UIGestureRecognizer *g in dView.gestureRecognizers) {
                if (!g.enabled) continue;
                // 1234 日志：snTapLynxAtPoint 先发的合成触摸可能把 LynxTouchHandler 推到
                // Began/Changed 中间态，导致本循环把它 continue 跳过→「全部添加」静默失败、
                // 落到无效的 sendEvent 策略0。先 reset 复位再喂完整 Began→Ended。
                if (g.state == UIGestureRecognizerStateBegan ||
                    g.state == UIGestureRecognizerStateChanged) {
                    @try { [g reset]; } @catch (NSException *e) {}
                }
                // 1205 日志：滚动容器（LynxListContainerView）挂着 UIScrollView 内建识别器，
                // 驱动它们“成功”只是滚动条长按，会提前收手导致真正接点击的
                // LynxTouchHandler（更深一层）永远轮不到——一律跳过。
                NSString *gcls = NSStringFromClass(g.class);
                if ([gcls containsString:@"UIScrollView"] ||
                    [gcls containsString:@"UIDragAutoScroll"] ||
                    [gcls containsString:@"UIHover"]) continue;
                NSInteger tid = (NSInteger)(arc4random_uniform(100000) + 1);
                double t0 = NSProcessInfo.processInfo.systemUptime;
                UITouch *gt = [self snTouchAt:point inWindow:win view:hit
                                        phase:UITouchPhaseBegan identifier:tid];
                NSSet *gts = [NSSet setWithObject:gt];
                UIEvent *gev = [self snEventWithTouches:gts inWindow:win];
                @try { [gt setValue:@(t0) forKey:@"_timestamp"]; } @catch (NSException *e) {}
                @try {
                    [g touchesBegan:gts withEvent:gev];
                    [gt setValue:@(UITouchPhaseEnded) forKey:@"_phase"];
                    [gt setValue:@(t0 + 0.06) forKey:@"_timestamp"];
                    [g touchesEnded:gts withEvent:gev];
                } @catch (NSException *e) {
                    continue;
                }
                NSInteger st = g.state;
                if (st == UIGestureRecognizerStateEnded || st == UIGestureRecognizerStateChanged) {
                    fired = YES;
                    SNWriteLog([NSString stringWithFormat:@"通用点击·驱动识别器成功: %@ state=%ld on %@",
                                NSStringFromClass(g.class), (long)st, NSStringFromClass(dView.class)]);
                } else {
                    SNWriteLog([NSString stringWithFormat:@"驱动识别器未触发: %@ state=%ld on %@",
                                NSStringFromClass(g.class), (long)st, NSStringFromClass(dView.class)]);
                }
            }
            dView = dView.superview;
            dDepth++;
        }
    }
    // 4) 前 3.5 路都没触发：找命中链上真正重写 touches 的 view 补发一次直接触摸
    if (!fired) {
        UITouch *touch = [self snTouchAt:point inWindow:win view:hit
                                   phase:UITouchPhaseBegan identifier:(NSInteger)(arc4random_uniform(100000) + 1)];
        NSSet *touches = [NSSet setWithObject:touch];
        UIEvent *event = [self snEventWithTouches:touches inWindow:win];
        UIView *target = hit;
        while (target) {
            if (target.userInteractionEnabled && SNClassOverridesTouches(target.class)) {
                [target touchesBegan:touches withEvent:event];
                [touch setValue:@(UITouchPhaseEnded) forKey:@"_phase"];
                [target touchesEnded:touches withEvent:event];
                fired = YES;
                SNWriteLog([NSString stringWithFormat:@"通用点击·直接touches: %@", NSStringFromClass(target.class)]);
                break;
            }
            target = target.superview;
        }
    }
    if (fired) {
        SNWriteLog([NSString stringWithFormat:@"通用点击完成: cell=%@ cv=%@ hit=%@",
                    cell ? NSStringFromClass(cell.class) : @"无",
                    cv ? NSStringFromClass(cv.class) : @"无",
                    NSStringFromClass(hit.class)]);
    }
    return fired;
}

- (void)tapAtPoint:(CGPoint)point {
    UIWindow *win = [self baseWindow];   // 明确排除悬浮窗口，避免误点到浮层
    if (!win) return;
    // v1239（回归修复）：v1237 曾对「落点落在 dycj/VcamTang 浮层窗口内」一刀切放弃点击，
    //        但 dycj 浮层窗口 frame {{82,121.67},{300,420}} 正好盖住添加商品第一步「直播商品集」(97,134)
    //        等 TikTok 正常按钮，导致连添加商品都卡死。改为：发点击瞬间临时隐藏 dycj 浮层窗口，
    //        让 HID 真触摸穿透到 TikTok 真实按钮，0.35 秒后恢复浮层（dycj 后台直连/内录不受影响）。
    NSMutableArray<UIWindow *> *dycjWins = [NSMutableArray array];
    NSMutableArray<NSNumber *> *dycjHidden = [NSMutableArray array];
    NSMutableArray<NSNumber *> *dycjAlpha = [NSMutableArray array];
    BOOL pointInDycj = NO;
    // v1242：v1234 点击基线模式下完全不碰 dycj 浮层窗口（v1234 正是这样跑通的），
    //        避免每次点击临时隐藏/恢复浮层造成画面闪跳与落点变化。
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (snV1234ClickBaseline) break;  // v1234 点击基线：完全不碰 dycj 浮层窗口
        if (w == win || w.hidden || w.alpha < 0.01) continue;
        NSString *cn = NSStringFromClass(w.class);
        BOOL isDycj = [cn containsString:@"VCam"] || [cn containsString:@"Vcam"];
        if (!isDycj) {
            for (UIView *v in w.subviews) {
                NSString *vn = NSStringFromClass(v.class);
                if ([vn containsString:@"VCam"] || [vn containsString:@"Vcam"]) { isDycj = YES; break; }
            }
        }
        if (!isDycj) continue;
        [dycjWins addObject:w];
        [dycjHidden addObject:@(w.hidden)];
        [dycjAlpha addObject:@(w.alpha)];
        CGRect f = [w convertRect:w.bounds toWindow:win];
        if (CGRectContainsPoint(f, point)) pointInDycj = YES;
        w.hidden = YES;
        w.alpha = 0;
    }
    if (dycjWins.count) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            for (NSUInteger k = 0; k < dycjWins.count; k++) {
                UIWindow *w = dycjWins[k];
                w.hidden = [dycjHidden[k] boolValue];
                w.alpha = [dycjAlpha[k] floatValue];
            }
        });
    }
    if (pointInDycj) {
        SNWriteLog([NSString stringWithFormat:@"【v1239 穿透 dycj 浮层】目标点(%.0f,%.0f)落在 dycj 浮层内，已临时隐藏浮层照常点击（0.35秒后恢复，直连/内录不受影响）",
                    point.x, point.y]);
    }
    // 点击落点若被自己的浮层/日志窗口挡住，整个点击过程都隐藏浮层，保证点到 TikTok 真实界面
    BOOL ih = self.iconBtn.hidden, ph = self.panel.hidden, lh = self.logPanel.hidden;
    CGFloat ia = self.iconBtn.alpha, pa = self.panel.alpha, la = self.logPanel.alpha;
    self.iconBtn.hidden = YES; self.panel.hidden = YES; self.logPanel.hidden = YES;
    self.iconBtn.alpha = 0; self.panel.alpha = 0; self.logPanel.alpha = 0;

    // v1223 主通道：底层 IOHIDEvent 真实触摸注入（让 iOS 系统自己生成完整 UITouch，
    // 才能过 TikTok Lynx 自研引擎底层校验）。仅当符号不可用/构造失败才降级到旧合成引擎。
    if (SNInitHIDSymbols() && [self snRealHIDTapAtPoint:point inWindow:win]) {
        CGSize ws = win.bounds.size;
        SNWriteLog([NSString stringWithFormat:@"【HID真实触摸已发 #%ld】(%.0f,%.0f) 归一化(%.3f,%.3f) → 系统生成真实UITouch",
                    (long)snHIDTapCount, point.x, point.y,
                    ws.width > 0 ? point.x / ws.width : 0,
                    ws.height > 0 ? point.y / ws.height : 0]);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.18 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            self.iconBtn.hidden = ih; self.panel.hidden = ph; self.logPanel.hidden = lh;
            self.iconBtn.alpha = ia; self.panel.alpha = pa; self.logPanel.alpha = la;
        });
        return;
    }

    @try {
    UIView *hit = [win hitTest:point withEvent:nil];
    CGSize ws = win.bounds.size;
    NSInteger strat = self.tapStrategy % 4;
    self.lastTapInfo = [NSString stringWithFormat:@"(%.2f,%.2f)→%@ 策略%ld",
        ws.width > 0 ? point.x / ws.width : 0, ws.height > 0 ? point.y / ws.height : 0,
        hit ? NSStringFromClass(hit.class) : @"空", (long)strat];
    if (!hit) {
        SNWriteLog(@"点击位置没有可响应视图");
        return;
    }

    // 0) 标准 UIControl：直接发 TouchUpInside（最可靠，不受策略影响）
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

    // 0.4) 字节 Lynx 动态化页面（LynxTextView / UILynxView）：
    //      先试辅助功能激活（VoiceOver 等价触发）；激活不成功则发一遍合成触摸后放行，
    //      让下面的通用引擎（cell 选中 / 手势 target 直调）继续尝试，绝不能短路
    if ([self snTapLynxAtPoint:point inWindow:win hit:hit]) return;

    // 0.5) 通用列表/手势/自定义 touches 点击引擎（cell 选中 + delegate + 手势直调 + 直接touches）
    if ([self snTapCollectionCellAtPoint:point inWindow:win hit:hit]) return;

    NSInteger tid = (NSInteger)(arc4random_uniform(100000) + 1);
        // 策略 0 / 2：经 UIApplication sendEvent: 走系统完整分发，触发手势识别器
        //   strat 2 多插一个 Moved 阶段 + 稍长按压，兼容需要先 Began→Moved→Ended 的自定义 tab
        if (strat == 0 || strat == 2) {
            UITouch *touch = [self snTouchAt:point inWindow:win view:hit
                                       phase:UITouchPhaseBegan identifier:tid];
            UIEvent *event = [self snEventWithTouches:[NSSet setWithObject:touch] inWindow:win];
            [[UIApplication sharedApplication] sendEvent:event];
            if (strat == 2) {
                UITouch *moved = [self snTouchAt:point inWindow:win view:hit
                                           phase:UITouchPhaseMoved identifier:tid];
                UIEvent *evM = [self snEventWithTouches:[NSSet setWithObject:moved] inWindow:win];
                [[UIApplication sharedApplication] sendEvent:evM];
            }
            [touch setValue:@(UITouchPhaseEnded) forKey:@"_phase"];
            [touch setValue:@(NSProcessInfo.processInfo.systemUptime) forKey:@"_timestamp"];
            [[UIApplication sharedApplication] sendEvent:event];
            SNWriteLog([NSString stringWithFormat:@"sendEvent 点击(策略%ld,含手势): %@",
                        (long)strat, NSStringFromClass(hit.class)]);
            return;
        }

        // 策略 1：直接把 touchesBegan/Ended 发到 hit 及其父链上真正实现 touches 方法的 view
        //   （TikTok 底部「直播」这类自定义 view 常直接重写 touches，不吃 sendEvent 的手势路径）
        if (strat == 1) {
            UITouch *touch = [self snTouchAt:point inWindow:win view:hit
                                       phase:UITouchPhaseBegan identifier:tid];
            NSSet *touches = [NSSet setWithObject:touch];
            UIEvent *event = [self snEventWithTouches:touches inWindow:win];
            UIView *target = hit;
            while (target) {
                if (target.userInteractionEnabled && SNClassOverridesTouches(target.class)) {
                    [target touchesBegan:touches withEvent:event];
                    [touch setValue:@(UITouchPhaseEnded) forKey:@"_phase"];
                    [target touchesEnded:touches withEvent:event];
                    SNWriteLog([NSString stringWithFormat:@"直接touches点击(策略1): %@",
                                NSStringFromClass(target.class)]);
                    return;
                }
                target = target.superview;
            }
            // 父链没有真正重写 touches 的 view：也对命中 view 补发一次，并做诊断
            [self dumpViewsNearPoint:point inWindow:win];
            [hit touchesBegan:touches withEvent:event];
            [touch setValue:@(UITouchPhaseEnded) forKey:@"_phase"];
            [hit touchesEnded:touches withEvent:event];
            SNWriteLog([NSString stringWithFormat:@"直接touches兜底(策略1): %@",
                        NSStringFromClass(hit.class)]);
            return;
        }

        // 策略 3：直接触发 hit 及父链上手势的 target/action（绕过手势状态机）
        // 不限 UITapGestureRecognizer：TikTok 底部「直播」自定义 tab 可能挂的是
        // 长按/自定义手势，或手势 target 存在 _targetActions 而非 _targets。
        if (strat == 3) {
            UIView *target = hit;
            while (target) {
                BOOL fired = NO;
                for (UIGestureRecognizer *g in target.gestureRecognizers) {
                    if (!g.enabled) continue;
                    NSMutableArray *acts = [NSMutableArray array];
                    NSArray *ts = nil;
                    @try { ts = [g valueForKey:@"_targets"]; } @catch (NSException *e) {}
                    for (id tObj in ts) {
                        id tg = nil; NSString *act = nil;
                        @try {
                            tg = [tObj valueForKey:@"_target"];
                            act = [tObj valueForKey:@"_action"];
                        } @catch (NSException *e) {}
                        if (tg && act) [acts addObject:@[tg, act]];
                    }
                    // iOS 15+ 部分手势改用 _targetActions
                    NSArray *tas = nil;
                    @try { tas = [g valueForKey:@"_targetActions"]; } @catch (NSException *e) {}
                    for (id ta in tas) {
                        id tg = nil; NSString *act = nil;
                        @try {
                            tg = [ta valueForKey:@"_target"];
                            act = [ta valueForKey:@"_action"];
                        } @catch (NSException *e) {}
                        if (tg && act) [acts addObject:@[tg, act]];
                    }
                    for (NSArray *pair in acts) {
                        id tg = pair[0]; NSString *act = pair[1];
                        SEL sel = NSSelectorFromString(act);
                        if (![tg respondsToSelector:sel]) continue;
                        NSMethodSignature *sig = [tg methodSignatureForSelector:sel];
                        if (!sig) continue;
                        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
                        [inv setTarget:tg];
                        [inv setSelector:sel];
                        if (sig.numberOfArguments >= 3) {
                            id arg = g;
                            [inv setArgument:&arg atIndex:2];
                        }
                        [inv invoke];
                        fired = YES;
                    }
                }
                if (fired) {
                    SNWriteLog([NSString stringWithFormat:@"手势target点击(策略3): %@",
                                NSStringFromClass(target.class)]);
                    return;
                }
                // target 挖不到（如 LynxTouchHandler）：直接驱动识别器本身
                BOOL drove = NO;
                for (UIGestureRecognizer *g in target.gestureRecognizers) {
                    if (!g.enabled) continue;
                    if (g.state == UIGestureRecognizerStateBegan ||
                        g.state == UIGestureRecognizerStateChanged) continue;
                    // 与通用引擎一致：跳过滚动容器内建识别器，直奔真正接点击的
                    NSString *gcls3 = NSStringFromClass(g.class);
                    if ([gcls3 containsString:@"UIScrollView"] ||
                        [gcls3 containsString:@"UIDragAutoScroll"] ||
                        [gcls3 containsString:@"UIHover"]) continue;
                    NSInteger tid2 = (NSInteger)(arc4random_uniform(100000) + 1);
                    double t0 = NSProcessInfo.processInfo.systemUptime;
                    UITouch *gt = [self snTouchAt:point inWindow:win view:hit
                                            phase:UITouchPhaseBegan identifier:tid2];
                    NSSet *gts = [NSSet setWithObject:gt];
                    UIEvent *gev = [self snEventWithTouches:gts inWindow:win];
                    @try {
                        [gt setValue:@(t0) forKey:@"_timestamp"];
                        [g touchesBegan:gts withEvent:gev];
                        [gt setValue:@(UITouchPhaseEnded) forKey:@"_phase"];
                        [gt setValue:@(t0 + 0.06) forKey:@"_timestamp"];
                        [g touchesEnded:gts withEvent:gev];
                    } @catch (NSException *e) { continue; }
                    NSInteger st = g.state;
                    if (st == UIGestureRecognizerStateEnded || st == UIGestureRecognizerStateChanged) {
                        SNWriteLog([NSString stringWithFormat:@"驱动识别器成功(策略3): %@ on %@",
                                    NSStringFromClass(g.class), NSStringFromClass(target.class)]);
                        return;
                    }
                    drove = YES;
                }
                if (drove) {
                    SNWriteLog([NSString stringWithFormat:@"驱动识别器未触发(策略3), 补sendEvent: %@",
                                NSStringFromClass(hit.class)]);
                    UITouch *touch = [self snTouchAt:point inWindow:win view:hit
                                               phase:UITouchPhaseBegan identifier:tid];
                    UIEvent *event = [self snEventWithTouches:[NSSet setWithObject:touch] inWindow:win];
                    [[UIApplication sharedApplication] sendEvent:event];
                    [touch setValue:@(UITouchPhaseEnded) forKey:@"_phase"];
                    [[UIApplication sharedApplication] sendEvent:event];
                    return;
                }
                target = target.superview;
            }
            // 没找到手势 target：先 dump 命中链诊断，再试底部直播手势兜底，最后退回 sendEvent
            [self dumpViewsNearPoint:point inWindow:win];
            if ([self snFireBottomLiveGestureInWindow:win]) return;
            UITouch *touch = [self snTouchAt:point inWindow:win view:hit
                                       phase:UITouchPhaseBegan identifier:tid];
            UIEvent *event = [self snEventWithTouches:[NSSet setWithObject:touch] inWindow:win];
            [[UIApplication sharedApplication] sendEvent:event];
            [touch setValue:@(UITouchPhaseEnded) forKey:@"_phase"];
            [[UIApplication sharedApplication] sendEvent:event];
            SNWriteLog([NSString stringWithFormat:@"手势target未找到，退回sendEvent(策略3): %@",
                        NSStringFromClass(hit.class)]);
            return;
        }
    } @catch (NSException *ex) {
        SNWriteLog([NSString stringWithFormat:@"点击策略%ld失败: %@", (long)(self.tapStrategy % 4), ex.reason]);
    } @finally {
        self.iconBtn.hidden = ih; self.panel.hidden = ph; self.logPanel.hidden = lh;
        self.iconBtn.alpha = ia; self.panel.alpha = pa; self.logPanel.alpha = la;
    }
}
@end

// 触摸透视：拦截真实触摸事件，记录用户手指按下/抬起时的命中链与手势状态（只记不点）
// 关键：用公开 API event.allTouches（iOS 13+ 已无 _touches 私有键），并在 %orig 前抓
// phase 快照，避免分发后 phase 变化漏记；分发后再读手势最终 state 判断谁接走了点击。
%hook UIApplication
- (void)sendEvent:(UIEvent *)event {
    SNAutomationEngine *eng = nil;
    NSMutableArray *endedTouches = nil;
    @try {
        eng = [SNAutomationEngine shared];
        NSSet *all = event.allTouches;
        if (!all.count) {
            id fallback = [event valueForKey:@"_touches"];
            if ([fallback isKindOfClass:[NSSet class]]) all = fallback;
        }
        for (UITouch *t in all) {
            if (![t isKindOfClass:[UITouch class]]) continue;
            if (objc_getAssociatedObject(t, &kSNSyntheticKey)) continue;  // 跳过程序合成的
            // 抓取真实手指 UITouch 的全部字段快照（治本：克隆真实触摸结构骗过 Lynx）。
            // 只需随手点一次屏幕即可学到，之后合成点击都基于这份完整模板。
            if (!eng.realTouchTemplate && t.phase == UITouchPhaseBegan) {
                [eng captureRealTouchTemplate:t];
            }
            if (eng.touchSpyMode) {
                UITouchPhase ph = t.phase;
                if (ph == UITouchPhaseBegan || ph == UITouchPhaseEnded) {
                    // 在 %orig 前直接记命中链，避免分发后 phase/视图变化漏记
                    [eng spyLogTouch:t phase:ph afterEvent:NO];
                    if (ph == UITouchPhaseEnded) {
                        if (!endedTouches) endedTouches = [NSMutableArray array];
                        [endedTouches addObject:t];
                    }
                }
            }
        }
    } @catch (NSException *e) {
        SNWriteLog([@"触摸透视钩子异常: " stringByAppendingString:e.reason]);
    }
    %orig;
    for (UITouch *t in endedTouches) {
        @try { [eng spyLogTouch:t phase:UITouchPhaseEnded afterEvent:YES]; } @catch (NSException *e) {}
    }
}
%end

%hook UIViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [[SNAutomationEngine shared] scheduleScan];
    });
}
%end
