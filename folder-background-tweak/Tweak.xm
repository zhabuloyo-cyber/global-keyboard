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
static NSString * const kFBPlistPath    = @"/var/mobile/Library/Preferences/com.songpihuadan.folderbg.plist";
static NSString * const kFBDefaultImage = @"/var/mobile/Library/FolderBackground/bg.png";
static NSString * const kFBDefaultSound = @"/var/mobile/Library/FolderBackground/open.wav";

static NSInteger const kFBBGTag  = 0x46424731; // 'FBG1' 自定义背景容器
static NSInteger const kFBIVTag  = 0x46424732; // 'FBG2' 图片层
static NSInteger const kFBDimTag = 0x46424733; // 'FBG3' 暗化遮罩

// ===== 0.2.5 防无限注销（respring 循环）=====
// 设备实测：素材目录里存在 289MB 的 MP4，旧的 applyToView: 会在 SpringBoard 主线程
// 同步创建 AVPlayerItem + AVPlayerLooper，主线程被解码 IO 卡死 >60s 后被 WATCHDOG 杀掉；
// 重启后配置仍然指向同一个大视频，于是再次卡死 —— 形成"无限注销"。
// 修复：视频大小硬上限 + 仅文件夹展开时创建播放器 + 启动熔断（安全模式）+ 主线程零同步 IPC。
static unsigned long long const kFBMaxVideoBytes   = 60ULL * 1024 * 1024; // 60MB
static NSUInteger          const kFBMaxPasteboard   = 256 * 1024;         // 配置 JSON 上限
static BOOL sFBSafeMode = NO;      // 连续注销检测命中后进入：禁用视频、跳过剪贴板
static BOOL sFBRefreshPending = NO;
static BOOL sFBReady = NO;         // SpringBoard 启动稳定后才允许插件做配置 IO

static NSString * FBCachesDir(void) {
    NSArray *p = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    return p.firstObject ?: NSTemporaryDirectory();
}

// 启动熔断：记录最近 90s 内的启动时间戳，>=3 次说明正在注销循环；
// 正常运行 35s 后清空计数，避免用户手动 respring 被误判。
static NSString * FBBootGuardPath(void) {
    return [FBCachesDir() stringByAppendingPathComponent:@"fb_folderbg_boot.txt"];
}
static void FBBootGuardCheck(void) {
    @try {
        NSString *p = FBBootGuardPath();
        NSData *d = [NSData dataWithContentsOfFile:p];
        NSString *s = d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : @"";
        NSMutableArray *keep = [NSMutableArray array];
        NSTimeInterval now = [NSDate date].timeIntervalSince1970;
        for (NSString *line in [s componentsSeparatedByString:@"\n"]) {
            NSTimeInterval t = [line doubleValue];
            if (t > 0 && now - t < 90.0) [keep addObject:@(t)];
        }
        [keep addObject:@(now)];
        sFBSafeMode = (keep.count >= 3);
        [[[keep valueForKey:@"description"] componentsJoinedByString:@"\n"]
            writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:nil];
        if (sFBSafeMode) FBLog(@"BOOT GUARD: respring loop detected -> SAFE MODE (video disabled)");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(35.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (!sFBSafeMode) [@"" writeToFile:FBBootGuardPath() atomically:YES
                                      encoding:NSUTF8StringEncoding error:nil];
        });
    } @catch (NSException *e) { FBLog(@"boot guard failed: %@", e); }
}

