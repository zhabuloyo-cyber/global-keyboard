//
//  FolderBackground - 自定义文件夹背景
//  作者: 怂皮花蛋
//
//  Hook 点（来自 iOS 16.2 SpringBoard 实测类表）：
//    SBFloatyFolderView              setBackgroundAlpha:   → 隐藏系统毛玻璃
//    SBFloatyFolderBackgroundClipView layoutSubviews       → 插入自定义背景层（自带圆角裁剪）
//
//  配置优先级：剪贴板 FBCFG_V1:{json} > 本地缓存 > /var/mobile/Library/Preferences plist > 默认
//  设置面板字段：Enabled / DimAlpha / ImageB64 / ImageName / VideoB64 / VideoName
//  VideoB64 会解码到 SpringBoard 自身 Caches 再交给 AVPlayerLooper 静音循环
//  改完配置发 Darwin 通知 com.songpihuadan.folderbg.changed 即可实时刷新，无需 respring
//

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <notify.h>

#define FBLog(fmt, ...) NSLog((@"[怂皮花蛋/FolderBG] " fmt), ##__VA_ARGS__)

static NSString * const kFBPrefix       = @"FBCFG_V1:";
static NSString * const kFBNotifyName   = @"com.songpihuadan.folderbg.changed";
static NSString * const kFBPlistPath    = @"/var/mobile/Library/Preferences/com.songpihuadan.folderbg.plist";
static NSString * const kFBDefaultImage = @"/var/mobile/Library/FolderBackground/bg.png";

static NSInteger const kFBBGTag  = 0x46424731; // 'FBG1' 自定义背景容器
static NSInteger const kFBIVTag  = 0x46424732; // 'FBG2' 图片层
static NSInteger const kFBDimTag = 0x46424733; // 'FBG3' 暗化遮罩

@interface SBFloatyFolderView : UIView
- (void)setBackgroundAlpha:(CGFloat)alpha;
@end

@interface SBFloatyFolderBackgroundClipView : UIView
- (UIView *)backgroundView;
- (CGFloat)cornerRadius;
@end

#pragma mark - 配置状态

@interface FBState : NSObject
@property (nonatomic) BOOL enabled;
@property (nonatomic) CGFloat dim;
@property (nonatomic, strong) NSString *imagePath;
@property (nonatomic, strong) NSString *videoPath;
@property (nonatomic, strong) UIImage *clipboardImage;
@property (nonatomic, strong) NSString *loadedVideoPath;
@property (nonatomic, strong) AVQueuePlayer *player;
@property (nonatomic, strong) AVPlayerLooper *looper;
@property (nonatomic, strong) AVPlayerLayer *playerLayer;
+ (instancetype)shared;
- (void)reload;
- (UIImage *)currentImage;
- (void)applyToView:(UIView *)host;
@end

static NSString * FBCachePath(void) {
    NSArray *p = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    NSString *dir = p.firstObject ?: NSTemporaryDirectory();
    return [dir stringByAppendingPathComponent:@"fb_folderbg_cfg.json"];
}

