#import <Preferences/PSListController.h>
#import <Preferences/PSListItemsController.h>
#import <Preferences/PSSpecifier.h>
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <sys/types.h>
#include <sys/sysctl.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>

extern char **environ;

#define CCA_DOMAIN   @"com.local.ccaplayer.reextract"
#define CCA_FRAMES   @"/var/mobile/Library/CCAPlayer/frames"
#define CCA_BGDIR    @"/var/mobile/Library/CCAPlayer/background"

// 注销 (重启 SpringBoard)
static void CCARunRespring(void) {
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
    size_t size = 0;
    if (sysctl(mib, 4, NULL, &size, NULL, 0) != 0) return;
    struct kinfo_proc *procs = (struct kinfo_proc *)malloc(size);
    if (!procs) return;
    if (sysctl(mib, 4, procs, &size, NULL, 0) == 0) {
        int count = (int)(size / sizeof(struct kinfo_proc));
        for (int i = 0; i < count; i++) {
            if (strcmp(procs[i].kp_proc.p_comm, "SpringBoard") == 0) {
                kill(procs[i].kp_proc.p_pid, SIGKILL);
            }
        }
    }
    free(procs);
}

// 列出 frames 目录下的所有子文件夹名
static NSArray *CCAListFrameFolders(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:CCA_FRAMES withIntermediateDirectories:YES attributes:nil error:NULL];
    NSArray *names = [fm contentsOfDirectoryAtPath:CCA_FRAMES error:NULL];
    NSMutableArray *folders = [NSMutableArray array];
    for (NSString *n in names) {
        if ([n hasPrefix:@"."]) continue;
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:[CCA_FRAMES stringByAppendingPathComponent:n] isDirectory:&isDir] && isDir) {
            [folders addObject:n];
        }
    }
    [folders sortUsingSelector:@selector(compare:)];
    return folders;
}

// 递归列出 background 下所有可用素材文件 (相对路径, 最多两层)
static NSArray *CCAListBackgroundFiles(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *exts = @[@"mp4", @"mov", @"m4v", @"gif", @"png", @"jpg", @"jpeg"];
    NSMutableArray *files = [NSMutableArray array];
    NSArray *tops = [fm contentsOfDirectoryAtPath:CCA_BGDIR error:NULL];
    for (NSString *n in tops) {
        NSString *full = [CCA_BGDIR stringByAppendingPathComponent:n];
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:full isDirectory:&isDir] && isDir) {
            for (NSString *f in [fm contentsOfDirectoryAtPath:full error:NULL]) {
                if ([f hasPrefix:@"."]) continue;
                NSString *fFull = [full stringByAppendingPathComponent:f];
                BOOL isDir2 = NO;
                if ([fm fileExistsAtPath:fFull isDirectory:&isDir2] && isDir2) continue;
                if ([exts containsObject:f.pathExtension.lowercaseString]) {
                    [files addObject:[NSString stringWithFormat:@"%@/%@", n, f]];
                }
            }
        } else if ([exts containsObject:n.pathExtension.lowercaseString]) {
            [files addObject:n];
        }
    }
    [files sortUsingSelector:@selector(compare:)];
    return files;
}

