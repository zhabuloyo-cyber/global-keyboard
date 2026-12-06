#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <Photos/Photos.h>

/*
 * KeyboardVideoBG - 键盘视频背景 - 怂皮花蛋
 * ============================================================
 * 从手机相册读取视频，在键盘面板(UIKBKeyplaneView)底层循环播放。
 * 环境：iOS 16.2 / Dopamine rootless / ElleKit / 微信 com.tencent.xin
 *
 * 视频选择：默认取相册里最新的视频；
 *   可在 /var/jb/Library/Preferences/com.songpihuadan.globalkb.plist
 *   里设 VideoIndex (NSNumber) 指定第几个视频（0=最新）。
 */

static NSString *const kVideoLog = @"[GKVideoBG]";

#pragma mark - 工具：递归找键盘面板

static UIView *GKFindKeyplane(UIView *v) {
    if (!v) return nil;
    if ([v isKindOfClass:NSClassFromString(@"UIKBKeyplaneView")]) return v;
    for (UIView *sub in v.subviews) {
        UIView *f = GKFindKeyplane(sub);
        if (f) return f;
    }
    return nil;
}

static UIWindow *GKKeyWindow(void) {
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]] &&
                scene.activationState == UISceneActivationStateForegroundActive) {
                for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                    if (w.isKeyWindow) return w;
                }
            }
        }
        return nil;
    } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        return [UIApplication sharedApplication].keyWindow;
#pragma clang diagnostic pop
    }
}

#pragma mark - 视频背景管理器

@interface GKVideoBG : NSObject
@property (nonatomic, strong) AVPlayer *player;
@property (nonatomic, strong) AVPlayerLayer *playerLayer;
@property (nonatomic, weak) UIView *attachedPlane;
@property (nonatomic, assign) BOOL loading;
+ (instancetype)shared;
- (void)setupOnKeyboard;
- (void)teardown;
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
                                                 selector:@selector(keyboardWillShow:)
                                                     name:UIKeyboardWillShowNotification object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(keyboardDidShow:)
                                                     name:UIKeyboardDidShowNotification object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(keyboardWillHide:)
                                                     name:UIKeyboardWillHideNotification object:nil];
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

- (void)keyboardWillShow:(NSNotification *)n {
    // 延迟到键盘视图层级建好
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self setupOnKeyboard];
    });
}

- (void)keyboardDidShow:(NSNotification *)n {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self setupOnKeyboard];
    });
}

- (void)keyboardWillHide:(NSNotification *)n {
    [self teardown];
}

- (void)setupOnKeyboard {
    UIWindow *win = GKKeyWindow();
    if (!win) { NSLog(@"%@ no key window", kVideoLog); return; }
    UIView *plane = GKFindKeyplane(win);
    if (!plane) { NSLog(@"%@ no keyplane yet", kVideoLog); return; }

    // 已挂在这个面板上且 layer 还在，直接返回
    if (self.playerLayer && self.playerLayer.superlayer == plane.layer) {
        NSLog(@"%@ already attached to plane %@", kVideoLog, NSStringFromCGRect(plane.frame));
        return;
    }
    if (self.loading) return;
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

            // 插到键盘面板最底层（按键在视频之上）
            plane.backgroundColor = [UIColor clearColor];
            [plane.layer insertSublayer:layer atIndex:0];

            self.player = player;
            self.playerLayer = layer;
            self.attachedPlane = plane;

            // 循环通知
            [[NSNotificationCenter defaultCenter] addObserver:self
                                                     selector:@selector(videoDidEnd:)
                                                         name:AVPlayerItemDidPlayToEndTimeNotification
                                                       object:item];

            [player play];
            NSLog(@"%@ VIDEO_ATTACHED plane=%@ layer=%@", kVideoLog,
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

- (void)teardown {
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

#pragma mark - Hook 键盘面板（兜底触发）

@interface UIKBKeyplaneView : UIView
@end

%hook UIKBKeyplaneView

- (void)layoutSubviews {
    %orig;
    // 面板布局完成时尝试挂载视频（setupOnKeyboard 内部有去重）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [[GKVideoBG shared] setupOnKeyboard];
    });
}

%end

%ctor {
    NSLog(@"%@ loaded (album video as keyboard background)", kVideoLog);
    // 启动后预加载一次（若键盘已显示）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [[GKVideoBG shared] setupOnKeyboard];
    });
}
