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
#include <math.h>

#pragma mark - 图一样式的滑块：标题 + 数值 + ± 步进 + 蓝色滑条

// 标准 PSSliderCell 只有一条滑条；这里按参考图重画：
// 第一行「标题 … −  数值  +」，第二行细蓝色滑条（系统白色圆滑块）。
// 值读写走 DIPrefsReadConfig / setPreferenceValue:specifier:，与原来的
// 配置通道完全一致，所以子页面里也能即时同步到 SpringBoard。
@interface DIStepperSliderCell : UITableViewCell
@property (nonatomic, strong) PSSpecifier *diSpec;
@property (nonatomic, weak) id diTarget;
@property (nonatomic, strong) UILabel *diTitle;
@property (nonatomic, strong) UILabel *diValue;
@property (nonatomic, strong) UIButton *diMinus;
@property (nonatomic, strong) UIButton *diPlus;
@property (nonatomic, strong) UISlider *diSlider;
@property (nonatomic) CGFloat diMin, diMax, diStep, diCurrent;
- (void)di_applySpec:(PSSpecifier *)spec target:(id)target;
@end

@implementation DIStepperSliderCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)rid {
    self = [super initWithStyle:style reuseIdentifier:rid];
    if (self) {
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        self.backgroundColor = [UIColor clearColor];
        self.contentView.backgroundColor = [UIColor clearColor];

        _diTitle = [UILabel new];
        _diTitle.font = [UIFont boldSystemFontOfSize:17];
        _diTitle.textColor = [UIColor colorWithRed:0.44 green:0.44 blue:0.47 alpha:1.0];
        _diTitle.adjustsFontSizeToFitWidth = YES;
        [self.contentView addSubview:_diTitle];

        _diValue = [UILabel new];
        _diValue.font = [UIFont systemFontOfSize:17 weight:UIFontWeightMedium];
        _diValue.textColor = [UIColor labelColor];
        _diValue.textAlignment = NSTextAlignmentCenter;
        [self.contentView addSubview:_diValue];

        UIColor *btnColor = [UIColor colorWithRed:0.62 green:0.62 blue:0.65 alpha:1.0];
        _diMinus = [UIButton buttonWithType:UIButtonTypeSystem];
        [_diMinus setTitle:@"−" forState:UIControlStateNormal];
        _diMinus.titleLabel.font = [UIFont systemFontOfSize:26 weight:UIFontWeightThin];
        [_diMinus setTitleColor:btnColor forState:UIControlStateNormal];
        [_diMinus addTarget:self action:@selector(di_stepDown) forControlEvents:UIControlEventTouchUpInside];
        [self.contentView addSubview:_diMinus];

        _diPlus = [UIButton buttonWithType:UIButtonTypeSystem];
        [_diPlus setTitle:@"+" forState:UIControlStateNormal];
        _diPlus.titleLabel.font = [UIFont systemFontOfSize:26 weight:UIFontWeightThin];
        [_diPlus setTitleColor:btnColor forState:UIControlStateNormal];
        [_diPlus addTarget:self action:@selector(di_stepUp) forControlEvents:UIControlEventTouchUpInside];
        [self.contentView addSubview:_diPlus];

        _diSlider = [UISlider new];
        _diSlider.minimumTrackTintColor = [UIColor systemBlueColor];
        _diSlider.maximumTrackTintColor = [UIColor colorWithRed:0.88 green:0.88 blue:0.90 alpha:1.0];
        _diSlider.continuous = YES;
        [_diSlider addTarget:self action:@selector(di_sliderChanged:) forControlEvents:UIControlEventValueChanged];
        [_diSlider addTarget:self action:@selector(di_sliderEnded:)
            forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside |
                             UIControlEventTouchCancel];
        [self.contentView addSubview:_diSlider];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.contentView.bounds.size.width;
    CGFloat pad = 20.0f;
    _diTitle.frame = CGRectMake(pad, 8.0f, MAX(60.0f, w * 0.42f), 28.0f);
    CGFloat bw = 36.0f, vw = 66.0f;
    CGFloat right = w - pad;
    _diPlus.frame  = CGRectMake(right - bw, 6.0f, bw, 30.0f);
    _diValue.frame = CGRectMake(right - bw - vw, 6.0f, vw, 30.0f);
    _diMinus.frame = CGRectMake(right - bw - vw - bw, 6.0f, bw, 30.0f);
    _diSlider.frame = CGRectMake(pad, 44.0f, MAX(40.0f, w - pad * 2), 28.0f);
}
- (void)di_applySpec:(PSSpecifier *)spec target:(id)target {
    self.diSpec = spec;
    self.diTarget = target;
    self.diTitle.text = [spec propertyForKey:@"label"] ?: @"";
    self.diMin = [[spec propertyForKey:@"min"] floatValue];
    self.diMax = [[spec propertyForKey:@"max"] floatValue];
    if (self.diMax <= self.diMin) self.diMax = self.diMin + 1.0f;
    id st = [spec propertyForKey:@"diStep"];
    self.diStep = st ? [st floatValue] : (self.diMax - self.diMin) / 100.0f;
    if (self.diStep <= 0) self.diStep = (self.diMax - self.diMin) / 100.0f;
    [self di_refresh];
}
- (void)di_refresh {
    NSString *key = [self.diSpec propertyForKey:@"key"];
    id v = key ? DIPrefsReadConfig()[key] : nil;
    if (!v) v = [self.diSpec propertyForKey:@"default"];
    CGFloat c = [v respondsToSelector:@selector(floatValue)] ? [v floatValue] : self.diMin;
    if (!isfinite(c)) c = self.diMin;
    self.diCurrent = MIN(MAX(c, self.diMin), self.diMax);
    [self di_render];
}
- (void)di_render {
    self.diValue.text = [NSString stringWithFormat:@"%.2f", self.diCurrent];
    CGFloat frac = (self.diCurrent - self.diMin) / (self.diMax - self.diMin);
    self.diSlider.value = MIN(1.0f, MAX(0.0f, frac));
}
- (void)di_setCurrent:(CGFloat)v {
    self.diCurrent = MIN(MAX(v, self.diMin), self.diMax);
    [self di_render];
}
- (void)di_stepUp   { [self di_setCurrent:self.diCurrent + self.diStep]; [self di_commit]; }
- (void)di_stepDown { [self di_setCurrent:self.diCurrent - self.diStep]; [self di_commit]; }
- (void)di_sliderChanged:(UISlider *)s {
    [self di_setCurrent:self.diMin + (self.diMax - self.diMin) * s.value];
    // 拖动时节流提交：100ms 内只写最后一次，避免刷爆剪贴板与 Darwin 通知。
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(di_commit) object:nil];
    [self performSelector:@selector(di_commit) withObject:nil afterDelay:0.1];
}
- (void)di_sliderEnded:(UISlider *)s {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(di_commit) object:nil];
    [self di_commit];
}
- (void)di_commit {
    NSNumber *v = @(self.diCurrent);
    id t = self.diTarget;
    if ([t respondsToSelector:@selector(setPreferenceValue:specifier:)]) {
        [t setPreferenceValue:v specifier:self.diSpec];
    } else {
        NSString *key = [self.diSpec propertyForKey:@"key"];
        if (!key) return;
        NSMutableDictionary *cfg = DIPrefsMutableConfig();
        cfg[key] = v;
        DIPrefsWriteConfig(cfg);
        DIPrefsNotify();
    }
}
@end

