//
//  DIPrefs.h - IslandBackground 设置面板配置读写（跨 App 通道）
//  作者: 怂皮花蛋
//
//  【实测结论 / 沿用全局键盘插件验证过的方案】
//  - CFPreferences 跨 App 不共享（设置 App 写 / SpringBoard 读 = NULL），沙盒隔离
//  - /var/jb、/var/mobile/Media 的文件通道同样被沙盒隔离
//  - generalPasteboard 的 public.utf8-plain-text 跨 App 共享
//
//  方案：配置 JSON 写入 generalPasteboard，用 DICFG_V1: 前缀标记；
//  读到后缓存到自身沙盒 Caches，防止用户复制文字覆盖剪贴板导致配置丢失。
//  写入后发 Darwin 通知 com.songpihuadan.islandbg.changed，
//  SpringBoard 里的 tweak 收到后 reload + 刷新已存在的灵动岛背景。
//
//  配置字段： Enabled / DimAlpha / HideCurtain
//            / {Mode,ImageB64,ImageName,ImageToken,VideoB64,VideoName,VideoToken}{Compact,Expanded}
//            / FrameEnabledCompact / FrameRightEnabled / FrameFPSCompact / FrameSpeedCompact
//            / FrameFPSRight / FrameSpeedRight (右侧播放速度，缺省跟随左侧)
//            / FrameGroupCompact (左侧封面组) / FrameGroupRight (右侧音频组，空=跟随左侧)
//            / FrameCompact{Scale,OffsetX,OffsetY} (左侧封面逐帧层位置)
//            / FrameRight{Scale,OffsetX,OffsetY} (右侧音频逐帧层位置，与左侧独立)
//  逐帧图只作用于紧凑岛；左侧与右侧各挂一个播放器、各有自己的位置微调，可分别选组；
//  专属字段缺失时 SpringBoard 回退到旧全局字段。
//  Mode = image | video | default，决定当前显示哪个素材（选中什么就是什么）。
//  每次选新素材都生成新的 Token，强制 SpringBoard 重建图片/播放器，避免旧内容残留。
//  素材数据通过配置直接传递（不依赖跨进程文件路径），同时留存到 kDIMediaDir。
//

static NSString * const kDIMediaDir    = @"/var/mobile/Library/IslandBackground";
static NSString * const kDIImageFile   = @"/var/mobile/Library/IslandBackground/custom.jpg";
static NSString * const kDIVideoFile   = @"/var/mobile/Library/IslandBackground/custom.mp4";

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

static NSString * const kDIPrefix       = @"DICFG_V1:";
static NSString * const kDINotifyName   = @"com.songpihuadan.islandbg.changed";

#pragma mark - 跟随系统字体大小（Dynamic Type）
// 所有面板文字都不再写死字号：优先用系统文本样式，需要特定字重时用 UIFontMetrics
// 按内容尺寸类别缩放；UILabel / UIButton.titleLabel 再开
// adjustsFontForContentSizeCategory，用户在「设置 → 显示与亮度 → 文字大小」里
// 调整后无需重启设置页即可生效。行高与内边距同样按 DIScaled 缩放。
static inline CGFloat DIScaled(CGFloat base) {
    if (@available(iOS 11.0, *)) return [[UIFontMetrics defaultMetrics] scaledValueForValue:base];
    return base;
}
static inline UIFont *DIPreferredFont(UIFontTextStyle style) {
    return [UIFont preferredFontForTextStyle:style];
}
static inline UIFont *DIScaledFont(CGFloat size, UIFontWeight weight, UIFontTextStyle style) {
    UIFont *f = [UIFont systemFontOfSize:size weight:weight];
    if (@available(iOS 11.0, *)) f = [[UIFontMetrics metricsForTextStyle:style] scaledFontForFont:f];
    return f;
}

// 用 Filza 打开素材文件夹（Filza 官方 URL Scheme：filza://view/<路径>）
static inline NSURL * DIPrefsFilzaFolderURL(void) {
    return [NSURL URLWithString:@"filza://view/var/mobile/Library/IslandBackground"];
}

// 每个进程沙盒内的缓存路径（设置面板与 SpringBoard 各有一份）
static inline NSString * DIPrefsCachePath(void) {
    NSArray *p = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    NSString *dir = p.firstObject ?: NSTemporaryDirectory();
    return [dir stringByAppendingPathComponent:@"di_islandbg_cfg.json"];
}

// 共享配置文件：设置面板写入后由 SpringBoard 同步，剪贴板被覆写时兜底。
// 设置面板是沙盒 App，写这个路径可能被拒；失败无害，SpringBoard 收到通知后会自己同步。
static inline NSString * DIPrefsSharedConfigPath(void) {
    return @"/var/mobile/Library/IslandBackground/shared/config.json";
}
static inline void DIPrefsWriteShared(NSData *json) {
    if (!json) return;
    NSString *dir = @"/var/mobile/Library/IslandBackground/shared";
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES attributes:nil error:nil];
    [json writeToFile:DIPrefsSharedConfigPath() atomically:YES];
}

