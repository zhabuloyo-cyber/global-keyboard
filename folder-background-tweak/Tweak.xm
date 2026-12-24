//
//  FolderBackground - 自定义文件夹背景
//  作者: 怂皮花蛋
//
//  Hook 点（来自 iOS 16.2 SpringBoard 实测类表）：
//    SBFloatyFolderView              setBackgroundAlpha:   → 隐藏系统毛玻璃
//    SBFloatyFolderBackgroundClipView layoutSubviews       → 插入自定义背景层（自带圆角裁剪）
//
//  配置优先级：剪贴板 FBCFG_V1:{json} > 本地缓存 > /var/mobile/Library/Preferences plist > 默认
//  设置面板字段：Enabled / DimAlpha / Mode / ImagePath / ImageB64 / VideoPath / VideoB64
//  Mode=image|video|default 决定显示哪个素材（选中什么就是什么）；素材落盘不限制大小，
//  仅在落盘失败时用 base64 兜底，VideoB64 会解码到自身 Caches 再交给 AVPlayerLooper
//  改完配置发 Darwin 通知 com.songpihuadan.folderbg.changed 即可实时刷新，无需 respring
//

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#import <notify.h>

#define FBLog(fmt, ...) NSLog((@"[怂皮花蛋/FolderBG] " fmt), ##__VA_ARGS__)

static NSString * const kFBPrefix       = @"FBCFG_V1:";
static NSString * const kFBNotifyName   = @"com.songpihuadan.folderbg.changed";
static NSString * const kFBReadyNotify  = @"com.songpihuadan.folderbg.media.ready";
static NSString * const kFBPlistPath    = @"/var/mobile/Library/Preferences/com.songpihuadan.folderbg.plist";
static NSString * const kFBDefaultImage = @"/var/mobile/Library/FolderBackground/bg.png";
static NSString * const kFBDefaultSound = @"/var/mobile/Library/FolderBackground/open.wav";
static NSString * const kFBMediaCache   = @"/var/mobile/Library/FolderBackground/active-media.bin";

static NSInteger const kFBBGTag  = 0x46424731; // 'FBG1' 自定义背景容器
static NSInteger const kFBIVTag  = 0x46424732; // 'FBG2' 图片层
static NSInteger const kFBDimTag = 0x46424733; // 'FBG3' 暗化遮罩

@interface SBFloatyFolderView : UIView
- (void)setBackgroundAlpha:(CGFloat)alpha;
@end

@interface SBFloatyFolderBackgroundClipView : UIView
- (UIView *)backgroundView;
- (CGFloat)cornerRadius;
- (void)setCornerRadius:(CGFloat)radius;
@end

@interface SBFolderController : UIViewController
- (BOOL)isOpen;
- (void)setOpen:(BOOL)open;
- (void)folderControllerDidOpen:(id)arg;
- (void)folderControllerDidClose:(id)arg;
@end

// 文件夹展开状态（音效/视频播放只在展开时生效，收起立即静音）
static BOOL sFBFolderOpen = NO;

#pragma mark - 配置状态

@interface FBState : NSObject
@property (nonatomic) BOOL enabled;
@property (nonatomic) CGFloat dim;
@property (nonatomic, strong) NSString *imagePath;
@property (nonatomic, strong) NSString *videoPath;
@property (nonatomic, strong) NSString *mode; // image / video / default：选中什么就是什么
@property (nonatomic) BOOL soundEnabled;
@property (nonatomic, strong) NSString *soundPath;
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
- (void)stopVideo;
- (void)applyToView:(UIView *)host;
@end

static NSString * FBCachePath(void) {
    NSArray *p = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    NSString *dir = p.firstObject ?: NSTemporaryDirectory();
    return [dir stringByAppendingPathComponent:@"fb_folderbg_cfg.json"];
}

// 设置面板选的视频以 base64 走剪贴板，解码后落到 SpringBoard 自己的 Caches。
// 文件名带版本标识，避免新视频覆盖旧文件后 AVPlayer 仍持有旧内容。
static NSString * FBCacheVideoPath(NSString *token) {
    NSArray *p = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    NSString *dir = p.firstObject ?: NSTemporaryDirectory();
    return [dir stringByAppendingPathComponent:
            [NSString stringWithFormat:@"fb_folderbg_video_%@.mp4", token]];
}