// 设置面板选的视频以 base64 走剪贴板，解码后落到 SpringBoard 自己的 Caches
static NSString * FBCacheVideoPath(void) {
    NSArray *p = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    NSString *dir = p.firstObject ?: NSTemporaryDirectory();
    return [dir stringByAppendingPathComponent:@"fb_folderbg_video.mp4"];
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
    self.enabled   = (v = (cfg[@"Enabled"]   ?: file[@"Enabled"]))   ? [v boolValue]   : YES;
    self.dim       = (v = (cfg[@"DimAlpha"]  ?: file[@"DimAlpha"]))  ? [v floatValue]  : 0.25f;
    self.imagePath = (v = (cfg[@"ImagePath"] ?: file[@"ImagePath"])) ? [v description] : kFBDefaultImage;
    self.videoPath = (v = (cfg[@"VideoPath"] ?: file[@"VideoPath"])) ? [v description] : nil;

    UIImage *b64img = nil;
    NSString *b64 = cfg[@"ImageB64"];
    if ([b64 isKindOfClass:[NSString class]] && b64.length > 100) {
        NSData *imgData = [[NSData alloc] initWithBase64EncodedString:b64
                                                              options:NSDataBase64DecodingIgnoreUnknownCharacters];
        if (imgData) b64img = [UIImage imageWithData:imgData];
    }
    self.clipboardImage = b64img;

    // 4) 视频 base64（设置面板通道）：解码到自身 Caches 供 AVPlayer 读取
    static NSString *sFBLastVideoB64 = nil;
    NSString *b64v = cfg[@"VideoB64"];
    if ([b64v isKindOfClass:[NSString class]] && b64v.length > 1000) {
        NSData *vd = [[NSData alloc] initWithBase64EncodedString:b64v
                                                         options:NSDataBase64DecodingIgnoreUnknownCharacters];
        if (vd) {
            NSString *vp = FBCacheVideoPath();
            if (![b64v isEqualToString:sFBLastVideoB64] ||
                ![[NSFileManager defaultManager] fileExistsAtPath:vp]) {
                [vd writeToFile:vp atomically:YES];
                sFBLastVideoB64 = [b64v copy];
                FBLog(@"video decoded -> %@ (%lu bytes)", vp, (unsigned long)vd.length);
            }
            self.videoPath = vp;
        }
    } else {
        sFBLastVideoB64 = nil;
    }

    FBLog(@"reload enabled=%d dim=%.2f image=%@ clipImage=%@ video=%@",
          self.enabled, self.dim, self.imagePath, b64img ? @"yes" : @"no", self.videoPath);
}

- (UIImage *)currentImage {
    if (self.clipboardImage) return self.clipboardImage;
    if (self.imagePath.length) return [UIImage imageWithContentsOfFile:self.imagePath];
    return nil;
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

    if (videoOK) {
        if (!self.playerLayer || ![vp isEqualToString:self.loadedVideoPath]) {
            [self.playerLayer removeFromSuperlayer];
            [self.player pause];
            AVPlayerItem *item = [AVPlayerItem playerItemWithURL:[NSURL fileURLWithPath:vp]];
            AVQueuePlayer *q = [AVQueuePlayer queuePlayerWithItems:@[item]];
            q.muted = YES;
            AVPlayerLooper *looper = [AVPlayerLooper playerLooperWithPlayer:q templateItem:item];
            AVPlayerLayer *pl = [AVPlayerLayer playerLayerWithPlayer:q];
            pl.videoGravity = AVLayerVideoGravityResizeAspectFill;
            self.player = q;
            self.looper = looper;
            self.playerLayer = pl;
            self.loadedVideoPath = vp;
            FBLog(@"video layer created: %@", vp);
        }
        if (self.playerLayer.superlayer != host.layer) {
            [host.layer insertSublayer:self.playerLayer atIndex:0];
        }
        self.playerLayer.frame = host.bounds;
        [self.player play];
        iv.hidden = YES;
    } else {
        [self.player pause];
        [self.playerLayer removeFromSuperlayer];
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

#pragma mark - Hooks

%hook SBFloatyFolderView

// 系统毛玻璃 alpha 归零，让自定义背景露出来
- (void)setBackgroundAlpha:(CGFloat)alpha {
    if ([FBState shared].enabled) %orig(0.0);
    else %orig(alpha);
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

    CGFloat radius = 0.0;
    @try { radius = [self cornerRadius]; } @catch (NSException *e) { }
    custom.layer.cornerRadius = radius;
    custom.layer.masksToBounds = YES;

    [st applyToView:custom];
}

%end

%ctor {
    FBLog(@"loaded");
    [FBState shared];
    int token = 0;
    notify_register_dispatch([kFBNotifyName UTF8String], &token, dispatch_get_main_queue(), ^(int state) {
        FBLog(@"config changed");
        [[FBState shared] reload];
        FBRefreshVisible();
    });
}