// 从 bundle 取图。
// 入参可以是: "icons/size.png" / "icons/size@2x.png" / "size" / "size.png"
// 函数会自行剥离目录与 @Nx 后缀, 再按 @3x -> @2x -> 无后缀 的顺序尝试。
static UIImage *CCABundleImage(NSString *name) {
    if (!name.length) return nil;

    // --- 归一化: 拆出目录 / 主干 ---
    NSString *dir  = [name stringByDeletingLastPathComponent];   // "icons" 或 ""
    NSString *file = [name lastPathComponent];                   // "size@2x.png"
    NSString *stem = [file stringByDeletingPathExtension];       // "size@2x"
    // 去掉 @2x / @3x 这类倍率后缀
    NSRange at = [stem rangeOfString:@"@" options:NSBackwardsSearch];
    if (at.location != NSNotFound) stem = [stem substringToIndex:at.location];
    if (!stem.length) stem = file;

    NSArray *suffixes = @[@"@3x", @"@2x", @""];

    // --- 1) NSBundle API ---
    NSBundle *b = [NSBundle bundleWithIdentifier:@"com.local.ccaplayer.reextract.preferences"];
    if (!b) b = [NSBundle bundleForClass:[PSListController class]];
    if (b) {
        for (NSString *sfx in suffixes) {
            NSString *res = [stem stringByAppendingString:sfx];
            NSString *p = nil;
            if (dir.length) p = [b pathForResource:res ofType:@"png" inDirectory:dir];
            if (!p && dir.length) p = [b pathForResource:res ofType:@"png" inDirectory:[dir lastPathComponent]];
            if (!p) p = [b pathForResource:res ofType:@"png"];
            if (p) {
                UIImage *img = [UIImage imageWithContentsOfFile:p];
                if (img) return img;
            }
        }
    }

    // --- 2) 文件路径兜底 ---
    for (NSString *root in @[@"/var/jb/Library/PreferenceBundles/CCAPlayerReextractPrefs.bundle",
                             @"/Library/PreferenceBundles/CCAPlayerReextractPrefs.bundle"]) {
        for (NSString *sfx in suffixes) {
            NSString *rel = dir.length
                ? [NSString stringWithFormat:@"%@/%@%@.png", dir, stem, sfx]
                : [NSString stringWithFormat:@"%@%@.png", stem, sfx];
            NSString *p = [root stringByAppendingPathComponent:rel];
            if ([[NSFileManager defaultManager] fileExistsAtPath:p]) {
                UIImage *img = [UIImage imageWithContentsOfFile:p];
                if (img) return img;
            }
        }
    }
    return nil;
}

// ============================ 基类 ============================
// 统一提供: 注销按钮 / 图标渲染 / 副标题 / 偏好读写

@interface CCABaseListController : PSListController
- (void)respring;
- (void)openFramesFolder;
- (void)openBackgroundFolder;
@end

@implementation CCABaseListController

- (void)viewDidLoad {
    [super viewDidLoad];
    UIBarButtonItem *btn = [[UIBarButtonItem alloc] initWithTitle:@"注销"
                                                            style:UIBarButtonItemStylePlain
                                                           target:self
                                                           action:@selector(respring)];
    self.navigationItem.rightBarButtonItem = btn;
}

- (void)respring {
    CFPreferencesAppSynchronize((CFStringRef)CCA_DOMAIN);
    CCARunRespring();
}

- (void)openFramesFolder {
    NSString *dir = @"/var/mobile/Library/CCAPlayer";
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
    [fm createDirectoryAtPath:CCA_FRAMES withIntermediateDirectories:YES attributes:nil error:NULL];

    NSArray *cands = @[
        [NSString stringWithFormat:@"filza://view%@", CCA_FRAMES],
        [NSString stringWithFormat:@"filza://%@", CCA_FRAMES],
        [NSString stringWithFormat:@"filza://select%@", CCA_FRAMES],
        [NSString stringWithFormat:@"shareddocuments://%@", CCA_FRAMES],
    ];
    UIApplication *app = [UIApplication sharedApplication];
    for (NSString *s in cands) {
        NSURL *u = [NSURL URLWithString:s];
        if (u && [app canOpenURL:u]) {
            [app openURL:u options:@{} completionHandler:nil];
            return;
        }
    }
    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:@"素材目录"
                         message:[NSString stringWithFormat:@"请把素材放入：\n%@", CCA_FRAMES]
                  preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)openBackgroundFolder {
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:CCA_BGDIR withIntermediateDirectories:YES attributes:nil error:NULL];
    for (NSString *sub in @[@"视频", @"图片", @"gif"]) {
        [fm createDirectoryAtPath:[CCA_BGDIR stringByAppendingPathComponent:sub]
      withIntermediateDirectories:YES attributes:nil error:NULL];
    }
    NSArray *cands = @[
        [NSString stringWithFormat:@"filza://view%@", CCA_BGDIR],
        [NSString stringWithFormat:@"filza://%@", CCA_BGDIR],
        [NSString stringWithFormat:@"filza://select%@", CCA_BGDIR],
        [NSString stringWithFormat:@"shareddocuments://%@", CCA_BGDIR],
    ];
    UIApplication *app = [UIApplication sharedApplication];
    for (NSString *s in cands) {
        NSURL *u = [NSURL URLWithString:s];
        if (u && [app canOpenURL:u]) {
            [app openURL:u options:@{} completionHandler:nil];
            return;
        }
    }
    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:@"背景素材目录"
                         message:[NSString stringWithFormat:@"请把素材放入：\n%@", CCA_BGDIR]
                  preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

