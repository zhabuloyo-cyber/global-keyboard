#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <Photos/Photos.h>

/*
 * KeyboardVideoBG - 键盘视频背景 - 怂皮花蛋
 * ============================================================
 * 从手机相册读取视频，在键盘面板(UIKBKeyplaneView)底层循环播放。
 * 环境：iOS 16.2 / Dopamine rootless / ElleKit / 微信 com.tencent.xin
 *
 * 关键：iOS 16 键盘面板不在 App 的 windows/connectedScenes 里，
 *   从窗口遍历【永远找不到】。真正入口是 hook 面板自身方法，
 *   用 self 即为面板（与 KeyboardAnimation.xm 同一验证结论）。
 *
 * 视频选择：取相册里最新的视频；
 *   可在 /var/jb/Library/Preferences/com.songpihuadan.globalkb.plist
 *   里设 VideoIndex (NSNumber) 指定第几个（0=最新）。
 */

static NSString *const kVideoLog = @"[GKVideoBG]";

@interface UIKBKeyplaneView : UIView
- (void)setState:(int)state forKey:(id)key;
@end

#pragma mark - 视频背景管理器

@interface GKVideoBG : NSObject
@property (nonatomic, strong) AVPlayer *player;
@property (nonatomic, strong) AVPlayerLayer *playerLayer;
@property (nonatomic, weak) UIKBKeyplaneView *attachedPlane;
@property (nonatomic, assign) BOOL loading;
+ (instancetype)shared;
- (void)setupOnPlane:(UIKBKeyplaneView *)plane;
- (void)teardownFromPlane:(UIKBKeyplaneView *)plane;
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
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(videoDidEnd:)
                                                     name:AVPlayerItemDidPlayToEndTimeNotification object:nil];
    }
    return self;
}

- (NSInteger)preferredVideoIndex {
    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:
        @"/var/jb/Library/Preferences/com.songpihuadan.globalkb.plist"];
    id v = prefs[@"VideoIndex"];
    return v ? [v integerValue] : 0;
}

- (void)setupOnPlane:(UIKBKeyplaneView *)plane {
    if (!plane) return;

    // 已挂在这个面板上且 layer 还在，直接返回
    if (self.playerLayer && self.playerLayer.superlayer == plane.layer) {
        return;
    }
    if (self.loading) return;

    // 面板尺寸还没定型则跳过（等下次 setState 或 layout）
    if (plane.bounds.size.width < 100 || plane.bounds.size.height < 80) return;

    self.loading = YES;
    NSLog(@"%@ found plane %@, loading video...", kVideoLog, NSStringFromCGRect(plane.frame));

    PHAuthorizationStatus auth = [PHPhotoLibrary authorizationStatus];
    NSLog(@"%@ photo auth=%ld", kVideoLog, (long)auth);
    BOOL authorized = (auth == PHAuthorizationStatusAuthorized);
    if (@available(iOS 14.0, *)) {
        if (auth == PHAuthorizationStatusLimited) authorized = YES;
    }
    if (!authorized) {
        NSLog(@"%@ photo library not authorized, skip", kVideoLog);
        self.loading = NO;
        return;
    }

    PHFetchOptions *opts = [[PHFetchOptions alloc] init];
    opts.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:NO]];
    PHFetchResult<PHAsset *> *result = [PHAsset fetchAssetsWithMediaType:PHAssetMediaTypeVideo options:opts];
    NSLog(@"%@ video count=%lu", kVideoLog, (unsigned long)result.count);
    if (result.count == 0) {
        self.loading = NO;
        return;
    }

    NSInteger idx = [self preferredVideoIndex];
    if (idx < 0 || idx >= result.count) idx = 0;
    PHAsset *asset = [result objectAtIndex:idx];
    NSLog(@"%@ using asset idx=%ld duration=%.1f", kVideoLog, (long)idx, asset.duration);

    PHVideoRequestOptions *ro = [[PHVideoRequestOptions alloc] init];
    ro.deliveryMode = PHVideoRequestOptionsDeliveryModeFastFormat;
    __weak typeof(self) weakSelf = self;
    [[PHImageManager defaultManager] requestPlayerItemForVideo:asset options:ro resultHandler:^(AVPlayerItem *item, NSDictionary *info) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            self.loading = NO;
            if (!item) { NSLog(@"%@ requestPlayerItem failed %@", kVideoLog, info); return; }

            // 清掉旧的
            [self.playerLayer removeFromSuperlayer];
            if (self.player) {
                [self.player pause];
                [[NSNotificationCenter defaultCenter] removeObserver:self name:AVPlayerItemDidPlayToEndTimeNotification object:nil];
            }

            AVPlayer *player = [AVPlayer playerWithPlayerItem:item];
            player.volume = 0.0;  // 静音
            player.allowsExternalPlayback = NO;

            AVPlayerLayer *layer = [AVPlayerLayer playerLayerWithPlayer:player];
            layer.frame = plane.bounds;
            layer.videoGravity = AVLayerVideoGravityResizeAspectFill;
            layer.masksToBounds = YES;
            layer.zPosition = -1000;   // 压到所有按键之下

            // 插到键盘面板最底层（按键在视频之上）
            plane.backgroundColor = [UIColor clearColor];
            [plane.layer insertSublayer:layer atIndex:0];

            self.player = player;
            self.playerLayer = layer;
            self.attachedPlane = plane;

            [[NSNotificationCenter defaultCenter] addObserver:self
                                                     selector:@selector(videoDidEnd:)
                                                         name:AVPlayerItemDidPlayToEndTimeNotification
                                                       object:item];

            [player play];
            NSLog(@"%@ VIDEO_ATTACHED plane=%@ layer=%@ playing=YES", kVideoLog,
                  NSStringFromCGRect(plane.frame), NSStringFromCGRect(layer.frame));
        });
    }];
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

- (void)teardownFromPlane:(UIKBKeyplaneView *)plane {
    // 只在面板消失时清理，避免误删正在播放的
    if (self.attachedPlane && self.attachedPlane != plane) return;
    if (self.playerLayer) {
        [self.playerLayer removeFromSuperlayer];
        self.playerLayer = nil;
    }
    if (self.player) {
        [self.player pause];
        self.player = nil;
    }
    self.attachedPlane = nil;
    NSLog(@"%@ torn down", kVideoLog);
}

@end

#pragma mark - Hook 键盘面板（self 即面板，实测唯一可行入口）

%hook UIKBKeyplaneView

- (void)setState:(int)state forKey:(id)key {
    %orig;
    // state=2 是按键按下（实测 793 次），此时面板已完全成型
    if (state == 2) {
        [[GKVideoBG shared] setupOnPlane:self];
    }
}

- (void)layoutSubviews {
    %orig;
    // 布局完成后再试一次（尺寸此时定型），内部去重
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [[GKVideoBG shared] setupOnPlane:self];
    });
}

%end

%ctor {
    NSLog(@"%@ loaded (album video as keyboard background, entry=UIKBKeyplaneView self)", kVideoLog);
}
