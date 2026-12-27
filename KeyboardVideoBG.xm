#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <dispatch/dispatch.h>
#import "GKVideoData.h"
#import "GKPrefs.h"

/*
 * KeyboardVideoBG - 全局键盘视频背景 - 怂皮花蛋
 * ============================================================
 * 全局所有弹键盘的 App 生效（filter 按键盘类匹配，零 bundle 维护）。
 * 视频来源优先级：
 *   1. 用户在设置面板从相册选的自定义视频（CFPreferences 全局域）
 *   2. 内嵌默认视频（GKVideoData.h base64）
 * 总开关：设置面板 Enabled，默认开。改动后 Darwin 通知实时刷新。
 *
 * 关键结论（实机验证）：
 *   1. 键盘面板 UIKBKeyplaneView 不在 App 的 windows/connectedScenes 里，
 *      必须用 hook 的 self（面板自身），从窗口遍历永远找不到。
 *   2. App 沙盒看不到 /var/jb —— 视频存 CFPreferences 全局域（cfprefsd 跨沙盒），
 *      实测 2MB 字符串跨进程读写成功，解码到各 App 沙盒 tmp 播放。
 *   3. state==2 表示按键按下（实测 793 次），但挂视频用 didMoveToWindow 更早。
 *   4. 视频层只能挂 UIKBKeyplaneView.layer；挂 UIInputSetHostView.layer 时
 *      AVPlayer 正常、readyForDisplay=1，但视频帧不参与合成（0.0.11 实测不可见）。
 */

static NSString *const kVideoLog = @"[GKGlobalVideo]";
static NSString *const kGKCustomVideoFile = @"gk_custom_video.mp4";

@interface UIKBKeyplaneView : UIView
- (void)setState:(int)state forKey:(id)key;
- (void)drawContentsOfRenderers:(id)renderers;   // 系统重绘入口，用作兜底
@end

// Logos 对 %hook 只生成 @class 前置声明，必须显式声明继承 UIView，
// 否则 self.window / 传给 UIView* 参数都会编译失败（0.0.8 首次编译失败原因）。
@interface UIKBKeyView : UIView
@end
@interface UIKBSplitImageView : UIView
@end