// ---- 偏好读取 ----
- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (!key) return nil;
    id v = CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                       (__bridge CFStringRef)CCA_DOMAIN));
    return v ?: [specifier propertyForKey:@"default"];
}

// ---- 偏好写入 (不调 super: PSListController 无此方法) ----
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (!key) return;
    CFPreferencesSetAppValue((__bridge CFStringRef)key,
                             (__bridge CFPropertyListRef)value,
                             (__bridge CFStringRef)CCA_DOMAIN);
    CFPreferencesAppSynchronize((__bridge CFStringRef)CCA_DOMAIN);
}

// ---- 图标 + 副标题 ----
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *cell = [super tableView:tv cellForRowAtIndexPath:ip];

    PSSpecifier *sp = nil;
    @try {
        if ([self respondsToSelector:@selector(specifierAtIndexPath:)]) {
            sp = [self specifierAtIndexPath:ip];
        } else {
            NSUInteger idx = ip.row;
            for (NSUInteger s = 0; s < ip.section; s++) idx += [tv numberOfRowsInSection:s];
            sp = [self specifierAtIndex:(NSInteger)idx];
        }
    } @catch (__unused NSException *e) { sp = nil; }
    if (!sp) return cell;

    // 滑条行不渲染图标 (避免与滑条圆点重叠)
    NSString *cellKind = [sp propertyForKey:@"cell"];
    if ([cellKind isEqualToString:@"PSSliderCell"]) return cell;

    // 图标: 优先读 plist 的 icon 键(如 icons/size.png), 兼容旧的 iconBase
    NSString *iconName = [sp propertyForKey:@"icon"];
    if (!iconName.length) iconName = [sp propertyForKey:@"iconBase"];
    if (iconName.length) {
        UIImage *img = CCABundleImage(iconName);
        if (img) {
            // 统一渲染成 29x29 圆角小图标, 与系统设置风格一致
            CGFloat side = 29.0;
            UIGraphicsBeginImageContextWithOptions(CGSizeMake(side, side), NO, 0);
            [img drawInRect:CGRectMake(0, 0, side, side)];
            UIImage *scaled = UIGraphicsGetImageFromCurrentImageContext();
            UIGraphicsEndImageContext();
            cell.imageView.image = scaled ?: img;
            cell.imageView.contentMode = UIViewContentModeScaleAspectFit;
            cell.imageView.layer.cornerRadius = 6.0;
            cell.imageView.layer.masksToBounds = YES;
        }
    }

    // 1) 统一字号: 无论有没有副标题, 主标题一律 12pt
    NSString *mainText = cell.textLabel.text ?: [sp propertyForKey:@"label"] ?: @"";
    NSString *sub = [sp propertyForKey:@"subtitle"];
    if (sub.length && mainText.length) {
        NSString *full = [NSString stringWithFormat:@"%@\n%@", mainText, sub];
        NSMutableAttributedString *as = [[NSMutableAttributedString alloc] initWithString:full];
        NSRange r1 = NSMakeRange(0, mainText.length);
        NSRange r2 = NSMakeRange(r1.length + 1, sub.length);
        [as addAttribute:NSFontAttributeName value:[UIFont preferredFontForTextStyle:UIFontTextStyleBody] range:r1];
        [as addAttribute:NSForegroundColorAttributeName value:[UIColor labelColor] range:r1];
        [as addAttribute:NSFontAttributeName value:[UIFont preferredFontForTextStyle:UIFontTextStyleCaption1] range:r2];
        [as addAttribute:NSForegroundColorAttributeName value:[UIColor secondaryLabelColor] range:r2];
        cell.textLabel.attributedText = as;
        cell.textLabel.numberOfLines = 2;
    } else if (mainText.length) {
        // 无副标题也要显式设字号, 否则保持系统默认 17pt
        cell.textLabel.text = nil;
        cell.textLabel.text = mainText;
        cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    }

    return cell;
}

