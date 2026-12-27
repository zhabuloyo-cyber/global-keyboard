// Original coordinator contracts: 7377-7477; only source-owned media containers.
static BOOL CCAOuterClass(id o) {
    Class cls=NSClassFromString(@"CCUIContentModuleContainerViewController");
    return cls && [o isKindOfClass:cls];
}
static NSString *CCAOuterModuleIdentifier(id object) {
    for (NSString *key in @[@"moduleIdentifier", @"_moduleIdentifier"]) {
        @try {
            id value=[object valueForKey:key];
            if ([value isKindOfClass:NSString.class] && [value length]) return value;
        } @catch (__unused NSException *e) {}
    }
    @try {
        id module=[object valueForKey:@"module"];
        id context=[module valueForKey:@"contentModuleContext"];
        id value=[context valueForKey:@"moduleIdentifier"];
        if ([value isKindOfClass:NSString.class] && [value length]) return value;
    } @catch (__unused NSException *e) {}
    return nil;
}
static BOOL CCAOuterMatchesMediaModule(UIViewController *outer, CCAPlayerTransition *t) {
    if (!outer || !t || !t.module) return NO;
    @try { if ([outer valueForKey:@"module"]==t.module || [outer valueForKey:@"contentModule"]==t.module) return YES; } @catch (__unused NSException *e) {}
    NSString *left=CCAOuterModuleIdentifier(outer), *right=CCAOuterModuleIdentifier(t.module);
    return left.length && right.length && [left isEqualToString:right];
}
static BOOL CCAOuterIsMediaOwned(UIViewController *outer, CCAPlayerTransition *t) {
    if (!gCCAEnabled || !CCAOuterClass(outer) || !t || t.disposed || t!=gCCATransition || t.generation!=gCCAGeneration || !CCAExpansionIsMedia(t.source) || !t.media || CCAFindMediaController(t.module)!=t.media) return NO;
    // The native close callback may pass a detached container. The product
    // matches that object by module identity/identifier before parent walking.
    if (CCAOuterMatchesMediaModule(outer,t)) return YES;
    if (CCAFindMediaController(outer)==t.media) return YES;
    NSArray *sourceGraph=CCASourceGraph(t.source), *outerGraph=CCASourceGraph(outer);
    for (id o in outerGraph) if (o!=outer && [sourceGraph indexOfObjectIdenticalTo:o]!=NSNotFound) return YES;
    return NO;
}
static UIViewController *CCAResolveMediaOuter(id passed, CCAPlayerTransition *t) {
    if (CCAOuterIsMediaOwned(passed,t)) return passed;
    // Product-compatible lookup: the close callback may hand us a detached
    // controller, while the live container is still indexed by the overlay.
    NSMutableArray *queue=[NSMutableArray array];
    if (t.overlay) [queue addObject:t.overlay];
    for (NSUInteger i=0;i<queue.count && i<128;i++) {
        id candidate=queue[i];
        if ([candidate isKindOfClass:UIViewController.class] && CCAOuterIsMediaOwned(candidate,t)) return candidate;
        @try { [queue addObjectsFromArray:[candidate childViewControllers] ?: @[]]; } @catch (__unused NSException *e) {}
    }
    for (id o in CCASourceGraph(t.source)) {
        if (![o isKindOfClass:UIViewController.class]) continue;
        UIViewController *p=o;
        for (NSUInteger i=0;p && i<32;i++,p=p.parentViewController) if (CCAOuterIsMediaOwned(p,t)) return p;
    }
    return nil;
}
static UIView *CCAOuterContentView(UIViewController *outer) {
    if (!outer) return nil;
    Class cls=NSClassFromString(@"CCUIContentModuleContentContainerView");
    for (NSString *key in @[@"contentContainerView", @"containerView", @"_containerView", @"_contentContainerView"]) {
        @try {
            id value=[outer valueForKey:key];
            if ([value isKindOfClass:UIView.class] && (!cls || [value isKindOfClass:cls])) return value;
        } @catch (__unused NSException *e) {}
    }
    UIView *root=outer.viewIfLoaded;
    if (!root || !cls) return nil;
    for (UIView *p=root;p && p!=root.window;p=p.superview) if ([p isKindOfClass:cls]) return p;
    NSMutableArray *q=[NSMutableArray arrayWithObject:root]; UIView *found=nil;
    for (NSUInteger i=0;i<q.count && i<128;i++) {
        UIView *v=q[i];
        if ([v isKindOfClass:cls]) { if (found && found!=v) return nil; found=v; }
        for (UIView *s in v.subviews) if (q.count<128) [q addObject:s];
    }
    return found;
}
static NSArray *CCAOuterBackingViews(UIView *content) {
    if (!content) return @[];
    NSMutableArray *result=[NSMutableArray arrayWithObject:content];
    for (NSString *key in @[@"_materialView", @"_backgroundMaterialView", @"_backgroundView", @"_backgroundContentView", @"_elasticBackgroundContentView"]) {
        @try {
            id value=[content valueForKey:key];
            if ([value isKindOfClass:UIView.class] && [result indexOfObjectIdenticalTo:value]==NSNotFound) [result addObject:value];
        } @catch (__unused NSException *e) {}
    }
    return result;
}
static void CCAOuterWriteScalar(UIView *v, const char *name, CGFloat value) {
    Ivar ivar=v ? class_getInstanceVariable(v.class,name) : NULL;
    const char *type=ivar ? ivar_getTypeEncoding(ivar) : NULL;
    NSUInteger size=0; ptrdiff_t offset=ivar ? ivar_getOffset(ivar) : -1;
    if (type && (strcmp(type,"d")==0 || strcmp(type,"f")==0)) NSGetSizeAndAlignment(type,&size,NULL);
    BOOL safe=type && cca_outer::scalarSlot(type[0],size,offset,class_getInstanceSize(v.class));
    if (safe) {
        unsigned char *slot=(unsigned char *)(__bridge void *)v+offset;
        if (type[0]=='d') { double x=value; memcpy(slot,&x,sizeof(x)); }
        else if (type[0]=='f') { float x=value; memcpy(slot,&x,sizeof(x)); }
    }
    CCAPlayerLog(@"outer-ivar",[NSString stringWithFormat:@"object=%@ field=%s type=%s size=%lu offset=%ld write=%d value=%.3f reason=%@",CCAObjectInfo(v),name,type ?: "missing",(unsigned long)size,(long)offset,safe,value,safe ? @"validated-d-or-f" : @"missing-or-unsupported-slot"]);
}
static NSString *CCAOuterLayerInfo(UIView *v) {
    CALayer *l=v.layer, *p=l.presentationLayer;
    return [NSString stringWithFormat:@"%@ radius=%.3f mask=%d animations=%@ presentationFrame=%@ presentationBounds=%@ presentationRadius=%.3f presentationMask=%d",CCAViewInfo(v),l.cornerRadius,l.masksToBounds,l.animationKeys ?: @[],NSStringFromCGRect(p ? p.frame : l.frame),NSStringFromCGRect(p ? p.bounds : l.bounds),p ? p.cornerRadius : l.cornerRadius,p ? p.masksToBounds : l.masksToBounds];
}
static void CCALogMediaOuter(UIViewController *outer, CCAPlayerTransition *t, NSString *stage) {
    UIView *root=outer.viewIfLoaded, *content=CCAOuterContentView(outer);
    UIViewController *presented=t.overlay.presentedViewController;
    UIPresentationController *pc=presented.presentationController;
    id anchor=CCASafeValue(pc,@"anchoringViewController") ?: CCASafeValue(pc,@"_anchoringViewController");
    CCAPlayerLog(@"outer-structure",[NSString stringWithFormat:@"stage=%@ outer=%@ module=%@ context=%@ parent=%@ content=%@ root={%@} contentState={%@} presentation=%@ anchor=%@ presented=%@ presentationWrite=0",stage,CCAObjectInfo(outer),CCAObjectInfo(CCASafeValue(outer,@"module")),CCAObjectInfo(CCASafeValue(outer,@"contentModuleContext")),CCAObjectInfo(outer.parentViewController),CCAObjectInfo(content),CCAOuterLayerInfo(root),CCAOuterLayerInfo(content),CCAObjectInfo(pc),CCAObjectInfo(anchor),CCAObjectInfo(presented)]);
    // Read siblings, never assume every material is the backing plate.
    NSArray *siblings=content.superview.subviews ?: root.superview.subviews;
    NSUInteger n=0;
    for (UIView *v in siblings) if (n++<32) CCAPlayerLog(@"outer-sibling",[NSString stringWithFormat:@"stage=%@ state={%@} write=0",stage,CCAOuterLayerInfo(v)]);
}
static void CCAApplyMediaOuterContract(UIViewController *outer, CCAPlayerTransition *t, NSString *stage) {
    if (!CCAOuterIsMediaOwned(outer,t)) { CCAPlayerLog(@"outer-skip",[NSString stringWithFormat:@"stage=%@ reason=media-source-generation-or-parent-mismatch write=0",stage]); return; }
    UIView *content=CCAOuterContentView(outer);
    // The product uses the live module view's superview when the native
    // container controller is detached during the close callback.
    if (!content && t.module.view) content=t.module.view.superview;
    UIView *root=outer.viewIfLoaded ?: content;
    CCALogMediaOuter(outer,t,stage);
    if (!root || !content || CGRectIsEmpty(content.bounds)) { CCAPlayerLog(@"outer-skip",@"reason=missing-root-or-unambiguous-content write=0"); return; }
    BOOL closing=[gCCAPhase isEqual:@"closing"] || [gCCAPhase isEqual:@"settling"];
    CGFloat transitionRadius=cca_outer::radius(root.bounds.size.width,root.bounds.size.height);
    CGFloat compactRadius=cca_outer::radius(t.outerCompactSize.width,t.outerCompactSize.height);
    // No guessed expanded dimensions during closing. Capture compact bounds before opening.
    if (closing && compactRadius<=0) { CCAPlayerLog(@"outer-skip",@"reason=missing-compact-endpoint write=0"); return; }
    CGFloat r=closing ? compactRadius : transitionRadius;
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    for (UIView *backing in CCAOuterBackingViews(content)) {
        CCAOuterWriteScalar(backing,"_compactContinuousCornerRadius",r);
        if (!closing) CCAOuterWriteScalar(backing,"_expandedContinuousCornerRadius",r);
    }
    // Unlike original 2666-2685, unknown encodings are never treated as float.
    NSMutableArray *q=[NSMutableArray arrayWithArray:CCAOuterBackingViews(content)];
    if ([q indexOfObjectIdenticalTo:root]==NSNotFound) [q addObject:root];
    for (NSUInteger i=0;i<q.count && i<128;i++) {
        UIView *v=q[i]; NSString *name=NSStringFromClass(v.class);
        BOOL surface=[name containsString:@"Material"] || [name containsString:@"VisualEffect"] || [name containsString:@"Platter"] || (closing && [name containsString:@"ContentModule"]);
        BOOL sameSize=fabs(v.bounds.size.width-root.bounds.size.width)<3 && fabs(v.bounds.size.height-root.bounds.size.height)<3;
        if (v==root || (surface && (closing || sameSize))) {
            if (closing) [v.layer removeAnimationForKey:@"cornerRadius"];
            v.layer.cornerRadius=r; v.layer.cornerCurve=kCACornerCurveContinuous;
            if (v==root) v.layer.masksToBounds=YES;
            CCAPlayerLog(@"outer-write",[NSString stringWithFormat:@"stage=%@ object=%@ fields=cornerRadius,cornerCurve%@ radius=%.3f alphaWrite=0 hiddenWrite=0",stage,CCAObjectInfo(v),v==root ? @",masksToBounds" : @"",r]);
        }
        for (UIView *s in v.subviews) if (q.count<128) [q addObject:s];
    }
    [CATransaction commit];
}