// ===== v0.0.14 修复「键盘顶部与底部没覆盖到」=====
// 根因：0.0.13 的 frame 尺寸缓存在 didMoveToWindow 早期（superview 链还没建立）
// 就把 plane.bounds (0,0,430,243) 缓存下来，之后一直命中旧值，视频层 frame
// 从未扩大成 (0,-45,430,391)。实机守护日志确认 plane.layer[0].f = "0,0,430,243"。
// 实机探测 gk_probe_cover013.py：把测试层 frame 改成 (0,-45,430,391) 后整窗截图，
// 键区 97.4%、底部 99.5% 被覆盖（预测栏 0%，属另一处的层级遮挡，待单独处理）。
// 本版：层级未就绪返回 CGRectZero 且不缓存 + 关掉 plane->host 链上裁剪。
// ===== v0.0.13 修复异常卡顿（性能重构，视觉效果与 0.0.12 完全一致）=====
// 0.0.11/0.0.12 卡顿的三个叠加根因：
//   1) 对独立 CALayer 直接写 opacity 且未禁用隐式动画：每次写入都会创建
//      0.25s 隐式动画并提交渲染服务器。20Hz * ~40 层 ≈ 800 次/秒动画
//      创建/打断，合成器持续被抢占 -> 整机掉帧（最主要原因）。
//   2) 20Hz 主线程定时器每次全量遍历 subviews、拷贝 layer.sublayers，
//      并做 convertRect:fromView: 坐标换算，插在触摸与键盘动画之间抢主线程。
//   3) UIKBKeyView -displayLayer: 里改 layer 属性，绘制回调内触发额外合成；
//      layoutSubviews 每帧调 setupOnPlane: 做坐标换算 + 写 frame，有布局反馈风险。
// 解法：
//   - 一次性收集需压层的弱引用（NSHashTable），高频路径只做浮点比较；
//   - 所有 opacity 写入包进 [CATransaction setDisableActions:YES]；
//   - 定时器 20Hz -> 2Hz 纯兜底，且不再做坐标换算/frame 同步；
//   - 按键态白块靠 setState:forKey: 即时补压（缓存 + 无动画，微秒级）；
//   - 删除 displayLayer: hook；视频 frame 用尺寸缓存，layout 稳态零开销。
//
// 层归属（0.0.8~0.0.10 逐层隐藏 + 进程内截图统计得出，勿改）：
//   第 1 个可见 UIKBSplitImageView = 所有字母键白色圆角底块（压）
//   第 2 个可见 = 字母/符号 glyph（保留）
//   每个 UIKBKeyView 的 L0 = 功能键浅灰底、L1 = 空格白底、L2 = 字母 glyph（保留）
static inline Class GKSplitCls(void) {
    static Class c = nil; if (!c) c = NSClassFromString(@"UIKBSplitImageView"); return c;
}
static inline Class GKKeyCls(void) {
    static Class c = nil; if (!c) c = NSClassFromString(@"UIKBKeyView"); return c;
}
static inline Class GKPlaneCls(void) {
    static Class c = nil; if (!c) c = NSClassFromString(@"UIKBKeyplaneView"); return c;
}
static inline Class GKHostCls(void) {
    static Class c = nil; if (!c) c = NSClassFromString(@"UIInputSetHostView"); return c;
}
static inline Class GKAssistantCls(void) {
    static Class c = nil; if (!c) c = NSClassFromString(@"TUISystemInputAssistantView"); return c;
}
// 键盘完整容器：UIInputSetHostView (430x391) = 预测栏(45) + 键区(243) + 底部(103)。
// 实机逐层验证：测试色层插到它的 layer atIndex:0 后三区均被覆盖。
// 现在只用它做坐标换算（见 GKVideoRectForPlane），视频层不挂在它的 layer 上。
static inline UIView *GKHostForPlane(UIKBKeyplaneView *plane) {
    UIView *v = plane;
    for (int i = 0; i < 12 && v; i++) {
        if ([v isKindOfClass:GKHostCls()]) return v;
        v = v.superview;
    }
    return plane;   // 兜底：找不到就退回键区，保证功能不丢
}
// 视频层挂在 plane.layer，frame 用「整个键盘容器在 plane 坐标系里的矩形」：
// plane 在 host 的 y=45，host 高 391 -> (0,-45,430,391)。
// v0.0.14 关键修复：0.0.13 的 GKVideoRectCached 在 didMoveToWindow 早期
// （superview 链尚未建立、GKHostForPlane 退回 plane 自身）就把 plane.bounds
// (0,0,430,243) 写进缓存，之后一直命中旧值 -> 视频层 frame 从未扩大，
// 用户看到「键盘底部/顶部没覆盖到」。现在层级未就绪返回 CGRectZero 且不缓存，
// 调用点遇到 CGRectZero 不改 frame；只有换算出比 plane 更高的 rect 才缓存。
static __unsafe_unretained UIKBKeyplaneView *gkRectPlane = nil;
static CGSize gkRectPlaneSize = {0, 0};
static CGRect gkRectValue = {{0, 0}, {0, 0}};
// v0.0.15：视频源黑边检测结果（后台抽帧算一次，供 GKVideoRectCached 使用）
static CGFloat gkContentFrac = 1.0;   // 有效画面高 / 视频源高
static CGFloat gkSrcW = 0, gkSrcH = 0;
static inline void GKInvalidateRectCache(void) {
    gkRectPlane = nil;
    gkRectPlaneSize = CGSizeZero;
}
// 返回 CGRectZero 表示「层级未就绪，调用点不要改 frame」
static inline CGRect GKVideoRectCached(UIKBKeyplaneView *plane) {
    if (!plane) return CGRectZero;
    CGSize sz = plane.bounds.size;
    if (gkRectPlane == plane && gkRectValue.size.height > sz.height + 1
        && CGSizeEqualToSize(gkRectPlaneSize, sz)) return gkRectValue;
    UIView *host = GKHostForPlane(plane);
    if (!host || host == plane) return CGRectZero;
    CGRect r = [plane convertRect:host.bounds fromView:host];
    if (r.size.width <= 100 || r.size.height <= sz.height + 1) return CGRectZero;
    // v0.0.15：按视频源自带黑边的比例水平放大视频层。
    // 实机抽帧：用户视频 1080x2114 中有效画面只有 y=[656,1456]（37.8%），
    // 上下各 31% 是纯黑；ResizeAspectFill 把黑边一起放大 -> 键盘顶部/底部出现黑带
    // （用户反馈「顶部与底部还是没覆盖到」）。
    // k = (容器高 × 源宽) / (容器宽 × 有效画面高)，水平居中后让裁剪窗口
    // 正好落在有效画面上，黑边被裁到容器之外，画面铺满预测栏+键区+底部。
    if (gkContentFrac < 0.995 && gkSrcW > 0 && gkSrcH > 0) {
        CGFloat contentH = gkContentFrac * gkSrcH;
        CGFloat k = (r.size.height * gkSrcW) / (r.size.width * contentH);
        if (k > 1.0 && k < 3.0) {
            CGFloat nw = r.size.width * k;
            r.origin.x -= (nw - r.size.width) / 2;
            r.size.width = nw;
        }
    }
    gkRectPlane = plane;
    gkRectPlaneSize = sz;
    gkRectValue = r;
    return r;
}

