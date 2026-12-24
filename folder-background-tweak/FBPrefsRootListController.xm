//
//  FBPrefsRootListController.xm - 自定义文件夹背景 设置面板
//  作者: 怂皮花蛋
//
//  运行在设置 App。所有改动写入 generalPasteboard 的 FBCFG_V1: 配置，
//  并立刻发 Darwin 通知让 SpringBoard 里的 tweak reload，无需 respring。
//  图片/视频统一选择并通过配置直接传数据，不依赖跨进程文件可见性，不限制大小。
//

#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>
#import <PhotosUI/PhotosUI.h>
#import <AVFoundation/AVFoundation.h>
#import "FBPrefs.h"

@interface FBPrefsRootListController : PSListController <PHPickerViewControllerDelegate>
@end

@interface FBPrefsRootListController ()
- (BOOL)applyConfig:(NSDictionary *)cfg success:(NSString *)msg;
- (void)handleVideo:(BOOL)saved path:(NSString *)path token:(NSString *)token
             base64:(NSString *)b64 name:(NSString *)name
               size:(unsigned long long)size error:(NSError *)error;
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

- (BOOL)applyConfig:(NSDictionary *)cfg success:(NSString *)msg {
    if (!FBPrefsWriteConfig(cfg)) {
        [self showTitle:@"写入失败" msg:@"配置无法写入剪贴板，请重试"];
        return NO;
    }
    FBPrefsNotify();
    [self showTitle:@"已生效" msg:msg];
    return YES;
}

- (NSFileManager *)mediaManager {
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:kFBMediaDir withIntermediateDirectories:YES attributes:nil error:nil];
    return fm;
}

#pragma mark - 开关 / 滑块

// PSSwitchCell、PSSliderCell 的变化：CFPreferences 由 super 写（仅用于面板回显），
// 真实配置同步写剪贴板并通知 SpringBoard。
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    [super setPreferenceValue:value specifier:specifier];
    NSString *key = [specifier propertyForKey:@"key"];
    if ([key isEqualToString:@"Enabled"] || [key isEqualToString:@"DimAlpha"] ||
        [key isEqualToString:@"SoundEnabled"]) {
        NSMutableDictionary *cfg = FBPrefsMutableConfig();
        cfg[key] = value;
        FBPrefsWriteConfig(cfg);
        FBPrefsNotify();
    }
}

#pragma mark - 相册选择

- (void)chooseMedia:(id)sender {
    if (@available(iOS 14.0, *)) {
        PHPickerConfiguration *c = [[PHPickerConfiguration alloc] init];
        c.filter = nil; // 图片、视频统一入口，按 UTType 自动识别
        c.selectionLimit = 1;
        PHPickerViewController *p = [[PHPickerViewController alloc] initWithConfiguration:c];
        p.delegate = self;
        [self presentViewController:p animated:YES completion:nil];
    } else {
        [self showTitle:@"不支持" msg:@"需要 iOS 14 或更高版本"];
    }
}

- (void)picker:(id)picker didFinishPicking:(NSArray *)results API_AVAILABLE(ios(14.0)) {
    [picker dismissViewControllerAnimated:YES completion:^{
        if (results.count == 0) return;
        id result = results.firstObject;
        id provider = [result itemProvider];
        if (!provider) return;
        __weak typeof(self) weakSelf = self;
        BOOL isMovie = [provider hasItemConformingToTypeIdentifier:@"public.movie"];
        if (!isMovie) {
            [provider loadDataRepresentationForTypeIdentifier:@"public.image"
                completionHandler:^(NSData * _Nullable data, NSError * _Nullable error) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [weakSelf handleImage:data error:error];
                });
            }];
        } else {
            [provider loadFileRepresentationForTypeIdentifier:@"public.movie"
                completionHandler:^(NSURL * _Nullable url, NSError * _Nullable error) {
                // 临时 URL 只在这个 completion 内有效，读取必须同步完成。
                // 每次选视频生成独立 UUID Token，强制重建播放器，避免复用旧视频。
                NSString *token = [[NSUUID UUID] UUIDString];
                NSString *newPath = [kFBMediaDir stringByAppendingPathComponent:
                                     [NSString stringWithFormat:@"custom-%@.mp4", token]];
                NSData *vdata = url ? [NSData dataWithContentsOfURL:url] : nil;
                BOOL saved = vdata && [vdata writeToFile:newPath atomically:YES];
                NSString *b64 = vdata ? [vdata base64EncodedStringWithOptions:0] : nil;
                unsigned long long size = vdata.length;
                NSString *name = url.lastPathComponent ?: @"自定义视频";
                dispatch_async(dispatch_get_main_queue(), ^{
                    [weakSelf handleVideo:saved path:newPath token:token
                                    base64:b64 name:name size:size error:error];
                });
            }];
        }
    }];
}

