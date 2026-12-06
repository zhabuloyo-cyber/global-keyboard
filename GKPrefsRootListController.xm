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

@interface GKPrefsRootListController : PSListController <PHPickerViewControllerDelegate, UIAlertViewDelegate>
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
        [[[UIAlertView alloc] initWithTitle:@"不支持" message:@"需要 iOS 14 或更高版本"
                                   delegate:nil cancelButtonTitle:@"好的" otherButtonTitles:nil] show];
    }
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    if (results.count == 0) return;
    PHPickerResult *result = results.firstObject;
    if (![result.itemProvider canLoadObjectOfClass:[NSURL class]]) {
        // 兜底用 fileRepresentation
    }
    __weak typeof(self) weakSelf = self;
    [result.itemProvider loadFileRepresentationForTypeIdentifier:@"public.movie"
        completionHandler:^(NSURL * _Nullable url, NSError * _Nullable error) {
        if (!url) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [[[UIAlertView alloc] initWithTitle:@"读取失败" message:error.localizedDescription
                                           delegate:nil cancelButtonTitle:@"好的" otherButtonTitles:nil] show];
            });
            return;
        }
        NSData *data = [NSData dataWithContentsOfURL:url];
        if (!data || data.length < 10000) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [[[UIAlertView alloc] initWithTitle:@"视频太小或读取失败" message:@"请换一个视频"
                                           delegate:nil cancelButtonTitle:@"好的" otherButtonTitles:nil] show];
            });
            return;
        }
        NSString *b64 = [data base64EncodedStringWithOptions:0];
        NSString *name = url.lastPathComponent ?: @"自定义视频";
        dispatch_async(dispatch_get_main_queue(), ^{
            weakSelf.pendingB64 = b64;
            weakSelf.pendingName = name;
            NSString *msg = [NSString stringWithFormat:@"已选：%@\n大小 %.1f MB\n是否设为键盘背景？",
                             name, data.length / 1024.0 / 1024.0];
            [[[UIAlertView alloc] initWithTitle:@"自定义键盘视频" message:msg
                                       delegate:weakSelf cancelButtonTitle:@"取消"
                               otherButtonTitles:@"设为背景", nil] show];
        });
    }];
}

- (void)alertView:(UIAlertView *)alertView clickedButtonAtIndex:(NSInteger)buttonIndex {
    if (buttonIndex == 1 && self.pendingB64.length > 0) {  // 设为背景
        CFPreferencesSetAppValue((__bridge CFStringRef)kKeyB64, (__bridge CFStringRef)self.pendingB64,
                                 (__bridge CFStringRef)kDomain);
        CFPreferencesSetAppValue((__bridge CFStringRef)kKeyName, (__bridge CFStringRef)self.pendingName,
                                 (__bridge CFStringRef)kDomain);
        [self notifyTweaks];
        self.pendingB64 = nil;
        // 刷新设置页显示
        [self reloadSpecifiers];
    }
}

// 恢复默认（清除自定义视频）
- (void)resetVideo:(id)sender {
    CFPreferencesSetAppValue((__bridge CFStringRef)kKeyB64, NULL, (__bridge CFStringRef)kDomain);
    CFPreferencesSetAppValue((__bridge CFStringRef)kKeyName, NULL, (__bridge CFStringRef)kDomain);
    [self notifyTweaks];
    [[[UIAlertView alloc] initWithTitle:@"已恢复默认" message:@"键盘背景已换回内置视频"
                               delegate:nil cancelButtonTitle:@"好的" otherButtonTitles:nil] show];
}

// 总开关变化时也通知
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    [super setPreferenceValue:value specifier:specifier];
    [self notifyTweaks];
}

@end