// 空字符串/NSNull 是设置面板的“明确清除”，不能再回退到旧 plist 值。
static id FBConfigValue(NSDictionary *cfg, NSDictionary *file, NSString *key) {
    if (cfg && [cfg objectForKey:key] != nil) {
        id value = cfg[key];
        return [value isKindOfClass:[NSNull class]] ? nil : value;
    }
    return file[key];
}

static BOOL FBManagedMediaPath(NSString *path) {
    if (![path hasPrefix:@"/var/mobile/Library/FolderBackground/custom"]) return NO;
    NSString *name = path.lastPathComponent;
    return [name hasPrefix:@"custom-"] || [name isEqualToString:@"custom.jpg"] ||
           [name isEqualToString:@"custom.mp4"];
}

static void FBCleanupCachedVideos(NSString *keepPath) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = [FBCacheVideoPath(@".tmp") stringByDeletingLastPathComponent];
    for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil]) {
        BOOL versioned = [name hasPrefix:@"fb_folderbg_video_"] && [name hasSuffix:@".mp4"];
        BOOL legacy = [name isEqualToString:@"fb_folderbg_video.mp4"];
        if (!versioned && !legacy) continue;
        NSString *path = [dir stringByAppendingPathComponent:name];
        if (![path isEqualToString:keepPath]) [fm removeItemAtPath:path error:nil];
    }
}

@implementation FBState

+ (instancetype)shared {
    static FBState *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [FBState new];
        [s reload];
    });
    return s;
}

