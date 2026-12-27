#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <ImageIO/ImageIO.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <stdio.h>

// 真实 hooking 框架 (roothide 的 ElleKit) 提供的 MSHookMessageEx —— 弱引用
#if defined(__cplusplus)
extern "C" {
#endif
void MSHookMessageEx(Class cls, SEL sel, IMP replacement, IMP *result) __attribute__((weak_import));
void MSHookFunction(void *symbol, void *replace, void **result) __attribute__((weak_import));
#if defined(__cplusplus)
}
#endif

// 剥离 arm64e 代码指针 (ASIA 密钥) 上的 PAC, 得到可被普通 blr 直接调用的地址。
// clang-18 没有 ptrauth 内建, 用 xpaci 指令手动剥离 (key=0 即 ptrauth_key_function_pointer)。
static inline void *CCAStripImpPAC(void *p) {
#if defined(__arm64e__)
    __asm__ __volatile__("xpaci %0" : "+r"(p));
#endif
    return p;
}

// 包装器: 交给真实的 MSHookMessageEx 安装 hook, 但把返回的原始 IMP 剥离签名后再
// 交给 logos。否则 %orig 通过普通 blr 调用带 PAC 的指针会直接崩。
static void CCAHookMessageEx(Class cls, SEL sel, IMP replacement, IMP *result) {
    if (result) *result = NULL;
    if (!MSHookMessageEx || !cls || !sel || !replacement) return;
    IMP orig = NULL;
    MSHookMessageEx(cls, sel, replacement, &orig);
    if (result && orig) *result = (IMP)CCAStripImpPAC((void *)orig);
}

// 真实 hooking 框架是否可用 (必须在下面的 #define 之前定义, 此处 MSHookMessageEx 指真实弱符号)
static BOOL CCAHasSubstrate(void) {
    return MSHookMessageEx != NULL;
}

// 让 logos 生成的 %init 调用我们的包装器 (此后的 MSHookMessageEx 都走包装器)
#define MSHookMessageEx CCAHookMessageEx

#include "../source/layout-geometry.h"
#include "../source/state-lease.h"
#include "../source/shell-resolver.h"
#include "../source/outer-contract.h"
static NSArray *CCASourceGraph(id source);
static BOOL CCAExpansionIsMedia(id source);
static UIViewController *CCACompactMediaControllerForSource(id source);

typedef struct CCUILayoutSize { NSUInteger width; NSUInteger height; } CCUILayoutSize;
typedef struct CCUILayoutPoint { NSUInteger x; NSUInteger y; } CCUILayoutPoint;
typedef struct CCUILayoutRect { CCUILayoutPoint origin; CCUILayoutSize size; } CCUILayoutRect;
static NSString * const kCCAPrefsDomain = @"com.local.ccaplayer.reextract";
static NSString * const kCCAMediaID = @"com.apple.mediaremote.controlcenter.nowplaying";
static const void *kCCANowPlayingLayoutModeKey = &kCCANowPlayingLayoutModeKey;
static const void *kCCAMediaRouteGlyphShrinkKey = &kCCAMediaRouteGlyphShrinkKey;
// Strong transition-bound identity; layout hooks never carry source ownership.
@interface CCAShellSourceToken : NSObject
@property(nonatomic,strong) id source;
@property(nonatomic,strong) id module;
@property(nonatomic,weak) UIViewController *owner;
@property(nonatomic) NSUInteger generation;
@property(nonatomic,copy) NSString *moduleIdentifier;
@end
@implementation CCAShellSourceToken
@end
static CCAShellSourceToken *gCCAShellSourceToken;
static BOOL CCAShellTokenIsActive(CCAShellSourceToken *token);
static BOOL gCCAEnabled = YES;
static BOOL gCCAExpandedModuleOpen = NO;
static NSString *gCCAExpandedModuleIdentifier = nil;
static NSArray<NSNumber *> *gCCASize = nil;

// Boot.m 提供的同步阶段打点 (每次立即落盘, 崩溃也能保留)
// 注意必须 extern "C", 否则在 ObjC++ 里会按 C++ 名称修饰去找符号而链接失败
extern "C" void CCASyncLog(const char *stage);
static id CCAPlayerPreference(NSString *key) { return CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key, (__bridge CFStringRef)kCCAPrefsDomain)); }
static BOOL CCAReadEnabled(void) { id v=CCAPlayerPreference(@"Enabled"); return [v isKindOfClass:[NSNumber class]] ? [v boolValue] : YES; }
static BOOL CCAReadShowProgress(void) { id v=CCAPlayerPreference(@"ShowProgress"); return [v isKindOfClass:[NSNumber class]] ? [v boolValue] : YES; }
static BOOL CCAReadHideArtwork(void) { id v=CCAPlayerPreference(@"HideArtwork"); return [v isKindOfClass:[NSNumber class]] ? [v boolValue] : NO; }
static CGFloat CCAReadArtworkScale(void) { id v=CCAPlayerPreference(@"ArtworkScale"); return ([v isKindOfClass:[NSNumber class]] && [v doubleValue]>0.3 && [v doubleValue]<3.0) ? [v doubleValue] : 1.0; }
static BOOL CCAReadShowArtworkMedia(void) { id v=CCAPlayerPreference(@"ShowArtworkMedia"); return [v isKindOfClass:[NSNumber class]] ? [v boolValue] : NO; }
static BOOL CCAReadHideArtworkPlaceholder(void) { id v=CCAPlayerPreference(@"HideArtworkPlaceholder"); return [v isKindOfClass:[NSNumber class]] ? [v boolValue] : YES; }
static CGFloat CCAReadArtworkFPS(void) { id v=CCAPlayerPreference(@"ArtworkFPS"); return ([v isKindOfClass:[NSNumber class]] && [v doubleValue]>0.5 && [v doubleValue]<120.0) ? [v doubleValue] : 12.0; }
static BOOL CCAReadArtworkRotation(void) { id v=CCAPlayerPreference(@"ArtworkSpin"); return [v isKindOfClass:[NSNumber class]] ? [v boolValue] : NO; }
static CGFloat CCAReadArtworkRotationSpeed(void) { id v=CCAPlayerPreference(@"ArtworkRotationSpeed"); return ([v isKindOfClass:[NSNumber class]] && [v doubleValue]>0.1 && [v doubleValue]<20.0) ? [v doubleValue] : 1.0; }
static CGFloat CCAReadLabelOffsetX(void) { id v=CCAPlayerPreference(@"LabelOffsetX"); return [v isKindOfClass:[NSNumber class]] ? [v doubleValue] : 0.0; }
static CGFloat CCAReadLabelOffsetY(void) { id v=CCAPlayerPreference(@"LabelOffsetY"); return [v isKindOfClass:[NSNumber class]] ? [v doubleValue] : 0.0; }
static CGFloat CCAReadProgressLength(void) { id v=CCAPlayerPreference(@"ProgressLength"); return ([v isKindOfClass:[NSNumber class]] && [v doubleValue]>0.3 && [v doubleValue]<2.0) ? [v doubleValue] : 1.0; }
static UIColor *CCAColorFromHex(id value, UIColor *fallback) {
    if (![value isKindOfClass:[NSString class]]) return fallback;
    NSString *s=[value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([s hasPrefix:@"#"]) s=[s substringFromIndex:1];
    if (s.length!=6) return fallback;
    unsigned r=0,g=0,b=0;
    if (sscanf([s UTF8String], "%02x%02x%02x", &r, &g, &b)!=3) return fallback;
    return [UIColor colorWithRed:r/255.0 green:g/255.0 blue:b/255.0 alpha:1.0];
}
static CGFloat CCAReadTextScale(void) { id v=CCAPlayerPreference(@"TextScale"); return ([v isKindOfClass:[NSNumber class]] && [v doubleValue]>=0.6 && [v doubleValue]<=2.0) ? [v doubleValue] : 1.0; }
static void CCALoadPrefs(void) { gCCAEnabled=CCAReadEnabled(); NSString *s=CCAPlayerPreference(@"Size"); if (![s isKindOfClass:[NSString class]]) s=@"2x2"; NSDictionary *m=@{@"2x2":@[@2,@2],@"3x2":@[@3,@2],@"2x3":@[@2,@3],@"4x1":@[@4,@1],@"4x2":@[@4,@2],@"4x4":@[@4,@4]}; gCCASize=m[s] ?: m[@"2x2"]; }

// ---------- 专辑封面自定义素材 (frames 子文件夹里的 PNG 序列帧) ----------
// 素材结构: /var/mobile/Library/CCAPlayer/frames/<子文件夹>/xxx.png (按文件名排序循环播放)
// 吸取卡顿教训: 降采样到 128px、抽帧到最多 60、3 秒节流 + 指纹检测、不可见时停止动画。
static UIImageView *gCCAArtworkMediaView;
#define CCA_FRAME_MAX_DIM 128.0

static UIImage *CCAFrameImageAtPath(NSString *path) {
    CGImageSourceRef src=CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path],NULL);
    if (!src) return nil;
    NSDictionary *opts=@{(__bridge id)kCGImageSourceCreateThumbnailFromImageAlways:@YES,
                         (__bridge id)kCGImageSourceThumbnailMaxPixelSize:@(CCA_FRAME_MAX_DIM),
                         (__bridge id)kCGImageSourceCreateThumbnailWithTransform:@YES,
                         (__bridge id)kCGImageSourceShouldCacheImmediately:@YES};
    CGImageRef img=CGImageSourceCreateThumbnailAtIndex(src,0,(__bridge CFDictionaryRef)opts);
    CFRelease(src);
    if (!img) return nil;
    UIImage *ui=[UIImage imageWithCGImage:img];
    CGImageRelease(img);
    return ui;
}

static NSArray<UIImage *> *CCAFramesFromDirectory(NSString *dir) {
    NSFileManager *fm=NSFileManager.defaultManager;
    NSArray *names=[fm contentsOfDirectoryAtPath:dir error:NULL];
    if (!names.count) return nil;
    for (NSString *n in names) {
        BOOL isDir=NO;
        NSString *full=[dir stringByAppendingPathComponent:n];
        if ([fm fileExistsAtPath:full isDirectory:&isDir] && isDir) {
            return CCAFramesFromDirectory(full);
        }
    }
    NSMutableArray<NSString *> *png=[NSMutableArray array];
    for (NSString *n in names) if ([n.lowercaseString hasSuffix:@".png"]) [png addObject:n];
    if (!png.count) return nil;
    [png sortUsingSelector:@selector(compare:)];
    NSMutableArray<UIImage *> *frames=[NSMutableArray array];
    for (NSString *n in png) {
        UIImage *img=CCAFrameImageAtPath([dir stringByAppendingPathComponent:n]);
        if (img) [frames addObject:img];
    }
    // 默认抽帧: 超过 30 帧时均匀抽到 30 帧 (降低渲染/内存开销)
    if (frames.count>30) {
        NSMutableArray<UIImage *> *sampled=[NSMutableArray arrayWithCapacity:30];
        double step=(double)frames.count/30.0;
        for (NSUInteger i=0;i<30;i++) {
            NSUInteger idx=(NSUInteger)(i*step+0.5);
            if (idx>=frames.count) idx=frames.count-1;
            [sampled addObject:frames[idx]];
        }
        return sampled;
    }
    return frames.count ? frames : nil;
}

// 按设置里选择的素材文件夹加载 (空=自动第一个子文件夹)
static NSArray<UIImage *> *CCAFramesForFolder(NSString *folder) {
    NSString *dir=@"/var/mobile/Library/CCAPlayer/frames";
    if (folder.length) {
        NSArray *r=CCAFramesFromDirectory([dir stringByAppendingPathComponent:folder]);
        if (r.count) return r;
    }
    return CCAFramesFromDirectory(dir);
}

static void CCACollectFrameFiles(NSString *path, NSString *rel, NSMutableArray *out) {
    NSFileManager *fm=NSFileManager.defaultManager;
    NSArray *names=[fm contentsOfDirectoryAtPath:path error:NULL];
    for (NSString *n in names) {
        NSString *full=[path stringByAppendingPathComponent:n];
        BOOL isDir=NO;
        if ([fm fileExistsAtPath:full isDirectory:&isDir] && isDir) {
            CCACollectFrameFiles(full,[rel stringByAppendingPathComponent:n],out);
        } else if ([n.lowercaseString hasSuffix:@".png"]) {
            [out addObject:[rel stringByAppendingPathComponent:n]];
        }
    }
}

static NSString *CCAFramesFingerprint(void) {
    NSMutableArray *files=[NSMutableArray array];
    CCACollectFrameFiles(@"/var/mobile/Library/CCAPlayer/frames",@"",files);
    [files sortUsingSelector:@selector(compare:)];
    return [files componentsJoinedByString:@";"];
}

// 检测封面视图是否有真实图像内容 (递归查 layer.contents / UIImageView.image)。
static BOOL CCAArtworkHasImage(UIView *view) {
    if (!view) return NO;
    if (view.layer.contents) return YES;
    for (UIView *sub in view.subviews) {
        if (CCAArtworkHasImage(sub)) return YES;
    }
    return NO;
}

// 判断当前是否为「未播放」状态: label 里的 "未播放" 占位跑马灯是否可见。
// 未播放(无媒体)时占位可见; 播放音乐时占位隐藏。
static UIView *CCAIvarView(id object, const char *name);
static BOOL CCAMediaNotPlaying(UIView *nowPlayingView) {
    UIView *header = CCAIvarView(nowPlayingView, "_headerView");
    UIView *label = header ? CCAIvarView(header, "_labelView") : nil;
    UIView *ph = label ? CCAIvarView(label, "_placeholderMarqueeView") : nil;
    return ph != nil && !ph.hidden;
}

// ---------- 未展开播放界面自定义背景 (png / gif / 视频) ----------
static const void *kCCABackgroundViewKey = &kCCABackgroundViewKey;
static const void *kCCABackgroundSigKey = &kCCABackgroundSigKey;
static const void *kCCABackgroundPlayerKey = &kCCABackgroundPlayerKey;
static const void *kCCABackgroundLooperKey = &kCCABackgroundLooperKey;
static const void *kCCABackgroundLayerKey = &kCCABackgroundLayerKey;

// 前置声明: CCABackgroundHostView 依赖 CCAMaterialLease (定义在后), 且
// CCAUpdateBackground 新增 force 参数, 需在其定义前声明供后方调用点使用。
static void CCARemoveBackground(UIView *nowPlayingView);
static void CCAUpdateBackground(UIView *nowPlayingView, BOOL force);
static UIView *CCABackgroundHostView(UIView *np);

static BOOL CCAReadShowBackground(void) { id v=CCAPlayerPreference(@"ShowBackground"); return [v isKindOfClass:[NSNumber class]] ? [v boolValue] : NO; }
static BOOL CCAReadHideIdleControls(void) { id v=CCAPlayerPreference(@"HideIdleControls"); return [v isKindOfClass:[NSNumber class]] ? [v boolValue] : YES; }

// 返回 1=视频 2=GIF 3=图片 0=无; 路径写入 outPath
// 按扩展名判断素材类型: 1=视频 2=GIF 3=图片 0=未知
static NSInteger CCABackgroundKindForPath(NSString *path) {
    NSString *ext=path.pathExtension.lowercaseString;
    if ([ext isEqualToString:@"mp4"]||[ext isEqualToString:@"mov"]||[ext isEqualToString:@"m4v"]) return 1;
    if ([ext isEqualToString:@"gif"]) return 2;
    if ([ext isEqualToString:@"png"]||[ext isEqualToString:@"jpg"]||[ext isEqualToString:@"jpeg"]) return 3;
    return 0;
}

static NSInteger CCADetectBackground(NSString **outPath) {
    NSString *dir=@"/var/mobile/Library/CCAPlayer/background";
    NSFileManager *fm=NSFileManager.defaultManager;
    // 1) 用户在设置里手动选择的素材 (相对路径, 如 "视频/xx.mp4")
    id choice=CCAPlayerPreference(@"BackgroundChoice");
    if ([choice isKindOfClass:[NSString class]] && [(NSString*)choice length]) {
        NSString *p=[dir stringByAppendingPathComponent:choice];
        NSInteger k=CCABackgroundKindForPath(p);
        if (k>0 && [fm fileExistsAtPath:p]) {
            if (outPath) *outPath=p;
            return k;
        }
    }
    // 2) 自动: 根目录固定文件名优先
    NSArray<NSString *> *names=@[@"background.mp4",@"background.mov",@"background.gif",@"background.png",@"background.jpg"];
    for (NSString *n in names) {
        NSString *p=[dir stringByAppendingPathComponent:n];
        if ([fm fileExistsAtPath:p]) {
            if (outPath) *outPath=p;
            return CCABackgroundKindForPath(p);
        }
    }
    // 3) 自动: 子文件夹 (视频 → gif → 图片) 里第一个可用素材
    NSArray<NSString *> *subdirs=@[@"视频",@"gif",@"图片"];
    for (NSString *sub in subdirs) {
        NSString *subdir=[dir stringByAppendingPathComponent:sub];
        NSArray *files=[fm contentsOfDirectoryAtPath:subdir error:NULL];
        if (!files.count) continue;
        NSMutableArray<NSString *> *sorted=[NSMutableArray arrayWithArray:files];
        [sorted sortUsingSelector:@selector(compare:)];
        for (NSString *f in sorted) {
            NSString *p=[subdir stringByAppendingPathComponent:f];
            NSInteger k=CCABackgroundKindForPath(p);
            if (k>0) {
                if (outPath) *outPath=p;
                return k;
            }
        }
    }
    if (outPath) *outPath=nil;
    return 0;
}

static NSArray<UIImage *> *CCABackgroundGIFFrames(NSString *path) {
    CGImageSourceRef src=CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path],NULL);
    if (!src) return nil;
    size_t count=CGImageSourceGetCount(src);
    NSDictionary *opts=@{(__bridge id)kCGImageSourceCreateThumbnailFromImageAlways:@YES,
                         (__bridge id)kCGImageSourceThumbnailMaxPixelSize:@(CCA_FRAME_MAX_DIM),
                         (__bridge id)kCGImageSourceCreateThumbnailWithTransform:@YES,
                         (__bridge id)kCGImageSourceShouldCacheImmediately:@YES};
    NSMutableArray<UIImage *> *frames=[NSMutableArray array];
    for (size_t i=0;i<count;i++) {
        CGImageRef img=CGImageSourceCreateThumbnailAtIndex(src,i,(__bridge CFDictionaryRef)opts);
        if (!img) continue;
        [frames addObject:[UIImage imageWithCGImage:img]];
        CGImageRelease(img);
    }
    CFRelease(src);
    if (frames.count>30) {
        NSMutableArray<UIImage *> *sampled=[NSMutableArray arrayWithCapacity:30];
        double step=(double)frames.count/30.0;
        for (NSUInteger i=0;i<30;i++){ NSUInteger idx=(NSUInteger)(i*step+0.5); if(idx>=frames.count) idx=frames.count-1; [sampled addObject:frames[idx]]; }
        return sampled;
    }
    return frames.count?frames:nil;
}