#pragma mark - 图二底部蓝色文字行

@interface DIPlainLinkCell : UITableViewCell
@property (nonatomic, strong) UILabel *diLabel;
@end
@implementation DIPlainLinkCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)rid {
    self = [super initWithStyle:style reuseIdentifier:rid];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.contentView.backgroundColor = [UIColor clearColor];
        self.selectionStyle = UITableViewCellSelectionStyleDefault;
        _diLabel = [UILabel new];
        _diLabel.font = [UIFont boldSystemFontOfSize:16];
        _diLabel.textColor = [UIColor systemBlueColor];
        _diLabel.textAlignment = NSTextAlignmentLeft;
        [self.contentView addSubview:_diLabel];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    _diLabel.frame = CGRectMake(20.0f, 0, MAX(40.0f, self.contentView.bounds.size.width - 40.0f),
                                self.contentView.bounds.size.height);
}
@end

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
@property (nonatomic, copy) NSString *configKey;  // FrameGroupCompact / FrameGroupRight
@property (nonatomic) BOOL allowFollow;           // 右侧组可「跟随左侧」
@property (nonatomic, strong) NSArray<NSString *> *groups;
@property (nonatomic, copy) NSString *selected;   // nil = 跟随左侧 / 未选
- (instancetype)initWithIsland:(NSInteger)island configKey:(NSString *)key;
@end

