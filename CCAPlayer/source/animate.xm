static void CCAAnimateDiscreteMediaLayout(UIView *view) {
    if (!view) return;
    // Snapshot handoff is the sole opacity transition. Never fade restored live content again.
    if ([view.layer animationForKey:@"CCAPlayerMediaLayoutFade"]) {
        [view.layer removeAnimationForKey:@"CCAPlayerMediaLayoutFade"];
        CCAPlayerLog(@"animation-cancel",@"kind=layout reason=snapshot-handoff-owns-opacity");
    }
}