static UIView *CCAMakeBackgroundView(NSInteger kind, NSString *path) {
    UIView *bg=nil;
    if (kind==1) {
        bg=[[UIView alloc] initWithFrame:CGRectZero];
        bg.userInteractionEnabled=NO;
        AVURLAsset *asset=[AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
        AVPlayerItem *item=[AVPlayerItem playerItemWithAsset:asset];
        AVQueuePlayer *player=[AVQueuePlayer queuePlayerWithItems:@[item]];
        player.muted=YES;
        AVPlayerLayer *layer=[AVPlayerLayer playerLayerWithPlayer:player];
        layer.videoGravity=AVLayerVideoGravityResizeAspectFill;
        layer.frame=bg.bounds;
        [bg.layer addSublayer:layer];
        AVPlayerLooper *looper=[AVPlayerLooper playerLooperWithPlayer:player templateItem:item];
        [player play];
        objc_setAssociatedObject(bg,kCCABackgroundPlayerKey,player,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(bg,kCCABackgroundLooperKey,looper,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(bg,kCCABackgroundLayerKey,layer,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else if (kind==2) {
        NSArray<UIImage *> *frames=CCABackgroundGIFFrames(path);
        UIImageView *iv=[[UIImageView alloc] initWithFrame:CGRectZero];
        iv.contentMode=UIViewContentModeScaleAspectFill;
        iv.userInteractionEnabled=NO;
        iv.animationImages=frames;
        iv.animationDuration=MAX(frames.count/12.0,0.5);
        iv.animationRepeatCount=0;
        [iv startAnimating];
        bg=iv;
    } else {
        UIImageView *iv=[[UIImageView alloc] initWithImage:CCAFrameImageAtPath(path)];
        iv.contentMode=UIViewContentModeScaleAspectFill;
        iv.userInteractionEnabled=NO;
        bg=iv;
    }
    bg.clipsToBounds=YES;
    return bg;
}

static void CCARemoveBackground(UIView *nowPlayingView) {
    UIView *bg=objc_getAssociatedObject(nowPlayingView,kCCABackgroundViewKey);
    if (bg) {
        AVPlayer *p=objc_getAssociatedObject(bg,kCCABackgroundPlayerKey);
        if (p) [p pause];
        // AVPlayerLooper 强持有 player/templateItem, 不 disable 会泄漏, 且旧
        // looper 可能继续驱动队列。每次重建都新建 looper, 故移除时必须释放。
        AVPlayerLooper *looper=objc_getAssociatedObject(bg,kCCABackgroundLooperKey);
        if (looper) [looper disableLooping];
        [bg removeFromSuperview];
        // 断开 bg 侧的强引用环 (looper↔player↔item)
        objc_setAssociatedObject(bg,kCCABackgroundPlayerKey,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(bg,kCCABackgroundLooperKey,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(bg,kCCABackgroundLayerKey,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(nowPlayingView,kCCABackgroundViewKey,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    // 注意: 此处刻意不清 kCCABackgroundSigKey。调用点 367-368 行是
    // "先写 newSig 再 CCARemoveBackground" 的顺序, 若在此清 sig 会把刚写入
    // 的值抹掉, 导致每 2 秒重复重建视频。sig 的清理由各调用方负责。
}

static void CCAUpdateBackground(UIView *nowPlayingView, BOOL force) {
    if (!CCAReadShowBackground()) {
        // 关闭背景开关: sig 与 bg 必须一起清, 否则重新打开时 sig 比较相等而永不重建
        objc_setAssociatedObject(nowPlayingView,kCCABackgroundSigKey,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        CCARemoveBackground(nowPlayingView);
        return;
    }
    static NSTimeInterval lastCheck=0;
    NSTimeInterval now=[NSDate.date timeIntervalSince1970];
    NSString *sig=objc_getAssociatedObject(nowPlayingView,kCCABackgroundSigKey);
    if (force || now-lastCheck>2.0) {
        lastCheck=now;
        NSString *path=nil;
        NSInteger kind=CCADetectBackground(&path);
        NSString *newSig=@"";
        if (kind>0 && path) {
            NSDictionary *attr=[NSFileManager.defaultManager attributesOfItemAtPath:path error:NULL];
            double mt=[attr[NSFileModificationDate] timeIntervalSince1970];
            newSig=[NSString stringWithFormat:@"%ld|%@|%.0f",(long)kind,path,mt];
        }
        if (!sig || ![sig isEqualToString:newSig]) {
            sig=newSig;
            objc_setAssociatedObject(nowPlayingView,kCCABackgroundSigKey,sig,OBJC_ASSOCIATION_COPY_NONATOMIC);
            CCARemoveBackground(nowPlayingView);
            if (kind>0) {
                UIView *bg=CCAMakeBackgroundView(kind,path);
                // Bug 1: bg 铺满外层容器 (platter/material) 而非 np, 消除 padding 细缝
                UIView *host=CCABackgroundHostView(nowPlayingView);
                [host insertSubview:bg atIndex:0];
                // bg 自带圆角裁剪, 不依赖 host.masksToBounds —— 该值会被
                // CCARestoreMaterial 每帧还原, 依赖它会出现一帧露直角的窗口。
                bg.layer.cornerRadius=host.layer.cornerRadius;
                bg.layer.cornerCurve=host.layer.cornerCurve;
                objc_setAssociatedObject(nowPlayingView,kCCABackgroundViewKey,bg,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        }
    }
    UIView *bg=objc_getAssociatedObject(nowPlayingView,kCCABackgroundViewKey);
    if (bg) {
        // 以实际宿主为基准铺满 (宿主可能是外层 platter, 比 np 大)
        UIView *host=bg.superview ?: CCABackgroundHostView(nowPlayingView);
        bg.frame=host.bounds;
        AVPlayerLayer *layer=objc_getAssociatedObject(bg,kCCABackgroundLayerKey);
        if (layer) layer.frame=bg.bounds;
        BOOL attached=!!nowPlayingView.window;
        // 视频: 声音开关 + 播放音乐时可能被系统音频会话打断暂停, 自动恢复播放
        AVPlayer *player=objc_getAssociatedObject(bg,kCCABackgroundPlayerKey);
        if (player) {
            if (attached) {
                if (player.rate==0.0f) [player play];
            } else {
                if (player.rate!=0.0f) [player pause];  // 关闭控制中心后停止声音
            }
        }
        // GIF: 视图重新布局/挂回窗口后 UIImageView 动画可能停止, 确保动画持续运行
        if ([bg isKindOfClass:[UIImageView class]]) {
            UIImageView *iv=(UIImageView *)bg;
            if (iv.animationImages.count && attached && !iv.isAnimating) [iv startAnimating];
            else if (!attached && iv.isAnimating) [iv stopAnimating];
        }
    }
}

static void CCAUpdateArtworkMedia(UIView *nowPlayingView, CGRect artworkFrame, BOOL *outHasMedia) {
    static NSArray<UIImage *> *frames=nil;
    static NSString *loadedKey=nil;
    static NSTimeInterval lastCheck=0;
    static CGFloat lastFPS=12.0;
    static CGFloat lastDuration=0;
    NSTimeInterval now=[NSDate.date timeIntervalSince1970];
    if (now-lastCheck>3.0) {
        lastCheck=now;
        id fv=CCAPlayerPreference(@"ArtworkFolder");
        NSString *folder=[fv isKindOfClass:[NSString class]] ? fv : @"";
        NSString *fp=CCAFramesFingerprint();
        NSString *key=[NSString stringWithFormat:@"%@|%@", folder, fp];
        if (!loadedKey || ![loadedKey isEqualToString:key]) {
            loadedKey=key;
            frames=CCAFramesForFolder(folder);
        }
        lastFPS=CCAReadArtworkFPS();
        // 只在时长实际变化时设置 (UIImageView 设置 animationDuration 会重启动画, 高频赋值导致卡顿)
        CGFloat dur=MAX((frames.count?frames.count:1)/lastFPS,0.05);
        if (gCCAArtworkMediaView && fabs(dur-lastDuration)>0.001) {
            lastDuration=dur;
            gCCAArtworkMediaView.animationDuration=dur;
            if (gCCAArtworkMediaView.window && !gCCAArtworkMediaView.isAnimating) [gCCAArtworkMediaView startAnimating];
        }
    }
    BOOL hasMedia=(frames.count>0);
    if (outHasMedia) *outHasMedia=hasMedia;
    if (!hasMedia) {
        if (gCCAArtworkMediaView) { gCCAArtworkMediaView.hidden=YES; if (gCCAArtworkMediaView.isAnimating) [gCCAArtworkMediaView stopAnimating]; }
        return;
    }
    if (!gCCAArtworkMediaView) {
        gCCAArtworkMediaView=[[UIImageView alloc] initWithFrame:artworkFrame];
        gCCAArtworkMediaView.contentMode=UIViewContentModeScaleAspectFill;
        gCCAArtworkMediaView.userInteractionEnabled=NO;
        gCCAArtworkMediaView.animationImages=frames;
        gCCAArtworkMediaView.animationDuration=MAX(frames.count/lastFPS,0.05);
        gCCAArtworkMediaView.animationRepeatCount=0;
        gCCAArtworkMediaView.layer.cornerRadius=CGRectGetWidth(artworkFrame)*0.22;
        gCCAArtworkMediaView.layer.masksToBounds=YES;
    }
    if (gCCAArtworkMediaView.superview!=nowPlayingView) [nowPlayingView addSubview:gCCAArtworkMediaView];
    // frame 变化才更新 (避免每次布局重复设 frame/cornerRadius)
    if (!CGRectEqualToRect(gCCAArtworkMediaView.frame, artworkFrame)) {
        gCCAArtworkMediaView.frame=artworkFrame;
        gCCAArtworkMediaView.layer.cornerRadius=CGRectGetWidth(artworkFrame)*0.22;
    }
    gCCAArtworkMediaView.hidden=NO;
    gCCAArtworkMediaView.alpha=1.0;
    if (nowPlayingView.window && !gCCAArtworkMediaView.isAnimating) [gCCAArtworkMediaView startAnimating];
    else if (!nowPlayingView.window && gCCAArtworkMediaView.isAnimating) [gCCAArtworkMediaView stopAnimating];
}
static BOOL CCAIsMediaContext(id context) { return [context respondsToSelector:@selector(moduleIdentifier)] && [((id(*)(id,SEL))objc_msgSend)(context,@selector(moduleIdentifier)) isEqual:kCCAMediaID]; }
static NSArray<NSNumber *> *CCAResizedPreviewSizeForDescendant(UIView *view) { return gCCASize; }
static NSString *CCAModuleIdentifierFromContext(id context) { return [context respondsToSelector:@selector(moduleIdentifier)] ? ((id(*)(id,SEL))objc_msgSend)(context,@selector(moduleIdentifier)) : nil; }
static BOOL CCAIsMediaTile(UIView *view) { if (!gCCAEnabled) return NO; UIView *c=nil; for (UIView *v=view;v;v=v.superview) if ([NSStringFromClass(v.class) isEqual:@"CCUIContentModuleContentContainerView"]) { c=v; break; } if (!c) return NO; if (gCCAExpandedModuleOpen) { BOOL mediaExpanding=[gCCAExpandedModuleIdentifier isEqualToString:kCCAMediaID]; if (!mediaExpanding && !gCCAExpandedModuleIdentifier.length) { @try { mediaExpanding=[[c valueForKey:@"_expanded"] boolValue]; } @catch (__unused NSException *e) {} } if (mediaExpanding) return NO; } return YES; }

static NSUInteger gCCAGeneration = 0;
static NSString *gCCAPhase = @"idle";
// 2.2 copies the product container fallback and records evidence, not media contents.
// 注意: 这里绝不能用 block。clang-18 生成的 arm64e 代码不签名 block invoke
// 指针, 而 libdispatch 在 arm64e 上调用 block 前会认证它, 裸指针必然崩。
// 所以改成同步、无 block 的纯文件写入 (构造阶段同步写反而更安全, 崩溃也不丢日志)。
// 日志已禁用。用可变参数宏展开为空, 连调用点的 stringWithFormat 参数都不会被求值,
// 避免布局高频路径里反复拼字符串造成的卡顿。
#define CCAPlayerLog(...) ((void)0)
static id CCASafeValue(id object, NSString *key) {
    @try { return [object valueForKey:key]; } @catch (__unused NSException *e) { return nil; }
}
static NSString *CCAObjectInfo(id o) { return [NSString stringWithFormat:@"%@:%p",o ? NSStringFromClass([o class]) : @"nil",(__bridge void *)o]; }
// Bounded, structural diagnostics only: no labels, images or media metadata.
static NSString *CCAMaterialInfo(UIView *root) {
    if (!root) return @"none";
    NSMutableArray *queue=[NSMutableArray arrayWithObject:root], *items=[NSMutableArray array];
    for (NSUInteger i=0;i<queue.count && i<64;i++) {
        UIView *v=queue[i]; NSString *name=NSStringFromClass(v.class);
        if ([v isKindOfClass:UIVisualEffectView.class] || [name containsString:@"Material"] || [name containsString:@"Backdrop"] || [name containsString:@"Background"]) {
            [items addObject:[NSString stringWithFormat:@"%@ hidden=%d alpha=%.3f opacity=%.3f window=%d",name,v.hidden,v.alpha,v.layer.opacity,!!v.window]];
        }
        for (UIView *child in v.subviews) if (queue.count<64) [queue addObject:child];
    }
    return items.count ? [items componentsJoinedByString:@";"] : @"none-in-budget";
}
static NSString *CCAViewInfo(UIView *v) {
    id layout=CCASafeValue(v,@"_layout");
    CALayer *presentation=v.layer.presentationLayer;
    CGFloat chainAlpha=1; BOOL chainHidden=NO;
    UIView *ancestor=v;
    for (NSUInteger depth=0;ancestor && depth<32;depth++,ancestor=ancestor.superview) { chainAlpha*=ancestor.alpha; chainHidden=chainHidden || ancestor.hidden; }
    return [NSString stringWithFormat:@"%@ frame=%@ bounds=%@ transform=%@ hidden=%d alpha=%.3f opacity=%.3f attached=%d window=%d presentation=%d presentationOpacity=%.3f chainAlpha=%.3f chainHidden=%d layout=%@",CCAObjectInfo(v),NSStringFromCGRect(v.frame),NSStringFromCGRect(v.bounds),NSStringFromCGAffineTransform(v.transform),v.hidden,v.alpha,v.layer.opacity,!!v.superview,!!v.window,!!presentation,presentation ? presentation.opacity : v.layer.opacity,chainAlpha,chainHidden,[layout isKindOfClass:NSNumber.class] ? layout : @"unknown"];
}

// Independent r8 adapter: compare every ABI type, including self and _cmd.
// NSMethodSignature removes stack offsets, but preserves struct names/fields.
static const void *kCCASettingsMediaIdentity = &kCCASettingsMediaIdentity;
static BOOL CCAFullSignature(Method method, const char *result, NSArray<NSString *> *arguments) {
    if (!method || method_getNumberOfArguments(method)!=arguments.count) return NO;
    NSMethodSignature *s=[NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (!s || strcmp(s.methodReturnType,result)!=0) return NO;
    for (NSUInteger i=0;i<arguments.count;i++) if (strcmp([s getArgumentTypeAtIndex:i],arguments[i].UTF8String)!=0) return NO;
    return YES;
}
static NSString *CCASizingIdentifier(id object) {
    if (!object) return nil;
    if ([objc_getAssociatedObject(object,kCCASettingsMediaIdentity) isEqual:kCCAMediaID]) return kCCAMediaID;
    SEL sel=NSSelectorFromString(@"moduleIdentifier");
    Method method=class_getInstanceMethod(object_getClass(object),sel);
    if (!CCAFullSignature(method,@encode(id),@[@(@encode(id)),@(@encode(SEL))])) return nil;
    id value=((id(*)(id,SEL))objc_msgSend)(object,sel);
    return [value isKindOfClass:NSString.class] && [value isEqual:kCCAMediaID] ? kCCAMediaID : nil;
}
static BOOL CCASizingActive(id object) {
    return gCCAEnabled && gCCASize.count==2 && CCASizingIdentifier(object)!=nil;
}
static void CCASizingProbe(NSString *name, NSString *selector, Method method, BOOL valid) {
    CCAPlayerLog(@"sizing-abi",[NSString stringWithFormat:@"class=%@ presence=%d selector=%@ encoding=%s action=%@",name,NSClassFromString(name)!=Nil,selector,method ? method_getTypeEncoding(method) : "missing",valid ? @"matched" : @"skip"]);
}

// Declaring the actual initializer lets ARC use the init family (+1 result,
// consumed receiver), unlike an unannotated objc_msgSend function pointer.
@interface NSObject (CCASettingsInitializer)
- (instancetype)initWithPortraitLayoutSize:(CCUILayoutSize)portrait landscapeLayoutSize:(CCUILayoutSize)landscape;
@end
static id (*gCCAOriginalModuleSettings)(id, SEL, id, CCUILayoutSize);
static BOOL CCASettingsSignature(Method method, BOOL initializer) {
    if (!method || method_getNumberOfArguments(method)!=4) return NO;
    NSMethodSignature *s=[NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    return strcmp(s.methodReturnType,@encode(id))==0 &&
        strcmp([s getArgumentTypeAtIndex:0],@encode(id))==0 &&
        strcmp([s getArgumentTypeAtIndex:1],@encode(SEL))==0 &&
        strcmp([s getArgumentTypeAtIndex:2],initializer ? @encode(CCUILayoutSize) : @encode(id))==0 &&
        strcmp([s getArgumentTypeAtIndex:3],@encode(CCUILayoutSize))==0;
}
static id CCAReextractModuleSettings(id self, SEL cmd, id identifier, CCUILayoutSize prototype) {
    Class cls=NSClassFromString(@"CCUIModuleSettings");
    Method initializer=class_getInstanceMethod(cls,@selector(initWithPortraitLayoutSize:landscapeLayoutSize:));
    if (gCCAEnabled && [identifier isEqual:kCCAMediaID] && gCCASize.count>=2 && CCASettingsSignature(initializer,YES)) {
        CCUILayoutSize selected={gCCASize[0].unsignedIntegerValue,gCCASize[1].unsignedIntegerValue};
        id result=[[cls alloc] initWithPortraitLayoutSize:selected landscapeLayoutSize:selected];
        if (result) {
            objc_setAssociatedObject(result,kCCASettingsMediaIdentity,kCCAMediaID,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            CCAPlayerLog(@"settings-size",[NSString stringWithFormat:@"media=%@ prototype=(%lu,%lu) returned=(%lu,%lu) action=override",kCCAMediaID,(unsigned long)prototype.width,(unsigned long)prototype.height,(unsigned long)selected.width,(unsigned long)selected.height]);
            return result;
        }
    }
    id original=gCCAOriginalModuleSettings ? gCCAOriginalModuleSettings(self,cmd,identifier,prototype) : nil;
    if ([identifier isEqual:kCCAMediaID]) {
        if (original) objc_setAssociatedObject(original,kCCASettingsMediaIdentity,kCCAMediaID,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        CCAPlayerLog(@"settings-size",[NSString stringWithFormat:@"media=%@ prototype=(%lu,%lu) returnedObject=%d action=original",kCCAMediaID,(unsigned long)prototype.width,(unsigned long)prototype.height,original!=nil]);
    }
    return original;
}
static void CCAInstallModuleSettingsHook(void) {
    if (gCCAOriginalModuleSettings) return;
    Class cls=NSClassFromString(@"CCUIModuleSettingsManager");
    SEL sel=NSSelectorFromString(@"moduleSettingsForModuleIdentifier:prototypeSize:");
    Method method=class_getInstanceMethod(cls,sel);
    Method initializer=class_getInstanceMethod(NSClassFromString(@"CCUIModuleSettings"),@selector(initWithPortraitLayoutSize:landscapeLayoutSize:));
    BOOL valid=CCASettingsSignature(method,NO) && CCASettingsSignature(initializer,YES);
    CCAPlayerLog(@"settings-abi",[NSString stringWithFormat:@"method=%s initializer=%s expectedStruct=%s valid=%d reason=%@",method ? method_getTypeEncoding(method) : "missing",initializer ? method_getTypeEncoding(initializer) : "missing",@encode(CCUILayoutSize),valid,valid ? @"matched" : @"missing-or-encoding-mismatch"]);
    if (valid) MSHookMessageEx(cls,sel,(IMP)CCAReextractModuleSettings,(IMP *)&gCCAOriginalModuleSettings);
}

// Point sizes stay native: no demonstrated grid-to-point conversion exists.
static BOOL (*gCCALayoutAutoSizing)(id,SEL);
static BOOL (*gCCASettingsAutoSizing)(id,SEL);
static CGSize (*gCCAPreferredModuleSize)(id,SEL,id);
static BOOL CCALayoutAutoSizing(id self, SEL cmd) {
    BOOL original=gCCALayoutAutoSizing(self,cmd);
    BOOL override=CCASizingActive(self);
    CCAPlayerLog(@"layout-auto-sizing",[NSString stringWithFormat:@"media=%@ original=%d returned=%d action=%@",CCASizingIdentifier(self) ?: @"unverified",original,override ? NO : original,override ? @"override" : @"original"]);
    return override ? NO : original;
}
static BOOL CCASettingsAutoSizing(id self, SEL cmd) {
    BOOL original=gCCASettingsAutoSizing(self,cmd);
    BOOL override=CCASizingActive(self);
    CCAPlayerLog(@"settings-auto-sizing",[NSString stringWithFormat:@"media=%@ original=%d returned=%d action=%@",CCASizingIdentifier(self) ?: @"unverified",original,override ? NO : original,override ? @"override" : @"original"]);
    return override ? NO : original;
}
static CGSize CCAPreferredModuleSize(id self, SEL cmd, id module) {
    CGSize original=gCCAPreferredModuleSize(self,cmd,module);
    BOOL media=CCASizingActive(module) || CCASizingActive(self);
    CCAPlayerLog(@"preferred-module-size",[NSString stringWithFormat:@"media=%@ original=(%.3f,%.3f) returned=(%.3f,%.3f) action=original reason=%@",media ? kCCAMediaID : @"unverified",original.width,original.height,original.width,original.height,media ? @"no-verified-point-conversion" : @"identity-not-media"]);
    return original;
}
static void CCAInstallAutoSizingHooks(void) {
    NSArray *args=@[@(@encode(id)),@(@encode(SEL))];
    Class layout=NSClassFromString(@"CCUIModuleLayout");
    Class settings=NSClassFromString(@"CCUIModuleSettings");
    SEL autoSel=NSSelectorFromString(@"allowsAutoSizing");
    Method lm=class_getInstanceMethod(layout,autoSel), sm=class_getInstanceMethod(settings,autoSel);
    BOOL lv=CCAFullSignature(lm,@encode(BOOL),args), sv=CCAFullSignature(sm,@encode(BOOL),args);
    CCASizingProbe(@"CCUIModuleLayout",@"allowsAutoSizing",lm,lv);
    CCASizingProbe(@"CCUIModuleSettings",@"allowsAutoSizing",sm,sv);
    if (lv && !gCCALayoutAutoSizing) MSHookMessageEx(layout,autoSel,(IMP)CCALayoutAutoSizing,(IMP *)&gCCALayoutAutoSizing);
    if (sv && !gCCASettingsAutoSizing) MSHookMessageEx(settings,autoSel,(IMP)CCASettingsAutoSizing,(IMP *)&gCCASettingsAutoSizing);
    SEL preferred=NSSelectorFromString(@"preferredSizeForModule:");
    Method pm=class_getInstanceMethod(layout,preferred);
    BOOL pv=CCAFullSignature(pm,@encode(CGSize),@[@(@encode(id)),@(@encode(SEL)),@(@encode(id))]);
    CCASizingProbe(@"CCUIModuleLayout",@"preferredSizeForModule:",pm,pv);
    if (pv && !gCCAPreferredModuleSize) MSHookMessageEx(layout,preferred,(IMP)CCAPreferredModuleSize,(IMP *)&gCCAPreferredModuleSize);
    // Discover unknown allowed/instance-size APIs without calling them or
    // assuming a return collection, rectangle, argument, or class method ABI.
    for (NSString *name in @[@"CCUIModuleLayout",@"CCUILayoutView",@"CCUIModuleSettingsManager",@"CCUIModuleInstanceManager"]) {
        Class cls=NSClassFromString(name);
        CCAPlayerLog(@"sizing-class",[NSString stringWithFormat:@"class=%@ presence=%d",name,cls!=Nil]);
        for (NSNumber *meta in @[@NO,@YES]) {
            unsigned count=0; Method *methods=class_copyMethodList(meta.boolValue ? object_getClass(cls) : cls,&count);
            for (unsigned i=0;i<count;i++) {
                NSString *selector=NSStringFromSelector(method_getName(methods[i]));
                NSString *lower=selector.lowercaseString;
                if ([lower containsString:@"size"] || [lower containsString:@"layoutrect"] || [lower containsString:@"frame"]) {
                    CCAPlayerLog(@"sizing-discovery",[NSString stringWithFormat:@"class=%@ classMethod=%d selector=%@ encoding=%s action=skip reason=unverified-entry",name,meta.boolValue,selector,method_getTypeEncoding(methods[i])]);
                }
            }
            free(methods);
        }
    }
}

static void CCAAnimateDiscreteMediaLayout(UIView *view) {
    if (!view) return;
    // Snapshot handoff is the sole opacity transition. Never fade restored live content again.
    if ([view.layer animationForKey:@"CCAPlayerMediaLayoutFade"]) {
        [view.layer removeAnimationForKey:@"CCAPlayerMediaLayoutFade"];
        CCAPlayerLog(@"animation-cancel",@"kind=layout reason=snapshot-handoff-owns-opacity");
    }
}

// --- Media module internals (structure learned from CC26, credit
// therealhoodboy/CC26). The compact CC tile hosts MRUNowPlayingView with a
// `_layout` ivar (1/2 = expanded platter layouts, skip those), containing
// MRUNowPlayingControlsView -> _headerView (MRUNowPlayingHeaderView with
// _artworkView, native _routingButton, _labelView) + _transportControlsView
// (leftButton/middleButton/rightButton). ---

static UIView *CCAIvarView(id object, const char *name) {
    if (!object) return nil;
    Ivar ivar = class_getInstanceVariable(object_getClass(object), name);
    if (!ivar) return nil;
    id value = object_getIvar(object, ivar);
    return [value isKindOfClass:[UIView class]] ? value : nil;
}

static UIView *CCAMediaAncestorOfClass(UIView *view, NSString *className) {
    // 性能关键: 一次性解析 Class, 循环内用指针比较, 避免每次 NSStringFromClass 分配字符串
    Class target = NSClassFromString(className);
    if (!target) return nil;
    for (UIView *ancestor = view; ancestor; ancestor = ancestor.superview) {
        if (ancestor.class == target) return ancestor;
    }
    return nil;
}

// YES only for media views living inside a Control Center module tile (not the
// lock screen player) while the tile is in its collapsed `_layout`.
static BOOL CCAMediaViewInsideControlCenterTile(UIView *view) {
    if (!gCCAEnabled) return NO;
    UIView *container = CCAMediaAncestorOfClass(view, @"CCUIContentModuleContentContainerView");
    if (!container) return NO;
    // Only the media module's OWN expansion hands the layout back to the
    // system; other modules expanding must not eject the tile from its custom
    // layout (that left it mangled in native form behind the platter). The
    // container's stuck-prone `_expanded` flag is consulted only inside
    // CCAster's own expansion window.
    if (gCCAExpandedModuleOpen) {
        BOOL mediaExpanding = [gCCAExpandedModuleIdentifier isEqualToString:@"com.apple.mediaremote.controlcenter.nowplaying"];
        if (!mediaExpanding && !gCCAExpandedModuleIdentifier.length) {
            @try { mediaExpanding = [[container valueForKey:@"_expanded"] boolValue]; } @catch (__unused NSException *exception) {}
        }
        if (mediaExpanding) return NO;
    }
    UIView *npView = CCAMediaAncestorOfClass(view, @"MRUNowPlayingView");
    if (npView) {
        @try {
            NSInteger layout = [[npView valueForKey:@"_layout"] integerValue];
            if (layout == 1 || layout == 2) return NO;
        } @catch (__unused NSException *exception) {}
    }
    return YES;
}

static NSString *CCAMediaModeForNowPlayingView(UIView *npView) {
    NSArray<NSNumber *> *preview = CCAResizedPreviewSizeForDescendant(npView);
    CGSize size = npView.bounds.size;
    NSUInteger columns = preview.count >= 2 ? preview[0].unsignedIntegerValue : (size.width > 230.0 ? 4 : 2);
    NSUInteger rows = preview.count >= 2 ? preview[1].unsignedIntegerValue :
        (size.height < 100.0 ? 1 : (size.height > 230.0 ? 4 : 2));
    switch (CCAModeForGrid((unsigned)columns,(unsigned)rows)) {
        case CCAThreeByTwo: return @"threeByTwo";
        case CCATwoByThree: return @"twoByThree";
        case CCAWide1: return @"wide1";
        case CCAWide2: return @"wide2";
        case CCAWide4: return @"wide4";
        default: return @"compact";
    }
}

// Scoped to the actual now-playing owner. No background/material hooks.
@interface CCAMediaShellLease : NSObject {
@public
    CCAStateLease<bool> clips;
    CCAStateLease<double> radius;
    CCAStateLease<bool> mask;
    CCAStateLease<unsigned> curve;
}
@property(nonatomic) uint64_t generation;
@property(nonatomic, weak) UIView *wrapper;
@property(nonatomic, weak) UIView *artwork;
@property(nonatomic,strong) NSHashTable *nativeOverrideTargets;
@end
@implementation CCAMediaShellLease
@end
static const void *kCCAShellLeaseKey = &kCCAShellLeaseKey;
static CCAMediaShellLease *CCAShellLease(UIView *view, BOOL create) {
    CCAMediaShellLease *lease = objc_getAssociatedObject(view,kCCAShellLeaseKey);
    if (!lease && create) {
        lease = [CCAMediaShellLease new];
        objc_setAssociatedObject(view,kCCAShellLeaseKey,lease,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return lease;
}
static unsigned CCACurveValue(CALayer *layer) {
    if ([layer.cornerCurve isEqualToString:kCACornerCurveCircular]) return 1;
    if ([layer.cornerCurve isEqualToString:kCACornerCurveContinuous]) return 2;
    return 0; // Unknown native curve: never acquire or replace it.
}
static void CCAShellLog(UIView *np, CCAMediaShellLease *lease, NSString *reason) {
    UIView *wrapper = CCAMediaAncestorOfClass(np,@"MRUControlCenterView");
    CCAPlayerLog(@"shell",[NSString stringWithFormat:@"gen=%llu reason=%@ wrapper=%d ownerMatch=%d npBounds=%@ wrapperBounds=%@ radius=%.3f clips=%d mask=%d owned=%d/%d/%d/%d playerArtworkFieldsOnly=1",(unsigned long long)lease.generation,reason,wrapper!=nil,wrapper==lease.wrapper,NSStringFromCGRect(np.bounds),wrapper ? NSStringFromCGRect(wrapper.bounds) : @"none",np.layer.cornerRadius,np.clipsToBounds,np.layer.masksToBounds,lease->clips.owned,lease->radius.owned,lease->mask.owned,lease->curve.owned]);
}
static void CCARestoreMaterial(UIView *np, uint64_t token);
static uint64_t CCARestoreMusicCorners(UIView *np) {
    CCAMediaShellLease *lease = CCAShellLease(np,NO);
    if (!lease) return 0;
    uint64_t token = lease.generation;
    CCARestoreMaterial(np,token);
    bool b = false; double d = 0; unsigned c = 0;
    BOOL overwritten = lease->clips.owned && np.clipsToBounds != lease->clips.writtenValue;
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    if (lease->clips.release(np.clipsToBounds,token,b)) np.clipsToBounds=b;
    UIView *artwork = lease.artwork;
    if (artwork) {
        overwritten |= (lease->radius.owned && artwork.layer.cornerRadius != lease->radius.writtenValue) ||
            (lease->mask.owned && artwork.layer.masksToBounds != lease->mask.writtenValue) ||
            (lease->curve.owned && CCACurveValue(artwork.layer) != lease->curve.writtenValue);
        if (lease->radius.release(artwork.layer.cornerRadius,token,d)) artwork.layer.cornerRadius=d;
        if (lease->mask.release(artwork.layer.masksToBounds,token,b)) artwork.layer.masksToBounds=b;
        if (lease->curve.release(CCACurveValue(artwork.layer),token,c)) artwork.layer.cornerCurve=c==2 ? kCACornerCurveContinuous : kCACornerCurveCircular;
    } else {
        lease->radius.owned=false; lease->mask.owned=false; lease->curve.owned=false;
    }
    [CATransaction commit];
    ++lease.generation;
    CCAShellLog(np,lease,overwritten ? @"native-overwrite-preserved" : @"restore-before-native-layout");
    return lease.generation;
}
static void CCAApplyCompactMusicCorners(UIView *np) {
    CCAMediaShellLease *lease=CCAShellLease(np,YES);
    if (!CCAMediaViewInsideControlCenterTile(np)) {
        CCAShellLog(np,lease,@"skip-native-expanded-or-outside-tile"); return;
    }
    UIView *wrapper=CCAMediaAncestorOfClass(np,@"MRUControlCenterView");
    if (!wrapper) { CCAShellLog(np,lease,@"skip-unresolved-wrapper"); return; }
    lease.wrapper=wrapper;
    if (lease->clips.acquire(np.clipsToBounds,true,lease.generation)) np.clipsToBounds=YES;
    CCAShellLog(np,lease,@"compact-player-clips-material-resolved-separately");
}
static void CCAApplyArtworkCorners(UIView *np, UIView *artwork, CGFloat requestedRadius) {
    CCAMediaShellLease *lease=CCAShellLease(np,YES);
    if (lease.artwork && lease.artwork!=artwork) return;
    lease.artwork=artwork;
    if (lease->radius.acquire(artwork.layer.cornerRadius,requestedRadius,lease.generation)) artwork.layer.cornerRadius=requestedRadius;
    unsigned current=CCACurveValue(artwork.layer);
    if (current && lease->curve.acquire(current,2,lease.generation)) artwork.layer.cornerCurve=kCACornerCurveContinuous;
    if (lease->mask.acquire(artwork.layer.masksToBounds,true,lease.generation)) artwork.layer.masksToBounds=YES;
}

// 0.3.10 0x5776c sibling relation; 0x56654 conditional layer restore.
// Source ownership is supplied by the active transition token, never a weak registry.
static void CCARegisterShellSource(id source) {
    // Keep the collection hook harmless; layout-size source propagation is intentionally ignored.
    (void)source;
}
@interface CCAMaterialLease : NSObject {
@public
    CCAStateLease<double> radius;
    CCAStateLease<bool> clips;
    CCAStateLease<unsigned> curve;
}
@property(nonatomic,weak) id source;
@property(nonatomic,weak) UIViewController *controller;
@property(nonatomic,weak) UIView *player;
@property(nonatomic,weak) UIView *target;
@property(nonatomic,weak) UIView *parent;
@property(nonatomic,weak) UIWindow *window;
@property(nonatomic) uint64_t generation;
@property(nonatomic) BOOL compact;
@end
@implementation CCAMaterialLease
@end
static const void *kCCAMaterialLeaseKey=&kCCAMaterialLeaseKey;
static void CCAMaterialLog(NSString *event, UIView *np, UIView *v, id source, uint64_t generation, NSString *reason) {
    CCAPlayerLog(@"shell",[NSString stringWithFormat:@"event=%@ gen=%llu source=%p player=%p class=%@ address=%p parent=%p frame=%@ bounds=%@ window=%p radius=%.3f clips=%d curve=%@ nativeMask=%p maskClass=%@ reason=%@",event,(unsigned long long)generation,(__bridge void *)source,(__bridge void *)np,NSStringFromClass(v.class),(__bridge void *)v,(__bridge void *)v.superview,NSStringFromCGRect(v.frame),NSStringFromCGRect(v.bounds),(__bridge void *)v.window,v.layer.cornerRadius,v.layer.masksToBounds,v.layer.cornerCurve,(__bridge void *)v.layer.mask,NSStringFromClass(v.layer.mask.class),reason]);
}
static void CCARestoreMaterial(UIView *np, uint64_t token) {
    CCAMaterialLease *s=objc_getAssociatedObject(np,kCCAMaterialLeaseKey);
    if (!s || s.generation!=token) return;
    UIView *v=s.target;
    if (v) {
        double r=0; bool b=false; unsigned c=0;
        BOOL overwritten=(s->radius.owned && v.layer.cornerRadius!=s->radius.writtenValue) ||
            (s->clips.owned && v.layer.masksToBounds!=s->clips.writtenValue) ||
            (s->curve.owned && CCACurveValue(v.layer)!=s->curve.writtenValue);
        if (overwritten) {
            CCAMediaShellLease *owner=CCAShellLease(np,NO);
            if (!owner.nativeOverrideTargets) owner.nativeOverrideTargets=[NSHashTable weakObjectsHashTable];
            [owner.nativeOverrideTargets addObject:v];
        }
        [CATransaction begin]; [CATransaction setDisableActions:YES];
        if (s->radius.release(v.layer.cornerRadius,token,r)) v.layer.cornerRadius=r;
        if (s->clips.release(v.layer.masksToBounds,token,b)) v.layer.masksToBounds=b;
        if (s->curve.release(CCACurveValue(v.layer),token,c)) v.layer.cornerCurve=c==2 ? kCACornerCurveContinuous : kCACornerCurveCircular;
        [CATransaction commit];
        CCAMaterialLog(@"restore",np,v,s.source,token,overwritten ? @"native-overwrite-preserved-abandon" : @"saved-native-values");
    }
    objc_setAssociatedObject(np,kCCAMaterialLeaseKey,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
static UIViewController *CCAShellControllerForPlayer(id source, UIView *np) {
    if (!CCAExpansionIsMedia(source)) return nil;
    NSMutableArray *queue=[NSMutableArray array];
    for (id o in CCASourceGraph(source)) if ([o isKindOfClass:UIViewController.class] && ![queue containsObject:o]) [queue addObject:o];
    UIViewController *found=nil; NSUInteger matches=0;
    for (NSUInteger i=0;i<queue.count && i<64;i++) {
        UIViewController *c=queue[i];
        if ([NSStringFromClass(c.class) isEqual:@"MRUControlCenterViewController"]) {
            id npc=CCASafeValue(c,@"nowPlayingViewController");
            UIView *actual=CCASafeValue(c,@"nowPlayingView");
            if (!actual && [npc isKindOfClass:UIViewController.class]) actual=[npc viewIfLoaded];
            UIView *wrapper=CCAMediaAncestorOfClass(np,@"MRUControlCenterView");
            if (actual==np && wrapper && [c viewIfLoaded]==wrapper && np.window && wrapper.window==np.window) { found=c; ++matches; }
        }
        for (UIViewController *child in c.childViewControllers) if (queue.count<64 && ![queue containsObject:child]) [queue addObject:child];
    }
    return matches==1 ? found : nil;
}
static void CCAApplyNativeShellCorners(UIView *np) {
    CCAMediaShellLease *owner=CCAShellLease(np,YES);
    if (!gCCAEnabled || !np.superview || !np.window) { CCARestoreMaterial(np,owner.generation); return; }
    CCAShellSourceToken *token=gCCAShellSourceToken;
    id source=nil; UIViewController *controller=nil; NSUInteger owners=0;
    NSString *tokenReason=nil;
    if (CCAShellTokenIsActive(token) && token.generation==gCCAGeneration && token.moduleIdentifier.length &&
        [token.moduleIdentifier isEqualToString:kCCAMediaID] && token.module &&
        (!token.source || CCACompactMediaControllerForSource(token.source)==token.module)) {
        UIViewController *resolved=token.source ? CCAShellControllerForPlayer(token.source,np) : token.owner;
        id actual=CCASafeValue(resolved,@"nowPlayingView");
        if (!actual) { id npc=CCASafeValue(resolved,@"nowPlayingViewController"); if ([npc isKindOfClass:UIViewController.class]) actual=[npc viewIfLoaded]; }
        UIView *wrapper=CCAMediaAncestorOfClass(np,@"MRUControlCenterView");
        if (resolved && resolved==token.owner && actual==np && wrapper && [resolved viewIfLoaded]==wrapper) {
            source=token.source; controller=resolved; owners=1; tokenReason=token.source ? @"source-token-owner-match" : @"source-token-owner-match-source-empty-active-owner";
        } else tokenReason=@"source-token-owner-mismatch";
    } else tokenReason=token ? @"source-token-expired-or-module-mismatch" : @"source-token-missing";
    CCAShellTokenFacts tokenFacts={CCAShellTokenIsActive(token),token && token.generation==gCCAGeneration,token && [token.moduleIdentifier isEqualToString:kCCAMediaID],owners==1,token.source!=nil,source==token.source};
    const char *tokenRejection=CCAShellTokenRejection(tokenFacts);
    if (tokenRejection) owners=0;
    CCAPlayerLog(@"shell",[NSString stringWithFormat:@"source-token gen=%lu token=%p source=%p owner=%@ module=%@ ownerMatch=%d reason=%@",(unsigned long)token.generation,(__bridge void *)token,(__bridge void *)token.source,CCAObjectInfo(token.owner),CCAObjectInfo(token.module),owners==1,tokenRejection ? [NSString stringWithUTF8String:tokenRejection] : tokenReason]);
    BOOL compact=CCAMediaViewInsideControlCenterTile(np);
    CCAMaterialLease *previous=objc_getAssociatedObject(np,kCCAMaterialLeaseKey);
    if (previous && (previous.source!=source || previous.controller!=controller || previous.parent!=np.superview || previous.window!=np.window || previous.compact!=compact)) CCARestoreMaterial(np,owner.generation);
    NSMutableArray<UIView *> *accepted=[NSMutableArray array];
    for (UIView *v in np.superview.subviews) {
        CCAShellCandidateFacts facts={NSStringFromClass(v.class).UTF8String,v!=np,v.superview==np.superview,CGRectEqualToRect(v.frame,np.frame),CGSizeEqualToSize(v.bounds.size,np.bounds.size),owners==1,v.window!=nil && v.window==np.window};
        const char *rejection=CCAShellCandidateRejection(facts);
        CCAMaterialLog(@"candidate",np,v,source,owner.generation,rejection ? [NSString stringWithUTF8String:rejection] : @"accept-geometric-source-match");
        if (!rejection) [accepted addObject:v];
    }
    if (!CCAShellUniqueCandidate(accepted.count)) {
        CCARestoreMaterial(np,owner.generation);
        CCAMaterialLog(@"skip",np,np,source,owner.generation,@"candidate-not-unique-or-owner-unresolved"); return;
    }
    UIView *v=accepted.firstObject;
    if ([owner.nativeOverrideTargets containsObject:v]) {
        CCAMaterialLog(@"skip",np,v,source,owner.generation,@"native-overwrite-target-abandoned"); return;
    }
    previous=objc_getAssociatedObject(np,kCCAMaterialLeaseKey);
    if (previous && previous.target!=v) { CCARestoreMaterial(np,owner.generation); previous=nil; }
    if (previous) return; // Never reacquire an overwritten property in this layout generation.
    // Radius provenance: current native player model, after pre-layout release and %orig.
    // No configuration guess, artwork radius, or copied 28-point default.
    double requested=np.layer.cornerRadius;
    UIView *wrapper=CCAMediaAncestorOfClass(np,@"MRUControlCenterView");
    if (!CCAShellValidatedNativeRadius(requested,np.bounds.size.width,np.bounds.size.height) || np.layer.mask || v.layer.mask || wrapper.layer.mask) {
        CCAMaterialLog(@"skip",np,v,source,owner.generation,@"invalid-native-player-radius-or-native-mask-conflict"); return;
    }
    CCAMaterialLease *s=[CCAMaterialLease new]; s.source=source; s.controller=controller; s.player=np; s.target=v; s.parent=np.superview; s.window=np.window; s.generation=owner.generation; s.compact=compact;
    objc_setAssociatedObject(np,kCCAMaterialLeaseKey,s,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    CCAMaterialLog(@"attach",np,v,source,s.generation,compact ? @"compact-native-player-radius" : @"expanded-native-player-radius");
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    BOOL wrote=NO;
    if (s->radius.acquire(v.layer.cornerRadius,requested,s.generation)) { v.layer.cornerRadius=requested; wrote=YES; }
    if (s->clips.acquire(v.layer.masksToBounds,true,s.generation)) { v.layer.masksToBounds=YES; wrote=YES; }
    unsigned nativeCurve=CCACurveValue(v.layer), requestedCurve=CCACurveValue(np.layer);
    if (nativeCurve && requestedCurve && s->curve.acquire(nativeCurve,requestedCurve,s.generation)) { v.layer.cornerCurve=requestedCurve==2 ? kCACornerCurveContinuous : kCACornerCurveCircular; wrote=YES; }
    [CATransaction commit];
    CCAMaterialLog(wrote ? @"write" : @"skip",np,v,source,s.generation,wrote ? @"leased-model-fields" : @"already-native-no-owned-fields");
}

// Bug 1 修复: bg 的宿主不再是 np 本身, 而是"承载可见表面的外层容器"。
// 优先级: CCAApplyNativeShellCorners 已写好圆角的 lease 目标 v
//   → CCUIContentModuleContentContainerView 祖先 → 兜底 np 自身。
// 原因: np (MRUNowPlayingView) 是内容层, 它到外层 platter 圆角表面之间还有
//   一圈 padding; bg 只铺 np.bounds 会露出这圈细缝。
static UIView *CCABackgroundHostView(UIView *np) {
    CCAMaterialLease *s=objc_getAssociatedObject(np,kCCAMaterialLeaseKey);
    UIView *v=s.target;
    if (v && v.window==np.window && v.superview==np.superview) return v;
    UIView *container=CCAMediaAncestorOfClass(np,@"CCUIContentModuleContentContainerView");
    return container ?: np;
}

// Only MRUNowPlayingView._artworkView of class MRUArtworkView is eligible.
// No artwork/image replacement and no descendant UIImageView hiding.
static const void *kCCAPlaceholderSaved=&kCCAPlaceholderSaved;
static const void *kCCAPlaceholderDiagnostic=&kCCAPlaceholderDiagnostic;
static void (*gCCAArtworkSetPlaceholder)(id,SEL,BOOL);
static BOOL CCAOwnsArtwork(UIView *artwork) {
    Class cls=NSClassFromString(@"MRUArtworkView");
    UIView *np=CCAMediaAncestorOfClass(artwork,@"MRUNowPlayingView");
    return cls && [artwork isKindOfClass:cls] && np && CCAIvarView(np,"_artworkView")==artwork && CCAMediaViewInsideControlCenterTile(np);
}
static BOOL CCAPlaceholderABI(Class cls) {
    Method get=class_getInstanceMethod(cls,NSSelectorFromString(@"showPlaceholder"));
    Method set=class_getInstanceMethod(cls,NSSelectorFromString(@"setShowPlaceholder:"));
    if (!get || !set) return NO;
    NSMethodSignature *g=[NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(get)];
    NSMethodSignature *s=[NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(set)];
    return g.numberOfArguments==2 && !strcmp(g.methodReturnType,@encode(BOOL)) &&
        !strcmp([g getArgumentTypeAtIndex:0],@encode(id)) && !strcmp([g getArgumentTypeAtIndex:1],@encode(SEL)) &&
        s.numberOfArguments==3 && !strcmp(s.methodReturnType,@encode(void)) &&
        !strcmp([s getArgumentTypeAtIndex:0],@encode(id)) && !strcmp([s getArgumentTypeAtIndex:1],@encode(SEL)) &&
        !strcmp([s getArgumentTypeAtIndex:2],@encode(BOOL));
}
static void CCAControlArtworkPlaceholder(UIView *artwork,BOOL compact) {
    if (!artwork) return;
    Class cls=NSClassFromString(@"MRUArtworkView");
    BOOL available=cls && [artwork isKindOfClass:cls] && gCCAArtworkSetPlaceholder && CCAPlaceholderABI(artwork.class);
    NSNumber *saved=objc_getAssociatedObject(artwork,kCCAPlaceholderSaved);
    if (available && compact && CCAOwnsArtwork(artwork)) {
        if (!saved) {
            BOOL value=((BOOL(*)(id,SEL))objc_msgSend)(artwork,NSSelectorFromString(@"showPlaceholder"));
            objc_setAssociatedObject(artwork,kCCAPlaceholderSaved,@(value),OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        gCCAArtworkSetPlaceholder(artwork,NSSelectorFromString(@"setShowPlaceholder:"),NO);
    } else if (available && saved) {
        objc_setAssociatedObject(artwork,kCCAPlaceholderSaved,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        gCCAArtworkSetPlaceholder(artwork,NSSelectorFromString(@"setShowPlaceholder:"),saved.boolValue);
    }
    NSString *result=!available ? @"unavailable" : (compact && CCAOwnsArtwork(artwork) ? @"suppressed" : @"native-restored");
    if (!available) {
        // ABI 不可用时的兜底: 隐藏系统占位子视图, 让封面区域透明
        for (UIView *sub in artwork.subviews) {
            if ([NSStringFromClass(sub.class) containsString:@"Placeholder"]) sub.hidden=YES;
        }
        artwork.backgroundColor=UIColor.clearColor;
    }
    if (![objc_getAssociatedObject(artwork,kCCAPlaceholderDiagnostic) isEqual:result]) {
        CCAPlayerLog(@"artwork-placeholder",[NSString stringWithFormat:@"class=%@ selectorAvailable=%d result=%@",NSStringFromClass(artwork.class),available,result]);
        objc_setAssociatedObject(artwork,kCCAPlaceholderDiagnostic,result,OBJC_ASSOCIATION_COPY_NONATOMIC);
    }
}
static void CCAArtworkSetPlaceholder(id self,SEL cmd,BOOL value) {
    if (CCAOwnsArtwork((UIView *)self)) {
        // Preserve the latest system request while compact, including playback changes.
        objc_setAssociatedObject(self,kCCAPlaceholderSaved,@(value),OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        gCCAArtworkSetPlaceholder(self,cmd,NO);
    } else {
        objc_setAssociatedObject(self,kCCAPlaceholderSaved,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        gCCAArtworkSetPlaceholder(self,cmd,value);
    }
}
static void CCAInstallArtworkPlaceholderHook(void) {
    if (gCCAArtworkSetPlaceholder) return;
    Class cls=NSClassFromString(@"MRUArtworkView");
    BOOL available=CCAPlaceholderABI(cls);
    CCAPlayerLog(@"artwork-availability",[NSString stringWithFormat:@"MRUArtworkView=%d showPlaceholder/setShowPlaceholder:=%d",!!cls,available]);
    if (available) MSHookMessageEx(cls,NSSelectorFromString(@"setShowPlaceholder:"),(IMP)CCAArtworkSetPlaceholder,(IMP *)&gCCAArtworkSetPlaceholder);
}

// Mode for any descendant of the now playing view; nil when CCAster should
// leave the native layout alone entirely.
static NSString *CCAActiveMediaMode(UIView *descendant) {
    UIView *npView = CCAMediaAncestorOfClass(descendant, @"MRUNowPlayingView");
    if (!npView || !CCAMediaViewInsideControlCenterTile(npView)) return nil;
    NSString *stored = objc_getAssociatedObject(npView, kCCANowPlayingLayoutModeKey);
    return stored ?: CCAMediaModeForNowPlayingView(npView);
}

static void CCAAdjustMediaLabelFonts(UIView *view, BOOL isTitle) {
    CGFloat textScale = CCAReadTextScale();
    for (UIView *subview in view.subviews) {
        if ([subview isKindOfClass:[UILabel class]]) {
            UILabel *label = (UILabel *)subview;
            label.font = [UIFont systemFontOfSize:13.0 * textScale weight:isTitle ? UIFontWeightSemibold : UIFontWeightRegular];
            label.adjustsFontSizeToFitWidth = YES;
            label.minimumScaleFactor = 0.7;
            label.textAlignment = NSTextAlignmentLeft;
        } else {
            CCAAdjustMediaLabelFonts(subview, isTitle);
        }
    }
}

// The system dims/hides pieces of the compact label stack for its own layout;
// force children visible whenever CCAster owns the geometry.
static void CCAForceMediaSubviewAlphas(UIView *view) {
    for (UIView *subview in view.subviews) {
        if (!subview.hidden) subview.layer.opacity = 1.0;
    }
}

// Layout verified against the live iOS 16.5 hierarchy: every
// component is a direct child of MRUNowPlayingView — _artworkView (with its
// own placeholder system), _headerView (hosting _labelView + _routingButton),
// _timeControlsView, _transportControlsView, _volumeControlsView. The header
// is kept full-bleed so its children can be placed in tile coordinates; the
// sibling control strips are fronted above it for touch priority.
static void CCAConfigureNowPlayingLayout(UIView *nowPlayingView) {
    if (!nowPlayingView) return;
    if (!CCAMediaViewInsideControlCenterTile(nowPlayingView)) {
        CCAControlArtworkPlaceholder(CCAIvarView(nowPlayingView, "_artworkView"),NO);
        // 离开 tile 模式 (锁屏/展开态) 移除背景。
        // 关键: sig 必须与 bg 同步清除, 否则关闭展开回到紧凑态时,
        // CCAUpdateBackground 的 sig 比较相等而永不重建 (长按后视频消失的根因)。
        objc_setAssociatedObject(nowPlayingView, kCCABackgroundSigKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        CCARemoveBackground(nowPlayingView);  // 离开 tile 模式 (锁屏/展开态) 移除背景
        // Leaving CCAster's tile modes (expansion, platter handoff): drop the
        // stored mode and give the wrapper its corner chrome back so the
        // native expanded layout isn't missing pieces.
        if (objc_getAssociatedObject(nowPlayingView, kCCANowPlayingLayoutModeKey)) {
            objc_setAssociatedObject(nowPlayingView, kCCANowPlayingLayoutModeKey, nil, OBJC_ASSOCIATION_COPY_NONATOMIC);
            UIView *wrapper = CCAMediaAncestorOfClass(nowPlayingView, @"MRUControlCenterView");
            UIView *cornerRouting = CCAIvarView(wrapper, "_routingButton");
            UIView *cornerMore = CCAIvarView(wrapper, "_moreButton");
            if (cornerRouting) { cornerRouting.hidden = NO; cornerRouting.alpha = 1.0; }
            if (cornerMore) { cornerMore.hidden = NO; cornerMore.alpha = 1.0; }
            // The expanded platter reuses these exact subviews (_layout flip),
            // so every tile-mode override must be handed back to the system:
            // forced hidden/alpha on time & volume strips, the hidden rewind
            // button, the header play/pause button, and artwork styling.
            UIView *artwork = CCAIvarView(nowPlayingView, "_artworkView");
            UIView *header = CCAIvarView(nowPlayingView, "_headerView");
            UIView *time = CCAIvarView(nowPlayingView, "_timeControlsView");
            UIView *transport = CCAIvarView(nowPlayingView, "_transportControlsView");
            UIView *volume = CCAIvarView(nowPlayingView, "_volumeControlsView");
            [CATransaction begin]; [CATransaction setDisableActions:YES];
                if (artwork) {
                    artwork.backgroundColor = UIColor.clearColor;
                    // Corner/mask lease was released before native layout.
                }
                for (UIView *strip in @[time ?: (id)NSNull.null, volume ?: (id)NSNull.null]) {
                    if ((id)strip == NSNull.null) continue;
                    strip.hidden = NO;
                    @try {
                        NSString *flagKey = strip == time ? @"showTimeControlsView" : @"showVolumeControlsView";
                        strip.alpha = [[nowPlayingView valueForKey:flagKey] boolValue] ? 1.0 : 0.0;
                    } @catch (__unused NSException *exception) { strip.alpha = 1.0; }
                    strip.layer.opacity = strip.alpha;
                }
                UIView *leftButton = CCAIvarView(transport, "_leftButton");
                UIView *stripRouting = CCAIvarView(transport, "_routingButton");
                UIView *leadingButton = CCAIvarView(transport, "_leadingButton");
                if (leftButton) { leftButton.hidden = NO; leftButton.alpha = 1.0; }
                if (stripRouting) stripRouting.hidden = NO;
                if (leadingButton) leadingButton.hidden = NO;
                UIView *headerTransport = CCAIvarView(header, "_transportButton");
                if (headerTransport) headerTransport.hidden = NO;
            [CATransaction commit];
            [nowPlayingView setNeedsLayout];
        }
        return;
    }
    NSString *mode = CCAMediaModeForNowPlayingView(nowPlayingView);
    NSString *previous = objc_getAssociatedObject(nowPlayingView, kCCANowPlayingLayoutModeKey);
    objc_setAssociatedObject(nowPlayingView, kCCANowPlayingLayoutModeKey, mode, OBJC_ASSOCIATION_COPY_NONATOMIC);

    UIView *artwork = CCAIvarView(nowPlayingView, "_artworkView");
    UIView *header = CCAIvarView(nowPlayingView, "_headerView");
    UIView *time = CCAIvarView(nowPlayingView, "_timeControlsView");
    UIView *transport = CCAIvarView(nowPlayingView, "_transportControlsView");
    UIView *volume = CCAIvarView(nowPlayingView, "_volumeControlsView");
    if (!header || !transport) return;

    BOOL wide1 = [mode isEqualToString:@"wide1"];
    BOOL wide2 = [mode isEqualToString:@"wide2"];
    BOOL wide4 = [mode isEqualToString:@"wide4"];
    BOOL threeByTwo = [mode isEqualToString:@"threeByTwo"];
    BOOL twoByThree = [mode isEqualToString:@"twoByThree"];
    BOOL showsTime = wide2 || wide4 || threeByTwo;
    BOOL showsVolume = wide4;
    BOOL timeOn = showsTime && CCAReadShowProgress();
    CGFloat W = CGRectGetWidth(nowPlayingView.bounds);
    CCAGeometry geometry=CCANewGeometry(threeByTwo ? CCAThreeByTwo : CCATwoByThree,W,CGRectGetHeight(nowPlayingView.bounds));

    [CATransaction begin]; [CATransaction setDisableActions:YES];
        CCAApplyCompactMusicCorners(nowPlayingView);
        header.frame = nowPlayingView.bounds;
        // The MRUControlCenterView wrapper draws its own corner routing
        // indicator and "more" button; CCAster's header routing button is the
        // sole routing control in every custom layout.
        UIView *wrapper = CCAMediaAncestorOfClass(nowPlayingView, @"MRUControlCenterView");
        UIView *cornerRouting = CCAIvarView(wrapper, "_routingButton");
        UIView *cornerMore = CCAIvarView(wrapper, "_moreButton");
        if (cornerRouting) { cornerRouting.hidden = YES; cornerRouting.alpha = 0.0; }
        if (cornerMore) { cornerMore.hidden = YES; cornerMore.alpha = 0.0; }

        CGRect artworkFrame, transportFrame, timeFrame = CGRectZero, volumeFrame = CGRectZero;
        if (threeByTwo || twoByThree) {
            artworkFrame = CGRectMake(geometry.artwork.x,geometry.artwork.y,geometry.artwork.w,geometry.artwork.h);
            transportFrame = CGRectMake(geometry.transport.x,geometry.transport.y,geometry.transport.w,geometry.transport.h);
            timeFrame = CGRectMake(geometry.time.x,geometry.time.y,geometry.time.w,geometry.time.h);
        } else if (wide1) {
            artworkFrame = CGRectMake(8.0, 8.0, 51.0, 51.0);
            transportFrame = CGRectMake(170.0, 11.5, 84.0, 44.0);
        } else if (wide2) {
            artworkFrame = CGRectMake(12.0, 12.0, 122.0, 122.0);
            transportFrame = CGRectMake(142.0, 54.0, 140.0, 44.0);
            timeFrame = CGRectMake(142.0, 96.0, W - 162.0, 44.0);
        } else if (wide4) {
            artworkFrame = CGRectMake(16.0, 16.0, 96.0, 96.0);
            timeFrame = CGRectMake(20.0, 116.0, W - 40.0, 44.0);
            transportFrame = CGRectMake(52.0, 162.0, W - 104.0, 44.0);
            volumeFrame = CGRectMake(20.0, 208.0, W - 40.0, 44.0);
        } else {
            artworkFrame = CGRectMake(11.0, 10.0, 50.0, 50.0);
            transportFrame = CGRectMake(18.0, 100.0, 110.0, 44.0);
        }

        transport.frame = transportFrame;
        // 控制按钮 (播放/暂停/上下一首) 水平/垂直偏移
        id tOffXv = CCAPlayerPreference(@"TransportOffsetX");
        id tOffYv = CCAPlayerPreference(@"TransportOffsetY");
        CGFloat tOffX = [tOffXv isKindOfClass:[NSNumber class]] ? [tOffXv doubleValue] : 0.0;
        CGFloat tOffY = [tOffYv isKindOfClass:[NSNumber class]] ? [tOffYv doubleValue] : 0.0;
        if (tOffX != 0.0 || tOffY != 0.0) {
            transport.frame = CGRectMake(transportFrame.origin.x + tOffX, transportFrame.origin.y + tOffY, transportFrame.size.width, transportFrame.size.height);
        }
        // 未播放(无媒体)时自动隐藏进度条与控制按钮
        BOOL idle = CCAMediaNotPlaying(nowPlayingView) && CCAReadHideIdleControls();
        transport.alpha = idle ? 0.0 : 1.0;
        transport.layer.opacity = transport.alpha;
        transport.hidden = idle;

        // 未展开播放界面自定义背景 (png / gif / 视频), 仅控制中心模块内显示
        CCAUpdateBackground(nowPlayingView, NO);

        if (artwork) {
            // 专辑封面: 隐藏 + 缩放 (中心锚点)
            BOOL hideArtwork = CCAReadHideArtwork();
            CGFloat artworkScale = CCAReadArtworkScale();
            CGRect af = artworkFrame;
            if (artworkScale != 1.0) {
                CGFloat cx = CGRectGetMidX(artworkFrame), cy = CGRectGetMidY(artworkFrame);
                af.size.width = artworkFrame.size.width * artworkScale;
                af.size.height = artworkFrame.size.height * artworkScale;
                af.origin.x = cx - af.size.width / 2.0;
                af.origin.y = cy - af.size.height / 2.0;
            }
            // 专辑封面自定义素材 (frames 子文件夹序列帧)
            BOOL hasArtworkMedia = NO;
            if (CCAReadShowArtworkMedia()) {
                CCAUpdateArtworkMedia(nowPlayingView, af, &hasArtworkMedia);
            } else {
                if (gCCAArtworkMediaView) { gCCAArtworkMediaView.hidden=YES; if (gCCAArtworkMediaView.isAnimating) [gCCAArtworkMediaView stopAnimating]; }
            }
            // 隐藏白色占位图 (默认开): 仅「未播放」(无媒体) 时隐藏占位; 播放音乐时显示真实封面
            BOOL hidePlaceholder = CCAReadHideArtworkPlaceholder() && CCAMediaNotPlaying(nowPlayingView);
            artwork.frame = af;
            artwork.hidden = hidePlaceholder || hideArtwork || hasArtworkMedia;
            artwork.alpha = artwork.hidden ? 0.0 : 1.0;
            artwork.layer.opacity = artwork.alpha;
            // 专辑图旋转 (唱片式旋转, 速度可调, 默认关闭需手动打开)
            BOOL rotateArtwork = CCAReadArtworkRotation() && !artwork.hidden;
            if (rotateArtwork) {
                static const void *kRotSpeedKey = &kRotSpeedKey;
                CGFloat rSpeed = CCAReadArtworkRotationSpeed();
                NSNumber *cachedSpeed = objc_getAssociatedObject(artwork, kRotSpeedKey);
                if (!cachedSpeed || fabs(cachedSpeed.doubleValue - rSpeed) > 0.01) {
                    objc_setAssociatedObject(artwork, kRotSpeedKey, @(rSpeed), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    [artwork.layer removeAnimationForKey:@"CCAArtworkRotation"];
                    CABasicAnimation *rot = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
                    rot.fromValue = @0.0;
                    rot.toValue = @(M_PI * 2.0);
                    rot.duration = 10.0 / rSpeed;
                    rot.repeatCount = HUGE_VALF;
                    [artwork.layer addAnimation:rot forKey:@"CCAArtworkRotation"];
                }
            } else {
                [artwork.layer removeAnimationForKey:@"CCAArtworkRotation"];
            }
            // Blank rounded placeholder with a light shade when nothing is
            // playing; MRUArtworkView's own placeholder draws on top when the
            // system provides one.
            artwork.backgroundColor = UIColor.clearColor;
            // 修复隐藏遮罩无效: 关闭系统占位, 让遮罩完全由开关控制
            static SEL spSel = NULL;
            if (!spSel) spSel = NSSelectorFromString(@"setShowPlaceholder:");
            if ([artwork respondsToSelector:spSel]) {
                ((void(*)(id,SEL,BOOL))objc_msgSend)(artwork, spSel, NO);
            }
            UIView *ph = CCAIvarView(artwork, "_placeholderView");
            if (ph) { ph.hidden = YES; ph.alpha = 0.0; ph.layer.opacity = 0.0; }
            // 隐藏类名含 placeholder 的子视图: 只扫一次, 避免每次布局的字符串扫描
            static const void *kCCAPlaceholderSweptKey = &kCCAPlaceholderSweptKey;
            if (!objc_getAssociatedObject(artwork, kCCAPlaceholderSweptKey)) {
                objc_setAssociatedObject(artwork, kCCAPlaceholderSweptKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                for (UIView *sub in artwork.subviews) {
                    if (sub == ph) continue;
                    if ([NSStringFromClass(sub.class).lowercaseString containsString:@"placeholder"]) {
                        sub.hidden = YES; sub.alpha = 0.0; sub.layer.opacity = 0.0;
                    }
                }
            }
            CCAApplyArtworkCorners(nowPlayingView, artwork, CGRectGetWidth(artworkFrame) * 0.22);
            CCAControlArtworkPlaceholder(artwork,YES);
        }
        if (time) {
            time.hidden = !timeOn || idle;
            time.alpha = time.hidden ? 0.0 : 1.0;
            time.layer.opacity = time.alpha;
            if (timeOn && !idle) {
                // 进度条水平/垂直偏移 + 长度缩放 (中心锚点)
                id poxv = CCAPlayerPreference(@"ProgressOffsetX");
                id poyv = CCAPlayerPreference(@"ProgressOffsetY");
                CGFloat pox = [poxv isKindOfClass:[NSNumber class]] ? [poxv doubleValue] : 0.0;
                CGFloat poy = [poyv isKindOfClass:[NSNumber class]] ? [poyv doubleValue] : 0.0;
                CGFloat plen = CCAReadProgressLength();
                CGRect tf = timeFrame;
                if (plen != 1.0) {
                    CGFloat cx = CGRectGetMidX(timeFrame);
                    tf.size.width = timeFrame.size.width * plen;
                    tf.origin.x = cx - tf.size.width / 2.0;
                }
                time.frame = CGRectMake(tf.origin.x + pox, tf.origin.y + poy, tf.size.width, tf.size.height);
                // 去掉时间标签 (只保留进度条)
                for (UIView *sub in time.subviews) {
                    if ([sub isKindOfClass:[UILabel class]]) { sub.hidden = YES; sub.alpha = 0.0; sub.layer.opacity = 0.0; }
                }
                [time setNeedsLayout];
            }
        }
        if (volume) {
            volume.hidden = !showsVolume;
            volume.alpha = showsVolume ? 1.0 : 0.0;
            volume.layer.opacity = volume.alpha;
            if (showsVolume) {
                volume.frame = volumeFrame;
                [volume setNeedsLayout];
            }
        }
        [nowPlayingView bringSubviewToFront:transport];
        if (time && timeOn) [nowPlayingView bringSubviewToFront:time];
        if (volume && showsVolume) [nowPlayingView bringSubviewToFront:volume];
    [CATransaction commit];
    if (previous.length && ![previous isEqualToString:mode]) CCAAnimateDiscreteMediaLayout(nowPlayingView);

    // Commit the internal controls in the same layout pass. The native player
    // otherwise leaves these views dirty until the next run-loop layout pass,
    // which makes the material/background appear one frame late.
    NSArray *internalViews = @[header ?: (id)NSNull.null,
                               artwork ?: (id)NSNull.null,
                               time ?: (id)NSNull.null,
                               transport ?: (id)NSNull.null,
                               volume ?: (id)NSNull.null];
    for (id item in internalViews) {
        if (item == NSNull.null || ![item isKindOfClass:UIView.class]) continue;
        UIView *internal = item;
        [internal setNeedsLayout];
        [internal layoutIfNeeded];
    }
    CCAPlayerLog(@"internal-layout-commit", [NSString stringWithFormat:@"mode=%@ np=%@ header=%@ artwork=%@ time=%@ transport=%@ volume=%@", mode, CCAViewInfo(nowPlayingView), CCAViewInfo(header), CCAViewInfo(artwork), CCAViewInfo(time), CCAViewInfo(transport), CCAViewInfo(volume)]);
}


// Only traverse source-owned object relationships. Never select the first MRU in an overlay.
static NSArray *CCASourceGraph(id source) {
    if (!source) return @[];
    NSMutableArray *queue=[NSMutableArray arrayWithObject:source], *result=[NSMutableArray array];
    NSHashTable *seen=[NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
    for (NSUInteger i=0;i<queue.count && i<32;i++) {
        id o=queue[i]; if ([seen containsObject:o]) continue;
        [seen addObject:o]; [result addObject:o];
        for (NSString *key in @[@"contentModuleContext",@"module",@"contentModule",@"contentViewController",@"contentModuleContentViewController"]) {
            id child=CCASafeValue(o,key);
            if (child && child!=o && ![seen containsObject:child] && queue.count<32) [queue addObject:child];
        }
    }
    return result;
}
static BOOL CCAExpansionIsMedia(id source) {
    for (id o in CCASourceGraph(source)) {
        if ([NSStringFromClass([o class]) isEqual:@"MediaControlsModule"]) return YES;
        for (NSString *key in @[@"moduleIdentifier",@"identifier"]) if ([CCASafeValue(o,key) isEqual:kCCAMediaID]) return YES;
    }
    return NO;
}
static UIViewController *CCAFindMediaController(UIViewController *root) {
    if (!root) return nil;
    NSMutableArray *queue=[NSMutableArray arrayWithObject:root];
    for (NSUInteger i=0;i<queue.count && i<64;i++) {
        UIViewController *c=queue[i];
        if ([NSStringFromClass(c.class) isEqual:@"MRUControlCenterViewController"]) return c;
        for (UIViewController *child in c.childViewControllers) if (queue.count<64 && ![queue containsObject:child]) [queue addObject:child];
    }
    return nil;
}
static UIViewController *CCACompactMediaControllerForSource(id source) {
    if (!CCAExpansionIsMedia(source)) return nil;
    for (id o in CCASourceGraph(source)) {
        if (![o isKindOfClass:UIViewController.class]) continue;
        if (CCAFindMediaController(o)) return o;
    }
    return nil;
}
static UIView *CCAFindPlayerView(UIView *root) {
    if (!root) return nil;
    NSMutableArray *queue=[NSMutableArray arrayWithObject:root];
    for (NSUInteger i=0;i<queue.count && i<256;i++) {
        UIView *v=queue[i];
        if ([NSStringFromClass(v.class) isEqual:@"MRUNowPlayingView"]) return v;
        for (UIView *child in v.subviews) if (queue.count<256) [queue addObject:child];
    }
    return nil;
}
@interface CCAPlayerTransition : NSObject
@property(nonatomic) NSUInteger generation;
@property(nonatomic,strong) id source;
@property(nonatomic,weak) UIViewController *overlay;
@property(nonatomic,strong) UIViewController *module;
@property(nonatomic,strong) UIViewController *media;
@property(nonatomic,weak) UIViewController *outer;
@property(nonatomic,strong) UIView *compactSnapshot;
@property(nonatomic,strong) UIView *expandedSnapshot;
@property(nonatomic,strong) UIWindow *window;
@property(nonatomic) BOOL compactCaptured;
@property(nonatomic) BOOL compactAttached;
@property(nonatomic) BOOL hiddenByUs;
@property(nonatomic) BOOL disposed;
@property(nonatomic) BOOL expandedFinished;
@property(nonatomic) BOOL liveCommitted;
@property(nonatomic) BOOL handoffStarted;
@property(nonatomic) BOOL expandedAnimating;
@property(nonatomic) BOOL compactAnimating;
@property(nonatomic,weak) UIView *hiddenView;
@property(nonatomic) CGFloat savedAlpha;
@property(nonatomic) float savedOpacity;
@property(nonatomic,weak) UIView *captureSurface;
@property(nonatomic) CGRect captureBounds;
@property(nonatomic) CGSize outerCompactSize;
@property(nonatomic,strong) NSArray *materialVisibilitySnapshot;
@end
static NSArray *CCAMaterialVisibilityTargets(CCAPlayerTransition *t) {
    UIView *content=t.module.view.superview;
    if (!content) return @[];
    NSMutableArray *items=[NSMutableArray arrayWithObject:content];
    for (NSString *key in @[@"_materialView", @"_backgroundMaterialView", @"_backgroundView", @"_backgroundContentView", @"_elasticBackgroundContentView"]) {
        @try { id v=[content valueForKey:key]; if ([v isKindOfClass:UIView.class] && [items indexOfObjectIdenticalTo:v]==NSNotFound) [items addObject:v]; } @catch (__unused NSException *e) {}
    }
    return items;
}
static void CCASaveMaterialVisibility(CCAPlayerTransition *t) {
    NSMutableArray *saved=[NSMutableArray array];
    for (UIView *v in CCAMaterialVisibilityTargets(t)) [saved addObject:@{ @"view":v, @"alpha":@(v.alpha), @"opacity":@(v.layer.opacity), @"hidden":@(v.hidden) }];
    t.materialVisibilitySnapshot=saved;
    CCAPlayerLog(@"material-state",[NSString stringWithFormat:@"stage=save count=%lu",(unsigned long)saved.count]);
}
static void CCARestoreMaterialVisibility(CCAPlayerTransition *t, NSString *stage) {
    for (NSDictionary *entry in t.materialVisibilitySnapshot ?: @[]) {
        UIView *v=entry[@"view"]; if (![v isKindOfClass:UIView.class]) continue;
        [CATransaction begin]; [CATransaction setDisableActions:YES]; v.alpha=[entry[@"alpha"] floatValue]; v.layer.opacity=[entry[@"opacity"] floatValue]; v.hidden=[entry[@"hidden"] boolValue]; [CATransaction commit];
        CCAPlayerLog(@"material-state",[NSString stringWithFormat:@"stage=%@ object=%@ alpha=%.3f opacity=%.3f hidden=%d",stage,CCAObjectInfo(v),v.alpha,v.layer.opacity,v.hidden]);
    }
}
@implementation CCAPlayerTransition
@end
static CCAPlayerTransition *gCCATransition;
static BOOL CCAShellTokenIsActive(CCAShellSourceToken *token) {
    CCAPlayerTransition *t=gCCATransition;
    return token && t && !t.disposed && token==gCCAShellSourceToken &&
        token.generation==t.generation && t.generation==gCCAGeneration &&
        token.module==t.module && token.owner==t.media &&
        CCAFindMediaController(t.module)==token.owner &&
        [token.moduleIdentifier isEqualToString:kCCAMediaID];
}
// Release only resources/visibility owned by this transition. Keep callback identity alive on fallback.
static void CCAReleaseTransitionVisuals(CCAPlayerTransition *t) {
    if (!t) return;
    for (NSString *kind in @[@"expanded",@"compact"]) {
        BOOL active=[kind isEqual:@"expanded"] ? t.expandedAnimating : t.compactAnimating;
        if (active) CCAPlayerLog(@"animation-cancel",[NSString stringWithFormat:@"taskGeneration=%lu kind=%@ finished=0 reason=cleanup",(unsigned long)t.generation,kind]);
    }
    t.expandedAnimating=NO; t.compactAnimating=NO;
    [t.compactSnapshot.layer removeAllAnimations]; [t.expandedSnapshot.layer removeAllAnimations];
    [t.compactSnapshot removeFromSuperview]; [t.expandedSnapshot removeFromSuperview];
    if (t.hiddenByUs && t.hiddenView) [CATransaction begin]; [CATransaction setDisableActions:YES]; t.hiddenView.alpha=t.savedAlpha; t.hiddenView.layer.opacity=t.savedOpacity; [CATransaction commit];
    CCAPlayerLog(@"proxy-cleanup",[NSString stringWithFormat:@"generation=%lu expanded=%d compact=%d window=%d",(unsigned long)t.generation,!!t.expandedSnapshot,!!t.compactSnapshot,!!t.window]);
    t.hiddenByUs=NO; t.compactCaptured=NO; t.compactAttached=NO;
    t.compactSnapshot=nil; t.expandedSnapshot=nil; t.hiddenView=nil; t.captureSurface=nil; t.materialVisibilitySnapshot=nil;
    t.window.hidden=YES; t.window.rootViewController=nil; t.window=nil;
}
static void CCACleanupTransition(CCAPlayerTransition *t) {
    if (!t || t.disposed) return;
    t.disposed=YES;
    if (gCCAShellSourceToken.generation==t.generation && gCCAShellSourceToken.source==t.source) {
        CCAPlayerLog(@"shell",[NSString stringWithFormat:@"source-token-expire gen=%lu owner=%@ reason=transition-cleanup",(unsigned long)t.generation,CCAObjectInfo(gCCAShellSourceToken.owner)]);
        gCCAShellSourceToken=nil;
    }
    CCAReleaseTransitionVisuals(t);
}
static BOOL CCACurrent(CCAPlayerTransition *t, NSString *phase, NSString *operation) {
    BOOL valid=t && !t.disposed && t==gCCATransition && t.generation==gCCAGeneration && [gCCAPhase isEqual:phase];
    if (!valid) CCAPlayerLog(@"skip",[NSString stringWithFormat:@"operation=%@ reason=stale-generation-or-phase taskGeneration=%lu expectedPhase=%@",operation,(unsigned long)(t ? t.generation : 0),phase]);
    return valid;
}
static BOOL CCAMatches(CCAPlayerTransition *t,id source) {
    if (!t || !source) return NO;
    if (t.source==source) return YES;
    return CCACompactMediaControllerForSource(source)==t.module && t.module!=nil;
}
static void CCALogTransition(NSString *stage, id source, CCAPlayerTransition *t) {
    CCAPlayerLog(stage,[NSString stringWithFormat:@"source=%@ mediaSource=%d resolvedModule=%@ mediaController=%@ sourceMatch=%d open=%d moduleView={%@} mediaView={%@}",CCAObjectInfo(source),CCAExpansionIsMedia(source),CCAObjectInfo(t.module),CCAObjectInfo(t.media),CCAMatches(t,source),gCCAExpandedModuleOpen,CCAViewInfo(t.module.view),CCAViewInfo(t.media.view)]);
}
static void CCACaptureCompactMediaSnapshot(CCAPlayerTransition *t) {
    UIView *surface=t.module.view.superview ?: t.module.view;
    if (!surface.window || CGRectIsEmpty(surface.bounds)) { CCAPlayerLog(@"skip",@"operation=capture reason=no-window-or-empty-bounds"); return; }
    [surface layoutIfNeeded];
    UIGraphicsBeginImageContextWithOptions(surface.bounds.size,NO,UIScreen.mainScreen.scale);
    if (![surface drawViewHierarchyInRect:surface.bounds afterScreenUpdates:NO]) [surface.layer renderInContext:UIGraphicsGetCurrentContext()];
    UIImage *image=UIGraphicsGetImageFromCurrentImageContext(); UIGraphicsEndImageContext();
    UIView *snapshot=image ? [[UIImageView alloc] initWithImage:image] : [surface snapshotViewAfterScreenUpdates:NO];
    snapshot.userInteractionEnabled=NO; snapshot.layer.cornerRadius=surface.layer.cornerRadius;
    snapshot.layer.cornerCurve=kCACornerCurveContinuous; snapshot.layer.masksToBounds=YES;
    // Original capture stores only. It does not attach a proxy or hide any live view.
    t.compactSnapshot=snapshot;
    t.compactCaptured=(snapshot != nil);
    t.compactAttached=NO;
    t.captureSurface=surface; t.captureBounds=surface.bounds;
    CCAPlayerLog(@"snapshot-captured",[NSString stringWithFormat:@"stored=%d attached=0 liveHidden=0 bounds=%@ surface={%@}",!!snapshot,NSStringFromCGRect(surface.bounds),CCAViewInfo(surface)]);
}
static void CCABeginDismissalProxy(CCAPlayerTransition *t) {
    UIViewController *presented=t.overlay.presentedViewController;
    UIView *surface=presented.presentationController.containerView ?: presented.view;
    UIWindow *sourceWindow=surface.window;
    if (!sourceWindow) { CCAPlayerLog(@"skip",@"operation=dismissal-proxy reason=no-presented-window"); return; }
    UIView *snapshot=[surface snapshotViewAfterScreenUpdates:NO];
    if (!snapshot) return;
    UIWindow *window=sourceWindow.windowScene ? [[UIWindow alloc] initWithWindowScene:sourceWindow.windowScene] : [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    window.frame=UIScreen.mainScreen.bounds; window.backgroundColor=UIColor.clearColor; window.userInteractionEnabled=NO;
    window.windowLevel=MAX(UIWindowLevelAlert+100,sourceWindow.windowLevel+100);
    UIViewController *host=[UIViewController new]; host.view.backgroundColor=UIColor.clearColor;
    window.rootViewController=host; window.hidden=NO;
    snapshot.frame=[host.view convertRect:[surface convertRect:surface.bounds toView:nil] fromView:nil];
    [host.view addSubview:snapshot]; t.window=window; t.expandedSnapshot=snapshot;
    CCAPlayerLog(@"expanded-proxy-attached",CCAViewInfo(snapshot));
}
static void CCAAttachCompactSnapshot(CCAPlayerTransition *t) {
    if (!CCACurrent(t,@"closing",@"attach")) return;
    UIView *live=t.module.view;
    UIView *container=live.superview;
    NSString *reason=nil;
    if (!live || !container) reason=@"missing-live-or-container";
    else if (!t.compactCaptured || !t.compactSnapshot) reason=@"missing-compact-capture";
    else if (!t.expandedSnapshot || !t.window) reason=@"missing-expanded-proxy";
    CCAPlayerLog(@"attach-decision",[NSString stringWithFormat:@"taskGeneration=%lu decision=%@ reason=%@ captured=%d attached=%d captureBounds=%@ containerBounds=%@ sameCaptureSurface=%d",(unsigned long)t.generation,reason ? @"fallback" : @"attach",reason ?: @"ready",t.compactCaptured,t.compactAttached,NSStringFromCGRect(t.captureBounds),NSStringFromCGRect(container.bounds),container==t.captureSurface]);
    if (reason) {
        // Abort the entire snapshot path, while retaining controller restoration at did-close.
        CCAReleaseTransitionVisuals(t);
        t.expandedFinished=YES;
        CCAPlayerLog(@"snapshot-fallback",@"liveHiddenByUs=0 expandedFadeAllowed=0 compactFadeAllowed=0 proxiesReleased=1");
        return;
    }
    // Original source contract: the native reverse animator resizes this container.
    [t.compactSnapshot removeFromSuperview];
    t.compactSnapshot.frame=container.bounds;
    t.compactSnapshot.autoresizingMask=UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    t.compactSnapshot.alpha=0; [container addSubview:t.compactSnapshot];
    [container bringSubviewToFront:t.compactSnapshot];
    t.compactAttached=YES;
    t.hiddenView=live; t.savedAlpha=live.alpha; t.savedOpacity=live.layer.opacity;
    [CATransaction begin]; [CATransaction setDisableActions:YES]; t.hiddenView.alpha=0; t.hiddenView.layer.opacity=0; [CATransaction commit];
    t.hiddenByUs=YES;
    CCAPlayerLog(@"compact-proxy-attached",CCAViewInfo(t.compactSnapshot));
}
static void CCATransitionAnimationLog(CCAPlayerTransition *t, NSString *stage, NSString *kind, BOOL finished) {
    CCAPlayerLog(stage,[NSString stringWithFormat:@"taskGeneration=%lu kind=%@ finished=%d",(unsigned long)t.generation,kind,finished]);
}
static void CCAFinishTransition(CCAPlayerTransition *t) {
    if (!CCACurrent(t,@"settling",@"finish")) return;
    CCACleanupTransition(t); gCCAPhase=@"idle"; CCALogTransition(@"settled",t.source,t); gCCATransition=nil;
}
static void CCATryCompactHandoff(CCAPlayerTransition *t) {
    if (!CCACurrent(t,@"settling",@"handoff") || !t.expandedFinished || !t.liveCommitted || t.handoffStarted) return;
    t.handoffStarted=YES;
    if (!t.compactAttached || !t.compactSnapshot.superview) { CCAFinishTransition(t); return; }
    t.compactAnimating=YES;
    CCATransitionAnimationLog(t,@"animation-create",@"compact",NO);
    CCATransitionAnimationLog(t,@"animation-start",@"compact",NO); t.compactSnapshot.alpha=0;
    t.compactAnimating=NO;
    CCATransitionAnimationLog(t,@"animation-complete",@"compact",YES);
    CCAFinishTransition(t);
}
static void CCAFadeExpandedSnapshot(CCAPlayerTransition *t) {
    if (t.disposed || t!=gCCATransition || t.generation!=gCCAGeneration || !t.compactAttached || !([gCCAPhase isEqual:@"closing"] || [gCCAPhase isEqual:@"settling"])) return;
    if (!t.expandedSnapshot) { t.expandedFinished=YES; if ([gCCAPhase isEqual:@"settling"]) CCATryCompactHandoff(t); return; }
    t.expandedAnimating=YES;
    CCATransitionAnimationLog(t,@"animation-create",@"expanded",NO);
    CCATransitionAnimationLog(t,@"animation-start",@"expanded",NO); t.expandedSnapshot.alpha=0; t.compactSnapshot.alpha=1;
    t.expandedAnimating=NO;
    CCATransitionAnimationLog(t,@"animation-complete",@"expanded",YES);
    if (t.disposed || t!=gCCATransition || t.generation!=gCCAGeneration) return;
    [t.expandedSnapshot.layer removeAllAnimations]; [t.expandedSnapshot removeFromSuperview]; t.expandedSnapshot=nil;
    t.window.hidden=YES; t.window.rootViewController=nil; t.window=nil;
    t.expandedFinished=YES;
    CCAPlayerLog(@"expanded-proxy-removed",@"windowReleased=1");
    if ([gCCAPhase isEqual:@"settling"]) CCATryCompactHandoff(t);
}
static void CCARestorePlayerAfterExpansion(CCAPlayerTransition *t, BOOL custom) {
    if (!CCACurrent(t,custom ? @"settling" : @"closing",@"restore")) return;
    UIViewController *media=t.media;
    if (!media || CCAFindMediaController(t.module)!=media) {
        CCAPlayerLog(@"skip",@"operation=restore reason=controller-missing-or-replaced");
        CCACleanupTransition(t); gCCATransition=nil; gCCAPhase=@"idle";
        gCCAExpandedModuleOpen=NO; gCCAExpandedModuleIdentifier=nil; return;
    }
    SEL transition=NSSelectorFromString(@"didTransitionToExpandedContentMode:");
    SEL update=NSSelectorFromString(@"updateNowPlayingViewControllerLayout");
    if ([media respondsToSelector:transition]) ((void(*)(id,SEL,BOOL))objc_msgSend)(media,transition,NO);
    if ([media respondsToSelector:update]) ((void(*)(id,SEL))objc_msgSend)(media,update);
    id np=CCASafeValue(media,@"nowPlayingViewController");
    if (![np isKindOfClass:UIViewController.class]) np=nil;
    SEL setLayout=NSSelectorFromString(@"setLayout:");
    SEL updateLayout=NSSelectorFromString(@"updateLayout");
    if ([np respondsToSelector:setLayout]) ((void(*)(id,SEL,NSInteger))objc_msgSend)(np,setLayout,0);
    if ([np respondsToSelector:updateLayout]) ((void(*)(id,SEL))objc_msgSend)(np,updateLayout);
    [media.view setNeedsLayout]; [media.view layoutIfNeeded];
    UIView *view=CCAFindPlayerView(media.view);
    if ([view respondsToSelector:setLayout]) ((void(*)(id,SEL,NSInteger))objc_msgSend)(view,setLayout,0);
    [view setNeedsLayout]; [view layoutIfNeeded];
    if (custom && view) {
        objc_setAssociatedObject(view,kCCANowPlayingLayoutModeKey,nil,OBJC_ASSOCIATION_COPY_NONATOMIC);
        [view setNeedsLayout]; [view layoutIfNeeded]; CCAConfigureNowPlayingLayout(view);
        // 加固: 展开期间 sig 已在"离开 tile"路径清掉, 这里强制走一次背景重建检查,
        // 不必等下一个 ≥2s 的节流窗口, 保证关闭展开后视频立即恢复。
        CCAUpdateBackground(view, YES);
    }
    CCAPlayerLog(@"restore",[NSString stringWithFormat:@"customRequested=%d customApplied=%d transitionInvoked=%d updateInvoked=%d setLayoutInvoked=%d npController=%@ playerView={%@} containerView={%@}",custom,custom && view!=nil,[media respondsToSelector:transition],[media respondsToSelector:update],[np respondsToSelector:setLayout],CCAObjectInfo(np),CCAViewInfo(view),CCAViewInfo(t.module.view.superview)]);
    if (custom) {
        [CATransaction begin]; [CATransaction setDisableActions:YES];
        [t.module.view setNeedsLayout]; [t.module.view layoutIfNeeded];
        if (t.hiddenByUs && t.hiddenView) { t.hiddenView.alpha=t.savedAlpha; t.hiddenView.layer.opacity=t.savedOpacity; }
        [CATransaction commit];
        t.hiddenByUs=NO;
        CCAPlayerLog(@"live-restored",CCAMaterialInfo(t.module.view));
        // 原 CATransaction setCompletionBlock 的逻辑内联到提交之后执行 (无 block)
        if (CCACurrent(t,@"settling",@"live-commit")) {
            t.liveCommitted=YES; CCAPlayerLog(@"live-committed",CCAViewInfo(t.module.view));
            CCATryCompactHandoff(t);
        }
    }
}

// Original coordinator contracts: 7377-7477; only source-owned media containers.
static BOOL CCAOuterClass(id o) {
    Class cls=NSClassFromString(@"CCUIContentModuleContainerViewController");
    return cls && [o isKindOfClass:cls];
}
static NSString *CCAOuterModuleIdentifier(id object) {
    for (NSString *key in @[@"moduleIdentifier", @"_moduleIdentifier"]) {
        @try {
            id value=[object valueForKey:key];
            if ([value isKindOfClass:NSString.class] && [value length]) return value;
        } @catch (__unused NSException *e) {}
    }
    @try {
        id module=[object valueForKey:@"module"];
        id context=[module valueForKey:@"contentModuleContext"];
        id value=[context valueForKey:@"moduleIdentifier"];
        if ([value isKindOfClass:NSString.class] && [value length]) return value;
    } @catch (__unused NSException *e) {}
    return nil;
}
static BOOL CCAOuterMatchesMediaModule(UIViewController *outer, CCAPlayerTransition *t) {
    if (!outer || !t || !t.module) return NO;
    @try { if ([outer valueForKey:@"module"]==t.module || [outer valueForKey:@"contentModule"]==t.module) return YES; } @catch (__unused NSException *e) {}
    NSString *left=CCAOuterModuleIdentifier(outer), *right=CCAOuterModuleIdentifier(t.module);
    return left.length && right.length && [left isEqualToString:right];
}
static BOOL CCAOuterIsMediaOwned(UIViewController *outer, CCAPlayerTransition *t) {
    if (!gCCAEnabled || !CCAOuterClass(outer) || !t || t.disposed || t!=gCCATransition || t.generation!=gCCAGeneration || !CCAExpansionIsMedia(t.source) || !t.media || CCAFindMediaController(t.module)!=t.media) return NO;
    // The native close callback may pass a detached container. The product
    // matches that object by module identity/identifier before parent walking.
    if (CCAOuterMatchesMediaModule(outer,t)) return YES;
    if (CCAFindMediaController(outer)==t.media) return YES;
    NSArray *sourceGraph=CCASourceGraph(t.source), *outerGraph=CCASourceGraph(outer);
    for (id o in outerGraph) if (o!=outer && [sourceGraph indexOfObjectIdenticalTo:o]!=NSNotFound) return YES;
    return NO;
}
static UIViewController *CCAResolveMediaOuter(id passed, CCAPlayerTransition *t) {
    if (CCAOuterIsMediaOwned(passed,t)) return passed;
    // Product-compatible lookup: the close callback may hand us a detached
    // controller, while the live container is still indexed by the overlay.
    NSMutableArray *queue=[NSMutableArray array];
    if (t.overlay) [queue addObject:t.overlay];
    for (NSUInteger i=0;i<queue.count && i<128;i++) {
        id candidate=queue[i];
        if ([candidate isKindOfClass:UIViewController.class] && CCAOuterIsMediaOwned(candidate,t)) return candidate;
        @try { [queue addObjectsFromArray:[candidate childViewControllers] ?: @[]]; } @catch (__unused NSException *e) {}
    }
    for (id o in CCASourceGraph(t.source)) {
        if (![o isKindOfClass:UIViewController.class]) continue;
        UIViewController *p=o;
        for (NSUInteger i=0;p && i<32;i++,p=p.parentViewController) if (CCAOuterIsMediaOwned(p,t)) return p;
    }
    return nil;
}
static UIView *CCAOuterContentView(UIViewController *outer) {
    if (!outer) return nil;
    Class cls=NSClassFromString(@"CCUIContentModuleContentContainerView");
    for (NSString *key in @[@"contentContainerView", @"containerView", @"_containerView", @"_contentContainerView"]) {
        @try {
            id value=[outer valueForKey:key];
            if ([value isKindOfClass:UIView.class] && (!cls || [value isKindOfClass:cls])) return value;
        } @catch (__unused NSException *e) {}
    }
    UIView *root=outer.viewIfLoaded;
    if (!root || !cls) return nil;
    for (UIView *p=root;p && p!=root.window;p=p.superview) if ([p isKindOfClass:cls]) return p;
    NSMutableArray *q=[NSMutableArray arrayWithObject:root]; UIView *found=nil;
    for (NSUInteger i=0;i<q.count && i<128;i++) {
        UIView *v=q[i];
        if ([v isKindOfClass:cls]) { if (found && found!=v) return nil; found=v; }
        for (UIView *s in v.subviews) if (q.count<128) [q addObject:s];
    }
    return found;
}
static NSArray *CCAOuterBackingViews(UIView *content) {
    if (!content) return @[];
    NSMutableArray *result=[NSMutableArray arrayWithObject:content];
    for (NSString *key in @[@"_materialView", @"_backgroundMaterialView", @"_backgroundView", @"_backgroundContentView", @"_elasticBackgroundContentView"]) {
        @try {
            id value=[content valueForKey:key];
            if ([value isKindOfClass:UIView.class] && [result indexOfObjectIdenticalTo:value]==NSNotFound) [result addObject:value];
        } @catch (__unused NSException *e) {}
    }
    return result;
}
static void CCAOuterWriteScalar(UIView *v, const char *name, CGFloat value) {
    Ivar ivar=v ? class_getInstanceVariable(v.class,name) : NULL;
    const char *type=ivar ? ivar_getTypeEncoding(ivar) : NULL;
    NSUInteger size=0; ptrdiff_t offset=ivar ? ivar_getOffset(ivar) : -1;
    if (type && (strcmp(type,"d")==0 || strcmp(type,"f")==0)) NSGetSizeAndAlignment(type,&size,NULL);
    BOOL safe=type && cca_outer::scalarSlot(type[0],size,offset,class_getInstanceSize(v.class));
    if (safe) {
        unsigned char *slot=(unsigned char *)(__bridge void *)v+offset;
        if (type[0]=='d') { double x=value; memcpy(slot,&x,sizeof(x)); }
        else if (type[0]=='f') { float x=value; memcpy(slot,&x,sizeof(x)); }
    }
    CCAPlayerLog(@"outer-ivar",[NSString stringWithFormat:@"object=%@ field=%s type=%s size=%lu offset=%ld write=%d value=%.3f reason=%@",CCAObjectInfo(v),name,type ?: "missing",(unsigned long)size,(long)offset,safe,value,safe ? @"validated-d-or-f" : @"missing-or-unsupported-slot"]);
}
static NSString *CCAOuterLayerInfo(UIView *v) {
    CALayer *l=v.layer, *p=l.presentationLayer;
    return [NSString stringWithFormat:@"%@ radius=%.3f mask=%d animations=%@ presentationFrame=%@ presentationBounds=%@ presentationRadius=%.3f presentationMask=%d",CCAViewInfo(v),l.cornerRadius,l.masksToBounds,l.animationKeys ?: @[],NSStringFromCGRect(p ? p.frame : l.frame),NSStringFromCGRect(p ? p.bounds : l.bounds),p ? p.cornerRadius : l.cornerRadius,p ? p.masksToBounds : l.masksToBounds];
}
static void CCALogMediaOuter(UIViewController *outer, CCAPlayerTransition *t, NSString *stage) {
    UIView *root=outer.viewIfLoaded, *content=CCAOuterContentView(outer);
    UIViewController *presented=t.overlay.presentedViewController;
    UIPresentationController *pc=presented.presentationController;
    id anchor=CCASafeValue(pc,@"anchoringViewController") ?: CCASafeValue(pc,@"_anchoringViewController");
    CCAPlayerLog(@"outer-structure",[NSString stringWithFormat:@"stage=%@ outer=%@ module=%@ context=%@ parent=%@ content=%@ root={%@} contentState={%@} presentation=%@ anchor=%@ presented=%@ presentationWrite=0",stage,CCAObjectInfo(outer),CCAObjectInfo(CCASafeValue(outer,@"module")),CCAObjectInfo(CCASafeValue(outer,@"contentModuleContext")),CCAObjectInfo(outer.parentViewController),CCAObjectInfo(content),CCAOuterLayerInfo(root),CCAOuterLayerInfo(content),CCAObjectInfo(pc),CCAObjectInfo(anchor),CCAObjectInfo(presented)]);
    // Read siblings, never assume every material is the backing plate.
    NSArray *siblings=content.superview.subviews ?: root.superview.subviews;
    NSUInteger n=0;
    for (UIView *v in siblings) if (n++<32) CCAPlayerLog(@"outer-sibling",[NSString stringWithFormat:@"stage=%@ state={%@} write=0",stage,CCAOuterLayerInfo(v)]);
}
static void CCAApplyMediaOuterContract(UIViewController *outer, CCAPlayerTransition *t, NSString *stage) {
    if (!CCAOuterIsMediaOwned(outer,t)) { CCAPlayerLog(@"outer-skip",[NSString stringWithFormat:@"stage=%@ reason=media-source-generation-or-parent-mismatch write=0",stage]); return; }
    UIView *content=CCAOuterContentView(outer);
    // The product uses the live module view's superview when the native
    // container controller is detached during the close callback.
    if (!content && t.module.view) content=t.module.view.superview;
    UIView *root=outer.viewIfLoaded ?: content;
    CCALogMediaOuter(outer,t,stage);
    if (!root || !content || CGRectIsEmpty(content.bounds)) { CCAPlayerLog(@"outer-skip",@"reason=missing-root-or-unambiguous-content write=0"); return; }
    BOOL closing=[gCCAPhase isEqual:@"closing"] || [gCCAPhase isEqual:@"settling"];
    CGFloat transitionRadius=cca_outer::radius(root.bounds.size.width,root.bounds.size.height);
    CGFloat compactRadius=cca_outer::radius(t.outerCompactSize.width,t.outerCompactSize.height);
    // No guessed expanded dimensions during closing. Capture compact bounds before opening.
    if (closing && compactRadius<=0) { CCAPlayerLog(@"outer-skip",@"reason=missing-compact-endpoint write=0"); return; }
    CGFloat r=closing ? compactRadius : transitionRadius;
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    for (UIView *backing in CCAOuterBackingViews(content)) {
        CCAOuterWriteScalar(backing,"_compactContinuousCornerRadius",r);
        if (!closing) CCAOuterWriteScalar(backing,"_expandedContinuousCornerRadius",r);
    }
    // Unlike original 2666-2685, unknown encodings are never treated as float.
    NSMutableArray *q=[NSMutableArray arrayWithArray:CCAOuterBackingViews(content)];
    if ([q indexOfObjectIdenticalTo:root]==NSNotFound) [q addObject:root];
    for (NSUInteger i=0;i<q.count && i<128;i++) {
        UIView *v=q[i]; NSString *name=NSStringFromClass(v.class);
        BOOL surface=[name containsString:@"Material"] || [name containsString:@"VisualEffect"] || [name containsString:@"Platter"] || (closing && [name containsString:@"ContentModule"]);
        BOOL sameSize=fabs(v.bounds.size.width-root.bounds.size.width)<3 && fabs(v.bounds.size.height-root.bounds.size.height)<3;
        if (v==root || (surface && (closing || sameSize))) {
            if (closing) [v.layer removeAnimationForKey:@"cornerRadius"];
            v.layer.cornerRadius=r; v.layer.cornerCurve=kCACornerCurveContinuous;
            if (v==root) v.layer.masksToBounds=YES;
            CCAPlayerLog(@"outer-write",[NSString stringWithFormat:@"stage=%@ object=%@ fields=cornerRadius,cornerCurve%@ radius=%.3f alphaWrite=0 hiddenWrite=0",stage,CCAObjectInfo(v),v==root ? @",masksToBounds" : @"",r]);
        }
        for (UIView *s in v.subviews) if (q.count<128) [q addObject:s];
    }
    [CATransaction commit];
}

%group CCAPlayerSizingHooks
%hook CCUIModuleCollectionViewController
- (CCUILayoutSize)moduleLayoutSizeForContentModuleContext:(id)context forOrientation:(NSInteger)orientation {
    BOOL isMedia = CCAIsMediaContext(context);
    if (isMedia) CCARegisterShellSource(context);
    CCUILayoutSize size=%orig;
    if (gCCAEnabled && isMedia && gCCASize.count>=2) size=(CCUILayoutSize){gCCASize[0].unsignedIntegerValue,gCCASize[1].unsignedIntegerValue};
    return size;
}

// Directly extracted from the original media rect hook. This retains the original
// dictionary value-to-subview identity rule; no replacement resolver is added.
- (CCUILayoutRect)layoutView:(id)layoutView layoutRectForSubview:(UIView *)subview {
    CCUILayoutRect rect=%orig;
    if (!gCCAEnabled || !gCCASize.count) return rect;
    // 缓存 moduleContainerViewByIdentifier 字典, 避免每次布局都 KVC 查询
    static const void *kContainersKey=&kContainersKey;
    NSDictionary *containers=objc_getAssociatedObject(self,kContainersKey);
    if (!containers) {
        @try { containers=[(id)self valueForKey:@"moduleContainerViewByIdentifier"]; } @catch (__unused NSException *e) {}
        if (containers) objc_setAssociatedObject(self,kContainersKey,containers,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    NSString *identifier=nil;
    for (NSString *key in containers) {
        id value=containers[key];
        UIView *candidate=[value isKindOfClass:[UIView class]] ? value : ([value respondsToSelector:@selector(view)] ? [value view] : nil);
        if (candidate==subview) { identifier=key; break; }
    }
    if ([identifier isEqual:kCCAMediaID]) rect.size=(CCUILayoutSize){gCCASize[0].unsignedIntegerValue,gCCASize[1].unsignedIntegerValue};
    return rect;
}
%end
%end

%hook MRUNowPlayingView

- (void)didMoveToWindow {
    %orig;
    // 关闭控制中心 (视图移出窗口) 时暂停背景视频/动画, 避免声音残留
    UIView *v=(UIView *)(id)self;
    if (!v.window) {
        UIView *bg=objc_getAssociatedObject(self, kCCABackgroundViewKey);
        if (bg) {
            AVPlayer *p=objc_getAssociatedObject(bg, kCCABackgroundPlayerKey);
            if (p) [p pause];
            if ([bg isKindOfClass:[UIImageView class]] && [(UIImageView *)bg isAnimating]) [(UIImageView *)bg stopAnimating];
        }
    }
}

- (void)layoutSubviews {
    CCARestoreMusicCorners((UIView *)(id)self);
    %orig;
    CCAApplyNativeShellCorners((UIView *)(id)self);
    CCAConfigureNowPlayingLayout((UIView *)(id)self);
}

%end

// Per-class media layout (structure ported from CC26). Each private view
// re-lays its own children after its parent, so geometry must be reasserted
// at every level; translatesAutoresizingMaskIntoConstraints = YES keeps the
// frames from being reclaimed by autolayout.

%hook MRUNowPlayingHeaderView

- (void)layoutSubviews {
    %orig;
    UIView *view = (UIView *)(id)self;
    NSString *mode = CCAActiveMediaMode(view);
    if (!mode) {
        static const void *kModeNilKey = &kModeNilKey;
        if (!objc_getAssociatedObject(view, kModeNilKey)) {
            objc_setAssociatedObject(view, kModeNilKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            CCASyncLog("header-mode-nil");
        }
        return;
    }
    // The header is kept full-bleed by CCAConfigureNowPlayingLayout, so these
    // child frames are tile coordinates. Artwork is NOT in the header on this
    // iOS — it's a sibling handled at the now-playing-view level.
    UIView *routing = CCAIvarView(self, "_routingButton");
    UIView *label = CCAIvarView(self, "_labelView");
    UIView *headerTransport = CCAIvarView(self, "_transportButton");
    if (!routing && !label) return;
    CGFloat W = CGRectGetWidth(view.bounds);
    [CATransaction begin]; [CATransaction setDisableActions:YES];
        view.clipsToBounds = NO;
        CGRect labelFrame, routingFrame;
        CGFloat routingSide;
        if ([mode isEqualToString:@"threeByTwo"] || [mode isEqualToString:@"twoByThree"]) {
            CCAGeometry g=CCANewGeometry([mode isEqualToString:@"threeByTwo"] ? CCAThreeByTwo : CCATwoByThree,W,CGRectGetHeight(view.bounds));
            routingSide=g.route.w;
            routingFrame=CGRectMake(g.route.x,g.route.y,g.route.w,g.route.h);
            labelFrame=CGRectMake(g.label.x,g.label.y,g.label.w,g.label.h);
        } else if ([mode isEqualToString:@"wide1"]) {
            routingSide = 38.0;
            routingFrame = CGRectMake(W - routingSide - 12.0, 14.5, routingSide, routingSide);
            labelFrame = CGRectMake(70.0, 18.0, 102.0, 31.0);
        } else if ([mode isEqualToString:@"wide2"]) {
            routingSide = 34.0;
            routingFrame = CGRectMake(W - routingSide - 12.0, 16.0, routingSide, routingSide);
            labelFrame = CGRectMake(150.0, 20.0, 104.0, 31.0);
        } else if ([mode isEqualToString:@"wide4"]) {
            routingSide = 38.0;
            routingFrame = CGRectMake((W - routingSide) / 2.0, 252.0, routingSide, routingSide);
            labelFrame = CGRectMake(128.0, 44.0, W - 140.0, 34.0);
        } else {
            routingSide = 40.0;
            routingFrame = CGRectMake(W - routingSide - 11.0, 14.0, routingSide, routingSide);
            labelFrame = CGRectMake(11.0, 62.0, W - 22.0, 34.0);
        }
        // The header's inline play/pause button overlaps our routing spot in
        // some native states; the transport strip owns playback controls.
        if (headerTransport) {
            headerTransport.hidden = YES;
            headerTransport.alpha = 0.0;
        }
        // 隐藏 AirPlay 路由按钮
        if (routing) { routing.hidden = YES; routing.alpha = 0.0; routing.layer.opacity = 0.0; }
        if (label) {
            label.translatesAutoresizingMaskIntoConstraints = YES;
            // 歌名/歌词 水平与垂直偏移
            CGFloat lox = CCAReadLabelOffsetX();
            CGFloat loy = CCAReadLabelOffsetY();
            label.frame = CGRectMake(labelFrame.origin.x + lox, labelFrame.origin.y + loy, labelFrame.size.width, labelFrame.size.height);
            label.alpha = 1.0;
            label.layer.opacity = 1.0;
            label.clipsToBounds = YES;
            CCAForceMediaSubviewAlphas(label);
        }
    [CATransaction commit];
}

%end

%hook MRUNowPlayingLabelView

- (void)setAlpha:(CGFloat)alpha {
    if (CCAActiveMediaMode((UIView *)(id)self)) {
        %orig(1.0);
        ((UIView *)(id)self).layer.opacity = 1.0;
        CCAForceMediaSubviewAlphas((UIView *)(id)self);
        return;
    }
    %orig;
}

- (void)layoutSubviews {
    %orig;
    UIView *view = (UIView *)(id)self;
    NSString *mode = CCAActiveMediaMode(view);
    if (!mode) return;
    UIView *titleView = CCAIvarView(self, "_titleMarqueeView") ?: CCAIvarView(self, "_titleLabel");
    UIView *subtitleView = CCAIvarView(self, "_subtitleMarqueeView") ?: CCAIvarView(self, "_subtitleLabel");
    UIView *placeholderView = CCAIvarView(self, "_placeholderMarqueeView");
    UIView *routeLabel = CCAIvarView(self, "_routeLabel");
    if (routeLabel) routeLabel.hidden = YES;
    if (placeholderView && !placeholderView.hidden) {
        // "Not Playing" placeholder: center it in the label view's bounds.
        [CATransaction begin]; [CATransaction setDisableActions:YES];
            placeholderView.translatesAutoresizingMaskIntoConstraints = YES;
            placeholderView.frame = CGRectMake(0.0, (CGRectGetHeight(view.bounds) - 18.0) / 2.0, CGRectGetWidth(view.bounds), 18.0);
            placeholderView.layer.opacity = 1.0;
            CCAAdjustMediaLabelFonts(placeholderView, YES);
        [CATransaction commit];
    }
    if (!titleView || !subtitleView) return;
    [CATransaction begin]; [CATransaction setDisableActions:YES];
        CGFloat W = CGRectGetWidth(view.bounds);
        CGFloat titleHeight = 16.0;
        CGFloat subtitleHeight = 14.0;
        CGFloat lineSpacing = 1.0;
        titleView.translatesAutoresizingMaskIntoConstraints = YES;
        subtitleView.translatesAutoresizingMaskIntoConstraints = YES;
        titleView.clipsToBounds = YES;
        subtitleView.clipsToBounds = YES;
        view.layer.opacity = 1.0;
        titleView.layer.opacity = 1.0;
        subtitleView.layer.opacity = 1.0;
        CCAForceMediaSubviewAlphas(titleView);
        CCAForceMediaSubviewAlphas(subtitleView);
        CGFloat totalHeight = titleHeight + lineSpacing + subtitleHeight;
        CGFloat startY = MAX(0.0, (CGRectGetHeight(view.bounds) - totalHeight) / 2.0);
        titleView.frame = CGRectMake(0.0, startY, W, titleHeight);
        subtitleView.frame = CGRectMake(0.0, startY + titleHeight + lineSpacing, W, subtitleHeight);
        CCAAdjustMediaLabelFonts(titleView, YES);
        CCAAdjustMediaLabelFonts(subtitleView, NO);
    [CATransaction commit];
    // 系统在布局后会异步重新变暗, 这里同步再强制一次 (arm64e 下不能用 dispatch_*_f / block: 函数指针需签名)
    if (CCAActiveMediaMode(view)) {
        view.layer.opacity = 1.0;
        for (UIView *subview in view.subviews) {
            if (subview.hidden) continue;
            subview.layer.opacity = 1.0;
            for (UIView *inner in subview.subviews) inner.layer.opacity = 1.0;
        }
    }
}

%end

%hook MPUMarqueeView

- (void)setAlpha:(CGFloat)alpha {
    UIView *view = (UIView *)(id)self;
    if (CCAMediaAncestorOfClass(view, @"MRUNowPlayingLabelView") && CCAActiveMediaMode(view)) {
        %orig(1.0);
        view.layer.opacity = 1.0;
        CCAForceMediaSubviewAlphas(view);
        return;
    }
    %orig;
}

%end

%hook MRUTransportButton

- (void)layoutSubviews {
    %orig;
    if (![objc_getAssociatedObject(self, kCCAMediaRouteGlyphShrinkKey) boolValue]) return;
    UIView *view = (UIView *)(id)self;
    if (!CCAActiveMediaMode(view)) return;
    // CCAster's circled routing button: pull the glyph in so it doesn't crowd
    // the circle. Runs after the button's own image layout, so it sticks.
    [CATransaction begin]; [CATransaction setDisableActions:YES];
        for (UIView *child in view.subviews) {
            if (![child isKindOfClass:[UIImageView class]]) continue;
            UIImageView *glyph = (UIImageView *)child;
            if (glyph.hidden || !glyph.image) continue;
            glyph.contentMode = UIViewContentModeScaleAspectFit;
            glyph.frame = CGRectInset(view.bounds, 6.5, 6.5);
        }
    [CATransaction commit];
}

%end

%hook MRUNowPlayingTransportControlsView

- (void)layoutSubviews {
    %orig;
    UIView *view = (UIView *)(id)self;
    NSString *mode = CCAActiveMediaMode(view);
    if (!mode) return;
    UIView *leftButton = CCAIvarView(self, "_leftButton");
    UIView *centerButton = CCAIvarView(self, "_centerButton");
    UIView *rightButton = CCAIvarView(self, "_rightButton");
    UIView *leadingButton = CCAIvarView(self, "_leadingButton");
    UIView *stripRouting = CCAIvarView(self, "_routingButton");
    if (!leftButton || !centerButton || !rightButton) return;
    CGFloat W = CGRectGetWidth(view.bounds);
    CGFloat centerY = CGRectGetHeight(view.bounds) / 2.0;
    [CATransaction begin]; [CATransaction setDisableActions:YES];
        // The header's routing button is the one CCAster styles and places;
        // the transport strip's trailing duplicate stays hidden. Same for the
        // leading (TV remote style) button.
        if (stripRouting) { stripRouting.hidden = YES; stripRouting.alpha = 0.0; }
        if (leadingButton) { leadingButton.hidden = YES; leadingButton.alpha = 0.0; }
        // The 4x1 strip only fits play + skip-forward (reference design);
        // every other mode centers the full three-button cluster.
        BOOL strip = [mode isEqualToString:@"wide1"];
        leftButton.hidden = strip;
        leftButton.alpha = strip ? 0.0 : 1.0;
        if ([mode isEqualToString:@"threeByTwo"] || [mode isEqualToString:@"twoByThree"]) {
            NSArray<UIView *> *buttons=@[leftButton,centerButton,rightButton];
            for (NSUInteger i=0;i<buttons.count;i++) {
                CCARect r=CCANewTransportButton(W,CGRectGetHeight(view.bounds),(int)i);
                buttons[i].translatesAutoresizingMaskIntoConstraints=YES;
                buttons[i].frame=CGRectMake(r.x,r.y,r.w,r.h);
            }
        } else if (strip) {
            centerButton.center = CGPointMake(W * 0.22, centerY);
            rightButton.center = CGPointMake(W * 0.78, centerY);
        } else {
            // 按钮间距可调 (TransportSpacing = W 的比例, 默认 0.28/compact 0.32)
            id spv = CCAPlayerPreference(@"TransportSpacing");
            CGFloat spFactor = ([spv isKindOfClass:[NSNumber class]] && [spv doubleValue] > 0.10 && [spv doubleValue] < 0.45) ? [spv doubleValue] : ([mode isEqualToString:@"compact"] ? 0.32 : 0.28);
            CGFloat spacing = W * spFactor;
            centerButton.center = CGPointMake(W / 2.0, centerY);
            leftButton.center = CGPointMake(W / 2.0 - spacing, centerY);
            rightButton.center = CGPointMake(W / 2.0 + spacing, centerY);
        }
    [CATransaction commit];
}

%end


%group CCAPlayerExpansionHooks
%hook CCUIModularControlCenterOverlayViewController
- (void)moduleCollectionViewController:(id)collection willOpenExpandedModule:(id)module {
    CCALogTransition(@"callback-open-entry",module,gCCATransition);
    ++gCCAGeneration;
    CCACleanupTransition(gCCATransition); gCCATransition=nil;
    gCCAPhase=@"opening";
    gCCAExpandedModuleOpen=YES;
    gCCAExpandedModuleIdentifier=CCAExpansionIsMedia(module) ? kCCAMediaID : nil;
    if (CCAExpansionIsMedia(module)) {
        CCAPlayerTransition *t=[CCAPlayerTransition new]; t.generation=gCCAGeneration; t.source=module; t.overlay=(UIViewController *)self;
        t.module=CCACompactMediaControllerForSource(module); t.media=CCAFindMediaController(t.module); gCCATransition=t; t.outer=CCAResolveMediaOuter(module,t); t.outerCompactSize=t.outer ? t.outer.view.bounds.size : t.module.view.bounds.size;
        CCASaveMaterialVisibility(t);
        CCAApplyMediaOuterContract(t.outer,t,@"opening-before-capture");
        gCCAShellSourceToken=[CCAShellSourceToken new]; gCCAShellSourceToken.source=module; gCCAShellSourceToken.module=t.module; gCCAShellSourceToken.owner=t.media; gCCAShellSourceToken.generation=t.generation; gCCAShellSourceToken.moduleIdentifier=kCCAMediaID;
        CCAPlayerLog(@"shell",[NSString stringWithFormat:@"source-token-create gen=%lu source=%p owner=%@ module=%@ moduleIdentity=%@ reason=active-transition-owner",(unsigned long)t.generation,(__bridge void *)module,CCAObjectInfo(t.media),CCAObjectInfo(t.module),gCCAShellSourceToken.moduleIdentifier]);
        CCALogTransition(@"source-resolved",module,t);
        CCACaptureCompactMediaSnapshot(t);
        id npController=CCASafeValue(t.media,@"nowPlayingViewController");
        UIView *npView=CCASafeValue(npController,@"view");
        if ([npView isKindOfClass:NSClassFromString(@"MRUNowPlayingView")]) CCARestoreMusicCorners(npView);
        else CCAPlayerLog(@"shell",@"reason=skip-unresolved-nowplaying-before-expansion backgroundWrite=0");
    }
    %orig;
    gCCAPhase=@"expanded";
    CCALogTransition(@"callback-open-exit",module,gCCATransition);
}
- (void)moduleCollectionViewController:(id)collection didCloseExpandedModule:(id)module {
    CCAPlayerTransition *t=gCCATransition;
    CCALogTransition(@"callback-did-close-entry",module,t);
    BOOL matches=CCAMatches(t,module) && t.overlay==(UIViewController *)self;
    %orig;
    if (matches && t.outer) CCAApplyMediaOuterContract(t.outer,t,@"did-close-after-native");
    if (matches && t==gCCATransition && t.generation==gCCAGeneration && [gCCAPhase isEqual:@"closing"]) {
        gCCAExpandedModuleOpen=NO; gCCAExpandedModuleIdentifier=nil; gCCAPhase=@"settling";
        // 同步执行 (arm64e 下不能用 dispatch_*_f: 函数指针需签名)
        CCARestorePlayerAfterExpansion(t, YES);
        UIView *content=t.module.view.superview ?: t.module.view;
        [content setNeedsLayout]; [content layoutIfNeeded];
        CCARestoreMaterialVisibility(t,@"did-close-content-layout");
    } else {
        CCAPlayerLog(@"skip",@"operation=did-close reason=source-overlay-generation-or-phase-mismatch");
        if (!t && !CCAExpansionIsMedia(module)) { gCCAExpandedModuleOpen=NO; gCCAExpandedModuleIdentifier=nil; gCCAPhase=@"idle"; }
    }
}
%end
%end
%group CCAPlayerCollectionExpansionHooks
%hook CCUIModuleCollectionViewController
- (void)contentModuleContainerViewController:(id)container willCloseExpandedModule:(id)module {
    CCAPlayerTransition *t=gCCATransition;
    CCALogTransition(@"callback-will-close-entry",module,t);
    UIViewController *owner=(UIViewController *)self;
    for (NSUInteger depth=0; owner && owner!=t.overlay && depth<32; depth++) owner=owner.parentViewController;
    BOOL matches=CCAMatches(t,module) && owner==t.overlay && t && [gCCAPhase isEqual:@"expanded"];
    if (matches) {
        t.outer=CCAResolveMediaOuter(container,t);
        CCAPlayerLog(@"outer-resolve",[NSString stringWithFormat:@"stage=will-close passed=%@ resolved=%@ module=%@ source=%@ outerView={%@} content=%@",CCAObjectInfo(container),CCAObjectInfo(t.outer),CCAObjectInfo(t.module),CCAObjectInfo(t.source),CCAViewInfo(t.outer.viewIfLoaded),CCAObjectInfo(CCAOuterContentView(t.outer))]);
        CCAApplyMediaOuterContract(t.outer,t,@"will-close-transition-before-restore");
        gCCAPhase=@"closing";
        CCAApplyMediaOuterContract(t.outer,t,@"will-close-compact-before-restore");
        CCABeginDismissalProxy(t);
        CCARestorePlayerAfterExpansion(t,NO);
        CCAAttachCompactSnapshot(t);
    } else CCAPlayerLog(@"skip",@"operation=will-close reason=source-overlay-or-phase-mismatch");
    %orig;
    if (matches && CCACurrent(t,@"closing",@"fade-expanded")) {
        UIView *content=t.module.view.superview ?: t.module.view;
        [content setNeedsLayout]; [content layoutIfNeeded];
        CCARestoreMaterialVisibility(t,@"native-close-content-layout");
        CCAApplyMediaOuterContract(t.outer,t,@"will-close-after-native");
        CCAFadeExpandedSnapshot(t);
    }
}
%end
%end

%group CCAPlayerOuterLayoutHooks
%hook CCUIContentModuleContainerViewController
- (void)viewDidLayoutSubviews {
    %orig;
    CCAPlayerTransition *t=gCCATransition;
    if (t && t.outer==(UIViewController *)self && CCAOuterIsMediaOwned((UIViewController *)self,t) && ([gCCAPhase isEqual:@"expanded"] || [gCCAPhase isEqual:@"closing"] || [gCCAPhase isEqual:@"settling"])) CCAApplyMediaOuterContract((UIViewController *)self,t,@"viewDidLayoutSubviews");
}
%end
%end

static BOOL gCCASizingHooksInstalled=NO;
static void CCAInstallCollectionSizingHooks(void) {
    Class cls=NSClassFromString(@"CCUIModuleCollectionViewController");
    Method size=class_getInstanceMethod(cls,NSSelectorFromString(@"moduleLayoutSizeForContentModuleContext:forOrientation:"));
    Method rect=class_getInstanceMethod(cls,NSSelectorFromString(@"layoutView:layoutRectForSubview:"));
    BOOL sizeABI=CCAFullSignature(size,@encode(CCUILayoutSize),@[@(@encode(id)),@(@encode(SEL)),@(@encode(id)),@(@encode(NSInteger))]);
    BOOL rectABI=CCAFullSignature(rect,@encode(CCUILayoutRect),@[@(@encode(id)),@(@encode(SEL)),@(@encode(id)),@(@encode(id))]);
    CCASizingProbe(@"CCUIModuleCollectionViewController",@"moduleLayoutSizeForContentModuleContext:forOrientation:",size,sizeABI);
    CCASizingProbe(@"CCUIModuleCollectionViewController",@"layoutView:layoutRectForSubview:",rect,rectABI);
    if (sizeABI && rectABI && !gCCASizingHooksInstalled) { %init(CCAPlayerSizingHooks); gCCASizingHooksInstalled=YES; }
}
static BOOL gCCAExpansionHooksInstalled=NO;
static BOOL gCCACollectionHooksInstalled=NO;
static BOOL gCCAOuterLayoutHooksInstalled=NO;
static void CCAInstallExpansionHooks(void) {
    Class outerClass=NSClassFromString(@"CCUIContentModuleContainerViewController");
    Method layoutMethod=outerClass ? class_getInstanceMethod(outerClass,@selector(viewDidLayoutSubviews)) : NULL;
    char result[32]={0}, receiver[32]={0}, selector[32]={0};
    if (layoutMethod) { method_getReturnType(layoutMethod,result,sizeof(result)); method_getArgumentType(layoutMethod,0,receiver,sizeof(receiver)); method_getArgumentType(layoutMethod,1,selector,sizeof(selector)); }
    BOOL layoutABI=layoutMethod && method_getNumberOfArguments(layoutMethod)==2 && strcmp(result,"v")==0 && strcmp(receiver,"@")==0 && strcmp(selector,":")==0;
    if (!gCCAOuterLayoutHooksInstalled && layoutABI) { %init(CCAPlayerOuterLayoutHooks); gCCAOuterLayoutHooksInstalled=YES; }
    CCAPlayerLog(@"outer-hook",[NSString stringWithFormat:@"class=%@ encoding=%s valid=%d installed=%d",NSStringFromClass(outerClass),layoutMethod ? method_getTypeEncoding(layoutMethod) : "missing",layoutABI,gCCAOuterLayoutHooksInstalled]);
    if (gCCAExpansionHooksInstalled && gCCACollectionHooksInstalled) return;
    Class overlay=NSClassFromString(@"CCUIModularControlCenterOverlayViewController");
    SEL openSel=NSSelectorFromString(@"moduleCollectionViewController:willOpenExpandedModule:");
    SEL closeSel=NSSelectorFromString(@"moduleCollectionViewController:didCloseExpandedModule:");
    BOOL overlayReady=overlay && class_getInstanceMethod(overlay,openSel) && class_getInstanceMethod(overlay,closeSel);
    if (overlayReady && !gCCAExpansionHooksInstalled) {
        %init(CCAPlayerExpansionHooks);
        gCCAExpansionHooksInstalled=YES;
    }
    Class collection=NSClassFromString(@"CCUIModuleCollectionViewController");
    SEL willCloseSel=NSSelectorFromString(@"contentModuleContainerViewController:willCloseExpandedModule:");
    BOOL collectionReady=collection && class_getInstanceMethod(collection,willCloseSel);
    if (collectionReady && !gCCACollectionHooksInstalled) {
        %init(CCAPlayerCollectionExpansionHooks);
        gCCACollectionHooksInstalled=YES;
    }
    CCAPlayerLog(@"hook-install", [NSString stringWithFormat:@"overlayClass=%d open=%d close=%d overlayInstalled=%d collectionClass=%d willClose=%d collectionInstalled=%d", !!overlay, !!(overlay&&class_getInstanceMethod(overlay,openSel)), !!(overlay&&class_getInstanceMethod(overlay,closeSel)), gCCAExpansionHooksInstalled, !!collection, !!(collection&&class_getInstanceMethod(collection,willCloseSel)), gCCACollectionHooksInstalled]);
}
%ctor {
    @autoreleasepool {
        @try {
            CCASyncLog("ctor:enter");
            CCALoadPrefs();
            CCASyncLog("ctor:after-loadprefs");
            NSOperatingSystemVersion os=NSProcessInfo.processInfo.operatingSystemVersion;
            CCASyncLog("ctor:after-nsprocessinfo");
            CCAPlayerLog(@"sizing-os",[NSString stringWithFormat:@"major=%ld minor=%ld patch=%ld",(long)os.majorVersion,(long)os.minorVersion,(long)os.patchVersion]);
            CCASyncLog("ctor:after-log1");
            CCAPlayerLog(@"ctor",[NSString stringWithFormat:@"enabled=%d",gCCAEnabled]);
            CCASyncLog("ctor:after-log2");
            if (!gCCAEnabled) { CCASyncLog("ctor:disabled-return"); return; }
            CCASyncLog("ctor:before-init");
            // MSHookMessageEx 是弱引用, 由设备上的 hooking 框架 (ElleKit) 提供。
            // arm64e 上自己装裸 IMP 会崩, 所以找不到时直接跳过 hook, 保证能开机。
            if (!CCAHasSubstrate()) { CCASyncLog("ctor:no-substrate-skip"); return; }
            %init;
            CCASyncLog("ctor:after-init");
            CCAInstallArtworkPlaceholderHook(); CCASyncLog("ctor:after-artwork");
            CCAInstallModuleSettingsHook(); CCASyncLog("ctor:after-settings");
            CCAInstallAutoSizingHooks(); CCASyncLog("ctor:after-auto-sizing");
            CCAInstallCollectionSizingHooks(); CCASyncLog("ctor:after-collection-sizing");
            CCAInstallExpansionHooks(); CCASyncLog("ctor:after-expansion");
            CCASyncLog("ctor:complete");
        }
        @catch (NSException *e) {
            CCASyncLog("ctor:exception");
            CCAPlayerLog(@"ctor-crash",[NSString stringWithFormat:@"name=%@ reason=%@",e.name,e.reason]);
        }
    }
}
