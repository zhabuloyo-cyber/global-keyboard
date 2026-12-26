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
//               / FrameEnabled{Compact,Expanded} / FrameFPS{Compact,Expanded}
//               / FrameSpeed{Compact,Expanded} (速度倍率，实际 fps = 帧率 × 倍率)
//               / FrameGroup{Compact,Expanded}
//               / Frame{Compact,Expand}{Scale,OffsetX,OffsetY} (逐帧图层位置微调)
//  逐帧专辑图：frames/紧凑岛/<组名>/、frames/展开岛/<组名>/，
//  每个子文件夹是一组 PNG 序列，按文件名循环播放；FrameGroup* 选组，缺省用第一组。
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

// 逐帧专辑图：frames/紧凑岛 与 frames/展开岛 下各有若干「子文件夹」，
// 每个子文件夹 = 一组 PNG 序列（例如 噜噜9/、DORO/、太空人/）。
// 插件按文件名顺序循环播放选中那一组，叠加在系统专辑封面位置代替它。
static NSString * const kDIFrameRoot = @"/var/mobile/Library/IslandBackground/frames";
static NSInteger const kDIFrameTag = 0x44494631; // 'DIF1' 逐帧动画层
// MediaRemoteUI 是沙盒进程，读不到 /var/mobile/Library 下的逐帧素材。
// SpringBoard 侧签发 sandbox extension token 放进配置剪贴板，远端 consume 后即可读目录；
// 万一 token 通道失效，SpringBoard 还会把缩放后的帧 PNG 打包成剪贴板 item 兜底。
static NSString * const kDIFrameBlobType = @"com.songpihuadan.islandbg.frames";
static NSString * const kDIRemoteStateType = @"com.songpihuadan.islandbg.remote";
static NSString * const kDIRemoteBundle  = @"com.apple.MediaRemoteUI";
// 0.0.23：generalPasteboard 会被设备上的其它进程周期性清空（实测 Telegram 文本覆盖），
// 配置/帧包/状态一律改走「共享文件 + Darwin 通知」，generalPasteboard 只作设置面板入口与兜底。
static NSString * const kDIRemoteAliveNotify = @"com.songpihuadan.islandbg.remote.alive";
static NSString * const kDISharedDirPath  = @"/var/mobile/Library/IslandBackground/shared";
static NSTimeInterval sDIRemoteAliveUntil = 0;   // 由远端心跳通知刷新
static BOOL DIRemoteReportedAlive(void);
static NSString * DIFrameDirForKind(DIIslandKind kind) {
    return [kDIFrameRoot stringByAppendingPathComponent:
            (kind == DIIslandExpanded) ? @"展开岛" : @"紧凑岛"];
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
// 当前生效的帧目录：优先 FrameGroup* 指定的子文件夹；没选/组不存在时用第一组；
// 一个子文件夹都没有时退回岛目录本身（兼容早期平铺 PNG 的旧结构）。
static NSString * DIFrameActiveDir(DIIslandKind kind, NSString *want) {
    NSString *root = DIFrameDirForKind(kind);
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
@property (nonatomic) BOOL frameEnabledCompact;      // 逐帧图代替专辑封面
@property (nonatomic) BOOL frameEnabledExpanded;
@property (nonatomic) NSInteger frameFPSCompact;
@property (nonatomic) NSInteger frameFPSExpanded;
// 0.0.30：逐帧图速度倍率，实际 fps = 帧率 × 倍率（两个岛各自独立）。
@property (nonatomic) CGFloat frameSpeedCompact;
@property (nonatomic) CGFloat frameSpeedExpanded;
@property (nonatomic, copy) NSString *frameGroupCompact;    // 子文件夹（组）名
@property (nonatomic, copy) NSString *frameGroupExpanded;
// 展开岛逐帧图位置微调：0.0.30 起在 MediaRemoteUI 远端 DIRemoteAttach 里
// 对真实封面 rect 生效（以封面中心为锚缩放 + 平移，再夹回 host.bounds）；
// SpringBoard 侧的旧 0.0.19 放大层仍然停用，避免叠出错位方块。
@property (nonatomic) CGFloat frameExpandScale;
@property (nonatomic) CGFloat frameExpandOffsetX;
@property (nonatomic) CGFloat frameExpandOffsetY;
// 0.0.28：紧凑岛逐帧图层的位置微调（面板三个滑块，目视对齐用）。
@property (nonatomic) CGFloat frameCompactScale;
@property (nonatomic) CGFloat frameCompactOffsetX;
@property (nonatomic) CGFloat frameCompactOffsetY;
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

// SpringBoard 与 MediaRemoteUI 都被注入同一个 dylib，路径视图一致；
// /var/mobile/Library/IslandBackground 是 777，进程内可直接读写。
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
static NSString * DISharedString(NSString *name) {
    NSData *d = DISharedData(name);
    return d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil;
}
static BOOL DIWriteSharedString(NSString *name, NSString *s) {
    return DIWriteSharedData(name, [s dataUsingEncoding:NSUTF8StringEncoding]);
}
// 用户复制的普通文本会顶掉 item 0，我们的配置 string 可能在第 N 个 item，
// 只看 pasteboard.string 会永远读不到、然后反复 addItems 让剪贴板膨胀。
static NSString * DIGeneralConfigString(void) {
    UIPasteboard *pb = [UIPasteboard generalPasteboard];
    // 0.0.34：配置 item 被周期覆写后，SpringBoard 与 MediaRemoteUI 都可能各自补回
    // 一份，items 里会短暂共存新旧两串。返回最后一份（最新补回的）才不会读到旧值，
    // 否则远端 DIState 永远停在旧缩放/偏移上，表现就是「滑块拖了没反应」。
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
// 0.0.29：切组后强制把剪贴板里的旧组帧包换成新 blob。
// MediaRemoteUI 沙盒读不到 shared/frames.bin，帧全靠这个 item；
// 只在 item 不存在时补回会让已有旧 item 永远不更新，正是「无法切换逐帧图」根因。
static void DIPublishGeneralFrameBlob(NSData *blob) {
    if (!blob) return;
    UIPasteboard *pb = [UIPasteboard generalPasteboard];
    NSMutableArray *items = [NSMutableArray array];
    for (NSDictionary *old in pb.items) {
        if (old[kDIFrameBlobType]) continue;      // 丢掉旧组帧包
        if (old.count) [items addObject:old];     // 保留配置 string / 状态 item
    }
    [items addObject:@{kDIFrameBlobType: blob}];
    pb.items = items;
    DILog(@"general pasteboard frame blob replaced (%lu bytes)", (unsigned long)blob.length);
}
// 帧包 item 被冲掉时用共享文件里的最新缓存补回；长度不同说明是旧组残留，直接替换。
static void DIEnsureGeneralFrameBlob(void) {
    NSData *blob = DISharedData(@"frames.bin");
    if (!blob) return;
    UIPasteboard *pb = [UIPasteboard generalPasteboard];
    BOOL hasBlob = NO, mismatch = NO;
    for (NSDictionary *item in pb.items) {
        id v = item[kDIFrameBlobType];
        if (![v isKindOfClass:[NSData class]]) continue;
        hasBlob = YES;
        mismatch = ([v length] != [blob length]);
        break;
    }
    if (hasBlob && !mismatch) return;      // 已是最新组，不写剪贴板
    // 0.0.34：拖动滑块连续发通知 + 剪贴板周期覆写时，若无节流会反复补发
    // 2.49MB 帧包（0.0.24 因此删过自愈 timer）。远端已有解码帧兜底，最多 3 秒补一次。
    static NSTimeInterval lastRestore = 0;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - lastRestore < 3.0) return;
    lastRestore = now;
    if (mismatch) { DIPublishGeneralFrameBlob(blob); return; }
    [pb addItems:@[@{kDIFrameBlobType: blob}]];
    DILog(@"general pasteboard frame blob restored (%lu bytes)", (unsigned long)blob.length);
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

    // 逐帧专辑图：紧凑岛 / 展开岛各自开关与帧率，默认关闭、12fps。
    v = DIConfigValue(cfg, file, @"FrameEnabledCompact");
    self.frameEnabledCompact = v ? [v boolValue] : NO;
    v = DIConfigValue(cfg, file, @"FrameEnabledExpanded");
    self.frameEnabledExpanded = v ? [v boolValue] : NO;
    v = DIConfigValue(cfg, file, @"FrameFPSCompact");
    self.frameFPSCompact = v ? MIN(30, MAX(5, [v integerValue])) : 12;
    v = DIConfigValue(cfg, file, @"FrameFPSExpanded");
    self.frameFPSExpanded = v ? MIN(30, MAX(5, [v integerValue])) : 12;
    // 0.0.30：速度倍率 0.25x~3.0x，默认 1.0（不改变原有帧率行为）。
    v = DIConfigValue(cfg, file, @"FrameSpeedCompact");
    self.frameSpeedCompact = v ? MIN(3.0, MAX(0.25, [v floatValue])) : 1.0f;
    v = DIConfigValue(cfg, file, @"FrameSpeedExpanded");
    self.frameSpeedExpanded = v ? MIN(3.0, MAX(0.25, [v floatValue])) : 1.0f;
    v = DIConfigValue(cfg, file, @"FrameGroupCompact");
    self.frameGroupCompact = [v isKindOfClass:[NSString class]] ? v : nil;
    v = DIConfigValue(cfg, file, @"FrameGroupExpanded");
    self.frameGroupExpanded = [v isKindOfClass:[NSString class]] ? v : nil;
    // 0.0.30：展开岛逐帧图大小 / 水平 / 垂直微调，与紧凑岛同量程，默认 1 倍不偏移。
    v = DIConfigValue(cfg, file, @"FrameExpandedScale");
    self.frameExpandScale = v ? MIN(2.0, MAX(0.5, [v floatValue])) : 1.0f;
    v = DIConfigValue(cfg, file, @"FrameExpandedOffsetX");
    self.frameExpandOffsetX = v ? MIN(80, MAX(-80, [v floatValue])) : 0.0f;
    v = DIConfigValue(cfg, file, @"FrameExpandedOffsetY");
    self.frameExpandOffsetY = v ? MIN(80, MAX(-80, [v floatValue])) : 0.0f;
    // 0.0.28：紧凑岛逐帧图大小 / 水平 / 垂直微调，默认 1 倍、不偏移。
    v = DIConfigValue(cfg, file, @"FrameCompactScale");
    self.frameCompactScale = v ? MIN(2.0, MAX(0.5, [v floatValue])) : 1.0f;
    v = DIConfigValue(cfg, file, @"FrameCompactOffsetX");
    self.frameCompactOffsetX = v ? MIN(80, MAX(-80, [v floatValue])) : 0.0f;
    v = DIConfigValue(cfg, file, @"FrameCompactOffsetY");
    self.frameCompactOffsetY = v ? MIN(80, MAX(-80, [v floatValue])) : 0.0f;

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
    DILog(@"frame album compact=%d fps=%ld(eff %ld) speed=%.2f group=%@ | expanded=%d fps=%ld(eff %ld) speed=%.2f group=%@",
          self.frameEnabledCompact, (long)self.frameFPSCompact,
          (long)DIEffectiveFPS(self.frameFPSCompact, self.frameSpeedCompact), self.frameSpeedCompact,
          self.frameGroupCompact ?: @"(auto)",
          self.frameEnabledExpanded, (long)self.frameFPSExpanded,
          (long)DIEffectiveFPS(self.frameFPSExpanded, self.frameSpeedExpanded), self.frameSpeedExpanded,
          self.frameGroupExpanded ?: @"(auto)");
    DILog(@"frame adjust compact[k=%.2f x=%.1f y=%.1f] expanded[k=%.2f x=%.1f y=%.1f]",
          self.frameCompactScale, self.frameCompactOffsetX, self.frameCompactOffsetY,
          self.frameExpandScale, self.frameExpandOffsetX, self.frameExpandOffsetY);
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
@property (nonatomic) NSUInteger stride;       // 帧包解码时的抽帧步长（1=不抽）
@property (nonatomic, strong) NSArray<UIImage *> *frames;
@property (nonatomic) NSInteger index;
@property (nonatomic, strong) CADisplayLink *link;
@property (nonatomic) NSTimeInterval lastStamp;
@property (nonatomic) NSInteger loadSeq;
@property (nonatomic) NSTimeInterval lastLoadTime;
@property (nonatomic) NSTimeInterval reapSince;    // 0.0.35：层级临时重建的宽限起点
- (void)loadAsync:(CGFloat)maxSide;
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
    dispatch_once(&once, ^{ c = [NSCache new]; c.countLimit = 3; });
    return c;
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

// 0.0.33：把「期望播放速度」折算成 ≤30 次/秒的主线程刷新 + 跳帧步长。
// 高倍速不再拉高 CADisplayLink 的图像赋值频率（原来 58 次/秒全是主线程同步解码），
// 而是每次刷新前进若干帧 —— 即用户说的「抽帧」，速度不变、负载减半。
static void DIConfigureClipPlayback(DIFrameClip *clip, CGFloat sourceFPS, NSUInteger stride) {
    NSUInteger st = MAX((NSUInteger)1, stride);
    CGFloat eff = MAX(0.25f, sourceFPS / (CGFloat)st);  // 抽帧后数组帧/秒
    if (!isfinite(eff)) eff = 30.0f;
    CGFloat refresh = MIN(30.0f, MAX(1.0f, eff));
    CGFloat step = eff / refresh;
    // 0.0.34：attach 每 0.2s 甚至每个 layout hook 都会调这里，无条件清零 stepCarry
    // 会把小数步长累积永远打断（例 2.9 帧/次退化成 2 帧/次），播放速度忽快忽慢。
    // 只有播放参数真正变化时才复位。
    BOOL changed = (clip.stride != st || fabs(clip.fps - refresh) > 0.01 ||
                    fabs(clip.frameStep - step) > 0.001);
    clip.stride = st;
    clip.fps = refresh;
    clip.frameStep = step;
    if (changed || !isfinite(clip.stepCarry)) clip.stepCarry = 0;
}

@implementation DIFrameClip
- (void)loadAsync:(CGFloat)maxSide {
    NSString *key = DIFrameCacheKey(self.dir, self.signature, maxSide);
    NSArray *cached = [DIFrameCache() objectForKey:key];
    if (cached.count) {
        self.loadSeq++;               // 作废可能还在跑的后台解码
        self.frames = cached;
        self.index = 0;
        self.lastStamp = 0;           // 下一帧立即刷新，不等一个 fps 间隔
        if (self.animView) ((UIImageView *)self.animView).image = cached[0];
        DILog(@"frame sequence cache hit %@: %lu frames", self.dir, (unsigned long)cached.count);
        return;
    }
    NSArray *paths = DIFramePaths(self.dir);
    if (paths.count == 0) { self.frames = nil; return; }
    NSInteger seq = ++self.loadSeq;
    __weak DIFrameClip *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSMutableArray *imgs = [NSMutableArray arrayWithCapacity:paths.count];
        for (NSString *p in paths) {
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
            if (imgs.count && c.animView) ((UIImageView *)c.animView).image = imgs[0];
            DILog(@"frame sequence loaded %@: %lu frames fps=%.1f", c.dir,
                  (unsigned long)imgs.count, c.fps);
        });
    });
}
- (void)tick:(CADisplayLink *)link {
    NSUInteger n = self.frames.count;
    if (n == 0 || !self.animView || self.animView.hidden || !self.animView.superview) return;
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
    ((UIImageView *)self.animView).image = self.frames[self.index];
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
        if (v.tag == kDIFrameTag) continue;   // 跳过我们自己叠加的逐帧层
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
                    // 还有一个 accessory，压它会把波形/状态图标一起弄没。
                    // 语义明确的封面都压；裸 UIImageView（可能是小图标）额外要求
                    // 落在左侧且够大；任何候选尺寸不得超过半个岛宽，避免压掉整个内容区。
                    BOOL leftSide = (r.origin.x <= cw * 0.75 && r.origin.x >= -cw * 0.6);
                    BOOL saneSize = (r.size.width <= 200 && r.size.height <= 200);
                    // 展开态大封面常挂在 container 之外的兄弟分支（inside=NO），
                    // 旧版对裸 UIImageView 额外要求 inside，导致大封面漏压、系统封面残留。
                    BOOL hide = leftSide && saneSize &&
                                ((score >= 2) || (score == 1 && area >= 100) ||
                                 (isSquareImage && area >= 400));
                    [out addObject:@{@"v": v, @"r": [NSValue valueWithCGRect:r],
                                     @"score": @(score), @"inside": @(inside),
                                     @"hide": @(hide), @"area": @(area)}];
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
    // 远端 MediaRemoteUI 已接管展开态大封面时，SpringBoard 侧这层（0.0.19 的放大/偏移）
    // 只会叠出一个错位的方块，直接停用；远端没上报就继续保留旧逻辑兜底。
    if (cur == DIIslandExpanded && DIRemoteReportedAlive()) {
        UIView *a = [container viewWithTag:kDIFrameTag];
        DIFrameClip *c = a ? objc_getAssociatedObject(a, &kDIFrameClipKey) : nil;
        if (c) { [c stop]; [c restoreAlbum]; c.albumView = nil; c.frames = nil; }
        if (a) { a.hidden = YES; a.frame = DIFallbackAlbumFrame(container, cur); }
        return;
    }
    DIState *st = [DIState shared];
    NSString *sfx = DISuffix(cur);
    BOOL enabled = st.enabled && (cur == DIIslandExpanded ? st.frameEnabledExpanded : st.frameEnabledCompact);
    // 0.0.30：帧率 × 速度倍率，紧凑/展开各自独立。
    NSInteger fps = (cur == DIIslandExpanded)
        ? DIEffectiveFPS(st.frameFPSExpanded, st.frameSpeedExpanded)
        : DIEffectiveFPS(st.frameFPSCompact, st.frameSpeedCompact);
    NSString *want = (cur == DIIslandExpanded) ? st.frameGroupExpanded : st.frameGroupCompact;
    NSString *dir = DIFrameActiveDir(cur, want);
    UIView *anim = [container viewWithTag:kDIFrameTag];
    BOOL healed = NO;
    // 系统若把逐帧层挪到别处/移除后又被 viewWithTag 找到，重新挂回容器。
    if (anim && anim.superview != container) {
        [container addSubview:anim];
        healed = YES;
    }
    DIFrameClip *clip = anim ? objc_getAssociatedObject(anim, &kDIFrameClipKey) : nil;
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
        if (anim) anim.frame = DIFallbackAlbumFrame(container, cur);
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
    // 展开岛里可能有多个封面（小 portal + 大 artwork），全部隐藏，避免漏掉一个。
    NSMutableArray<UIView *> *hideViews = [NSMutableArray array];
    for (NSDictionary *info in infos) {
        if (hideViews.count >= 8) break;
        if (![info[@"hide"] boolValue]) continue;
        if (cur == DIIslandCompact && ![info[@"inside"] boolValue]) continue;
        UIView *v = info[@"v"];
        if (v && ![hideViews containsObject:v]) [hideViews addObject:v];
    }
    if (primary && album && ![hideViews containsObject:album]) [hideViews addObject:album];

    if (!enabled) {
        if (clip) { [clip stop]; [clip restoreAlbum]; clip.albumView = nil; }
        // 保留视图但把坐标复位，下次打开紧凑逐帧时不会从上一种形态的位置冒出来。
        if (anim) { anim.hidden = YES; anim.frame = DIFallbackAlbumFrame(container, cur); }
        return;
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
    // 0.0.26：紧凑态真封面由 MediaRemoteUI 跨进程渲染，SpringBoard 侧拿不到坐标，
    // 任何落在岛外的换算结果都只会造成错位，一律退回岛左侧兜底框。
    if (!valid || (cur == DIIslandCompact && !inside)) {
        r = DIFallbackAlbumFrame(container, cur);
        inside = NO;
    }
    // 展开岛实测（container 407x196）：UIView 层级里只有 26x22 的紧凑态小 portal，
    // 三个 _SAUIProvidedViewContainerView 都被系统设成 alpha=0，展开态封面由
    // _UIScenePresentationView → _UIContextLayerHostView 的 CALayerHost 整块跨进程渲染，
    // SpringBoard 侧既压不到、也拿不到封面子 layer 的坐标。
    // 0.0.23：展开态大封面由 MediaRemoteUI 远端接管，0.0.19 的放大/偏移三个参数
    // 彻底停用。用户曾把 FrameExpandedScale 调到 2.89，会叠出 75x75 错位方块；
    // 这里即便远端心跳暂时没到，也只用原始封面 rect，绝不再放大或平移。
    // 0.0.28：紧凑岛逐帧图大小 / 水平 / 垂直微调（面板三滑块）。
    // 以封面 rect 中心为锚缩放后平移，再夹回 container.bounds，避免调出岛外。
    if (cur == DIIslandCompact) {
        CGFloat k = MIN(2.0f, MAX(0.5f, st.frameCompactScale));
        CGPoint ctr = CGPointMake(r.origin.x + r.size.width / 2.0f,
                                  r.origin.y + r.size.height / 2.0f);
        CGFloat w = r.size.width * k, h = r.size.height * k;
        CGRect t = CGRectMake(ctr.x - w / 2.0f + st.frameCompactOffsetX,
                              ctr.y - h / 2.0f + st.frameCompactOffsetY, w, h);
        CGFloat cw = container.bounds.size.width, ch = container.bounds.size.height;
        // 0.0.34：滑块量程 ±80，严格夹回 [0, cw-w] 会把所有向左/向上（负值）
        // 拖动吃掉，实测 OffsetX=-27.4 被夹成 0，表现就是「无法移动位置」。
        // 放宽到最多 80pt 越界（岛的圆角会自然裁掉超出部分），仍远小于
        // 0.0.26 修过的 -138 错位。
        CGFloat slack = 80.0f;
        if (t.size.width <= cw) t.origin.x = MIN(MAX(t.origin.x, -slack), cw - t.size.width + slack);
        if (t.size.height <= ch) t.origin.y = MIN(MAX(t.origin.y, -slack), ch - t.size.height + slack);
        r = t;
    }
    anim.frame = r;
    anim.hidden = NO;
    anim.opaque = NO;
    anim.backgroundColor = [UIColor clearColor];   // 不加黑底：逐帧 PNG 自身不透明即可盖住封面
    [container bringSubviewToFront:anim];   // 系统后加的内容视图不能盖住逐帧层
    CGFloat cr = (inside && album) ? album.layer.cornerRadius : 0;
    anim.layer.cornerRadius = (cr > 0) ? cr : MIN(r.size.width, r.size.height) * 0.22f;

    NSString *sig = DIFrameSignatureCached(dir);
    DIConfigureClipPlayback(clip, (CGFloat)fps, 1);   // 本地目录帧已由 DIFrameThumb 预解码
    CGFloat side = MIN(240.0, MAX(66.0, MAX(r.size.width, r.size.height) * 3.0));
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
    // 0.0.34：设备上有进程周期性整体覆写 generalPasteboard，配置 string 会被冲掉，
    // 导致 MediaRemoteUI 读不到最新面板值、两边 DIState 不一致。这里用小数据
    // 定时补回（不像 2.49MB 帧包那样空转），远端 0.2s tick 即可读到。
    DIEnsureGeneralConfig();
    DIState *st = [DIState shared];
    // 逐帧层保活：打开文件夹、切换前后台、系统重建岛内容时，容器不一定触发布局，
    // 但封面 alpha / 子视图层级会被系统改回去。定时把逐帧层压回去，1.5s 内自愈。
    if (st.enabled && (st.frameEnabledCompact || st.frameEnabledExpanded)) DIFrameHealVisible();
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

// 0.0.20：把 SpringBoard 专属 hook 收进独立 group。
// 同一个 dylib 也会注入 com.apple.MediaRemoteUI（跨进程封面的生产端），
// 那边不能 hook SpringBoard 的类，也不能跑视频/背景/保活逻辑。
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
    if (subview.tag != kDIFrameTag) DIScheduleFrameRefresh();
}

- (void)willRemoveSubview:(UIView *)subview {
    %orig;
    if (subview.tag == kDIFrameTag) {
        DIFrameClip *c = objc_getAssociatedObject(subview, &kDIFrameClipKey);
        [c stop];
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
    if ((st.frameEnabledCompact || st.frameEnabledExpanded) && now - sDIFastLastHeal >= 0.6) {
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

#pragma mark - MediaRemoteUI：跨进程封面的生产端（0.0.20）

// 展开岛真正的专辑封面由 com.apple.MediaRemoteUI 进程渲染，SpringBoard 侧只有
// 一整块 CALayerHost（实测 407.33x488.8），既压不到 alpha 也拿不到坐标。
// 0.0.20 起把逐帧层放到内容生产端：直接 hook MRU* 视图，用 artworkView 的
// frame 定位，压掉它的 alpha，再叠自己的逐帧 UIImageView —— 天然精确对齐。
static BOOL DIInRemoteUI(void) {
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
    if ([bid isEqualToString:kDIRemoteBundle]) return YES;
    // 有些系统 UI 守护进程 mainBundle 取不到 bundle id，用进程名兜底。
    return [[[NSProcessInfo processInfo] processName] isEqualToString:@"MediaRemoteUI"];
}

// 0.0.23：远端心跳用 Darwin 通知，状态写共享文件，不再依赖 generalPasteboard。
static void DIRemoteHeartbeat(void) {
    notify_post([kDIRemoteAliveNotify UTF8String]);
}
static BOOL DIRemoteReportedAlive(void) {
    if ([NSDate timeIntervalSinceReferenceDate] < sDIRemoteAliveUntil) return YES;
    // 共享文件兜底：远端至少注入过（心跳还没到 / 通知丢失时不至于误判）
    NSString *s = DISharedString(@"remote.txt");
    return s.length > 0;
}
static NSString *sDIRemoteLastStatus = nil;
// 0.0.24：设备上有进程周期性整体覆写 generalPasteboard，状态 item 会被冲掉。
// 远端 1 秒 tick 会用最近一次状态把它补回，保证主机侧探针随时能读。
static void DIRemoteEnsureStatusItem(void) {
    if (!sDIRemoteLastStatus) return;
    UIPasteboard *pb = [UIPasteboard generalPasteboard];
    for (NSDictionary *item in pb.items)
        if (item[kDIRemoteStateType]) return;
    [pb addItems:@[@{kDIRemoteStateType: sDIRemoteLastStatus}]];
}
static void DIRemoteWriteStatus(NSString *s) {
    sDIRemoteLastStatus = [s copy];
    DIWriteSharedString(@"remote.txt", s);
    DIRemoteEnsureStatusItem();
}
static void DIRemoteReportLoaded(void) {
    DIRemoteWriteStatus(@"LOADED");
    DIRemoteHeartbeat();
    DILog(@"remote process loaded (shared file + heartbeat)");
}
// 0.0.24 诊断增强：把 content/host 的真实几何与 transform 一起带出来，
// 便于判断「逐帧铺满整岛」是 frame 变大还是父视图 transform 连带放大。
// 0.0.27 延迟诊断：展开首次满足可见 → 首帧图像落屏的毫秒数。
static NSTimeInterval sDIRemoteFirstVisible = 0;
static NSTimeInterval sDIRemoteFirstFrameAt = 0;
static void DIRemoteReport(UIView *host, UIView *content, CGRect animRect, NSUInteger frames, NSString *extra) {
    static NSString *last = nil;
    CGRect win = content ? [content convertRect:content.bounds toView:nil] : CGRectZero;
    NSString *lat = (sDIRemoteFirstFrameAt > 0 && sDIRemoteFirstVisible > 0)
        ? [NSString stringWithFormat:@"|first=%.0fms",
           (sDIRemoteFirstFrameAt - sDIRemoteFirstVisible) * 1000.0]
        : @"|first=n/a";
    NSString *s = [NSString stringWithFormat:
        @"OK|%@|%@|anim=%@|content=%@|host=%@|tf=%@|win=%@%@|%lu%@",
        [host class], [content class],
        NSStringFromCGRect(animRect),
        content ? NSStringFromCGRect(content.frame) : @"nil",
        NSStringFromCGRect(host.bounds),
        NSStringFromCGAffineTransform(host.transform),
        NSStringFromCGRect(win),
        lat,
        (unsigned long)frames, extra ?: @""];
    if ([s isEqualToString:last]) return;
    last = [s copy];
    DIRemoteWriteStatus(s);
    DIRemoteHeartbeat();
    DILog(@"remote status reported %@", s);
}
static CGFloat const kDIRemoteMinSide = 34.0f;   // 只接手展开态大封面，紧凑态小 portal 仍由 SpringBoard 侧负责
// 0.0.24：展开动画期间 artworkView / 容器会被放大到接近整块岛，
// 直接 anim.frame = content.frame 会让逐帧层跟着铺满整个岛（用户实机反馈）。
// 逐帧层只做「专辑封面替身」，边长必须锁在受控范围内。
static CGFloat const kDIRemoteMaxSide = 140.0f;

static NSDictionary * DIRemoteConfig(void) {
    NSData *d = DISharedData(@"config.json");
    if (!d) {
        NSString *raw = DIGeneralConfigString();
        if ([raw hasPrefix:kDIPrefix])
            d = [[raw substringFromIndex:kDIPrefix.length] dataUsingEncoding:NSUTF8StringEncoding];
    }
    if (!d) return nil;
    NSDictionary *c = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    return [c isKindOfClass:[NSDictionary class]] ? c : nil;
}

// SpringBoard 侧：给素材目录签发 sandbox extension，token 写进共享配置。
static void DIPublishFrameSandboxToken(void) {
    typedef char *(*IssueFn)(const char *, const char *, uint32_t);
    IssueFn issue = (IssueFn)dlsym(RTLD_DEFAULT, "sandbox_extension_issue_file");
    if (!issue) return;
    char *tok = issue("com.apple.app-sandbox.read", [kDIFrameRoot fileSystemRepresentation], 0);
    if (!tok) return;
    NSString *token = [NSString stringWithUTF8String:tok] ?: @"";
    free(tok);
    NSData *base = DISharedData(@"config.json") ?: [NSData dataWithContentsOfFile:DICachePath()];
    NSMutableDictionary *c = base ? [NSJSONSerialization JSONObjectWithData:base
        options:NSJSONReadingMutableContainers error:nil] : nil;
    if (![c isKindOfClass:[NSMutableDictionary class]]) return;
    if ([c[@"SbxToken"] isEqualToString:token]) return;
    c[@"SbxToken"] = token;
    NSData *d = [NSJSONSerialization dataWithJSONObject:c options:0 error:nil];
    if (d) DIWriteSharedData(@"config.json", d);
    DILog(@"frame sandbox token published (%lu chars)", (unsigned long)token.length);
}

// 0.0.23 主通道：SpringBoard 把展开岛组的帧缩到 96px 打包写进共享文件 frames.bin，
// generalPasteboard 只作为「远端读不到文件」时的兜底（用 addItems 追加，绝不清空用户内容）。
static void DIPublishFrameBlob(void) {
    DIState *st = [DIState shared];
    NSString *dir = DIFrameActiveDir(DIIslandExpanded, st.frameGroupExpanded);
    NSArray *paths = DIFramePaths(dir);
    if (paths.count == 0) return;
    static NSString *lastSig = nil;
    NSString *sig = [NSString stringWithFormat:@"%@|%@", dir, DIFrameSignatureCached(dir) ?: @""];
    if ([sig isEqualToString:lastSig] && DISharedData(@"frames.bin")) {
        DIEnsureGeneralFrameBlob();
        return;
    }
    lastSig = [sig copy];
    // 缩略解码放后台，避免主线程卡住岛布局动画；文件与剪贴板写入回主线程。
    NSArray *snapshot = [paths copy];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSMutableData *blob = [NSMutableData data];
        uint32_t n = (uint32_t)MIN(snapshot.count, 2000);
        [blob appendBytes:&n length:4];
        for (NSUInteger i = 0; i < n; i++) {
            UIImage *im = DIFrameThumb(snapshot[i], 96.0);
            NSData *png = im ? UIImagePNGRepresentation(im) : nil;
            uint32_t len = (uint32_t)MIN(png.length, 1u << 20);
            [blob appendBytes:&len length:4];
            if (len) [blob appendData:png];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            DIWriteSharedData(@"frames.bin", blob);
            DIEnsureGeneralConfig();
            DIPublishGeneralFrameBlob(blob);   // 0.0.29：切组必须替换旧 item
            DILog(@"frame blob published (shared file) %lu frames %lu bytes",
                  (unsigned long)n, (unsigned long)blob.length);
        });
    });
}

// 0.0.33：最多解码 120 帧，超出部分按 stride 抽帧；解码在后台线程做。
static NSUInteger const kDIFrameMaxDecoded = 120;

// 强制把 PNG 解码成 bitmap-backed UIImage。UIImage imageWithData: 是惰性解码，
// 真正解码发生在主线程把 image 赋给 imageView 时 —— 198 张 PNG 在 CADisplayLink
// 里逐张同步解码，正是「展开岛逐帧图卡顿」的主因。
static UIImage * DIDecodeImageNow(NSData *d) {
    UIImage *src = [UIImage imageWithData:d];
    if (!src) return nil;
    CGImageRef cg = src.CGImage;
    if (!cg) return src;
    size_t w = CGImageGetWidth(cg), h = CGImageGetHeight(cg);
    if (w == 0 || h == 0) return src;
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(w, h), NO, 1.0);
    [src drawInRect:CGRectMake(0, 0, w, h)];
    UIImage *out = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return out ?: src;
}

