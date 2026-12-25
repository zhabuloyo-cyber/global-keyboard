//
//  IslandBackground - 灵动岛视频背景
//  作者: 怂皮花蛋
//
//  Hook 点（来自 iOS 16.2 SpringBoard 实测类表 downloads/ios_dynamic_island_classes.md）：
//    SBSystemApertureContainerView          岛容器（默认 125.33x36.67，展开 199.33x52.67）
//    SBSystemApertureViewController        岛主控制器（兜底注入）
//    _SBSystemApertureMagiciansCurtainView  挖孔黑色幕布（启用自定义背景时按需隐藏）
//
//  配置优先级：剪贴板 DICFG_V1:{json} > 本地缓存 > /var/mobile/Library/Preferences plist > 默认
//  设置面板字段：Enabled / DimAlpha / Mode / HideCurtain
//               / ImagePath / ImageName / ImageToken / VideoPath / VideoName / VideoToken
//  Mode=image|video|default 决定显示哪个素材（选中什么就是什么）；素材落盘不限制大小，
//  仅在落盘失败时用 base64 兜底，VideoB64 会解码到自身 Caches 再交给 AVPlayerLooper
//  改完配置发 Darwin 通知 com.songpihuadan.islandbg.changed 即可实时刷新，无需 respring
//

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#import <notify.h>

#define DILog(fmt, ...) NSLog((@"[怂皮花蛋/IslandBG] " fmt), ##__VA_ARGS__)

static NSString * const kDIPrefix       = @"DICFG_V1:";
static NSString * const kDINotifyName   = @"com.songpihuadan.islandbg.changed";
static NSString * const kDIPlistPath    = @"/var/mobile/Library/Preferences/com.songpihuadan.islandbg.plist";
static NSString * const kDIDefaultImage = @"/var/mobile/Library/IslandBackground/bg.png";

static NSInteger const kDIBGTag  = 0x44494231; // 'DIB1' 自定义背景容器
static NSInteger const kDIIVTag  = 0x44494232; // 'DIB2' 图片层
static NSInteger const kDIDimTag = 0x44494233; // 'DIB3' 暗化遮罩

// 私有类声明（Logos 用 objc_getClass 动态取，不需要头文件）
@interface SBSystemApertureContainerView : UIView @end
@interface SBSystemApertureViewController : UIViewController @end
@interface _SBSystemApertureMagiciansCurtainView : UIView @end

#pragma mark - 配置状态

@interface DIState : NSObject
@property (nonatomic) BOOL enabled;
@property (nonatomic) CGFloat dim;
@property (nonatomic) BOOL hideCurtain;
@property (nonatomic, strong) NSString *imagePath;
@property (nonatomic, strong) NSString *videoPath;
@property (nonatomic, strong) NSString *mode; // image / video / default：选中什么就是什么
@property (nonatomic, strong) UIImage *clipboardImage;
@property (nonatomic, strong) NSString *loadedVideoPath;
@property (nonatomic, strong) NSString *videoToken;
@property (nonatomic, strong) NSString *loadedVideoToken;
@property (nonatomic, strong) AVQueuePlayer *player;
@property (nonatomic, strong) AVPlayerLooper *looper;
@property (nonatomic, strong) AVPlayerLayer *playerLayer;
+ (instancetype)shared;
- (void)reload;
- (UIImage *)currentImage;
- (BOOL)hasVideoBackground;
- (BOOL)hasAnyBackground;
- (void)stopVideo;
- (AVPlayerItem *)di_mutedItemForVideoAtPath:(NSString *)path;
- (void)applyToView:(UIView *)host;
@end

static NSString * DICachePath(void) {
    NSArray *p = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    NSString *dir = p.firstObject ?: NSTemporaryDirectory();
    return [dir stringByAppendingPathComponent:@"di_islandbg_cfg.json"];
}

// 设置面板选的视频以 base64 走剪贴板，解码后落到 SpringBoard 自己的 Caches。
// 文件名带版本标识，避免新视频覆盖旧文件后 AVPlayer 仍持有旧内容。
static NSString * DICacheVideoPath(NSString *token) {
    NSArray *p = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    NSString *dir = p.firstObject ?: NSTemporaryDirectory();
    return [dir stringByAppendingPathComponent:
            [NSString stringWithFormat:@"di_islandbg_video_%@.mp4", token]];
}