// 超过上限的视频一律拒绝，绝不交给 AVFoundation（这是无限注销的根因）
static BOOL FBAcceptVideoPath(NSString *vp) {
    if (!vp.length) return NO;
    @try {
        NSDictionary *at = [[NSFileManager defaultManager] attributesOfItemAtPath:vp error:nil];
        unsigned long long sz = [at[NSFileSize] unsignedLongLongValue];
        if (sz > kFBMaxVideoBytes) { FBLog(@"video rejected (%.1f MB > 60 MB): %@", sz/1048576.0, vp); return NO; }
        return sz > 0;
    } @catch (NSException *e) { return NO; }
}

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
static void FBRefreshVisible(void);   // 前置声明，供 FBFolderOpened 使用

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

    // 1) 剪贴板通道：只在非安全模式且长度合理时读取。
    //    巨型 base64 曾在 SpringBoard 启动时把内存打爆（Jetsam -> 无限注销）。
    if (!sFBSafeMode) {
        NSString *raw = [UIPasteboard generalPasteboard].string;
        if (raw.length <= kFBMaxPasteboard && [raw hasPrefix:kFBPrefix]) {
            NSData *d = [[raw substringFromIndex:kFBPrefix.length] dataUsingEncoding:NSUTF8StringEncoding];
            if (d) {
                NSDictionary *c = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
                if ([c isKindOfClass:[NSDictionary class]]) {
                    cfg = c;
                    [d writeToFile:FBCachePath() atomically:YES];
                }
            }
        }
    }
    // 2) 本地缓存（防止用户复制别的文字后配置丢失）；同样限长，避免残留的大 JSON 反复被解析
    if (!cfg) {
        NSData *cached = [NSData dataWithContentsOfFile:FBCachePath()];
        if (cached && cached.length <= kFBMaxPasteboard) {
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
    if (![self.imagePath isKindOfClass:[NSString class]] || self.imagePath.length == 0)
        self.imagePath = kFBDefaultImage;
    self.videoPath = (v = FBConfigValue(cfg, file, @"VideoPath")) ? [v description] : nil;
    if (![self.videoPath isKindOfClass:[NSString class]] || self.videoPath.length == 0)
        self.videoPath = nil;

    // 显示模式：设置面板选什么就是什么；兼容旧的纯 base64 配置
    NSString *m = FBConfigValue(cfg, file, @"Mode");
    if (![m isKindOfClass:[NSString class]] || m.length == 0) m = nil;
    if (!m && [FBConfigValue(cfg, file, @"VideoB64") length] > 0) m = @"video";
    else if (!m && [FBConfigValue(cfg, file, @"ImageB64") length] > 0) m = @"image";
    self.mode = m ?: @"default";
    self.soundEnabled = (v = FBConfigValue(cfg, file, @"SoundEnabled")) ? [v boolValue] : NO;
    self.soundPath = (v = FBConfigValue(cfg, file, @"SoundPath")) ? [v description] : kFBDefaultSound;

    // 旧版相册选择器以 base64 传图；只有当前模式为 image 时才使用，避免旧缓存盖住新选择。
    UIImage *b64img = nil;
    NSString *b64 = cfg[@"ImageB64"];
    if ([self.mode isEqualToString:@"image"] && [b64 isKindOfClass:[NSString class]] && b64.length > 100) {
        NSData *imgData = [[NSData alloc] initWithBase64EncodedString:b64
                                                              options:NSDataBase64DecodingIgnoreUnknownCharacters];
        if (imgData) b64img = [UIImage imageWithData:imgData];
    }
    self.clipboardImage = b64img;

    // 4) 视频 base64（仅兼容旧配置）：文件夹素材直接使用 VideoPath，不经过这里。
    static NSString *sFBLastVideoToken = nil;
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

    // 设置面板直传素材数据，VideoToken 用于强制重建播放器。
    self.videoToken = cfg[@"VideoToken"] ?: self.videoPath ?: @"";

    // 视频背景被清除（或被大小上限拒绝）时彻底释放播放器，杜绝后台残留声音与旧画面。
    if (sFBSafeMode || ![self hasVideoBackground]) {
        [self stopVideo];
        FBCleanupCachedVideos(nil);
    } else {
        FBCleanupCachedVideos(self.videoPath);
    }

    FBLog(@"reload enabled=%d dim=%.2f mode=%@ image=%@ clipImage=%@ video=%@",
          self.enabled, self.dim, self.mode, self.imagePath, b64img ? @"yes" : @"no", self.videoPath);
}

// 图片解码缓存用静态变量而不是 FBState 的 ivar：保持 ObjC 类/元数据布局与
// 设备上已验证可加载的版本完全一致，避免 roothide/AutoPatches 在 dlopen 阶段
// 按旧布局 patch 类元数据导致 readClass EXC_BAD_ACCESS（无限注销/安全模式）。
static UIImage *sFBCachedImage = nil;
static NSString *sFBCachedImagePath = nil;

- (UIImage *)currentImage {
    if (self.clipboardImage) return self.clipboardImage;
    if (!self.imagePath.length) return nil;
    if (sFBCachedImage && [sFBCachedImagePath isEqualToString:self.imagePath]) return sFBCachedImage;
    UIImage *img = [UIImage imageWithContentsOfFile:self.imagePath];
    sFBCachedImage = img;
    sFBCachedImagePath = [self.imagePath copy];
    return img;
}

- (BOOL)hasVideoBackground {
    if (sFBSafeMode) return NO;
    if ([self.mode isEqualToString:@"image"]) return NO;
    return FBAcceptVideoPath(self.videoPath);
}

- (void)stopVideo {
    [self.player pause];
    self.player.muted = YES;
    [self.player removeAllItems];          // 0.2.5 彻底断开 AVPlayerLooper 持有的 templateItem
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
    // 仅在文件夹真正展开且视频通过大小检查时创建播放器。
    // 启动/锁屏/图标页阶段绝不加载 AVFoundation，避免主线程 IO 卡死触发 WATCHDOG 注销循环。
    BOOL videoOK = sFBFolderOpen && FBAcceptVideoPath(vp);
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
        // Ambient + MixWithOthers：不抢占、不打断其他 App 的音频会话
        AVAudioSession *sess = [AVAudioSession sharedInstance];
        [sess setCategory:AVAudioSessionCategoryAmbient
              withOptions:AVAudioSessionCategoryOptionMixWithOthers error:nil];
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
    if (!sFBReady) return;
    if (open == sFBFolderOpen) return;
    sFBFolderOpen = open;
    @try {
        FBState *st = [FBState shared];
        if (open) {
            FBLog(@"folder opened (sound=%d, video=%d, safe=%d)",
                  st.soundEnabled, [st hasVideoBackground], sFBSafeMode);
            FBRefreshVisible();   // 触发布局后才创建播放器（此时才允许 AVFoundation 加载）
        } else {
            [st stopVideo];       // 收起即彻底释放播放器，避免后台持续解码占内存
            FBRefreshVisible();   // 回到图片/默认背景
            FBLog(@"folder closed, player released");
        }
    } @catch (NSException *e) { FBLog(@"folder state change failed: %@", e); }
}

#pragma mark - 刷新已存在的视图

// 0.2.5：限制遍历深度与节点数。SpringBoard 的窗口树很大，旧版无上限递归
// 在配置变更通知风暴时会长时间占用主线程，同样会被 watchdog 判定为卡死。
static void FBWalk(UIView *v, int depth) {
    if (!v || depth > 20) return;
    static Class clipCls = Nil;
    if (!clipCls) clipCls = NSClassFromString(@"SBFloatyFolderBackgroundClipView");
    if (clipCls && [v isKindOfClass:clipCls]) [v setNeedsLayout];
    NSArray *subs = [v subviews];
    NSUInteger n = MIN(subs.count, (NSUInteger)200);
    for (NSUInteger i = 0; i < n; i++) FBWalk(subs[i], depth + 1);
}

static void FBRefreshVisible(void) {
    if (sFBRefreshPending) return;              // 去抖：150ms 内多次通知只刷新一次
    sFBRefreshPending = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        sFBRefreshPending = NO;
        @try {
            for (UIWindow *w in [UIApplication sharedApplication].windows) FBWalk(w, 0);
        } @catch (NSException *e) { FBLog(@"refresh failed: %@", e); }
    });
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
    if (!sFBReady) { %orig(alpha); return; }
    @try {
        if ([FBState shared].enabled) %orig(0.0);
        else %orig(alpha);
    } @catch (NSException *e) { FBLog(@"setBackgroundAlpha failed: %@", e); %orig(alpha); }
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
    if (!sFBReady) return;                  // 启动关键期不做任何插件工作
    @try {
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
    } @catch (NSException *e) { FBLog(@"layoutSubviews failed: %@", e); }
}

