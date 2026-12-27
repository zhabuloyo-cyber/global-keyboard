// Only traverse source-owned object relationships. Never select the first MRU in an overlay.
static NSArray *CCASourceGraph(id source) {
    if (!source) return @[];
    NSMutableArray *queue=[NSMutableArray arrayWithObject:source], *result=[NSMutableArray array];
    NSHashTable *seen=[NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
    for (NSUInteger i=0;i<queue.count && i<32;i++) {
        id o=queue[i]; if ([seen containsObject:o]) continue;
        [seen addObject:o]; [result addObject:o];
        for (NSString *key in @[@"contentModuleContext",@"module",@"contentModule",@"contentViewController",@"contentModuleContentViewController"]) {
            id child=CCASafeValue(o,key);
            if (child && child!=o && ![seen containsObject:child] && queue.count<32) [queue addObject:child];
        }
    }
    return result;
}
static BOOL CCAExpansionIsMedia(id source) {
    for (id o in CCASourceGraph(source)) {
        if ([NSStringFromClass([o class]) isEqual:@"MediaControlsModule"]) return YES;
        for (NSString *key in @[@"moduleIdentifier",@"identifier"]) if ([CCASafeValue(o,key) isEqual:kCCAMediaID]) return YES;
    }
    return NO;
}
static UIViewController *CCAFindMediaController(UIViewController *root) {
    if (!root) return nil;
    NSMutableArray *queue=[NSMutableArray arrayWithObject:root];
    for (NSUInteger i=0;i<queue.count && i<64;i++) {
        UIViewController *c=queue[i];
        if ([NSStringFromClass(c.class) isEqual:@"MRUControlCenterViewController"]) return c;
        for (UIViewController *child in c.childViewControllers) if (queue.count<64 && ![queue containsObject:child]) [queue addObject:child];
    }
    return nil;
}
static UIViewController *CCACompactMediaControllerForSource(id source) {
    if (!CCAExpansionIsMedia(source)) return nil;
    for (id o in CCASourceGraph(source)) {
        if (![o isKindOfClass:UIViewController.class]) continue;
        if (CCAFindMediaController(o)) return o;
    }
    return nil;
}
static UIView *CCAFindPlayerView(UIView *root) {
    if (!root) return nil;
    NSMutableArray *queue=[NSMutableArray arrayWithObject:root];
    for (NSUInteger i=0;i<queue.count && i<256;i++) {
        UIView *v=queue[i];
        if ([NSStringFromClass(v.class) isEqual:@"MRUNowPlayingView"]) return v;
        for (UIView *child in v.subviews) if (queue.count<256) [queue addObject:child];
    }
    return nil;
}
@interface CCAPlayerTransition : NSObject
@property(nonatomic) NSUInteger generation;
@property(nonatomic,strong) id source;
@property(nonatomic,weak) UIViewController *overlay;
@property(nonatomic,strong) UIViewController *module;
@property(nonatomic,strong) UIViewController *media;
@property(nonatomic,weak) UIViewController *outer;
@property(nonatomic,strong) UIView *compactSnapshot;
@property(nonatomic,strong) UIView *expandedSnapshot;
@property(nonatomic,strong) UIWindow *window;
@property(nonatomic) BOOL compactCaptured;
@property(nonatomic) BOOL compactAttached;
@property(nonatomic) BOOL hiddenByUs;
@property(nonatomic) BOOL disposed;
@property(nonatomic) BOOL expandedFinished;
@property(nonatomic) BOOL liveCommitted;
@property(nonatomic) BOOL handoffStarted;
@property(nonatomic) BOOL expandedAnimating;
@property(nonatomic) BOOL compactAnimating;
@property(nonatomic,weak) UIView *hiddenView;
@property(nonatomic) CGFloat savedAlpha;
@property(nonatomic) float savedOpacity;
@property(nonatomic,weak) UIView *captureSurface;
@property(nonatomic) CGRect captureBounds;
@property(nonatomic) CGSize outerCompactSize;
@property(nonatomic,strong) NSArray *materialVisibilitySnapshot;
@end
static NSArray *CCAMaterialVisibilityTargets(CCAPlayerTransition *t) {
    UIView *content=t.module.view.superview;
    if (!content) return @[];
    NSMutableArray *items=[NSMutableArray arrayWithObject:content];
    for (NSString *key in @[@"_materialView", @"_backgroundMaterialView", @"_backgroundView", @"_backgroundContentView", @"_elasticBackgroundContentView"]) {
        @try { id v=[content valueForKey:key]; if ([v isKindOfClass:UIView.class] && [items indexOfObjectIdenticalTo:v]==NSNotFound) [items addObject:v]; } @catch (__unused NSException *e) {}
    }
    return items;
}
static void CCASaveMaterialVisibility(CCAPlayerTransition *t) {
    NSMutableArray *saved=[NSMutableArray array];
    for (UIView *v in CCAMaterialVisibilityTargets(t)) [saved addObject:@{ @"view":v, @"alpha":@(v.alpha), @"opacity":@(v.layer.opacity), @"hidden":@(v.hidden) }];
    t.materialVisibilitySnapshot=saved;
    CCAPlayerLog(@"material-state",[NSString stringWithFormat:@"stage=save count=%lu",(unsigned long)saved.count]);
}
static void CCARestoreMaterialVisibility(CCAPlayerTransition *t, NSString *stage) {
    for (NSDictionary *entry in t.materialVisibilitySnapshot ?: @[]) {
        UIView *v=entry[@"view"]; if (![v isKindOfClass:UIView.class]) continue;
        [UIView performWithoutAnimation:^{ v.alpha=[entry[@"alpha"] floatValue]; v.layer.opacity=[entry[@"opacity"] floatValue]; v.hidden=[entry[@"hidden"] boolValue]; }];
        CCAPlayerLog(@"material-state",[NSString stringWithFormat:@"stage=%@ object=%@ alpha=%.3f opacity=%.3f hidden=%d",stage,CCAObjectInfo(v),v.alpha,v.layer.opacity,v.hidden]);
    }
}
@implementation CCAPlayerTransition
@end
static CCAPlayerTransition *gCCATransition;
static BOOL CCAShellTokenIsActive(CCAShellSourceToken *token) {
    CCAPlayerTransition *t=gCCATransition;
    return token && t && !t.disposed && token==gCCAShellSourceToken &&
        token.generation==t.generation && t.generation==gCCAGeneration &&
        token.module==t.module && token.owner==t.media &&
        CCAFindMediaController(t.module)==token.owner &&
        [token.moduleIdentifier isEqualToString:kCCAMediaID];
}
// Release only resources/visibility owned by this transition. Keep callback identity alive on fallback.
static void CCAReleaseTransitionVisuals(CCAPlayerTransition *t) {
    if (!t) return;
    for (NSString *kind in @[@"expanded",@"compact"]) {
        BOOL active=[kind isEqual:@"expanded"] ? t.expandedAnimating : t.compactAnimating;
        if (active) CCAPlayerLog(@"animation-cancel",[NSString stringWithFormat:@"taskGeneration=%lu kind=%@ finished=0 reason=cleanup",(unsigned long)t.generation,kind]);
    }
    t.expandedAnimating=NO; t.compactAnimating=NO;
    [t.compactSnapshot.layer removeAllAnimations]; [t.expandedSnapshot.layer removeAllAnimations];
    [t.compactSnapshot removeFromSuperview]; [t.expandedSnapshot removeFromSuperview];
    if (t.hiddenByUs && t.hiddenView) [UIView performWithoutAnimation:^{ t.hiddenView.alpha=t.savedAlpha; t.hiddenView.layer.opacity=t.savedOpacity; }];
    CCAPlayerLog(@"proxy-cleanup",[NSString stringWithFormat:@"generation=%lu expanded=%d compact=%d window=%d",(unsigned long)t.generation,!!t.expandedSnapshot,!!t.compactSnapshot,!!t.window]);
    t.hiddenByUs=NO; t.compactCaptured=NO; t.compactAttached=NO;
    t.compactSnapshot=nil; t.expandedSnapshot=nil; t.hiddenView=nil; t.captureSurface=nil; t.materialVisibilitySnapshot=nil;
    t.window.hidden=YES; t.window.rootViewController=nil; t.window=nil;
}
static void CCACleanupTransition(CCAPlayerTransition *t) {
    if (!t || t.disposed) return;
    t.disposed=YES;
    if (gCCAShellSourceToken.generation==t.generation && gCCAShellSourceToken.source==t.source) {
        CCAPlayerLog(@"shell",[NSString stringWithFormat:@"source-token-expire gen=%lu owner=%@ reason=transition-cleanup",(unsigned long)t.generation,CCAObjectInfo(gCCAShellSourceToken.owner)]);
        gCCAShellSourceToken=nil;
    }
    CCAReleaseTransitionVisuals(t);
}
static BOOL CCACurrent(CCAPlayerTransition *t, NSString *phase, NSString *operation) {
    BOOL valid=t && !t.disposed && t==gCCATransition && t.generation==gCCAGeneration && [gCCAPhase isEqual:phase];
    if (!valid) CCAPlayerLog(@"skip",[NSString stringWithFormat:@"operation=%@ reason=stale-generation-or-phase taskGeneration=%lu expectedPhase=%@",operation,(unsigned long)(t ? t.generation : 0),phase]);
    return valid;
}
static BOOL CCAMatches(CCAPlayerTransition *t,id source) {
    if (!t || !source) return NO;
    if (t.source==source) return YES;
    return CCACompactMediaControllerForSource(source)==t.module && t.module!=nil;
}
static void CCALogTransition(NSString *stage, id source, CCAPlayerTransition *t) {
    CCAPlayerLog(stage,[NSString stringWithFormat:@"source=%@ mediaSource=%d resolvedModule=%@ mediaController=%@ sourceMatch=%d open=%d moduleView={%@} mediaView={%@}",CCAObjectInfo(source),CCAExpansionIsMedia(source),CCAObjectInfo(t.module),CCAObjectInfo(t.media),CCAMatches(t,source),gCCAExpandedModuleOpen,CCAViewInfo(t.module.view),CCAViewInfo(t.media.view)]);
}
static void CCACaptureCompactMediaSnapshot(CCAPlayerTransition *t) {
    UIView *surface=t.module.view.superview ?: t.module.view;
    if (!surface.window || CGRectIsEmpty(surface.bounds)) { CCAPlayerLog(@"skip",@"operation=capture reason=no-window-or-empty-bounds"); return; }
    [surface layoutIfNeeded];
    UIGraphicsBeginImageContextWithOptions(surface.bounds.size,NO,UIScreen.mainScreen.scale);
    if (![surface drawViewHierarchyInRect:surface.bounds afterScreenUpdates:NO]) [surface.layer renderInContext:UIGraphicsGetCurrentContext()];
    UIImage *image=UIGraphicsGetImageFromCurrentImageContext(); UIGraphicsEndImageContext();
    UIView *snapshot=image ? [[UIImageView alloc] initWithImage:image] : [surface snapshotViewAfterScreenUpdates:NO];
    snapshot.userInteractionEnabled=NO; snapshot.layer.cornerRadius=surface.layer.cornerRadius;
    snapshot.layer.cornerCurve=kCACornerCurveContinuous; snapshot.layer.masksToBounds=YES;
    // Original capture stores only. It does not attach a proxy or hide any live view.
    t.compactSnapshot=snapshot;
    t.compactCaptured=(snapshot != nil);
    t.compactAttached=NO;
    t.captureSurface=surface; t.captureBounds=surface.bounds;
    CCAPlayerLog(@"snapshot-captured",[NSString stringWithFormat:@"stored=%d attached=0 liveHidden=0 bounds=%@ surface={%@}",!!snapshot,NSStringFromCGRect(surface.bounds),CCAViewInfo(surface)]);
}
static void CCABeginDismissalProxy(CCAPlayerTransition *t) {
    UIViewController *presented=t.overlay.presentedViewController;
    UIView *surface=presented.presentationController.containerView ?: presented.view;
    UIWindow *sourceWindow=surface.window;
    if (!sourceWindow) { CCAPlayerLog(@"skip",@"operation=dismissal-proxy reason=no-presented-window"); return; }
    UIView *snapshot=[surface snapshotViewAfterScreenUpdates:NO];
    if (!snapshot) return;
    UIWindow *window=sourceWindow.windowScene ? [[UIWindow alloc] initWithWindowScene:sourceWindow.windowScene] : [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    window.frame=UIScreen.mainScreen.bounds; window.backgroundColor=UIColor.clearColor; window.userInteractionEnabled=NO;
    window.windowLevel=MAX(UIWindowLevelAlert+100,sourceWindow.windowLevel+100);
    UIViewController *host=[UIViewController new]; host.view.backgroundColor=UIColor.clearColor;
    window.rootViewController=host; window.hidden=NO;
    snapshot.frame=[host.view convertRect:[surface convertRect:surface.bounds toView:nil] fromView:nil];
    [host.view addSubview:snapshot]; t.window=window; t.expandedSnapshot=snapshot;
    CCAPlayerLog(@"expanded-proxy-attached",CCAViewInfo(snapshot));
}
static void CCAAttachCompactSnapshot(CCAPlayerTransition *t) {
    if (!CCACurrent(t,@"closing",@"attach")) return;
    UIView *live=t.module.view;
    UIView *container=live.superview;
    NSString *reason=nil;
    if (!live || !container) reason=@"missing-live-or-container";
    else if (!t.compactCaptured || !t.compactSnapshot) reason=@"missing-compact-capture";
    else if (!t.expandedSnapshot || !t.window) reason=@"missing-expanded-proxy";
    CCAPlayerLog(@"attach-decision",[NSString stringWithFormat:@"taskGeneration=%lu decision=%@ reason=%@ captured=%d attached=%d captureBounds=%@ containerBounds=%@ sameCaptureSurface=%d",(unsigned long)t.generation,reason ? @"fallback" : @"attach",reason ?: @"ready",t.compactCaptured,t.compactAttached,NSStringFromCGRect(t.captureBounds),NSStringFromCGRect(container.bounds),container==t.captureSurface]);
    if (reason) {
        // Abort the entire snapshot path, while retaining controller restoration at did-close.
        CCAReleaseTransitionVisuals(t);
        t.expandedFinished=YES;
        CCAPlayerLog(@"snapshot-fallback",@"liveHiddenByUs=0 expandedFadeAllowed=0 compactFadeAllowed=0 proxiesReleased=1");
        return;
    }
    // Original source contract: the native reverse animator resizes this container.
    [t.compactSnapshot removeFromSuperview];
    t.compactSnapshot.frame=container.bounds;
    t.compactSnapshot.autoresizingMask=UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    t.compactSnapshot.alpha=0; [container addSubview:t.compactSnapshot];
    [container bringSubviewToFront:t.compactSnapshot];
    t.compactAttached=YES;
    t.hiddenView=live; t.savedAlpha=live.alpha; t.savedOpacity=live.layer.opacity;
    [UIView performWithoutAnimation:^{ t.hiddenView.alpha=0; t.hiddenView.layer.opacity=0; }];
    t.hiddenByUs=YES;
    CCAPlayerLog(@"compact-proxy-attached",CCAViewInfo(t.compactSnapshot));
}
static void CCATransitionAnimationLog(CCAPlayerTransition *t, NSString *stage, NSString *kind, BOOL finished) {
    CCAPlayerLog(stage,[NSString stringWithFormat:@"taskGeneration=%lu kind=%@ finished=%d",(unsigned long)t.generation,kind,finished]);
}
static void CCAFinishTransition(CCAPlayerTransition *t) {
    if (!CCACurrent(t,@"settling",@"finish")) return;
    CCACleanupTransition(t); gCCAPhase=@"idle"; CCALogTransition(@"settled",t.source,t); gCCATransition=nil;
}
static void CCATryCompactHandoff(CCAPlayerTransition *t) {
    if (!CCACurrent(t,@"settling",@"handoff") || !t.expandedFinished || !t.liveCommitted || t.handoffStarted) return;
    t.handoffStarted=YES;
    if (!t.compactAttached || !t.compactSnapshot.superview) { CCAFinishTransition(t); return; }
    t.compactAnimating=YES;
    CCATransitionAnimationLog(t,@"animation-create",@"compact",NO);
    [UIView animateWithDuration:0.14 delay:0 options:UIViewAnimationOptionBeginFromCurrentState|UIViewAnimationOptionAllowUserInteraction animations:^{
        CCATransitionAnimationLog(t,@"animation-start",@"compact",NO); t.compactSnapshot.alpha=0;
    } completion:^(BOOL finished) {
        if (!t.compactAnimating) return;
        t.compactAnimating=NO;
        CCATransitionAnimationLog(t,finished ? @"animation-complete" : @"animation-cancel",@"compact",finished);
        CCAFinishTransition(t);
    }];
}
static void CCAFadeExpandedSnapshot(CCAPlayerTransition *t) {
    if (t.disposed || t!=gCCATransition || t.generation!=gCCAGeneration || !t.compactAttached || !([gCCAPhase isEqual:@"closing"] || [gCCAPhase isEqual:@"settling"])) return;
    if (!t.expandedSnapshot) { t.expandedFinished=YES; if ([gCCAPhase isEqual:@"settling"]) CCATryCompactHandoff(t); return; }
    t.expandedAnimating=YES;
    CCATransitionAnimationLog(t,@"animation-create",@"expanded",NO);
    [UIView animateWithDuration:0.13 delay:0 options:UIViewAnimationOptionBeginFromCurrentState|UIViewAnimationOptionAllowUserInteraction animations:^{
        CCATransitionAnimationLog(t,@"animation-start",@"expanded",NO); t.expandedSnapshot.alpha=0; t.compactSnapshot.alpha=1;
    } completion:^(BOOL finished) {
        if (!t.expandedAnimating) return;
        t.expandedAnimating=NO;
        CCATransitionAnimationLog(t,finished ? @"animation-complete" : @"animation-cancel",@"expanded",finished);
        if (t.disposed || t!=gCCATransition || t.generation!=gCCAGeneration) return;
        [t.expandedSnapshot.layer removeAllAnimations]; [t.expandedSnapshot removeFromSuperview]; t.expandedSnapshot=nil;
        t.window.hidden=YES; t.window.rootViewController=nil; t.window=nil;
        t.expandedFinished=YES;
        CCAPlayerLog(@"expanded-proxy-removed",@"windowReleased=1");
        if ([gCCAPhase isEqual:@"settling"]) CCATryCompactHandoff(t);
    }];
}
static void CCARestorePlayerAfterExpansion(CCAPlayerTransition *t, BOOL custom) {
    if (!CCACurrent(t,custom ? @"settling" : @"closing",@"restore")) return;
    UIViewController *media=t.media;
    if (!media || CCAFindMediaController(t.module)!=media) {
        CCAPlayerLog(@"skip",@"operation=restore reason=controller-missing-or-replaced");
        CCACleanupTransition(t); gCCATransition=nil; gCCAPhase=@"idle";
        gCCAExpandedModuleOpen=NO; gCCAExpandedModuleIdentifier=nil; return;
    }
    SEL transition=NSSelectorFromString(@"didTransitionToExpandedContentMode:");
    SEL update=NSSelectorFromString(@"updateNowPlayingViewControllerLayout");
    if ([media respondsToSelector:transition]) ((void(*)(id,SEL,BOOL))objc_msgSend)(media,transition,NO);
    if ([media respondsToSelector:update]) ((void(*)(id,SEL))objc_msgSend)(media,update);
    id np=CCASafeValue(media,@"nowPlayingViewController");
    if (![np isKindOfClass:UIViewController.class]) np=nil;
    SEL setLayout=NSSelectorFromString(@"setLayout:");
    SEL updateLayout=NSSelectorFromString(@"updateLayout");
    if ([np respondsToSelector:setLayout]) ((void(*)(id,SEL,NSInteger))objc_msgSend)(np,setLayout,0);
    if ([np respondsToSelector:updateLayout]) ((void(*)(id,SEL))objc_msgSend)(np,updateLayout);
    [media.view setNeedsLayout]; [media.view layoutIfNeeded];
    UIView *view=CCAFindPlayerView(media.view);
    if ([view respondsToSelector:setLayout]) ((void(*)(id,SEL,NSInteger))objc_msgSend)(view,setLayout,0);
    [view setNeedsLayout]; [view layoutIfNeeded];
    if (custom && view) {
        objc_setAssociatedObject(view,kCCANowPlayingLayoutModeKey,nil,OBJC_ASSOCIATION_COPY_NONATOMIC);
        [view setNeedsLayout]; [view layoutIfNeeded]; CCAConfigureNowPlayingLayout(view);
    }
    CCAPlayerLog(@"restore",[NSString stringWithFormat:@"customRequested=%d customApplied=%d transitionInvoked=%d updateInvoked=%d setLayoutInvoked=%d npController=%@ playerView={%@} containerView={%@}",custom,custom && view!=nil,[media respondsToSelector:transition],[media respondsToSelector:update],[np respondsToSelector:setLayout],CCAObjectInfo(np),CCAViewInfo(view),CCAViewInfo(t.module.view.superview)]);
    if (custom) {
        [CATransaction begin]; [CATransaction setDisableActions:YES];
        [CATransaction setCompletionBlock:^{
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!CCACurrent(t,@"settling",@"live-commit")) return;
                t.liveCommitted=YES; CCAPlayerLog(@"live-committed",CCAViewInfo(t.module.view));
                CCATryCompactHandoff(t);
            });
        }];
        [UIView performWithoutAnimation:^{
            [t.module.view setNeedsLayout]; [t.module.view layoutIfNeeded];
            if (t.hiddenByUs && t.hiddenView) { t.hiddenView.alpha=t.savedAlpha; t.hiddenView.layer.opacity=t.savedOpacity; }
        }];
        t.hiddenByUs=NO;
        CCAPlayerLog(@"live-restored",CCAMaterialInfo(t.module.view));
        [CATransaction commit];
    }
}