// 空字符串/NSNull 是设置面板的“明确清除”，不能再回退到旧 plist 值。
static id DIConfigValue(NSDictionary *cfg, NSDictionary *file, NSString *key) {
    if (cfg && [cfg objectForKey:key] != nil) {
        id value = cfg[key];
        return [value isKindOfClass:[NSNull class]] ? nil : value;
    }
    return file[key];
}

static void DICleanupCachedVideos(NSString *keepPath) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = [DICacheVideoPath(@".tmp") stringByDeletingLastPathComponent];
    for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil]) {
        BOOL versioned = [name hasPrefix:@"di_islandbg_video_"] && [name hasSuffix:@".mp4"];
        BOOL legacy = [name isEqualToString:@"di_islandbg_video.mp4"];
        if (!versioned && !legacy) continue;
        NSString *path = [dir stringByAppendingPathComponent:name];
        if (![path isEqualToString:keepPath]) [fm removeItemAtPath:path error:nil];
    }
}

// 已注入的自定义背景视图（弱引用，岛容器销毁后自动消失）
static NSHashTable<UIView *> * DIBackgroundViews(void) {
    static NSHashTable *table = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ table = [NSHashTable weakObjectsHashTable]; });
    return table;
}

@implementation DIState

+ (instancetype)shared {
    static DIState *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [DIState new];
        [s reload];
    });
    return s;
}

- (void)reload {
    NSDictionary *cfg = nil;

    // 1) 剪贴板通道（供设置面板使用；普通文字内容不会命中前缀）
    NSString *raw = [UIPasteboard generalPasteboard].string;
    if ([raw hasPrefix:kDIPrefix]) {
        NSData *d = [[raw substringFromIndex:kDIPrefix.length] dataUsingEncoding:NSUTF8StringEncoding];
        if (d) {
            NSDictionary *c = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
            if ([c isKindOfClass:[NSDictionary class]]) {
                cfg = c;
                [d writeToFile:DICachePath() atomically:YES];
            }
        }
    }
    // 2) 本地缓存（防止用户复制别的文字后配置丢失）
    if (!cfg) {
        NSData *cached = [NSData dataWithContentsOfFile:DICachePath()];
        if (cached) {
            NSDictionary *c = [NSJSONSerialization JSONObjectWithData:cached options:0 error:nil];
            if ([c isKindOfClass:[NSDictionary class]]) cfg = c;
        }
    }
    // 3) plist 文件（Filza 直接编辑）
    NSDictionary *file = [NSDictionary dictionaryWithContentsOfFile:kDIPlistPath] ?: @{};

    id v = nil;
    self.enabled     = (v = DIConfigValue(cfg, file, @"Enabled"))     ? [v boolValue]   : YES;
    self.dim         = (v = DIConfigValue(cfg, file, @"DimAlpha"))    ? [v floatValue]  : 0.25f;
    self.hideCurtain = (v = DIConfigValue(cfg, file, @"HideCurtain")) ? [v boolValue]   : YES;
    self.imagePath   = (v = DIConfigValue(cfg, file, @"ImagePath"))   ? [v description] : kDIDefaultImage;
    if (![self.imagePath isKindOfClass:[NSString class]] || self.imagePath.length == 0)
        self.imagePath = kDIDefaultImage;
    self.videoPath   = (v = DIConfigValue(cfg, file, @"VideoPath"))     ? [v description] : nil;
    if (![self.videoPath isKindOfClass:[NSString class]] || self.videoPath.length == 0)
        self.videoPath = nil;

    // 显示模式：设置面板选什么就是什么；兼容旧的纯 base64 配置
    NSString *m = DIConfigValue(cfg, file, @"Mode");
    if (![m isKindOfClass:[NSString class]] || m.length == 0) m = nil;
    if (!m && [DIConfigValue(cfg, file, @"VideoB64") length] > 0) m = @"video";
    else if (!m && [DIConfigValue(cfg, file, @"ImageB64") length] > 0) m = @"image";
    self.mode = m ?: @"default";

    // 旧版相册选择器以 base64 传图；只有当前模式为 image 时才使用，避免旧缓存盖住新选择。
    UIImage *b64img = nil;
    NSString *b64 = cfg[@"ImageB64"];
    if ([self.mode isEqualToString:@"image"] && [b64 isKindOfClass:[NSString class]] && b64.length > 100) {
        NSData *imgData = [[NSData alloc] initWithBase64EncodedString:b64
                                                              options:NSDataBase64DecodingIgnoreUnknownCharacters];
        if (imgData) b64img = [UIImage imageWithData:imgData];
    }
    self.clipboardImage = b64img;

    // 4) 视频 base64（仅兼容旧配置）：素材目录直接使用 VideoPath，不经过这里。
    static NSString *sDILastVideoToken = nil;
    NSString *b64v = cfg[@"VideoB64"];
    if ([self.mode isEqualToString:@"video"] &&
        [b64v isKindOfClass:[NSString class]] && b64v.length > 1000) {
        NSData *vd = [[NSData alloc] initWithBase64EncodedString:b64v
                                                         options:NSDataBase64DecodingIgnoreUnknownCharacters];
        if (vd) {
            NSString *token = cfg[@"VideoToken"];
            if (![token isKindOfClass:[NSString class]] || token.length == 0) {
                token = [NSString stringWithFormat:@"%lu_%lu",
                         (unsigned long)b64v.hash, (unsigned long)b64v.length];
            }
            NSString *vp = DICacheVideoPath(token);
            if (![token isEqualToString:sDILastVideoToken] ||
                ![[NSFileManager defaultManager] fileExistsAtPath:vp]) {
                [vd writeToFile:vp atomically:YES];
                sDILastVideoToken = [token copy];
                DILog(@"video decoded -> %@ (%lu bytes)", vp, (unsigned long)vd.length);
            }
            self.videoPath = vp;
        }
    } else {
        sDILastVideoToken = nil;
    }

    // 设置面板直传素材数据，VideoToken 用于强制重建播放器。
    self.videoToken = cfg[@"VideoToken"] ?: self.videoPath ?: @"";

    // 视频背景被清除时彻底释放播放器，杜绝后台残留声音与旧画面。
    if (![self hasVideoBackground]) {
        [self stopVideo];
        DICleanupCachedVideos(nil);
    } else {
        DICleanupCachedVideos(self.videoPath);
    }

    DILog(@"reload enabled=%d dim=%.2f mode=%@ image=%@ clipImage=%@ video=%@ curtain=%d",
          self.enabled, self.dim, self.mode, self.imagePath, b64img ? @"yes" : @"no",
          self.videoPath, self.hideCurtain);
}

