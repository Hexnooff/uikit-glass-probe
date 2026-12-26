#import <UIKit/UIKit.h>

// One visible UIView anchor and a request/reply pair in the app's standard defaults.
static NSString *const Request = @"UIKitGlassProbeRequest";
static NSString *const Reply = @"UIKitGlassProbeReply";
static NSString *lastRequest;
static __weak UIVisualEffectView *installed;

static UIView *FindAnchor(UIView *root) {
    if (root.hidden || root.alpha < 0.01)
        return nil;
    if ([root.accessibilityIdentifier isEqualToString:@"UIKitGlassProbeAnchor"] &&
        !CGRectIsEmpty(root.bounds) && root.window)
        return root;
    for (UIView *child in root.subviews.reverseObjectEnumerator) {
        UIView *found = FindAnchor(child);
        if (found)
            return found;
    }
    return nil;
}

static UIView *Anchor(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] ||
            scene.activationState != UISceneActivationStateForegroundActive)
            continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (!window.isKeyWindow)
                continue;
            UIView *view = FindAnchor(window);
            if (view)
                return view;
        }
    }
    return nil;
}

static NSString *Probe(void) {
    if (@available(iOS 26.0, *)) {
        if (UIAccessibilityIsReduceTransparencyEnabled())
            return @"reduced";
        UIView *anchor = Anchor();
        if (!anchor)
            return @"no-anchor";
        if (![UIGlassEffect respondsToSelector:@selector(effectWithStyle:)])
            return @"unavailable";
        UIGlassEffect *glass = [UIGlassEffect effectWithStyle:UIGlassEffectStyleRegular];
        if (!glass)
            return @"rejected";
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

#import <PhotosUI/PhotosUI.h>
#import <QuartzCore/QuartzCore.h>
#import <math.h>
#import <objc/runtime.h>

// Generic host contract: a named UITableViewCell subclass with optional presentation hints.
// No global UIKit hooks. Never reparent a cell's controls or alter its hit testing.
@protocol TKText <NSObject>
@property(nonatomic, readonly) id<TKText> textLayout;
@property(nonatomic, readonly) CGRect textBoundingRect;
@end
@protocol TKPresentation <NSObject>
@property(nonatomic, readonly) NSDictionary *message;
@property(nonatomic, readonly) UIView *contentLabel;
@property(nonatomic, readonly) NSArray *accessoryViews;
@property(nonatomic, readonly) UIView *avatarContainer;
@property(nonatomic, readonly) UIView *usernameContainer;
@end
@interface TKPaint : NSObject
@property(nonatomic, strong) UIView *shape;
@property(nonatomic, strong) UIColor *fill;
@property(nonatomic, strong) UIColor *base;
@property(nonatomic, strong) UIView *backdrop;
@property(nonatomic, weak) UITableView *table;
@property(nonatomic, weak) UIView *portrait;
@property(nonatomic) CGFloat opacity;
@property(nonatomic, strong) CALayer *bubble;
@property(nonatomic, strong) NSMutableArray<void (^)(void)> *undo;
@end
@implementation TKPaint
@end
static char CellKey, TableKey;
static NSHashTable<UITableViewCell *> *rows;
static NSHashTable<UITableView *> *tables;
static Class target;
static NSDictionary *theme;
static NSString *previousTheme;
static UIImage *photo;
static NSUInteger generation;
static BOOL Visible(UIView *v) { return v && !v.hidden && v.alpha > 0.01 && !CGRectIsEmpty(v.bounds); }
static void Status(NSString *value) {
    NSString *reply = [NSString stringWithFormat:@"%@:%@", theme[@"key"], value];
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    if (![[d stringForKey:@"UIKitTableThemeReply"] isEqual:reply])
        [d setObject:reply forKey:@"UIKitTableThemeReply"];
}
static NSURL *PhotoURL(void) {
    NSURL *dir = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                      inDomains:NSUserDomainMask]
                     .firstObject;
    if (!dir)
        return nil;
    [NSFileManager.defaultManager createDirectoryAtURL:dir
                           withIntermediateDirectories:YES
                                            attributes:nil
                                                 error:NULL];
    return [dir URLByAppendingPathComponent:@"UIKitTableWallpaper.jpg"];
}
static UIColor *RGB(unsigned n) {
    return [UIColor colorWithRed:((n >> 16) & 255) / 255.0
                           green:((n >> 8) & 255) / 255.0
                            blue:(n & 255) / 255.0
                           alpha:1];
}
static void ClearTable(UITableView *table) {
    TKPaint *p = objc_getAssociatedObject(table, &TableKey);
    if (!p)
        return;
    if (table.backgroundView == p.shape)
        table.backgroundView = p.backdrop;
    objc_setAssociatedObject(table, &TableKey, nil, OBJC_ASSOCIATION_ASSIGN);
}
// Restore only values still owned by this decoration. A reused cell can represent
// a different author or a different kind of conversation on its next layout.
static void RestoreDetails(TKPaint *p) {
    for (void (^restore)(void) in p.undo.reverseObjectEnumerator)
        restore();
    [p.undo removeAllObjects];
    if (p.portrait && p.portrait.alpha == 0)
        p.portrait.alpha = p.opacity;
    p.portrait = nil;
}
static void ClearRow(UITableViewCell *cell) {
    TKPaint *p = objc_getAssociatedObject(cell, &CellKey);
    if (!p)
        return;
    RestoreDetails(p);
    [p.bubble removeFromSuperlayer];
    cell.backgroundColor = p.base;
    cell.contentView.backgroundColor = p.fill;
    objc_setAssociatedObject(cell, &CellKey, nil, OBJC_ASSOCIATION_ASSIGN);
}
static void PaintTable(UITableView *table) {
    if (objc_getAssociatedObject(table, &TableKey))
        return;
    BOOL light = [theme[@"light"] boolValue];
    NSString *wall = theme[@"wall"];
    TKPaint *p = [TKPaint new];
    p.backdrop = table.backgroundView;
    UIImageView *v = [[UIImageView alloc] initWithFrame:table.bounds];
    v.contentMode = UIViewContentModeScaleAspectFill;
    v.clipsToBounds = YES;
    v.backgroundColor = RGB([wall isEqual:@"night"]   ? 0x000000
                            : [wall isEqual:@"plum"]  ? (light ? 0xE8D7EB : 0x291D36)
                            : [wall isEqual:@"ocean"] ? (light ? 0xC8E4E9 : 0x102934)
                                                      : (light ? 0xDFE7D1 : 0x111A23));
    if ([wall isEqual:@"photo"] && photo) {
        v.image = photo;
        UIView *veil = [[UIView alloc] initWithFrame:v.bounds];
        veil.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        veil.backgroundColor =
            [UIColor.blackColor colorWithAlphaComponent:[theme[@"dim"] boolValue] ? 0.52 : 0.14];
        [v addSubview:veil];
        if (table.transform.d < 0)
            v.transform = CGAffineTransformMakeScale(table.transform.a < 0 ? -1 : 1, -1);
    }
    p.shape = v;
    objc_setAssociatedObject(table, &TableKey, p, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [tables addObject:table];
    table.backgroundView = v;
}
static BOOL ValidBubble(CGFloat width, CGFloat height, CGFloat left, CGFloat right) {
    return isfinite(width) && isfinite(height) && isfinite(left) && isfinite(right) && width >= 160 &&
           height >= 12 && left >= 0 && right <= width && right > left;
}
// Fit the painted area to visible ink, not to the width of its reusable cell.
static BOOL FitRow(CGFloat w, CGFloat ink, BOOL outgoing, BOOL reserve, BOOL media, CGFloat *x,
                   CGFloat *width) {
    if (!isfinite(w) || !isfinite(ink) || w < 160 || ink < 1)
        return 0;
    CGFloat minX = reserve ? 54 : 10;
    CGFloat pad = media ? 2 : 10;
    *width = ceil(ink) + 2 * pad;
    if (*width > w - minX - 10)
        return 0;
    *x = outgoing ? w - 10 - *width : minX;
    return 1;
}
// A cell owns its height. Preserve ink and the inter-row gap before reducing insets.
static BOOL FitBand(CGFloat h, CGFloat y, CGFloat end, CGFloat before, CGFloat after, CGFloat *top,
                    CGFloat *bottom, CGFloat *dy) {
    if (!isfinite(h) || !isfinite(y) || !isfinite(end) || end <= y || h < 14 || end - y > h || h > 65536)
        return 0;
    CGFloat spare = fmax(0, h - 4 - (end - y));
    CGFloat f = fmin(1, spare / (before + after));
    CGFloat a = before * f, b = after * f;
    *dy = fmax(2 + a - y, fmin(0, h - 2 - b - end));
    if (end - y > h - 4)
        *dy = 0;
    *top = fmax(2, y + *dy - a);
    *bottom = fmin(h - 2, end + *dy + b);
    return isfinite(*dy) && fabs(*dy) < h && *bottom - *top >= 10;
}
static BOOL Sane(CGRect r) {
    return !CGRectIsEmpty(r) && isfinite(r.origin.x) && isfinite(r.origin.y) && isfinite(r.size.width) &&
           isfinite(r.size.height) && r.size.width < 8192 && r.size.height < 65536;
}
static CGRect FrameIn(UIView *v, UIView *host) {
    if (!Visible(v) || ![v isDescendantOfView:host])
        return CGRectNull;
    for (UIView *a = v.superview; a && a != host; a = a.superview)
        if (a.hidden || a.alpha < 0.01)
            return CGRectNull;
    CGRect r = [v convertRect:v.bounds toView:host];
    return Sane(r) ? r : CGRectNull;
}
static CGRect Ink(UIView *label, UIView *host) {
    CGRect r = FrameIn(label, host);
    if (!Sane(r))
        return CGRectNull;
    id<TKText> text = (id)label;
    id<TKText> layout = [text respondsToSelector:@selector(textLayout)] ? text.textLayout : nil;
    CGRect ink =
        [layout respondsToSelector:@selector(textBoundingRect)] ? layout.textBoundingRect : CGRectNull;
    if (Sane(ink) && ink.size.width <= r.size.width + 2 && ink.origin.x >= -2) {
        r.origin.x += MAX(0, ink.origin.x);
        r.size.width = ceil(ink.size.width);
    } else {
        CGSize fit = [label sizeThatFits:CGSizeMake(r.size.width, CGFLOAT_MAX)];
        if (isfinite(fit.width) && fit.width > 0 && fit.height <= r.size.height + 2)
            r.size.width = MIN(r.size.width, ceil(fit.width));
    }
    return r;
}
static void Decorate(TKPaint *p, UIView *v, CGFloat radius, UIColor *tint) {
    CALayer *l = v.layer;
    CGFloat old = l.cornerRadius;
    BOOL mask = l.masksToBounds;
    UIColor *bg = v.backgroundColor;
    [p.undo addObject:^{
      l.cornerRadius = old;
      l.masksToBounds = mask;
      if (tint)
          v.backgroundColor = bg;
    }];
    l.cornerRadius = radius;
    l.masksToBounds = YES;
    if (tint)
        v.backgroundColor = tint;
}
static void Fade(TKPaint *p, UIView *v) {
    CGFloat alpha = v.alpha;
    [p.undo addObject:^{
      if (v.alpha == 0)
          v.alpha = alpha;
    }];
    v.alpha = 0;
}
// Use a single translation per subtree. UIKit then applies the same mapping to touches.
static void Move(TKPaint *p, UIView *v, CGFloat dx, CGFloat dy) {
    if (!v || !isfinite(dx) || !isfinite(dy) || (fabs(dx) < 0.25 && fabs(dy) < 0.25) || fabs(dx) > 4096 ||
        fabs(dy) > 4096 || !CGAffineTransformIsIdentity(v.transform))
        return;
    CGAffineTransform t = CGAffineTransformMakeTranslation(dx, dy);
    [p.undo addObject:^{
      if (CGAffineTransformEqualToTransform(v.transform, t))
          v.transform = CGAffineTransformIdentity;
    }];
    v.transform = t;
}
static void Shift(TKPaint *p, UIView *root, NSSet<UIView *> *parts, UIView *fixed, CGFloat dx, CGFloat dy) {
    for (UIView *v in root.subviews) {
        if (v == fixed)
            continue;
        BOOL used = NO;
        for (UIView *part in parts)
            if (part == v || [part isDescendantOfView:v]) {
                used = YES;
                break;
            }
        if (!used)
            continue;
        if (fixed && [fixed isDescendantOfView:v])
            Shift(p, v, parts, fixed, dx, dy);
        else
            Move(p, v, dx, dy);
    }
}
static CGRect DescendantInk(UIView *v, UIView *host, NSInteger depth, BOOL images) {
    CGRect frame = FrameIn(v, host);
    if (!Sane(frame) || depth > 7)
        return CGRectNull;
    if ([v isKindOfClass:UIImageView.class] || (!images && [v isKindOfClass:UILabel.class]))
        return [v isKindOfClass:UILabel.class] ? Ink(v, host) : frame;
    CGRect box = CGRectNull;
    for (UIView *child in v.subviews)
        box = CGRectUnion(box, DescendantInk(child, host, depth + 1, images));
    return box;
}
static void Scan(UIView *v, NSDictionary *roles, NSMutableDictionary *parts, NSInteger depth, UIView *stop) {
    if (depth > 11 || v == stop || v.hidden || v.alpha <= 0.01)
        return;
    NSString *role = roles[NSStringFromClass(v.class)];
    if (role) {
        if (!parts[role])
            parts[role] = [NSMutableArray array];
        [parts[role] addObject:v];
        if (![role isEqual:@"reactions"])
            return;
    }
    for (UIView *child in v.subviews)
        Scan(child, roles, parts, depth + 1, stop);
}
static void LayoutRow(UITableViewCell<TKPresentation> *cell, TKPaint *p, NSDictionary *model, BOOL out,
                      BOOL compact, UIView *portrait) {
    UIView *host = cell.contentView;
    CGFloat w = host.bounds.size.width, h = host.bounds.size.height;
    UIView *label = cell.contentLabel;
    UIView *name = [cell respondsToSelector:@selector(usernameContainer)] ? cell.usernameContainer : nil;
    BOOL reserve = !compact;
    CGRect text = Ink(label, host), title = FrameIn(name, host);
    BOOL hideName = [model[@"tkDirect"] boolValue] || out;
    NSMutableDictionary *roles = [NSMutableDictionary dictionary];
    Scan(host, theme[@"roles"], roles, 0, label);
    NSMutableSet<UIView *> *parts = [NSMutableSet set];
    CGRect content = CGRectNull, attachment = CGRectNull, reactions = CGRectNull, quotation = CGRectNull;
    if (Sane(text) && ![model[@"tkNoText"] isEqual:@YES]) {
        [parts addObject:label];
        content = text;
    }
    if (!hideName && Sane(title)) {
        [parts addObject:name];
        CGRect letters = DescendantInk(name, host, 0, NO);
        content = CGRectUnion(content, Sane(letters) ? letters : title);
    }
    for (UIView *v in roles[@"reply"]) {
        CGRect r = FrameIn(v, host);
        if (!Sane(r))
            continue;
        [parts addObject:v];
        quotation = r;
        CGRect inner = DescendantInk(v, host, 0, NO);
        if (Sane(inner) && inner.size.width > 45)
            quotation = CGRectMake(inner.origin.x, r.origin.y, inner.size.width, r.size.height);
        content = CGRectUnion(content, quotation);
    }
    for (UIView *v in roles[@"reaction"]) {
        CGRect r = FrameIn(v, host);
        if (Sane(r)) {
            reactions = CGRectUnion(reactions, r);
            [parts addObject:v];
        }
    }
    for (UIView *v in roles[@"reactions"]) {
        CGRect r = FrameIn(v, host);
        if (!Sane(r))
            continue;
        [parts addObject:v];
        if (!Sane(reactions)) {
            for (UIView *child in v.subviews) {
                CGRect f = FrameIn(child, host);
                if (Sane(f))
                    reactions = CGRectUnion(reactions, f);
            }
        }
    }
    NSArray *extras = [cell respondsToSelector:@selector(accessoryViews)] ? cell.accessoryViews : nil;
    for (NSString *kind in @[ @"media", @"sticker" ])
        for (UIView *v in roles[kind]) {
            CGRect r = FrameIn(v, host);
            if (!Sane(r))
                continue;
            CGRect art = DescendantInk(v, host, 0, YES);
            if (Sane(art) && art.size.width >= 32 && art.size.height >= 32 &&
                art.size.height > r.size.height * 0.65)
                r = art;
            attachment = CGRectUnion(attachment, r);
            [parts addObject:v];
        }
    if ([extras isKindOfClass:NSArray.class])
        for (id entry in extras) {
            if (![entry isKindOfClass:UIView.class])
                continue;
            UIView *v = entry;
            CGRect r = FrameIn(v, host);
            if (!Sane(r))
                continue;
            BOOL included = NO;
            for (UIView *part in parts)
                if (v == part || [part isDescendantOfView:v] || [v isDescendantOfView:part]) {
                    included = YES;
                    break;
                }
            if (included)
                continue;
            [parts addObject:v];
            CGRect inner = DescendantInk(v, host, 0, YES);
            if (Sane(inner) && inner.size.height >= r.size.height * 0.75 && inner.size.width >= 32)
                r = inner;
            attachment = CGRectUnion(attachment, r);
        }
    BOOL mediaOnly = Sane(attachment) && !Sane(content);
    CGRect box = CGRectUnion(content, attachment);
    if (!Sane(box))
        return;
    // Align reaction groups with the image instead of extending its bubble to the cell margin.
    CGFloat reactionShift = 0;
    if (Sane(reactions)) {
        if (mediaOnly && [roles[@"reactions"] count] == 1) {
            reactionShift = box.origin.x + 4 - reactions.origin.x;
            reactions.origin.x += reactionShift;
        }
        box = CGRectUnion(box, reactions);
    }
    CGFloat x = 0, b = 0;
    if (!FitRow(w, box.size.width, out, reserve, mediaOnly, &x, &b))
        return;
    CGFloat pad = mediaOnly ? 2 : 10, dx = x + pad - box.origin.x;
    CGFloat top, bottom, dy;
    if (!FitBand(h, box.origin.y, CGRectGetMaxY(box), mediaOnly ? 2 : 6,
                 mediaOnly && !Sane(reactions) ? 2 : 6, &top, &bottom, &dy))
        return;
    if (!ValidBubble(w, h, x, x + b) || !isfinite(dx) || fabs(dx) > w || bottom - top < 10)
        return;
    if (hideName && Visible(name) && name != host && ![label isDescendantOfView:name])
        Fade(p, name);
    Shift(p, host, parts, reserve ? portrait : nil, dx, dy);
    if (reactionShift != 0)
        Move(p, [roles[@"reactions"] firstObject], reactionShift, 0);
    BOOL light = [theme[@"light"] boolValue];
    for (UIView *v in roles[@"reaction"])
        if (Visible(v))
            Decorate(p, v, v.bounds.size.height / 2, nil);
    for (UIView *v in roles[@"reply"])
        if (Visible(v))
            Decorate(p, v, 7, [UIColor colorWithWhite:light ? 0 : 1 alpha:0.095]);
    if (Sane(quotation)) {
        CALayer *stripe = [CALayer layer];
        stripe.backgroundColor = RGB(light ? 0x3583B7 : 0x9DDAFF).CGColor;
        stripe.cornerRadius = 1.5;
        stripe.frame = CGRectMake(MAX(x + 3, quotation.origin.x + dx - 5), quotation.origin.y + dy, 3,
                                  quotation.size.height);
        [host.layer addSublayer:stripe];
        [p.undo addObject:^{
          [stripe removeFromSuperlayer];
        }];
    }
    CAGradientLayer *shape = (CAGradientLayer *)p.bubble;
    if (shape.superlayer != host.layer)
        [host.layer insertSublayer:shape atIndex:0];
    UIColor *start = RGB(out ? (light ? 0xDAFAD7 : 0x7252C0) : (light ? 0xFFFFFF : 0x24292F));
    UIColor *end = RGB(out ? (light ? 0xC5F2D8 : 0xA54FB0) : (light ? 0xF8FBFF : 0x1F282B));
    shape.colors =
        @[ (id)[start colorWithAlphaComponent:0.96].CGColor, (id)[end colorWithAlphaComponent:0.95].CGColor ];
    shape.frame = CGRectMake(x, top, b, bottom - top);
    shape.cornerRadius = MIN(16, (bottom - top) * 0.47);
    shape.cornerCurve = kCACornerCurveContinuous;
}

static void PaintRow(UITableViewCell<TKPresentation> *cell) {
    if (![theme[@"active"] boolValue] || !cell.window || ![cell isKindOfClass:target])
        return;
    UIView *host = cell.contentView;
    CGFloat w = host.bounds.size.width, h = host.bounds.size.height;
    if (!ValidBubble(w, h, 0, w)) {
        ClearRow(cell);
        return;
    }
    TKPaint *p = objc_getAssociatedObject(cell, &CellKey);
    UITableView *table = p.table;
    if (!table || ![cell isDescendantOfView:table]) {
        UIView *parent = cell.superview;
        while (parent && ![parent isKindOfClass:UITableView.class])
            parent = parent.superview;
        table = (UITableView *)parent;
    }
    if (!table)
        return;
    PaintTable(table);
    NSDictionary *hint = [cell respondsToSelector:@selector(message)] ? cell.message : nil;
    if (![hint isKindOfClass:NSDictionary.class] || [hint[@"tkStandalone"] isEqual:@YES] ||
        [hint[@"isFirstForumPostMessage"] isEqual:@YES]) {
        ClearRow(cell);
        return;
    }
    if (!p) {
        p = [TKPaint new];
        p.base = cell.backgroundColor;
        p.fill = host.backgroundColor;
        // Host layout owns the complete subview list, including on subsequent passes.
        // A delegate-free layer has no UIView frame for that layout to reposition.
        p.bubble = [CAGradientLayer layer];
        p.undo = [NSMutableArray array];
        objc_setAssociatedObject(cell, &CellKey, p, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [rows addObject:cell];
    }
    p.table = table;
    if (![cell.backgroundColor isEqual:UIColor.clearColor])
        cell.backgroundColor = UIColor.clearColor;
    if (![host.backgroundColor isEqual:UIColor.clearColor])
        host.backgroundColor = UIColor.clearColor;
    [p.bubble removeFromSuperlayer];
    RestoreDetails(p);
    NSDictionary *model = hint;
    BOOL direct = [model[@"tkDirect"] isEqual:@YES];
    BOOL compact = direct && ![theme[@"showPortraits"] boolValue];
    UIView *portrait = [cell respondsToSelector:@selector(avatarContainer)] ? cell.avatarContainer : nil;
    if (compact && portrait && portrait != host && [portrait isDescendantOfView:host] && portrait.alpha > 0) {
        p.portrait = portrait;
        p.opacity = portrait.alpha;
        portrait.alpha = 0;
    }
    if (![theme[@"bubbles"] boolValue] || ![model[@"tkOutgoing"] isKindOfClass:NSNumber.class])
        return;
    LayoutRow(cell, p, model, [model[@"tkOutgoing"] boolValue], compact, portrait);
}
static void RefreshTables(void) {
    for (UITableView *t in tables.allObjects)
        ClearTable(t);
    for (UITableViewCell *c in rows.allObjects) {
        ClearRow(c);
        [c setNeedsLayout];
    }
}
static void InvalidateVisible(UIView *v) {
    if (v.hidden)
        return;
    if ([v isKindOfClass:target]) {
        [v setNeedsLayout];
        return;
    }
    for (UIView *child in v.subviews)
        InvalidateVisible(child);
}
static BOOL InstallTheme(Class cls) {
    if (!cls || cls == UITableViewCell.class || ![cls isSubclassOfClass:UITableViewCell.class] ||
        ![cls instancesRespondToSelector:@selector(contentLabel)])
        return NO;
    if (target)
        return target == cls;
    SEL s = @selector(layoutSubviews);
    Method m = class_getInstanceMethod(cls, s);
    void (*base)(id, SEL) = (void (*)(id, SEL))method_getImplementation(m);
    IMP paint = imp_implementationWithBlock(^(UITableViewCell *cell) {
      TKPaint *previous = objc_getAssociatedObject(cell, &CellKey);
      if (previous)
          RestoreDetails(previous);
      base(cell, s);
      [CATransaction begin];
      [CATransaction setDisableActions:YES];
      @try {
          PaintRow((UITableViewCell<TKPresentation> *)cell);
      } @catch (NSException *error) {
          ClearRow(cell);
      } @finally {
          [CATransaction commit];
      }
    });
    if (!class_addMethod(cls, s, paint, method_getTypeEncoding(m))) {
        imp_removeBlock(paint);
        return NO;
    }
    target = cls;
    rows = [NSHashTable weakObjectsHashTable];
    tables = [NSHashTable weakObjectsHashTable];
    return YES;
}
@interface TKPhotoPicker : NSObject <PHPickerViewControllerDelegate>
@property(nonatomic) NSUInteger ticket;
@end
static TKPhotoPicker *pickerOwner;
@implementation TKPhotoPicker
- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    NSUInteger ticket = self.ticket;
    [picker dismissViewControllerAnimated:YES completion:nil];
    pickerOwner = nil;
    NSItemProvider *provider = results.firstObject.itemProvider;
    if (![provider canLoadObjectOfClass:UIImage.class]) {
        Status(@"cancel");
        return;
    }
    [provider loadObjectOfClass:UIImage.class
              completionHandler:^(id<NSItemProviderReading> obj, NSError *err) {
                UIImage *image = (UIImage *)obj;
                CGFloat cap = MAX(image.size.width, image.size.height);
                NSData *data = nil;
                if (cap > 0 && !err) {
                    CGFloat scale = MIN(1, 2048 / cap);
                    CGSize fit = CGSizeMake(MAX(1, round(image.size.width * scale)),
                                            MAX(1, round(image.size.height * scale)));
                    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
                    fmt.scale = 1;
                    fmt.opaque = YES;
                    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:fit
                                                                                        format:fmt];
                    UIImage *copy = [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
                      [image drawInRect:(CGRect){CGPointZero, fit}];
                    }];
                    data = UIImageJPEGRepresentation(copy, 0.87);
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                  if (generation != ticket)
                      return;
                  NSURL *url = PhotoURL();
                  if (!url || ![data writeToURL:url
                                        options:NSDataWritingAtomic | NSDataWritingFileProtectionComplete
                                          error:NULL]) {
                      Status(@"failed");
                      return;
                  }
                  [url setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:NULL];
                  photo = [UIImage imageWithData:data];
                  theme = [theme mutableCopy];
                  [(NSMutableDictionary *)theme setObject:@"photo" forKey:@"wall"];
                  RefreshTables();
                  Status(@"saved");
                });
              }];
}
@end
static void ApplyTableTheme(void) {
    NSString *request = [NSUserDefaults.standardUserDefaults stringForKey:@"UIKitTableTheme"];
    if (!request || request.length > 1024 || [request isEqual:previousTheme])
        return;
    previousTheme = request;
    NSDictionary *value =
        [NSJSONSerialization JSONObjectWithData:[request dataUsingEncoding:NSUTF8StringEncoding]
                                        options:0
                                          error:NULL];
    if (![value isKindOfClass:NSDictionary.class] || ![value[@"key"] isKindOfClass:NSString.class])
        return;
    generation++;
    theme = value;
    RefreshTables();
    if (![theme[@"active"] boolValue]) {
        photo = nil;
        return;
    }
    if (!InstallTheme(NSClassFromString(theme[@"cell"]))) {
        Status(@"unsupported");
        return;
    }
    if ([theme[@"remove"] boolValue]) {
        NSURL *url = PhotoURL();
        if (url)
            [NSFileManager.defaultManager removeItemAtURL:url error:NULL];
        photo = nil;
    }
    if (!photo && [theme[@"wall"] isEqual:@"photo"])
        photo = [UIImage imageWithContentsOfFile:PhotoURL().path];
    UIWindow *win = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if (s.activationState != UISceneActivationStateForegroundActive ||
            ![s isKindOfClass:UIWindowScene.class])
            continue;
        for (UIWindow *window in ((UIWindowScene *)s).windows)
            if (window.isKeyWindow)
                win = window;
    }
    if (win)
        InvalidateVisible(win);
    if (![theme[@"pick"] boolValue]) {
        Status(@"ready");
        return;
    }
    UIViewController *root = win.rootViewController;
    while (root.presentedViewController)
        root = root.presentedViewController;
    if (!root || pickerOwner) {
        Status(@"busy");
        return;
    }
    PHPickerConfiguration *config = [[PHPickerConfiguration alloc] init];
    config.selectionLimit = 1;
    config.filter = PHPickerFilter.imagesFilter;
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:config];
    pickerOwner = [TKPhotoPicker new];
    pickerOwner.ticket = generation;
    picker.delegate = pickerOwner;
    [root presentViewController:picker animated:YES completion:nil];
}

static void CheckRequest(void) {
    @try {
        ApplyTableTheme();
    } @catch (NSException *error) {
        theme = nil;
        RefreshTables();
    }
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSString *key = [defaults stringForKey:Request];
    if (!key.length || key.length > 64 || [key isEqualToString:lastRequest])
        return;
    lastRequest = [key copy];
    [installed removeFromSuperview];
    NSString *status;
    @try {
        status = Probe();
    } @catch (NSException *exception) {
        status = @"rejected";
    }
    [defaults setObject:[NSString stringWithFormat:@"%@:%@", key, status] forKey:Reply];
}

__attribute__((constructor)) static void GateStart(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
      NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
      previousTheme = [defaults stringForKey:@"UIKitTableTheme"];
      lastRequest = [[defaults stringForKey:Request] copy];
      [NSNotificationCenter.defaultCenter
          addObserverForName:NSUserDefaultsDidChangeNotification
                      object:defaults
                       queue:nil
                  usingBlock:^(NSNotification *note) {
                    // Defer until the initiating defaults transaction has finished.
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 150 * NSEC_PER_MSEC),
                                   dispatch_get_main_queue(), ^{
                                     CheckRequest();
                                   });
                  }];
    });
}