// 系统设置圆角时立刻同步给自定义背景，不必等下一次 layoutSubviews
- (void)setCornerRadius:(CGFloat)radius {
    %orig(radius);
    if (!sFBReady) return;
    @try {
        UIView *custom = [self viewWithTag:kFBBGTag];
        if (custom) FBApplyCorner(custom, self, [self backgroundView]);
    } @catch (NSException *e) { FBLog(@"setCornerRadius failed: %@", e); }
}

%end

%ctor {
    FBLog(@"loaded 0.2.5 (respring guard enabled)");
    int token = 0;
    notify_register_dispatch([kFBNotifyName UTF8String], &token, dispatch_get_main_queue(), ^(int state) {
        if (!sFBReady) return;               // 启动未完成时不响应配置通知
        @try {
            FBLog(@"config changed");
            FBState *st = [FBState shared];
            [st reload];
            st.player.muted = !st.soundEnabled;
            FBRefreshVisible();
        } @catch (NSException *e) { FBLog(@"config changed failed: %@", e); }
    });

    // 延迟初始化：避开 SpringBoard 启动关键期，绝不在 launchd watchdog 计时窗口内读剪贴板/建播放器
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @try {
            FBBootGuardCheck();
            [FBState shared];
            sFBReady = YES;
            FBLog(@"ready (safeMode=%d)", sFBSafeMode);
            FBRefreshVisible();
        } @catch (NSException *e) { FBLog(@"init failed: %@", e); sFBReady = YES; }
    });
}
