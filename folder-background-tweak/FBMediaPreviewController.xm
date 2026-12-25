//
//  FBMediaPreviewController.xm - 文件夹素材预览面板
//  作者: 怂皮花蛋
//
//  扫描 /var/mobile/Library/FolderBackground/ 里的图片和视频，
//  以缩略图网格展示。点选某一项后：
//    1. 写入配置（Mode + 文件路径 + 名称 + 新 Token）
//    2. 发 Darwin 通知，让 SpringBoard 里的 tweak 立即刷新
//  素材完全由用户自己放进文件夹，插件只读取，不复制、不改名、不删除。
//

#import "FBMediaPreviewController.h"
#import "FBPrefs.h"
#import <AVFoundation/AVFoundation.h>
#import <PhotosUI/PhotosUI.h>
#import <QuartzCore/QuartzCore.h>
#import <math.h>

@interface FBMediaPreviewController () <PHPickerViewControllerDelegate>
- (void)openPhotoPicker;
- (void)applyMediaPath:(NSString *)path name:(NSString *)name isVideo:(BOOL)isVideo;
- (void)showAlbumMessage:(NSString *)msg title:(NSString *)title;
@end

#pragma mark - 素材模型

@interface FBMediaItem : NSObject
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *badgeText;
@property (nonatomic) BOOL isVideo;
@property (nonatomic) BOOL loading;
@property (nonatomic) NSTimeInterval modified;
@property (nonatomic, strong) UIImage *thumbnail;
@end

@implementation FBMediaItem
@end

static NSSet * FBImageExtensions(void) {
    static NSSet *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [NSSet setWithArray:@[@"jpg", @"jpeg", @"png", @"heic", @"heif", @"webp", @"gif", @"bmp", @"tif", @"tiff"]];
    });
    return s;
}

static NSSet * FBVideoExtensions(void) {
    static NSSet *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [NSSet setWithArray:@[@"mp4", @"mov", @"m4v", @"3gp", @"ts"]];
    });
    return s;
}

static NSString * FBDurationText(NSTimeInterval seconds) {
    if (seconds <= 0 || !isfinite(seconds)) return @"";
    NSInteger total = (NSInteger)lround(seconds);
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(total / 60), (long)(total % 60)];
}

static UIImage * FBImageThumbnail(UIImage *src) {
    if (!src || src.size.width <= 0 || src.size.height <= 0) return nil;
    CGFloat maxSide = 420.0f;
    CGFloat scale = MIN(1.0f, maxSide / MAX(src.size.width, src.size.height));
    CGSize target = CGSizeMake(MAX(1.0f, floor(src.size.width * scale)),
                               MAX(1.0f, floor(src.size.height * scale)));
    UIGraphicsBeginImageContextWithOptions(target, YES, 1.0f);
    [src drawInRect:CGRectMake(0, 0, target.width, target.height)];
    UIImage *out = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return out ?: src;
}

// 返回视频缩略图，并通过 duration 带回时长（秒）
// AVAsset.duration 在 iOS 16 SDK 标记为弃用，但当前最低部署版本是 iOS 12，
// 这里在后台线程同步取帧，局部屏蔽弃用警告即可。
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static UIImage * FBVideoThumbnail(NSString *path, NSTimeInterval *duration) {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
    if (!asset) return nil;
    NSTimeInterval sec = CMTimeGetSeconds(asset.duration);
    if (!isfinite(sec) || sec < 0) sec = 0;
    if (duration) *duration = sec;

    AVAssetImageGenerator *gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
    gen.appliesPreferredTrackTransform = YES;
    gen.maximumSize = CGSizeMake(420, 420);

    NSError *err = nil;
    CMTime seek = CMTimeMakeWithSeconds(sec > 1.0 ? MIN(0.5, sec * 0.1) : 0.0, 600);
    CGImageRef cg = [gen copyCGImageAtTime:seek actualTime:NULL error:&err];
    if (!cg) cg = [gen copyCGImageAtTime:kCMTimeZero actualTime:NULL error:&err];
    UIImage *img = cg ? [UIImage imageWithCGImage:cg] : nil;
    if (cg) CGImageRelease(cg);
    return img;
}
#pragma clang diagnostic pop

