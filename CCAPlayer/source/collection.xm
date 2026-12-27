%group CCAPlayerSizingHooks
%hook CCUIModuleCollectionViewController
- (CCUILayoutSize)moduleLayoutSizeForContentModuleContext:(id)context forOrientation:(NSInteger)orientation {
    if (CCAIsMediaContext(context)) CCARegisterShellSource(context);
    CCUILayoutSize size=%orig;
    CCUILayoutSize original=size;
    if (gCCAEnabled && CCAIsMediaContext(context) && gCCASize.count>=2) size=(CCUILayoutSize){gCCASize[0].unsignedIntegerValue,gCCASize[1].unsignedIntegerValue};
    if (CCAIsMediaContext(context)) CCAPlayerLog(@"collection-size",[NSString stringWithFormat:@"media=%@ original=(%lu,%lu) returned=(%lu,%lu) action=%@",kCCAMediaID,(unsigned long)original.width,(unsigned long)original.height,(unsigned long)size.width,(unsigned long)size.height,gCCAEnabled ? @"override" : @"original"]);
    return size;
}

// Directly extracted from the original media rect hook. This retains the original
// dictionary value-to-subview identity rule; no replacement resolver is added.
- (CCUILayoutRect)layoutView:(id)layoutView layoutRectForSubview:(UIView *)subview {
    CCUILayoutRect rect=%orig;
    CCUILayoutRect original=rect;
    if (!gCCAEnabled) return rect;
    NSDictionary *containers=nil; @try { containers=[(id)self valueForKey:@"moduleContainerViewByIdentifier"]; } @catch (__unused NSException *e) {}
    __block NSString *identifier=nil;
    [containers enumerateKeysAndObjectsUsingBlock:^(NSString *key,id value,BOOL *stop){ UIView *candidate=[value isKindOfClass:[UIView class]] ? value : ([value respondsToSelector:@selector(view)] ? [value view] : nil); if (candidate==subview) { identifier=key; *stop=YES; } }];
    if ([identifier isEqual:kCCAMediaID] && gCCASize.count>=2) rect.size=(CCUILayoutSize){gCCASize[0].unsignedIntegerValue,gCCASize[1].unsignedIntegerValue};
    if ([identifier isEqual:kCCAMediaID]) CCAPlayerLog(@"collection-rect",[NSString stringWithFormat:@"media=%@ original=(%lu,%lu,%lu,%lu) returned=(%lu,%lu,%lu,%lu) action=override",kCCAMediaID,(unsigned long)original.origin.x,(unsigned long)original.origin.y,(unsigned long)original.size.width,(unsigned long)original.size.height,(unsigned long)rect.origin.x,(unsigned long)rect.origin.y,(unsigned long)rect.size.width,(unsigned long)rect.size.height]);
    return rect;
}
%end
%end
