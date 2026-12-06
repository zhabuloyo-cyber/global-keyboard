#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import "GKVideoData.h"

/*
 * KeyboardVideoBG - 全局键盘视频背景 - 怂皮花蛋
 * ============================================================
 * 从内嵌 base64 解码视频到 App 沙盒 tmp，在键盘面板底层循环播放。
 * 环境：iOS 16.2 / Dopamine rootless / ElleKit / 全局所有 UIKit App
 *
 * 关键结论（实机验证）：
 *   1. 键盘面板 UIKBKeyplaneView 不在 App 的 windows/connectedScenes 里，
 *      从窗口遍历永远找不到 —— 必须用 hook 的 self（面板自身）。
 *   2. 微信沙盒看不到 /var/jb 下的文件 —— 视频必须内嵌进 dylib。
 *   3. state==2 表示按键按下（实测 793 次）。
 */

static NSString *const kVideoLog = @"[GKGlobalVideo]";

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
+ (instancetype)shared;
- (void)setupOnPlane:(UIKBKeyplaneView *)plane;
@end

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
        [self prepareVideoFile];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(videoDidEnd:)
                                                     name:AVPlayerItemDidPlayToEndTimeNotification object:nil];
    }
    return self;
}

// 把内嵌 base64 解码到 App 沙盒 tmp（每个 App 各自一份，互不干扰）
- (void)prepareVideoFile {
    NSString *tmp = NSTemporaryDirectory();
    NSString *path = [tmp stringByAppendingPathComponent:@"gk_background_video.mp4"];
    self.videoPath = path;

    NSFileManager *fm = [NSFileManager defaultManager];
    NSData *existing = [fm contentsAtPath:path];
    if (existing && existing.length > 1000000) {
        NSLog(@"%@ video already decoded at %@ (%lu bytes)", kVideoLog, path, (unsigned long)existing.length);
        return;
    }

    NSData *decoded = [[NSData alloc] initWithBase64EncodedString:kGKVideoB64
                                                          options:NSDataBase64DecodingIgnoreUnknownCharacters];
    NSLog(@"%@ decoded video %lu bytes", kVideoLog, (unsigned long)decoded.length);
    if (!decoded || decoded.length < 100000) { NSLog(@"%@ decode FAILED", kVideoLog); return; }

    [fm removeItemAtPath:path error:nil];
    NSError *err = nil;
    BOOL ok = [decoded writeToFile:path options:NSDataWritingAtomic error:&err];
    NSLog(@"%@ write to tmp ok=%d err=%@", kVideoLog, ok, err);
}

- (void)setupOnPlane:(UIKBKeyplaneView *)plane {
    if (!plane) return;

    if (self.playerLayer && self.playerLayer.superlayer == plane.layer &&
        self.player && self.player.rate > 0) {
        return;  // 已挂在这个面板且在播
    }
    if (self.loading) return;
    if (plane.bounds.size.width < 100 || plane.bounds.size.height < 80) return;
    if (!self.videoPath || ![[NSFileManager defaultManager] fileExistsAtPath:self.videoPath]) {
        NSLog(@"%@ video file missing, retry decode", kVideoLog);
        [self prepareVideoFile];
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

    // 清掉旧的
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
    [self.player seekToTime:kCMTimeZero toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero
          completionHandler:^(BOOL finished) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.player play];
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
    NSLog(@"%@ loaded (embedded video, global keyboard background)", kVideoLog);
}
