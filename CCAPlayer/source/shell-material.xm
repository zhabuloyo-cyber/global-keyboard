// 0.3.10 0x5776c sibling relation; 0x56654 conditional layer restore.
// Source ownership is supplied by the active transition token, never a weak registry.
static void CCARegisterShellSource(id source) {
    // Keep the collection hook harmless; layout-size source propagation is intentionally ignored.
    (void)source;
}
@interface CCAMaterialLease : NSObject {
@public
    CCAStateLease<double> radius;
    CCAStateLease<bool> clips;
    CCAStateLease<unsigned> curve;
}
@property(nonatomic,weak) id source;
@property(nonatomic,weak) UIViewController *controller;
@property(nonatomic,weak) UIView *player;
@property(nonatomic,weak) UIView *target;
@property(nonatomic,weak) UIView *parent;
@property(nonatomic,weak) UIWindow *window;
@property(nonatomic) uint64_t generation;
@property(nonatomic) BOOL compact;
@end
@implementation CCAMaterialLease
@end
static const void *kCCAMaterialLeaseKey=&kCCAMaterialLeaseKey;
static void CCAMaterialLog(NSString *event, UIView *np, UIView *v, id source, uint64_t generation, NSString *reason) {
    CCAPlayerLog(@"shell",[NSString stringWithFormat:@"event=%@ gen=%llu source=%p player=%p class=%@ address=%p parent=%p frame=%@ bounds=%@ window=%p radius=%.3f clips=%d curve=%@ nativeMask=%p maskClass=%@ reason=%@",event,(unsigned long long)generation,(__bridge void *)source,(__bridge void *)np,NSStringFromClass(v.class),(__bridge void *)v,(__bridge void *)v.superview,NSStringFromCGRect(v.frame),NSStringFromCGRect(v.bounds),(__bridge void *)v.window,v.layer.cornerRadius,v.layer.masksToBounds,v.layer.cornerCurve,(__bridge void *)v.layer.mask,NSStringFromClass(v.layer.mask.class),reason]);
}
static void CCARestoreMaterial(UIView *np, uint64_t token) {
    CCAMaterialLease *s=objc_getAssociatedObject(np,kCCAMaterialLeaseKey);
    if (!s || s.generation!=token) return;
    UIView *v=s.target;
    if (v) {
        double r=0; bool b=false; unsigned c=0;
        BOOL overwritten=(s->radius.owned && v.layer.cornerRadius!=s->radius.writtenValue) ||
            (s->clips.owned && v.layer.masksToBounds!=s->clips.writtenValue) ||
            (s->curve.owned && CCACurveValue(v.layer)!=s->curve.writtenValue);
        if (overwritten) {
            CCAMediaShellLease *owner=CCAShellLease(np,NO);
            if (!owner.nativeOverrideTargets) owner.nativeOverrideTargets=[NSHashTable weakObjectsHashTable];
            [owner.nativeOverrideTargets addObject:v];
        }
        [CATransaction begin]; [CATransaction setDisableActions:YES];
        if (s->radius.release(v.layer.cornerRadius,token,r)) v.layer.cornerRadius=r;
        if (s->clips.release(v.layer.masksToBounds,token,b)) v.layer.masksToBounds=b;
        if (s->curve.release(CCACurveValue(v.layer),token,c)) v.layer.cornerCurve=c==2 ? kCACornerCurveContinuous : kCACornerCurveCircular;
        [CATransaction commit];
        CCAMaterialLog(@"restore",np,v,s.source,token,overwritten ? @"native-overwrite-preserved-abandon" : @"saved-native-values");
    }
    objc_setAssociatedObject(np,kCCAMaterialLeaseKey,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
static UIViewController *CCAShellControllerForPlayer(id source, UIView *np) {
    if (!CCAExpansionIsMedia(source)) return nil;
    NSMutableArray *queue=[NSMutableArray array];
    for (id o in CCASourceGraph(source)) if ([o isKindOfClass:UIViewController.class] && ![queue containsObject:o]) [queue addObject:o];
    UIViewController *found=nil; NSUInteger matches=0;
    for (NSUInteger i=0;i<queue.count && i<64;i++) {
        UIViewController *c=queue[i];
        if ([NSStringFromClass(c.class) isEqual:@"MRUControlCenterViewController"]) {
            id npc=CCASafeValue(c,@"nowPlayingViewController");
            UIView *actual=CCASafeValue(c,@"nowPlayingView");
            if (!actual && [npc isKindOfClass:UIViewController.class]) actual=[npc viewIfLoaded];
            UIView *wrapper=CCAMediaAncestorOfClass(np,@"MRUControlCenterView");
            if (actual==np && wrapper && [c viewIfLoaded]==wrapper && np.window && wrapper.window==np.window) { found=c; ++matches; }
        }
        for (UIViewController *child in c.childViewControllers) if (queue.count<64 && ![queue containsObject:child]) [queue addObject:child];
    }
    return matches==1 ? found : nil;
}
static void CCAApplyNativeShellCorners(UIView *np) {
    CCAMediaShellLease *owner=CCAShellLease(np,YES);
    if (!gCCAEnabled || !np.superview || !np.window) { CCARestoreMaterial(np,owner.generation); return; }
    CCAShellSourceToken *token=gCCAShellSourceToken;
    id source=nil; UIViewController *controller=nil; NSUInteger owners=0;
    NSString *tokenReason=nil;
    if (CCAShellTokenIsActive(token) && token.generation==gCCAGeneration && token.moduleIdentifier.length &&
        [token.moduleIdentifier isEqualToString:kCCAMediaID] && token.module &&
        (!token.source || CCACompactMediaControllerForSource(token.source)==token.module)) {
        UIViewController *resolved=token.source ? CCAShellControllerForPlayer(token.source,np) : token.owner;
        id actual=CCASafeValue(resolved,@"nowPlayingView");
        if (!actual) { id npc=CCASafeValue(resolved,@"nowPlayingViewController"); if ([npc isKindOfClass:UIViewController.class]) actual=[npc viewIfLoaded]; }
        UIView *wrapper=CCAMediaAncestorOfClass(np,@"MRUControlCenterView");
        if (resolved && resolved==token.owner && actual==np && wrapper && [resolved viewIfLoaded]==wrapper) {
            source=token.source; controller=resolved; owners=1; tokenReason=token.source ? @"source-token-owner-match" : @"source-token-owner-match-source-empty-active-owner";
        } else tokenReason=@"source-token-owner-mismatch";
    } else tokenReason=token ? @"source-token-expired-or-module-mismatch" : @"source-token-missing";
    CCAShellTokenFacts tokenFacts={CCAShellTokenIsActive(token),token && token.generation==gCCAGeneration,token && [token.moduleIdentifier isEqualToString:kCCAMediaID],owners==1,token.source!=nil,source==token.source};
    const char *tokenRejection=CCAShellTokenRejection(tokenFacts);
    if (tokenRejection) owners=0;
    CCAPlayerLog(@"shell",[NSString stringWithFormat:@"source-token gen=%lu token=%p source=%p owner=%@ module=%@ ownerMatch=%d reason=%@",(unsigned long)token.generation,(__bridge void *)token,(__bridge void *)token.source,CCAObjectInfo(token.owner),CCAObjectInfo(token.module),owners==1,tokenRejection ? [NSString stringWithUTF8String:tokenRejection] : tokenReason]);
    BOOL compact=CCAMediaViewInsideControlCenterTile(np);
    CCAMaterialLease *previous=objc_getAssociatedObject(np,kCCAMaterialLeaseKey);
    if (previous && (previous.source!=source || previous.controller!=controller || previous.parent!=np.superview || previous.window!=np.window || previous.compact!=compact)) CCARestoreMaterial(np,owner.generation);
    NSMutableArray<UIView *> *accepted=[NSMutableArray array];
    for (UIView *v in np.superview.subviews) {
        CCAShellCandidateFacts facts={NSStringFromClass(v.class).UTF8String,v!=np,v.superview==np.superview,CGRectEqualToRect(v.frame,np.frame),CGSizeEqualToSize(v.bounds.size,np.bounds.size),owners==1,v.window!=nil && v.window==np.window};
        const char *rejection=CCAShellCandidateRejection(facts);
        CCAMaterialLog(@"candidate",np,v,source,owner.generation,rejection ? [NSString stringWithUTF8String:rejection] : @"accept-geometric-source-match");
        if (!rejection) [accepted addObject:v];
    }
    if (!CCAShellUniqueCandidate(accepted.count)) {
        CCARestoreMaterial(np,owner.generation);
        CCAMaterialLog(@"skip",np,np,source,owner.generation,@"candidate-not-unique-or-owner-unresolved"); return;
    }
    UIView *v=accepted.firstObject;
    if ([owner.nativeOverrideTargets containsObject:v]) {
        CCAMaterialLog(@"skip",np,v,source,owner.generation,@"native-overwrite-target-abandoned"); return;
    }
    previous=objc_getAssociatedObject(np,kCCAMaterialLeaseKey);
    if (previous && previous.target!=v) { CCARestoreMaterial(np,owner.generation); previous=nil; }
    if (previous) return; // Never reacquire an overwritten property in this layout generation.
    // Radius provenance: current native player model, after pre-layout release and %orig.
    // No configuration guess, artwork radius, or copied 28-point default.
    double requested=np.layer.cornerRadius;
    UIView *wrapper=CCAMediaAncestorOfClass(np,@"MRUControlCenterView");
    if (!CCAShellValidatedNativeRadius(requested,np.bounds.size.width,np.bounds.size.height) || np.layer.mask || v.layer.mask || wrapper.layer.mask) {
        CCAMaterialLog(@"skip",np,v,source,owner.generation,@"invalid-native-player-radius-or-native-mask-conflict"); return;
    }
    CCAMaterialLease *s=[CCAMaterialLease new]; s.source=source; s.controller=controller; s.player=np; s.target=v; s.parent=np.superview; s.window=np.window; s.generation=owner.generation; s.compact=compact;
    objc_setAssociatedObject(np,kCCAMaterialLeaseKey,s,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    CCAMaterialLog(@"attach",np,v,source,s.generation,compact ? @"compact-native-player-radius" : @"expanded-native-player-radius");
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    BOOL wrote=NO;
    if (s->radius.acquire(v.layer.cornerRadius,requested,s.generation)) { v.layer.cornerRadius=requested; wrote=YES; }
    if (s->clips.acquire(v.layer.masksToBounds,true,s.generation)) { v.layer.masksToBounds=YES; wrote=YES; }
    unsigned nativeCurve=CCACurveValue(v.layer), requestedCurve=CCACurveValue(np.layer);
    if (nativeCurve && requestedCurve && s->curve.acquire(nativeCurve,requestedCurve,s.generation)) { v.layer.cornerCurve=requestedCurve==2 ? kCACornerCurveContinuous : kCACornerCurveCircular; wrote=YES; }
    [CATransaction commit];
    CCAMaterialLog(wrote ? @"write" : @"skip",np,v,source,s.generation,wrote ? @"leased-model-fields" : @"already-native-no-owned-fields");
}
