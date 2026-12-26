//
//  GKPrefs.h - 全局偏好读写（跨 App 配置通道）
//  作者: 怂皮花蛋
//
//  【重要】实测结论：
//  - CFPreferences 跨 App 不共享（微信写 / 抖音读 = NULL），沙盒隔离
//  - /var/jb、/var/mobile/Media 文件通道也被沙盒隔离
//  - generalPasteboard 的 public.utf8-plain-text 跨 App 共享（2MB 验证通过）
//
//  方案：配置 JSON 写入 generalPasteboard，用 GKCFG_V1: 前缀标记。
//  每个 App 读到后缓存到自身沙盒 Caches，避免用户复制文字覆盖剪贴板后配置丢失。
//  读取优先级：剪贴板配置 > 本地缓存 > 默认（开启 + 内嵌视频）。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

static NSString * const kGKPrefix        = @"GKCFG_V1:";
static NSString * const kGKNotifyChanged = @"com.songpihuadan.globalkb.prefschanged";
static NSString * const kGKKeyEnabled    = @"Enabled";
static NSString * const kGKKeyVideoB64   = @"VideoB64";
static NSString * const kGKKeyVideoName  = @"VideoName";

// 每个 App 沙盒内的缓存路径
static inline NSString * GKCachePath(void) {
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    NSString *dir = paths.firstObject ?: NSTemporaryDirectory();
    return [dir stringByAppendingPathComponent:@"gk_global_keyboard_cfg.json"];
}

// 只读剪贴板里的配置（不读缓存）
static inline NSDictionary * GKPrefsReadClipboardConfig(void) {
    NSString *raw = [UIPasteboard generalPasteboard].string;
    if (!raw || ![raw hasPrefix:kGKPrefix]) return nil;
    NSString *json = [raw substringFromIndex:kGKPrefix.length];
    NSData *d = [json dataUsingEncoding:NSUTF8StringEncoding];
    if (!d) return nil;
    NSError *err = nil;
    NSDictionary *cfg = [NSJSONSerialization JSONObjectWithData:d options:0 error:&err];
    return (cfg && [cfg isKindOfClass:[NSDictionary class]]) ? cfg : nil;
}

// 读配置：剪贴板优先，读到就更新本地缓存；否则读缓存
static inline NSDictionary * GKPrefsReadConfig(void) {
    NSDictionary *cfg = GKPrefsReadClipboardConfig();
    if (cfg) {
        NSData *cacheData = [NSJSONSerialization dataWithJSONObject:cfg options:0 error:nil];
        [cacheData writeToFile:GKCachePath() atomically:YES];
        return cfg;
    }
    NSData *cached = [NSData dataWithContentsOfFile:GKCachePath()];
    if (cached) {
        NSDictionary *c = [NSJSONSerialization JSONObjectWithData:cached options:0 error:nil];
        if (c && [c isKindOfClass:[NSDictionary class]]) return c;
    }
    return nil;
}

// ===== 进程内配置缓存 =====
// 【性能关键】原实现每次读取都访问 UIPasteboard（跨进程 IPC）+ JSON 解析 + 磁盘 IO。
// hook 回调（layoutSubviews / setState:forKey:）频率极高，等于每敲一个键都读剪贴板，
// 会造成明显输入卡顿。改为进程内缓存一次，仅在配置变更通知 / 写入时失效。
static NSDictionary *_gkCfgCache = nil;
static BOOL _gkCfgLoaded = NO;

static inline NSDictionary * GKPrefsCachedConfig(void) {
    if (!_gkCfgLoaded) {
        _gkCfgCache = GKPrefsReadConfig();
        _gkCfgLoaded = YES;
    }
    return _gkCfgCache;
}

static inline void GKPrefsInvalidateConfig(void) {
    _gkCfgCache = nil;
    _gkCfgLoaded = NO;
}

// 写配置（设置面板调用）
static inline void GKPrefsWriteConfig(BOOL enabled, NSString *videoB64, NSString *videoName) {
    NSMutableDictionary *cfg = [NSMutableDictionary dictionary];
    cfg[kGKKeyEnabled] = @(enabled);
    if (videoB64.length) cfg[kGKKeyVideoB64] = videoB64;
    if (videoName.length) cfg[kGKKeyVideoName] = videoName;
    NSData *json = [NSJSONSerialization dataWithJSONObject:cfg options:0 error:nil];
    NSString *jsonStr = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
    [UIPasteboard generalPasteboard].string = [kGKPrefix stringByAppendingString:jsonStr];
    GKPrefsInvalidateConfig();
}

// 总开关（默认开）
static inline BOOL GKPrefsReadEnabled(void) {
    NSDictionary *cfg = GKPrefsCachedConfig();
    if (!cfg) return YES;
    id v = cfg[kGKKeyEnabled];
    return v ? [v boolValue] : YES;
}

// 自定义视频 base64
static inline NSString * GKPrefsReadVideoB64(void) {
    NSString *s = GKPrefsCachedConfig()[kGKKeyVideoB64];
    return (s.length > 1000) ? s : nil;
}

// 自定义视频名
static inline NSString * GKPrefsReadVideoName(void) {
    return GKPrefsCachedConfig()[kGKKeyVideoName];
}
