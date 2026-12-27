// Declaring the actual initializer lets ARC use the init family (+1 result,
// consumed receiver), unlike an unannotated objc_msgSend function pointer.
@interface NSObject (CCASettingsInitializer)
- (instancetype)initWithPortraitLayoutSize:(CCUILayoutSize)portrait landscapeLayoutSize:(CCUILayoutSize)landscape;
@end
static id (*gCCAOriginalModuleSettings)(id, SEL, id, CCUILayoutSize);
static BOOL CCASettingsSignature(Method method, BOOL initializer) {
    if (!method || method_getNumberOfArguments(method)!=4) return NO;
    NSMethodSignature *s=[NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    return strcmp(s.methodReturnType,@encode(id))==0 &&
        strcmp([s getArgumentTypeAtIndex:0],@encode(id))==0 &&
        strcmp([s getArgumentTypeAtIndex:1],@encode(SEL))==0 &&
        strcmp([s getArgumentTypeAtIndex:2],initializer ? @encode(CCUILayoutSize) : @encode(id))==0 &&
        strcmp([s getArgumentTypeAtIndex:3],@encode(CCUILayoutSize))==0;
}
static id CCAReextractModuleSettings(id self, SEL cmd, id identifier, CCUILayoutSize prototype) {
    Class cls=NSClassFromString(@"CCUIModuleSettings");
    Method initializer=class_getInstanceMethod(cls,@selector(initWithPortraitLayoutSize:landscapeLayoutSize:));
    if (gCCAEnabled && [identifier isEqual:kCCAMediaID] && gCCASize.count>=2 && CCASettingsSignature(initializer,YES)) {
        CCUILayoutSize selected={gCCASize[0].unsignedIntegerValue,gCCASize[1].unsignedIntegerValue};
        id result=[[cls alloc] initWithPortraitLayoutSize:selected landscapeLayoutSize:selected];
        if (result) {
            objc_setAssociatedObject(result,kCCASettingsMediaIdentity,kCCAMediaID,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            CCAPlayerLog(@"settings-size",[NSString stringWithFormat:@"media=%@ prototype=(%lu,%lu) returned=(%lu,%lu) action=override",kCCAMediaID,(unsigned long)prototype.width,(unsigned long)prototype.height,(unsigned long)selected.width,(unsigned long)selected.height]);
            return result;
        }
    }
    id original=gCCAOriginalModuleSettings ? gCCAOriginalModuleSettings(self,cmd,identifier,prototype) : nil;
    if ([identifier isEqual:kCCAMediaID]) {
        if (original) objc_setAssociatedObject(original,kCCASettingsMediaIdentity,kCCAMediaID,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        CCAPlayerLog(@"settings-size",[NSString stringWithFormat:@"media=%@ prototype=(%lu,%lu) returnedObject=%d action=original",kCCAMediaID,(unsigned long)prototype.width,(unsigned long)prototype.height,original!=nil]);
    }
    return original;
}
static void CCAInstallModuleSettingsHook(void) {
    if (gCCAOriginalModuleSettings) return;
    Class cls=NSClassFromString(@"CCUIModuleSettingsManager");
    SEL sel=NSSelectorFromString(@"moduleSettingsForModuleIdentifier:prototypeSize:");
    Method method=class_getInstanceMethod(cls,sel);
    Method initializer=class_getInstanceMethod(NSClassFromString(@"CCUIModuleSettings"),@selector(initWithPortraitLayoutSize:landscapeLayoutSize:));
    BOOL valid=CCASettingsSignature(method,NO) && CCASettingsSignature(initializer,YES);
    CCAPlayerLog(@"settings-abi",[NSString stringWithFormat:@"method=%s initializer=%s expectedStruct=%s valid=%d reason=%@",method ? method_getTypeEncoding(method) : "missing",initializer ? method_getTypeEncoding(initializer) : "missing",@encode(CCUILayoutSize),valid,valid ? @"matched" : @"missing-or-encoding-mismatch"]);
    if (valid) MSHookMessageEx(cls,sel,(IMP)CCAReextractModuleSettings,(IMP *)&gCCAOriginalModuleSettings);
}