@implementation DIFrameGroupController
- (instancetype)initWithIsland:(NSInteger)island configKey:(NSString *)key {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _island = island;
        _islandName = (island == 1) ? @"展开岛" : @"紧凑岛";
        _configKey = key.length ? key : @"FrameGroupCompact";
        _allowFollow = [_configKey isEqualToString:@"FrameGroupRight"];
        _rootDir = [NSString stringWithFormat:@"%@/frames/%@", kDIMediaDir, _islandName];
        self.title = _allowFollow ? @"右侧音频 · 逐帧组" :
            [NSString stringWithFormat:@"%@ · 逐帧组", _islandName];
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
    id v = DIPrefsReadConfig()[self.configKey];
    NSString *sel = [v isKindOfClass:[NSString class]] ? v : nil;
    // 左侧页缺省用第一组；右侧页缺省（空串）表示跟随左侧。
    self.selected = (sel.length && [groups containsObject:sel]) ? sel
                    : (self.allowFollow ? nil : groups.firstObject);
    [self.tableView reloadData];
}
- (void)done:(id)sender { [self dismissViewControllerAnimated:YES completion:nil]; }
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 1; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)sec {
    return (NSInteger)self.groups.count + (self.allowFollow ? 1 : 0);
}
- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)sec {
    return self.allowFollow ? @"右侧音频可单独选一组；选「跟随左侧」则左右同组"
                            : @"每个子文件夹是一组逐帧图，选中后立刻生效";
}
- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)sec {
    return [NSString stringWithFormat:@"目录：%@\n把 PNG/JPG 按文件名顺序放进子文件夹即可新增一组。", self.rootDir];
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:@"g"];
    if (!c) c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"g"];
    NSInteger row = ip.row;
    if (self.allowFollow) {
        if (row == 0) {
            c.textLabel.text = @"跟随左侧（与封面同组）";
            c.detailTextLabel.text = @"左右显示同一组逐帧图";
            c.accessoryType = self.selected.length ? UITableViewCellAccessoryNone : UITableViewCellAccessoryCheckmark;
            return c;
        }
        row -= 1;
    }
    NSString *n = self.groups[(NSUInteger)row];
    c.textLabel.text = n;
    NSString *p = [self.rootDir stringByAppendingPathComponent:n];
    NSArray *fs = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:p error:nil] ?: @[];
    c.detailTextLabel.text = [NSString stringWithFormat:@"%lu 个文件", (unsigned long)fs.count];
    c.accessoryType = [n isEqualToString:self.selected] ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return c;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    NSInteger row = ip.row;
    if (self.allowFollow && row == 0) {
        NSMutableDictionary *cfg = DIPrefsMutableConfig();
        cfg[self.configKey] = @"";   // 空串 = 跟随左侧
        if (DIPrefsWriteConfig(cfg)) DIPrefsNotify();
        self.selected = nil;
        [tv reloadData];
        return;
    }
    if (self.allowFollow) row -= 1;
    if (row < 0 || row >= (NSInteger)self.groups.count) return;
    NSString *n = self.groups[(NSUInteger)row];
    NSMutableDictionary *cfg = DIPrefsMutableConfig();
    cfg[self.configKey] = n;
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
    PSSpecifier *spec = [self specifierAtIndexPath:indexPath];

    // 图一滑块：完全自绘，不经过 PSSliderCell（父类只会铺一条普通滑条）。
    if ([spec propertyForKey:@"diStepperSlider"]) {
        static NSString *rid = @"DIStepperSliderCell";
        DIStepperSliderCell *cell = [tableView dequeueReusableCellWithIdentifier:rid];
        if (!cell) cell = [[DIStepperSliderCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:rid];
        [cell di_applySpec:spec target:self];
        return cell;
    }

    // 底部蓝色文字按钮：自绘，避免 PSButtonCell 的居中布局覆盖样式。
    if ([spec propertyForKey:@"diPlainLink"]) {
        static NSString *rid = @"DIPlainLinkCell";
        DIPlainLinkCell *c = [tableView dequeueReusableCellWithIdentifier:rid];
        if (!c) c = [[DIPlainLinkCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:rid];
        c.diLabel.text = [spec propertyForKey:@"label"] ?: @"";
        return c;
    }

    UITableViewCell *cell = [super tableView:tableView cellForRowAtIndexPath:indexPath];

    // 分类入口：黑色粗体 + 右侧灰色箭头（图二卡片行）。
    if ([spec propertyForKey:@"diCategory"]) {
        cell.textLabel.font = [UIFont boldSystemFontOfSize:16];
        cell.textLabel.textColor = [UIColor labelColor];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }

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

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    PSSpecifier *spec = [self specifierAtIndexPath:indexPath];
    if ([spec propertyForKey:@"diStepperSlider"]) return 78.0f;
    if ([spec propertyForKey:@"diCategory"] || [spec propertyForKey:@"diPlainLink"]) return 48.0f;
    return 44.0f;   // 标准设置行高，不调用 super 以免父类未实现该代理方法
}

// 图二顶部：图标 + 标题 + 副标题 + 落款，位于卡片之外。
- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section {
    if (section != 0 || [self isKindOfClass:NSClassFromString(@"DISubListController")]) {
        // 父类未必实现该 optional 代理方法，直接 super 调用会崩；先探测。
        Class superCls = class_getSuperclass([DIPrefsRootListController class]);
        if ([superCls instancesRespondToSelector:@selector(tableView:viewForHeaderInSection:)])
            return [super tableView:tableView viewForHeaderInSection:section];
        return nil;
    }
    CGFloat w = tableView.bounds.size.width;
    UIView *v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, 142.0f)];
    v.backgroundColor = [UIColor clearColor];

    UIImageView *iv = [[UIImageView alloc] initWithImage:DIRowIcon(@"DIIcon.png")];
    iv.frame = CGRectMake((w - 58.0f) / 2.0f, 12.0f, 58.0f, 58.0f);
    iv.contentMode = UIViewContentModeScaleAspectFit;
    iv.layer.cornerRadius = 14.0f;
    iv.layer.masksToBounds = YES;
    [v addSubview:iv];

    UIColor *purple = [UIColor colorWithRed:0.48 green:0.44 blue:0.76 alpha:1.0];
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(0, 76.0f, w, 24.0f)];
    title.text = @"怂皮花蛋的灵动岛";
    title.font = [UIFont systemFontOfSize:20 weight:UIFontWeightMedium];
    title.textColor = purple;
    title.textAlignment = NSTextAlignmentCenter;
    [v addSubview:title];

    UILabel *sub = [[UILabel alloc] initWithFrame:CGRectMake(0, 102.0f, w, 18.0f)];
    sub.text = @"每个位置都有自己的节奏与画面";
    sub.font = [UIFont systemFontOfSize:12];
    sub.textColor = [purple colorWithAlphaComponent:0.75];
    sub.textAlignment = NSTextAlignmentCenter;
    [v addSubview:sub];

    UILabel *by = [[UILabel alloc] initWithFrame:CGRectMake(0, 120.0f, w, 16.0f)];
    by.text = @"怂皮花蛋出品";
    by.font = [UIFont systemFontOfSize:11];
    by.textColor = [purple colorWithAlphaComponent:0.6];
    by.textAlignment = NSTextAlignmentCenter;
    [v addSubview:by];
    return v;
}

- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section {
    if (section == 0 && ![self isKindOfClass:NSClassFromString(@"DISubListController")]) return 142.0f;
    return UITableViewAutomaticDimension;
}

- (void)showTitle:(NSString *)title msg:(NSString *)msg {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title
        message:msg preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

#pragma mark - 图二底部蓝色文字入口

- (void)showMaterialInfo:(id)sender {
    [self showTitle:@"素材模式与目录" msg:DIPrefsStatusText()];
}

- (void)openMediaFolder:(id)sender {
    NSURL *url = DIPrefsFilzaFolderURL();
    __weak typeof(self) weakSelf = self;
    [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:^(BOOL success) {
        if (success) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf showTitle:@"素材主目录"
                          msg:[NSString stringWithFormat:@"把图片 / 视频放这里，再回到设置里「预览并选择背景」：\n%@", kDIMediaDir]];
        });
    }];
}

- (void)refreshSystemUI:(id)sender {
    DIPrefsNotify();
    [self showTitle:@"已刷新" msg:@"已通知 SpringBoard 重新读取配置并刷新灵动岛，无需注销。"];
}

#pragma mark - 开关 / 滑块

// 需要跨进程同步到 SpringBoard 的配置键（写入与回显共用同一份白名单）。
static BOOL DIConfigKey(NSString *key) {
    static NSSet *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [NSSet setWithArray:@[@"Enabled", @"DimAlpha", @"HideCurtain",
            @"FrameEnabledCompact", @"FrameRightEnabled",
            @"FrameGroupCompact", @"FrameGroupRight",
            @"FrameFPSCompact", @"FrameSpeedCompact",
            @"FrameCompactScale", @"FrameCompactOffsetX", @"FrameCompactOffsetY",
            @"FrameRightScale", @"FrameRightOffsetX", @"FrameRightOffsetY"]];
    });
    return key ? [s containsObject:key] : NO;
}

