#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>
#import <PhotosUI/PhotosUI.h>
#import <AVFoundation/AVFoundation.h>
#import "GKPrefs.h"

/*
 * 全局键盘视频背景 - 设置面板
 * 作者: 怂皮花蛋
 * 运行在设置 App；选视频后写入 generalPasteboard（唯一实测跨 App 通道），
 * 再发 Darwin 通知让所有 App 里的 tweak 立即刷新。
 */

@interface GKPrefsRootListController : PSListController <PHPickerViewControllerDelegate>
@end

@implementation GKPrefsRootListController

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

- (void)showTitle:(NSString *)title msg:(NSString *)msg {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title
        message:msg preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

// 发 Darwin 通知让 tweak 立即刷新
- (void)notifyTweaks {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)kGKNotifyChanged, NULL, NULL, true);
}

// 当前总开关状态（从 specifier 读，默认开）
- (BOOL)currentEnabled {
    PSSpecifier *spec = [self specifierForID:@"Enabled"];
    if (!spec) return YES;
    id v = [self valueForSpecifier:spec];
    return v ? [v boolValue] : YES;
}

// 从相册选视频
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
                GKPrefsWriteConfig([weakSelf currentEnabled], b64, name);
                [weakSelf notifyTweaks];
                [weakSelf showTitle:@"已设置" msg:@"键盘背景已换成你选的视频，请重新弹一次键盘"];
            }]];
            [weakSelf presentViewController:ac animated:YES completion:nil];
        });
    }];
}

// 恢复默认（清除自定义视频）
- (void)resetVideo:(id)sender {
    GKPrefsWriteConfig([self currentEnabled], nil, nil);
    [self notifyTweaks];
    [self showTitle:@"已恢复默认" msg:@"键盘背景已换回内置视频"];
}

// 总开关变化时也写配置 + 通知
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    [super setPreferenceValue:value specifier:specifier];
    NSString *key = [specifier propertyForKey:@"key"];
    if ([key isEqualToString:@"Enabled"]) {
        NSDictionary *cfg = GKPrefsReadConfig();
        GKPrefsWriteConfig([value boolValue], cfg[@"VideoB64"], cfg[@"VideoName"]);
        [self notifyTweaks];
    }
}

@end
