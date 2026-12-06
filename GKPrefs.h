//
//  GKPrefs.h - 全局偏好读写 (CFPreferences 跨沙盒通道)
//  作者: 怂皮花蛋
//
//  设置面板(bundle, 设置App进程) 与 tweak(各App进程) 通过 cfprefsd 共享数据，
//  绕过 App 沙盒文件隔离。已实测 2MB 字符串跨进程读写成功。
//

#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>

static NSString * const kGKPrefsDomain = @"com.songpihuadan.globalkb";
static NSString * const kGKKeyEnabled  = @"Enabled";       // NSNumber(BOOL), 默认 YES
static NSString * const kGKKeyVideoB64 = @"CustomVideoB64"; // 自定义视频 base64 字符串
static NSString * const kGKKeyVideoName= @"CustomVideoName";// 显示名
//  Darwin 通知：设置改动后让已运行的 App 立即刷新
static NSString * const kGKNotifyChanged = @"com.songpihuadan.globalkb.prefschanged";

static inline BOOL GKPrefsReadEnabled(void) {
    CFPropertyListRef raw = CFPreferencesCopyAppValue(
        (__bridge CFStringRef)kGKKeyEnabled, (__bridge CFStringRef)kGKPrefsDomain);
    if (!raw) return YES;  // 默认开启
    CFBooleanRef v = (CFBooleanRef)raw;
    BOOL on = (CFGetTypeID(v) == CFBooleanGetTypeID()) ? CFBooleanGetValue(v) : YES;
    CFRelease(raw);
    return on;
}

static inline NSString * GKPrefsReadVideoB64(void) {
    CFPropertyListRef raw = CFPreferencesCopyAppValue(
        (__bridge CFStringRef)kGKKeyVideoB64, (__bridge CFStringRef)kGKPrefsDomain);
    if (!raw) return nil;
    if (CFGetTypeID(raw) != CFStringGetTypeID()) { CFRelease(raw); return nil; }
    NSString *s = (__bridge_transfer NSString *)raw;
    return s.length > 0 ? s : nil;
}

static inline NSString * GKPrefsReadVideoName(void) {
    CFPropertyListRef raw = CFPreferencesCopyAppValue(
        (__bridge CFStringRef)kGKKeyVideoName, (__bridge CFStringRef)kGKPrefsDomain);
    if (!raw) return nil;
    if (CFGetTypeID(raw) != CFStringGetTypeID()) { CFRelease(raw); return nil; }
    return (__bridge_transfer NSString *)raw;
}