// 图片：等比缩到最长边 1600 后转 JPEG，落盘到公共目录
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

    NSString *token = [[NSUUID UUID] UUIDString];
    NSString *newPath = [kFBMediaDir stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"custom-%@.jpg", token]];
    BOOL saved = [jpg writeToFile:newPath atomically:YES];
    NSMutableDictionary *cfg = FBPrefsMutableConfig();
    NSString *oldPath = cfg[@"ImagePath"];
    // 文件只作为素材留存；背景数据直接走剪贴板通道，避免 SpringBoard 与设置 App
    // 在 roothide 环境下看到不同文件内容。这里不设置任何大小上限。
    [cfg removeObjectForKey:@"ImagePath"];
    cfg[@"ImageB64"] = [jpg base64EncodedStringWithOptions:0];
    cfg[@"ImageToken"] = token;
    cfg[@"ImageName"] = @"相册图片";
    cfg[@"Mode"] = @"image";                 // 选中什么就是什么
    BOOL applied = [self applyConfig:cfg success:[NSString stringWithFormat:
        @"已切换到你选的图片（%.1f KB，%@）。\n打开任意文件夹即可看到效果。",
        jpg.length / 1024.0, saved ? @"已保存" : @"走剪贴板通道"]];
    if (applied && saved && oldPath.length && ![oldPath isEqualToString:newPath] &&
        [oldPath hasPrefix:kFBMediaDir]) {
        [[self mediaManager] removeItemAtPath:oldPath error:nil];
    }
}

// 视频：不限大小，优先落盘（配置只传路径），落盘失败才用 base64 兜底
- (void)handleVideo:(BOOL)saved path:(NSString *)path token:(NSString *)token
             base64:(NSString *)b64 name:(NSString *)name
               size:(unsigned long long)size error:(NSError *)error {
    if (!saved && !b64) {
        [self showTitle:@"读取失败" msg:error.localizedDescription ?: @"无法读取该视频"];
        return;
    }
    NSMutableDictionary *cfg = FBPrefsMutableConfig();
    NSString *oldPath = cfg[@"VideoPath"];
    // 与图片一致：文件留存 + 数据直传，不依赖跨进程文件路径，不限制大小。
    [cfg removeObjectForKey:@"VideoPath"];
    cfg[@"VideoB64"] = b64;
    cfg[@"VideoToken"] = token;       // 版本标识：内容变化时强制重建播放器
    cfg[@"VideoName"] = name;
    cfg[@"Mode"] = @"video";
    BOOL applied = [self applyConfig:cfg success:[NSString stringWithFormat:
        @"已切换到你选的视频（%.1f MB，%@）。\n打开任意文件夹即可看到效果。",
        size / 1024.0 / 1024.0, saved ? @"已落盘不限大小" : @"走剪贴板通道"]];
    // 只有新配置成功生效后才删除旧文件；失败时保留旧素材供恢复。
    if (applied && oldPath.length && ![oldPath isEqualToString:path]) {
        if ([oldPath hasPrefix:kFBMediaDir]) {
            [[self mediaManager] removeItemAtPath:oldPath error:nil];
        }
    }
}

#pragma mark - 清除 / 刷新 / 状态

- (void)clearMedia:(id)sender {
    NSMutableDictionary *cfg = FBPrefsMutableConfig();
    // 必须写显式空值：仅删字段会让 SpringBoard 回退到旧 plist/旧缓存。
    cfg[@"Mode"] = @"default";
    cfg[@"ImageB64"] = @"";
    cfg[@"ImagePath"] = @"";
    cfg[@"ImageName"] = @"";
    cfg[@"ImageToken"] = @"";
    cfg[@"VideoB64"] = @"";
    cfg[@"VideoPath"] = @"";
    cfg[@"VideoName"] = @"";
    cfg[@"VideoToken"] = @"";
    BOOL applied = [self applyConfig:cfg success:@"已清除自定义背景，恢复系统默认文件夹背景。"];
    if (applied) {
        NSFileManager *fm = [self mediaManager];
        NSArray *items = [fm contentsOfDirectoryAtPath:kFBMediaDir error:nil];
        for (NSString *name in items) {
            if ([name hasPrefix:@"custom-"]) {
                [fm removeItemAtPath:[kFBMediaDir stringByAppendingPathComponent:name] error:nil];
            }
        }
        [fm removeItemAtPath:kFBImageFile error:nil];
        [fm removeItemAtPath:kFBVideoFile error:nil];
    }
}

- (void)resetAll:(id)sender {
    FBPrefsWriteConfig(@{ @"Enabled": @YES, @"DimAlpha": @0.25, @"Mode": @"default", @"SoundEnabled": @NO });
    FBPrefsNotify();
    [self showTitle:@"已恢复默认" msg:@"开关、暗化程度与当前背景全部恢复默认。已保存的素材文件仍保留。"];
}

- (void)refreshNow:(id)sender {
    FBPrefsNotify();
    [self showTitle:@"已刷新" msg:@"已通知 SpringBoard 重新读取配置并刷新文件夹。"];
}

- (void)showStatus:(id)sender {
    [self showTitle:@"当前配置" msg:FBPrefsStatusText()];
}

@end