static NSArray<UIImage *> * DIRemoteDecodeBlob(NSData *blob, NSUInteger *outStride) {
    if (!blob) return nil;
    const uint8_t *base = (const uint8_t *)blob.bytes, *p = base;
    NSUInteger L = blob.length;
    if (L < 4) return nil;
    uint32_t n; memcpy(&n, p, 4); p += 4;
    if (n > 2000) return nil;
    // 抽帧：DORO 241 帧 / 玻璃方块 198 帧，只解 120 帧以内，
    // 播放时按 stride 补偿帧率，动画总时长保持不变。
    NSUInteger stride = (n > kDIFrameMaxDecoded)
        ? (NSUInteger)ceil((double)n / (double)kDIFrameMaxDecoded) : 1;
    if (outStride) *outStride = stride;
    NSMutableArray *imgs = [NSMutableArray arrayWithCapacity:n / stride + 1];
    for (uint32_t i = 0; i < n; i++) {
        if ((NSUInteger)(p - base) + 4 > L) break;
        uint32_t len; memcpy(&len, p, 4); p += 4;
        if (len == 0 || (NSUInteger)(p - base) + len > L) break;
        if (i % stride == 0) {
            NSData *d = [NSData dataWithBytesNoCopy:(void *)p length:len freeWhenDone:NO];
            UIImage *im = DIDecodeImageNow(d);
            if (im) [imgs addObject:im];
        }
        p += len;
    }
    return imgs;
}

