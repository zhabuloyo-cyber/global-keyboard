// Independent r8 adapter: compare every ABI type, including self and _cmd.
// NSMethodSignature removes stack offsets, but preserves struct names/fields.
static const void *kCCASettingsMediaIdentity = &kCCASettingsMediaIdentity;
static BOOL CCAFullSignature(Method method, const char *result, NSArray<NSString *> *arguments) {
    if (!method || method_getNumberOfArguments(method)!=arguments.count) return NO;
    NSMethodSignature *s=[NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (!s || strcmp(s.methodReturnType,result)!=0) return NO;
    for (NSUInteger i=0;i<arguments.count;i++) if (strcmp([s getArgumentTypeAtIndex:i],arguments[i].UTF8String)!=0) return NO;
    return YES;
}
static NSString *CCASizingIdentifier(id object) {
    if (!object) return nil;
    if ([objc_getAssociatedObject(object,kCCASettingsMediaIdentity) isEqual:kCCAMediaID]) return kCCAMediaID;
    SEL sel=NSSelectorFromString(@"moduleIdentifier");
    Method method=class_getInstanceMethod(object_getClass(object),sel);
    if (!CCAFullSignature(method,@encode(id),@[@(@encode(id)),@(@encode(SEL))])) return nil;
    id value=((id(*)(id,SEL))objc_msgSend)(object,sel);
    return [value isKindOfClass:NSString.class] && [value isEqual:kCCAMediaID] ? kCCAMediaID : nil;
}
static BOOL CCASizingActive(id object) {
    return gCCAEnabled && gCCASize.count==2 && CCASizingIdentifier(object)!=nil;
}
static void CCASizingProbe(NSString *name, NSString *selector, Method method, BOOL valid) {
    CCAPlayerLog(@"sizing-abi",[NSString stringWithFormat:@"class=%@ presence=%d selector=%@ encoding=%s action=%@",name,NSClassFromString(name)!=Nil,selector,method ? method_getTypeEncoding(method) : "missing",valid ? @"matched" : @"skip"]);
}
