//
//  FBPrefs.h - FolderBackground 设置面板配置读写（跨 App 通道）
//  作者: 怂皮花蛋
//
//  【实测结论 / 沿用全局键盘插件验证过的方案】
//  - CFPreferences 跨 App 不共享（设置 App 写 / SpringBoard 读 = NULL），沙盒隔离
//  - /var/jb、/var/mobile/Media 的文件通道同样被沙盒隔离
//  - generalPasteboard 的 public.utf8-plain-text 跨 App 共享
//
//  方案：配置 JSON 写入 generalPasteboard，用 FBCFG_V1: 前缀标记；
//  读到后缓存到自身沙盒 Caches，防止用户复制文字覆盖剪贴板导致配置丢失。
//  写入后发 Darwin 通知 com.songpihuadan.folderbg.changed，
//  SpringBoard 里的 tweak 收到后 reload + 刷新已存在的文件夹视图。
//
//  配置字段： Enabled / DimAlpha / Mode / SoundEnabled
//            / ImageB64 / ImageName / ImageToken / VideoB64 / VideoName / VideoToken
//  Mode = image | video | default，决定当前显示哪个素材（选中什么就是什么）。
//  每次选新素材都生成新的 Token，强制 SpringBoard 重建图片/播放器，避免旧内容残留。
//  素材数据通过配置直接传递（不依赖跨进程文件路径），同时留存到 kFBMediaDir。
//

static NSString * const kFBMediaDir    = @"/var/mobile/Library/FolderBackground";
static NSString * const kFBImageFile   = @"/var/mobile/Library/FolderBackground/custom.jpg";
static NSString * const kFBVideoFile   = @"/var/mobile/Library/FolderBackground/custom.mp4";

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

static NSString * const kFBPrefix       = @"FBCFG_V1:";
static NSString * const kFBNotifyName   = @"com.songpihuadan.folderbg.changed";

// 用 Filza 打开素材文件夹（Filza 官方 URL Scheme：filza://view/<路径>）
static inline NSURL * FBPrefsFilzaFolderURL(void) {
    return [NSURL URLWithString:@"filza://view/var/mobile/Library/FolderBackground"];
}

// 每个进程沙盒内的缓存路径（设置面板与 SpringBoard 各有一份）
static inline NSString * FBPrefsCachePath(void) {
    NSArray *p = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    NSString *dir = p.firstObject ?: NSTemporaryDirectory();
    return [dir stringByAppendingPathComponent:@"fb_folderbg_cfg.json"];
}

// 只读剪贴板里的配置（不读缓存）
static inline NSDictionary * FBPrefsReadClipboardConfig(void) {
    NSString *raw = [UIPasteboard generalPasteboard].string;
    if (!raw || ![raw hasPrefix:kFBPrefix]) return nil;
    NSData *d = [[raw substringFromIndex:kFBPrefix.length] dataUsingEncoding:NSUTF8StringEncoding];
    if (!d) return nil;
    NSDictionary *cfg = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    return [cfg isKindOfClass:[NSDictionary class]] ? cfg : nil;
}

// 读配置：剪贴板优先（命中即更新缓存），否则读缓存
static inline NSDictionary * FBPrefsReadConfig(void) {
    NSDictionary *cfg = FBPrefsReadClipboardConfig();
    if (cfg) {
        NSData *d = [NSJSONSerialization dataWithJSONObject:cfg options:0 error:nil];
        [d writeToFile:FBPrefsCachePath() atomically:YES];
        return cfg;
    }
    NSData *cached = [NSData dataWithContentsOfFile:FBPrefsCachePath()];
    if (cached) {
        NSDictionary *c = [NSJSONSerialization JSONObjectWithData:cached options:0 error:nil];
        if ([c isKindOfClass:[NSDictionary class]]) return c;
    }
    return nil;
}

// 可变配置副本（没有配置时给一份默认值）
static inline NSMutableDictionary * FBPrefsMutableConfig(void) {
    NSDictionary *c = FBPrefsReadConfig();
    NSMutableDictionary *cfg = c ? [c mutableCopy] : [NSMutableDictionary dictionary];
    if (!cfg[@"Enabled"])   cfg[@"Enabled"] = @YES;
    if (!cfg[@"DimAlpha"])  cfg[@"DimAlpha"] = @0.25;
    return cfg;
}

// 写配置（设置面板调用）：剪贴板 + 本地缓存双写
static inline BOOL FBPrefsWriteConfig(NSDictionary *cfg) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:cfg options:0 error:nil];
    if (!json) return NO;
    NSString *s = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
    [UIPasteboard generalPasteboard].string = [kFBPrefix stringByAppendingString:s];
    [json writeToFile:FBPrefsCachePath() atomically:YES];
    return YES;
}

// 通知 SpringBoard 里的 tweak 立即刷新
static inline void FBPrefsNotify(void) {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)kFBNotifyName, NULL, NULL, true);
}

// 当前配置的可读摘要（状态按钮用）
static inline NSString * FBPrefsStatusText(void) {
    NSDictionary *cfg = FBPrefsReadConfig();
    BOOL on = cfg[@"Enabled"] ? [cfg[@"Enabled"] boolValue] : YES;
    CGFloat dim = cfg[@"DimAlpha"] ? [cfg[@"DimAlpha"] floatValue] : 0.25f;
    NSString *mode = cfg[@"Mode"] ?: @"default";
    NSString *media = @"系统默认背景";
    if ([mode isEqualToString:@"video"] &&
        ([cfg[@"VideoPath"] length] > 0 || [cfg[@"VideoB64"] length] > 1000)) {
        NSString *name = cfg[@"VideoName"];
        if (name.length == 0) name = [cfg[@"VideoPath"] lastPathComponent];
        media = [NSString stringWithFormat:@"视频 · %@", name ?: @"自定义视频"];
    } else if ([mode isEqualToString:@"image"] &&
               ([cfg[@"ImagePath"] length] > 0 || [cfg[@"ImageB64"] length] > 100)) {
        NSString *name = cfg[@"ImageName"];
        if (name.length == 0) name = [cfg[@"ImagePath"] lastPathComponent];
        media = [NSString stringWithFormat:@"图片 · %@", name ?: @"自定义图片"];
    }
    BOOL sound = cfg[@"SoundEnabled"] ? [cfg[@"SoundEnabled"] boolValue] : NO;
    return [NSString stringWithFormat:@"启用：%@\n暗化程度：%.0f%%\n当前背景：%@\n视频声音：%@\n素材文件夹：%@",
            on ? @"开" : @"关", dim * 100, media, sound ? @"开" : @"关", kFBMediaDir];
}