// ===== v0.0.15 视频源自带黑边检测（仅首次创建播放器时在后台跑一次）=====
static void GKDetectVideoContent(NSString *path) {
    gkContentFrac = 1.0; gkSrcW = 0; gkSrcH = 0;
    @autoreleasepool {
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
        AVAssetImageGenerator *gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
        gen.appliesPreferredTrackTransform = YES;
        CGImageRef cg = [gen copyCGImageAtTime:CMTimeMake(1, 2) actualTime:NULL error:NULL];
        if (!cg) return;
        CGFloat sw = CGImageGetWidth(cg), sh = CGImageGetHeight(cg);
        if (sw >= 16 && sh >= 16) {
            const size_t N = 128;
            UInt8 *buf = (UInt8 *)calloc(N * 4, 1);
            CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
            // 1 x N 竖条：把整帧压成 128 行，每行取该行平均色，逐行找连续纯黑带
            CGContextRef ctx = CGBitmapContextCreate(buf, 1, N, 8, 4, cs,
                kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);  // RGBA
            if (ctx) {
                CGContextDrawImage(ctx, CGRectMake(0, 0, 1, N), cg);
                int top = 0, bot = 0;
                for (int i = 0; i < (int)N; i++) {
                    UInt8 rr = buf[i*4], gg = buf[i*4+1], bb = buf[i*4+2];
                    if (MAX(MAX(rr, gg), bb) < 26) top = i + 1; else break;
                }
                for (int i = (int)N - 1; i >= 0; i--) {
                    UInt8 rr = buf[i*4], gg = buf[i*4+1], bb = buf[i*4+2];
                    if (MAX(MAX(rr, gg), bb) < 26) bot++; else break;
                }
                CGFloat frac = 1.0 - (top + bot) / (CGFloat)N;
                if (frac > 0.05 && frac < 0.995) {
                    gkContentFrac = frac; gkSrcW = sw; gkSrcH = sh;
                    NSLog(@"%@ content frac=%.3f src=%.0fx%.0f (top=%d bot=%d rows)",
                          kVideoLog, frac, sw, sh, top, bot);
                }
                CGContextRelease(ctx);
            }
            CGColorSpaceRelease(cs);
            free(buf);
        }
        CGImageRelease(cg);
    }
}
// 让视频层能溢出 plane.bounds 显示到预测栏/底部：关掉 plane->host 链上的裁剪。
// 实机探测（_cover13_A_base.png）：扩大 frame 的测试层在键区 97.4%、底部 99.5%
// 可见，关裁剪不改变结果，但真机合成会遵守 masksToBounds，故仍逐层关掉。
static inline void GKUnclipAncestors(UIKBKeyplaneView *plane) {
    UIView *v = plane;
    for (int i = 0; i < 12 && v; i++) {
        if (v.clipsToBounds) v.clipsToBounds = NO;
        if (v.layer.masksToBounds) v.layer.masksToBounds = NO;
        if ([v isKindOfClass:GKHostCls()]) break;
        v = v.superview;
    }
}
// 预测栏覆盖：host.layer 的 sublayers 顺序（对应 host.subviews）实机为
//   i0 键区容器UIView(0,45,430,243) / i1 UIKBInputBackdropView(0,0,430,45 预测栏背景)
//   / i2 UIKeyboardDockView(op=0) / i3 _UIKBCompatInputView(plane 所在子树) / i4 预测栏按钮
// i1 画在 i3 之后，把 plane 子树溢出到预测栏的视频盖住（测试色层预测栏 0% 的根因）。
// 解法：把 plane 所在的 host 直接子视图提到 i1 之上，把预测栏按钮层提到更上方。
// 只改 zPosition，不动 sublayer 顺序、不动视频层挂载点（避免 0.0.11 丢帧问题）。
static inline void GKFixPredictionBarZ(UIKBKeyplaneView *plane) {
    UIView *host = GKHostForPlane(plane);
    if (!host || host == plane) return;
    UIView *v = plane, *child = nil;
    for (int i = 0; i < 12 && v && v != host; i++) { child = v; v = v.superview; }
    if (child && child.superview == host && child.layer.zPosition < 1000) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        child.layer.zPosition = 1000;
        [CATransaction commit];
    }
    Class assistant = GKAssistantCls();
    if (!assistant) return;
    for (UIView *s in host.subviews) {
        if ([s isKindOfClass:assistant] && s.layer.zPosition < 2000) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            s.layer.zPosition = 2000;
            [CATransaction commit];
        }
    }
}

