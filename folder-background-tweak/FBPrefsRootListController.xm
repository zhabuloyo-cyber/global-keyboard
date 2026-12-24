//
//  FBPrefsRootListController.xm - 自定义文件夹背景 设置面板
//  作者: 怂皮花蛋
//
//  运行在设置 App。所有改动写入 generalPasteboard 的 FBCFG_V1: 配置，
//  并立刻发 Darwin 通知让 SpringBoard 里的 tweak reload，无需 respring。
//  背景素材由用户自己放进 kFBMediaDir，通过预览面板点选，插件不复制、不删除。
//

#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>
#import "FBPrefs.h"
#import "FBMediaPreviewController.h"

@interface FBPrefsRootListController : PSListController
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

#pragma mark - 素材预览 / 清除 / 刷新 / 状态

- (void)openPreview:(id)sender {
    FBMediaPreviewController *vc = [[FBMediaPreviewController alloc] initWithMediaDirectory:kFBMediaDir];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)openFolder:(id)sender {
    __weak typeof(self) weakSelf = self;
    [[UIApplication sharedApplication] openURL:FBPrefsFilzaFolderURL() options:@{} completionHandler:^(BOOL success) {
        if (success) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf showTitle:@"无法打开素材文件夹"
                msg:@"未检测到 Filza。请手动用文件管理器打开：\n/var/mobile/Library/FolderBackground/"];
        });
    }];
}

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
    if (FBPrefsWriteConfig(cfg)) {
        FBPrefsNotify();
        [self showTitle:@"已清除当前背景" msg:@"已恢复系统默认文件夹背景，素材文件夹里的文件不会被删除。"];
    } else {
        [self showTitle:@"写入失败" msg:@"配置无法写入剪贴板，请重试"];
    }
}

- (void)resetAll:(id)sender {
    FBPrefsWriteConfig(@{ @"Enabled": @YES, @"DimAlpha": @0.25, @"Mode": @"default", @"SoundEnabled": @NO });
    FBPrefsNotify();
    [self showTitle:@"已恢复默认" msg:@"开关、暗化程度与当前背景全部恢复默认，素材文件夹里的文件不会被删除。"];
}

- (void)refreshNow:(id)sender {
    FBPrefsNotify();
    [self showTitle:@"已刷新" msg:@"已通知 SpringBoard 重新读取配置并刷新文件夹。"];
}

- (void)showStatus:(id)sender {
    [self showTitle:@"当前配置" msg:FBPrefsStatusText()];
}

@end