- (void)reload {
    NSDictionary *cfg = nil;

    // 1) 剪贴板通道（供设置面板使用；普通文字内容不会命中前缀）
    NSString *raw = [UIPasteboard generalPasteboard].string;
    if ([raw hasPrefix:kFBPrefix]) {
        NSData *d = [[raw substringFromIndex:kFBPrefix.length] dataUsingEncoding:NSUTF8StringEncoding];
        if (d) {
            NSDictionary *c = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
            if ([c isKindOfClass:[NSDictionary class]]) {
                cfg = c;
                [d writeToFile:FBCachePath() atomically:YES];
            }
        }
    }
    // 2) 本地缓存（防止用户复制别的文字后配置丢失）
    if (!cfg) {
        NSData *cached = [NSData dataWithContentsOfFile:FBCachePath()];
        if (cached) {
            NSDictionary *c = [NSJSONSerialization JSONObjectWithData:cached options:0 error:nil];
            if ([c isKindOfClass:[NSDictionary class]]) cfg = c;
        }
    }
    // 3) plist 文件（Filza 直接编辑）
    NSDictionary *file = [NSDictionary dictionaryWithContentsOfFile:kFBPlistPath] ?: @{};

    id v = nil;
    self.enabled   = (v = FBConfigValue(cfg, file, @"Enabled"))   ? [v boolValue]   : YES;
    self.dim       = (v = FBConfigValue(cfg, file, @"DimAlpha"))  ? [v floatValue]  : 0.25f;
    self.imagePath = (v = FBConfigValue(cfg, file, @"ImagePath")) ? [v description] : kFBDefaultImage;
    self.videoPath = (v = FBConfigValue(cfg, file, @"VideoPath")) ? [v description] : nil;

    // 显示模式：设置面板选什么就是什么；兼容旧的纯 base64 配置
    NSString *m = FBConfigValue(cfg, file, @"Mode");
    if (![m isKindOfClass:[NSString class]] || m.length == 0) m = nil;
    if (!m && [FBConfigValue(cfg, file, @"VideoB64") length] > 0) m = @"video";
    else if (!m && [FBConfigValue(cfg, file, @"ImageB64") length] > 0) m = @"image";
    self.mode = m ?: @"default";
    self.soundEnabled = (v = FBConfigValue(cfg, file, @"SoundEnabled")) ? [v boolValue] : NO;
    self.soundPath = (v = FBConfigValue(cfg, file, @"SoundPath")) ? [v description] : kFBDefaultSound;

    UIImage *b64img = nil;
    NSString *b64 = cfg[@"ImageB64"];
    if ([b64 isKindOfClass:[NSString class]] && b64.length > 100) {
        NSData *imgData = [[NSData alloc] initWithBase64EncodedString:b64
                                                              options:NSDataBase64DecodingIgnoreUnknownCharacters];
        if (imgData) b64img = [UIImage imageWithData:imgData];
    }
    self.clipboardImage = b64img;

    // 4) 视频 base64（设置面板通道）：按版本标识解码到独立缓存文件。
    static NSString *sFBLastVideoToken = nil;
    NSString *b64v = cfg[@"VideoB64"];
    if ([b64v isKindOfClass:[NSString class]] && b64v.length > 1000) {
        NSData *vd = [[NSData alloc] initWithBase64EncodedString:b64v
                                                         options:NSDataBase64DecodingIgnoreUnknownCharacters];
        if (vd) {
            NSString *token = cfg[@"VideoToken"];
            if (![token isKindOfClass:[NSString class]] || token.length == 0) {
                token = [NSString stringWithFormat:@"%lu_%lu",
                         (unsigned long)b64v.hash, (unsigned long)b64v.length];
            }
            NSString *vp = FBCacheVideoPath(token);
            if (![token isEqualToString:sFBLastVideoToken] ||
                ![[NSFileManager defaultManager] fileExistsAtPath:vp]) {
                [vd writeToFile:vp atomically:YES];
                sFBLastVideoToken = [token copy];
                FBLog(@"video decoded -> %@ (%lu bytes)", vp, (unsigned long)vd.length);
            }
            self.videoPath = vp;
        }
    } else {
        sFBLastVideoToken = nil;
    }

    // 设置面板保存的独立素材文件对 SpringBoard 沙盒可能不可见，
    // 统一改读 root 守护进程维护的固定缓存文件；token 仍用于识别本次选择。
    self.videoToken = cfg[@"VideoToken"] ?: self.videoPath ?: @"";
    if (FBManagedMediaPath(self.videoPath)) self.videoPath = kFBMediaCache;
    if (FBManagedMediaPath(self.imagePath)) self.imagePath = kFBMediaCache;

    // 视频背景被清除时彻底释放播放器，杜绝后台残留声音与旧画面。
    if (![self hasVideoBackground]) {
        [self stopVideo];
        FBCleanupCachedVideos(nil);
    } else {
        FBCleanupCachedVideos(self.videoPath);
    }

    FBLog(@"reload enabled=%d dim=%.2f mode=%@ image=%@ clipImage=%@ video=%@",
          self.enabled, self.dim, self.mode, self.imagePath, b64img ? @"yes" : @"no", self.videoPath);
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

- (void)applyToView:(UIView *)host {
    // 图片层
    UIImageView *iv = (UIImageView *)[host viewWithTag:kFBIVTag];
    if (!iv) {
        iv = [[UIImageView alloc] initWithFrame:host.bounds];
        iv.tag = kFBIVTag;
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
            AVPlayerItem *item = [AVPlayerItem playerItemWithURL:[NSURL fileURLWithPath:vp]];
            AVQueuePlayer *q = [AVQueuePlayer queuePlayerWithItems:@[item]];
            q.muted = !self.soundEnabled;   // 声音开关控制视频背景是否发声
            AVPlayerLooper *looper = [AVPlayerLooper playerLooperWithPlayer:q templateItem:item];
            AVPlayerLayer *pl = [AVPlayerLayer playerLayerWithPlayer:q];
            pl.videoGravity = AVLayerVideoGravityResizeAspectFill;
            self.player = q;
            self.looper = looper;
            self.playerLayer = pl;
            self.loadedVideoPath = vp;
            self.loadedVideoToken = self.videoToken;
            FBLog(@"video layer created: %@ token=%@", vp, self.videoToken);
        }
        if (self.playerLayer.superlayer != host.layer) {
            [host.layer insertSublayer:self.playerLayer atIndex:0];
        }
        self.playerLayer.frame = host.bounds;
        self.player.muted = !self.soundEnabled;
        if (sFBFolderOpen) [self.player play];
        else [self.player pause];           // 文件夹收起时静音且不播放
        iv.hidden = YES;
    } else {
        // 无视频（包括 Mode=image/default、视频已清除）时销毁全部播放器对象。
        [self stopVideo];
        iv.hidden = NO;
        UIImage *img = [self currentImage];
        if (img) {
            iv.image = img;
            iv.backgroundColor = [UIColor clearColor];
        } else {
            // 没有自定义图片时给一个可辨认的暗色底，方便确认插件已生效
            iv.image = nil;
            iv.backgroundColor = [UIColor colorWithRed:0.09 green:0.11 blue:0.20 alpha:1.0];
        }
    }

    // 暗化遮罩：保证图标文字可读
    UIView *dim = [host viewWithTag:kFBDimTag];
    if (!dim) {
        dim = [[UIView alloc] initWithFrame:host.bounds];
        dim.tag = kFBDimTag;
        dim.userInteractionEnabled = NO;
        dim.backgroundColor = [UIColor blackColor];
        dim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [host addSubview:dim];
    }
    dim.frame = host.bounds;
    dim.alpha = MIN(MAX(self.dim, 0.0f), 0.9f);
}

