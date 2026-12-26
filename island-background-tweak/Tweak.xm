//
//  IslandBackground - 灵动岛视频背景
//  作者: 怂皮花蛋
//
//  Hook 点（来自 iOS 16.2 SpringBoard 实测类表 downloads/ios_dynamic_island_classes.md）：
//    SBSystemApertureContainerView          岛容器，宽度随形态实时变化
//    SBSystemApertureViewController        岛主控制器（兜底注入）
//    _SBSystemApertureMagiciansCurtainView  挖孔黑色幕布（启用自定义背景时按需隐藏）
//
//  两种形态：紧凑岛 / 展开岛，按容器宽度区分，各自可设置图片或视频背景。
//  实测三档宽度（430pt 宽屏幕）：
//    125.33  无活动的最小药丸
//    199.33  播放音乐 / 充电等有内容时的岛 —— 用户所说的「紧凑岛」
//    407.33  长按展开后的大岛 —— 用户所说的「展开岛」
//  旧阈值 160 会把 199.33 和 407.33 一起判成展开岛，于是音乐岛与长按大岛
//  共用同一个视频（0.0.6 及之前「两个岛还是一个视频」的真正原因）。
//  配置优先级：剪贴板 DICFG_V1:{json} > 本地缓存 > /var/mobile/Library/Preferences plist > 默认
//  设置面板字段：Enabled / DimAlpha / HideCurtain
//               / Mode{Compact,Expanded} / ImagePath{...} / VideoPath{...} / VideoToken{...}
//               / FrameEnabledCompact / FrameRightEnabled (紧凑岛右侧音频波形也用逐帧图)
//               / FrameGroupCompact (左侧封面组) / FrameGroupRight (右侧音频组，空则跟随左侧)
//               / FrameFPSCompact / FrameSpeedCompact (左侧，实际 fps = 帧率 × 倍率)
//               / FrameFPSRight / FrameSpeedRight (右侧，缺省跟随左侧)
//               / FrameCompact{Scale,OffsetX,OffsetY} (左侧封面逐帧层位置微调)
//               / FrameRight{Scale,OffsetX,OffsetY} (右侧音频逐帧层位置微调，与左侧独立)
//  逐帧专辑图：frames/紧凑岛/<组名>/，每个子文件夹是一组 PNG 序列，按文件名循环播放；
//  左右两层各挂一个 DIFrameClip，可分别选组；未选组时都用第一组。
//  运行时定位 SBSystemApertureSceneElementAccessoryPortalView 并在其上叠加动画层代替封面。
//  专属字段缺失时回退到旧全局字段（Mode / ImagePath / VideoPath），保证升级后原背景不丢。
//  Mode=image|video|default 决定显示哪个素材（选中什么就是什么）。
//  改完配置发 Darwin 通知 com.songpihuadan.islandbg.changed 即可实时刷新，无需 respring。
//
//  视频永远无音轨：AVMutableComposition 只拷视频轨 + MixWithOthers 兜底，
//  不会激活独占音频会话、不会出声、不会打断其它 App。
//

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <notify.h>
#include <math.h>
#include <dlfcn.h>

#define DILog(fmt, ...) NSLog((@"[怂皮花蛋/IslandBG] " fmt), ##__VA_ARGS__)

typedef NS_ENUM(NSInteger, DIIslandKind) {
    DIIslandCompact  = 0,
    DIIslandExpanded = 1,
};

static NSString * const kDIPrefix       = @"DICFG_V1:";
static NSString * const kDINotifyName   = @"com.songpihuadan.islandbg.changed";
static NSString * const kDIPlistPath    = @"/var/mobile/Library/Preferences/com.songpihuadan.islandbg.plist";
static NSString * const kDIDefaultImage = @"/var/mobile/Library/IslandBackground/bg.png";

// 两个背景层常驻同一个岛容器：紧凑层 / 展开层，各自持有独立播放器。
// 形态切换只切 hidden + play/pause，绝不在系统岛布局动画里创建播放器。
static NSInteger const kDIBGCompactTag  = 0x44494231; // 'DIB1'
static NSInteger const kDIBGExpandedTag = 0x44494241; // 'DIBA'
static NSInteger DIBGTagForKind(DIIslandKind kind) {
    return (kind == DIIslandExpanded) ? kDIBGExpandedTag : kDIBGCompactTag;
}
static NSInteger const kDIIVTag  = 0x44494232; // 'DIB2' 图片层
static NSInteger const kDIDimTag = 0x44494233; // 'DIB3' 暗化遮罩

// 逐帧专辑图（仅紧凑岛）：frames/紧凑岛 下有若干「子文件夹」，
// 每个子文件夹 = 一组 PNG 序列。插件按文件名顺序循环播放选中那一组，
// 叠加在系统专辑封面位置代替它。
static NSString * const kDIFrameRoot = @"/var/mobile/Library/IslandBackground/frames";
static NSInteger const kDIFrameTag = 0x44494631; // 'DIF1' 左侧逐帧动画层（代替专辑封面）
// 0.0.40：紧凑岛右侧「音频波形」也是一个 22x22 的 accessory portal，
// 由 SpringBoard 侧叠加第二层逐帧图替换。
// 0.0.41：左右各挂一个 DIFrameClip，各自读 FrameGroupCompact / FrameGroupRight
// 指定的子文件夹，帧序列、帧率与播放进度完全独立，可显示不同的逐帧图。
static NSInteger const kDIFrameRightTag = 0x44494632; // 'DIF2' 右侧逐帧动画层
// generalPasteboard 会被设备上其它进程周期性覆写，配置同时落一份共享文件兜底。
static NSString * const kDISharedDirPath  = @"/var/mobile/Library/IslandBackground/shared";
static NSString * DIFrameDir(void) {
    return [kDIFrameRoot stringByAppendingPathComponent:@"紧凑岛"];
}
// 列出岛目录下所有子文件夹（按自然排序），平铺的 PNG 不算组。
static NSArray<NSString *> * DIFrameGroupNames(NSString *islandDir) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *names = [fm contentsOfDirectoryAtPath:islandDir error:nil] ?: @[];
    NSMutableArray *groups = [NSMutableArray array];
    for (NSString *n in names) {
        if ([n hasPrefix:@"."]) continue;
        BOOL isDir = NO;
        NSString *p = [islandDir stringByAppendingPathComponent:n];
        if ([fm fileExistsAtPath:p isDirectory:&isDir] && isDir) [groups addObject:n];
    }
    [groups sortUsingSelector:@selector(localizedStandardCompare:)];
    return groups;
}
// 当前生效的帧目录：优先 FrameGroupCompact / FrameGroupRight 指定的子文件夹；
// 没选/组不存在时用第一组；一个子文件夹都没有时退回岛目录本身（兼容早期平铺 PNG）。
// FrameGroupRight 为空时由调用方回退到 FrameGroupCompact，左右默认同一组。
static NSString * DIFrameActiveDir(NSString *want) {
    NSString *root = DIFrameDir();
    NSArray<NSString *> *groups = DIFrameGroupNames(root);
    NSString *name = (want.length && [groups containsObject:want]) ? want : groups.firstObject;
    return name ? [root stringByAppendingPathComponent:name] : root;
}

// 展开大岛约 407.33pt（屏宽 - 2*11.33），音乐岛 199.33pt。
// 用屏宽的 60% 做分界，兼容不同机型：199.33 < 258 < 407.33。
static CGFloat DIExpandedMinWidth(void) {
    CGFloat w = [UIScreen mainScreen].bounds.size.width;
    return (w > 0) ? (w * 0.6f) : 260.0f;
}

// 私有类声明（Logos 用 objc_getClass 动态取，不需要头文件）
@interface SBSystemApertureContainerView : UIView @end
@interface SBSystemApertureViewController : UIViewController @end
@interface _SBSystemApertureMagiciansCurtainView : UIView @end
@interface SBSystemApertureLongPressGestureRecognizer : UIGestureRecognizer @end
@interface SBSystemApertureResizeGestureRecognizer : UIGestureRecognizer @end

static DIIslandKind DIKindForWidth(CGFloat w) {
    return (w >= DIExpandedMinWidth()) ? DIIslandExpanded : DIIslandCompact;
}

// 用户长按展开时，系统可能用 transform / contentView 展开而不是改 container.bounds，
// 于是额外引入「长按/拖拽手势处于激活态」作为展开信号，避免展开岛配置永远不生效。
static BOOL sDIUserExpanded = NO;

static CGFloat DIVisibleWidth(UIView *v) {
    CGFloat w = v.bounds.size.width;
    CGFloat lw = v.layer.frame.size.width;      // 已含 transform 的可见尺寸
    if (lw > w) w = lw;
    CGAffineTransform t = v.transform;
    if (!CGAffineTransformIsIdentity(t)) {
        CGFloat scaled = v.bounds.size.width * sqrt(t.a * t.a + t.c * t.c);
        if (scaled > w) w = scaled;
    }
    return w;
}
static DIIslandKind DIKindForContainer(UIView *container) {
    if (sDIUserExpanded) return DIIslandExpanded;
    return DIKindForWidth(DIVisibleWidth(container));
}
static NSString * DISuffix(DIIslandKind kind) {
    return (kind == DIIslandExpanded) ? @"Expanded" : @"Compact";
}

#pragma mark - 单个岛的配置

@interface DIIslandConfig : NSObject
@property (nonatomic) DIIslandKind kind;
@property (nonatomic, strong) NSString *mode;        // image / video / default
@property (nonatomic, strong) NSString *imagePath;
@property (nonatomic, strong) NSString *videoPath;
@property (nonatomic, strong) NSString *videoToken;
@property (nonatomic, strong) UIImage *clipboardImage;
- (BOOL)hasVideoBackground;
- (BOOL)hasAnyBackground;
- (UIImage *)currentImage;
@end

@implementation DIIslandConfig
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
- (UIImage *)currentImage {
    if (self.clipboardImage) return self.clipboardImage;
    if (self.imagePath.length) return [UIImage imageWithContentsOfFile:self.imagePath];
    return nil;
}
@end

#pragma mark - 每个岛容器独立的播放器状态

@interface DIHostState : NSObject
@property (nonatomic) DIIslandKind kind;
@property (nonatomic) BOOL pending;   // 播放器正在异步准备，避免动画期间重复调度
@property (nonatomic, strong) NSString *loadedVideoPath;
@property (nonatomic, strong) NSString *loadedVideoToken;
@property (nonatomic, strong) AVQueuePlayer *player;
@property (nonatomic, strong) AVPlayerLooper *looper;
@property (nonatomic, strong) AVPlayerLayer *playerLayer;
- (void)stopVideo;
@end

@implementation DIHostState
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
@end

