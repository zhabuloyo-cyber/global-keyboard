#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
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
@end

#pragma mark - 视频背景管理器

@interface GKVideoBG : NSObject
@property (nonatomic, strong) AVPlayer *player;
@property (nonatomic, strong) AVPlayerLayer *playerLayer;
@property (nonatomic, weak) UIKBKeyplaneView *attachedPlane;
@property (nonatomic, assign) BOOL loading;
@property (nonatomic, copy) NSString *videoPath;
@property (nonatomic, copy) NSString *currentVideoB64;   // 当前使用的视频源标识
+ (instancetype)shared;
- (void)setupOnPlane:(UIKBKeyplaneView *)plane;
- (void)refreshFromPrefs;   // 设置改动后调用：重选视频源
- (void)detach;             // 总开关关闭：移除视频层
@end

static void gkDarwinCallback(CFNotificationCenterRef center, void *observer,
                             CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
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
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(videoDidEnd:)
                                                     name:AVPlayerItemDidPlayToEndTimeNotification object:nil];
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
    NSLog(@"%@ write ok=%d err=%@", kVideoLog, ok, err);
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

// 总开关关闭：暂停并移除视频层
- (void)detach {
    [self.player pause];
    [self.playerLayer removeFromSuperlayer];
    self.playerLayer = nil;
    self.player = nil;
    NSLog(@"%@ DETACHED (disabled)", kVideoLog);
}

- (void)setupOnPlane:(UIKBKeyplaneView *)plane {
    if (!plane) return;
    // 总开关
    if (!GKPrefsReadEnabled()) {
        [self detach];
        return;
    }

    if (self.playerLayer && self.playerLayer.superlayer == plane.layer &&
        self.player && self.player.rate > 0) {
        return;  // 已挂在这个面板且在播
    }
    if (self.loading) return;
    if (plane.bounds.size.width < 100 || plane.bounds.size.height < 80) return;
    if (!self.videoPath || ![[NSFileManager defaultManager] fileExistsAtPath:self.videoPath]) {
        NSLog(@"%@ video missing, reselect", kVideoLog);
        [self selectVideoSource];
        return;
    }

    self.loading = YES;
    NSLog(@"%@ found plane %@, attaching video", kVideoLog, NSStringFromCGRect(plane.frame));

    NSURL *url = [NSURL fileURLWithPath:self.videoPath];
    AVPlayerItem *item = [AVPlayerItem playerItemWithURL:url];
    AVPlayer *player = [AVPlayer playerWithPlayerItem:item];
    player.volume = 0.0;
    player.allowsExternalPlayback = NO;

    AVPlayerLayer *layer = [AVPlayerLayer playerLayerWithPlayer:player];
    layer.frame = plane.bounds;
    layer.videoGravity = AVLayerVideoGravityResizeAspectFill;
    layer.masksToBounds = YES;
    layer.zPosition = -1000;

    [self.playerLayer removeFromSuperlayer];
    if (self.player) {
        [self.player pause];
        [[NSNotificationCenter defaultCenter] removeObserver:self name:AVPlayerItemDidPlayToEndTimeNotification object:nil];
    }

    plane.backgroundColor = [UIColor clearColor];
    [plane.layer insertSublayer:layer atIndex:0];

    self.player = player;
    self.playerLayer = layer;
    self.attachedPlane = plane;
    self.loading = NO;

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(videoDidEnd:)
                                                 name:AVPlayerItemDidPlayToEndTimeNotification
                                               object:item];
    [player play];
    NSLog(@"%@ VIDEO_ATTACHED plane=%@ layer=%@ playing=YES", kVideoLog,
          NSStringFromCGRect(plane.frame), NSStringFromCGRect(layer.frame));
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

// 键盘视图进入 window —— 最早能拿到有效 bounds 的时机，立即挂视频
- (void)didMoveToWindow {
    %orig;
    if (self.window) {
        [[GKVideoBG shared] setupOnPlane:self];
    }
}

// 布局完成兜底：bounds 从 0 变成真实尺寸后必定触发
- (void)layoutSubviews {
    %orig;
    [[GKVideoBG shared] setupOnPlane:self];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [[GKVideoBG shared] setupOnPlane:self];
    });
}

// 按键兜底（保留，实测 state==2 为按下）
- (void)setState:(int)state forKey:(id)key {
    %orig;
    if (state == 2) {
        [[GKVideoBG shared] setupOnPlane:self];
    }
}

%end

%ctor {
    NSLog(@"%@ loaded (global keyboard background, lazy init)", kVideoLog);
    // 系统全局注入（Bundles: com.apple.UIKit）下，每个 UIKit 进程都会加载本 dylib。
    // 若在此处 [GKVideoBG shared]，所有 App / SpringBoard 启动即解码 2MB base64
    // 视频并写入各自沙盒 tmp，造成无谓的启动开销与磁盘占用。
    // 改为首次真正出现键盘面板（setupOnPlane:）时才初始化并注册通知监听。
}
