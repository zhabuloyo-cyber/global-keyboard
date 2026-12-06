#import <UIKit/UIKit.h>
#import "GKImages.h"

/*
 * KeyboardPets - 键盘上的肉球悬浮球 + 蝙蝠玩偶
 * 作者：怂皮花蛋
 * 环境：iOS 16.2 / Dopamine rootless / ElleKit / 微信 com.tencent.xin
 *
 * 行为（对照用户视频）：
 *  - 灰色肉球悬浮球：可任意拖拽，始终浮在键盘上方
 *  - 点击肉球：切换蝙蝠玩偶显示/隐藏
 *  - 蝙蝠玩偶：趴在键盘上方，带轻微呼吸缩放动画
 *  - 键盘收起时玩偶自动隐藏，悬浮球保留但贴边
 */

static NSString *const kPetLog = @"[GKPets]";
static CGFloat const kPawSize = 56.0;
static CGFloat const kBatSize = 96.0;

#pragma mark - 图片解码

static UIImage *GKDecodeImage(NSString *b64) {
    NSData *data = [[NSData alloc] initWithBase64EncodedString:b64
                                                       options:NSDataBase64DecodingIgnoreUnknownCharacters];
    return data ? [UIImage imageWithData:data scale:3.0] : nil;
}

#pragma mark - 蝙蝠玩偶视图

@interface GKBatView : UIImageView
@property (nonatomic, strong) UIView *floatWindow;
@end

@implementation GKBatView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        UIImage *img = GKDecodeImage(kGKBatB64);
        self.image = img;
        self.contentMode = UIViewContentModeScaleAspectFit;
        self.backgroundColor = [UIColor clearColor];
        self.userInteractionEnabled = YES;
        self.layer.shadowColor = [UIColor blackColor].CGColor;
        self.layer.shadowOpacity = 0.25;
        self.layer.shadowRadius = 8;
        self.layer.shadowOffset = CGSizeMake(0, 4);

        // 呼吸动画
        CABasicAnimation *breathe = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
        breathe.fromValue = @(1.0);
        breathe.toValue = @(1.06);
        breathe.duration = 1.4;
        breathe.autoreverses = YES;
        breathe.repeatCount = HUGE_VALF;
        breathe.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        [self.layer addAnimation:breathe forKey:@"breathe"];

        // 点击玩偶也隐藏
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self
                                                                             action:@selector(hideSelf)];
        [self addGestureRecognizer:tap];
    }
    return self;
}

- (void)hideSelf {
    NSLog(@"%@ bat tapped, hide", kPetLog);
    [UIView animateWithDuration:0.25 animations:^{
        self.alpha = 0.0;
        self.transform = CGAffineTransformMakeScale(0.6, 0.6);
    } completion:^(BOOL finished) {
        self.hidden = YES;
        self.alpha = 1.0;
        self.transform = CGAffineTransformIdentity;
    }];
}

@end

#pragma mark - 肉球悬浮球

@interface GKPawButton : UIImageView
@property (nonatomic, strong) GKBatView *batView;
@property (nonatomic, assign) CGPoint dragStart;
@property (nonatomic, assign) BOOL batVisible;
@end

@implementation GKPawButton

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        UIImage *img = GKDecodeImage(kGKPawB64);
        self.image = img;
        self.contentMode = UIViewContentModeScaleAspectFit;
        self.backgroundColor = [UIColor clearColor];
        self.userInteractionEnabled = YES;
        self.layer.shadowColor = [UIColor blackColor].CGColor;
        self.layer.shadowOpacity = 0.3;
        self.layer.shadowRadius = 6;
        self.layer.shadowOffset = CGSizeMake(0, 3);

        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self
                                                                             action:@selector(onPan:)];
        [self addGestureRecognizer:pan];
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self
                                                                             action:@selector(onTap)];
        tap.numberOfTapsRequired = 1;
        [tap requireGestureRecognizerToFail:pan];
        [self addGestureRecognizer:tap];
    }
    return self;
}

- (void)onPan:(UIPanGestureRecognizer *)pan {
    UIView *parent = self.superview;
    if (!parent) return;
    CGPoint t = [pan translationInView:parent];
    if (pan.state == UIGestureRecognizerStateBegan) {
        self.dragStart = self.center;
    } else if (pan.state == UIGestureRecognizerStateChanged) {
        CGPoint c = self.center;
        c.x += t.x;
        c.y += t.y;
        // 限制在屏幕内
        c.x = MAX(kPawSize/2, MIN(parent.bounds.size.width - kPawSize/2, c.x));
        c.y = MAX(kPawSize/2, MIN(parent.bounds.size.height - kPawSize/2, c.y));
        self.center = c;
        // 玩偶跟随移动
        if (self.batView && self.batVisible) {
            CGPoint bc = self.batView.center;
            bc.x += t.x;
            bc.y += t.y;
            self.batView.center = bc;
        }
        [pan setTranslation:CGPointZero inView:parent];
    } else if (pan.state == UIGestureRecognizerStateEnded) {
        // 贴边吸附
        CGRect b = parent.bounds;
        CGFloat targetX = (self.center.x < b.size.width/2) ? kPawSize/2 + 8 : b.size.width - kPawSize/2 - 8;
        [UIView animateWithDuration:0.25 animations:^{
            CGPoint c = self.center;
            c.x = targetX;
            self.center = c;
        }];
    }
}

