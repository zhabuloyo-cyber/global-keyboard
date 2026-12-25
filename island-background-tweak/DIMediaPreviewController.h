//
//  DIMediaPreviewController.h - 背景素材预览面板
//  作者: 怂皮花蛋
//

#import <UIKit/UIKit.h>

@interface DIMediaPreviewController : UIViewController

// 扫描 directory 下的图片/视频并展示缩略图；点选后立即写入配置并通知 SpringBoard。
// targetIsland: 0 = 紧凑岛, 1 = 展开岛。选中素材只写入该岛的专属配置字段。
- (instancetype)initWithMediaDirectory:(NSString *)directory;
- (instancetype)initWithMediaDirectory:(NSString *)directory targetIsland:(NSInteger)island;

@end