- (UIImage *)currentImage {
    if (self.clipboardImage) return self.clipboardImage;
    if (self.imagePath.length) return [UIImage imageWithContentsOfFile:self.imagePath];
    return nil;
}

- (BOOL)hasVideoBackground {
    if ([self.mode isEqualToString:@"image"]) return NO;
    if (!self.videoPath.length) return NO;
    return [[NSFileManager defaultManager] fileExistsAtPath:self.videoPath];
}

- (BOOL)hasAnyBackground {
    if ([self hasVideoBackground]) return YES;
    if (self.clipboardImage) return YES;
    return (self.imagePath.length > 0 &&
            [[NSFileManager defaultManager] fileExistsAtPath:self.imagePath]);
}

- (void)stopVideo {
    [self.player pause];
    self.player.muted = YES;
    [self.playerLayer removeFromSuperlayer];
    self.player = nil;
    self.looper = nil;
    self.playerLayer = nil;
    self.loadedVideoPath = nil;
    self.loadedVideoToken = nil;
}

// 永远生成「无音轨」playerItem。
// AVPlayer 只要 item 里带音轨，就会隐式激活宿主进程(SpringBoard)的 AVAudioSession
// 并向系统申请音频焦点；q.muted = YES 只是把输出音量置零，并不会释放这个会话，
// 于是其它 App 会收到 AVAudioSessionInterruptionNotification 被打断，
// 反过来 SpringBoard 会话被抢占时 AVPlayer 也会被系统暂停且不会自动恢复。
// 只拷贝视频轨到 AVMutableComposition，从源头让播放器完全不碰音频会话。
- (AVPlayerItem *)di_mutedItemForVideoAtPath:(NSString *)path {
    NSURL *url = [NSURL fileURLWithPath:path];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    // AVAsset 的 tracks 是异步加载的：首次同步读取常返回空数组。
    // 旧实现据此 fallback 到 [AVPlayerItem playerItemWithURL:]，把原始音轨
    // 带回 AVPlayer，隐式激活 SpringBoard 的 AVAudioSession 并打断其它 App。
    // 这里必须等加载完成；且任何失败路径都只返回「仅视频轨」的 composition。
    if ([asset statusOfValueForKey:@"tracks" error:nil] != AVKeyValueStatusLoaded) {
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [asset loadValuesAsynchronouslyForKeys:@[@"tracks", @"duration"]
                              completionHandler:^{ dispatch_semaphore_signal(sem); }];
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)));
    }
    NSArray *vts = [asset tracksWithMediaType:AVMediaTypeVideo];
    NSUInteger ac = [asset tracksWithMediaType:AVMediaTypeAudio].count;
    DILog(@"mutedItem tracks video=%lu audio=%lu", (unsigned long)vts.count, (unsigned long)ac);

    AVMutableComposition *comp = [AVMutableComposition composition];
    if (vts.count > 0) {
        AVAssetTrack *src = vts.firstObject;
        AVMutableCompositionTrack *vt = [comp addMutableTrackWithMediaType:AVMediaTypeVideo
                                                          preferredTrackID:kCMPersistentTrackID_Invalid];
        NSError *err = nil;
        [vt insertTimeRange:CMTimeRangeMake(kCMTimeZero, asset.duration)
                    ofTrack:src atTime:kCMTimeZero error:&err];
        if (!err) {
            vt.preferredTransform = src.preferredTransform;
            comp.naturalSize = src.naturalSize;
        } else {
            DILog(@"mutedItem insertTimeRange failed: %@", err);
        }
    } else {
        DILog(@"mutedItem no video track, skip playback");
    }
    // 不添加 AVMediaTypeAudio 轨道：item / looper 全程不含音轨。
    return [AVPlayerItem playerItemWithAsset:comp];
}

