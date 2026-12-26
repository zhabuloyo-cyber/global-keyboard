//
//  DIPrefsRootListController.xm - 灵动岛视频背景 设置面板
//  作者: 怂皮花蛋
//
//  运行在设置 App。所有改动写入 generalPasteboard 的 DICFG_V1: 配置，
//  并立刻发 Darwin 通知让 SpringBoard 里的 tweak reload，无需 respring。
//  背景素材由用户自己放进 kDIMediaDir，通过预览面板点选，插件不复制、不删除。
//

#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "DIPrefs.h"
#import "DIMediaPreviewController.h"

// 让本插件设置页每一行的图标固定显示在左侧，文字/滑块自动右移。
// 用关联对象标记只处理本插件注入的图标，避免影响系统设置其它页面。
static const char kDIInjectedIconKey = 'F';

@interface PSTableCell (DIIconLayout)
- (BOOL)di_hasInjectedIcon;
- (void)di_layoutSubviewsWithIcon;
- (void)di_adjustSliderForIconWithLeft:(CGFloat)left;
@end

@implementation PSTableCell (DIIconLayout)
+ (void)load {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Method orig = class_getInstanceMethod(self, @selector(layoutSubviews));
        Method swiz = class_getInstanceMethod(self, @selector(di_layoutSubviewsWithIcon));
        if (orig && swiz) method_exchangeImplementations(orig, swiz);
    });
}

- (BOOL)di_hasInjectedIcon {
    UIImageView *iv = self.imageView;
    return (iv && iv.image && objc_getAssociatedObject(iv, &kDIInjectedIconKey)) ? YES : NO;
}

- (void)di_adjustSliderForIconWithLeft:(CGFloat)left {
    if (![self di_hasInjectedIcon]) return;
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

- (void)di_layoutSubviewsWithIcon {
    [self di_layoutSubviewsWithIcon]; // 原 layoutSubviews
    if (![self di_hasInjectedIcon]) return;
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
        [weakSelf di_adjustSliderForIconWithLeft:tx];
    });
}
@end

// 逐帧组选择页：列出 frames/<岛>/ 下的子文件夹，每组是一套逐帧图。
@interface DIFrameGroupController : UITableViewController
@property (nonatomic) NSInteger island;          // 0 紧凑岛 / 1 展开岛
@property (nonatomic, copy) NSString *islandName;
@property (nonatomic, copy) NSString *rootDir;
@property (nonatomic, strong) NSArray<NSString *> *groups;
@property (nonatomic, copy) NSString *selected;
- (instancetype)initWithIsland:(NSInteger)island;
@end

@implementation DIFrameGroupController
- (instancetype)initWithIsland:(NSInteger)island {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _island = island;
        _islandName = (island == 1) ? @"展开岛" : @"紧凑岛";
        _rootDir = [NSString stringWithFormat:@"%@/frames/%@", kDIMediaDir, _islandName];
        self.title = [NSString stringWithFormat:@"%@ · 逐帧组", _islandName];
        self.navigationItem.rightBarButtonItem =
            [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                          target:self action:@selector(done:)];
    }
    return self;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    [self reload];
}
- (void)reload {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *names = [fm contentsOfDirectoryAtPath:self.rootDir error:nil] ?: @[];
    NSMutableArray *groups = [NSMutableArray array];
    for (NSString *n in names) {
        if ([n hasPrefix:@"."]) continue;
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:[self.rootDir stringByAppendingPathComponent:n] isDirectory:&isDir] && isDir)
            [groups addObject:n];
    }
    [groups sortUsingSelector:@selector(localizedStandardCompare:)];
    self.groups = groups;
    NSString *key = (self.island == 1) ? @"FrameGroupExpanded" : @"FrameGroupCompact";
    id v = DIPrefsReadConfig()[key];
    NSString *sel = [v isKindOfClass:[NSString class]] ? v : nil;
    self.selected = (sel.length && [groups containsObject:sel]) ? sel : groups.firstObject;
    [self.tableView reloadData];
}
- (void)done:(id)sender { [self dismissViewControllerAnimated:YES completion:nil]; }
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 1; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)sec {
    return (NSInteger)self.groups.count;
}
- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)sec {
    return @"每个子文件夹是一组逐帧图，选中后立刻生效";
}
- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)sec {
    return [NSString stringWithFormat:@"目录：%@\n把 PNG/JPG 按文件名顺序放进子文件夹即可新增一组。", self.rootDir];
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:@"g"];
    if (!c) c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"g"];
    NSString *n = self.groups[(NSUInteger)ip.row];
    c.textLabel.text = n;
    NSString *p = [self.rootDir stringByAppendingPathComponent:n];
    NSArray *fs = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:p error:nil] ?: @[];
    c.detailTextLabel.text = [NSString stringWithFormat:@"%lu 个文件", (unsigned long)fs.count];
    c.accessoryType = [n isEqualToString:self.selected] ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return c;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    NSString *n = self.groups[(NSUInteger)ip.row];
    NSMutableDictionary *cfg = DIPrefsMutableConfig();
    cfg[(self.island == 1) ? @"FrameGroupExpanded" : @"FrameGroupCompact"] = n;
    if (DIPrefsWriteConfig(cfg)) DIPrefsNotify();
    self.selected = n;
    [tv reloadData];
}
@end

@interface DIPrefsRootListController : PSListController
@end

