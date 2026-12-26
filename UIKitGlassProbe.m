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
@property(nonatomic, readonly) UIView *timestampLabel;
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
    CGFloat pad = media ? 2 : 13;
    *width = ceil(ink) + 2 * pad;
    if (*width > w - minX - 10)
        return 0;
    *x = outgoing ? w - 10 - *width : minX;
    return 1;
}
// Concentric corner radius: outer bubble radius minus inset distance between border and media.
static CGFloat ConcentricRadius(CGFloat outer, CGFloat dist) {
    if (!isfinite(outer) || !isfinite(dist))
        return 6;
    return dist > 12 ? 7 : fmax(1.5, outer - fmax(0, dist));
}
// Extra height reserved in sizeThatFits: so bubbles, replies, and bottom-right timestamps fit cleanly.
static CGFloat ExtraCellHeight(BOOL isFirst, BOOL hideName, BOOL hasText, BOOL bare, BOOL hasReply,
                               BOOL wrapTime) {
    CGFloat extra = hasReply ? 32 : 0;
    if (bare) {
        if (!isFirst)
            extra += 4;
    } else if (!hasText) {
        if (!isFirst)
            extra += 6;
    } else {
        extra += !isFirst ? 16 : (!hideName ? 10 : 2);
        if (wrapTime)
            extra += 14;
    }
    return extra;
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
    if (Sane(ink) && ink.size.width <= r.size.width + 4 && ink.origin.x >= -4) {
        CGFloat ox = MAX(0, ink.origin.x);
        r.origin.x += ox;
        r.size.width = MIN(r.size.width - ox + 2, ceil(ink.size.width));
        if (ink.size.height > 0 && ink.size.height <= r.size.height + 4 && ink.origin.y >= -4) {
            CGFloat oy = MAX(0, ink.origin.y);
            r.origin.y += oy;
            r.size.height = ceil(ink.size.height);
        }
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
    if (!v || v.alpha == 0)
        return;
    CGFloat alpha = v.alpha;
    [p.undo addObject:^{
      if (v.alpha == 0)
          v.alpha = alpha;
    }];
    v.alpha = 0;
}
static UIBezierPath *CornerPath(CGRect r, CGFloat tl, CGFloat tr, CGFloat bl, CGFloat br) {
    CGFloat w = r.size.width, h = r.size.height;
    CGFloat cap = MIN(w, h) * 0.5;
    tl = MAX(0, MIN(tl, cap));
    tr = MAX(0, MIN(tr, cap));
    bl = MAX(0, MIN(bl, cap));
    br = MAX(0, MIN(br, cap));
    CGFloat x0 = r.origin.x, y0 = r.origin.y, x1 = x0 + w, y1 = y0 + h;
    UIBezierPath *path = [UIBezierPath bezierPath];
    [path moveToPoint:CGPointMake(x0 + tl, y0)];
    [path addLineToPoint:CGPointMake(x1 - tr, y0)];
    if (tr > 0)
        [path addArcWithCenter:CGPointMake(x1 - tr, y0 + tr)
                        radius:tr
                    startAngle:-M_PI_2
                      endAngle:0
                     clockwise:YES];
    [path addLineToPoint:CGPointMake(x1, y1 - br)];
    if (br > 0)
        [path addArcWithCenter:CGPointMake(x1 - br, y1 - br)
                        radius:br
                    startAngle:0
                      endAngle:M_PI_2
                     clockwise:YES];
    [path addLineToPoint:CGPointMake(x0 + bl, y1)];
    if (bl > 0)
        [path addArcWithCenter:CGPointMake(x0 + bl, y1 - bl)
                        radius:bl
                    startAngle:M_PI_2
                      endAngle:M_PI
                     clockwise:YES];
    [path addLineToPoint:CGPointMake(x0, y0 + tl)];
    if (tl > 0)
        [path addArcWithCenter:CGPointMake(x0 + tl, y0 + tl)
                        radius:tl
                    startAngle:M_PI
                      endAngle:-M_PI_2
                     clockwise:YES];
    [path closePath];
    return path;
}
static void AddSublayer(TKPaint *p, CALayer *parent, CALayer *layer, BOOL back) {
    if (!parent || !layer)
        return;
    if (back)
        [parent insertSublayer:layer atIndex:0];
    else
        [parent addSublayer:layer];
    [p.undo addObject:^{
      [layer removeFromSuperlayer];
    }];
}
static void ClearInnerRadius(TKPaint *p, UIView *v, NSInteger depth) {
    if (!v || depth > 3)
        return;
    CALayer *l = v.layer;
    if (l.cornerRadius > 0) {
        CGFloat oldR = l.cornerRadius;
        [p.undo addObject:^{
          l.cornerRadius = oldR;
        }];
        l.cornerRadius = 0;
    }
    for (UIView *child in v.subviews)
        ClearInnerRadius(p, child, depth + 1);
}
static void MaskView(TKPaint *p, UIView *v, CGRect localBounds, CGFloat tl, CGFloat tr, CGFloat bl,
                     CGFloat br) {
    if (!v || !Sane(localBounds))
        return;
    CALayer *l = v.layer;
    CALayer *oldMask = l.mask;
    CGFloat oldRadius = l.cornerRadius;
    BOOL oldClips = l.masksToBounds;
    [p.undo addObject:^{
      l.mask = oldMask;
      l.cornerRadius = oldRadius;
      l.masksToBounds = oldClips;
    }];
    CAShapeLayer *mask = [CAShapeLayer layer];
    mask.path = CornerPath(localBounds, tl, tr, bl, br).CGPath;
    l.cornerRadius = 0;
    l.masksToBounds = YES;
    l.mask = mask;
}
static CGSize MeasureText(NSString *str, UIFont *font, CGFloat maxW) {
    if (!str.length || !font)
        return CGSizeZero;
    CGRect r = [str boundingRectWithSize:CGSizeMake(maxW, CGFLOAT_MAX)
                                 options:NSStringDrawingUsesLineFragmentOrigin
                              attributes:@{NSFontAttributeName : font}
                                 context:nil];
    return CGSizeMake(ceil(r.size.width), ceil(r.size.height));
}
static CATextLayer *MakeTextLayer(NSString *str, UIFont *font, UIColor *color, CGRect frame, CGFloat scale,
                                  BOOL truncate) {
    CATextLayer *tl = [CATextLayer layer];
    tl.contentsScale = scale;
    tl.wrapped = NO;
    tl.truncationMode = truncate ? kCATruncationEnd : kCATruncationNone;
    tl.alignmentMode = kCAAlignmentLeft;
    tl.font = (__bridge CFTypeRef)font;
    tl.fontSize = font.pointSize;
    tl.foregroundColor = color.CGColor;
    tl.string = str;
    tl.frame = frame;
    return tl;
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
static void Shift(TKPaint *p, UIView *root, NSSet<UIView *> *parts, NSSet<UIView *> *exclude, CGFloat dx,
                  CGFloat dy) {
    for (UIView *v in root.subviews) {
        if ([exclude containsObject:v])
            continue;
        BOOL used = NO;
        for (UIView *part in parts)
            if (part == v || [part isDescendantOfView:v]) {
                used = YES;
                break;
            }
        if (!used)
            continue;
        BOOL blocks = NO;
        for (UIView *ex in exclude)
            if ([ex isDescendantOfView:v]) {
                blocks = YES;
                break;
            }
        if (blocks)
            Shift(p, v, parts, exclude, dx, dy);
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
static void DrawQuote(TKPaint *p, UIView *host, CGRect rect, NSString *author, NSString *preview,
                      BOOL out, BOOL light, CGFloat scale, BOOL standalone) {
    if (!Sane(rect) || rect.size.width < 24 || rect.size.height < 20)
        return;
    CALayer *bg = [CALayer layer];
    bg.frame = rect;
    bg.cornerRadius = standalone ? 10 : 8;
    bg.cornerCurve = kCACornerCurveContinuous;
    if (standalone) {
        bg.backgroundColor = light ? [UIColor colorWithRed:0.94 green:0.95 blue:0.97 alpha:0.92].CGColor
                                   : [UIColor colorWithRed:0.10 green:0.12 blue:0.15 alpha:0.88].CGColor;
    } else if (out) {
        bg.backgroundColor = light ? [UIColor colorWithRed:0.10 green:0.42 blue:0.18 alpha:0.10].CGColor
                                   : [UIColor colorWithWhite:1 alpha:0.14].CGColor;
    } else {
        bg.backgroundColor = light ? [UIColor colorWithWhite:0 alpha:0.06].CGColor
                                   : [UIColor colorWithWhite:1 alpha:0.09].CGColor;
    }
    AddSublayer(p, host.layer, bg, NO);

    UIColor *accent = (out && !standalone && !light)
                          ? [UIColor colorWithWhite:1 alpha:0.92]
                          : RGB(light ? 0x1D7AD8 : 0x6BB6FF);
    CALayer *stripe = [CALayer layer];
    stripe.frame = CGRectMake(rect.origin.x + 5, rect.origin.y + 5, 2.5, rect.size.height - 10);
    stripe.cornerRadius = 1.25;
    stripe.backgroundColor = accent.CGColor;
    AddSublayer(p, host.layer, stripe, NO);

    CGFloat textX = rect.origin.x + 12;
    CGFloat textW = MAX(10, rect.size.width - 18);
    UIFont *authorFont = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    UIFont *bodyFont = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    UIColor *bodyColor = (out && !standalone && !light)
                             ? [UIColor colorWithWhite:1 alpha:0.84]
                             : (light ? RGB(0x2D3138) : [UIColor colorWithWhite:1 alpha:0.78]);
    CATextLayer *aLayer = MakeTextLayer(author, authorFont, accent,
                                        CGRectMake(textX, rect.origin.y + 4, textW, 14), scale, YES);
    CATextLayer *bLayer = MakeTextLayer(preview, bodyFont, bodyColor,
                                        CGRectMake(textX, rect.origin.y + 18, textW, 14), scale, YES);
    AddSublayer(p, host.layer, aLayer, NO);
    AddSublayer(p, host.layer, bLayer, NO);
}
static void DrawTimePill(TKPaint *p, UIView *host, NSString *timeStr, CGFloat rightX, CGFloat bottomY,
                         CGFloat scale, CGFloat alphaBg) {
    if (!timeStr.length)
        return;
    UIFont *tf = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    CGSize ts = MeasureText(timeStr, tf, 80);
    CGFloat pw = ts.width + 10, ph = 18;
    CGRect pr = CGRectMake(rightX - pw, bottomY - ph, pw, ph);
    if (!Sane(pr))
        return;
    CALayer *pill = [CALayer layer];
    pill.frame = pr;
    pill.cornerRadius = ph * 0.5;
    pill.backgroundColor = [UIColor colorWithWhite:0 alpha:alphaBg].CGColor;
    AddSublayer(p, host.layer, pill, NO);
    CATextLayer *tl = MakeTextLayer(
        timeStr, tf, [UIColor colorWithWhite:1 alpha:0.95],
        CGRectMake(pr.origin.x + 5, pr.origin.y + (ph - ts.height) * 0.5 - 0.5, ts.width + 1, ts.height),
        scale, NO);
    AddSublayer(p, host.layer, tl, NO);
}
static void LayoutRow(UITableViewCell<TKPresentation> *cell, TKPaint *p, NSDictionary *model, BOOL out,
                      BOOL compact, UIView *portrait) {
    UIView *host = cell.contentView;
    CGFloat w = host.bounds.size.width, h = host.bounds.size.height;
    if (!ValidBubble(w, h, 0, w))
        return;
    CGFloat scale = host.traitCollection.displayScale > 0 ? host.traitCollection.displayScale : 3.0;
    BOOL light = [theme[@"light"] boolValue];
    BOOL reserve = !compact;
    CGFloat minX = reserve ? 54 : 10;
    CGFloat maxRowW = w - minX - 10;
    if (maxRowW < 80)
        return;

    UIView *label = cell.contentLabel;
    UIView *name = [cell respondsToSelector:@selector(usernameContainer)] ? cell.usernameContainer : nil;
    UIView *topTime = [cell respondsToSelector:@selector(timestampLabel)] ? cell.timestampLabel : nil;
    if (Visible(topTime) && topTime != host && ![label isDescendantOfView:topTime])
        Fade(p, topTime);

    BOOL hideName = [model[@"tkDirect"] boolValue] || out;
    if (hideName && Visible(name) && name != host && ![label isDescendantOfView:name])
        Fade(p, name);

    CGRect text = Ink(label, host), title = hideName ? CGRectNull : FrameIn(name, host);
    NSMutableDictionary *roles = [NSMutableDictionary dictionary];
    Scan(host, theme[@"roles"], roles, 0, label);

    UIView *replyView = [roles[@"reply"] firstObject];
    CGRect replyOrig = replyView ? FrameIn(replyView, host) : CGRectNull;
    BOOL hasReply = replyView != nil && Sane(replyOrig);

    NSMutableSet<UIView *> *bodyParts = [NSMutableSet set];
    NSMutableSet<UIView *> *mediaParts = [NSMutableSet set];
    NSMutableSet<UIView *> *reactParts = [NSMutableSet set];
    CGRect content = CGRectNull, attachment = CGRectNull, reactions = CGRectNull;

    BOOL noText = [model[@"tkNoText"] isEqual:@YES];
    if (Sane(text) && !noText) {
        [bodyParts addObject:label];
        content = text;
    }
    if (!hideName && Sane(title)) {
        [bodyParts addObject:name];
        CGRect letters = DescendantInk(name, host, 0, NO);
        content = CGRectUnion(content, Sane(letters) ? letters : title);
    }

    for (UIView *v in roles[@"reaction"]) {
        CGRect r = FrameIn(v, host);
        if (Sane(r)) {
            reactions = CGRectUnion(reactions, r);
            [reactParts addObject:v];
            Decorate(p, v, v.bounds.size.height * 0.5, nil);
        }
    }
    for (UIView *v in roles[@"reactions"]) {
        CGRect r = FrameIn(v, host);
        if (!Sane(r))
            continue;
        [reactParts addObject:v];
        if (!Sane(reactions)) {
            for (UIView *child in v.subviews) {
                CGRect f = FrameIn(child, host);
                if (Sane(f))
                    reactions = CGRectUnion(reactions, f);
            }
        }
    }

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
            [mediaParts addObject:v];
        }
    NSArray *extras = [cell respondsToSelector:@selector(accessoryViews)] ? cell.accessoryViews : nil;
    if ([extras isKindOfClass:NSArray.class])
        for (id entry in extras) {
            if (![entry isKindOfClass:UIView.class])
                continue;
            UIView *v = entry;
            if (replyView && (v == replyView || [v isDescendantOfView:replyView] || [replyView isDescendantOfView:v]))
                continue;
            CGRect r = FrameIn(v, host);
            if (!Sane(r))
                continue;
            BOOL included = NO;
            for (UIView *part in mediaParts)
                if (v == part || [part isDescendantOfView:v] || [v isDescendantOfView:part]) {
                    included = YES;
                    break;
                }
            if (!included)
                for (UIView *part in reactParts)
                    if (v == part || [part isDescendantOfView:v] || [v isDescendantOfView:part]) {
                        included = YES;
                        break;
                    }
            if (included)
                continue;
            [mediaParts addObject:v];
            CGRect inner = DescendantInk(v, host, 0, YES);
            if (Sane(inner) && inner.size.height >= r.size.height * 0.75 && inner.size.width >= 32)
                r = inner;
            attachment = CGRectUnion(attachment, r);
        }

    NSMutableSet<UIView *> *exclude = [NSMutableSet set];
    if (reserve && portrait)
        [exclude addObject:portrait];
    if (replyView)
        [exclude addObject:replyView];

    NSString *timeStr = [model[@"tkTime"] isKindOfClass:NSString.class] ? model[@"tkTime"] : nil;
    UIFont *timeFont = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    CGSize timeSz = MeasureText(timeStr, timeFont, 80);

    NSString *replyAuthor =
        ([model[@"tkReplyAuthor"] isKindOfClass:NSString.class] && [model[@"tkReplyAuthor"] length])
            ? model[@"tkReplyAuthor"]
            : @"Ответ";
    NSString *replyText =
        ([model[@"tkReplyText"] isKindOfClass:NSString.class] && [model[@"tkReplyText"] length])
            ? model[@"tkReplyText"]
            : @"Сообщение";
    CGFloat quoteH = 36;
    CGFloat quoteNaturalW = 0;
    if (hasReply) {
        for (UIView *sub in replyView.subviews)
            Fade(p, sub);
        UIColor *oldBg = replyView.backgroundColor;
        [p.undo addObject:^{
          replyView.backgroundColor = oldBg;
        }];
        replyView.backgroundColor = [UIColor colorWithWhite:1 alpha:0.01];
        CGSize aSz = MeasureText(replyAuthor, [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold], 320);
        CGSize bSz = MeasureText(replyText, [UIFont systemFontOfSize:12 weight:UIFontWeightRegular], 320);
        quoteNaturalW = ceil(fmax(90, fmax(aSz.width, bSz.width) + 20));
    }

    BOOL hasText = Sane(text) && !noText;
    BOOL bare = [model[@"tkSticker"] isEqual:@YES] || [model[@"tkEmojiOnly"] isEqual:@YES] ||
                [model[@"tkBareMedia"] isEqual:@YES] ||
                (Sane(attachment) && !hasText && attachment.size.width < 115 && attachment.size.height < 115);

    // Mode A: Bare stickers, emoji-only messages, WebP, and small images (< 115pt)
    if (bare) {
        CGRect bodyBox = CGRectUnion(content, attachment);
        if (!Sane(bodyBox))
            return;
        NSMutableSet<UIView *> *allBody = [bodyParts mutableCopy];
        [allBody unionSet:mediaParts];
        CGFloat dx = out ? (w - 10 - CGRectGetMaxX(bodyBox)) : (minX - bodyBox.origin.x);
        CGFloat targetTop = 2;
        if (hasReply) {
            CGFloat qw = fmin(maxRowW - 12, quoteNaturalW);
            CGFloat qx = out ? (w - 10 - qw) : minX;
            CGFloat qy = 4;
            Move(p, replyView, qx - replyOrig.origin.x, qy - replyOrig.origin.y);
            DrawQuote(p, host, CGRectMake(qx, qy, qw, quoteH), replyAuthor, replyText, out, light, scale,
                      YES);
            targetTop = qy + quoteH + 6;
        }
        CGFloat dy = hasReply ? (targetTop - bodyBox.origin.y) : 0;
        if (bodyBox.origin.y + dy + bodyBox.size.height > h - 2)
            dy = fmax(0, h - 2 - bodyBox.size.height) - bodyBox.origin.y;
        NSMutableSet<UIView *> *bodyEx = [exclude mutableCopy];
        [bodyEx unionSet:reactParts];
        Shift(p, host, allBody, bodyEx, dx, dy);
        if (Sane(reactions)) {
            CGFloat rx = out ? (w - 10 - reactions.size.width) : minX;
            CGFloat ry = CGRectGetMaxY(bodyBox) + dy + 4;
            if (ry + reactions.size.height > h - 2)
                ry = h - 2 - reactions.size.height;
            NSMutableSet<UIView *> *rEx = [exclude mutableCopy];
            [rEx unionSet:allBody];
            Shift(p, host, reactParts, rEx, rx - reactions.origin.x, ry - reactions.origin.y);
            if (timeStr.length) {
                CGFloat rightX = out ? (w - 10) : fmin(w - 10, rx + reactions.size.width + timeSz.width + 18);
                DrawTimePill(p, host, timeStr, rightX, ry + reactions.size.height, scale, 0.45);
            }
        } else if (timeStr.length) {
            CGFloat rightX = out ? (w - 10) : fmin(w - 10, bodyBox.origin.x + dx + bodyBox.size.width);
            DrawTimePill(p, host, timeStr, rightX, CGRectGetMaxY(bodyBox) + dy, scale, 0.45);
        }
        return;
    }

    // Mode B: Media-only PNG / JPEG / GIF / Video (black outline, concentric corners, dark time pill / chin)
    BOOL mediaOnly = Sane(attachment) && !Sane(content);
    if (mediaOnly) {
        CGFloat d = 2.0;
        CGFloat innerW = ceil(attachment.size.width);
        if (Sane(reactions))
            innerW = fmax(innerW, ceil(reactions.size.width) + timeSz.width + 22);
        CGFloat b = fmin(maxRowW, innerW + 2 * d);
        CGFloat x = out ? (w - 10 - b) : minX;
        CGFloat targetTop = 2;
        if (hasReply) {
            CGFloat qw = fmin(maxRowW - 12, quoteNaturalW);
            CGFloat qx = out ? (w - 10 - qw) : minX;
            CGFloat qy = 4;
            Move(p, replyView, qx - replyOrig.origin.x, qy - replyOrig.origin.y);
            DrawQuote(p, host, CGRectMake(qx, qy, qw, quoteH), replyAuthor, replyText, out, light, scale,
                      YES);
            targetTop = qy + quoteH + 6;
        }
        CGFloat imgTop = targetTop + d;
        CGFloat dy = imgTop - attachment.origin.y;
        CGFloat chinH = Sane(reactions) ? (reactions.size.height + 12) : 0;
        CGFloat imgH = attachment.size.height;
        if (imgTop + imgH + chinH + d > h - 2) {
            dy = fmax(targetTop + d, h - 2 - d - chinH - imgH) - attachment.origin.y;
            imgTop = attachment.origin.y + dy;
        }
        CGFloat imgBottom = imgTop + imgH;
        CGFloat outerTop = imgTop - d;
        CGFloat outerBottom = Sane(reactions) ? (imgBottom + chinH) : (imgBottom + d);
        CGRect outerRect = CGRectMake(x, outerTop, b, outerBottom - outerTop);
        if (!ValidBubble(w, h, x, x + b) || !Sane(outerRect) || outerRect.size.height < 12)
            return;
        CGFloat dx = x + d - attachment.origin.x;
        NSMutableSet<UIView *> *mEx = [exclude mutableCopy];
        [mEx unionSet:reactParts];
        Shift(p, host, mediaParts, mEx, dx, dy);

        CGFloat R = 18.0, tail = 2.0;
        CGFloat tl = R, tr = R, bl = out ? R : tail, br = out ? tail : R;
        CGFloat innerR = ConcentricRadius(R, d);
        CGFloat innerTail = ConcentricRadius(tail, d);
        for (UIView *mv in mediaParts) {
            ClearInnerRadius(p, mv, 0);
            CGRect localBox = [host convertRect:CGRectMake(attachment.origin.x + dx, imgTop,
                                                           attachment.size.width, imgH)
                                         toView:mv];
            if (Sane(localBox)) {
                if (Sane(reactions))
                    MaskView(p, mv, localBox, innerR, innerR, 6, 6);
                else
                    MaskView(p, mv, localBox, innerR, innerR, out ? innerR : innerTail,
                             out ? innerTail : innerR);
            }
        }
        UIBezierPath *outerPath = CornerPath(outerRect, tl, tr, bl, br);
        if (Sane(reactions)) {
            CALayer *chin = [CALayer layer];
            chin.frame = CGRectMake(x, imgBottom - 6, b, outerBottom - (imgBottom - 6));
            UIColor *chinColor = out ? (light ? RGB(0xD2F4D3) : RGB(0x2B2240))
                                     : (light ? RGB(0xFFFFFF) : RGB(0x1E2329));
            chin.backgroundColor = chinColor.CGColor;
            CAShapeLayer *chinMask = [CAShapeLayer layer];
            chinMask.path =
                CornerPath(CGRectMake(0, outerTop - chin.frame.origin.y, b, outerRect.size.height), tl, tr,
                           bl, br)
                    .CGPath;
            chin.mask = chinMask;
            AddSublayer(p, host.layer, chin, YES);

            CGFloat rx = x + 8, ry = imgBottom + 6;
            NSMutableSet<UIView *> *rEx = [exclude mutableCopy];
            [rEx unionSet:mediaParts];
            Shift(p, host, reactParts, rEx, rx - reactions.origin.x, ry - reactions.origin.y);
            if (timeStr.length) {
                UIColor *tc = out ? (light ? RGB(0x3B7A47) : [UIColor colorWithWhite:1 alpha:0.74])
                                  : (light ? RGB(0x7A828C) : [UIColor colorWithWhite:1 alpha:0.52]);
                CATextLayer *tLayer = MakeTextLayer(
                    timeStr, timeFont, tc,
                    CGRectMake(x + b - timeSz.width - 10, outerBottom - 6 - timeSz.height, timeSz.width + 1,
                               timeSz.height),
                    scale, NO);
                AddSublayer(p, host.layer, tLayer, NO);
            }
        } else if (timeStr.length) {
            DrawTimePill(p, host, timeStr, x + b - d - 6, imgBottom - 6, scale, 0.56);
        }
        CAShapeLayer *stroke = [CAShapeLayer layer];
        stroke.path = outerPath.CGPath;
        stroke.fillColor = UIColor.clearColor.CGColor;
        stroke.strokeColor = [UIColor colorWithRed:0.04 green:0.04 blue:0.06 alpha:0.90].CGColor;
        stroke.lineWidth = 2.0;
        AddSublayer(p, host.layer, stroke, NO);
        return;
    }

    // Mode C: Text bubble & Text + Media bubble
    CGRect bodyBox = CGRectUnion(content, attachment);
    if (!Sane(bodyBox))
        return;
    CGFloat maxContentW = fmax(40, maxRowW - 26);
    CGFloat bodyW = bodyBox.size.width;
    BOOL inlineTime = timeStr.length > 0 && !Sane(attachment) && !Sane(reactions) &&
                      ![model[@"tkWrapTime"] isEqual:@YES] && Sane(text) && text.size.height <= 26 &&
                      (text.size.width + 8 + timeSz.width <= maxContentW);
    if (inlineTime)
        bodyW = fmax(bodyW, text.size.width + 8 + timeSz.width);
    if (Sane(reactions))
        bodyW = fmax(bodyW, reactions.size.width + (timeStr.length ? timeSz.width + 12 : 0));
    if (hasReply)
        bodyW = fmax(bodyW, fmin(maxContentW, quoteNaturalW));

    CGFloat x = 0, b = 0;
    if (!FitRow(w, bodyW, out, reserve, NO, &x, &b)) {
        b = fmin(maxRowW, ceil(bodyW) + 26);
        x = out ? (w - 10 - b) : minX;
    }
    BOOL needExtraTimeLine = timeStr.length > 0 && !inlineTime && !Sane(attachment) &&
                             !(Sane(reactions) && reactions.size.width + timeSz.width + 26 <= b);
    CGFloat beforePad = hasReply ? (7 + quoteH + 5) : 8;
    CGFloat afterPad = (needExtraTimeLine ? 22 : 8) + (Sane(reactions) ? (reactions.size.height + 6) : 0);
    CGFloat top = 0, bottom = 0, dy = 0;
    if (!FitBand(h, bodyBox.origin.y, CGRectGetMaxY(bodyBox), beforePad, afterPad, &top, &bottom, &dy))
        return;
    if (!ValidBubble(w, h, x, x + b) || bottom - top < 12)
        return;

    CGFloat dx = x + 13 - bodyBox.origin.x;
    NSMutableSet<UIView *> *allBody = [bodyParts mutableCopy];
    [allBody unionSet:mediaParts];
    NSMutableSet<UIView *> *bodyEx = [exclude mutableCopy];
    [bodyEx unionSet:reactParts];
    Shift(p, host, allBody, bodyEx, dx, dy);

    if (hasReply) {
        CGFloat qw = fmax(24, b - 20);
        CGFloat qx = x + 10;
        CGFloat qy = top + 7;
        Move(p, replyView, qx - replyOrig.origin.x, qy - replyOrig.origin.y);
        DrawQuote(p, host, CGRectMake(qx, qy, qw, quoteH), replyAuthor, replyText, out, light, scale, NO);
    }

    if (Sane(reactions)) {
        CGFloat rx = x + 13;
        CGFloat ry = CGRectGetMaxY(bodyBox) + dy + 6;
        if (ry + reactions.size.height > bottom - 4)
            ry = bottom - 4 - reactions.size.height;
        NSMutableSet<UIView *> *rEx = [exclude mutableCopy];
        [rEx unionSet:allBody];
        Shift(p, host, reactParts, rEx, rx - reactions.origin.x, ry - reactions.origin.y);
    }

    if (Sane(attachment)) {
        CGFloat md = fmax(3, (attachment.origin.x + dx) - x);
        CGFloat mBottom = ConcentricRadius(18.0, md);
        CGFloat mTail = ConcentricRadius(2.0, md);
        for (UIView *mv in mediaParts) {
            ClearInnerRadius(p, mv, 0);
            CGRect localBox = [host convertRect:CGRectMake(attachment.origin.x + dx, attachment.origin.y + dy,
                                                           attachment.size.width, attachment.size.height)
                                         toView:mv];
            if (Sane(localBox)) {
                if (Sane(reactions))
                    MaskView(p, mv, localBox, 8, 8, 6, 6);
                else
                    MaskView(p, mv, localBox, 8, 8, out ? mBottom : mTail, out ? mTail : mBottom);
            }
        }
        if (timeStr.length) {
            if (Sane(reactions)) {
                UIColor *tc = out ? (light ? RGB(0x3B7A47) : [UIColor colorWithWhite:1 alpha:0.74])
                                  : (light ? RGB(0x7A828C) : [UIColor colorWithWhite:1 alpha:0.52]);
                AddSublayer(p, host.layer,
                            MakeTextLayer(timeStr, timeFont, tc,
                                          CGRectMake(x + b - 11 - timeSz.width, bottom - 6 - timeSz.height,
                                                     timeSz.width + 1, timeSz.height),
                                          scale, NO),
                            NO);
            } else {
                DrawTimePill(p, host, timeStr, x + b - 13 - 6, CGRectGetMaxY(attachment) + dy - 6, scale,
                             0.56);
            }
        }
    } else if (timeStr.length) {
        UIColor *tc = out ? (light ? RGB(0x3B7A47) : [UIColor colorWithWhite:1 alpha:0.74])
                          : (light ? RGB(0x7A828C) : [UIColor colorWithWhite:1 alpha:0.52]);
        AddSublayer(p, host.layer,
                    MakeTextLayer(timeStr, timeFont, tc,
                                  CGRectMake(x + b - 11 - timeSz.width, bottom - 6 - timeSz.height,
                                             timeSz.width + 1, timeSz.height),
                                  scale, NO),
                    NO);
    }

    CAGradientLayer *shape = (CAGradientLayer *)p.bubble;
    if (shape.superlayer != host.layer)
        [host.layer insertSublayer:shape atIndex:0];
    UIColor *start = RGB(out ? (light ? 0xDAFAD7 : 0x7252C0) : (light ? 0xFFFFFF : 0x24292F));
    UIColor *end = RGB(out ? (light ? 0xC5F2D8 : 0xA54FB0) : (light ? 0xF8FBFF : 0x1F282B));
    shape.colors =
        @[ (id)[start colorWithAlphaComponent:0.96].CGColor, (id)[end colorWithAlphaComponent:0.95].CGColor ];
    shape.frame = CGRectMake(x, top, b, bottom - top);
    shape.cornerRadius = 0;
    CAShapeLayer *bMask = [CAShapeLayer layer];
    bMask.path =
        CornerPath(CGRectMake(0, 0, b, bottom - top), 18.0, 18.0, out ? 18.0 : 2.0, out ? 2.0 : 18.0).CGPath;
    shape.mask = bMask;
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
    for (UITableView *t in tables.allObjects) {
        ClearTable(t);
        if (t.window) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            @try {
                [t beginUpdates];
                [t endUpdates];
            } @catch (NSException *error) {
                /* table mid-update */
            } @finally {
                [CATransaction commit];
            }
        }
    }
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
    SEL fitSel = @selector(sizeThatFits:);
    Method fitM = class_getInstanceMethod(cls, fitSel);
    if (fitM) {
        CGSize (*baseFit)(id, SEL, CGSize) = (CGSize (*)(id, SEL, CGSize))method_getImplementation(fitM);
        IMP fitImp = imp_implementationWithBlock(^CGSize(UITableViewCell *cell, CGSize fitSize) {
          CGSize sz = baseFit(cell, fitSel, fitSize);
          if (![theme[@"active"] boolValue] || ![theme[@"bubbles"] boolValue] || !isfinite(sz.height) ||
              sz.height < 4)
              return sz;
          @try {
              NSDictionary *model =
                  [cell respondsToSelector:@selector(message)] ? ((id<TKPresentation>)cell).message : nil;
              if (![model isKindOfClass:NSDictionary.class] ||
                  ![model[@"tkOutgoing"] isKindOfClass:NSNumber.class] ||
                  [model[@"tkStandalone"] isEqual:@YES] ||
                  [model[@"isFirstForumPostMessage"] isEqual:@YES])
                  return sz;
              BOOL isFirst = [model[@"isFirst"] boolValue];
              BOOL hideName = [model[@"tkDirect"] isEqual:@YES] || [model[@"tkOutgoing"] boolValue];
              BOOL hasText = ![model[@"tkNoText"] isEqual:@YES];
              BOOL bare = [model[@"tkSticker"] isEqual:@YES] || [model[@"tkEmojiOnly"] isEqual:@YES] ||
                          [model[@"tkBareMedia"] isEqual:@YES];
              BOOL hasReply = [model[@"tkReplyText"] isKindOfClass:NSString.class] ||
                              [model[@"referencedMessage"] isKindOfClass:NSDictionary.class];
              BOOL wrapTime = [model[@"tkWrapTime"] isEqual:@YES];
              CGFloat extra = ExtraCellHeight(isFirst, hideName, hasText, bare, hasReply, wrapTime);
              return CGSizeMake(sz.width, ceil(sz.height + extra));
          } @catch (NSException *error) {
              return sz;
          }
        });
        if (!class_addMethod(cls, fitSel, fitImp, method_getTypeEncoding(fitM)))
            imp_removeBlock(fitImp);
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