- (void)applyToView:(UIView *)host {
    // 图片层
    UIImageView *iv = (UIImageView *)[host viewWithTag:kDIIVTag];
    if (!iv) {
        iv = [[UIImageView alloc] initWithFrame:host.bounds];
        iv.tag = kDIIVTag;
        iv.contentMode = UIViewContentModeScaleAspectFill;
        iv.clipsToBounds = YES;
        iv.userInteractionEnabled = NO;
        iv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [host addSubview:iv];
    }
    iv.frame = host.bounds;

    NSString *vp = self.videoPath;
    BOOL videoOK = (vp.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:vp]);
    BOOL wantVideo;
    if ([self.mode isEqualToString:@"video"]) wantVideo = YES;
    else if ([self.mode isEqualToString:@"image"]) wantVideo = NO;
    else wantVideo = videoOK; // default 兼容 plist 手动配的 VideoPath

    if (wantVideo && videoOK) {
        if (!self.playerLayer || ![vp isEqualToString:self.loadedVideoPath] ||
            ![self.videoToken isEqualToString:self.loadedVideoToken]) {
            [self.playerLayer removeFromSuperlayer];
            [self.player pause];
            // 兜底：即使 AVFoundation 仍为视频播放隐式激活 SpringBoard 的音频会话，
            // 也让它使用可混音类别，系统便不会向其它 App 发中断。
            AVAudioSession *sess = [AVAudioSession sharedInstance];
            [sess setCategory:AVAudioSessionCategoryPlayback
                         mode:AVAudioSessionModeDefault
                      options:AVAudioSessionCategoryOptionMixWithOthers
                        error:nil];
            AVPlayerItem *item = [self di_mutedItemForVideoAtPath:vp];
            AVQueuePlayer *q = [AVQueuePlayer queuePlayerWithItems:@[item]];
            q.muted = YES;   // item 已无音轨，仅作防御
            q.allowsExternalPlayback = NO;
            AVPlayerLooper *looper = [AVPlayerLooper playerLooperWithPlayer:q templateItem:item];
            AVPlayerLayer *pl = [AVPlayerLayer playerLayerWithPlayer:q];
            pl.videoGravity = AVLayerVideoGravityResizeAspectFill;
            self.player = q;
            self.looper = looper;
            self.playerLayer = pl;
            self.loadedVideoPath = vp;
            self.loadedVideoToken = self.videoToken;
            DILog(@"video layer created: %@ token=%@ (no audio track, mixWithOthers)", vp, self.videoToken);
        }
        if (self.playerLayer.superlayer != host.layer) {
            [host.layer insertSublayer:self.playerLayer atIndex:0];
        }
        self.playerLayer.frame = host.bounds;
        self.player.muted = YES;
        [self.player play];                 // 灵动岛常驻，视频循环播放
        iv.hidden = YES;
    } else {
        // 无视频（包括 Mode=image/default、视频已清除）时销毁全部播放器对象。
        [self stopVideo];
        iv.hidden = NO;
        UIImage *img = [self currentImage];
        iv.image = img;
        iv.backgroundColor = [UIColor clearColor];
    }

    // 暗化遮罩：保证岛内文字/图标可读
    UIView *dim = [host viewWithTag:kDIDimTag];
    if (!dim) {
        dim = [[UIView alloc] initWithFrame:host.bounds];
        dim.tag = kDIDimTag;
        dim.userInteractionEnabled = NO;
        dim.backgroundColor = [UIColor blackColor];
        dim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [host addSubview:dim];
    }
    dim.frame = host.bounds;
    dim.alpha = MIN(MAX(self.dim, 0.0f), 0.9f);
}

