#import <UIKit/UIKit.h>

// One visible UIView anchor and a request/reply pair in the app's standard defaults.
static NSString *const Request = @"UIKitGlassProbeRequest";
static NSString *const Reply = @"UIKitGlassProbeReply";
static NSString *lastRequest;
static __weak UIVisualEffectView *installed;

static UIView *FindAnchor(UIView *root) {
    if (root.hidden || root.alpha < 0.01) return nil;
    if ([root.accessibilityIdentifier isEqualToString:@"UIKitGlassProbeAnchor"] &&
        !CGRectIsEmpty(root.bounds) && root.window) return root;
    for (UIView *child in root.subviews.reverseObjectEnumerator) {
        UIView *found = FindAnchor(child);
        if (found) return found;
    }
    return nil;
}

static UIView *Anchor(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] ||
            scene.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (!window.isKeyWindow) continue;
            UIView *view = FindAnchor(window);
            if (view) return view;
        }
    }
    return nil;
}

static NSString *Probe(void) {
    if (@available(iOS 26.0, *)) {
        if (UIAccessibilityIsReduceTransparencyEnabled()) return @"reduced";
        UIView *anchor = Anchor();
        if (!anchor) return @"no-anchor";
        if (![UIGlassEffect respondsToSelector:@selector(effectWithStyle:)]) return @"unavailable";
        UIGlassEffect *glass = [UIGlassEffect effectWithStyle:UIGlassEffectStyleRegular];
        if (!glass) return @"rejected";
        UIVisualEffectView *view = [[UIVisualEffectView alloc] initWithEffect:glass];
        view.frame = anchor.bounds;
        view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        view.userInteractionEnabled = NO;
        view.accessibilityElementsHidden = YES;
        [anchor insertSubview:view atIndex:0];
        if (!view.window || ![view.effect isKindOfClass:UIGlassEffect.class]) {
            [view removeFromSuperview];
            return @"rejected";
        }
        installed = view;
        return @"attached";
    }
    return @"unavailable";
}

static void CheckRequest(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSString *key = [defaults stringForKey:Request];
    if (!key.length || key.length > 64 || [key isEqualToString:lastRequest]) return;
    lastRequest = [key copy];
    [installed removeFromSuperview];
    NSString *status;
    @try { status = Probe(); }
    @catch (NSException *exception) { status = @"rejected"; }
    [defaults setObject:[NSString stringWithFormat:@"%@:%@", key, status] forKey:Reply];
}

__attribute__((constructor)) static void GateStart(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        lastRequest = [[defaults stringForKey:Request] copy];
        [NSNotificationCenter.defaultCenter addObserverForName:NSUserDefaultsDidChangeNotification
            object:defaults queue:nil usingBlock:^(NSNotification *note) {
                // Defer until the initiating defaults transaction has finished.
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 150 * NSEC_PER_MSEC),
                               dispatch_get_main_queue(), ^{ CheckRequest(); });
            }];
    });
}
