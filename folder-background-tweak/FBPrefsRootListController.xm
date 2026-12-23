//
//  FBPrefsRootListController.xm - 自定义文件夹背景 设置面板
//  作者: 怂皮花蛋
//
//  运行在设置 App。所有改动写入 generalPasteboard 的 FBCFG_V1: 配置，
//  并立刻发 Darwin 通知让 SpringBoard 里的 tweak reload，无需 respring。
//

#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>
#import <PhotosUI/PhotosUI.h>
#import <AVFoundation/AVFoundation.h>
#import "FBPrefs.h"

@interface FBPrefsRootListController : PSListController <PHPickerViewControllerDelegate>
@property (nonatomic) NSInteger pickMode; // 1=图片 2=视频
@end

@implementation FBPrefsRootListController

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

- (void)applyConfig:(NSDictionary *)cfg success:(NSString *)msg {
    if (!FBPrefsWriteConfig(cfg)) {
        [self showTitle:@"写入失败" msg:@"配置无法写入剪贴板，请重试"];
        return;
    }
    FBPrefsNotify();
    [self showTitle:@"已生效" msg:msg];
}

#pragma mark - 开关 / 滑块

// PSSwitchCell、PSSliderCell 的变化：CFPreferences 由 super 写（仅用于面板回显），
// 真实配置同步写剪贴板并通知 SpringBoard。
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    [super setPreferenceValue:value specifier:specifier];
    NSString *key = [specifier propertyForKey:@"key"];
    if ([key isEqualToString:@"Enabled"] || [key isEqualToString:@"DimAlpha"]) {
        NSMutableDictionary *cfg = FBPrefsMutableConfig();
        cfg[key] = value;
        FBPrefsWriteConfig(cfg);
        FBPrefsNotify();
    }
}

#pragma mark - 相册选择

- (void)chooseImage:(id)sender {
    if (@available(iOS 14.0, *)) {
        self.pickMode = 1;
        PHPickerConfiguration *c = [[PHPickerConfiguration alloc] init];
        c.filter = [PHPickerFilter imagesFilter];
        c.selectionLimit = 1;
        PHPickerViewController *p = [[PHPickerViewController alloc] initWithConfiguration:c];
        p.delegate = self;
        [self presentViewController:p animated:YES completion:nil];
    } else {
        [self showTitle:@"不支持" msg:@"需要 iOS 14 或更高版本"];
    }
}

- (void)chooseVideo:(id)sender {
    if (@available(iOS 14.0, *)) {
        self.pickMode = 2;
        PHPickerConfiguration *c = [[PHPickerConfiguration alloc] init];
        c.filter = [PHPickerFilter videosFilter];
        c.selectionLimit = 1;
        PHPickerViewController *p = [[PHPickerViewController alloc] initWithConfiguration:c];
        p.delegate = self;
        [self presentViewController:p animated:YES completion:nil];
    } else {
        [self showTitle:@"不支持" msg:@"需要 iOS 14 或更高版本"];
    }
}

- (void)picker:(id)picker didFinishPicking:(NSArray *)results API_AVAILABLE(ios(14.0)) {
    NSInteger mode = self.pickMode;
    [picker dismissViewControllerAnimated:YES completion:^{
        if (results.count == 0) return;
        id result = results.firstObject;
        id provider = [result itemProvider];
        if (!provider) return;
        __weak typeof(self) weakSelf = self;
        if (mode == 1) {
            [provider loadDataRepresentationForTypeIdentifier:@"public.image"
                completionHandler:^(NSData * _Nullable data, NSError * _Nullable error) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [weakSelf handleImage:data error:error];
                });
            }];
        } else {
            [provider loadFileRepresentationForTypeIdentifier:@"public.movie"
                completionHandler:^(NSURL * _Nullable url, NSError * _Nullable error) {
                NSData *data = url ? [NSData dataWithContentsOfURL:url] : nil;
                NSString *name = url.lastPathComponent ?: @"自定义视频";
                dispatch_async(dispatch_get_main_queue(), ^{
                    [weakSelf handleVideo:data name:name error:error];
                });
            }];
        }
    }];
}