@end

#pragma mark - 圆角跟随（灵动岛是 continuous 药丸圆角）

static CGFloat DIKVCFloat(id obj, NSString *key) {
    if (!obj) return 0.0;
    @try {
        id v = [obj valueForKey:key];
        if ([v respondsToSelector:@selector(doubleValue)]) return [v doubleValue];
    } @catch (NSException *e) { }
    return 0.0;
}

static CGFloat DIResolveCornerRadius(UIView *host) {
    CGFloat r = host.layer.cornerRadius;
    if (r <= 0.0) r = DIKVCFloat(host, @"cornerRadius");
    if (r <= 0.0) r = MIN(host.bounds.size.width, host.bounds.size.height) / 2.0;
    return r;
}

static void DIApplyCorner(UIView *custom, UIView *host) {
    custom.layer.cornerRadius = DIResolveCornerRadius(host);
    if (@available(iOS 13.0, *)) custom.layer.cornerCurve = kCACornerCurveContinuous;
    custom.layer.masksToBounds = YES;
    custom.clipsToBounds = YES;
}

#pragma mark - 注入到岛容器

static void DIAttachBackground(UIView *container) {
    if (!container) return;
    DIState *st = [DIState shared];
    UIView *custom = [container viewWithTag:kDIBGTag];
    if (!custom) {
        custom = [[UIView alloc] initWithFrame:container.bounds];
        custom.tag = kDIBGTag;
        custom.userInteractionEnabled = NO;
        custom.backgroundColor = [UIColor clearColor];
        custom.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        // 放最底层，不遮挡岛内的正在播放/充电/专注等内容
        [container insertSubview:custom atIndex:0];
        [DIBackgroundViews() addObject:custom];
        DILog(@"background attached to %@ frame=%@", [container class],
              NSStringFromCGRect(container.frame));
    }
    if (!st.enabled || ![st hasAnyBackground]) {
        custom.hidden = YES;
        return;
    }
    custom.hidden = NO;
    custom.frame = container.bounds;
    DIApplyCorner(custom, container);
    [st applyToView:custom];
}

static void DIFindContainer(UIView *root) {
    static Class containerCls = Nil;
    if (!containerCls) containerCls = NSClassFromString(@"SBSystemApertureContainerView");
    if (!root) return;
    if (containerCls && [root isKindOfClass:containerCls]) {
        DIAttachBackground(root);
        return;
    }
    for (UIView *sub in root.subviews) DIFindContainer(sub);
}