@end

#pragma mark - 文件夹音效

@interface FBSound : NSObject
@property (nonatomic, strong) AVAudioPlayer *audioPlayer;
@property (nonatomic, strong) NSString *loadedPath;
+ (instancetype)shared;
- (void)playOpen;
- (void)stop;
@end

@implementation FBSound

+ (instancetype)shared {
    static FBSound *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [FBSound new]; });
    return s;
}

// 打开文件夹时播放；开关关闭或文件不存在时静默
- (void)playOpen {
    FBState *st = [FBState shared];
    if (!st.soundEnabled) return;
    NSString *p = st.soundPath;
    if (!p.length || ![[NSFileManager defaultManager] fileExistsAtPath:p]) return;
    @try {
        // 保证 SpringBoard 里能出声（不依赖当前 audio session / 静音键状态）
        AVAudioSession *sess = [AVAudioSession sharedInstance];
        [sess setCategory:AVAudioSessionCategoryPlayback error:nil];
        [sess setActive:YES error:nil];
        if (!self.audioPlayer || ![p isEqualToString:self.loadedPath]) {
            self.audioPlayer = [[AVAudioPlayer alloc] initWithContentsOfURL:[NSURL fileURLWithPath:p] error:nil];
            [self.audioPlayer prepareToPlay];
            self.loadedPath = p;
        }
        self.audioPlayer.volume = 0.7f;
        self.audioPlayer.currentTime = 0;
        [self.audioPlayer play];
        FBLog(@"sound play %@", p);
    } @catch (NSException *e) {
        FBLog(@"sound play failed: %@", e);
    }
}

// 关闭文件夹立即静音
- (void)stop {
    @try {
        [self.audioPlayer stop];
        self.audioPlayer.currentTime = 0;
    } @catch (NSException *e) { }
}

@end

// 多个系统入口都会报告文件夹展开/收起，用状态去重避免重复播放
static void FBFolderOpened(BOOL open) {
    if (open == sFBFolderOpen) return;
    sFBFolderOpen = open;
    FBState *st = [FBState shared];
    if (open) {
        st.player.muted = !st.soundEnabled;
        if ([st hasVideoBackground]) [st.player play];  // 只在确有视频背景时播放
        FBLog(@"folder opened (sound=%d, video=%d)", st.soundEnabled, [st hasVideoBackground]);
    } else {
        [st.player pause];                              // 关闭文件夹立即静音
        st.player.muted = YES;
        FBLog(@"folder closed, muted");
    }
}

#pragma mark - 刷新已存在的视图

static void FBWalk(UIView *v) {
    static Class clipCls = Nil;
    if (!clipCls) clipCls = NSClassFromString(@"SBFloatyFolderBackgroundClipView");
    if (clipCls && [v isKindOfClass:clipCls]) [v setNeedsLayout];
    for (UIView *s in v.subviews) FBWalk(s);
}

static void FBRefreshVisible(void) {
    for (UIWindow *w in [UIApplication sharedApplication].windows) FBWalk(w);
}

#pragma mark - 圆角跟随（系统文件夹背景是 continuous corner）

// 私有类方法没在 SDK 头里声明，用 KVC 读 cornerRadius
static CGFloat FBKVCFloat(id obj, NSString *key) {
    if (!obj) return 0.0;
    @try {
        id v = [obj valueForKey:key];
        if ([v respondsToSelector:@selector(doubleValue)]) return [v doubleValue];
    } @catch (NSException *e) { }
    return 0.0;
}