#pragma mark - 素材卡片

@interface FBMediaCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *thumbView;
@property (nonatomic, strong) UIView *captionBar;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *badgeLabel;
@property (nonatomic, strong) UILabel *checkLabel;
- (void)configureWithItem:(FBMediaItem *)item selected:(BOOL)selected;
@end

@implementation FBMediaCell

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.contentView.backgroundColor = [UIColor whiteColor];
        self.contentView.layer.cornerRadius = 16;
        self.contentView.layer.masksToBounds = YES;

        _thumbView = [[UIImageView alloc] initWithFrame:CGRectZero];
        _thumbView.contentMode = UIViewContentModeScaleAspectFill;
        _thumbView.clipsToBounds = YES;
        _thumbView.backgroundColor = [UIColor colorWithRed:0.90 green:0.91 blue:0.94 alpha:1.0];
        [self.contentView addSubview:_thumbView];

        _captionBar = [[UIView alloc] initWithFrame:CGRectZero];
        _captionBar.backgroundColor = [UIColor whiteColor];
        [self.contentView addSubview:_captionBar];

        _nameLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _nameLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
        _nameLabel.textColor = [UIColor colorWithRed:0.11 green:0.12 blue:0.15 alpha:1.0];
        _nameLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
        _nameLabel.numberOfLines = 1;
        [_captionBar addSubview:_nameLabel];

        _badgeLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _badgeLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold];
        _badgeLabel.textColor = [UIColor whiteColor];
        _badgeLabel.backgroundColor = [UIColor colorWithWhite:0.0f alpha:0.66f];
        _badgeLabel.textAlignment = NSTextAlignmentCenter;
        _badgeLabel.layer.cornerRadius = 8;
        _badgeLabel.layer.masksToBounds = YES;
        [self.contentView addSubview:_badgeLabel];

        _checkLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _checkLabel.text = @"✓";
        _checkLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
        _checkLabel.textColor = [UIColor whiteColor];
        _checkLabel.backgroundColor = [UIColor colorWithRed:0.16 green:0.74 blue:0.36 alpha:1.0];
        _checkLabel.textAlignment = NSTextAlignmentCenter;
        _checkLabel.layer.cornerRadius = 13;
        _checkLabel.layer.masksToBounds = YES;
        [self.contentView addSubview:_checkLabel];
    }
    return self;
}

- (void)prepareForReuse {
    [super prepareForReuse];
    self.thumbView.image = nil;
    self.badgeLabel.text = nil;
    self.nameLabel.text = nil;
    self.checkLabel.hidden = YES;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.contentView.bounds.size.width;
    CGFloat h = self.contentView.bounds.size.height;
    CGFloat captionH = 38.0f;
    self.thumbView.frame = CGRectMake(0, 0, w, MAX(0, h - captionH));
    self.captionBar.frame = CGRectMake(0, h - captionH, w, captionH);
    self.nameLabel.frame = CGRectMake(10, h - captionH, w - 20, captionH);

    CGFloat badgeH = 22.0f;
    CGSize badgeSize = [self.badgeLabel sizeThatFits:CGSizeMake(w - 20, badgeH)];
    CGFloat badgeW = MIN(w - 20, MAX(46.0f, badgeSize.width + 16.0f));
    self.badgeLabel.frame = CGRectMake(w - badgeW - 8, 8, badgeW, badgeH);
    self.checkLabel.frame = CGRectMake(8, 8, 26, 26);
}

- (void)configureWithItem:(FBMediaItem *)item selected:(BOOL)selected {
    self.nameLabel.text = item.name;
    self.badgeLabel.text = item.badgeText;
    self.thumbView.image = item.thumbnail;
    self.checkLabel.hidden = !selected;
    self.contentView.layer.borderWidth = selected ? 3.0f : 0.0f;
    self.contentView.layer.borderColor = [UIColor colorWithRed:0.16 green:0.74 blue:0.36 alpha:1.0].CGColor;
    [self setNeedsLayout];
}

@end

#pragma mark - 预览控制器