// 兜底: 分组标题用 12pt, footer 说明文字用 10pt
- (void)tableView:(UITableView *)tv willDisplayCell:(UITableViewCell *)cell
forRowAtIndexPath:(NSIndexPath *)ip {
    if (cell.textLabel && !cell.textLabel.attributedText) {
        cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    }
    if (cell.detailTextLabel) {
        cell.detailTextLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
    }
    // footer 说明文字: PSGroupCell 内部用 _footerTextView / footerTextView 承载
    for (NSString *sel in @[@"_footerTextView", @"footerTextView"]) {
        SEL s = NSSelectorFromString(sel);
        if ([cell respondsToSelector:s]) {
            @try {
                UITextView *ftv = [cell performSelector:s];
                if ([ftv isKindOfClass:[UITextView class]]) {
                    ftv.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
                    ftv.textColor = [UIColor secondaryLabelColor];
                }
            } @catch (__unused NSException *e) {}
        }
    }
}

@end

// ============================ 主面板 ============================

@interface CCAPlayerReextractRootListController : CCABaseListController
@end

@implementation CCAPlayerReextractRootListController

// 主面板不显示标题 (与便携访问面板保持一致)
- (NSString *)title { return nil; }

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
        // 绑定按钮 action
        for (PSSpecifier *sp in _specifiers) {
            NSString *action = [sp propertyForKey:@"action"];
            if ([action isEqualToString:@"openFramesFolder"]) {
                [sp setTarget:self];
                @try { if ([sp respondsToSelector:@selector(setButtonAction:)]) [sp setButtonAction:@selector(openFramesFolder)]; } @catch (__unused NSException *e) {}
            } else if ([action isEqualToString:@"openBackgroundFolder"]) {
                [sp setTarget:self];
                @try { if ([sp respondsToSelector:@selector(setButtonAction:)]) [sp setButtonAction:@selector(openBackgroundFolder)]; } @catch (__unused NSException *e) {}
            } else if ([action isEqualToString:@"respring"]) {
                [sp setTarget:self];
                @try { if ([sp respondsToSelector:@selector(setButtonAction:)]) [sp setButtonAction:@selector(respring)]; } @catch (__unused NSException *e) {}
            }
        }
    }
    return _specifiers;
}

@end

// ============================ 通用子页基类 ============================

@interface CCASubController : CCABaseListController
- (NSString *)plistName;   // 子类覆写
- (NSString *)pageTitle;   // 子类覆写
@end

@implementation CCASubController

- (NSString *)plistName { return @""; }
- (NSString *)pageTitle { return @""; }

- (NSString *)title { return [self pageTitle]; }

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:[self plistName] target:self];

        // 绑定按钮
        for (PSSpecifier *sp in _specifiers) {
            NSString *action = [sp propertyForKey:@"action"];
            SEL sel = NULL;
            if ([action isEqualToString:@"openFramesFolder"])        sel = @selector(openFramesFolder);
            else if ([action isEqualToString:@"openBackgroundFolder"]) sel = @selector(openBackgroundFolder);
            else if ([action isEqualToString:@"respring"])             sel = @selector(respring);
            if (sel) {
                [sp setTarget:self];
                @try { if ([sp respondsToSelector:@selector(setButtonAction:)]) [sp setButtonAction:sel]; } @catch (__unused NSException *e) {}
            }
        }

        // 动态填充下拉: 素材 / 背景
        [self refreshDynamicLists];
    }
    return _specifiers;
}