// ===== 白底压制：弱引用缓存 + 禁用隐式动画 =====
static NSHashTable *gkCloakLayers = nil;   // weak CALayer，层销毁自动出表
static inline void GKApplyCloak(void) {
    NSHashTable *t = gkCloakLayers;
    if (!t || t.count == 0) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (CALayer *l in t) {
        if (l && l.opacity > 0.001) l.opacity = 0.0;
    }
    [CATransaction commit];   // 稳态：零属性写入、零动画事务
}
static inline void GKRefreshCloakCache(UIKBKeyplaneView *plane) {
    if (!plane) return;
    NSHashTable *t = [NSHashTable weakObjectsHashTable];
    NSUInteger visibleSplit = 0;
    for (UIView *v in plane.subviews) {
        if ([v isKindOfClass:GKSplitCls()]) {
            if (v.hidden) continue;
            if (++visibleSplit == 1) [t addObject:v.layer];   // 字母键白底
        } else if ([v isKindOfClass:GKKeyCls()]) {
            NSArray *ls = v.layer.sublayers;
            NSUInteger n = ls.count;
            if (n > 0) [t addObject:ls[0]];   // 功能键浅灰底
            if (n > 1) [t addObject:ls[1]];   // 空格白底
        }
    }
    gkCloakLayers = t;
}
// 单键回调：只压自己，O(1)，不触发全表遍历
static inline void GKCloakKey(UIView *key) {
    NSArray *ls = key.layer.sublayers;
    NSUInteger n = ls.count;
    if (n == 0) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    { CALayer *a = ls[0]; if (a.opacity > 0.001) a.opacity = 0.0; }  // 功能键浅灰底
    if (n > 1) { CALayer *b = ls[1]; if (b.opacity > 0.001) b.opacity = 0.0; }  // 空格白底
    [CATransaction commit];
}

@interface GKVideoBG : NSObject
@property (nonatomic, strong) AVPlayer *player;
@property (nonatomic, strong) AVPlayerLayer *playerLayer;
@property (nonatomic, weak) UIKBKeyplaneView *attachedPlane;
@property (nonatomic, assign) BOOL loading;
@property (nonatomic, copy) NSString *videoPath;
@property (nonatomic, copy) NSString *currentVideoB64;   // 当前使用的视频源标识
@property (nonatomic, assign) BOOL videoReady;              // 视频已解码写入沙盒 tmp
+ (instancetype)shared;
- (void)setupOnPlane:(UIKBKeyplaneView *)plane;
- (void)refreshFromPrefs;   // 设置改动后调用：重选视频源
- (void)detach;             // 总开关关闭：移除视频层
- (void)pause;              // 键盘收起：暂停解码
- (void)attachToPlane:(UIKBKeyplaneView *)plane;  // 复用已有播放器，迁移 layer 到键区面板
- (void)syncPlaneFrame:(UIKBKeyplaneView *)plane;  // 尺寸变化时校正视频层 frame
@end

