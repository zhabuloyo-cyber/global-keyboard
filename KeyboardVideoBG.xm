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

// ===== v0.0.12 视频恢复可见 + 覆盖预测栏/底部 + 按键态无白块 =====
// 之前两版判断都错了：0.0.6 用系统 hideKeyCaps: 隐藏的是字母层；
// 0.0.7 压 UIKBKeyView 的第 0 个 _UIKBKeyViewLayer，白块一个没少。
// 用「隐藏候选层 -> 进程内 renderInContext 截图 -> 统计白色/浅色像素」逐层定位：
//   UIKBKeyplaneView.subviews 里有 3 个 UIKBSplitImageView（全屏）：
//     j0 hidden   —— 未使用
//     j1 可见     —— 画所有字母键的白色圆角底块（压掉后白色像素 448812 -> 82570）
//     j2 可见     —— 画字母/符号 glyph（压掉后暗色像素 17622 -> 4586，必须保留）
//   每个 UIKBKeyView 有 3 个 _UIKBKeyViewLayer：
//     L0 —— 功能键(shift/删除/123/搜索)的浅灰底块（0.0.8 漏掉，看图发现残留）
//     L1 —— 空格键白底
//     L2 —— 字母 glyph（保留）
// 组合 j1 + 各键 L0 + L1：白色像素 -> 0，图标与字母完整浮在视频背景上。
// 只改 layer.opacity，不动 hidden、不调用任何系统 hideKeyCaps:/hideKeyCap:。
// v0.0.11 把视频层改挂 UIInputSetHostView.layer（UIRemoteKeyboardWindow 下的
// input-set host），实机后果是「视频背景完全看不到」：AVPlayer 正常播放
// (rate=1, status=readyToPlay)、AVPlayerLayer.readyForDisplay=1、层也确实在
// host.layer[0] 且 opacity=1/未隐藏，但视频帧不参与该容器的合成（普通 CALayer
// 测试色层在同一位置是可见的，只有 AVPlayerLayer 不出画）。0.0.10 挂在
// UIKBKeyplaneView.layer 时用户确认视频可见 —— 回到这个唯一已验证可用的挂载点。
// 铺满预测栏/底部改为「坐标换算扩大 frame」：把 host.bounds 换算到 plane 坐标系
// 得到 (0,-45,430,391)，视频层仍在 plane.layer[0]（z=-1000），但覆盖整个键盘容器。
// 白底防御沿用 0.0.11：20Hz 定时器 + setState:forKey: / drawContentsOfRenderers: /
// displayLayer: 即时补压，全部只做浮点比较、零 I/O。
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
// 键盘完整容器：UIInputSetHostView (430x391) = 预测栏(45) + 键区(243) + 底部(103)。
// 实机逐层验证：把测试色层插到它的 layer atIndex:0 后，预测栏 100%、键区 86%、
// 底部 99.5% 被覆盖，无需压掉任何系统背景层（预测栏 backdrop 本身是半透明的）。
// 现在只用它做坐标换算（见 GKVideoRectForPlane），视频层不再挂在它的 layer 上。
static inline UIView *GKHostForPlane(UIKBKeyplaneView *plane) {
    UIView *v = plane;
    for (int i = 0; i < 12 && v; i++) {
        if ([v isKindOfClass:GKHostCls()]) return v;
        v = v.superview;
    }
    return plane;   // 兜底：找不到就退回键区，保证功能不丢
}
// 视频层仍挂在 plane.layer，但 frame 用「整个键盘容器在 plane 坐标系里的矩形」：
// plane 在 host 的 y=45，host 高 391 -> (0,-45,430,391) = 预测栏45 + 键区243 + 底部103。
// 用 convertRect:fromView: 自适应旋转/预测栏增减，避免硬编码坐标。
static inline CGRect GKVideoRectForPlane(UIKBKeyplaneView *plane) {
    UIView *host = GKHostForPlane(plane);
    if (host && host != plane) {
        CGRect r = [plane convertRect:host.bounds fromView:host];
        if (r.size.width > 100 && r.size.height > 100) return r;
    }
    return plane.bounds;
}
static inline void GKCloakKey(UIView *key) {
    NSArray *ls = key.layer.sublayers;
    NSUInteger n = ls.count;
    if (n > 0) { CALayer *a = ls[0]; if (a.opacity > 0.001) a.opacity = 0.0; }  // 功能键浅灰底
    if (n > 1) { CALayer *b = ls[1]; if (b.opacity > 0.001) b.opacity = 0.0; }  // 空格白底
    // 早退：稳态下高频调用只剩两次浮点比较
}
// 在 split view 自身 hook 里用：判断它是不是「第 1 个可见的 UIKBSplitImageView」
static inline BOOL GKIsCapSplit(UIView *v) {
    UIView *sup = v.superview;
    if (!sup || ![sup isKindOfClass:GKPlaneCls()] || v.hidden) return NO;
    NSUInteger n = 0;
    for (UIView *s in sup.subviews) {
        if (![s isKindOfClass:GKSplitCls()] || s.hidden) continue;
        if (++n == 1) return (s == v);
    }
    return NO;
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
- (void)syncPlaneFrame:(UIKBKeyplaneView *)plane;  // 定时器里校正视频层 frame
@end

static inline void GKCloakPlane(UIKBKeyplaneView *plane);   // 前向声明

static dispatch_source_t gkCloakTimer = nil;
static inline void GKStopCloakTimer(void) {
    if (gkCloakTimer) { dispatch_source_cancel(gkCloakTimer); gkCloakTimer = nil; }
}
static inline void GKStartCloakTimer(UIKBKeyplaneView *plane) {
    if (gkCloakTimer) return;                 // 键盘存在期间只保留一个
    UIKBKeyplaneView *heldPlane = plane;   // timer 期间持有，键盘收起取消后释放
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    gkCloakTimer = t;
    // 首次立即执行，之后每 0.05s（20Hz，leeway 0.01s）：按键复位白底最长只闪 50ms
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 0),
                              (uint64_t)(0.05 * NSEC_PER_SEC), (uint64_t)(0.01 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(t, ^{
        if (!heldPlane.window) { GKStopCloakTimer(); return; }
        GKCloakPlane(heldPlane);
        [[GKVideoBG shared] syncPlaneFrame:heldPlane];   // 纯 layer 校正，零 I/O
    });
    dispatch_resume(t);
}

// 在 keyplane 上下文里按结构定位，避免误伤绘制字母的 split2
static inline void GKCloakPlane(UIKBKeyplaneView *plane) {
    NSUInteger visibleSplit = 0;
    for (UIView *v in plane.subviews) {
        if ([v isKindOfClass:GKSplitCls()]) {
            if (v.hidden) continue;
            if (++visibleSplit == 1) {          // 第 1 个可见的 = 白色键帽底块图层
                CALayer *l = v.layer;
                if (l.opacity > 0.001) l.opacity = 0.0;
            }
        } else if ([v isKindOfClass:GKKeyCls()]) {
            GKCloakKey(v);
        }
    }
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
    // 0.0.11 挂在 UIInputSetHostView.layer 导致视频帧不合成 -> 回归已验证的 plane.layer
    CALayer *pl = plane.layer;
    if (self.playerLayer.superlayer != pl) {
        [self.playerLayer removeFromSuperlayer];
        [pl insertSublayer:self.playerLayer atIndex:0];   // 键区面板最底层
    }
    plane.clipsToBounds = NO;                            // 允许视频层溢出到预测栏/底部
    self.playerLayer.frame = GKVideoRectForPlane(plane); // (0,-45,430,391) 覆盖整个键盘
    self.playerLayer.zPosition = -1000;
    plane.backgroundColor = [UIColor clearColor];
    self.attachedPlane = plane;
    if (self.player.rate == 0) [self.player play];
}

// 尺寸变化（旋转/横竖屏/预测栏增减）时同步；若 layer 被系统移走则重新挂
- (void)syncPlaneFrame:(UIKBKeyplaneView *)plane {
    if (!plane || !self.playerLayer) return;
    if (self.playerLayer.superlayer != plane.layer) { [self attachToPlane:plane]; return; }
    CGRect r = GKVideoRectForPlane(plane);
    if (!CGRectEqualToRect(self.playerLayer.frame, r)) self.playerLayer.frame = r;
}

- (void)setupOnPlane:(UIKBKeyplaneView *)plane {
    if (!plane) return;

    // 1) 已挂在当前面板：只校正 frame / 恢复播放，零开销
    if (self.playerLayer && self.playerLayer.superlayer == plane.layer) {
        CGRect r = GKVideoRectForPlane(plane);
        if (!CGRectEqualToRect(self.playerLayer.frame, r)) self.playerLayer.frame = r;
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
        [[GKVideoBG shared] setupOnPlane:self];
        GKCloakPlane(self);
        GKStartCloakTimer(self);       // UI 静止时也能持续保底
    } else {
        [[GKVideoBG shared] pause];   // 键盘收起即停止解码
        GKStopCloakTimer();
    }
}

// 布局完成兜底：bounds 从 0 变成真实尺寸后触发一次即可
- (void)layoutSubviews {
    %orig;
    [[GKVideoBG shared] setupOnPlane:self];
    GKCloakPlane(self);
}

// 系统重绘入口兜底：切 keyplane / shift / 按键重绘后系统可能重建层或复位 opacity
- (void)drawContentsOfRenderers:(id)renderers {
    %orig;
    GKCloakPlane(self);
}

// 按键按下(state==2)/抬起时系统会复位各键底块 opacity（空格/发送白块闪现的根因）。
// 这里只做 GKCloakPlane 的几次浮点比较，不读配置、不碰 AVPlayer，零卡顿。
- (void)setState:(int)state forKey:(id)key {
    %orig;
    GKCloakPlane(self);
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
// 每个键自身重绘时系统会把 L0/L1 复位成 1；在这两个入口立刻压回去
- (void)drawContentsOfRenderers:(id)renderers {
    %orig;
    GKCloakKey(self);
}
- (void)displayLayer:(CALayer *)layer {
    %orig;
    GKCloakKey(self);
}
%end

// 切 keyplane 时系统可能重建 split view 对象，这里在自身生命周期里立刻补压一次
%hook UIKBSplitImageView
- (void)didMoveToWindow {
    %orig;
    if (self.window && GKIsCapSplit(self)) self.layer.opacity = 0.0;
}
- (void)layoutSubviews {
    %orig;
    if (GKIsCapSplit(self)) self.layer.opacity = 0.0;
}
%end

%ctor {
    NSLog(@"%@ loaded (global keyboard background + plane-anchored full video + cloak v0.0.12, warmup)", kVideoLog);
    // 系统全局注入（Bundles: com.apple.UIKit）下，每个 UIKit 进程都会加载本 dylib。
    // 后台线程预热：解码视频并写入沙盒 tmp，避开键盘弹出动画时的主线程同步解码。
    // 主线程 hook 只做轻量早退 / layer 迁移；播放器仅创建一次并全程复用，键盘收起时暂停。
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [[GKVideoBG shared] selectVideoSource];
    });
}