// 0.0.29：MediaRemoteUI 沙盒实测读不到 shared/frames.bin（探针 dirs/framesBin 均为 -1），
// 帧包实际走 generalPasteboard 的 blob item。统一取数入口，优先共享文件、回退剪贴板。
static NSData * DIRemoteBlobData(void) {
    NSData *blob = DISharedData(@"frames.bin");
    if (blob) return blob;
    for (NSDictionary *item in [UIPasteboard generalPasteboard].items) {
        id v = item[kDIFrameBlobType];
        if ([v isKindOfClass:[NSData class]]) return v;
    }
    return nil;
}
// 帧包变化签名（长度 + 首 32 字节）。SpringBoard 的 DIPublishFrameBlob 是后台异步
// 解码再写 item，Darwin 通知到达时远端读到的往往还是旧组 blob；0.0.28 用文件属性
// 作签名在远端恒为 nil，改成基于实际取到的 blob 才能检测切组。
static NSString * DIFrameBlobSignature(void) {
    NSData *blob = DIRemoteBlobData();
    if (!blob) return nil;
    const uint8_t *p = (const uint8_t *)blob.bytes;
    NSUInteger n = MIN((NSUInteger)32, blob.length);
    NSMutableString *s = [NSMutableString stringWithFormat:@"%lu:", (unsigned long)blob.length];
    for (NSUInteger i = 0; i < n; i++) [s appendFormat:@"%02x", p[i]];
    return s;
}
// 0.0.27：进程注入时就在后台把 frames.bin 解码好，展开瞬间同步取用。
static NSArray<UIImage *> *sDIRemotePreloaded = nil;
static NSUInteger sDIRemotePreloadedLen = 0;
static NSUInteger sDIRemotePreloadedStride = 1;   // 0.0.33：解码抽帧步长，用于补偿播放速度
static NSString *sDIRemoteBlobSig = nil;
// 0.0.34：后台解码在途标志 + 最后一份可用帧序列。
// 设备上有进程周期性整体覆写 generalPasteboard，帧包 item 会瞬时消失；
// 旧逻辑此时把 clip.frames 清空、又解不到新包，动画直接冻结（用户说的「卡死」）。
static BOOL sDIRemotePreloading = NO;
static NSArray<UIImage *> *sDIRemoteLastGoodFrames = nil;
// 0.0.30：MediaRemoteUI 空闲时会被系统挂起，Darwin 通知常常丢失，
// 面板里改的展开岛参数（缩放/偏移/速度）在远端 DIState 里一直是旧值。
// tick 唤醒时比对剪贴板配置签名，变化就 reload，保证展开瞬间参数已生效。
static NSString *sDIRemoteConfigRaw = nil;
// 0.0.34：剪贴板被周期覆写冲掉配置串后，MediaRemoteUI 沙盒读不到 shared/config.json，
// 两边 DIState 会各自回退到进程私有缓存，出现「面板改了缩放但远端还是旧值」。
// 远端用最近一次有效配置串把 item 补回去（addItems 不覆盖用户内容）。
static void DIRemoteEnsureConfigItem(void) {
    if (DIGeneralConfigString()) return;
    NSString *raw = sDIRemoteConfigRaw;
    if (![raw hasPrefix:kDIPrefix]) return;
    [[UIPasteboard generalPasteboard] addItems:@[@{@"public.utf8-plain-text": raw}]];
}
static void DIRemoteCheckConfig(void) {
    NSString *raw = DIGeneralConfigString();
    if (!raw) {                            // 剪贴板被周期覆写时保持上次配置并补回
        DIRemoteEnsureConfigItem();
        return;
    }
    // NSString 的 hash 对长字符串只采样部分字符，1.5 -> 1.2 这类等长改动会漏检，
    // 必须整串比较，否则面板拖动后远端 DIState 一直是旧值。
    if (sDIRemoteConfigRaw && [raw isEqualToString:sDIRemoteConfigRaw]) return;
    sDIRemoteConfigRaw = [raw copy];
    [[DIState shared] reload];
    DILog(@"remote config changed, DIState reloaded (%lu bytes)", (unsigned long)raw.length);
}
static void DIRemoteTick(void);
static void DIRemotePreloadFrames(void) {
    if (sDIRemotePreloading) return;      // 同一时刻只排一个解码任务
    NSData *blob = DIRemoteBlobData();
    if (!blob) return;                    // 帧包被瞬时冲掉：保留已有帧，不清缓存
    NSString *sig = DIFrameBlobSignature();
    NSUInteger len = blob.length;
    if (sDIRemotePreloaded && sDIRemotePreloadedLen == len &&
        sig && [sig isEqualToString:sDIRemoteBlobSig]) return;
    sDIRemoteBlobSig = [sig copy];   // 同步记录，异步解码期间文件再变也能被 tick 发现
    sDIRemotePreloading = YES;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSUInteger stride = 1;
        NSArray *imgs = DIRemoteDecodeBlob(blob, &stride);
        dispatch_async(dispatch_get_main_queue(), ^{
            sDIRemotePreloading = NO;
            if (imgs.count) {
                sDIRemotePreloaded = imgs;
                sDIRemoteLastGoodFrames = imgs;   // 永久兜底：剪贴板再被冲掉也有帧可播
                sDIRemotePreloadedLen = len;
                sDIRemotePreloadedStride = MAX((NSUInteger)1, stride);
            }
            DILog(@"remote frames preloaded %lu frames (stride %lu) %lu bytes sig=%@",
                  (unsigned long)imgs.count, (unsigned long)sDIRemotePreloadedStride,
                  (unsigned long)len, sDIRemoteBlobSig);
            DIRemoteTick();   // 预热完成立刻给 clip 补帧，不等下一轮 0.2s
        });
    });
}
static NSArray<UIImage *> * DIRemoteFramesFromPasteboard(void) {
    NSString *sig = DIFrameBlobSignature();
    // 命中缓存前必须校验当前 blob 签名，否则切组后永远返回旧组帧。
    if (sDIRemotePreloaded.count && sig && [sig isEqualToString:sDIRemoteBlobSig])
        return sDIRemotePreloaded;
    // 0.0.33：绝不在主线程同步解码整包 PNG（原来这里会卡住展开动画）。
    // 交给后台预热，完成回调会 DIRemoteTick 立即补帧。
    DIRemotePreloadFrames();
    // 0.0.34：帧包被周期覆写瞬时读不到时，绝不能返回 nil —— 那会让 clip.frames
    // 变空、CADisplayLink 空转，画面冻结在最后一帧。先继续播最后一份有效序列。
    if (sDIRemotePreloaded.count) return sDIRemotePreloaded;
    if (sDIRemoteLastGoodFrames.count) return sDIRemoteLastGoodFrames;
    return nil;
}

