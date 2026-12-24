//
//  FBPrefsRootListController.xm - 自定义文件夹背景 设置面板
//  作者: 怂皮花蛋
//
//  运行在设置 App。所有改动写入 generalPasteboard 的 FBCFG_V1: 配置，
//  并立刻发 Darwin 通知让 SpringBoard 里的 tweak reload，无需 respring。
//  素材优先落盘到公共目录（配置只传路径，不限制大小），失败才回退 base64。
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

// root 守护进程据此把当前素材复制到 SpringBoard 固定可见的缓存文件。
- (void)markActiveMedia:(NSString *)path {
    if (path.length) [path writeToFile:[kFBMediaDir stringByAppendingPathComponent:@"active.path"]
                            atomically:YES encoding:NSUTF8StringEncoding error:nil];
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
        self.pickMode = 3; // 图片和视频统一选择，选中什么就用什么
        PHPickerConfiguration *c = [[PHPickerConfiguration alloc] init];
        c.filter = nil; // 不过滤，随后按 public.image / public.movie 自动识别
        c.selectionLimit = 1;
        PHPickerViewController *p = [[PHPickerViewController alloc] initWithConfiguration:c];
        p.delegate = self;
        [self presentViewController:p animated:YES completion:nil];
    } else {
        [self showTitle:@"不支持" msg:@"需要 iOS 14 或更高版本"];
    }
}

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
        BOOL isMovie = [provider hasItemConformingToTypeIdentifier:@"public.movie"];
        if (mode == 1 || (mode == 3 && !isMovie)) {
            [provider loadDataRepresentationForTypeIdentifier:@"public.image"
                completionHandler:^(NSData * _Nullable data, NSError * _Nullable error) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [weakSelf handleImage:data error:error];
                });
            }];
        } else {
            [provider loadFileRepresentationForTypeIdentifier:@"public.movie"
                completionHandler:^(NSURL * _Nullable url, NSError * _Nullable error) {
                // 临时 URL 只在这个 completion 内有效，落盘必须同步完成。
                // 每个视频使用独立文件名：即使 AVAudioSession/AVPlayer 缓存了旧 URL，
                // 新 URL 也会强制创建新的 AVPlayerItem，不会继续播放旧视频。
                NSString *token = [[NSUUID UUID] UUIDString];
                NSString *newPath = [kFBMediaDir stringByAppendingPathComponent:
                                     [NSString stringWithFormat:@"custom-%@.mp4", token]];
                NSData *vdata = url ? [NSData dataWithContentsOfURL:url] : nil;
        BOOL saved = vdata && [vdata writeToFile:newPath atomically:YES];
        if (saved) [weakSelf markActiveMedia:newPath];
        NSString *b64 = nil;
                if (!saved && vdata) b64 = [vdata base64EncodedStringWithOptions:0];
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
    if (saved) [self markActiveMedia:newPath];
    NSMutableDictionary *cfg = FBPrefsMutableConfig();
    NSString *oldPath = cfg[@"ImagePath"];
    if (saved) {
        cfg[@"ImagePath"] = newPath;
        cfg[@"ImageB64"] = @"";
    } else {
        [cfg removeObjectForKey:@"ImagePath"];
        cfg[@"ImageB64"] = [jpg base64EncodedStringWithOptions:0];
    }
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
    if (saved) {
        cfg[@"VideoPath"] = path;
        cfg[@"VideoB64"] = @"";       // 明确清空旧 base64，避免回退到旧素材
    } else {
        [cfg removeObjectForKey:@"VideoPath"];
        cfg[@"VideoB64"] = b64;
    }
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

#pragma mark - 随意切换 / 清除 / 刷新 / 状态

- (void)useSavedImage:(id)sender {
    NSDictionary *cfg = FBPrefsReadConfig();
    BOOL has = ([cfg[@"ImagePath"] length] > 0 || [cfg[@"ImageB64"] length] > 100);
    if (!has) {
        [self showTitle:@"没有已保存的图片" msg:@"请先用「从相册选择图片」选一张。"];
        return;
    }
    NSMutableDictionary *c = [cfg mutableCopy] ?: [NSMutableDictionary dictionary];
    [self markActiveMedia:c[@"ImagePath"]];
    c[@"Mode"] = @"image";
    [self applyConfig:c success:@"已切换到已保存的图片。"];
}

- (void)useSavedVideo:(id)sender {
    NSDictionary *cfg = FBPrefsReadConfig();
    BOOL has = ([cfg[@"VideoPath"] length] > 0 || [cfg[@"VideoB64"] length] > 1000);
    if (!has) {
        [self showTitle:@"没有已保存的视频" msg:@"请先用「从相册选择视频」选一个。"];
        return;
    }
    NSMutableDictionary *c = [cfg mutableCopy] ?: [NSMutableDictionary dictionary];
    [self markActiveMedia:c[@"VideoPath"]];
    c[@"Mode"] = @"video";
    [self applyConfig:c success:@"已切换到已保存的视频。"];
}

- (void)removeImage:(id)sender {
    NSMutableDictionary *cfg = FBPrefsMutableConfig();
    NSString *oldPath = cfg[@"ImagePath"];
    cfg[@"ImageB64"] = @"";
    cfg[@"ImagePath"] = @"";
    cfg[@"ImageName"] = @"";
    cfg[@"ImageToken"] = @"";
    if ([cfg[@"Mode"] isEqualToString:@"image"]) cfg[@"Mode"] = @"default";
    BOOL applied = [self applyConfig:cfg success:@"已清除自定义图片。"];
    if (applied) {
        if (oldPath.length && [oldPath hasPrefix:kFBMediaDir])
            [[self mediaManager] removeItemAtPath:oldPath error:nil];
        [[self mediaManager] removeItemAtPath:kFBImageFile error:nil];
    }
}

- (void)removeVideo:(id)sender {
    NSMutableDictionary *cfg = FBPrefsMutableConfig();
    NSString *oldPath = cfg[@"VideoPath"];
    // 不能只 removeObjectForKey：缺失字段会让 SpringBoard 回退到旧 plist/旧缓存。
    cfg[@"VideoB64"] = @"";
    cfg[@"VideoPath"] = @"";
    cfg[@"VideoName"] = @"";
    cfg[@"VideoToken"] = @"";
    if ([cfg[@"Mode"] isEqualToString:@"video"]) cfg[@"Mode"] = @"default";
    BOOL applied = [self applyConfig:cfg success:@"已清除自定义视频。"];
    if (applied) {
        if (oldPath.length && [oldPath hasPrefix:kFBMediaDir])
            [[self mediaManager] removeItemAtPath:oldPath error:nil];
        // 兼容旧版固定文件名，清掉遗留文件。
        [[self mediaManager] removeItemAtPath:kFBVideoFile error:nil];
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