@interface FBMediaPreviewController () <UICollectionViewDataSource, UICollectionViewDelegateFlowLayout>
@property (nonatomic, copy) NSString *mediaDir;
@property (nonatomic, strong) NSArray<FBMediaItem *> *items;
@property (nonatomic, strong) UICollectionView *collectionView;
@property (nonatomic, strong) UILabel *infoLabel;
@property (nonatomic, strong) UILabel *emptyLabel;
@property (nonatomic) CGFloat lastLayoutWidth;
@end

@implementation FBMediaPreviewController

- (instancetype)initWithMediaDirectory:(NSString *)directory {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _mediaDir = [directory copy] ?: [kFBMediaDir copy];
        _items = @[];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.95 green:0.95 blue:0.97 alpha:1.0];

    self.navigationItem.title = @"选择背景";
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:@"完成" style:UIBarButtonItemStyleDone target:self action:@selector(closePanel)];
    UIBarButtonItem *folderItem = [self fb_barItemWithTitle:@"文件夹"
        icon:@"FBIconFilza.png" action:@selector(jumpToFolder)];
    UIBarButtonItem *refreshItem = [self fb_barItemWithTitle:@"刷新"
        icon:@"FBIconRefresh.png" action:@selector(reloadMedia)];
    UIBarButtonItem *albumItem = [self fb_barItemWithTitle:@"相册"
        icon:@"FBIconAlbum.png" action:@selector(openPhotoPicker)];
    // 数组第一个显示在最右侧，因此从左到右为：相册 | 文件夹 | 刷新
    self.navigationItem.rightBarButtonItems = @[refreshItem, folderItem, albumItem];

    _infoLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _infoLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _infoLabel.numberOfLines = 0;
    _infoLabel.textAlignment = NSTextAlignmentCenter;
    _infoLabel.font = [UIFont systemFontOfSize:12];
    _infoLabel.textColor = [UIColor colorWithRed:0.36 green:0.37 blue:0.42 alpha:1.0];
    [self.view addSubview:_infoLabel];

    UICollectionViewFlowLayout *layout = [[UICollectionViewFlowLayout alloc] init];
    layout.minimumInteritemSpacing = 12.0f;
    layout.minimumLineSpacing = 14.0f;
    layout.sectionInset = UIEdgeInsetsMake(8, 16, 24, 16);

    _collectionView = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:layout];
    _collectionView.translatesAutoresizingMaskIntoConstraints = NO;
    _collectionView.backgroundColor = [UIColor clearColor];
    _collectionView.alwaysBounceVertical = YES;
    _collectionView.dataSource = self;
    _collectionView.delegate = self;
    _collectionView.hidden = YES;
    [_collectionView registerClass:[FBMediaCell class] forCellWithReuseIdentifier:@"FBMediaCell"];
    [self.view addSubview:_collectionView];

    _emptyLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _emptyLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _emptyLabel.numberOfLines = 0;
    _emptyLabel.textAlignment = NSTextAlignmentCenter;
    _emptyLabel.font = [UIFont systemFontOfSize:15];
    _emptyLabel.textColor = [UIColor colorWithRed:0.38 green:0.39 blue:0.44 alpha:1.0];
    _emptyLabel.hidden = YES;
    [self.view addSubview:_emptyLabel];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [_infoLabel.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [_infoLabel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:18],
        [_infoLabel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-18],

        [_collectionView.topAnchor constraintEqualToAnchor:_infoLabel.bottomAnchor constant:6],
        [_collectionView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_collectionView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_collectionView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [_emptyLabel.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [_emptyLabel.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor constant:-30],
        [_emptyLabel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:28],
        [_emptyLabel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-28],
    ]];

    [self reloadMedia];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat w = self.collectionView.bounds.size.width;
    if (fabs(w - self.lastLayoutWidth) > 0.5f) {
        self.lastLayoutWidth = w;
        [self.collectionView.collectionViewLayout invalidateLayout];
    }
}

