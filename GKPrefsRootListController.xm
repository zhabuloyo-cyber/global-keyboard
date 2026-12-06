#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>
#import <PhotosUI/PhotosUI.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreFoundation/CoreFoundation.h>

/*
 * 全局键盘视频背景 - 设置面板
 * 作者: 怂皮花蛋
 * 运行在设置 App 进程；通过 CFPreferences 把配置写入全局域，
 * 再发 Darwin 通知让所有 App 里的 tweak 立即刷新。
 */

static NSString * const kDomain   = @"com.songpihuadan.globalkb";
static NSString * const kNotify   = @"com.songpihuadan.globalkb.prefschanged";
static NSString * const kKeyB64   = @"CustomVideoB64";
static NSString * const kKeyName  = @"CustomVideoName";

@interface GKPrefsRootListController : PSListController <PHPickerViewControllerDelegate>
@property (nonatomic, strong) NSString *pendingB64;
@property (nonatomic, strong) NSString *pendingName;
@end

@implementation GKPrefsRootListController

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

// 弹提示（UIAlertController）
- (void)showTitle:(NSString *)title msg:(NSString *)msg {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title
        message:msg preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

// 发送 Darwin 通知 + 同步偏好，让 tweak 立即刷新
- (void)notifyTweaks {
    CFPreferencesAppSynchronize((__bridge CFStringRef)kDomain);
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)kNotify, NULL, NULL, true);
}

// 从相册选视频按钮
- (void)chooseVideo:(id)sender {
    if (@available(iOS 14.0, *)) {
        PHPickerConfiguration *config = [[PHPickerConfiguration alloc] init];
        config.filter = [PHPickerFilter videosFilter];
        config.selectionLimit = 1;
        PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:config];
        picker.delegate = self;
        [self presentViewController:picker animated:YES completion:nil];
    } else {
        [self showTitle:@"不支持" msg:@"需要 iOS 14 或更高版本"];
    }
}

// 代理方法签名用 id 擦除 PHPickerResult 类型，避开编译期可用性检查
- (void)picker:(id)picker didFinishPicking:(NSArray *)results API_AVAILABLE(ios(14.0)) {
    [picker dismissViewControllerAnimated:YES completion:nil];
    if (results.count == 0) return;
    id result = results.firstObject;
    id provider = [result itemProvider];
    if (!provider) return;

    __weak typeof(self) weakSelf = self;
    [provider loadFileRepresentationForTypeIdentifier:@"public.movie"
        completionHandler:^(NSURL * _Nullable url, NSError * _Nullable error) {
        if (!url) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakSelf showTitle:@"读取失败" msg:error.localizedDescription ?: @"未知错误"];
            });
            return;
        }
        NSData *data = [NSData dataWithContentsOfURL:url];
        if (!data || data.length < 10000) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakSelf showTitle:@"视频太小或读取失败" msg:@"请换一个视频"];
            });
            return;
        }
        NSString *b64 = [data base64EncodedStringWithOptions:0];
        NSString *name = url.lastPathComponent ?: @"自定义视频";

        dispatch_async(dispatch_get_main_queue(), ^{
            UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"自定义键盘视频"
                message:[NSString stringWithFormat:@"已选：%@\n大小 %.1f MB\n是否设为键盘背景？",
                         name, data.length / 1024.0 / 1024.0]
                preferredStyle:UIAlertControllerStyleAlert];
            [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
            [ac addAction:[UIAlertAction actionWithTitle:@"设为背景" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                CFPreferencesSetAppValue((__bridge CFStringRef)kKeyB64, (__bridge CFStringRef)b64,
                                         (__bridge CFStringRef)kDomain);
                CFPreferencesSetAppValue((__bridge CFStringRef)kKeyName, (__bridge CFStringRef)name,
                                         (__bridge CFStringRef)kDomain);
                [weakSelf notifyTweaks];
                [weakSelf reloadSpecifiers];
            }]];
            [weakSelf presentViewController:ac animated:YES completion:nil];
        });
    }];
}

// 恢复默认（清除自定义视频）
- (void)resetVideo:(id)sender {
    CFPreferencesSetAppValue((__bridge CFStringRef)kKeyB64, NULL, (__bridge CFStringRef)kDomain);
    CFPreferencesSetAppValue((__bridge CFStringRef)kKeyName, NULL, (__bridge CFStringRef)kDomain);
    [self notifyTweaks];
    [self showTitle:@"已恢复默认" msg:@"键盘背景已换回内置视频"];
}

// 总开关变化时也通知
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    [super setPreferenceValue:value specifier:specifier];
    [self notifyTweaks];
}

@end