// 图片：等比缩到最长边 1600 后转 JPEG，避免剪贴板塞入超大 base64
- (void)handleImage:(NSData *)data error:(NSError *)error {
    if (!data) {
        [self showTitle:@"读取失败" msg:error.localizedDescription ?: @"未知错误"];
        return;
    }
    UIImage *img = [UIImage imageWithData:data];
    if (!img) {
        [self showTitle:@"读取失败" msg:@"无法解析该图片"];
        return;
    }
    CGFloat maxSide = 1600.f;
    CGFloat scale = MIN(1.f, maxSide / MAX(img.size.width, img.size.height));
    CGSize target = CGSizeMake(img.size.width * scale, img.size.height * scale);
    UIGraphicsBeginImageContextWithOptions(target, YES, 1.0);
    [img drawInRect:CGRectMake(0, 0, target.width, target.height)];
    UIImage *small = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    NSData *jpg = UIImageJPEGRepresentation(small, 0.85);
    if (!jpg) {
        [self showTitle:@"处理失败" msg:@"图片压缩失败"];
        return;
    }

    NSMutableDictionary *cfg = FBPrefsMutableConfig();
    cfg[@"ImageB64"] = [jpg base64EncodedStringWithOptions:0];
    cfg[@"ImageName"] = @"相册图片";
    [cfg removeObjectForKey:@"VideoB64"];
    [cfg removeObjectForKey:@"VideoName"];
    [self applyConfig:cfg success:[NSString stringWithFormat:
        @"已换成你选的图片（%.1f KB）。\n打开任意文件夹即可看到效果。", jpg.length / 1024.0]];
}

// 视频：base64 走同一通道，SpringBoard 侧解码到自己 Caches 再循环播放
- (void)handleVideo:(NSData *)data name:(NSString *)name error:(NSError *)error {
    if (!data) {
        [self showTitle:@"读取失败" msg:error.localizedDescription ?: @"未知错误"];
        return;
    }
    if (data.length < 10000) {
        [self showTitle:@"视频太小" msg:@"读取失败，请换一个视频"];
        return;
    }
    if (data.length > 20 * 1024 * 1024) {
        [self showTitle:@"视频太大" msg:[NSString stringWithFormat:
            @"所选视频 %.1f MB，剪贴板通道建议不超过 20 MB。\n请换一个短视频。",
            data.length / 1024.0 / 1024.0]];
        return;
    }

    NSMutableDictionary *cfg = FBPrefsMutableConfig();
    cfg[@"VideoB64"] = [data base64EncodedStringWithOptions:0];
    cfg[@"VideoName"] = name;
    [cfg removeObjectForKey:@"ImageB64"];
    [cfg removeObjectForKey:@"ImageName"];
    [self applyConfig:cfg success:[NSString stringWithFormat:
        @"已换成你选的视频（%.1f MB，静音循环播放）。\n打开任意文件夹即可看到效果。",
        data.length / 1024.0 / 1024.0]];
}

#pragma mark - 清除 / 刷新 / 状态

- (void)removeImage:(id)sender {
    NSMutableDictionary *cfg = FBPrefsMutableConfig();
    [cfg removeObjectForKey:@"ImageB64"];
    [cfg removeObjectForKey:@"ImageName"];
    [self applyConfig:cfg success:@"已清除自定义图片，恢复默认背景图。"];
}

- (void)removeVideo:(id)sender {
    NSMutableDictionary *cfg = FBPrefsMutableConfig();
    [cfg removeObjectForKey:@"VideoB64"];
    [cfg removeObjectForKey:@"VideoName"];
    [self applyConfig:cfg success:@"已清除自定义视频。"];
}

- (void)resetAll:(id)sender {
    FBPrefsWriteConfig(@{ @"Enabled": @YES, @"DimAlpha": @0.25 });
    FBPrefsNotify();
    [self showTitle:@"已恢复默认" msg:@"开关、暗化程度与自定义背景全部恢复默认。"];
}

- (void)refreshNow:(id)sender {
    FBPrefsNotify();
    [self showTitle:@"已刷新" msg:@"已通知 SpringBoard 重新读取配置并刷新文件夹。"];
}

- (void)showStatus:(id)sender {
    [self showTitle:@"当前配置" msg:FBPrefsStatusText()];
}

@end
