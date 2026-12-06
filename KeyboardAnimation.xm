#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>

/*
 * KeyboardCat 风格键盘动画 - 怂皮花蛋
 * ============================================================
 * 入口为 iOS 16.2 / iPhone 14 Pro Max 实机 Frida 验证结果：
 *   UIKBKeyView 的 touchesBegan 在微信里【从不触发】(0 次)
 *   UIKBKeyplaneView - setState:forKey: 才是真正入口：
 *       实测 893 次触发，state=2 表示按键按下(793 次)
 *       key 是 UIKBTree，带完整按键名(Q/W/E/Digit/Delete/Shift...)
 * 坐标获取多重兜底，保证动画一定可见。
 */

static NSString *const kAnimPrefix = @"[KBAnim]";

#pragma mark - 私有类声明
@interface UIKBKeyplaneView : UIView
- (void)setState:(int)state forKey:(id)key;
- (UIView *)viewForKey:(id)key;
@end

#pragma mark - 节流：避免同一按键被多次 state=2 重复触发
static NSTimeInterval gLastAnimTime = 0;
static BOOL KBShouldAnimate(void) {
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (now - gLastAnimTime < 0.06) return NO;
    gLastAnimTime = now;
    return YES;
}

#pragma mark - 取按键坐标（多重兜底）
static CGRect KBKeyFrameInPlane(UIKBKeyplaneView *plane, id key) {
    // 1) 官方私有 viewForKey:
    UIView *kv = nil;
    if ([plane respondsToSelector:@selector(viewForKey:)]) {
        kv = [plane viewForKey:key];
    }
    if (kv && !CGRectIsEmpty(kv.frame)) return kv.frame;

    // 2) KVC 从 UIKBTree 取 frame
    @try {
        id v = [key valueForKey:@"frame"];
        if (v && [v isKindOfClass:[NSValue class]]) return [v CGRectValue];
    } @catch (...) {}

    // 3) 用按键名 hash 映射到键盘面板内的稳定位置（每个键固定位置）
    NSString *kn = [NSString stringWithFormat:@"%@", key];
    NSUInteger h = [kn hash];
    CGFloat w = plane.bounds.size.width;
    CGFloat hh = plane.bounds.size.height;
    if (w < 60 || hh < 60) return CGRectMake(40, 40, 44, 40);
    CGFloat x = (CGFloat)(h % (NSUInteger)MAX(1, (int)(w - 50)));
    CGFloat y = (CGFloat)((h >> 8) % (NSUInteger)MAX(1, (int)(hh - 50)));
    return CGRectMake(x, y, 44, 40);
}

#pragma mark - 效果 1：按键彩色高亮
static UIView *gHighlightOverlay = nil;
static NSUInteger gColorIndex = 0;

static void KBShowHighlight(UIView *plane, CGRect keyFrame) {
    if (!plane) return;

    NSArray *colors = @[[UIColor systemGreenColor],
                        [UIColor systemPurpleColor],
                        [UIColor systemRedColor],
                        [UIColor systemBlueColor],
                        [UIColor systemOrangeColor]];
    UIColor *c = colors[gColorIndex % colors.count];
    gColorIndex++;

    [gHighlightOverlay removeFromSuperview];
    gHighlightOverlay = [[UIView alloc] initWithFrame:keyFrame];
    gHighlightOverlay.backgroundColor = [c colorWithAlphaComponent:0.55];
    gHighlightOverlay.layer.cornerRadius = 8;
    gHighlightOverlay.layer.borderWidth = 2;
    gHighlightOverlay.layer.borderColor = [UIColor whiteColor].CGColor;
    gHighlightOverlay.userInteractionEnabled = NO;
    [plane addSubview:gHighlightOverlay];  // 直接加到键盘面板，坐标系一致

    [UIView animateWithDuration:0.35 animations:^{
        gHighlightOverlay.alpha = 0;
        gHighlightOverlay.transform = CGAffineTransformMakeScale(1.6, 1.6);
    } completion:^(BOOL finished) {
        [gHighlightOverlay removeFromSuperview];
        gHighlightOverlay = nil;
    }];
}

#pragma mark - 效果 2：小猫挂件（emoji 绘制，不依赖图片素材）+ 魔法棒连线
static UIView *gCatView = nil;
static CAShapeLayer *gWandLayer = nil;

