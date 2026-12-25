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
#import <objc/runtime.h>
#import "FBPrefs.h"
#import "FBMediaPreviewController.h"

// 让本插件设置页每一行的图标固定显示在左侧，文字/滑块自动右移。
// 用关联对象标记只处理本插件注入的图标，避免影响系统设置其它页面。
static const char kFBInjectedIconKey = 'F';

@interface PSTableCell (FBIconLayout)
- (BOOL)fb_hasInjectedIcon;
- (void)fb_layoutSubviewsWithIcon;
- (void)fb_adjustSliderForIconWithLeft:(CGFloat)left;
@end

@implementation PSTableCell (FBIconLayout)
+ (void)load {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Method orig = class_getInstanceMethod(self, @selector(layoutSubviews));
        Method swiz = class_getInstanceMethod(self, @selector(fb_layoutSubviewsWithIcon));
        if (orig && swiz) method_exchangeImplementations(orig, swiz);
    });
}

- (BOOL)fb_hasInjectedIcon {
    UIImageView *iv = self.imageView;
    return (iv && iv.image && objc_getAssociatedObject(iv, &kFBInjectedIconKey)) ? YES : NO;
}

- (void)fb_adjustSliderForIconWithLeft:(CGFloat)left {
    if (![self fb_hasInjectedIcon]) return;
    NSArray<UIView *> *containers = self.contentView ? @[self.contentView, self] : @[self];
    for (UIView *container in containers) {
        for (UIView *sub in container.subviews) {
            if (![sub isKindOfClass:[UISlider class]]) continue;
            CGRect sf = sub.frame;
            CGFloat right = CGRectGetMaxX(sf);
            if (right <= left + 24.0f) continue;
            sf.origin.x = left;
            sf.size.width = right - left - 12.0f;
            sub.frame = sf;
        }
    }
}

- (void)fb_layoutSubviewsWithIcon {
    [self fb_layoutSubviewsWithIcon]; // 原 layoutSubviews
    if (![self fb_hasInjectedIcon]) return;
    UIImageView *iv = self.imageView;
    if (!iv.superview) [self.contentView addSubview:iv];

    CGFloat h = self.bounds.size.height;
    CGFloat side = MIN(29.0f, MAX(20.0f, h - 8.0f));
    iv.frame = CGRectMake(14.0f, (h - side) / 2.0f, side, side);
    iv.contentMode = UIViewContentModeScaleAspectFit;
    iv.clipsToBounds = YES;
    iv.layer.cornerRadius = side * 0.24f;
    iv.layer.masksToBounds = YES;

    CGFloat tx = CGRectGetMaxX(iv.frame) + 12.0f;
    CGFloat maxW = MAX(0.0f, self.bounds.size.width - tx - 16.0f);
    if (self.textLabel) {
        CGRect tf = self.textLabel.frame;
        tf.origin.x = tx;
        tf.size.width = maxW;
        self.textLabel.frame = tf;
    }
    if (self.detailTextLabel) {
        CGRect df = self.detailTextLabel.frame;
        df.origin.x = tx;
        df.size.width = maxW;
        self.detailTextLabel.frame = df;
    }
    // PSSliderCell 会在 super 之后重新把滑块铺满整行，这里再延后一轮修正。
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        [weakSelf fb_adjustSliderForIconWithLeft:tx];
    });
}
@end

@interface FBPrefsRootListController : PSListController
@end

static UIImage * FBRowIcon(NSString *name) {
    if (name.length == 0) return nil;
    NSBundle *bundle = [NSBundle bundleForClass:[FBPrefsRootListController class]];
    UIImage *img = [UIImage imageNamed:name inBundle:bundle compatibleWithTraitCollection:nil];
    if (!img) img = [UIImage imageNamed:name];
    return img;
}

@implementation FBPrefsRootListController

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [super tableView:tableView cellForRowAtIndexPath:indexPath];
    PSSpecifier *spec = [self specifierAtIndexPath:indexPath];
    NSString *iconName = [spec propertyForKey:@"icon"];
    UIImage *icon = FBRowIcon(iconName);
    if (icon && cell.imageView) {
        cell.imageView.image = icon;
        cell.imageView.contentMode = UIViewContentModeScaleAspectFit;
        cell.imageView.layer.cornerRadius = 7.0f;
        cell.imageView.layer.masksToBounds = YES;
        objc_setAssociatedObject(cell.imageView, &kFBInjectedIconKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [cell setNeedsLayout];
    }
    return cell;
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