- (void)refreshDynamicLists {
    NSArray *folders = CCAListFrameFolders();
    NSArray *bgfiles = CCAListBackgroundFiles();

    for (PSSpecifier *sp in _specifiers) {
        NSString *key = [sp propertyForKey:@"key"];
        if ([key isEqualToString:@"ArtworkFolder"]) {
            if ([sp respondsToSelector:@selector(setValues:titles:)]) {
                [sp performSelector:@selector(setValues:titles:) withObject:folders withObject:folders];
            }
        } else if ([key isEqualToString:@"BackgroundChoice"]) {
            NSMutableArray *vals = [NSMutableArray arrayWithObject:@""];
            NSMutableArray *tits = [NSMutableArray arrayWithObject:@"自动（第一个可用素材）"];
            [vals addObjectsFromArray:bgfiles];
            [tits addObjectsFromArray:bgfiles];
            if ([sp respondsToSelector:@selector(setValues:titles:)]) {
                [sp performSelector:@selector(setValues:titles:) withObject:vals withObject:tits];
            }
        }
    }
}

@end

// ---- 5 个具体子页 ----

@interface CCASizeListController : CCASubController
@end
@implementation CCASizeListController
- (NSString *)plistName { return @"CCASize"; }
- (NSString *)pageTitle { return @"播放器尺寸"; }
@end

@interface CCAArtworkListController : CCASubController
@end
@implementation CCAArtworkListController
- (NSString *)plistName { return @"CCAArtwork"; }
- (NSString *)pageTitle { return @"专辑封面"; }
@end

@interface CCATextListController : CCASubController
@end
@implementation CCATextListController
- (NSString *)plistName { return @"CCAText"; }
- (NSString *)pageTitle { return @"文字"; }
@end

@interface CCAProgressListController : CCASubController
@end
@implementation CCAProgressListController
- (NSString *)plistName { return @"CCAProgress"; }
- (NSString *)pageTitle { return @"进度条"; }
@end

@interface CCATransportListController : CCASubController
@end
@implementation CCATransportListController
- (NSString *)plistName { return @"CCATransport"; }
- (NSString *)pageTitle { return @"控制按钮"; }
@end

@interface CCABackgroundListController : CCASubController
@end
@implementation CCABackgroundListController
- (NSString *)plistName { return @"CCABackground"; }
- (NSString *)pageTitle { return @"背景"; }
@end

// ============================ 通用下拉选择器 (自建 specifiers) ============================
//
// ★★ 为什么不用系统的 PSListItemsController (v3.92 修复) ★★
//
// 用户实测: 凡是 specifier 的 detail = PSListItemsController 的行,
// 点开必定闪退 (EXC_CRASH / SIGABRT):
//     -[PSListItemsController prepareSpecifiersMetadata]
//   → -[PSListController prepareSpecifiersMetadata]
//   → _CF_forwarding_prep_0
//   → +[NSObject(NSObject) _copyDescription]
//   → objc_exception_throw → abort()
//
// 这是 unrecognized selector —— 系统原版 PSListItemsController 在
// iOS 16.2 上读 specifier 的 values / titleDictionary 时踩到了
// 未实现的方法。同页里 detail = 自定义子类的行则完全正常,
// 所以这里改为自己接管 specifiers 构建, 彻底绕开系统实现。
//
// 数据来源: 父 specifier 的 "validValues" / "titles" 两个字符串属性
// (这两个在 loadSpecifiersFromPlistName: 阶段一定会被保留在 properties 里)。
// ============================ 通用下拉选择器 ============================

@interface CCASimpleListController : PSListController
@end

@implementation CCASimpleListController

- (NSString *)title {
    NSString *t = [self.specifier propertyForKey:@"label"];
    return t.length ? t : @"选择";
}

