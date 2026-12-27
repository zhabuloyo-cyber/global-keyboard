// Only MRUNowPlayingView._artworkView of class MRUArtworkView is eligible.
// No artwork/image replacement and no descendant UIImageView hiding.
static const void *kCCAPlaceholderSaved=&kCCAPlaceholderSaved;
static const void *kCCAPlaceholderDiagnostic=&kCCAPlaceholderDiagnostic;
static void (*gCCAArtworkSetPlaceholder)(id,SEL,BOOL);
static BOOL CCAOwnsArtwork(UIView *artwork) {
    Class cls=NSClassFromString(@"MRUArtworkView");
    UIView *np=CCAMediaAncestorOfClass(artwork,@"MRUNowPlayingView");
    return cls && [artwork isKindOfClass:cls] && np && CCAIvarView(np,"_artworkView")==artwork && CCAMediaViewInsideControlCenterTile(np);
}
static BOOL CCAPlaceholderABI(Class cls) {
    Method get=class_getInstanceMethod(cls,NSSelectorFromString(@"showPlaceholder"));
    Method set=class_getInstanceMethod(cls,NSSelectorFromString(@"setShowPlaceholder:"));
    if (!get || !set) return NO;
    NSMethodSignature *g=[NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(get)];
    NSMethodSignature *s=[NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(set)];
    return g.numberOfArguments==2 && !strcmp(g.methodReturnType,@encode(BOOL)) &&
        !strcmp([g getArgumentTypeAtIndex:0],@encode(id)) && !strcmp([g getArgumentTypeAtIndex:1],@encode(SEL)) &&
        s.numberOfArguments==3 && !strcmp(s.methodReturnType,@encode(void)) &&
        !strcmp([s getArgumentTypeAtIndex:0],@encode(id)) && !strcmp([s getArgumentTypeAtIndex:1],@encode(SEL)) &&
        !strcmp([s getArgumentTypeAtIndex:2],@encode(BOOL));
}
static void CCAControlArtworkPlaceholder(UIView *artwork,BOOL compact) {
    if (!artwork) return;
    Class cls=NSClassFromString(@"MRUArtworkView");
    BOOL available=cls && [artwork isKindOfClass:cls] && gCCAArtworkSetPlaceholder && CCAPlaceholderABI(artwork.class);
    NSNumber *saved=objc_getAssociatedObject(artwork,kCCAPlaceholderSaved);
    if (available && compact && CCAOwnsArtwork(artwork)) {
        if (!saved) {
            BOOL value=((BOOL(*)(id,SEL))objc_msgSend)(artwork,NSSelectorFromString(@"showPlaceholder"));
            objc_setAssociatedObject(artwork,kCCAPlaceholderSaved,@(value),OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        gCCAArtworkSetPlaceholder(artwork,NSSelectorFromString(@"setShowPlaceholder:"),NO);
    } else if (available && saved) {
        objc_setAssociatedObject(artwork,kCCAPlaceholderSaved,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        gCCAArtworkSetPlaceholder(artwork,NSSelectorFromString(@"setShowPlaceholder:"),saved.boolValue);
    }
    NSString *result=!available ? @"unavailable" : (compact && CCAOwnsArtwork(artwork) ? @"suppressed" : @"native-restored");
    if (![objc_getAssociatedObject(artwork,kCCAPlaceholderDiagnostic) isEqual:result]) {
        CCAPlayerLog(@"artwork-placeholder",[NSString stringWithFormat:@"class=%@ selectorAvailable=%d result=%@",NSStringFromClass(artwork.class),available,result]);
        objc_setAssociatedObject(artwork,kCCAPlaceholderDiagnostic,result,OBJC_ASSOCIATION_COPY_NONATOMIC);
    }
}
static void CCAArtworkSetPlaceholder(id self,SEL cmd,BOOL value) {
    if (CCAOwnsArtwork((UIView *)self)) {
        // Preserve the latest system request while compact, including playback changes.
        objc_setAssociatedObject(self,kCCAPlaceholderSaved,@(value),OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        gCCAArtworkSetPlaceholder(self,cmd,NO);
    } else {
        objc_setAssociatedObject(self,kCCAPlaceholderSaved,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        gCCAArtworkSetPlaceholder(self,cmd,value);
    }
}
static void CCAInstallArtworkPlaceholderHook(void) {
    if (gCCAArtworkSetPlaceholder) return;
    Class cls=NSClassFromString(@"MRUArtworkView");
    BOOL available=CCAPlaceholderABI(cls);
    CCAPlayerLog(@"artwork-availability",[NSString stringWithFormat:@"MRUArtworkView=%d showPlaceholder/setShowPlaceholder:=%d",!!cls,available]);
    if (available) MSHookMessageEx(cls,NSSelectorFromString(@"setShowPlaceholder:"),(IMP)CCAArtworkSetPlaceholder,(IMP *)&gCCAArtworkSetPlaceholder);
}
