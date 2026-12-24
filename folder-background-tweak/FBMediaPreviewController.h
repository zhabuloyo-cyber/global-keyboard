//
//  FBMediaPreviewController.h - 文件夹素材预览面板
//  作者: 怂皮花蛋
//

#import <UIKit/UIKit.h>

@interface FBMediaPreviewController : UIViewController

// 扫描 directory 下的图片/视频并展示缩略图；点选后立即写入配置并通知 SpringBoard。
- (instancetype)initWithMediaDirectory:(NSString *)directory;

@end
