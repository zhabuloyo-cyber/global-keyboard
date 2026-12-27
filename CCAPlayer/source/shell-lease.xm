// Scoped to the actual now-playing owner. No background/material hooks.
@interface CCAMediaShellLease : NSObject {
@public
    CCAStateLease<bool> clips;
    CCAStateLease<double> radius;
    CCAStateLease<bool> mask;
    CCAStateLease<unsigned> curve;
}
@property(nonatomic) uint64_t generation;
@property(nonatomic, weak) UIView *wrapper;
@property(nonatomic, weak) UIView *artwork;
@property(nonatomic,strong) NSHashTable *nativeOverrideTargets;
@end
@implementation CCAMediaShellLease
@end
static const void *kCCAShellLeaseKey = &kCCAShellLeaseKey;
static CCAMediaShellLease *CCAShellLease(UIView *view, BOOL create) {
    CCAMediaShellLease *lease = objc_getAssociatedObject(view,kCCAShellLeaseKey);
    if (!lease && create) {
        lease = [CCAMediaShellLease new];
        objc_setAssociatedObject(view,kCCAShellLeaseKey,lease,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return lease;
}
static unsigned CCACurveValue(CALayer *layer) {
    if ([layer.cornerCurve isEqualToString:kCACornerCurveCircular]) return 1;
    if ([layer.cornerCurve isEqualToString:kCACornerCurveContinuous]) return 2;
    return 0; // Unknown native curve: never acquire or replace it.
}
static void CCAShellLog(UIView *np, CCAMediaShellLease *lease, NSString *reason) {
    UIView *wrapper = CCAMediaAncestorOfClass(np,@"MRUControlCenterView");
    CCAPlayerLog(@"shell",[NSString stringWithFormat:@"gen=%llu reason=%@ wrapper=%d ownerMatch=%d npBounds=%@ wrapperBounds=%@ radius=%.3f clips=%d mask=%d owned=%d/%d/%d/%d playerArtworkFieldsOnly=1",(unsigned long long)lease.generation,reason,wrapper!=nil,wrapper==lease.wrapper,NSStringFromCGRect(np.bounds),wrapper ? NSStringFromCGRect(wrapper.bounds) : @"none",np.layer.cornerRadius,np.clipsToBounds,np.layer.masksToBounds,lease->clips.owned,lease->radius.owned,lease->mask.owned,lease->curve.owned]);
}
static void CCARestoreMaterial(UIView *np, uint64_t token);
static uint64_t CCARestoreMusicCorners(UIView *np) {
    CCAMediaShellLease *lease = CCAShellLease(np,NO);
    if (!lease) return 0;
    uint64_t token = lease.generation;
    CCARestoreMaterial(np,token);
    bool b = false; double d = 0; unsigned c = 0;
    BOOL overwritten = lease->clips.owned && np.clipsToBounds != lease->clips.writtenValue;
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    if (lease->clips.release(np.clipsToBounds,token,b)) np.clipsToBounds=b;
    UIView *artwork = lease.artwork;
    if (artwork) {
        overwritten |= (lease->radius.owned && artwork.layer.cornerRadius != lease->radius.writtenValue) ||
            (lease->mask.owned && artwork.layer.masksToBounds != lease->mask.writtenValue) ||
            (lease->curve.owned && CCACurveValue(artwork.layer) != lease->curve.writtenValue);
        if (lease->radius.release(artwork.layer.cornerRadius,token,d)) artwork.layer.cornerRadius=d;
        if (lease->mask.release(artwork.layer.masksToBounds,token,b)) artwork.layer.masksToBounds=b;
        if (lease->curve.release(CCACurveValue(artwork.layer),token,c)) artwork.layer.cornerCurve=c==2 ? kCACornerCurveContinuous : kCACornerCurveCircular;
    } else {
        lease->radius.owned=false; lease->mask.owned=false; lease->curve.owned=false;
    }
    [CATransaction commit];
    ++lease.generation;
    CCAShellLog(np,lease,overwritten ? @"native-overwrite-preserved" : @"restore-before-native-layout");
    return lease.generation;
}
static void CCAApplyCompactMusicCorners(UIView *np) {
    CCAMediaShellLease *lease=CCAShellLease(np,YES);
    if (!CCAMediaViewInsideControlCenterTile(np)) {
        CCAShellLog(np,lease,@"skip-native-expanded-or-outside-tile"); return;
    }
    UIView *wrapper=CCAMediaAncestorOfClass(np,@"MRUControlCenterView");
    if (!wrapper) { CCAShellLog(np,lease,@"skip-unresolved-wrapper"); return; }
    lease.wrapper=wrapper;
    if (lease->clips.acquire(np.clipsToBounds,true,lease.generation)) np.clipsToBounds=YES;
    CCAShellLog(np,lease,@"compact-player-clips-material-resolved-separately");
}
static void CCAApplyArtworkCorners(UIView *np, UIView *artwork, CGFloat requestedRadius) {
    CCAMediaShellLease *lease=CCAShellLease(np,YES);
    if (lease.artwork && lease.artwork!=artwork) return;
    lease.artwork=artwork;
    if (lease->radius.acquire(artwork.layer.cornerRadius,requestedRadius,lease.generation)) artwork.layer.cornerRadius=requestedRadius;
    unsigned current=CCACurveValue(artwork.layer);
    if (current && lease->curve.acquire(current,2,lease.generation)) artwork.layer.cornerCurve=kCACornerCurveContinuous;
    if (lease->mask.acquire(artwork.layer.masksToBounds,true,lease.generation)) artwork.layer.masksToBounds=YES;
}