static void DIRefreshVisible(void) {
    DIState *st = [DIState shared];
    for (UIView *v in [DIBackgroundViews() copy]) {
        if (!v.superview) continue;
        v.frame = v.superview.bounds;
        DIApplyCorner(v, v.superview);
        if (st.enabled && [st hasAnyBackground]) {
            v.hidden = NO;
            [st applyToView:v];
        } else {
            v.hidden = YES;
            [st stopVideo];
        }
        [v.superview setNeedsLayout];
    }
}

// 播放保活：无音轨 composition 已让播放器不碰音频会话，但锁屏/息屏、内存压力、
// 其它进程抢占解码资源仍可能把 AVPlayer 挂起（rate 归零且不会自动恢复），
// 表现为「灵动岛视频播放一会儿就暂停」。定时检查并恢复，坏掉的 item 则重建。
static NSTimeInterval sDILastRebuild = 0;

static void DIKeepAliveTick(void) {
    DIState *st = [DIState shared];
    AVQueuePlayer *p = st.player;
    if (!st.enabled || !p || !st.playerLayer) return;
    if (![st hasVideoBackground]) return;
    if (p.error || p.status == AVPlayerStatusFailed ||
        p.currentItem.status == AVPlayerItemStatusFailed) {
        NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
        if (now - sDILastRebuild > 5.0) {
            sDILastRebuild = now;
            st.loadedVideoPath = nil;  // 触发 applyToView 重建播放器
            DIRefreshVisible();
            DILog(@"video player rebuilt by keepAlive");
        }
        return;
    }
    if (p.rate < 0.01) {
        [p play];
        DILog(@"video resumed by keepAlive");
    }
}

#pragma mark - Hooks

%hook SBSystemApertureContainerView

- (instancetype)initWithFrame:(CGRect)frame {
    self = %orig;
    if (self) DIAttachBackground(self);
    return self;
}

- (void)layoutSubviews {
    %orig;
    DIAttachBackground(self);
}

- (void)didMoveToWindow {
    %orig;
    if (self.window) DIAttachBackground(self);
}

%end

%hook SBSystemApertureViewController

- (void)viewDidLoad {
    %orig;
    // 岛窗口不在 UIApplication.windows 里，从 VC 的 view 树兜底扫描一次
    dispatch_async(dispatch_get_main_queue(), ^{
        DIFindContainer(self.view);
    });
}

- (void)viewDidLayoutSubviews {
    %orig;
    DIFindContainer(self.view);
}

%end

%hook _SBSystemApertureMagiciansCurtainView

// 挖孔黑色幕布：有自定义背景时隐藏，避免视频边缘露出一圈纯黑
- (void)layoutSubviews {
    %orig;
    DIState *st = [DIState shared];
    BOOL hide = (st.enabled && st.hideCurtain && [st hasAnyBackground]);
    if (self.hidden != hide) self.hidden = hide;
}

%end

%ctor {
    DILog(@"loaded");
    [DIState shared];
    int token = 0;
    notify_register_dispatch([kDINotifyName UTF8String], &token, dispatch_get_main_queue(), ^(int state) {
        DILog(@"config changed");
        DIState *st = [DIState shared];
        [st reload];
        DIRefreshVisible();
        DIKeepAliveTick();
    });

    // 播放保活：定时检查 + 前后台/卡顿/音频中断结束通知兜底
    NSTimer *ka = [NSTimer timerWithTimeInterval:1.5 repeats:YES block:^(NSTimer *t) {
        DIKeepAliveTick();
    }];
    [[NSRunLoop mainRunLoop] addTimer:ka forMode:NSRunLoopCommonModes];
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    for (NSString *name in @[UIApplicationDidBecomeActiveNotification,
                             UIApplicationWillEnterForegroundNotification,
                             AVPlayerItemPlaybackStalledNotification]) {
        [nc addObserverForName:name object:nil queue:[NSOperationQueue mainQueue]
                   usingBlock:^(NSNotification *n) { DIKeepAliveTick(); }];
    }
    [nc addObserverForName:AVAudioSessionInterruptionNotification object:nil
                      queue:[NSOperationQueue mainQueue]
                 usingBlock:^(NSNotification *n) {
        NSNumber *type = n.userInfo[AVAudioSessionInterruptionTypeKey];
        if (type.integerValue == AVAudioSessionInterruptionTypeEnded) DIKeepAliveTick();
    }];
}