static dispatch_source_t gkCloakTimer = nil;
static inline void GKStopCloakTimer(void) {
    if (gkCloakTimer) { dispatch_source_cancel(gkCloakTimer); gkCloakTimer = nil; }
}
static inline void GKStartCloakTimer(UIKBKeyplaneView *plane) {
    if (gkCloakTimer) return;                 // 键盘存在期间只保留一个
    UIKBKeyplaneView *heldPlane = plane;   // timer 期间持有，键盘收起取消后释放
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    gkCloakTimer = t;
    // 2Hz 纯兜底（0.0.11/12 的 20Hz 是卡顿源之一）；按键态由 setState:forKey: 即时补压。
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                              (uint64_t)(0.5 * NSEC_PER_SEC), (uint64_t)(0.1 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(t, ^{
        if (!heldPlane.window) { GKStopCloakTimer(); return; }
        GKRefreshCloakCache(heldPlane);   // 结构可能被系统重建
        GKApplyCloak();                   // 只做浮点比较 + 一次无动画 CATransaction
        GKUnclipAncestors(heldPlane);     // 2Hz 低频兜底，防系统重置裁剪
        GKFixPredictionBarZ(heldPlane);   // 2Hz 低频兜底，防系统重置 zPosition
        // 注意：定时器里不做 convertRect / frame 同步，交给 layoutSubviews
    });
    dispatch_resume(t);
}

#pragma mark - 视频背景管理器

static void gkDarwinCallback(CFNotificationCenterRef center, void *observer,
                             CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
        GKPrefsInvalidateConfig();
        [[GKVideoBG shared] refreshFromPrefs];
    });
}

@implementation GKVideoBG

+ (instancetype)shared {
    static GKVideoBG *inst = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [[self alloc] init]; });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        [self selectVideoSource];
        // 循环播放通知在首次真正创建 AVPlayerItem 时注册，避免重复回调
        // 监听设置面板的改动通知（跨进程 Darwin 通知）
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
            NULL,
            gkDarwinCallback,
            (__bridge CFStringRef)kGKNotifyChanged,
            NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
    }
    return self;
}

// 选择视频源：自定义优先，否则内嵌；解码到沙盒 tmp
- (void)selectVideoSource {
    NSString *custom = GKPrefsReadVideoB64();
    BOOL hasCustom = (custom.length > 1000);
    NSString *source = hasCustom ? custom : kGKVideoB64;
    NSString *tag = hasCustom ? [@"custom:" stringByAppendingString:(GKPrefsReadVideoName() ?: @"自定义")] : @"embedded";

    // 用「是否自定义 + base64 前 200 字符 + 长度」做指纹，避免每次都对比 2MB 全串
    NSString *fingerprint = [NSString stringWithFormat:@"%d|%lu|%@", hasCustom,
        (unsigned long)source.length, [source substringToIndex:MIN(200, source.length)]];
    if ([fingerprint isEqualToString:self.currentVideoB64]) return;  // 源没变
    self.currentVideoB64 = fingerprint;
    self.videoReady = NO;   // 换源期间先标记未就绪，避免用旧标志读到新路径

    NSString *tmp = NSTemporaryDirectory();
    NSString *fname = hasCustom ? kGKCustomVideoFile : @"gk_background_video.mp4";
    NSString *path = [tmp stringByAppendingPathComponent:fname];
    self.videoPath = path;

    NSData *decoded = [[NSData alloc] initWithBase64EncodedString:source
                                                          options:NSDataBase64DecodingIgnoreUnknownCharacters];
    NSLog(@"%@ source=%@ decoded=%lu bytes", kVideoLog, tag, (unsigned long)decoded.length);
    if (!decoded || decoded.length < 100000) {
        NSLog(@"%@ decode FAILED", kVideoLog);
        return;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtPath:path error:nil];
    NSError *err = nil;
    BOOL ok = [decoded writeToFile:path options:NSDataWritingAtomic error:&err];
    self.videoReady = (ok && decoded.length > 0);
    NSLog(@"%@ write ok=%d ready=%d err=%@", kVideoLog, ok, self.videoReady, err);
}

// 设置改动后：重新选源并重建播放器
- (void)refreshFromPrefs {
    NSLog(@"%@ refreshFromPrefs", kVideoLog);
    if (!GKPrefsReadEnabled()) {
        [self detach];
        self.currentVideoB64 = nil;  // 下次开启时强制重选
        return;
    }
    NSString *oldSource = self.currentVideoB64;
    [self selectVideoSource];
    BOOL sourceChanged = ![oldSource isEqualToString:self.currentVideoB64];
    NSLog(@"%@ sourceChanged=%d old=%@ new=%@", kVideoLog, sourceChanged, oldSource, self.currentVideoB64);
    if (sourceChanged && self.attachedPlane) {
        UIKBKeyplaneView *plane = self.attachedPlane;
        [self detach];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self setupOnPlane:plane];
        });
    }
}