- (UIBarButtonItem *)fb_barItemWithTitle:(NSString *)title icon:(NSString *)name action:(SEL)action {
    NSBundle *bundle = [NSBundle bundleForClass:[self class]];
    UIImage *img = [UIImage imageNamed:name inBundle:bundle compatibleWithTraitCollection:nil];
    if (!img) img = [UIImage imageNamed:name];
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    [btn setTitle:title forState:UIControlStateNormal];
    [btn setTitleColor:[UIColor colorWithRed:0.0f green:0.48f blue:1.0f alpha:1.0f]
               forState:UIControlStateNormal];
    btn.titleLabel.font = [UIFont systemFontOfSize:15];
    if (img) {
        // 图标资源是 88px 无 @2x/@3x 后缀，直接加载会被当成 88pt 巨图；
        // 缩到 22pt 并用 AlwaysOriginal 保留原色，避免被系统 tint 成纯蓝块。
        CGFloat side = 22.0f;
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc]
            initWithSize:CGSizeMake(side, side)];
        UIImage *scaled = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            [img drawInRect:CGRectMake(0, 0, side, side)];
        }];
        [btn setImage:[scaled imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal]
             forState:UIControlStateNormal];
        btn.imageEdgeInsets = UIEdgeInsetsMake(0, -4, 0, 4);
    }
    [btn sizeToFit];
    [btn addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return [[UIBarButtonItem alloc] initWithCustomView:btn];
}

- (void)closePanel {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)jumpToFolder {
    __weak typeof(self) weakSelf = self;
    [[UIApplication sharedApplication] openURL:FBPrefsFilzaFolderURL() options:@{} completionHandler:^(BOOL success) {
        if (success) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"无法打开素材文件夹"
                message:@"未检测到 Filza。请手动用文件管理器打开：\n/var/mobile/Library/FolderBackground/"
                preferredStyle:UIAlertControllerStyleAlert];
            [ac addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
            [weakSelf presentViewController:ac animated:YES completion:nil];
        });
    }];
}

#pragma mark - 扫描文件夹

- (void)reloadMedia {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:self.mediaDir]) {
        [fm createDirectoryAtPath:self.mediaDir withIntermediateDirectories:YES attributes:nil error:nil];
    }

    NSArray *names = [fm contentsOfDirectoryAtPath:self.mediaDir error:nil] ?: @[];
    NSMutableArray<FBMediaItem *> *found = [NSMutableArray array];
    for (NSString *name in names) {
        if (name.length == 0 || [name hasPrefix:@"."]) continue;
        if ([name isEqualToString:@"bg.png"]) continue; // 插件内置默认背景，不当作自定义素材
        NSString *path = [self.mediaDir stringByAppendingPathComponent:name];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:path isDirectory:&isDir] || isDir) continue;

        NSString *ext = name.pathExtension.lowercaseString;
        BOOL isVideo = [FBVideoExtensions() containsObject:ext];
        BOOL isImage = [FBImageExtensions() containsObject:ext];
        if (!isVideo && !isImage) continue;

        FBMediaItem *item = [FBMediaItem new];
        item.path = path;
        item.name = name;
        item.isVideo = isVideo;
        item.badgeText = isVideo ? @"视频" : @"图片";
        NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
        NSDate *mdate = attrs[NSFileModificationDate];
        item.modified = mdate ? mdate.timeIntervalSince1970 : 0;
        [found addObject:item];
    }

    [found sortUsingComparator:^NSComparisonResult(FBMediaItem *a, FBMediaItem *b) {
        if (a.modified > b.modified) return NSOrderedAscending;
        if (a.modified < b.modified) return NSOrderedDescending;
        return [a.name localizedStandardCompare:b.name];
    }];

    self.items = found;
    self.collectionView.hidden = (found.count == 0);
    self.emptyLabel.hidden = (found.count != 0);
    [self.collectionView reloadData];
    [self updateHeaderText];

    if (found.count == 0) {
        self.emptyLabel.text = [NSString stringWithFormat:
            @"文件夹里还没有图片或视频\n\n把素材移动到：\n%@\n然后点右上角「刷新」",
            self.mediaDir];
    } else {
        for (FBMediaItem *item in found) {
            [self loadThumbnailForItem:item];
        }
    }
}