- (void)onTap {
    NSLog(@"%@ paw tapped, batVisible was %d", kPetLog, self.batVisible);
    if (!self.batView) return;

    if (self.batVisible) {
        [UIView animateWithDuration:0.25 animations:^{
            self.batView.alpha = 0.0;
            self.batView.transform = CGAffineTransformMakeScale(0.6, 0.6);
        } completion:^(BOOL finished) {
            self.batView.hidden = YES;
            self.batView.alpha = 1.0;
            self.batView.transform = CGAffineTransformIdentity;
        }];
        self.batVisible = NO;
    } else {
        // 玩偶出现在肉球上方偏左
        CGPoint c = self.batView.center;
        c.x = self.center.x;
        c.y = self.center.y - kBatSize/2 - kPawSize/2 - 12;
        c.x = MAX(kBatSize/2, MIN(self.superview.bounds.size.width - kBatSize/2, c.x));
        c.y = MAX(kBatSize/2, c.y);
        self.batView.center = c;
        self.batView.hidden = NO;
        self.batView.alpha = 0.0;
        self.batView.transform = CGAffineTransformMakeScale(0.6, 0.6);
        [UIView animateWithDuration:0.3 animations:^{
            self.batView.alpha = 1.0;
            self.batView.transform = CGAffineTransformIdentity;
        }];
        self.batVisible = YES;
    }
}

@end

#pragma mark - 管理器（挂在 keyWindow 上）

@interface GKPetsManager : NSObject
@property (nonatomic, strong) GKPawButton *paw;
@property (nonatomic, strong) GKBatView *bat;
@property (nonatomic, assign) BOOL keyboardVisible;
+ (instancetype)shared;
- (void)attachToKeyWindow;
@end

@implementation GKPetsManager

+ (instancetype)shared {
    static GKPetsManager *inst = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [[self alloc] init]; });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(keyboardWillShow:)
                                                     name:UIKeyboardWillShowNotification object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(keyboardWillHide:)
                                                     name:UIKeyboardWillHideNotification object:nil];
    }
    return self;
}

- (UIWindow *)keyWindow {
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]] && scene.activationState == UISceneActivationStateForegroundActive) {
                UIWindowScene *ws = (UIWindowScene *)scene;
                for (UIWindow *w in ws.windows) {
                    if (w.isKeyWindow) return w;
                }
            }
        }
        return nil;
    } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        return [UIApplication sharedApplication].keyWindow;
#pragma clang diagnostic pop
    }
}

- (void)attachToKeyWindow {
    UIWindow *win = [self keyWindow];
    if (!win) {
        NSLog(@"%@ no key window yet", kPetLog);
        return;
    }
    if (self.paw && self.paw.superview == win) return;

    NSLog(@"%@ attaching to window %@", kPetLog, win);

    // 蝙蝠玩偶
    CGFloat batX = CGRectGetMidX(win.bounds) - kBatSize/2;
    CGFloat batY = CGRectGetHeight(win.bounds) - 320;
    self.bat = [[GKBatView alloc] initWithFrame:CGRectMake(batX, batY, kBatSize, kBatSize)];
    self.bat.hidden = YES;
    [win addSubview:self.bat];

    // 肉球悬浮球（右侧中部，键盘上方）
    CGFloat pawX = CGRectGetWidth(win.bounds) - kPawSize - 16;
    CGFloat pawY = CGRectGetHeight(win.bounds) - 290;
    self.paw = [[GKPawButton alloc] initWithFrame:CGRectMake(pawX, pawY, kPawSize, kPawSize)];
    self.paw.batView = self.bat;
    [win addSubview:self.paw];

    // 默认展开玩偶
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self.paw onTap];
    });

    NSLog(@"%@ attached paw+bat", kPetLog);
}

- (void)keyboardWillShow:(NSNotification *)note {
    self.keyboardVisible = YES;
    [self attachToKeyWindow];
    // 键盘弹出时确保玩偶显示
    if (self.paw && !self.paw.batVisible) {
        [self.paw onTap];
    }
}

- (void)keyboardWillHide:(NSNotification *)note {
    self.keyboardVisible = NO;
    // 键盘收起时隐藏玩偶（悬浮球保留）
    if (self.paw && self.paw.batVisible) {
        [self.paw onTap];
    }
}

@end

#pragma mark - Hook 微信启动时机

%hook UIApplication

- (void)_didFinishLaunchingWithOptions:(id)options {
    %orig;
    NSLog(@"%@ app launched, schedule attach", kPetLog);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [[GKPetsManager shared] attachToKeyWindow];
    });
}

%end

%ctor {
    NSLog(@"%@ loaded (paw + bat for keyboard)", kPetLog);
    // 兜底：即使 _didFinishLaunching 没触发，也延迟 attach
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [[GKPetsManager shared] attachToKeyWindow];
    });
}
