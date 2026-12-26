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
//            / FrameEnabled{Compact,Expanded} / FrameFPS{Compact,Expanded}
//            / FrameSpeed{Compact,Expanded} / FrameGroup{Compact,Expanded}
//            / Frame{Compact,Expand}{Scale,OffsetX,OffsetY}
//  紧凑岛与展开岛各一套，专属字段缺失时 SpringBoard 回退到旧全局字段。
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

// 0.0.23：共享配置文件（SpringBoard 与 MediaRemoteUI 注入进程同路径视图）。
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

// 可变配置副本（没有配置时给一份默认值）
static inline NSMutableDictionary * DIPrefsMutableConfig(void) {
    NSDictionary *c = DIPrefsReadConfig();
    NSMutableDictionary *cfg = c ? [c mutableCopy] : [NSMutableDictionary dictionary];
    if (!cfg[@"Enabled"])   cfg[@"Enabled"] = @YES;
    if (!cfg[@"DimAlpha"])  cfg[@"DimAlpha"] = @0.25;
    if (!cfg[@"FrameExpandedScale"])   cfg[@"FrameExpandedScale"] = @1.0;
    if (!cfg[@"FrameExpandedOffsetX"]) cfg[@"FrameExpandedOffsetX"] = @0.0;
    if (!cfg[@"FrameExpandedOffsetY"]) cfg[@"FrameExpandedOffsetY"] = @0.0;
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
static inline NSString * DIPrefsIslandText(NSDictionary *cfg, NSString *sfx) {
    NSString * (^val)(NSString *) = ^NSString *(NSString *base) {
        id x = cfg[[base stringByAppendingString:sfx]];
        if (!x) x = cfg[base];
        return [x isKindOfClass:[NSString class]] ? x : nil;
    };
    NSString *mode = val(@"Mode") ?: @"default";
    NSString *vp = val(@"VideoPath");
    NSString *ip = val(@"ImagePath");
    if ([mode isEqualToString:@"video"] && vp.length > 0) {
        NSString *name = val(@"VideoName");
        if (name.length == 0) name = [vp lastPathComponent];
        return [NSString stringWithFormat:@"视频 · %@", name ?: @"自定义视频"];
    }
    if ([mode isEqualToString:@"image"] && ip.length > 0) {
        NSString *name = val(@"ImageName");
        if (name.length == 0) name = [ip lastPathComponent];
        return [NSString stringWithFormat:@"图片 · %@", name ?: @"自定义图片"];
    }
    return @"系统默认背景";
}

static inline NSString * DIPrefsStatusText(void) {
    NSDictionary *cfg = DIPrefsReadConfig() ?: @{};
    BOOL on = cfg[@"Enabled"] ? [cfg[@"Enabled"] boolValue] : YES;
    CGFloat dim = cfg[@"DimAlpha"] ? [cfg[@"DimAlpha"] floatValue] : 0.25f;
    return [NSString stringWithFormat:@"启用：%@\n暗化程度：%.0f%%\n紧凑岛：%@\n展开岛：%@\n素材文件夹：%@",
            on ? @"开" : @"关", dim * 100,
            DIPrefsIslandText(cfg, @"Compact"), DIPrefsIslandText(cfg, @"Expanded"), kDIMediaDir];
}