// 只读剪贴板里的配置（不读缓存）。配置 string 可能被 SpringBoard 自愈追加到
// 第 N 个 item，用户复制的文本占着 item 0，所以遍历所有 item 找前缀。
static inline NSString * DIPrefsGeneralConfigString(void) {
    UIPasteboard *pb = [UIPasteboard generalPasteboard];
    NSString *raw = pb.string;
    if ([raw hasPrefix:kDIPrefix]) return raw;
    for (NSDictionary *item in pb.items) {
        id v = item[@"public.utf8-plain-text"];
        NSString *s = [v isKindOfClass:[NSString class]] ? v : nil;
        if ([s hasPrefix:kDIPrefix]) return s;
    }
    return nil;
}
static inline NSDictionary * DIPrefsReadClipboardConfig(void) {
    NSString *raw = DIPrefsGeneralConfigString();
    if (!raw || ![raw hasPrefix:kDIPrefix]) return nil;
    NSData *d = [[raw substringFromIndex:kDIPrefix.length] dataUsingEncoding:NSUTF8StringEncoding];
    if (!d) return nil;
    NSDictionary *cfg = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    return [cfg isKindOfClass:[NSDictionary class]] ? cfg : nil;
}

// 读配置：generalPasteboard > 共享文件 > 本地缓存
static inline NSDictionary * DIPrefsReadConfig(void) {
    NSDictionary *cfg = DIPrefsReadClipboardConfig();
    if (cfg) {
        NSData *d = [NSJSONSerialization dataWithJSONObject:cfg options:0 error:nil];
        [d writeToFile:DIPrefsCachePath() atomically:YES];
        DIPrefsWriteShared(d);
        return cfg;
    }
    NSData *shared = [NSData dataWithContentsOfFile:DIPrefsSharedConfigPath()];
    if (shared) {
        NSDictionary *c = [NSJSONSerialization JSONObjectWithData:shared options:0 error:nil];
        if ([c isKindOfClass:[NSDictionary class]]) return c;
    }
    NSData *cached = [NSData dataWithContentsOfFile:DIPrefsCachePath()];
    if (cached) {
        NSDictionary *c = [NSJSONSerialization JSONObjectWithData:cached options:0 error:nil];
        if ([c isKindOfClass:[NSDictionary class]]) return c;
    }
    return nil;
}

// 0.0.44：右侧播放参数（帧率 / 速度）未单独设置时跟随左侧，
// 面板回显与 SpringBoard 的 DIState 用同一套规则，避免显示值与实际播放速度不一致。
static inline id DIPrefsPlaybackValue(NSDictionary *cfg, NSString *key) {
    id v = cfg[key];
    if (v) return v;
    if ([key isEqualToString:@"FrameFPSRight"]) return cfg[@"FrameFPSCompact"];
    if ([key isEqualToString:@"FrameSpeedRight"]) return cfg[@"FrameSpeedCompact"];
    return nil;
}

// 0.0.44：旧版本留下的展开岛逐帧字段与跨进程注入 token，功能已在 0.0.36 删除、
// 面板上也没有对应项。每次写配置时顺手清掉，避免垃圾字段一直留在剪贴板 / 共享文件里。
static inline NSArray<NSString *> * DIPrefsObsoleteKeys(void) {
    static NSArray *a = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        a = @[@"FrameEnabledExpanded", @"FrameFPSExpanded", @"FrameSpeedExpanded",
              @"FrameGroupExpanded", @"FrameExpandedScale", @"FrameExpandedOffsetX",
              @"FrameExpandedOffsetY", @"FrameExpandScale", @"FrameExpandOffsetX",
              @"FrameExpandOffsetY", @"SbxToken"];
    });
    return a;
}

// 可变配置副本（没有配置时给一份默认值）
static inline NSMutableDictionary * DIPrefsMutableConfig(void) {
    NSDictionary *c = DIPrefsReadConfig();
    NSMutableDictionary *cfg = c ? [c mutableCopy] : [NSMutableDictionary dictionary];
    [cfg removeObjectsForKeys:DIPrefsObsoleteKeys()];
    if (!cfg[@"Enabled"])   cfg[@"Enabled"] = @YES;
    if (!cfg[@"DimAlpha"])  cfg[@"DimAlpha"] = @0.25;
    return cfg;
}

// 写配置（设置面板调用）：剪贴板 + 本地缓存双写
static inline BOOL DIPrefsWriteConfig(NSDictionary *cfg) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:cfg options:0 error:nil];
    if (!json) return NO;
    NSString *s = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
    [UIPasteboard generalPasteboard].string = [kDIPrefix stringByAppendingString:s];
    [json writeToFile:DIPrefsCachePath() atomically:YES];
    DIPrefsWriteShared(json);
    return YES;
}

// 通知 SpringBoard 里的 tweak 立即刷新
static inline void DIPrefsNotify(void) {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)kDINotifyName, NULL, NULL, true);
}

// 当前配置的可读摘要（两个岛分别显示）
// 0.0.44：「素材模式与目录」入口已删，原先仅供它使用的状态文本函数一并移除。