// 键盘收起：暂停播放，停止后台解码（layer 保留，键盘再出现时恢复）
- (void)pause {
    [self.player pause];
}

// 总开关关闭：暂停并移除视频层
- (void)detach {
    [self.player pause];
    [self.playerLayer removeFromSuperlayer];
    self.playerLayer = nil;
    self.player = nil;
    NSLog(@"%@ DETACHED (disabled)", kVideoLog);
}

// 把已有的视频 layer 迁移到新面板：不重建 AVPlayer、不重新打开文件、不重新解码。
// 键盘每次弹出会生成新的 UIKBKeyplaneView，走这里只需几次 CALayer 操作（主线程 <1ms）。
- (void)attachToPlane:(UIKBKeyplaneView *)plane {
    if (!plane || !self.playerLayer || !self.player) return;
    // 0.0.11 挂在 UIInputSetHostView.layer 导致视频帧不合成 -> 唯一已验证可用的 plane.layer
    CALayer *pl = plane.layer;
    if (self.playerLayer.superlayer != pl) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        [self.playerLayer removeFromSuperlayer];
        [pl insertSublayer:self.playerLayer atIndex:0];   // 键区面板最底层
        [CATransaction commit];
    }
    GKUnclipAncestors(plane);                            // 允许视频层溢出到预测栏/底部
    GKFixPredictionBarZ(plane);                           // 让溢出的视频画在预测栏背景之上
    CGRect r = GKVideoRectCached(plane);
    // 层级未就绪时先设键区大小，后续 syncPlaneFrame: 拿到 host 后会改成 (0,-45,430,391)
    self.playerLayer.frame = CGRectIsEmpty(r) ? plane.bounds : r;
    self.playerLayer.zPosition = -1000;
    plane.backgroundColor = [UIColor clearColor];
    self.attachedPlane = plane;
    if (self.player.rate == 0) [self.player play];
}

// 尺寸变化（旋转/横竖屏/预测栏增减）时同步；若 layer 被系统移走则重新挂
- (void)syncPlaneFrame:(UIKBKeyplaneView *)plane {
    if (!plane || !self.playerLayer) return;
    if (self.playerLayer.superlayer != plane.layer) { [self attachToPlane:plane]; return; }
    CGRect r = GKVideoRectCached(plane);
    if (!CGRectIsEmpty(r) && !CGRectEqualToRect(self.playerLayer.frame, r)) self.playerLayer.frame = r;
}

- (void)setupOnPlane:(UIKBKeyplaneView *)plane {
    if (!plane) return;

    // 1) 已挂在当前面板：只校正 frame / 恢复播放，零开销
    if (self.playerLayer && self.playerLayer.superlayer == plane.layer) {
        CGRect r = GKVideoRectCached(plane);
        if (!CGRectIsEmpty(r) && !CGRectEqualToRect(self.playerLayer.frame, r)) self.playerLayer.frame = r;
        if (self.player && self.player.rate == 0) [self.player play];
        return;
    }

    // 2) 播放器已存在但换了新面板（每次弹出键盘走这里）：只迁移 layer，零解码。
    //    这是「每次弹出键盘都卡顿」的根治点：旧实现每次都重建 AVPlayer/AVPlayerItem。
    if (self.playerLayer && self.player) {
        [self attachToPlane:plane];
        return;
    }

    // 3) 首次：异步创建播放器，完全避开键盘弹出动画的主线程
    if (self.loading || !self.videoReady || !self.videoPath) return;
    if (!GKPrefsReadEnabled()) return;   // 只在首次读一次配置（已带进程内缓存）
    if (plane.bounds.size.width < 100 || plane.bounds.size.height < 80) return;

    self.loading = YES;
    self.attachedPlane = plane;   // weak，面板销毁自动置 nil
    NSString *path = self.videoPath;
    __weak typeof(self) weakSelf = self;

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        // v0.0.15：抽一帧检测视频自带黑边（后台一次性，约几十 ms）
        GKDetectVideoContent(path);
        // AVPlayerItem 初始化会同步探测文件并建立解码管线，放后台做
        AVPlayerItem *item = [AVPlayerItem playerItemWithURL:[NSURL fileURLWithPath:path]];
        AVPlayer *player = [AVPlayer playerWithPlayerItem:item];
        player.volume = 0.0;
        player.allowsExternalPlayback = NO;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            AVPlayerLayer *layer = [AVPlayerLayer playerLayerWithPlayer:player];
            layer.videoGravity = AVLayerVideoGravityResizeAspectFill;
            layer.masksToBounds = YES;
            layer.zPosition = -1000;
            self.player = player;
            self.playerLayer = layer;
            self.loading = NO;
            GKInvalidateRectCache();   // v0.0.15：让黑边检测算出的放大系数生效
            [[NSNotificationCenter defaultCenter] addObserver:self
                                                     selector:@selector(videoDidEnd:)
                                                         name:AVPlayerItemDidPlayToEndTimeNotification
                                                       object:item];
            UIKBKeyplaneView *cur = self.attachedPlane;
            if (cur) [self attachToPlane:cur];
            NSLog(@"%@ VIDEO_READY (async, player reused from now on)", kVideoLog);
        });
    });
}