- (void)updateHeaderText {
    NSDictionary *cfg = FBPrefsReadConfig();
    NSString *mode = cfg[@"Mode"] ?: @"default";
    NSString *current = @"系统默认背景";
    NSString *name = nil;
    if ([mode isEqualToString:@"video"]) {
        name = cfg[@"VideoName"];
        if (name.length == 0) name = [cfg[@"VideoPath"] lastPathComponent];
        if (name.length > 0) current = [NSString stringWithFormat:@"视频 · %@", name];
    } else if ([mode isEqualToString:@"image"]) {
        name = cfg[@"ImageName"];
        if (name.length == 0) name = [cfg[@"ImagePath"] lastPathComponent];
        if (name.length > 0) current = [NSString stringWithFormat:@"图片 · %@", name];
    }
    self.infoLabel.text = [NSString stringWithFormat:
        @"当前背景：%@\n素材文件夹：%@（%lu 项）· 点一下立即生效",
        current, self.mediaDir, (unsigned long)self.items.count];
}

- (void)loadThumbnailForItem:(FBMediaItem *)item {
    if (item.thumbnail || item.loading) return;
    item.loading = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        UIImage *thumb = nil;
        NSTimeInterval duration = 0;
        if (item.isVideo) {
            thumb = FBVideoThumbnail(item.path, &duration);
        } else {
            thumb = FBImageThumbnail([UIImage imageWithContentsOfFile:item.path]);
        }
        NSString *badge = item.isVideo ? @"视频" : @"图片";
        if (item.isVideo && duration > 0) {
            NSString *dur = FBDurationText(duration);
            if (dur.length) badge = [@"视频 " stringByAppendingString:dur];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            item.loading = NO;
            item.thumbnail = thumb;
            item.badgeText = badge;
            NSUInteger idx = [self.items indexOfObjectIdenticalTo:item];
            if (idx != NSNotFound) {
                [self.collectionView reloadItemsAtIndexPaths:@[[NSIndexPath indexPathForItem:(NSInteger)idx inSection:0]]];
            }
        });
    });
}

#pragma mark - 点选应用

- (BOOL)isItemCurrent:(FBMediaItem *)item {
    NSDictionary *cfg = FBPrefsReadConfig();
    NSString *mode = cfg[@"Mode"];
    if (item.isVideo) {
        return [mode isEqualToString:@"video"] && [cfg[@"VideoPath"] isEqualToString:item.path];
    }
    return [mode isEqualToString:@"image"] && [cfg[@"ImagePath"] isEqualToString:item.path];
}

- (void)applyItem:(FBMediaItem *)item {
    [self applyMediaPath:item.path name:item.name isVideo:item.isVideo];
}

- (void)applyMediaPath:(NSString *)path name:(NSString *)name isVideo:(BOOL)isVideo {
    NSMutableDictionary *cfg = FBPrefsMutableConfig();
    NSString *token = [[NSUUID UUID] UUIDString];

    // 每次只保留当前选中素材；另一类字段显式清空，避免旧缓存被回退使用。
    if (isVideo) {
        cfg[@"Mode"] = @"video";
        cfg[@"VideoPath"] = path;
        cfg[@"VideoName"] = name;
        cfg[@"VideoToken"] = token;
        cfg[@"VideoB64"] = @"";
        cfg[@"ImagePath"] = @"";
        cfg[@"ImageName"] = @"";
        cfg[@"ImageToken"] = @"";
        cfg[@"ImageB64"] = @"";
    } else {
        cfg[@"Mode"] = @"image";
        cfg[@"ImagePath"] = path;
        cfg[@"ImageName"] = name;
        cfg[@"ImageToken"] = token;
        cfg[@"ImageB64"] = @"";
        cfg[@"VideoPath"] = @"";
        cfg[@"VideoName"] = @"";
        cfg[@"VideoToken"] = @"";
        cfg[@"VideoB64"] = @"";
    }

    if (!FBPrefsWriteConfig(cfg)) {
        [self showAlbumMessage:@"无法写入配置，请重试。" title:@"设置失败"];
        return;
    }

    FBPrefsNotify();
    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [haptic impactOccurred];
    [self updateHeaderText];
    [self.collectionView reloadData];
}

