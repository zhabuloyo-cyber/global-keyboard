// Point sizes stay native: no demonstrated grid-to-point conversion exists.
static BOOL (*gCCALayoutAutoSizing)(id,SEL);
static BOOL (*gCCASettingsAutoSizing)(id,SEL);
static CGSize (*gCCAPreferredModuleSize)(id,SEL,id);
static BOOL CCALayoutAutoSizing(id self, SEL cmd) {
    BOOL original=gCCALayoutAutoSizing(self,cmd);
    BOOL override=CCASizingActive(self);
    CCAPlayerLog(@"layout-auto-sizing",[NSString stringWithFormat:@"media=%@ original=%d returned=%d action=%@",CCASizingIdentifier(self) ?: @"unverified",original,override ? NO : original,override ? @"override" : @"original"]);
    return override ? NO : original;
}
static BOOL CCASettingsAutoSizing(id self, SEL cmd) {
    BOOL original=gCCASettingsAutoSizing(self,cmd);
    BOOL override=CCASizingActive(self);
    CCAPlayerLog(@"settings-auto-sizing",[NSString stringWithFormat:@"media=%@ original=%d returned=%d action=%@",CCASizingIdentifier(self) ?: @"unverified",original,override ? NO : original,override ? @"override" : @"original"]);
    return override ? NO : original;
}
static CGSize CCAPreferredModuleSize(id self, SEL cmd, id module) {
    CGSize original=gCCAPreferredModuleSize(self,cmd,module);
    BOOL media=CCASizingActive(module) || CCASizingActive(self);
    CCAPlayerLog(@"preferred-module-size",[NSString stringWithFormat:@"media=%@ original=(%.3f,%.3f) returned=(%.3f,%.3f) action=original reason=%@",media ? kCCAMediaID : @"unverified",original.width,original.height,original.width,original.height,media ? @"no-verified-point-conversion" : @"identity-not-media"]);
    return original;
}
static void CCAInstallAutoSizingHooks(void) {
    NSArray *args=@[@(@encode(id)),@(@encode(SEL))];
    Class layout=NSClassFromString(@"CCUIModuleLayout");
    Class settings=NSClassFromString(@"CCUIModuleSettings");
    SEL autoSel=NSSelectorFromString(@"allowsAutoSizing");
    Method lm=class_getInstanceMethod(layout,autoSel), sm=class_getInstanceMethod(settings,autoSel);
    BOOL lv=CCAFullSignature(lm,@encode(BOOL),args), sv=CCAFullSignature(sm,@encode(BOOL),args);
    CCASizingProbe(@"CCUIModuleLayout",@"allowsAutoSizing",lm,lv);
    CCASizingProbe(@"CCUIModuleSettings",@"allowsAutoSizing",sm,sv);
    if (lv && !gCCALayoutAutoSizing) MSHookMessageEx(layout,autoSel,(IMP)CCALayoutAutoSizing,(IMP *)&gCCALayoutAutoSizing);
    if (sv && !gCCASettingsAutoSizing) MSHookMessageEx(settings,autoSel,(IMP)CCASettingsAutoSizing,(IMP *)&gCCASettingsAutoSizing);
    SEL preferred=NSSelectorFromString(@"preferredSizeForModule:");
    Method pm=class_getInstanceMethod(layout,preferred);
    BOOL pv=CCAFullSignature(pm,@encode(CGSize),@[@(@encode(id)),@(@encode(SEL)),@(@encode(id))]);
    CCASizingProbe(@"CCUIModuleLayout",@"preferredSizeForModule:",pm,pv);
    if (pv && !gCCAPreferredModuleSize) MSHookMessageEx(layout,preferred,(IMP)CCAPreferredModuleSize,(IMP *)&gCCAPreferredModuleSize);
    // Discover unknown allowed/instance-size APIs without calling them or
    // assuming a return collection, rectangle, argument, or class method ABI.
    for (NSString *name in @[@"CCUIModuleLayout",@"CCUILayoutView",@"CCUIModuleSettingsManager",@"CCUIModuleInstanceManager"]) {
        Class cls=NSClassFromString(name);
        CCAPlayerLog(@"sizing-class",[NSString stringWithFormat:@"class=%@ presence=%d",name,cls!=Nil]);
        for (NSNumber *meta in @[@NO,@YES]) {
            unsigned count=0; Method *methods=class_copyMethodList(meta.boolValue ? object_getClass(cls) : cls,&count);
            for (unsigned i=0;i<count;i++) {
                NSString *selector=NSStringFromSelector(method_getName(methods[i]));
                NSString *lower=selector.lowercaseString;
                if ([lower containsString:@"size"] || [lower containsString:@"layoutrect"] || [lower containsString:@"frame"]) {
                    CCAPlayerLog(@"sizing-discovery",[NSString stringWithFormat:@"class=%@ classMethod=%d selector=%@ encoding=%s action=skip reason=unverified-entry",name,meta.boolValue,selector,method_getTypeEncoding(methods[i])]);
                }
            }
            free(methods);
        }
    }
}