static const char kDIHostStateKey = 0;
static DIHostState * DIHostStateFor(UIView *host) {
    DIHostState *st = objc_getAssociatedObject(host, &kDIHostStateKey);
    if (!st) {
        st = [DIHostState new];
        objc_setAssociatedObject(host, &kDIHostStateKey, st, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return st;
}

#pragma mark - 配置状态

@interface DIState : NSObject
@property (nonatomic) BOOL enabled;
@property (nonatomic) CGFloat dim;
@property (nonatomic) BOOL hideCurtain;
@property (nonatomic) BOOL frameEnabledCompact;      // 逐帧图代替专辑封面（仅紧凑岛）
@property (nonatomic) BOOL frameRightEnabled;        // 0.0.40：右侧音频波形也用逐帧图
@property (nonatomic) NSInteger frameFPSCompact;
@property (nonatomic) CGFloat frameSpeedCompact;      // 实际 fps = 帧率 × 倍率
// 0.0.44：右侧音频逐帧层独立的帧率与速度，缺省跟随左侧。
@property (nonatomic) NSInteger frameFPSRight;
@property (nonatomic) CGFloat frameSpeedRight;
@property (nonatomic, copy) NSString *frameGroupCompact;    // 左侧（专辑封面）子文件夹（组）名
@property (nonatomic, copy) NSString *frameGroupRight;      // 0.0.41：右侧音频子文件夹（组）名，空则跟随左侧
// 紧凑岛逐帧图层的位置微调（面板三个滑块，目视对齐用）。
@property (nonatomic) CGFloat frameCompactScale;
@property (nonatomic) CGFloat frameCompactOffsetX;
@property (nonatomic) CGFloat frameCompactOffsetY;
// 0.0.43：右侧音频逐帧层独立的位置微调，不再与左侧共用三滑块。
@property (nonatomic) CGFloat frameRightScale;
@property (nonatomic) CGFloat frameRightOffsetX;
@property (nonatomic) CGFloat frameRightOffsetY;
@property (nonatomic, strong) DIIslandConfig *compact;
@property (nonatomic, strong) DIIslandConfig *expanded;
+ (instancetype)shared;
- (void)reload;
- (DIIslandConfig *)configForKind:(DIIslandKind)kind;
- (BOOL)hasAnyBackground;
- (AVPlayerItem *)di_mutedItemForVideoAtPath:(NSString *)path;
- (void)applyToView:(UIView *)host kind:(DIIslandKind)kind;
@end

static void DIRefreshVisible(void);

// 0.0.30：实际播放帧率 = 面板帧率 × 速度倍率。
// CADisplayLink 最高只能跟屏幕刷新率，夹到 60 避免无效的空转 tick。
static NSInteger DIEffectiveFPS(NSInteger base, CGFloat speed) {
    CGFloat v = (CGFloat)base * speed;
    if (!isfinite(v) || v < 1.0f) return 1;
    NSInteger fps = (NSInteger)llround(v);
    return MIN(60, MAX(1, fps));
}

static NSString * DICachePath(void) {
    NSArray *p = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    NSString *dir = p.firstObject ?: NSTemporaryDirectory();
    return [dir stringByAppendingPathComponent:@"di_islandbg_cfg.json"];
}

// /var/mobile/Library/IslandBackground 是 777，进程内可直接读写；
// 配置同时落一份共享文件，防止剪贴板被周期覆写后丢失。
static NSString * DISharedPath(NSString *name) {
    return [kDISharedDirPath stringByAppendingPathComponent:name];
}
static void DIEnsureSharedDir(void) {
    [[NSFileManager defaultManager] createDirectoryAtPath:kDISharedDirPath
                              withIntermediateDirectories:YES attributes:nil error:nil];
}
static NSData * DISharedData(NSString *name) {
    return [NSData dataWithContentsOfFile:DISharedPath(name)];
}
static BOOL DIWriteSharedData(NSString *name, NSData *d) {
    if (!d) return NO;
    DIEnsureSharedDir();
    return [d writeToFile:DISharedPath(name) atomically:YES];
}
// 用户复制的普通文本会顶掉 item 0，我们的配置 string 可能在第 N 个 item，
// 只看 pasteboard.string 会永远读不到、然后反复 addItems 让剪贴板膨胀。
static NSString * DIGeneralConfigString(void) {
    UIPasteboard *pb = [UIPasteboard generalPasteboard];
    // 配置 item 被周期覆写后补回，items 里会短暂共存新旧两串。
    // 返回最后一份（最新补回的），避免读到旧值导致面板改动不生效。
    NSString *last = nil;
    for (NSDictionary *item in pb.items) {
        id v = item[@"public.utf8-plain-text"];
        NSString *s = [v isKindOfClass:[NSString class]] ? v : nil;
        if ([s hasPrefix:kDIPrefix]) last = s;
    }
    if (last) return last;
    NSString *raw = pb.string;
    return [raw hasPrefix:kDIPrefix] ? raw : nil;
}
// generalPasteboard 被清空后，用 addItems: 把配置补回去，不覆盖用户刚复制的内容。
static void DIEnsureGeneralConfig(void) {
    UIPasteboard *pb = [UIPasteboard generalPasteboard];
    if (DIGeneralConfigString()) return;
    NSData *cached = DISharedData(@"config.json") ?: [NSData dataWithContentsOfFile:DICachePath()];
    if (!cached) return;
    NSString *s = [[NSString alloc] initWithData:cached encoding:NSUTF8StringEncoding];
    if (!s) return;
    NSDictionary *check = [NSJSONSerialization JSONObjectWithData:cached options:0 error:nil];
    if (![check isKindOfClass:[NSDictionary class]]) return;
    [pb addItems:@[@{@"public.utf8-plain-text": [kDIPrefix stringByAppendingString:s]}]];
    DILog(@"general pasteboard config restored");
}

// 旧版相册选择器以 base64 传视频；文件名带版本标识，避免新视频覆盖旧文件后 AVPlayer 仍持有旧内容。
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

static void DICleanupCachedVideos(NSArray<NSString *> *keepPaths) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = [DICacheVideoPath(@".tmp") stringByDeletingLastPathComponent];
    for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil]) {
        BOOL versioned = [name hasPrefix:@"di_islandbg_video_"] && [name hasSuffix:@".mp4"];
        BOOL legacy = [name isEqualToString:@"di_islandbg_video.mp4"];
        if (!versioned && !legacy) continue;
        NSString *path = [dir stringByAppendingPathComponent:name];
        if (![keepPaths containsObject:path]) [fm removeItemAtPath:path error:nil];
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

- (DIIslandConfig *)configForKind:(DIIslandKind)kind {
    return (kind == DIIslandExpanded) ? self.expanded : self.compact;
}

- (BOOL)hasAnyBackground {
    return [self.compact hasAnyBackground] || [self.expanded hasAnyBackground];
}

- (void)reload {
    NSDictionary *cfg = nil;

    // 1) generalPasteboard（设置面板入口；命中即同步到共享文件，之后不再依赖它）
    NSString *raw = DIGeneralConfigString();
    if ([raw hasPrefix:kDIPrefix]) {
        NSData *d = [[raw substringFromIndex:kDIPrefix.length] dataUsingEncoding:NSUTF8StringEncoding];
        if (d) {
            NSDictionary *c = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
            if ([c isKindOfClass:[NSDictionary class]]) {
                cfg = c;
                [d writeToFile:DICachePath() atomically:YES];
                DIWriteSharedData(@"config.json", d);
            }
        }
    }
    // 1.5) 共享文件（0.0.23 主通道：剪贴板被别的进程清空后仍可读到配置）
    if (!cfg) {
        NSData *shared = DISharedData(@"config.json");
        if (shared) {
            NSDictionary *c = [NSJSONSerialization JSONObjectWithData:shared options:0 error:nil];
            if ([c isKindOfClass:[NSDictionary class]]) cfg = c;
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

    // 逐帧专辑图（仅紧凑岛）：开关 / 帧率 / 速度 / 组 / 位置微调。
    v = DIConfigValue(cfg, file, @"FrameEnabledCompact");
    self.frameEnabledCompact = v ? [v boolValue] : NO;
    // 0.0.40：右侧音频逐帧替换默认开（升级后直接生效），面板可单独关闭。
    v = DIConfigValue(cfg, file, @"FrameRightEnabled");
    self.frameRightEnabled = v ? [v boolValue] : YES;
    v = DIConfigValue(cfg, file, @"FrameFPSCompact");
    self.frameFPSCompact = v ? MIN(30, MAX(5, [v integerValue])) : 12;
    v = DIConfigValue(cfg, file, @"FrameSpeedCompact");
    self.frameSpeedCompact = v ? MIN(3.0, MAX(0.25, [v floatValue])) : 1.0f;
    // 0.0.44：右侧独立播放速度；字段缺失时跟随左侧（升级后行为不变）。
    v = DIConfigValue(cfg, file, @"FrameFPSRight");
    self.frameFPSRight = v ? MIN(30, MAX(5, [v integerValue])) : self.frameFPSCompact;
    v = DIConfigValue(cfg, file, @"FrameSpeedRight");
    self.frameSpeedRight = v ? MIN(3.0, MAX(0.25, [v floatValue])) : self.frameSpeedCompact;
    v = DIConfigValue(cfg, file, @"FrameGroupCompact");
    self.frameGroupCompact = [v isKindOfClass:[NSString class]] ? v : nil;
    // 0.0.41：右侧可单独选组；字段缺失或空串表示跟随左侧（升级后行为不变）。
    v = DIConfigValue(cfg, file, @"FrameGroupRight");
    self.frameGroupRight = [v isKindOfClass:[NSString class]] ? v : nil;
    v = DIConfigValue(cfg, file, @"FrameCompactScale");
    self.frameCompactScale = v ? MIN(2.0, MAX(0.5, [v floatValue])) : 1.0f;
    v = DIConfigValue(cfg, file, @"FrameCompactOffsetX");
    self.frameCompactOffsetX = v ? MIN(80, MAX(-80, [v floatValue])) : 0.0f;
    v = DIConfigValue(cfg, file, @"FrameCompactOffsetY");
    self.frameCompactOffsetY = v ? MIN(80, MAX(-80, [v floatValue])) : 0.0f;
    // 0.0.43：右侧三个滑块独立生效，缺省 1.0 / 0 / 0（升级后视觉不变）。
    v = DIConfigValue(cfg, file, @"FrameRightScale");
    self.frameRightScale = v ? MIN(2.0, MAX(0.5, [v floatValue])) : 1.0f;
    v = DIConfigValue(cfg, file, @"FrameRightOffsetX");
    self.frameRightOffsetX = v ? MIN(80, MAX(-80, [v floatValue])) : 0.0f;
    v = DIConfigValue(cfg, file, @"FrameRightOffsetY");
    self.frameRightOffsetY = v ? MIN(80, MAX(-80, [v floatValue])) : 0.0f;

    // 旧全局字段（升级兼容）：专属字段缺失时两个岛都用它
    NSString *legacyMode = DIConfigValue(cfg, file, @"Mode");
    if (![legacyMode isKindOfClass:[NSString class]] || legacyMode.length == 0) legacyMode = nil;
    id legacyVB64 = DIConfigValue(cfg, file, @"VideoB64");
    id legacyIB64 = DIConfigValue(cfg, file, @"ImageB64");
    if (!legacyMode && [legacyVB64 isKindOfClass:[NSString class]] && [legacyVB64 length] > 0) legacyMode = @"video";
    else if (!legacyMode && [legacyIB64 isKindOfClass:[NSString class]] && [legacyIB64 length] > 0) legacyMode = @"image";
    NSString *legacyModeFinal = legacyMode ?: @"default";

    NSString *legacyImagePath = DIConfigValue(cfg, file, @"ImagePath");
    if (![legacyImagePath isKindOfClass:[NSString class]] || legacyImagePath.length == 0)
        legacyImagePath = kDIDefaultImage;
    NSString *legacyVideoPath = DIConfigValue(cfg, file, @"VideoPath");
    if (![legacyVideoPath isKindOfClass:[NSString class]] || legacyVideoPath.length == 0)
        legacyVideoPath = nil;
    NSString *legacyVideoToken = cfg[@"VideoToken"] ?: legacyVideoPath ?: @"";

    // 旧版 base64 图片/视频兼容（作用于全局回退值）
    UIImage *legacyClipboardImage = nil;
    if ([legacyModeFinal isEqualToString:@"image"] &&
        [legacyIB64 isKindOfClass:[NSString class]] && [legacyIB64 length] > 100) {
        NSData *imgData = [[NSData alloc] initWithBase64EncodedString:legacyIB64
                                                              options:NSDataBase64DecodingIgnoreUnknownCharacters];
        if (imgData) legacyClipboardImage = [UIImage imageWithData:imgData];
    }
    static NSString *sDILastVideoToken = nil;
    if ([legacyModeFinal isEqualToString:@"video"] &&
        [legacyVB64 isKindOfClass:[NSString class]] && [legacyVB64 length] > 1000) {
        NSData *vd = [[NSData alloc] initWithBase64EncodedString:legacyVB64
                                                         options:NSDataBase64DecodingIgnoreUnknownCharacters];
        if (vd) {
            NSString *token = cfg[@"VideoToken"];
            if (![token isKindOfClass:[NSString class]] || token.length == 0) {
                token = [NSString stringWithFormat:@"%lu_%lu",
                         (unsigned long)[legacyVB64 hash], (unsigned long)[legacyVB64 length]];
            }
            NSString *vp = DICacheVideoPath(token);
            if (![token isEqualToString:sDILastVideoToken] ||
                ![[NSFileManager defaultManager] fileExistsAtPath:vp]) {
                [vd writeToFile:vp atomically:YES];
                sDILastVideoToken = [token copy];
                DILog(@"video decoded -> %@ (%lu bytes)", vp, (unsigned long)vd.length);
            }
            legacyVideoPath = vp;
            legacyVideoToken = token;
        }
    } else {
        sDILastVideoToken = nil;
    }

    for (NSInteger k = DIIslandCompact; k <= DIIslandExpanded; k++) {
        NSString *sfx = DISuffix((DIIslandKind)k);
        // 专属字段优先；缺失才回退旧全局字段（空字符串是「明确清除」，不回退）
        id (^val)(NSString *) = ^id(NSString *base) {
            NSString *key = [base stringByAppendingString:sfx];
            id x = DIConfigValue(cfg, file, key);
            if (x == nil) x = DIConfigValue(cfg, file, base);
            return x;
        };

        DIIslandConfig *c = [self configForKind:(DIIslandKind)k];
        if (!c) {
            c = [DIIslandConfig new];
            c.kind = (DIIslandKind)k;
            if (k == DIIslandCompact) self.compact = c; else self.expanded = c;
        }

        NSString *m = val(@"Mode");
        if (![m isKindOfClass:[NSString class]] || m.length == 0) m = nil;
        c.mode = m ?: legacyModeFinal;

        NSString *ip = val(@"ImagePath");
        if (![ip isKindOfClass:[NSString class]] || ip.length == 0) ip = nil;
        c.imagePath = ip ?: legacyImagePath;

        NSString *vp2 = val(@"VideoPath");
        if (![vp2 isKindOfClass:[NSString class]] || vp2.length == 0) vp2 = nil;
        c.videoPath = vp2 ?: legacyVideoPath;
        NSString *tk = val(@"VideoToken");
        if (![tk isKindOfClass:[NSString class]] || tk.length == 0) tk = nil;
        c.videoToken = tk ?: c.videoPath ?: legacyVideoToken;

        // 专属字段完全没出现过时才允许继承旧的 base64 图片
        BOOL hasOwn = (DIConfigValue(cfg, file, [@"ImagePath" stringByAppendingString:sfx]) != nil) ||
                      (DIConfigValue(cfg, file, [@"Mode" stringByAppendingString:sfx]) != nil);
        c.clipboardImage = hasOwn ? nil : legacyClipboardImage;
    }

    NSMutableArray *keep = [NSMutableArray array];
    for (NSInteger k = DIIslandCompact; k <= DIIslandExpanded; k++) {
        DIIslandConfig *c = [self configForKind:(DIIslandKind)k];
        if ([c hasVideoBackground] && c.videoPath.length) [keep addObject:c.videoPath];
    }
    DICleanupCachedVideos(keep);

    DILog(@"reload enabled=%d dim=%.2f curtain=%d compact[mode=%@ video=%@] expanded[mode=%@ video=%@]",
          self.enabled, self.dim, self.hideCurtain,
          self.compact.mode, self.compact.videoPath, self.expanded.mode, self.expanded.videoPath);
    DILog(@"frame playback left[fps=%ld(eff %ld) speed=%.2f] right[fps=%ld(eff %ld) speed=%.2f]",
          (long)self.frameFPSCompact, (long)DIEffectiveFPS(self.frameFPSCompact, self.frameSpeedCompact),
          self.frameSpeedCompact,
          (long)self.frameFPSRight, (long)DIEffectiveFPS(self.frameFPSRight, self.frameSpeedRight),
          self.frameSpeedRight);
    DILog(@"frame album compact=%d right=%d fps=%ld(eff %ld) speed=%.2f groupL=%@ groupR=%@",
          self.frameEnabledCompact, self.frameRightEnabled, (long)self.frameFPSCompact,
          (long)DIEffectiveFPS(self.frameFPSCompact, self.frameSpeedCompact), self.frameSpeedCompact,
          self.frameGroupCompact ?: @"(auto)",
          (self.frameGroupRight.length ? self.frameGroupRight : @"(follow left)"));
    DILog(@"frame adjust left[k=%.2f x=%.1f y=%.1f] right[k=%.2f x=%.1f y=%.1f]",
          self.frameCompactScale, self.frameCompactOffsetX, self.frameCompactOffsetY,
          self.frameRightScale, self.frameRightOffsetX, self.frameRightOffsetY);
}

// 永远生成「无音轨」playerItem；返回 nil 表示音视频轨尚未加载好，需要稍后重试。
// 绝不在主线程用 dispatch_semaphore_wait 等 AVAsset 异步加载：岛展开动画的
// alongside block 会同步调用 layoutSubviews，主线程阻塞/重入会直接 SIGSEGV。
// 也绝不 fallback 到 [AVPlayerItem playerItemWithURL:]（那会带回原始音轨）。
- (AVPlayerItem *)di_mutedItemForVideoAtPath:(NSString *)path {
    NSURL *url = [NSURL fileURLWithPath:path];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    NSArray *vts = [asset tracksWithMediaType:AVMediaTypeVideo];
    NSUInteger ac = [asset tracksWithMediaType:AVMediaTypeAudio].count;
    if (vts.count == 0) {
        DILog(@"mutedItem tracks not ready yet, schedule async retry");
        [asset loadValuesAsynchronouslyForKeys:@[@"tracks", @"duration"]
                              completionHandler:^{
            dispatch_async(dispatch_get_main_queue(), ^{ DIRefreshVisible(); });
        }];
        return nil;
    }
    DILog(@"mutedItem tracks video=%lu audio=%lu", (unsigned long)vts.count, (unsigned long)ac);

    AVMutableComposition *comp = [AVMutableComposition composition];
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
        return nil;
    }
    // 不添加 AVMediaTypeAudio 轨道：item / looper 全程不含音轨。
    return [AVPlayerItem playerItemWithAsset:comp];
}

- (void)applyToView:(UIView *)host kind:(DIIslandKind)kind {
    DIIslandConfig *cfg = [self configForKind:kind];
    DIHostState *hs = DIHostStateFor(host);
    hs.kind = kind;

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

    NSString *vp = cfg.videoPath;
    BOOL videoOK = (vp.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:vp]);
    BOOL wantVideo;
    if ([cfg.mode isEqualToString:@"video"]) wantVideo = YES;
    else if ([cfg.mode isEqualToString:@"image"]) wantVideo = NO;
    else wantVideo = videoOK;

    if (wantVideo && videoOK) {
        BOOL need = (!hs.playerLayer || ![vp isEqualToString:hs.loadedVideoPath] ||
                     ![cfg.videoToken isEqualToString:hs.loadedVideoToken]);
        if (need && !hs.pending) {
            hs.pending = YES;
            __weak UIView *weakHost = host;
            __weak DIState *weakSelf = self;
            NSString *wantPath = [vp copy];
            NSString *wantToken = [cfg.videoToken copy];
            // 推迟到下一个主循环：避开岛展开/收起的 alongside 动画 block，
            // 不在系统布局事务里同步创建 AVPlayer / 加载 AVAsset。
            dispatch_async(dispatch_get_main_queue(), ^{
                DIState *st = weakSelf ?: [DIState shared];
                UIView *h = weakHost;
                hs.pending = NO;
                if (!h || h.hidden || !h.superview) return;
                DIIslandConfig *c2 = [st configForKind:kind];
                if (![c2.videoPath isEqualToString:wantPath]) return;
                AVPlayerItem *item = [st di_mutedItemForVideoAtPath:wantPath];
                if (!item) return;   // 轨道未就绪，completion 会触发 DIRefreshVisible 重试
                [hs.playerLayer removeFromSuperlayer];
                [hs.player pause];
                AVAudioSession *sess = [AVAudioSession sharedInstance];
                [sess setCategory:AVAudioSessionCategoryPlayback
                             mode:AVAudioSessionModeDefault
                          options:AVAudioSessionCategoryOptionMixWithOthers
                            error:nil];
                AVQueuePlayer *q = [AVQueuePlayer queuePlayerWithItems:@[item]];
                q.muted = YES;
                q.allowsExternalPlayback = NO;
                AVPlayerLooper *looper = [AVPlayerLooper playerLooperWithPlayer:q templateItem:item];
                AVPlayerLayer *pl = [AVPlayerLayer playerLayerWithPlayer:q];
                pl.videoGravity = AVLayerVideoGravityResizeAspectFill;
                hs.player = q;
                hs.looper = looper;
                hs.playerLayer = pl;
                hs.loadedVideoPath = wantPath;
                hs.loadedVideoToken = wantToken;
                DILog(@"video layer created (%@): %@ token=%@ (no audio track, mixWithOthers)",
                      DISuffix(kind), wantPath, wantToken);
                if (!h.hidden && h.superview) {
                    if (pl.superlayer != h.layer) [h.layer insertSublayer:pl atIndex:0];
                    pl.frame = h.bounds;
                    [q play];
                    iv.hidden = YES;
                }
            });
        }
        if (hs.playerLayer) {
            if (hs.playerLayer.superlayer != host.layer) [host.layer insertSublayer:hs.playerLayer atIndex:0];
            hs.playerLayer.frame = host.bounds;
            hs.player.muted = YES;
            [hs.player play];
            iv.hidden = YES;
        }
    } else {
        [hs stopVideo];
        iv.hidden = NO;
        iv.image = [cfg currentImage];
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

#pragma mark - 逐帧专辑图（代替系统专辑封面）

static const char kDIFrameClipKey = 0;

@interface DIFrameClip : NSObject
// 0.0.41：一个 clip 只驱动一层；左右两层各有一个 clip，帧序列与播放进度独立。
@property (nonatomic, weak) UIView *animView;
@property (nonatomic, weak) UIView *albumView;
@property (nonatomic) CGFloat savedAlpha;
@property (nonatomic) BOOL albumHidden;
// 展开态可能同时存在多个封面 portal（紧凑态小封面 + 展开态大封面），
// 只压一个会留下另一个没隐藏，所以按视图保存各自的原始 alpha 一起压。
@property (nonatomic, strong) NSMapTable<UIView *, NSNumber *> *albumAlphas;
@property (nonatomic, strong) NSString *dir;
@property (nonatomic, strong) NSString *signature;
// 0.0.33：fps 改为 CGFloat，配合抽帧步长精确到小数倍速。
@property (nonatomic) CGFloat fps;             // 每秒「显示刷新」次数，上限 30
@property (nonatomic) CGFloat frameStep;       // 每次刷新前进的数组帧数（抽帧/跳帧）
@property (nonatomic) CGFloat stepCarry;       // 小数步长的累积余量
@property (nonatomic, strong) NSArray<UIImage *> *frames;
@property (nonatomic) NSInteger index;
@property (nonatomic, strong) CADisplayLink *link;
@property (nonatomic) NSTimeInterval lastStamp;
@property (nonatomic) NSInteger loadSeq;
@property (nonatomic) NSTimeInterval lastLoadTime;
@property (nonatomic) NSTimeInterval reapSince;    // 0.0.35：层级临时重建的宽限起点
- (void)loadAsync:(CGFloat)maxSide;
- (void)applyImage:(UIImage *)image;
- (void)start;
- (void)stop;
- (void)hideAlbums:(NSArray<UIView *> *)views;
- (void)restoreAlbum;
@end

static NSArray<NSString *> * DIFramePaths(NSString *dir) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *names = [fm contentsOfDirectoryAtPath:dir error:nil] ?: @[];
    NSMutableArray *paths = [NSMutableArray array];
    for (NSString *n in names) {
        NSString *ext = n.pathExtension.lowercaseString;
        if (!([ext isEqualToString:@"png"] || [ext isEqualToString:@"jpg"] || [ext isEqualToString:@"jpeg"])) continue;
        [paths addObject:[dir stringByAppendingPathComponent:n]];
    }
    [paths sortUsingSelector:@selector(localizedStandardCompare:)];
    return paths;
}

// 目录签名：文件数 + 首末文件名 + 目录/首末文件时间戳，用户换帧后能自动重载。
static NSString * DIFrameSignature(NSString *dir) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *paths = DIFramePaths(dir);
    NSMutableString *s = [NSMutableString stringWithFormat:@"%lu", (unsigned long)paths.count];
    NSArray *key = paths.count ? @[paths.firstObject, paths.lastObject] : @[];
    [s appendFormat:@"|%@", [paths.firstObject lastPathComponent] ?: @""];
    [s appendFormat:@"|%@", [paths.lastObject lastPathComponent] ?: @""];
    for (NSString *p in [key arrayByAddingObject:dir]) {
        NSDictionary *a = [fm attributesOfItemAtPath:p error:nil];
        NSDate *md = a[NSFileModificationDate];
        [s appendFormat:@"|%.0f_%lld", [md timeIntervalSince1970],
                        [a[NSFileSize] longLongValue]];
    }
    return s;
}

// 目录签名缓存：形态快速检测每 0.2s 跑一次，没必要每次都列目录 + 排序 + stat。
// TTL 1s，用户换帧 / 换组最多 1s 内自动重载。
static NSString * DIFrameSignatureCached(NSString *dir) {
    static NSMutableDictionary<NSString *, NSArray *> *cache = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    NSArray *e = cache[dir];
    if (e && now - [e[1] doubleValue] < 1.0) return e[0];
    NSString *sig = DIFrameSignature(dir) ?: @"";
    cache[dir] = @[sig, @(now)];
    return sig;
}

// 已解码帧序列缓存：展开岛 <-> 紧凑岛来回切换时，不再每次重新解码 198/241 张 PNG，
// 命中缓存后同步换图，消除「返回紧凑岛后逐帧图迟迟不出现」的解码延迟。
static NSCache<NSString *, NSArray<UIImage *> *> * DIFrameCache(void) {
    static NSCache *c = nil;
    static dispatch_once_t once;
    // 0.0.42：左右各一组时最多两份已解码帧序列常驻，别让切组残留第三份。
    dispatch_once(&once, ^{ c = [NSCache new]; c.countLimit = 2; });
    return c;
}
// 0.0.42：左右两层可能各自解码一组，全局并发队列会同时跑两份 PNG 解码，
// 峰值内存 / CPU 翻倍，SpringBoard 被 jetsam + watchdog 打死（0.0.41 反复注销）。
// 统一走串行队列，任何时刻只解码一组。
static dispatch_queue_t DIFrameDecodeQueue(void) {
    static dispatch_queue_t q = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("com.songpihuadan.islandbg.framedecode", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}
static NSString * DIFrameCacheKey(NSString *dir, NSString *sig, CGFloat side) {
    return [NSString stringWithFormat:@"%@|%@|%.0f", dir, sig ?: @"", side];
}

// 逐帧缩略图：按显示尺寸预解码，100 帧 × 132px 只有几 MB，避免把 480x268 原图全塞进内存。
static UIImage * DIFrameThumb(NSString *path, CGFloat maxSide) {
    UIImage *src = [UIImage imageWithContentsOfFile:path];
    if (!src) return nil;
    CGSize sz = src.size;
    if (sz.width < 1 || sz.height < 1) return nil;
    CGFloat k = (maxSide > 0) ? MIN(1.0, maxSide / MAX(sz.width, sz.height)) : 1.0;
    CGSize d = CGSizeMake(MAX(1.0, floor(sz.width * k)), MAX(1.0, floor(sz.height * k)));
    UIGraphicsBeginImageContextWithOptions(d, NO, 1.0);
    [src drawInRect:CGRectMake(0, 0, d.width, d.height)];
    UIImage *out = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return out;
}

// 把「期望播放速度」折算成 ≤30 次/秒的主线程刷新 + 跳帧步长。
// 高倍速不再拉高 CADisplayLink 的图像赋值频率，而是每次刷新前进若干帧，
// 速度不变、主线程负载可控。
static void DIConfigureClipPlayback(DIFrameClip *clip, CGFloat sourceFPS) {
    CGFloat eff = MAX(0.25f, sourceFPS);
    if (!isfinite(eff)) eff = 30.0f;
    CGFloat refresh = MIN(30.0f, MAX(1.0f, eff));
    CGFloat step = eff / refresh;
    // attach 每 0.2s 会调这里，无条件清零 stepCarry 会把小数步长累积打断
    //（例 2.9 帧/次退化成 2 帧/次）。只有播放参数真正变化时才复位。
    BOOL changed = (fabs(clip.fps - refresh) > 0.01 ||
                    fabs(clip.frameStep - step) > 0.001);
    clip.fps = refresh;
    clip.frameStep = step;
    if (changed || !isfinite(clip.stepCarry)) clip.stepCarry = 0;
}

@implementation DIFrameClip
- (void)applyImage:(UIImage *)image {
    if (!image) return;
    UIView *a = self.animView;
    if (a && !a.hidden && a.superview) ((UIImageView *)a).image = image;
}
- (void)loadAsync:(CGFloat)maxSide {
    NSString *key = DIFrameCacheKey(self.dir, self.signature, maxSide);
    NSArray *cached = [DIFrameCache() objectForKey:key];
    if (cached.count) {
        self.loadSeq++;               // 作废可能还在跑的后台解码
        self.frames = cached;
        self.index = 0;
        self.lastStamp = 0;           // 下一帧立即刷新，不等一个 fps 间隔
        [self applyImage:cached[0]];
        DILog(@"frame sequence cache hit %@: %lu frames", self.dir, (unsigned long)cached.count);
        return;
    }
    NSArray *paths = DIFramePaths(self.dir);
    if (paths.count == 0) { self.frames = nil; return; }
    NSInteger seq = ++self.loadSeq;
    __weak DIFrameClip *weakSelf = self;
    dispatch_async(DIFrameDecodeQueue(), ^{
        NSMutableArray *imgs = [NSMutableArray arrayWithCapacity:paths.count];
        for (NSString *p in paths) {
            // 0.0.42：组切换后旧解码任务立即放弃，别在串行队列里排队撑内存。
            DIFrameClip *cur = weakSelf;
            if (!cur || seq != cur.loadSeq) return;
            UIImage *im = DIFrameThumb(p, maxSide);
            if (im) [imgs addObject:im];
        }
        if (imgs.count) [DIFrameCache() setObject:imgs forKey:key];
        dispatch_async(dispatch_get_main_queue(), ^{
            DIFrameClip *c = weakSelf;
            if (!c || seq != c.loadSeq) return;
            c.frames = imgs;
            c.index = 0;
            c.lastStamp = 0;
            [c applyImage:imgs[0]];
            DILog(@"frame sequence loaded %@: %lu frames fps=%.1f", c.dir,
                  (unsigned long)imgs.count, c.fps);
        });
    });
}
- (void)tick:(CADisplayLink *)link {
    NSUInteger n = self.frames.count;
    if (n == 0) return;
    UIView *a = self.animView;
    BOOL visible = (a && !a.hidden && a.superview);
    if (!visible) return;
    CGFloat fps = (isfinite(self.fps) && self.fps >= 1.0f) ? MIN(60.0f, self.fps) : 30.0f;
    NSTimeInterval iv = 1.0 / (double)fps;
    NSTimeInterval now = link.timestamp;
    if (self.lastStamp != 0 && now - self.lastStamp < iv) return;
    // 0.0.34：后台/挂起恢复后 timestamp 会跳一大截，不能用旧的 lastStamp 判间隔，
    // 否则连续几十帧被当成「未到间隔」直接丢弃，画面看起来就是卡死。
    if (self.lastStamp != 0 && now - self.lastStamp > 1.0) self.lastStamp = 0;
    self.lastStamp = now;
    // 小数步长累积：例如 1.47 帧/次会按 1、1、2、1、2… 前进，平均速度精确。
    CGFloat step = (isfinite(self.frameStep) && self.frameStep > 0) ? self.frameStep : 1.0f;
    CGFloat carry = isfinite(self.stepCarry) ? self.stepCarry : 0;
    carry += MAX(1.0f, step);
    NSInteger adv = (NSInteger)floor(carry);
    carry -= (CGFloat)adv;
    if (adv < 1) adv = 1;
    if (adv > (NSInteger)n) adv = (NSInteger)n;
    self.stepCarry = carry;
    self.index = (self.index + (NSUInteger)adv) % n;
    [self applyImage:self.frames[self.index]];
}
- (void)start {
    if (self.link) return;
    self.lastStamp = 0;
    self.link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
    [self.link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}
- (void)stop {
    [self.link invalidate];
    self.link = nil;
}
// views 是本次形态需要隐藏的全部封面；不在列表里的旧封面恢复显示，
// 列表里的视图记录一次原始 alpha 后压成 0。
- (void)hideAlbums:(NSArray<UIView *> *)views {
    if (!self.albumAlphas)
        self.albumAlphas = [NSMapTable mapTableWithKeyOptions:NSMapTableWeakMemory
                                                valueOptions:NSMapTableStrongMemory];
    NSArray<UIView *> *old = [[self.albumAlphas keyEnumerator] allObjects] ?: @[];
    for (UIView *v in old) {
        if (![views containsObject:v]) {
            NSNumber *a = [self.albumAlphas objectForKey:v];
            v.alpha = a ? a.floatValue : 1.0;
            [self.albumAlphas removeObjectForKey:v];
        }
    }
    for (UIView *v in views) {
        if (![self.albumAlphas objectForKey:v])
            [self.albumAlphas setObject:@(v.alpha) forKey:v];
        v.alpha = 0.0;
    }
    self.albumHidden = YES;
}
- (void)restoreAlbum {
    for (UIView *v in [[self.albumAlphas keyEnumerator] allObjects] ?: @[]) {
        NSNumber *a = [self.albumAlphas objectForKey:v];
        v.alpha = a ? a.floatValue : 1.0;
    }
    [self.albumAlphas removeAllObjects];
    if (self.albumHidden && self.albumView) self.albumView.alpha = self.savedAlpha;
    self.albumHidden = NO;
}
@end

// 活跃逐帧动画弱表：岛容器内容被系统重建时，旧的 anim 视图会脱离层级，
// CADisplayLink 仍强持有 clip（target）造成空转与泄漏，这里统一回收。
static NSHashTable<DIFrameClip *> * DIFrameClips(void) {
    static NSHashTable *table = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ table = [NSHashTable weakObjectsHashTable]; });
    return table;
}
static void DIFrameClipReap(void) {
    NSMutableArray<DIFrameClip *> *dead = [NSMutableArray array];
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    for (DIFrameClip *c in [DIFrameClips() copy]) {
        if (!c.animView || !c.animView.superview) {
            // 0.0.35：岛层级在展开动画里会被系统临时重建，一帧的 superview=nil
            // 不该立刻停掉 displayLink。给 1 秒宽限，恢复后清零继续播。
            if (c.reapSince == 0) c.reapSince = now;
            if (now - c.reapSince < 1.0) continue;
            [c stop]; [c restoreAlbum]; [dead addObject:c];
        } else c.reapSince = 0;
    }
    for (DIFrameClip *c in dead) [DIFrameClips() removeObject:c];
}

// 0.0.41：左右两层共用同一套「目录 → 签名 → 解码缓存 → 播放」逻辑。
// 每个 clip 有自己的 dir/signature/frames/index/displayLink，因此左右可分别选组，
// 互不干扰，也不会重复解码同一组素材（DIFrameCache 按目录+签名+尺寸缓存）。
static void DIActivateFrameLayer(DIFrameClip *clip, UIView *layer, NSString *dir,
                                 NSInteger fps, CGFloat maxSide) {
    if (!clip || !layer) return;
    clip.animView = layer;   // weak 引用可能被系统层级变动清空，每次复原
    [DIFrameClips() addObject:clip];
    DIConfigureClipPlayback(clip, (CGFloat)fps);   // 本地目录帧已由 DIFrameThumb 预解码
    NSString *sig = DIFrameSignatureCached(dir);
    // 0.0.42：缩略图按 2 倍 pt（上限 120px、下限 48px）预解码，而不是 3 倍 /240px。
    // 左右两组同时存在时常驻内存压到原来的 ~1/4，避免 SpringBoard 被 jetsam kill。
    CGFloat side = MIN(120.0, MAX(48.0, maxSide * 2.0));
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (![clip.dir isEqualToString:dir] || ![clip.signature isEqualToString:sig]) {
        clip.dir = dir;
        clip.signature = sig;
        clip.lastLoadTime = now;
        [clip loadAsync:side];
    } else if (clip.frames.count == 0 && now - clip.lastLoadTime > 2.0) {
        // 上次异步加载恰好撞上层级切换/首次目录为空，定时重试，不让动画空转。
        clip.lastLoadTime = now;
        [clip loadAsync:side];
    }
    [clip start];
}

// 运行时自适应定位专辑封面：不硬编码坐标，系统布局变化时重新查找。
// 展开岛里往往同时存在多个封面（紧凑态小 portal + 展开态大 portal / artwork），
// 旧版只返回「最好的一个」，于是剩下的那个封面没被隐藏；这里改为收集全部候选，
// 每个候选带上换算到 container 的 rect，供隐藏与定位分别使用。
static BOOL DIClassNameHas(NSString *cn, NSArray<NSString *> *keys) {
    for (NSString *k in keys)
        if ([cn rangeOfString:k options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    return NO;
}
static void DICollectAlbumViewsIn(UIView *root, UIView *container,
                                 NSMutableArray<NSDictionary *> *out) {
    static Class portalCls = Nil;
    if (!portalCls) portalCls = NSClassFromString(@"SBSystemApertureSceneElementAccessoryPortalView");
    CGFloat cw = container.bounds.size.width, ch = container.bounds.size.height;
    NSMutableArray *stack = [NSMutableArray arrayWithObject:@[root, @0]];
    NSInteger guard = 0;
    while (stack.count && guard++ < 3000) {
        NSArray *item = [stack lastObject];
        [stack removeLastObject];
        UIView *v = item[0];
        NSInteger depth = [item[1] integerValue];
        if (depth > 10) continue;
        // 跳过我们自己叠加的逐帧层：右侧层也是带 image 的方形 UIImageView，
        // 不排除会被 isSquareImage 当成系统 accessory 收进候选里自我隐藏。
        if (v.tag == kDIFrameTag || v.tag == kDIFrameRightTag) continue;
        NSString *cn = NSStringFromClass([v class]);
        BOOL isPortal = portalCls && [v isKindOfClass:portalCls];
        BOOL isAccessory = DIClassNameHas(cn, @[@"Accessory", @"Portal"]);
        BOOL isArtwork = DIClassNameHas(cn, @[@"Artwork", @"Album", @"Cover", @"NowPlaying",
                                             @"Media", @"Thumbnail", @"Icon"]);
        // 展开态大封面可能是裸 UIImageView（类名不带任何语义），按形状补进来。
        BOOL isSquareImage = NO;
        if (!isPortal && !isAccessory && !isArtwork && [v isKindOfClass:[UIImageView class]] &&
            ((UIImageView *)v).image) {
            CGSize s = v.bounds.size;
            CGFloat ratio = s.width / MAX(1.0, s.height);
            isSquareImage = (s.width >= 16 && s.height >= 16 && ratio > 0.65 && ratio < 1.55);
        }
        if (isPortal || isAccessory || isArtwork || isSquareImage) {
            CGSize s = v.bounds.size;
            // 注意不能用 alpha 过滤：我们自己会把选中的封面 alpha 压成 0，
            // 一旦按 alpha>0 排除，下次布局就再也找不到它。
            if (s.width > 4 && s.height > 4 && s.width < 220 && s.height < 220 &&
                ![v isHidden]) {
                CGRect r = [v convertRect:v.bounds toView:container];
                // 展开/收起动画里未激活的 portal 会被 transform 压成 0 宽；
                // 只认换算后确实有面积、且落在岛区域内的候选。
                // 展开态封面常挂在 container 之外的兄弟分支，换算到 container
                // 坐标可能是负值或超出 bounds；用「岛周边扩展区」判定，别再一刀切掉。
                if (r.size.width >= 6 && r.size.height >= 6 &&
                    r.size.width <= 220 && r.size.height <= 220 &&
                    isfinite(r.origin.x) && isfinite(r.origin.y) &&
                    r.origin.x >= -cw * 0.6 && r.origin.x <= cw * 1.6 &&
                    r.origin.y >= -ch * 1.5 && r.origin.y <= ch * 1.5) {
                    // 完全落在容器内的候选才能用来定位逐帧层，否则换算结果会错位。
                    BOOL inside = (r.origin.x >= -2 && r.origin.y >= -2 &&
                                   r.origin.x + r.size.width <= cw + 2 &&
                                   r.origin.y + r.size.height <= ch + 2);
                    NSInteger score = isPortal ? 3 : (isAccessory ? 2 : (isArtwork ? 1 : 0));
                    CGFloat area = r.size.width * r.size.height;
                    // 只隐藏岛左侧封面区：探针实测紧凑态右侧 169.33,15.33,22,22
                    // 右侧另有一个 accessory（音频波形/状态图标），左侧 hide 不碰它；
                    // 0.0.40 起由右侧逐帧层单独定位并隐藏，见 rightHides。
                    // 语义明确的封面都压；裸 UIImageView（可能是小图标）额外要求
                    // 落在左侧且够大；任何候选尺寸不得超过半个岛宽，避免压掉整个内容区。
                    BOOL leftSide = (r.origin.x <= cw * 0.75 && r.origin.x >= -cw * 0.6);
                    BOOL saneSize = (r.size.width <= 200 && r.size.height <= 200);
                    // 展开态大封面常挂在 container 之外的兄弟分支（inside=NO），
                    // 旧版对裸 UIImageView 额外要求 inside，导致大封面漏压、系统封面残留。
                    BOOL hide = leftSide && saneSize &&
                                ((score >= 2) || (score == 1 && area >= 100) ||
                                 (isSquareImage && area >= 400));
                    // 0.0.40：右侧「音频波形」也是一组 accessory/portal（实测紧凑态
                    // 169.33,15.33,22,22，展开态 355.33,87,22,22）。单独标记出来，
                    // 供右侧逐帧层定位与隐藏；左侧 hide 逻辑继续只管封面区。
                    BOOL rightSide = (cw > 8 &&
                                      (r.origin.x + r.size.width / 2.0f) >= cw * 0.6f &&
                                      r.size.width <= cw * 0.5f && r.size.height <= ch * 0.9f);
                    [out addObject:@{@"v": v, @"r": [NSValue valueWithCGRect:r],
                                     @"score": @(score), @"inside": @(inside),
                                     @"hide": @(hide), @"right": @(rightSide),
                                     @"area": @(area)}];
                }
            }
        }
        for (UIView *sub in v.subviews) [stack addObject:@[sub, @(depth + 1)]];
    }
}
static NSArray<NSDictionary *> * DIFindAlbumViews(UIView *container) {
    NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
    DICollectAlbumViewsIn(container, container, out);
    UIView *p = container.superview;
    NSInteger guard = 0;
    while (p && guard++ < 4) {   // 展开态内容可能挂在 container 之外的兄弟分支
        DICollectAlbumViewsIn(p, container, out);
        p = p.superview;
    }
    NSMutableSet<NSValue *> *seen = [NSMutableSet set];
    NSMutableArray<NSDictionary *> *uniq = [NSMutableArray array];
    for (NSDictionary *info in out) {
        NSValue *k = [NSValue valueWithNonretainedObject:info[@"v"]];
        if ([seen containsObject:k]) continue;
        [seen addObject:k];
        [uniq addObject:info];
    }
    // 排序：左侧封面区 > 面积大 > 语义分数 > 容器内 > 靠左。
    // 旧版把 inside 放第一位，展开态真正的大封面挂在 container 之外的兄弟分支
    // （inside=NO），永远被紧凑态的小 portal 挤掉，逐帧图只能缩在 26x22 的小角落。
    CGFloat cw = container.bounds.size.width;
    [uniq sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        CGFloat xa = CGRectGetMinX([a[@"r"] CGRectValue]), xb = CGRectGetMinX([b[@"r"] CGRectValue]);
        BOOL la = (xa <= cw * 0.55), lb = (xb <= cw * 0.55);
        if (la != lb) return la ? NSOrderedAscending : NSOrderedDescending;
        CGFloat aa = [a[@"area"] floatValue], ab = [b[@"area"] floatValue];
        if (fabs(aa - ab) > 1.0) return (aa > ab) ? NSOrderedAscending : NSOrderedDescending;
        NSInteger sa = [a[@"score"] integerValue], sb = [b[@"score"] integerValue];
        if (sa != sb) return (sa > sb) ? NSOrderedAscending : NSOrderedDescending;
        BOOL ia = [a[@"inside"] boolValue], ib = [b[@"inside"] boolValue];
        if (ia != ib) return ia ? NSOrderedAscending : NSOrderedDescending;
        return (xa < xb) ? NSOrderedAscending : NSOrderedDescending;
    }];
    return uniq;
}

// 找不到系统封面时的兜底位置：岛左侧的封面区域（实测紧凑态 8,15.33,26,22）。
static CGRect DIFallbackAlbumFrame(UIView *container, DIIslandKind cur) {
    CGSize cs = container.bounds.size;
    CGFloat side = (cur == DIIslandExpanded)
        ? MIN(MAX(24.0f, cs.height * 0.62f), 96.0f)   // 展开岛封面明显更大
        : MIN(MAX(18.0f, cs.height * 0.42f), 32.0f);
    return CGRectMake(8.0f, (cs.height - side) / 2.0f, side, side);
}
// 0.0.40：找不到右侧波形 portal 时的兜底位置（岛右侧 22x22 音频指示区）。
static CGRect DIFallbackRightFrame(UIView *container, DIIslandKind cur) {
    (void)cur;
    CGSize cs = container.bounds.size;
    CGFloat side = MIN(MAX(16.0f, cs.height * 0.42f), 30.0f);
    return CGRectMake(MAX(0.0f, cs.width - side - 8.0f), (cs.height - side) / 2.0f, side, side);
}

// 每次调用都做一次「自愈」：打开文件夹等操作会让 SpringBoard 重建岛的内容层级、
// 恢复封面的 alpha、后加视图盖住逐帧层，而容器本身不一定触发 layoutSubviews，
// 于是原本只在布局回调里执行的复活逻辑永远不会被调用，逐帧图就一直消失。
static DIIslandKind sDIFrameLastKind = (DIIslandKind)-1;
static void DIAttachFrameAnimation(UIView *container, DIIslandKind cur) {
    DIFrameClipReap();
    // 0.0.26：形态刚切换时，clip.albumView / anim.frame 都属于上一种形态的坐标系。
    // 展开态封面挂在 container 之外的兄弟分支（window x≈14），收起成紧凑岛
    // （container x=152.33）后换算过来就是 x=-138.33 —— 实测逐帧层残留在这个位置，
    // 即「展开岛返回紧凑岛后紧凑岛逐帧图错位」的根因。
    BOOL kindChanged = (sDIFrameLastKind != cur);
    sDIFrameLastKind = cur;
    // 0.0.36：展开岛逐帧功能已整体删除。展开态不叠任何逐帧层，
    // 残留的本地层一律停掉并隐藏，避免展开动画里冒出错位方块。
    if (cur == DIIslandExpanded) {
        UIView *a = [container viewWithTag:kDIFrameTag];
        DIFrameClip *c = a ? objc_getAssociatedObject(a, &kDIFrameClipKey) : nil;
        if (c) { [c stop]; [c restoreAlbum]; c.albumView = nil; c.frames = nil; }
        if (a) { a.hidden = YES; a.frame = DIFallbackAlbumFrame(container, cur); }
        UIView *ra = [container viewWithTag:kDIFrameRightTag];
        DIFrameClip *cr = ra ? objc_getAssociatedObject(ra, &kDIFrameClipKey) : nil;
        if (cr) { [cr stop]; cr.frames = nil; }
        if (ra) { ra.hidden = YES; ra.frame = DIFallbackRightFrame(container, cur); }
        return;
    }
    DIState *st = [DIState shared];
    NSString *sfx = DISuffix(cur);
    BOOL enabled = st.enabled && st.frameEnabledCompact;
    // 0.0.40：右侧音频是否也用逐帧图（面板开关，默认开）。
    BOOL rightEnabled = enabled && st.frameRightEnabled;
    NSInteger fps = DIEffectiveFPS(st.frameFPSCompact, st.frameSpeedCompact);
    NSInteger fpsRight = DIEffectiveFPS(st.frameFPSRight, st.frameSpeedRight);
    // 0.0.41：左右各选一组；右侧未单独选（空串/字段缺失）时跟随左侧，升级后行为不变。
    NSString *dir = DIFrameActiveDir(st.frameGroupCompact);
    NSString *wantR = st.frameGroupRight.length ? st.frameGroupRight : st.frameGroupCompact;
    NSString *dirRight = DIFrameActiveDir(wantR);
    UIView *anim = [container viewWithTag:kDIFrameTag];
    UIView *animRight = [container viewWithTag:kDIFrameRightTag];
    BOOL healed = NO;
    // 系统若把逐帧层挪到别处/移除后又被 viewWithTag 找到，重新挂回容器。
    if (anim && anim.superview != container) {
        [container addSubview:anim];
        healed = YES;
    }
    DIFrameClip *clip = anim ? objc_getAssociatedObject(anim, &kDIFrameClipKey) : nil;
    DIFrameClip *clipR = animRight ? objc_getAssociatedObject(animRight, &kDIFrameClipKey) : nil;
    // 形态切换：清空上一种形态留下的封面引用 / 帧序列 / 目录签名，并把逐帧层
    // 立刻挪回本形态的兜底框，避免收起动画期间显示在上一种形态的坐标上。
    if (kindChanged) {
        if (clip) {
            [clip stop];
            [clip restoreAlbum];
            clip.albumView = nil;
            clip.frames = nil;
            clip.dir = nil;
            clip.signature = nil;
        }
        if (clipR) {
            [clipR stop];
            clipR.frames = nil;
            clipR.dir = nil;
            clipR.signature = nil;
        }
        if (anim) anim.frame = DIFallbackAlbumFrame(container, cur);
        if (animRight) animRight.frame = DIFallbackRightFrame(container, cur);
    }
    NSArray<NSDictionary *> *infos = enabled ? DIFindAlbumViews(container) : @[];
    NSDictionary *primary = nil;
    for (NSDictionary *info in infos) {   // 候选已过滤有效区域，取排序最前且不是右侧内容的
        CGRect ir = [info[@"r"] CGRectValue];
        // 紧凑态只认完整落在 container 内的候选：展开态封面挂在 container 外的
        // 兄弟分支，收起后换算过来是负 x，选它必然把逐帧层挪出岛外。
        if (cur == DIIslandCompact && ![info[@"inside"] boolValue]) continue;
        if (ir.origin.x > container.bounds.size.width * 0.75) continue;
        primary = info;
        break;
    }
    UIView *album = primary[@"v"];
    CGRect r = primary ? [primary[@"r"] CGRectValue] : CGRectZero;
    // 展开动画期间系统可能暂时把封面移出层级；沿用上一次的封面，避免逐帧图闪没。
    // 0.0.26：只在同一形态内沿用，且紧凑态要求换算后仍在岛内。
    if (!album && clip && clip.albumView && clip.albumView.superview &&
        clip.albumView.bounds.size.width > 4 && ![clip.albumView isHidden]) {
        UIView *prev = clip.albumView;
        CGRect pr = [prev convertRect:prev.bounds toView:container];
        CGFloat cw0 = container.bounds.size.width, ch0 = container.bounds.size.height;
        BOOL prevInside = (pr.origin.x >= -2 && pr.origin.y >= -2 &&
                           pr.origin.x + pr.size.width <= cw0 + 2 &&
                           pr.origin.y + pr.size.height <= ch0 + 2);
        if (cur != DIIslandCompact || prevInside) { album = prev; r = pr; }
    }
    // 岛里可能有多个封面视图，全部隐藏，避免漏掉一个。
    NSMutableArray<UIView *> *hideViews = [NSMutableArray array];
    for (NSDictionary *info in infos) {
        if (hideViews.count >= 12) break;
        if (![info[@"hide"] boolValue]) continue;
        if (cur == DIIslandCompact && ![info[@"inside"] boolValue]) continue;
        UIView *v = info[@"v"];
        if (v && ![hideViews containsObject:v]) [hideViews addObject:v];
    }
    if (primary && album && ![hideViews containsObject:album]) [hideViews addObject:album];

    // 0.0.40：定位紧凑岛右侧音频波形区（22x22 的 accessory/portal 组）。
    // 只认完整落在岛内的右侧候选，取语义最强、面积最大的一个做定位基准，
    // 再把与它重合的整组嵌套视图一起压成 alpha=0，避免跨进程波形残留。
    NSDictionary *rightInfo = nil;
    NSMutableArray<UIView *> *rightHides = [NSMutableArray array];
    if (rightEnabled) {
        for (NSDictionary *info in infos) {
            if (![info[@"right"] boolValue]) continue;
            if (cur == DIIslandCompact && ![info[@"inside"] boolValue]) continue;
            CGRect ir = [info[@"r"] CGRectValue];
            if (ir.size.width < 8 || ir.size.height < 8) continue;
            if (!rightInfo ||
                [info[@"score"] integerValue] > [rightInfo[@"score"] integerValue] ||
                ([info[@"score"] integerValue] == [rightInfo[@"score"] integerValue] &&
                 [info[@"area"] floatValue] > [rightInfo[@"area"] floatValue])) rightInfo = info;
        }
        if (rightInfo) {
            CGRect rr0 = [rightInfo[@"r"] CGRectValue];
            for (NSDictionary *info in infos) {
                if (![info[@"right"] boolValue] || rightHides.count >= 6) continue;
                if (cur == DIIslandCompact && ![info[@"inside"] boolValue]) continue;
                CGRect ir = [info[@"r"] CGRectValue];
                if (fabs(ir.origin.x - rr0.origin.x) > 6 || fabs(ir.origin.y - rr0.origin.y) > 6 ||
                    fabs(ir.size.width - rr0.size.width) > 6 ||
                    fabs(ir.size.height - rr0.size.height) > 6) continue;
                UIView *v = info[@"v"];
                if (v && ![rightHides containsObject:v]) [rightHides addObject:v];
            }
            for (UIView *v in rightHides)
                if (![hideViews containsObject:v]) [hideViews addObject:v];
        }
    }

    if (!enabled) {
        if (clip) { [clip stop]; [clip restoreAlbum]; clip.albumView = nil; }
        if (clipR) [clipR stop];
        // 保留视图但把坐标复位，下次打开紧凑逐帧时不会从上一种形态的位置冒出来。
        if (anim) { anim.hidden = YES; anim.frame = DIFallbackAlbumFrame(container, cur); }
        if (animRight) { animRight.hidden = YES; animRight.frame = DIFallbackRightFrame(container, cur); }
        return;
    }

    // 0.0.37：岛内容被移除 / 收起动画里 container.bounds 会归零，container
    // 又不裁剪子视图，逐帧层会像小方块直接画在灵动岛外。尺寸不可用时先停掉
    // 播放并隐藏，等系统布局回调把岛撑起来后由 DIAttachFrameAnimation 恢复。
    if (cur == DIIslandCompact &&
        (container.bounds.size.width < 8.0f || container.bounds.size.height < 8.0f)) {
        if (clip) [clip stop];
        if (clipR) [clipR stop];
        if (anim) anim.hidden = YES;
        if (animRight) animRight.hidden = YES;
        return;
    }

    // 右侧开关单独关闭时只收起右侧层，左侧封面替换继续照常工作。
    if (!rightEnabled && animRight) {
        if (clipR) [clipR stop];
        animRight.hidden = YES;
        animRight.frame = DIFallbackRightFrame(container, cur);
    }

    if (!anim) {
        anim = [[UIImageView alloc] initWithFrame:CGRectZero];
        anim.tag = kDIFrameTag;
        ((UIImageView *)anim).contentMode = UIViewContentModeScaleAspectFill;
        anim.clipsToBounds = YES;
        anim.userInteractionEnabled = NO;
        anim.backgroundColor = [UIColor clearColor];
        [container addSubview:anim];   // 容器级子视图绘制在更深层的系统封面之上
        DILog(@"frame animator attached (%@) to %@", sfx, [container class]);
    }
    if (!clip) {
        clip = [DIFrameClip new];
        objc_setAssociatedObject(anim, &kDIFrameClipKey, clip, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        healed = YES;
    }
    clip.animView = anim;   // weak 引用可能被系统层级变动清空，每次复原
    [DIFrameClips() addObject:clip];
    if (anim.hidden) healed = YES;

    if (clip.albumView && clip.albumView != album) [clip restoreAlbum];
    NSNumber *saved = album ? [clip.albumAlphas objectForKey:album] : nil;
    clip.albumView = album;
    clip.savedAlpha = saved ? saved.floatValue : (album ? album.alpha : 1.0);
    for (UIView *v in hideViews) if (v.alpha > 0.001) healed = YES;  // 系统把封面 alpha 重设回来了
    [clip hideAlbums:hideViews];   // 每个封面按各自原始 alpha 一起压住，系统布局重设也会再压

    // 换算后的封面 rect 即便超出 container.bounds 也照用：anim 是 container 的子视图，
    // 与封面同处一个 window 坐标系，超出 bounds 只是不被裁剪，位置仍是精确对齐的。
    // 旧版用严格 inside 判定把展开态封面否掉、退回左侧兜底，正是错位来源。
    BOOL valid = (r.size.width >= 6 && r.size.height >= 6 &&
                  isfinite(r.origin.x) && isfinite(r.origin.y));
    BOOL inside = (valid && r.origin.x >= -2 && r.origin.y >= -2 &&
                   r.origin.x + r.size.width <= container.bounds.size.width + 2 &&
                   r.origin.y + r.size.height <= container.bounds.size.height + 2);
    // 紧凑态封面换算后若落在岛外，只会造成错位，一律退回岛左侧兜底框。
    if (!valid || (cur == DIIslandCompact && !inside)) {
        r = DIFallbackAlbumFrame(container, cur);
        inside = NO;
    }
    // 紧凑岛逐帧图大小 / 水平 / 垂直微调（面板三滑块）。
    // 以封面 rect 中心为锚缩放后平移，再严格夹回 container.bounds。
    if (cur == DIIslandCompact) {
        CGFloat cw = container.bounds.size.width, ch = container.bounds.size.height;
        CGFloat k = MIN(2.0f, MAX(0.5f, st.frameCompactScale));
        CGPoint ctr = CGPointMake(r.origin.x + r.size.width / 2.0f,
                                  r.origin.y + r.size.height / 2.0f);
        // 缩放后不允许比岛还大，否则必然越界。
        CGFloat w = MIN(r.size.width * k, cw), h = MIN(r.size.height * k, ch);
        CGRect t = CGRectMake(ctr.x - w / 2.0f + st.frameCompactOffsetX,
                              ctr.y - h / 2.0f + st.frameCompactOffsetY, w, h);
        // 0.0.34 曾把夹回放宽到 ±80 以修「无法移动位置」，但岛容器并不裁剪
        // 子视图：水平 -27.4 + 1.41 倍缩放直接把逐帧层推到 x=-23（岛外）。
        // 这里改回严格夹回，滑块满量程仍可在岛内自由移动（正值可一直推到
        // 岛右侧），只是不允许任何一条边越出 container.bounds。
        t.origin.x = MIN(MAX(t.origin.x, 0), cw - t.size.width);
        t.origin.y = MIN(MAX(t.origin.y, 0), ch - t.size.height);
        r = t;
    }
    anim.frame = r;
    anim.hidden = NO;
    anim.opaque = NO;
    anim.backgroundColor = [UIColor clearColor];   // 不加黑底：逐帧 PNG 自身不透明即可盖住封面
    [container bringSubviewToFront:anim];   // 系统后加的内容视图不能盖住逐帧层
    CGFloat cr = (inside && album) ? album.layer.cornerRadius : 0;
    anim.layer.cornerRadius = (cr > 0) ? cr : MIN(r.size.width, r.size.height) * 0.22f;

    DIActivateFrameLayer(clip, anim, dir, fps, MAX(r.size.width, r.size.height));
    // 0.0.40：紧凑岛右侧「音频波形」也换成逐帧图。
    // 0.0.41：右侧层挂独立 clip（独立帧目录 / 帧序列 / 播放进度），可单独选组；
    // 隐藏系统波形仍由左侧主 clip 的 hideAlbums 统一负责（rightHides 已并入 hideViews）。
    if (rightEnabled) {
        if (!animRight) {
            animRight = [[UIImageView alloc] initWithFrame:CGRectZero];
            animRight.tag = kDIFrameRightTag;
            ((UIImageView *)animRight).contentMode = UIViewContentModeScaleAspectFill;
            animRight.clipsToBounds = YES;
            animRight.userInteractionEnabled = NO;
            animRight.backgroundColor = [UIColor clearColor];
            [container addSubview:animRight];
            clipR = [DIFrameClip new];
            objc_setAssociatedObject(animRight, &kDIFrameClipKey, clipR,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            DILog(@"frame animator attached (right audio) to %@", [container class]);
        } else if (animRight.superview != container) {
            [container addSubview:animRight];   // 系统层级重建把层挪走时挂回容器
        }
        if (!clipR) {   // 层级重建后关联对象丢失时补一个
            clipR = [DIFrameClip new];
            objc_setAssociatedObject(animRight, &kDIFrameClipKey, clipR,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        CGRect rr = rightInfo ? [rightInfo[@"r"] CGRectValue] : CGRectZero;
        BOOL rv = (rr.size.width >= 6 && rr.size.height >= 6 &&
                   isfinite(rr.origin.x) && isfinite(rr.origin.y));
        BOOL rin = (rv && rr.origin.x >= -2 && rr.origin.y >= -2 &&
                    rr.origin.x + rr.size.width <= container.bounds.size.width + 2 &&
                    rr.origin.y + rr.size.height <= container.bounds.size.height + 2);
        if (!rv || (cur == DIIslandCompact && !rin)) rr = DIFallbackRightFrame(container, cur);
        // 0.0.43：右侧专用三滑块（FrameRightScale / OffsetX / OffsetY），
        // 以右侧波形中心为锚缩放后平移，再严格夹回 container.bounds。
        CGFloat cw = container.bounds.size.width, ch = container.bounds.size.height;
        CGFloat k = MIN(2.0f, MAX(0.5f, st.frameRightScale));
        CGPoint ctr = CGPointMake(rr.origin.x + rr.size.width / 2.0f,
                                  rr.origin.y + rr.size.height / 2.0f);
        CGFloat rw = MIN(rr.size.width * k, cw), rh = MIN(rr.size.height * k, ch);
        CGRect rt = CGRectMake(ctr.x - rw / 2.0f + st.frameRightOffsetX,
                               ctr.y - rh / 2.0f + st.frameRightOffsetY, rw, rh);
        rt.origin.x = MIN(MAX(rt.origin.x, 0), cw - rt.size.width);
        rt.origin.y = MIN(MAX(rt.origin.y, 0), ch - rt.size.height);
        animRight.frame = rt;
        animRight.hidden = NO;
        animRight.opaque = NO;
        animRight.backgroundColor = [UIColor clearColor];
        animRight.layer.cornerRadius = MIN(rt.size.width, rt.size.height) * 0.22f;
        [container bringSubviewToFront:animRight];
        DIActivateFrameLayer(clipR, animRight, dirRight, fpsRight, MAX(rt.size.width, rt.size.height));
    }

    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (healed) {
        static NSTimeInterval sDILastHealLog = 0;
        if (now - sDILastHealLog > 5.0) {
            sDILastHealLog = now;
            DILog(@"frame layer healed (%@): anim=%@ album=%@ frames=%lu",
                  sfx, NSStringFromCGRect(anim.frame), [album class],
                  (unsigned long)clip.frames.count);
        }
    }
}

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
    // 按容器宽度判形态：<=258pt（125.33 最小 / 199.33 音乐岛）= 紧凑岛，
    // >258pt（407.33 长按大岛）= 展开岛。
    // 关键：两层背景常驻，各自持有独立播放器；形态变化只切 hidden + play/pause，
    // 不需要在岛布局动画里重建播放器，也不会出现两层共用同一个视频。
    DIIslandKind cur = DIKindForContainer(container);
    static DIIslandKind sDILastLoggedKind = (DIIslandKind)-1;
    if (cur != sDILastLoggedKind) {
        sDILastLoggedKind = cur;
        DILog(@"island kind -> %@ (w=%.2f, visible=%.2f, cutoff=%.2f, gesture=%d)",
              DISuffix(cur), container.bounds.size.width, DIVisibleWidth(container),
              DIExpandedMinWidth(), sDIUserExpanded);
    }
    BOOL any = st.enabled && [st hasAnyBackground];
    for (NSInteger k = DIIslandCompact; k <= DIIslandExpanded; k++) {
        DIIslandKind kind = (DIIslandKind)k;
        NSInteger tag = DIBGTagForKind(kind);
        UIView *custom = [container viewWithTag:tag];
        if (!custom) {
            custom = [[UIView alloc] initWithFrame:container.bounds];
            custom.tag = tag;
            custom.userInteractionEnabled = NO;
            custom.backgroundColor = [UIColor clearColor];
            custom.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            [container insertSubview:custom atIndex:0];
            [DIBackgroundViews() addObject:custom];
            DILog(@"background layer attached (%@) to %@ frame=%@",
                  DISuffix(kind), [container class], NSStringFromCGRect(container.frame));
        }
        custom.frame = container.bounds;
        DIApplyCorner(custom, container);
        DIIslandConfig *cfg = [st configForKind:kind];
        DIHostState *hs = DIHostStateFor(custom);
        hs.kind = kind;
        BOOL show = any && [cfg hasAnyBackground] && (kind == cur);
        custom.hidden = !show;
        if (show) [st applyToView:custom kind:kind];
        else [hs.player pause];
    }
    // 逐帧专辑图：跟随当前形态，把系统封面换成对应帧目录的循环动画。
    DIAttachFrameAnimation(container, cur);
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
    for (UIView *v in [DIBackgroundViews() copy]) {
        UIView *container = v.superview;
        if (container) DIAttachBackground(container);
    }
}

// 只复活逐帧层（不碰视频播放器），合并到下一个主循环，避免布局动画里同步重入。
static BOOL sDIFrameRefreshPending = NO;
static void DIFrameHealVisible(void) {
    for (UIView *v in [DIBackgroundViews() copy]) {
        UIView *container = v.superview;
        if (container) DIAttachFrameAnimation(container, DIKindForContainer(container));
    }
}
static void DIScheduleFrameRefresh(void) {
    if (sDIFrameRefreshPending) return;
    sDIFrameRefreshPending = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        sDIFrameRefreshPending = NO;
        DIFrameHealVisible();
    });
}

// 播放保活：无音轨 composition 已让播放器不碰音频会话，但锁屏/息屏、内存压力、
// 其它进程抢占解码资源仍可能把 AVPlayer 挂起（rate 归零且不会自动恢复），
// 表现为「灵动岛视频播放一会儿就暂停」。逐个岛容器检查并恢复，坏掉的 item 则重建。
static NSTimeInterval sDILastRebuild = 0;

static void DIKeepAliveTick(void) {
    // 设备上有进程周期性整体覆写 generalPasteboard，配置 string 会被冲掉，
    // 这里用共享文件里的小数据定时补回，避免面板改动丢失。
    DIEnsureGeneralConfig();
    DIState *st = [DIState shared];
    // 逐帧层保活：打开文件夹、切换前后台、系统重建岛内容时，容器不一定触发布局，
    // 但封面 alpha / 子视图层级会被系统改回去。定时把逐帧层压回去，1.5s 内自愈。
    if (st.enabled && st.frameEnabledCompact) DIFrameHealVisible();
    if (!st.enabled) return;
    for (UIView *v in [DIBackgroundViews() copy]) {
        if (v.hidden || !v.superview) continue;   // 只保活当前显示的那一层
        DIHostState *hs = DIHostStateFor(v);
        AVQueuePlayer *p = hs.player;
        if (!p || !hs.playerLayer) continue;
        DIIslandConfig *cfg = [st configForKind:hs.kind];
        if (![cfg hasVideoBackground]) continue;
        if (p.error || p.status == AVPlayerStatusFailed ||
            p.currentItem.status == AVPlayerItemStatusFailed) {
            NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
            if (now - sDILastRebuild > 5.0) {
                sDILastRebuild = now;
                hs.loadedVideoPath = nil;  // 触发 applyToView 异步重建播放器
                hs.loadedVideoToken = nil;
                DIRefreshVisible();
                DILog(@"video player rebuilt by keepAlive (%@)", DISuffix(hs.kind));
            }
            continue;
        }
        if (p.rate < 0.01) {
            [p play];
            DILog(@"video resumed by keepAlive (%@)", DISuffix(hs.kind));
        }
    }
}

#pragma mark - Hooks

// SpringBoard 专属 hook 收进独立 group，避免误注入其它进程。
%group DISpringBoard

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

- (void)setFrame:(CGRect)frame {
    %orig;
    DIAttachBackground(self);
}

- (void)setBounds:(CGRect)bounds {
    %orig;
    DIAttachBackground(self);
}

- (void)didMoveToWindow {
    %orig;
    if (self.window) DIAttachBackground(self);
    DIScheduleFrameRefresh();
}

// 系统往岛里加内容视图（切歌 / 打开文件夹 / 场景切换）时，新视图可能盖住逐帧层，
// 而且容器自身不触发 layoutSubviews，必须在这里安排一次异步复活。
- (void)didAddSubview:(UIView *)subview {
    %orig;
    if (subview.tag != kDIFrameTag && subview.tag != kDIFrameRightTag) DIScheduleFrameRefresh();
}

- (void)willRemoveSubview:(UIView *)subview {
    %orig;
    if (subview.tag == kDIFrameTag) {
        DIFrameClip *c = objc_getAssociatedObject(subview, &kDIFrameClipKey);
        [c stop];
    } else if (subview.tag == kDIFrameRightTag) {
        // 0.0.41：右侧层有自己的 clip，移除时一并停掉 displayLink。
        DIFrameClip *c = objc_getAssociatedObject(subview, &kDIFrameClipKey);
        [c stop];
        DIScheduleFrameRefresh();
    } else {
        DIScheduleFrameRefresh();
    }
}

- (void)didMoveToSuperview {
    %orig;
    DIScheduleFrameRefresh();
}

- (void)setHidden:(BOOL)hidden {
    %orig;
    if (!hidden) DIScheduleFrameRefresh();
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

// 形态快速检测：0.2s 粒度盯 container 可见宽度，展开岛收起动画一结束就立刻
// 切回紧凑岛（视频/背景/逐帧一起切），不再等 1.5s 的播放保活定时器。
// 逐帧层的 folder 自愈也借这个通道缩到 0.6s 一次。
static DIIslandKind sDIFastLastKind = (DIIslandKind)-1;
static NSTimeInterval sDIFastLastHeal = 0;
static void DIFrameFastTick(void) {
    DIState *st = [DIState shared];
    if (!st.enabled) return;
    UIView *container = nil;
    for (UIView *v in [DIBackgroundViews() copy]) {
        if (v.superview) { container = v.superview; break; }
    }
    if (!container) return;
    DIIslandKind cur = DIKindForContainer(container);
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (cur != sDIFastLastKind) {
        sDIFastLastKind = cur;
        sDIFastLastHeal = now;
        DIRefreshVisible();
        DILog(@"island fast switch -> %@ (visible=%.2f)", DISuffix(cur), DIVisibleWidth(container));
        return;
    }
    if (st.frameEnabledCompact && now - sDIFastLastHeal >= 0.6) {
        sDIFastLastHeal = now;
        DIFrameHealVisible();
    }
}

// 长按 / 拖拽展开手势：作为「展开岛」形态的额外信号。
// 只置标志、异步刷新，绝不在系统布局动画里同步重建播放器。
%hook SBSystemApertureLongPressGestureRecognizer
- (void)setState:(UIGestureRecognizerState)state {
    %orig;
    if (state == UIGestureRecognizerStateBegan || state == UIGestureRecognizerStateChanged) {
        if (!sDIUserExpanded) {
            sDIUserExpanded = YES;
            dispatch_async(dispatch_get_main_queue(), ^{ DIRefreshVisible(); });
        }
    } else if (state == UIGestureRecognizerStateEnded || state == UIGestureRecognizerStateCancelled ||
               state == UIGestureRecognizerStateFailed) {
        // 旧版在这里等 2 秒才清标志，导致收起后仍按展开岛配置跑整整 2 秒 ——
        // 这就是「返回紧凑岛逐帧图有延迟」的主要来源。现在立刻清，
        // 收起动画期间由 container 可见宽度继续判展开，动画结束由快速检测切回。
        sDIUserExpanded = NO;
        dispatch_async(dispatch_get_main_queue(), ^{ DIRefreshVisible(); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ DIRefreshVisible(); });
    }
}
%end

%hook SBSystemApertureResizeGestureRecognizer
- (void)setState:(UIGestureRecognizerState)state {
    %orig;
    if (state == UIGestureRecognizerStateBegan || state == UIGestureRecognizerStateChanged) {
        if (!sDIUserExpanded) {
            sDIUserExpanded = YES;
            dispatch_async(dispatch_get_main_queue(), ^{ DIRefreshVisible(); });
        }
    } else if (state == UIGestureRecognizerStateEnded || state == UIGestureRecognizerStateCancelled ||
               state == UIGestureRecognizerStateFailed) {
        sDIUserExpanded = NO;
        dispatch_async(dispatch_get_main_queue(), ^{ DIRefreshVisible(); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ DIRefreshVisible(); });
    }
}
%end

%end   // DISpringBoard

%ctor {
    %init(DISpringBoard);
    DILog(@"loaded");
    DIEnsureSharedDir();
    // 预建紧凑岛逐帧目录，用户把 PNG 序列丢进子文件夹即可在设置里选组。
    [[NSFileManager defaultManager] createDirectoryAtPath:DIFrameDir()
                           withIntermediateDirectories:YES attributes:nil error:nil];
    [DIState shared];
    int token = 0;
    notify_register_dispatch([kDINotifyName UTF8String], &token, dispatch_get_main_queue(), ^(int state) {
        DILog(@"config changed");
        DIState *st = [DIState shared];
        [st reload];
        DIRefreshVisible();
        DIKeepAliveTick();
        DIScheduleFrameRefresh();   // 紧凑岛微调滑块拖动后立即重排逐帧层
        DIEnsureGeneralConfig();
    });

    // 形态快速检测：展开岛 <-> 紧凑岛切换在 0.2s 内响应
    NSTimer *fast = [NSTimer timerWithTimeInterval:0.2 repeats:YES block:^(NSTimer *t) {
        DIFrameFastTick();
    }];
    [[NSRunLoop mainRunLoop] addTimer:fast forMode:NSRunLoopCommonModes];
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

    // 启动时补一次配置剪贴板（设备上 generalPasteboard 会被周期性覆写）。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ DIEnsureGeneralConfig(); });
}