// 按优先级取系统当前圆角，优先跟随 backgroundView 的真实 layer 圆角
static CGFloat FBResolveCornerRadius(UIView *clip, UIView *bg) {
    CGFloat r = bg ? bg.layer.cornerRadius : 0.0;      // SBFolderBackgroundView -_setContinuousCornerRadius:
    if (r <= 0.0) r = FBKVCFloat(bg, @"cornerRadius");
    if (r <= 0.0) r = FBKVCFloat(clip, @"cornerRadius");
    if (r <= 0.0) r = clip.layer.cornerRadius;
    if (r <= 0.0) {
        Class fv = NSClassFromString(@"SBFloatyFolderView");
        SEL sel = NSSelectorFromString(@"defaultCornerRadius");
        if (fv && [fv respondsToSelector:sel]) {
            CGFloat (*fn)(id, SEL) = (CGFloat (*)(id, SEL))objc_msgSend;
            @try { r = fn(fv, sel); } @catch (NSException *e) { }
        }
    }
    return r;
}

// 把系统圆角曲线一起复制过来；iOS 13+ 连续圆角与系统观感一致
static void FBApplyCorner(UIView *custom, UIView *clip, UIView *bg) {
    custom.layer.cornerRadius = FBResolveCornerRadius(clip, bg);
    if (@available(iOS 13.0, *)) {
        NSString *curve = nil;
        @try { curve = [bg.layer valueForKey:@"cornerCurve"]; } @catch (NSException *e) { }
        if (![curve isKindOfClass:[NSString class]]) curve = nil;
        if (!curve) {
            @try { curve = [clip.layer valueForKey:@"cornerCurve"]; } @catch (NSException *e) { }
        }
        if (![curve isKindOfClass:[NSString class]]) curve = nil;
        custom.layer.cornerCurve = curve ?: kCACornerCurveContinuous;
    }
    custom.layer.masksToBounds = YES;
    custom.clipsToBounds = YES;
}

#pragma mark - Hooks

%hook SBFloatyFolderView

// 系统毛玻璃 alpha 归零，让自定义背景露出来
- (void)setBackgroundAlpha:(CGFloat)alpha {
    if ([FBState shared].enabled) %orig(0.0);
    else %orig(alpha);
}

%end

%hook SBFolderController

// 打开文件夹有声音，关闭文件夹立即静音；声音开关关闭时全程不播放
- (void)setOpen:(BOOL)open {
    %orig(open);
    FBFolderOpened(open);
}

- (void)folderControllerDidOpen:(id)arg {
    %orig(arg);
    FBFolderOpened(YES);
}

- (void)folderControllerDidClose:(id)arg {
    %orig(arg);
    FBFolderOpened(NO);
}

%end

%hook SBFloatyFolderBackgroundClipView

- (void)layoutSubviews {
    %orig;

    FBState *st = [FBState shared];
    UIView *bg = [self backgroundView];
    UIView *custom = [self viewWithTag:kFBBGTag];

    if (!st.enabled) {
        custom.hidden = YES;
        bg.alpha = 1.0;
        return;
    }

    if (!custom) {
        custom = [[UIView alloc] initWithFrame:self.bounds];
        custom.tag = kFBBGTag;
        custom.userInteractionEnabled = NO;
        custom.clipsToBounds = YES;
        custom.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        if (bg && bg.superview == self) [self insertSubview:custom aboveSubview:bg];
        else [self addSubview:custom];
        FBLog(@"custom background attached");
    }

    custom.hidden = NO;
    custom.frame = self.bounds;
    bg.alpha = 0.0;

    // 每次布局都重新取系统圆角：文件夹展开/收起动画时圆角会变化
    FBApplyCorner(custom, self, bg);

    [st applyToView:custom];
}

// 系统设置圆角时立刻同步给自定义背景，不必等下一次 layoutSubviews
- (void)setCornerRadius:(CGFloat)radius {
    %orig(radius);
    UIView *custom = [self viewWithTag:kFBBGTag];
    if (custom) FBApplyCorner(custom, self, [self backgroundView]);
}

%end

%ctor {
    FBLog(@"loaded");
    [FBState shared];
    int token = 0, readyToken = 0;
    void (^reloadConfig)(int) = ^(int state) {
        FBLog(@"config changed");
        FBState *st = [FBState shared];
        [st reload];
        st.player.muted = !st.soundEnabled;  // 声音开关即时生效
        FBRefreshVisible();
    };
    notify_register_dispatch([kFBNotifyName UTF8String], &token, dispatch_get_main_queue(), reloadConfig);
    // 守护进程完成素材同步后强制重建播放器，避免固定缓存路径复用旧内容。
    notify_register_dispatch([kFBReadyNotify UTF8String], &readyToken, dispatch_get_main_queue(), ^(int state) {
        [[FBState shared] stopVideo];
        reloadConfig(state);
    });
}