static UIImage * DIRowIcon(NSString *name) {
    if (name.length == 0) return nil;
    NSBundle *bundle = [NSBundle bundleForClass:[DIPrefsRootListController class]];
    UIImage *img = [UIImage imageNamed:name inBundle:bundle compatibleWithTraitCollection:nil];
    if (!img) img = [UIImage imageNamed:name];
    return img;
}

@implementation DIPrefsRootListController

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
    UIImage *icon = DIRowIcon(iconName);
    if (icon && cell.imageView) {
        cell.imageView.image = icon;
        cell.imageView.contentMode = UIViewContentModeScaleAspectFit;
        cell.imageView.layer.cornerRadius = 7.0f;
        cell.imageView.layer.masksToBounds = YES;
        objc_setAssociatedObject(cell.imageView, &kDIInjectedIconKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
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
        [key isEqualToString:@"HideCurtain"] ||
        [key isEqualToString:@"FrameEnabledCompact"] || [key isEqualToString:@"FrameEnabledExpanded"] ||
        [key isEqualToString:@"FrameFPSCompact"] || [key isEqualToString:@"FrameFPSExpanded"] ||
        [key isEqualToString:@"FrameSpeedCompact"] || [key isEqualToString:@"FrameSpeedExpanded"] ||
        [key isEqualToString:@"FrameCompactScale"] || [key isEqualToString:@"FrameCompactOffsetX"] ||
        [key isEqualToString:@"FrameCompactOffsetY"] ||
        [key isEqualToString:@"FrameExpandedScale"] || [key isEqualToString:@"FrameExpandedOffsetX"] ||
        [key isEqualToString:@"FrameExpandedOffsetY"]) {
        NSMutableDictionary *cfg = DIPrefsMutableConfig();
        cfg[key] = value;
        DIPrefsWriteConfig(cfg);
        DIPrefsNotify();
    }
}

#pragma mark - 逐帧图目录 / 选组

- (void)selectCompactFrameGroup:(id)sender { [self selectFrameGroupForIsland:0]; }
- (void)selectExpandedFrameGroup:(id)sender { [self selectFrameGroupForIsland:1]; }

- (void)selectFrameGroupForIsland:(NSInteger)island {
    DIFrameGroupController *vc = [[DIFrameGroupController alloc] initWithIsland:island];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)openCompactFrameFolder:(id)sender { [self openFrameFolderForIsland:0]; }
- (void)openExpandedFrameFolder:(id)sender { [self openFrameFolderForIsland:1]; }

- (void)openFrameFolderForIsland:(NSInteger)island {
    NSString *name = (island == 1) ? @"展开岛" : @"紧凑岛";
    NSString *path = [NSString stringWithFormat:@"%@/frames/%@", kDIMediaDir, name];
    NSString *enc = [path stringByAddingPercentEncodingWithAllowedCharacters:
                      [NSCharacterSet URLPathAllowedCharacterSet]];
    NSURL *url = [NSURL URLWithString:[@"filza://view/" stringByAppendingString:(enc ?: path)]];
    __weak typeof(self) weakSelf = self;
    [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:^(BOOL success) {
        if (success) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"逐帧图目录"
                message:[NSString stringWithFormat:@"在下面目录里建「子文件夹」，每个子文件夹放一组 PNG 逐帧图：\n%@\n例如 %@/噜噜9/001.png、002.png……\n回到设置里用「选择逐帧组」切换。", path, path]
                preferredStyle:UIAlertControllerStyleAlert];
            [ac addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
            [weakSelf presentViewController:ac animated:YES completion:nil];
        });
    }];
}

#pragma mark - 素材预览 / 清除

// 紧凑岛 / 展开岛各自打开预览面板，面板里选中什么就设为该岛的背景。
- (void)openCompactPreview:(id)sender {
    [self openPreviewForIsland:0];
}

- (void)openExpandedPreview:(id)sender {
    [self openPreviewForIsland:1];
}

- (void)openPreviewForIsland:(NSInteger)island {
    DIMediaPreviewController *vc = [[DIMediaPreviewController alloc]
        initWithMediaDirectory:kDIMediaDir targetIsland:island];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)clearCompactMedia:(id)sender {
    [self clearMediaForIsland:0];
}

- (void)clearExpandedMedia:(id)sender {
    [self clearMediaForIsland:1];
}

- (void)clearMediaForIsland:(NSInteger)island {
    NSString *sfx = (island == 1) ? @"Expanded" : @"Compact";
    NSMutableDictionary *cfg = DIPrefsMutableConfig();
    // 必须写显式空值：仅删字段会让 SpringBoard 回退到旧全局配置/旧 plist。
    cfg[[@"Mode" stringByAppendingString:sfx]] = @"default";
    for (NSString *base in @[@"ImageB64", @"ImagePath", @"ImageName", @"ImageToken",
                              @"VideoB64", @"VideoPath", @"VideoName", @"VideoToken"]) {
        cfg[[base stringByAppendingString:sfx]] = @"";
    }
    if (DIPrefsWriteConfig(cfg)) {
        DIPrefsNotify();
        [self showTitle:@"已清除背景"
                    msg:[NSString stringWithFormat:@"%@已恢复系统默认外观，素材文件夹里的文件不会被删除。",
                         (island == 1) ? @"展开岛" : @"紧凑岛"]];
    } else {
        [self showTitle:@"写入失败" msg:@"配置无法写入剪贴板，请重试"];
    }
}

@end