static UIView *KBEnsureCat(UIView *plane) {
    if (gCatView && gCatView.superview == plane) return gCatView;
    [gCatView removeFromSuperview];

    UILabel *cat = [[UILabel alloc] initWithFrame:CGRectMake(plane.bounds.size.width - 60, 4, 52, 52)];
    cat.text = @"🐱";
    cat.font = [UIFont systemFontOfSize:44];
    cat.textAlignment = NSTextAlignmentCenter;
    cat.userInteractionEnabled = NO;
    [plane addSubview:cat];
    gCatView = cat;
    return cat;
}

static void KBWaveWand(UIView *plane, CGRect keyFrame) {
    UIView *cat = KBEnsureCat(plane);
    if (!cat) return;

    [gWandLayer removeFromSuperlayer];
    gWandLayer = [CAShapeLayer layer];
    gWandLayer.lineWidth = 3;
    gWandLayer.strokeColor = [UIColor whiteColor].CGColor;
    gWandLayer.fillColor = [UIColor clearColor].CGColor;
    gWandLayer.lineCap = kCALineCapRound;
    [plane.layer addSublayer:gWandLayer];

    CGPoint from = CGPointMake(cat.center.x, cat.center.y + 22);
    CGPoint to = CGPointMake(CGRectGetMidX(keyFrame), CGRectGetMidY(keyFrame));
    UIBezierPath *path = [UIBezierPath bezierPath];
    [path moveToPoint:from];
    [path addQuadCurveToPoint:to
                 controlPoint:CGPointMake((from.x + to.x) / 2, from.y + 30)];
    gWandLayer.path = path.CGPath;

    CABasicAnimation *draw = [CABasicAnimation animationWithKeyPath:@"strokeEnd"];
    draw.fromValue = @0;
    draw.toValue = @1;
    draw.duration = 0.15;
    draw.fillMode = kCAFillModeForwards;
    draw.removedOnCompletion = NO;
    [gWandLayer addAnimation:draw forKey:nil];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [gWandLayer removeFromSuperlayer];
        gWandLayer = nil;
    });
}

#pragma mark - 效果 3：emoji 粒子飘落
static CAEmitterLayer *gEmojiEmitter = nil;

static UIImage *KBImageFromEmoji(NSString *emoji) {
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc]
        initWithSize:CGSizeMake(32, 32)];
    return [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [emoji drawInRect:CGRectMake(0, 0, 32, 32)
           withAttributes:@{NSFontAttributeName: [UIFont systemFontOfSize:26]}];
    }];
}

static void KBStartEmojiRain(UIView *plane) {
    if (gEmojiEmitter) return;

    CAEmitterLayer *emit = [CAEmitterLayer layer];
    emit.frame = plane.bounds;
    emit.emitterShape = kCAEmitterLayerLine;
    emit.emitterPosition = CGPointMake(plane.bounds.size.width / 2, plane.bounds.size.height);
    emit.emitterSize = CGSizeMake(plane.bounds.size.width, 1);

    NSMutableArray *cells = [NSMutableArray array];
    NSArray *emojis = @[@"😀", @"😻", @"👍", @"🎉", @"🌈", @"⭐", @"🍀", @"💎"];
    for (NSString *e in emojis) {
        CAEmitterCell *cell = [CAEmitterCell emitterCell];
        cell.contents = (id)KBImageFromEmoji(e).CGImage;
        cell.birthRate = 2.0;
        cell.lifetime = 2.2;
        cell.velocity = 80;
        cell.velocityRange = 40;
        cell.emissionLongitude = -M_PI / 2;
        cell.emissionRange = M_PI / 3;
        cell.scale = 0.5;
        cell.scaleRange = 0.2;
        cell.spin = 2.0;
        cell.alphaSpeed = -0.35;
        [cells addObject:cell];
    }
    emit.emitterCells = cells;
    [plane.layer addSublayer:emit];
    gEmojiEmitter = emit;

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [gEmojiEmitter removeFromSuperlayer];
        gEmojiEmitter = nil;
    });
}

#pragma mark - Hook 入口（实机验证的 true method）
%hook UIKBKeyplaneView

- (void)setState:(int)state forKey:(id)key {
    %orig;
    if (state == 2 && KBShouldAnimate()) {  // state=2 按键按下
        CGRect kf = KBKeyFrameInPlane(self, key);
        NSLog(@"%@ key=%@ state=%d frame=%@", kAnimPrefix, key, state, NSStringFromCGRect(kf));
        KBShowHighlight(self, kf);   // 高亮
        KBWaveWand(self, kf);        // 猫 + 魔法棒
        KBStartEmojiRain(self);      // emoji 飘落
    }
}

%end

%ctor {
    NSLog(@"%@ animation module loaded (entry=UIKBKeyplaneView setState:forKey:)", kAnimPrefix);
}