// 0.0.43：修复「开关返回后会关闭」。
// 实测 iOS 16 的 Preferences 进程里 CFPreferencesCopyAppValue 对本插件所有 key
// 都返回 NULL（plist 没配 defaults 域，super 写的 kCFPreferencesCurrentApplication
// = com.apple.Preferences 并未落盘）。于是 PSSwitchCell 进子页再返回 / 退出设置
// 再进来时只能读 plist 的 default，表现为开关自己变回关闭，而共享配置里功能还开着。
// 这里让白名单键的回显统一走 DIPrefsReadConfig（与 SpringBoard 实际生效值同源），
// 滑块自定义 cell 早已这么读，开关与滑块从此一致。
- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (DIConfigKey(key)) {
        id v = DIPrefsReadConfig()[key];
        if (v) return v;
        return [specifier propertyForKey:@"default"];
    }
    return [super readPreferenceValue:specifier];
}

// PSSwitchCell、PSSliderCell 的变化：CFPreferences 由 super 写（仅用于面板动画），
// 真实配置同步写剪贴板并通知 SpringBoard。
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    [super setPreferenceValue:value specifier:specifier];
    NSString *key = [specifier propertyForKey:@"key"];
    if (DIConfigKey(key)) {
        NSMutableDictionary *cfg = DIPrefsMutableConfig();
        cfg[key] = value;
        DIPrefsWriteConfig(cfg);
        DIPrefsNotify();
    }
}

#pragma mark - 逐帧图目录 / 选组

- (void)selectCompactFrameGroup:(id)sender { [self selectFrameGroupForIsland:0 configKey:@"FrameGroupCompact"]; }
- (void)selectRightFrameGroup:(id)sender { [self selectFrameGroupForIsland:0 configKey:@"FrameGroupRight"]; }

- (void)selectFrameGroupForIsland:(NSInteger)island configKey:(NSString *)key {
    DIFrameGroupController *vc = [[DIFrameGroupController alloc] initWithIsland:island configKey:key];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)openCompactFrameFolder:(id)sender { [self openFrameFolderForIsland:0]; }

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

#pragma mark - 分类子页面：由主页 PSLinkCell 的 diFile 指定 plist

@interface DISubListController : DIPrefsRootListController
@end

@implementation DISubListController
- (NSArray *)specifiers {
    if (!_specifiers) {
        NSString *file = [self.specifier propertyForKey:@"diFile"] ?: @"Root";
        _specifiers = [self loadSpecifiersFromPlistName:file target:self];
    }
    return _specifiers;
}
@end