- (NSArray *)specifiers {
    if (!_specifiers) {
        NSMutableArray *arr = [NSMutableArray array];

        PSSpecifier *parent = self.specifier;
        NSArray *vals   = [parent propertyForKey:@"validValues"] ?: [parent propertyForKey:@"values"];
        NSArray *tits   = [parent propertyForKey:@"titles"]      ?: [parent propertyForKey:@"validTitles"];
        NSString *key   = [parent propertyForKey:@"key"];
        id curValue     = key ? [self ccaReadValueForKey:key] : nil;

        if (![vals isKindOfClass:[NSArray class]]) vals = @[];
        if (![tits isKindOfClass:[NSArray class]]) tits = @[];

        [arr addObject:[PSSpecifier groupSpecifierWithName:nil]];

        for (NSUInteger i = 0; i < vals.count; i++) {
            NSString *val = [vals[i] description];
            NSString *tit = (i < tits.count) ? [tits[i] description] : val;

            PSSpecifier *sp = [PSSpecifier preferenceSpecifierNamed:tit
                                                             target:self
                                                                set:NULL
                                                                get:NULL
                                                             detail:nil
                                                               cell:PSListItemCell
                                                               edit:nil];
            [sp setProperty:val forKey:@"value"];
            [sp setProperty:@(YES) forKey:@"enabled"];

            // 当前选中项打勾
            if (curValue && [[curValue description] isEqualToString:val]) {
                [sp setProperty:@(YES) forKey:@"checked"];
            }
            [arr addObject:sp];
        }

        _specifiers = arr;
    }
    return _specifiers;
}

// 读当前值 (直接走偏好域, 不依赖 performGetter)
- (id)ccaReadValueForKey:(NSString *)key {
    id v = CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                       (__bridge CFStringRef)CCA_DOMAIN));
    if (v) return v;
    return [self.specifier propertyForKey:@"default"];
}

// 点选一项 -> 写偏好 -> 返回上一页
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    PSSpecifier *sp = nil;
    @try {
        sp = [self specifierAtIndexPath:ip];
    } @catch (__unused NSException *e) { sp = nil; }

    if (sp) {
        NSString *val = [sp propertyForKey:@"value"];
        PSSpecifier *parent = self.specifier;
        NSString *key = [parent propertyForKey:@"key"];

        if (val && key) {
            CFPreferencesSetAppValue((__bridge CFStringRef)key,
                                     (__bridge CFPropertyListRef)val,
                                     (__bridge CFStringRef)CCA_DOMAIN);
            CFPreferencesAppSynchronize((__bridge CFStringRef)CCA_DOMAIN);

            // 同步: 通知父控制器刷新那一行的显示值
            id target = [parent propertyForKey:@"target"] ?: parent.target;
            SEL setter = NULL;
            @try { setter = NSSelectorFromString([parent propertyForKey:@"set"]); } @catch (__unused NSException *e) {}
            #pragma clang diagnostic push
            #pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            if (target && setter && [target respondsToSelector:setter]) {
                @try { [target performSelector:setter withObject:val withObject:parent]; } @catch (__unused NSException *e) {}
            }
            #pragma clang diagnostic pop

            // 返回上一页
            @try {
                if (self.navigationController && self.navigationController.viewControllers.count > 1) {
                    [self.navigationController popViewControllerAnimated:YES];
                    return;
                }
            } @catch (__unused NSException *e) {}
        }
    }

    [tv deselectRowAtIndexPath:ip animated:YES];
}

@end

// ============================ 素材选择器 (带搜索) ============================

@interface CCAAFolderPickerController : PSListItemsController <UISearchBarDelegate>
@property(nonatomic, strong) NSArray *allItems;
@end
@implementation CCAAFolderPickerController
- (void)viewDidLoad {
    [super viewDidLoad];
    UISearchBar *bar = [[UISearchBar alloc] initWithFrame:CGRectMake(0, 0, 0, 44)];
    bar.delegate = self;
    bar.placeholder = @"搜索素材";
    self.table.tableHeaderView = bar;
}
- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    if (!self.allItems) self.allItems = [self.specifiers copy];
    NSString *needle = [searchText.lowercaseString stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSMutableArray *filtered = [NSMutableArray array];
    for (id sp in self.allItems) {
        NSString *name = [sp respondsToSelector:@selector(name)] ? [sp name] : [sp propertyForKey:@"name"];
        if (!needle.length || [name.lowercaseString containsString:needle]) {
            [filtered addObject:sp];
        }
    }
    _specifiers = filtered;
    [self.table reloadData];
}
@end
