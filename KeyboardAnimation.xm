#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>

/*
 * KeyboardCat 风格键盘动画 - 怂皮花蛋
 * ============================================================
 * 入口已在 iPhone 14 Pro Max / iOS 16.2 实机确认：
 *   UIKBKeyView 没有 setHighlighted:
 *   实际有 touchesEnded:withEvent:  (v32@0:8@16@24)
 *   UIKBKeyplaneView 有 setState:forKey: (v28@0:8i16@20)
 *
 * 这里用 touchesEnded 作为入口：self 就是被按的按键视图，
 * 直接能拿到 frame，最稳。抬起瞬间触发，动画持续约 0.3s。
 */

static NSString *const kAnimPrefix = @"[KBAnim]";

#pragma mark - 效果 1：按键彩色高亮

static UIView *gHighlightOverlay = nil;
static NSUInteger gColorIndex = 0;

static void KBShowHighlight(UIView *keyView) {
    if (!keyView) return;
    UIView *parent = keyView.window ?: keyView.superview;
    if (!parent) return;

    NSArray *colors = @[[UIColor systemGreenColor],
                        [UIColor systemPurpleColor],
                        [UIColor systemRedColor],
                        [UIColor systemBlueColor],
                        [UIColor systemOrangeColor]];
    UIColor *c = colors[gColorIndex % colors.count];
    gColorIndex++;

    [gHighlightOverlay removeFromSuperview];
    CGRect r = [keyView convertRect:keyView.bounds toView:parent];
    gHighlightOverlay = [[UIView alloc] initWithFrame:r];
    gHighlightOverlay.backgroundColor = [c colorWithAlphaComponent:0.45];
    gHighlightOverlay.layer.cornerRadius = 6;
    gHighlightOverlay.userInteractionEnabled = NO;
    [parent addSubview:gHighlightOverlay];

    [UIView animateWithDuration:0.3 animations:^{
        gHighlightOverlay.alpha = 0;
    } completion:^(BOOL finished) {
        [gHighlightOverlay removeFromSuperview];
        gHighlightOverlay = nil;
    }];
}

#pragma mark - 效果 2：小猫挂件 + 魔法棒连线

static UIImageView *gCatView = nil;
static CAShapeLayer *gWandLayer = nil;

static void KBEnsureCat(UIView *keyView) {
    UIView *kb = keyView.window;
    if (!kb) return;
    if (gCatView && gCatView.superview == kb) return;

    [gCatView removeFromSuperview];
    UIImage *cat = [UIImage imageNamed:@"cat"];
    if (!cat) return;   // 没有素材就跳过挂件
    gCatView = [[UIImageView alloc] initWithImage:cat];
    gCatView.frame = CGRectMake(kb.bounds.size.width - 76, 8, 64, 64);
    gCatView.userInteractionEnabled = NO;
    [kb addSubview:gCatView];
}

static void KBWaveWand(UIView *keyView) {
    UIView *kb = keyView.window;
    if (!kb) return;
    KBEnsureCat(keyView);
    if (!gCatView) return;

    [gWandLayer removeFromSuperlayer];
    gWandLayer = [CAShapeLayer layer];
    gWandLayer.lineWidth = 3;
    gWandLayer.strokeColor = [UIColor whiteColor].CGColor;
    gWandLayer.fillColor = [UIColor clearColor].CGColor;
    gWandLayer.lineCap = kCALineCapRound;
    [kb.layer addSublayer:gWandLayer];

    CGPoint from = CGPointMake(gCatView.center.x, gCatView.center.y + 20);
    CGPoint to = [keyView convertPoint:CGPointMake(keyView.bounds.size.width/2,
                                                   keyView.bounds.size.height/2)
                                toView:kb];

    UIBezierPath *path = [UIBezierPath bezierPath];
    [path moveToPoint:from];
    [path addQuadCurveToPoint:to
                 controlPoint:CGPointMake((from.x + to.x)/2, from.y - 40)];

    gWandLayer.path = path.CGPath;
    gWandLayer.strokeEnd = 0;
    CABasicAnimation *draw = [CABasicAnimation animationWithKeyPath:@"strokeEnd"];
    draw.fromValue = @0;
    draw.toValue = @1;
    draw.duration = 0.18;
    draw.fillMode = kCAFillModeForwards;
    draw.removedOnCompletion = NO;
    [gWandLayer addAnimation:draw forKey:nil];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)),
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
           withAttributes:@{NSFontAttributeName:[UIFont systemFontOfSize:26]}];
    }];
}

static void KBStartEmojiRain(UIView *keyView) {
    UIView *kb = keyView.window;
    if (!kb || gEmojiEmitter) return;

    CAEmitterLayer *emit = [CAEmitterLayer layer];
    emit.frame = kb.bounds;
    emit.emitterShape = kCAEmitterLayerLine;
    emit.emitterPosition = CGPointMake(kb.bounds.size.width/2, kb.bounds.size.height);
    emit.emitterSize = CGSizeMake(kb.bounds.size.width, 1);

    NSMutableArray *cells = [NSMutableArray array];
    NSArray *emojis = @[@"😀",@"😻",@"👍",@"🎉",@"🌈",@"⭐",@"🍀",@"💎"];
    for (NSString *e in emojis) {
        CAEmitterCell *cell = [CAEmitterCell emitterCell];
        cell.contents = (id)KBImageFromEmoji(e).CGImage;
        cell.birthRate = 2.0;
        cell.lifetime = 2.5;
        cell.velocity = 90;
        cell.velocityRange = 40;
        cell.emissionLongitude = -M_PI/2;
        cell.emissionRange = M_PI/3;
        cell.scale = 0.55;
        cell.scaleRange = 0.25;
        cell.spin = 2.0;
        cell.alphaSpeed = -0.35;
        [cells addObject:cell];
    }
    emit.emitterCells = cells;
    [kb.layer addSublayer:emit];
    gEmojiEmitter = emit;

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [gEmojiEmitter removeFromSuperlayer];
        gEmojiEmitter = nil;
    });
}

#pragma mark - Hook 入口（实机确认的方法）

// 实机验证：iOS 16.2 上 touchesEnded 不触发，touchesBegan 每次按键触发
@interface UIKBKeyView : UIView
- (void)touchesBegan:(NSSet *)touches withEvent:(UIEvent *)event;
@end

%hook UIKBKeyView

- (void)touchesBegan:(NSSet *)touches withEvent:(UIEvent *)event {
    %orig;
    NSLog(@"%@ key frame=%@", kAnimPrefix, NSStringFromCGRect(self.frame));

    KBShowHighlight(self);    // 效果 1：彩色高亮
    KBWaveWand(self);         // 效果 2：猫 + 魔法棒（无素材时自动跳过）
    KBStartEmojiRain(self);   // 效果 3：emoji 飘落
}

%end

%ctor {
    NSLog(@"%@ animation module loaded", kAnimPrefix);
}
