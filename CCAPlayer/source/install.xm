static BOOL gCCASizingHooksInstalled=NO;
static void CCAInstallCollectionSizingHooks(void) {
    Class cls=NSClassFromString(@"CCUIModuleCollectionViewController");
    Method size=class_getInstanceMethod(cls,NSSelectorFromString(@"moduleLayoutSizeForContentModuleContext:forOrientation:"));
    Method rect=class_getInstanceMethod(cls,NSSelectorFromString(@"layoutView:layoutRectForSubview:"));
    BOOL sizeABI=CCAFullSignature(size,@encode(CCUILayoutSize),@[@(@encode(id)),@(@encode(SEL)),@(@encode(id)),@(@encode(NSInteger))]);
    BOOL rectABI=CCAFullSignature(rect,@encode(CCUILayoutRect),@[@(@encode(id)),@(@encode(SEL)),@(@encode(id)),@(@encode(id))]);
    CCASizingProbe(@"CCUIModuleCollectionViewController",@"moduleLayoutSizeForContentModuleContext:forOrientation:",size,sizeABI);
    CCASizingProbe(@"CCUIModuleCollectionViewController",@"layoutView:layoutRectForSubview:",rect,rectABI);
    if (sizeABI && rectABI && !gCCASizingHooksInstalled) { %init(CCAPlayerSizingHooks); gCCASizingHooksInstalled=YES; }
}
static BOOL gCCAExpansionHooksInstalled=NO;
static BOOL gCCACollectionHooksInstalled=NO;
static BOOL gCCAOuterLayoutHooksInstalled=NO;
static void CCAInstallExpansionHooks(void) {
    Class outerClass=NSClassFromString(@"CCUIContentModuleContainerViewController");
    Method layoutMethod=outerClass ? class_getInstanceMethod(outerClass,@selector(viewDidLayoutSubviews)) : NULL;
    char result[32]={0}, receiver[32]={0}, selector[32]={0};
    if (layoutMethod) { method_getReturnType(layoutMethod,result,sizeof(result)); method_getArgumentType(layoutMethod,0,receiver,sizeof(receiver)); method_getArgumentType(layoutMethod,1,selector,sizeof(selector)); }
    BOOL layoutABI=layoutMethod && method_getNumberOfArguments(layoutMethod)==2 && strcmp(result,"v")==0 && strcmp(receiver,"@")==0 && strcmp(selector,":")==0;
    if (!gCCAOuterLayoutHooksInstalled && layoutABI) { %init(CCAPlayerOuterLayoutHooks); gCCAOuterLayoutHooksInstalled=YES; }
    CCAPlayerLog(@"outer-hook",[NSString stringWithFormat:@"class=%@ encoding=%s valid=%d installed=%d",NSStringFromClass(outerClass),layoutMethod ? method_getTypeEncoding(layoutMethod) : "missing",layoutABI,gCCAOuterLayoutHooksInstalled]);
    if (gCCAExpansionHooksInstalled && gCCACollectionHooksInstalled) return;
    Class overlay=NSClassFromString(@"CCUIModularControlCenterOverlayViewController");
    SEL openSel=NSSelectorFromString(@"moduleCollectionViewController:willOpenExpandedModule:");
    SEL closeSel=NSSelectorFromString(@"moduleCollectionViewController:didCloseExpandedModule:");
    BOOL overlayReady=overlay && class_getInstanceMethod(overlay,openSel) && class_getInstanceMethod(overlay,closeSel);
    if (overlayReady && !gCCAExpansionHooksInstalled) {
        %init(CCAPlayerExpansionHooks);
        gCCAExpansionHooksInstalled=YES;
    }
    Class collection=NSClassFromString(@"CCUIModuleCollectionViewController");
    SEL willCloseSel=NSSelectorFromString(@"contentModuleContainerViewController:willCloseExpandedModule:");
    BOOL collectionReady=collection && class_getInstanceMethod(collection,willCloseSel);
    if (collectionReady && !gCCACollectionHooksInstalled) {
        %init(CCAPlayerCollectionExpansionHooks);
        gCCACollectionHooksInstalled=YES;
    }
    CCAPlayerLog(@"hook-install", [NSString stringWithFormat:@"overlayClass=%d open=%d close=%d overlayInstalled=%d collectionClass=%d willClose=%d collectionInstalled=%d", !!overlay, !!(overlay&&class_getInstanceMethod(overlay,openSel)), !!(overlay&&class_getInstanceMethod(overlay,closeSel)), gCCAExpansionHooksInstalled, !!collection, !!(collection&&class_getInstanceMethod(collection,willCloseSel)), gCCACollectionHooksInstalled]);
}
%ctor {
    @autoreleasepool {
        CCALoadPrefs();
        NSOperatingSystemVersion os=NSProcessInfo.processInfo.operatingSystemVersion;
        CCAPlayerLog(@"sizing-os",[NSString stringWithFormat:@"major=%ld minor=%ld patch=%ld",(long)os.majorVersion,(long)os.minorVersion,(long)os.patchVersion]);
        CCAPlayerLog(@"ctor",[NSString stringWithFormat:@"enabled=%d",gCCAEnabled]);
        if (!gCCAEnabled) return;
        %init;
        CCAInstallArtworkPlaceholderHook(); CCAInstallModuleSettingsHook(); CCAInstallAutoSizingHooks(); CCAInstallCollectionSizingHooks();
        CCAInstallExpansionHooks();
        for (NSNumber *delay in @[@1.0,@3.0,@6.0]) dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(delay.doubleValue*NSEC_PER_SEC)),dispatch_get_main_queue(),^{ CCAInstallArtworkPlaceholderHook(); CCAInstallModuleSettingsHook(); CCAInstallAutoSizingHooks(); CCAInstallCollectionSizingHooks(); CCAInstallExpansionHooks(); });
    }
}
