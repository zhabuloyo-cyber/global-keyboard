static NSUInteger gCCAGeneration = 0;
static NSString *gCCAPhase = @"idle";
// 2.2 copies the product container fallback and records evidence, not media contents.
static void CCAPlayerLog(NSString *stage, NSString *detail) {
    static dispatch_queue_t queue;
    static NSString *session;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue=dispatch_queue_create("local.cca.player.log", DISPATCH_QUEUE_SERIAL); session=NSUUID.UUID.UUIDString; });
    NSString *line=[NSString stringWithFormat:@"%@ version=2.2 session=%@ generation=%lu phase=%@ stage=%@ %@\n", NSDate.date,session,(unsigned long)gCCAGeneration,gCCAPhase,stage,detail ?: @""];
    dispatch_async(queue, ^{
        @autoreleasepool {
            NSString *path=@"/var/mobile/Library/Logs/CCAPlayerReextract.log";
            NSFileManager *fm=NSFileManager.defaultManager;
            [fm createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:NULL];
            if ([[fm attributesOfItemAtPath:path error:NULL] fileSize] >= 1024*1024) {
                [fm removeItemAtPath:[path stringByAppendingString:@".3"] error:NULL];
                for (int i=2;i>=1;i--) [fm moveItemAtPath:[path stringByAppendingFormat:@".%d",i] toPath:[path stringByAppendingFormat:@".%d",i+1] error:NULL];
                [fm moveItemAtPath:path toPath:[path stringByAppendingString:@".1"] error:NULL];
            }
            if (![fm fileExistsAtPath:path]) [fm createFileAtPath:path contents:nil attributes:nil];
            NSFileHandle *h=[NSFileHandle fileHandleForWritingAtPath:path];
            @try { [h seekToEndOfFile]; [h writeData:[line dataUsingEncoding:NSUTF8StringEncoding]]; }
            @catch (__unused NSException *e) { NSLog(@"[CCAPlayerReextract] log-write-failed"); }
            @finally { [h closeFile]; }
        }
    });
}
static id CCASafeValue(id object, NSString *key) {
    @try { return [object valueForKey:key]; } @catch (__unused NSException *e) { return nil; }
}
static NSString *CCAObjectInfo(id o) { return [NSString stringWithFormat:@"%@:%p",o ? NSStringFromClass([o class]) : @"nil",(__bridge void *)o]; }
// Bounded, structural diagnostics only: no labels, images or media metadata.
static NSString *CCAMaterialInfo(UIView *root) {
    if (!root) return @"none";
    NSMutableArray *queue=[NSMutableArray arrayWithObject:root], *items=[NSMutableArray array];
    for (NSUInteger i=0;i<queue.count && i<64;i++) {
        UIView *v=queue[i]; NSString *name=NSStringFromClass(v.class);
        if ([v isKindOfClass:UIVisualEffectView.class] || [name containsString:@"Material"] || [name containsString:@"Backdrop"] || [name containsString:@"Background"]) {
            [items addObject:[NSString stringWithFormat:@"%@ hidden=%d alpha=%.3f opacity=%.3f window=%d",name,v.hidden,v.alpha,v.layer.opacity,!!v.window]];
        }
        for (UIView *child in v.subviews) if (queue.count<64) [queue addObject:child];
    }
    return items.count ? [items componentsJoinedByString:@";"] : @"none-in-budget";
}
static NSString *CCAViewInfo(UIView *v) {
    id layout=CCASafeValue(v,@"_layout");
    CALayer *presentation=v.layer.presentationLayer;
    CGFloat chainAlpha=1; BOOL chainHidden=NO;
    UIView *ancestor=v;
    for (NSUInteger depth=0;ancestor && depth<32;depth++,ancestor=ancestor.superview) { chainAlpha*=ancestor.alpha; chainHidden=chainHidden || ancestor.hidden; }
    return [NSString stringWithFormat:@"%@ frame=%@ bounds=%@ transform=%@ hidden=%d alpha=%.3f opacity=%.3f attached=%d window=%d presentation=%d presentationOpacity=%.3f chainAlpha=%.3f chainHidden=%d layout=%@",CCAObjectInfo(v),NSStringFromCGRect(v.frame),NSStringFromCGRect(v.bounds),NSStringFromCGAffineTransform(v.transform),v.hidden,v.alpha,v.layer.opacity,!!v.superview,!!v.window,!!presentation,presentation ? presentation.opacity : v.layer.opacity,chainAlpha,chainHidden,[layout isKindOfClass:NSNumber.class] ? layout : @"unknown"];
}
