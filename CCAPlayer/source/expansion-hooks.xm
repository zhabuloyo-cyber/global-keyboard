%group CCAPlayerExpansionHooks
%hook CCUIModularControlCenterOverlayViewController
- (void)moduleCollectionViewController:(id)collection willOpenExpandedModule:(id)module {
    CCALogTransition(@"callback-open-entry",module,gCCATransition);
    ++gCCAGeneration;
    CCACleanupTransition(gCCATransition); gCCATransition=nil;
    gCCAPhase=@"opening";
    gCCAExpandedModuleOpen=YES;
    gCCAExpandedModuleIdentifier=CCAExpansionIsMedia(module) ? kCCAMediaID : nil;
    if (CCAExpansionIsMedia(module)) {
        CCAPlayerTransition *t=[CCAPlayerTransition new]; t.generation=gCCAGeneration; t.source=module; t.overlay=(UIViewController *)self;
        t.module=CCACompactMediaControllerForSource(module); t.media=CCAFindMediaController(t.module); gCCATransition=t; t.outer=CCAResolveMediaOuter(module,t); t.outerCompactSize=t.outer ? t.outer.view.bounds.size : t.module.view.bounds.size;
        CCASaveMaterialVisibility(t);
        CCAApplyMediaOuterContract(t.outer,t,@"opening-before-capture");
        gCCAShellSourceToken=[CCAShellSourceToken new]; gCCAShellSourceToken.source=module; gCCAShellSourceToken.module=t.module; gCCAShellSourceToken.owner=t.media; gCCAShellSourceToken.generation=t.generation; gCCAShellSourceToken.moduleIdentifier=kCCAMediaID;
        CCAPlayerLog(@"shell",[NSString stringWithFormat:@"source-token-create gen=%lu source=%p owner=%@ module=%@ moduleIdentity=%@ reason=active-transition-owner",(unsigned long)t.generation,(__bridge void *)module,CCAObjectInfo(t.media),CCAObjectInfo(t.module),gCCAShellSourceToken.moduleIdentifier]);
        CCALogTransition(@"source-resolved",module,t);
        CCACaptureCompactMediaSnapshot(t);
        id npController=CCASafeValue(t.media,@"nowPlayingViewController");
        UIView *npView=CCASafeValue(npController,@"view");
        if ([npView isKindOfClass:NSClassFromString(@"MRUNowPlayingView")]) CCARestoreMusicCorners(npView);
        else CCAPlayerLog(@"shell",@"reason=skip-unresolved-nowplaying-before-expansion backgroundWrite=0");
    }
    %orig;
    gCCAPhase=@"expanded";
    CCALogTransition(@"callback-open-exit",module,gCCATransition);
}
- (void)moduleCollectionViewController:(id)collection didCloseExpandedModule:(id)module {
    CCAPlayerTransition *t=gCCATransition;
    CCALogTransition(@"callback-did-close-entry",module,t);
    BOOL matches=CCAMatches(t,module) && t.overlay==(UIViewController *)self;
    %orig;
    if (matches && t.outer) CCAApplyMediaOuterContract(t.outer,t,@"did-close-after-native");
    if (matches && t==gCCATransition && t.generation==gCCAGeneration && [gCCAPhase isEqual:@"closing"]) {
        gCCAExpandedModuleOpen=NO; gCCAExpandedModuleIdentifier=nil; gCCAPhase=@"settling";
        dispatch_async(dispatch_get_main_queue(),^{
            CCARestorePlayerAfterExpansion(t,YES);
            UIView *content=t.module.view.superview ?: t.module.view;
            [content setNeedsLayout]; [content layoutIfNeeded];
            CCARestoreMaterialVisibility(t,@"did-close-content-layout");
        });
    } else {
        CCAPlayerLog(@"skip",@"operation=did-close reason=source-overlay-generation-or-phase-mismatch");
        if (!t && !CCAExpansionIsMedia(module)) { gCCAExpandedModuleOpen=NO; gCCAExpandedModuleIdentifier=nil; gCCAPhase=@"idle"; }
    }
}
%end
%end
%group CCAPlayerCollectionExpansionHooks
%hook CCUIModuleCollectionViewController
- (void)contentModuleContainerViewController:(id)container willCloseExpandedModule:(id)module {
    CCAPlayerTransition *t=gCCATransition;
    CCALogTransition(@"callback-will-close-entry",module,t);
    UIViewController *owner=(UIViewController *)self;
    for (NSUInteger depth=0; owner && owner!=t.overlay && depth<32; depth++) owner=owner.parentViewController;
    BOOL matches=CCAMatches(t,module) && owner==t.overlay && t && [gCCAPhase isEqual:@"expanded"];
    if (matches) {
        t.outer=CCAResolveMediaOuter(container,t);
        CCAPlayerLog(@"outer-resolve",[NSString stringWithFormat:@"stage=will-close passed=%@ resolved=%@ module=%@ source=%@ outerView={%@} content=%@",CCAObjectInfo(container),CCAObjectInfo(t.outer),CCAObjectInfo(t.module),CCAObjectInfo(t.source),CCAViewInfo(t.outer.viewIfLoaded),CCAObjectInfo(CCAOuterContentView(t.outer))]);
        CCAApplyMediaOuterContract(t.outer,t,@"will-close-transition-before-restore");
        gCCAPhase=@"closing";
        CCAApplyMediaOuterContract(t.outer,t,@"will-close-compact-before-restore");
        CCABeginDismissalProxy(t);
        CCARestorePlayerAfterExpansion(t,NO);
        CCAAttachCompactSnapshot(t);
    } else CCAPlayerLog(@"skip",@"operation=will-close reason=source-overlay-or-phase-mismatch");
    %orig;
    if (matches && CCACurrent(t,@"closing",@"fade-expanded")) {
        UIView *content=t.module.view.superview ?: t.module.view;
        [content setNeedsLayout]; [content layoutIfNeeded];
        CCARestoreMaterialVisibility(t,@"native-close-content-layout");
        CCAApplyMediaOuterContract(t.outer,t,@"will-close-after-native");
        CCAFadeExpandedSnapshot(t);
    }
}
%end
%end

%group CCAPlayerOuterLayoutHooks
%hook CCUIContentModuleContainerViewController
- (void)viewDidLayoutSubviews {
    %orig;
    CCAPlayerTransition *t=gCCATransition;
    if (t && t.outer==(UIViewController *)self && CCAOuterIsMediaOwned((UIViewController *)self,t) && ([gCCAPhase isEqual:@"expanded"] || [gCCAPhase isEqual:@"closing"] || [gCCAPhase isEqual:@"settling"])) CCAApplyMediaOuterContract((UIViewController *)self,t,@"viewDidLayoutSubviews");
}
%end
%end