#pragma mark - 从相册选择（原样复制文件，不压缩、不限制视频大小）

- (void)showAlbumMessage:(NSString *)msg title:(NSString *)title {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title
        message:msg preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)openPhotoPicker {
    PHPickerConfiguration *config = [[PHPickerConfiguration alloc] init];
    // SDK 14.5 无 anyOfFilters:；不过滤，回调里只接受图片/视频，兼容 iOS 14~16
    config.filter = nil;
    config.selectionLimit = 1;
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:config];
    picker.delegate = self;
    picker.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    PHPickerResult *result = results.firstObject;
    if (!result) return;

    NSItemProvider *provider = result.itemProvider;
    BOOL movie = [provider hasItemConformingToTypeIdentifier:@"public.movie"];
    BOOL av = !movie && [provider hasItemConformingToTypeIdentifier:@"public.audiovisual-content"];
    BOOL isVideo = movie || av;
    BOOL image = !isVideo && [provider hasItemConformingToTypeIdentifier:@"public.image"];
    if (!isVideo && !image) {
        [self showAlbumMessage:@"仅支持选择图片或视频。" title:@"不支持的类型"];
        return;
    }
    NSString *type = movie ? @"public.movie" : (av ? @"public.audiovisual-content" : @"public.image");

    [provider loadFileRepresentationForTypeIdentifier:type completionHandler:^(NSURL * _Nullable url, NSError * _Nullable error) {
        if (error || !url) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self showAlbumMessage:error.localizedDescription ?: @"读取所选素材失败，请重试。" title:@"导入失败"];
            });
            return;
        }
        // 直接复制系统提供的原始文件到素材目录，不经 base64 / 剪贴板，大视频也不受限。
        NSString *ext = url.pathExtension.length > 0 ? url.pathExtension : (isVideo ? @"mov" : @"jpg");
        NSString *fileName = [NSString stringWithFormat:@"album-%@.%@", [[NSUUID UUID] UUIDString], ext];
        NSString *dst = [self.mediaDir stringByAppendingPathComponent:fileName];
        NSError *copyErr = nil;
        BOOL ok = [[NSFileManager defaultManager] copyItemAtURL:url
                                                          toURL:[NSURL fileURLWithPath:dst]
                                                          error:&copyErr];
        if (!ok) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self showAlbumMessage:copyErr.localizedDescription ?: @"写入素材文件夹失败。" title:@"导入失败"];
            });
            return;
        }
        NSString *displayName = url.lastPathComponent ?: fileName;
        dispatch_async(dispatch_get_main_queue(), ^{
            [self applyMediaPath:dst name:displayName isVideo:isVideo];
            [self reloadMedia];
        });
    }];
}

#pragma mark - UICollectionView

- (NSInteger)collectionView:(UICollectionView *)collectionView numberOfItemsInSection:(NSInteger)section {
    return (NSInteger)self.items.count;
}

- (CGSize)collectionView:(UICollectionView *)collectionView
                  layout:(UICollectionViewLayout *)collectionViewLayout
  sizeForItemAtIndexPath:(NSIndexPath *)indexPath {
    CGFloat width = collectionView.bounds.size.width;
    if (width <= 0) width = self.view.bounds.size.width;
    CGFloat itemW = floor((width - 16.0f * 2 - 12.0f) / 2.0f);
    if (itemW < 80.0f) itemW = 80.0f;
    return CGSizeMake(itemW, itemW + 38.0f);
}

- (__kindof UICollectionViewCell *)collectionView:(UICollectionView *)collectionView
                           cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    FBMediaCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"FBMediaCell" forIndexPath:indexPath];
    FBMediaItem *item = self.items[(NSUInteger)indexPath.item];
    [cell configureWithItem:item selected:[self isItemCurrent:item]];
    return cell;
}

- (void)collectionView:(UICollectionView *)collectionView didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    [collectionView deselectItemAtIndexPath:indexPath animated:NO];
    if (indexPath.item >= (NSInteger)self.items.count) return;
    [self applyItem:self.items[(NSUInteger)indexPath.item]];
}

@end