- (void)videoDidEnd:(NSNotification *)n {
    if (!self.player) return;
    __weak typeof(self) weakSelf = self;
    [self.player seekToTime:kCMTimeZero toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero
          completionHandler:^(BOOL finished) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf.player play];
            NSLog(@"%@ loop restarted", kVideoLog);
        });
    }];
}

@end

#pragma mark - Hook 键盘面板（self 即面板，实测唯一可行入口）

%hook UIKBKeyplaneView

// 键盘视图进入 window —— 最早能拿到有效 bounds 的时机
- (void)didMoveToWindow {
    %orig;
    if (self.window) {
        GKInvalidateRectCache();
        [[GKVideoBG shared] setupOnPlane:self];
        GKRefreshCloakCache(self);
        GKApplyCloak();
        GKStartCloakTimer(self);       // 2Hz 纯兜底，UI 静止时也不复白
    } else {
        [[GKVideoBG shared] pause];   // 键盘收起即停止解码
        GKStopCloakTimer();
        gkCloakLayers = nil;
    }
}

// 布局完成兜底：稳态只做一次尺寸缓存比较 + 浮点比较
- (void)layoutSubviews {
    %orig;
    [[GKVideoBG shared] syncPlaneFrame:self];
    GKApplyCloak();
}

// 系统重绘入口兜底：切 keyplane / shift / 按键重绘后系统可能重建层或复位 opacity
- (void)drawContentsOfRenderers:(id)renderers {
    %orig;
    GKRefreshCloakCache(self);
    GKApplyCloak();
}

// 按键按下(state==2)/抬起时系统会复位各键底块 opacity（空格/发送白块闪现的根因）。
// 这里只做缓存层的浮点比较，不读配置、不碰 AVPlayer、不做隐式动画。
- (void)setState:(int)state forKey:(id)key {
    %orig;
    GKApplyCloak();
}

%end

%hook UIKBKeyView
- (void)didMoveToWindow {
    %orig;
    if (self.window) GKCloakKey(self);
}
- (void)layoutSubviews {
    %orig;
    GKCloakKey(self);
}
- (void)drawContentsOfRenderers:(id)renderers {
    %orig;
    GKCloakKey(self);
}
// v0.0.13: 不再 hook displayLayer:。绘制回调内改 layer 属性会触发额外合成，
// 是 0.0.12 卡顿源之一；drawContentsOfRenderers: 已覆盖键重绘时机。
%end

// 切 keyplane 时系统可能重建 split view 对象，这里刷新缓存并立刻补压一次
%hook UIKBSplitImageView
- (void)didMoveToWindow {
    %orig;
    UIView *sup = self.superview;
    if (self.window && sup && [sup isKindOfClass:GKPlaneCls()]) {
        GKRefreshCloakCache((UIKBKeyplaneView *)sup);
        GKApplyCloak();
    }
}
%end

%ctor {
    NSLog(@"%@ loaded (v0.0.15: auto-detect letterbox in video source and zoom layer to fill whole keyboard; v0.0.13/14 fixes kept)", kVideoLog);
    // 系统全局注入（Bundles: com.apple.UIKit）下，每个 UIKit 进程都会加载本 dylib。
    // 后台线程预热：解码视频并写入沙盒 tmp，避开键盘弹出动画时的主线程同步解码。
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [[GKVideoBG shared] selectVideoSource];
    });
}