static void DIConsumeFrameSandboxToken(void) {
    NSString *token = DIRemoteConfig()[@"SbxToken"];
    if (![token isKindOfClass:[NSString class]] || token.length == 0) return;
    typedef int (*ConsumeFn)(const char *);
    ConsumeFn consume = (ConsumeFn)dlsym(RTLD_DEFAULT, "sandbox_extension_consume");
    if (!consume) return;
    DILog(@"frame sandbox token consumed handle=%d", consume([token UTF8String]));
}

// 在远端 MRU 视图上叠逐帧层：定位直接用 artworkView.frame，不需要猜坐标。
// 0.0.34：重入保护。6 个 layout/frame/hidden hook 都会调 attach，而 attach 里的
// bringSubviewToFront / anim.frame 赋值又可能触发 host 重新布局，展开动画期间
// 高频递归会把主线程压死（用户说的「卡死」另一来源）。
static BOOL sDIRemoteAttachBusy = NO;
static void DIRemoteAttachInner(UIView *host);
static void DIRemoteAttach(UIView *host) {
    if (!host || sDIRemoteAttachBusy) return;
    sDIRemoteAttachBusy = YES;
    @try { DIRemoteAttachInner(host); }
    @finally { sDIRemoteAttachBusy = NO; }
}
static CGRect sDIRemoteLastGoodRect = CGRectZero;
static void DIRemoteAttachInner(UIView *host) {
    DIState *st = [DIState shared];
    BOOL on = st.enabled && st.frameEnabledExpanded;
    UIView *anim = [host viewWithTag:kDIFrameTag];
    DIFrameClip *clip = anim ? objc_getAssociatedObject(anim, &kDIFrameClipKey) : nil;

    UIView *content = nil;
    // 0.0.25：展开态真实封面是 MRUActivityNowPlayingView 的 artworkViews 数组
    // （实测返回 2 个 MRUActivityArtworkView，第一个 66x66 在左侧 accessory 里）。
    // 旧代码只找 artworkView 单选，取不到就退回 host.bounds(407.33x196)，
    // 正是「逐帧变大覆盖整个岛」的根因。
    if ([host respondsToSelector:@selector(artworkViews)]) {
        id arr = ((id (*)(id, SEL))objc_msgSend)(host, @selector(artworkViews));
        if ([arr isKindOfClass:[NSArray class]]) {
            for (UIView *v in (NSArray *)arr) {
                if (![v isKindOfClass:[UIView class]] || v.tag == kDIFrameTag) continue;
                if (MIN(v.bounds.size.width, v.bounds.size.height) >= kDIRemoteMinSide) {
                    content = v; break;
                }
            }
        }
    }
    if (!content && [host respondsToSelector:@selector(artworkView)]) {
        UIView *v = ((UIView *(*)(id, SEL))objc_msgSend)(host, @selector(artworkView));
        if ([v isKindOfClass:[UIView class]]) content = v;
    }
    if (!content) {
        for (UIView *v in host.subviews) {
            if (v.tag != kDIFrameTag && [v isKindOfClass:[UIImageView class]]) { content = v; break; }
        }
    }
    // 0.0.24：绝不退回 host.bounds。0.0.25：把封面 bounds 转换到 host 坐标系，
    // accessory/父视图层级与 transform 都自动处理，anim 仍挂在 host 上。
    CGRect src = content ? [content convertRect:content.bounds toView:host] : CGRectZero;
    BOOL big = (src.size.width >= kDIRemoteMinSide && src.size.height >= kDIRemoteMinSide);
    // 0.0.26：收起成紧凑岛后，展开态 window 会隐藏/缩回小尺寸。若不判可见性，
    // 远端这层会继续播帧、继续把 MRUActivityArtworkView 的 alpha 压成 0，
    // 紧凑岛封面被误隐藏，看起来就像逐帧层错位/残留。
    UIWindow *w = host.window;
    BOOL visible = w && !w.hidden && w.alpha > 0.01 &&
                   w.bounds.size.width >= DIExpandedMinWidth();
    NSTimeInterval nowRef = [NSDate timeIntervalSinceReferenceDate];
    if (!visible) {
        sDIRemoteFirstVisible = 0;
        sDIRemoteFirstFrameAt = 0;
    } else if (sDIRemoteFirstVisible == 0) {
        sDIRemoteFirstVisible = nowRef;
    }
    if (!on || !content || !big || !visible || host.hidden || host.alpha < 0.01) {
        // 0.0.35：不再 stop displayLink。visible 判据在展开/收起过渡里会反复抖动，
        // 每次抖动都 stop/start 会让动画冻结在某一帧（实测 idx 卡在 11 不动）。
        // tick 内已有 animView.hidden 检查，隐藏时几乎零开销；保持 link 存活，
        // 展开瞬间即可无缝续播。
        if (clip) { [clip restoreAlbum]; clip.albumView = nil; }
        // 0.0.34：绝不清零 frame。清零后某个 layout hook 又把 hidden 设回 NO，
        // 就成了「有图但 0×0 不可见」，用户拖动缩放/水平/垂直滑块完全看不到效果。
        if (anim) anim.hidden = YES;
        return;
    }
    // 以真实封面中心为锚、边长锁在 [min,max] 的方块。展开动画把 artworkView
    // 放大到接近整岛时，逐帧层不再跟着放大；center 不动，两者视觉中心始终对齐。
    CGFloat side = MIN(src.size.width, src.size.height);
    side = MIN(kDIRemoteMaxSide, MAX(kDIRemoteMinSide, side));
    // convertRect:toView:nil 会带上父链 transform，拿到的是屏幕上的视觉尺寸；
    // 若祖先视图正在做展开缩放，按同比例缩小 anim，抵消连带放大。
    CGRect win = [content convertRect:content.bounds toView:nil];
    CGFloat vis = MIN(win.size.width, win.size.height);
    if (vis > kDIRemoteMaxSide * 1.15f && vis > 0)
        side = MAX(kDIRemoteMinSide * 0.5f, side * (kDIRemoteMaxSide / vis));
    CGPoint ctr = CGPointMake(src.origin.x + src.size.width / 2.0f,
                              src.origin.y + src.size.height / 2.0f);
    CGRect r = CGRectMake(ctr.x - side / 2.0f, ctr.y - side / 2.0f, side, side);
    // 0.0.30：展开岛逐帧图大小 / 水平移动 / 垂直移动（面板三滑块）。
    // 以真实封面中心为锚缩放后平移，再夹回 host.bounds，避免调出展开岛可视区。
    {
        CGFloat k = MIN(2.0f, MAX(0.5f, st.frameExpandScale));
        CGFloat w = r.size.width * k, h = r.size.height * k;
        CGPoint c2 = CGPointMake(r.origin.x + r.size.width / 2.0f,
                                 r.origin.y + r.size.height / 2.0f);
        CGRect t = CGRectMake(c2.x - w / 2.0f + st.frameExpandOffsetX,
                              c2.y - h / 2.0f + st.frameExpandOffsetY, w, h);
        // 展开/收起动画期间 host.bounds 会短暂缩到 214x56，直接按它夹回会把
        // 逐帧层挤到负坐标（0.0.26 修过的错位）。用展开岛最小尺寸做下限，
        // 过渡态也按稳定参考框夹，完全展开后才用真实 bounds。
        CGFloat cw = MAX(DIExpandedMinWidth(), host.bounds.size.width);
        CGFloat ch = MAX(140.0f, host.bounds.size.height);
        // 0.0.34：与紧凑岛一致放宽 ±80，负值偏移不再被夹成 0（无法移动位置）。
        CGFloat slack = 80.0f;
        if (t.size.width <= cw) t.origin.x = MIN(MAX(t.origin.x, -slack), cw - t.size.width + slack);
        if (t.size.height <= ch) t.origin.y = MIN(MAX(t.origin.y, -slack), ch - t.size.height + slack);
        r = t;
    }
    // 0.0.34：过渡态偶尔算出 0 / NaN 的 rect，沿用上一次有效几何，
    // 绝不再让逐帧层变成 0×0（有图却看不见 = 缩放与移动滑块像失效）。
    if (!isfinite(r.origin.x) || !isfinite(r.origin.y) ||
        r.size.width < 1 || r.size.height < 1) {
        if (sDIRemoteLastGoodRect.size.width >= 1) r = sDIRemoteLastGoodRect;
        else return;
    }
    sDIRemoteLastGoodRect = r;

    if (!anim) {
        anim = [[UIImageView alloc] initWithFrame:r];
        anim.tag = kDIFrameTag;
        ((UIImageView *)anim).contentMode = UIViewContentModeScaleAspectFill;
        anim.clipsToBounds = YES;
        anim.userInteractionEnabled = NO;
        anim.backgroundColor = [UIColor clearColor];
        [host addSubview:anim];
        DILog(@"remote frame animator on %@ frame=%@", [host class], NSStringFromCGRect(r));
    }
    if (!clip) {
        clip = [DIFrameClip new];
        objc_setAssociatedObject(anim, &kDIFrameClipKey, clip, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    clip.animView = anim;
    [DIFrameClips() addObject:clip];
    if (content) {
        clip.albumView = content;
        clip.savedAlpha = content.alpha;
        [clip hideAlbums:@[content]];   // 远端是真 UIView，压 alpha 一定生效
    }
    anim.frame = r;
    anim.hidden = NO;
    [host bringSubviewToFront:anim];
    CGFloat cr = content.layer.cornerRadius;
    anim.layer.cornerRadius = (cr > 0) ? cr : MIN(r.size.width, r.size.height) * 0.22f;

    // 0.0.33：远端帧包按 stride 抽帧解码过，播放速度要除以 stride 才等价于原始序列。
    NSString *dir = DIFrameActiveDir(DIIslandExpanded, st.frameGroupExpanded);
    BOOL readable = (DIFramePaths(dir).count > 0);
    NSUInteger stride = readable ? 1 : MAX((NSUInteger)1, sDIRemotePreloadedStride);
    DIConfigureClipPlayback(clip,
        (CGFloat)DIEffectiveFPS(st.frameFPSExpanded, st.frameSpeedExpanded), stride);
    NSString *key = readable ? dir : [@"pb://" stringByAppendingString:(st.frameGroupExpanded ?: @"default")];
    NSString *sig = readable ? (DIFrameSignatureCached(dir) ?: @"") : @"pb";
    if (![clip.dir isEqualToString:key] || ![clip.signature isEqualToString:sig]) {
        clip.dir = key;
        clip.signature = sig;
        clip.lastLoadTime = [NSDate timeIntervalSinceReferenceDate];
        if (readable) {
            [clip loadAsync:MIN(240.0, MAX(66.0, MAX(r.size.width, r.size.height) * 3.0))];
        } else {
            NSArray *imgs = DIRemoteFramesFromPasteboard();
            clip.frames = imgs;
            clip.index = 0;
            clip.lastStamp = 0;
            if (imgs.count) ((UIImageView *)anim).image = imgs[0];
            DILog(@"remote frames from pasteboard: %lu", (unsigned long)imgs.count);
        }
    } else if (clip.frames.count == 0 &&
               [NSDate timeIntervalSinceReferenceDate] - clip.lastLoadTime > 0.3) {
        clip.lastLoadTime = [NSDate timeIntervalSinceReferenceDate];
        if (readable) [clip loadAsync:MIN(240.0, MAX(66.0, MAX(r.size.width, r.size.height) * 3.0))];
        else {
            clip.frames = DIRemoteFramesFromPasteboard();
            clip.index = 0;
            clip.lastStamp = 0;
            if (clip.frames.count) ((UIImageView *)anim).image = clip.frames[0];
        }
    }
    [clip start];
    if (sDIRemoteFirstFrameAt == 0 && sDIRemoteFirstVisible > 0 &&
        ((UIImageView *)anim).image)
        sDIRemoteFirstFrameAt = [NSDate timeIntervalSinceReferenceDate];
    DIRemoteReport(host, content, r, clip.frames.count,
        [NSString stringWithFormat:@"|stride=%lu|fps=%.1f|step=%.2f",
            (unsigned long)clip.stride, clip.fps, clip.frameStep]);
}

// 0.0.27：主动在 window 树里找展开态 host。
// 旧 tick 只遍历已建立的 DIFrameClips 弱表 —— 展开动画早期 visible 判据挡掉首次
// attach 时 anim/clip 根本没创建，弱表为空，tick 没有任何 host 可重新 attach，
// 只能等下一次 layoutSubviews/setFrame:，这就是「展开后逐帧迟迟不出现」的主因。
static NSUInteger sDIDiscoverVisits = 0;
static void DICollectMRUHosts(UIView *v, NSInteger depth, NSMutableArray *out) {
    if (!v || depth > 12 || out.count >= 4 || ++sDIDiscoverVisits > 400) return;
    static Class cls = Nil;
    if (!cls) cls = objc_getClass("MRUActivityNowPlayingView");
    if (cls && [v isKindOfClass:cls]) { [out addObject:v]; return; }
    for (UIView *s in v.subviews) DICollectMRUHosts(s, depth + 1, out);
}
static void DIRemoteTick(void) {
    DIRemoteCheckConfig();   // 0.0.30：唤醒时补一次配置同步（通知可能被挂起吞掉）
    DIFrameClipReap();
    // 0.0.28：SpringBoard 异步重打包完成后才落地新组 blob，这里主动检测并
    // 强制所有 clip 丢弃旧帧序列，下一轮 attach 立即按新组重载。
    NSString *bs = DIFrameBlobSignature();
    // 0.0.34：bs 为 nil 表示帧包 item 正被周期性覆写冲掉，属瞬时状态，
    // 绝不能当成「切组」去清空 clip.frames —— 那正是画面卡死的直接原因。
    if (bs && ![bs isEqualToString:sDIRemoteBlobSig]) {
        sDIRemoteBlobSig = [bs copy];
        DIRemotePreloadFrames();
        // 解码新组期间继续播上一组，不让动画出现空窗。
        NSArray *fallback = sDIRemotePreloaded.count ? sDIRemotePreloaded : sDIRemoteLastGoodFrames;
        for (DIFrameClip *c in [DIFrameClips() copy]) {
            c.frames = fallback;
            c.dir = nil; c.signature = nil; c.lastLoadTime = 0;
        }
        DILog(@"remote frames blob changed, reload clips (fallback %lu frames)",
              (unsigned long)fallback.count);
    }
    sDIDiscoverVisits = 0;
    NSMutableArray *hosts = [NSMutableArray array];
    for (UIWindow *w in [UIApplication sharedApplication].windows)
        DICollectMRUHosts(w, 0, hosts);
    for (UIView *h in hosts) DIRemoteAttach(h);
    for (DIFrameClip *c in [DIFrameClips() copy]) {
        UIView *host = c.animView.superview;
        if (host && ![hosts containsObject:host]) DIRemoteAttach(host);
    }
    // 状态 item 被设备上的周期性复制冲掉后，立即用最近一次状态补回。
    DIRemoteEnsureStatusItem();
}

static void DIRemoteSetup(void) {
    [DIState shared];
    sDIRemoteConfigRaw = [DIGeneralConfigString() copy];
    DIRemoteReportLoaded();   // 证明 dylib 已注入且能写剪贴板，不依赖展开态
    DIConsumeFrameSandboxToken();
    DIRemotePreloadFrames();  // 0.0.27：先解码帧包，展开时零等待
    int tok = 0;
    notify_register_dispatch([kDINotifyName UTF8String], &tok, dispatch_get_main_queue(), ^(int state) {
        // 0.0.34：配置串被周期覆写冲掉时不要把它记成 nil，否则远端再也无法补回；
        // 先补回 item 再 reload，保证面板新值落到远端 DIState。
        NSString *cur = DIGeneralConfigString();
        if (cur) sDIRemoteConfigRaw = [cur copy];
        else DIRemoteEnsureConfigItem();
        [[DIState shared] reload];
        DIConsumeFrameSandboxToken();
        // 0.0.28：通知到达时新组 blob 通常还没落地，由 tick 的 blob 签名检测
        // 在新文件写完后自动重预热。0.0.34：不再清空已解码帧与 clip.frames，
        // 否则新组解码前会出现空窗，看起来就是卡死。
        for (DIFrameClip *c in [DIFrameClips() copy]) {
            c.dir = nil; c.signature = nil; c.lastLoadTime = 0;
        }
        DIRemoteTick();
    });
    // 0.0.27：1.0s → 0.2s，展开动画期间能立即发现 host 并叠层；
    // 心跳仍保持 1s，SpringBoard 据此停用本地放大层。
    NSTimer *t = [NSTimer timerWithTimeInterval:0.2 repeats:YES block:^(NSTimer *x) {
        DIRemoteTick();
    }];
    [[NSRunLoop mainRunLoop] addTimer:t forMode:NSRunLoopCommonModes];
    NSTimer *hb = [NSTimer timerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *x) {
        DIRemoteHeartbeat();
    }];
    [[NSRunLoop mainRunLoop] addTimer:hb forMode:NSRunLoopCommonModes];
}

%group DIRemoteUI

// 0.0.25：只 hook 灵动岛展开态的 MRUActivityNowPlayingView。
// MRUNowPlayingArtworkView 在本机 iOS 16.2 根本不存在；MRUArtworkView 属于
// 全屏/CoverSheet 的 365.5x365.5 大专辑图，hook 它会误伤别的窗口。
%hook MRUActivityNowPlayingView
- (void)layoutSubviews { %orig; DIRemoteAttach((id)self); }
- (void)didMoveToWindow { %orig; DIRemoteAttach((id)self); }
// 0.0.27：展开是 transform 动画，frame/bounds 可能都不变，补上层级与显隐变化，
// 让展开结束瞬间立刻触发一次 attach，不必等 tick。
- (void)didMoveToSuperview { %orig; DIRemoteAttach((id)self); }
- (void)setFrame:(CGRect)f { %orig; DIRemoteAttach((id)self); }
- (void)setBounds:(CGRect)b { %orig; DIRemoteAttach((id)self); }
- (void)setHidden:(BOOL)h { %orig; DIRemoteAttach((id)self); }
%end

%end   // DIRemoteUI

%ctor {
    if (DIInRemoteUI()) {
        %init(DIRemoteUI);
        DIRemoteSetup();
        DILog(@"loaded (MediaRemoteUI)");
        return;
    }
    %init(DISpringBoard);
    DILog(@"loaded");
    DIEnsureSharedDir();
    // 预建逐帧目录，用户把 PNG 序列丢进去即可，设置里打开对应开关就生效。
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSInteger k = DIIslandCompact; k <= DIIslandExpanded; k++) {
        NSString *d = DIFrameDirForKind((DIIslandKind)k);
        [fm createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil];
    }
    [DIState shared];
    int token = 0;
    notify_register_dispatch([kDINotifyName UTF8String], &token, dispatch_get_main_queue(), ^(int state) {
        DILog(@"config changed");
        DIState *st = [DIState shared];
        [st reload];
        DIRefreshVisible();
        DIKeepAliveTick();
        DIScheduleFrameRefresh();   // 0.0.28：紧凑岛微调滑块拖动后立即重排逐帧层
        DIPublishFrameSandboxToken();
        DIPublishFrameBlob();
    });
    // 远端心跳：MediaRemoteUI 每秒 post 一次，SpringBoard 据此认为「远端已接管」，
    // 完全不依赖剪贴板（0.0.22 的状态 item 会被别的复制操作冲掉）。
    int aliveTok = 0;
    notify_register_dispatch([kDIRemoteAliveNotify UTF8String], &aliveTok,
                             dispatch_get_main_queue(), ^(int state) {
        sDIRemoteAliveUntil = [NSDate timeIntervalSinceReferenceDate] + 6.0;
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

    // 0.0.24：删掉每 5 秒的剪贴板自愈 timer。设备上有进程周期性整体覆写
    // generalPasteboard，补发 2.49MB 帧包很快又被冲掉，纯属空转；共享文件 +
    // Darwin 心跳已是主通道，SbxToken 也签发成功，只在启动时同步一次即可。

    // 给 MediaRemoteUI 进程准备帧素材通道（共享文件为主，剪贴板兜底）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        DIPublishFrameSandboxToken();
        DIPublishFrameBlob();
        DIEnsureGeneralConfig();
    });
}
