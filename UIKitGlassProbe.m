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
#import <objc/runtime.h>

// Generic host contract: a named UITableViewCell subclass with optional presentation hints.
// No global UIKit hooks. Never reparent a cell's controls or alter its hit testing.
@protocol TKPresentation <NSObject>
@property(nonatomic, readonly) NSDictionary *message;
@property(nonatomic, readonly) UIView *contentLabel;
@property(nonatomic, readonly) UIView *avatarContainer;
@property(nonatomic, readonly) UIView *messageContainer;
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
@property(nonatomic, weak) UIView *shifted;
@property(nonatomic) CGAffineTransform offset;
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
    if (p.portrait && p.portrait.alpha == 0)
        p.portrait.alpha = p.opacity;
    p.portrait = nil;
    if (p.shifted && CGAffineTransformEqualToTransform(p.shifted.transform, p.offset))
        p.shifted.transform = CGAffineTransformIdentity;
    p.shifted = nil;
}
static void ClearRow(UITableViewCell *cell) {
    TKPaint *p = objc_getAssociatedObject(cell, &CellKey);
    if (!p)
        return;
    RestoreDetails(p);
    [p.shape removeFromSuperview];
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
static void PaintRow(UITableViewCell<TKPresentation> *cell) {
    if (![theme[@"active"] boolValue] || !cell.window || ![cell isKindOfClass:target])
        return;
    UIView *host = cell.contentView;
    CGFloat w = host.bounds.size.width, h = host.bounds.size.height;
    if (w < 160 || h < 12) {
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
    if (!p) {
        p = [TKPaint new];
        p.base = cell.backgroundColor;
        p.fill = host.backgroundColor;
        p.shape = [UIView new];
        p.shape.userInteractionEnabled = NO;
        p.shape.accessibilityElementsHidden = YES;
        [host insertSubview:p.shape atIndex:0];
        objc_setAssociatedObject(cell, &CellKey, p, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [rows addObject:cell];
    }
    p.table = table;
    if (![cell.backgroundColor isEqual:UIColor.clearColor])
        cell.backgroundColor = UIColor.clearColor;
    if (![host.backgroundColor isEqual:UIColor.clearColor])
        host.backgroundColor = UIColor.clearColor;
    UIView *shape = p.shape;
    RestoreDetails(p);
    NSDictionary *model = [cell respondsToSelector:@selector(message)] ? cell.message : nil;
    if (![model isKindOfClass:NSDictionary.class])
        model = nil;
    BOOL direct = [model[@"tkDirect"] isEqual:@YES];
    BOOL compact = direct && ![theme[@"showPortraits"] boolValue];
    UIView *portrait = [cell respondsToSelector:@selector(avatarContainer)] ? cell.avatarContainer : nil;
    if (compact && portrait && portrait != host && [portrait isDescendantOfView:host] &&
        portrait.alpha > 0) {
        p.portrait = portrait;
        p.opacity = portrait.alpha;
        portrait.alpha = 0;
    }
    shape.hidden = ![theme[@"bubbles"] boolValue];
    if (shape.hidden)
        return;
    id side = model[@"tkOutgoing"] ?: model[@"isMe"] ?: model[@"isOutgoing"] ?: model[@"isCurrentUser"];
    BOOL out = [side isKindOfClass:NSNumber.class] && [side boolValue];
    BOOL light = [theme[@"light"] boolValue];
    BOOL purple = [theme[@"wall"] isEqual:@"plum"];
    UIColor *color =
        RGB(out ? (light ? 0xD4F7C2 : (purple ? 0x694293 : 0x255B81)) : (light ? 0xFFFFFF : 0x222B36));
    shape.backgroundColor = [color colorWithAlphaComponent:0.97];
    UIView *label = [cell respondsToSelector:@selector(contentLabel)] ? cell.contentLabel : nil;
    UIView *name = [cell respondsToSelector:@selector(usernameContainer)] ? cell.usernameContainer : nil;
    CGFloat left = 9, right = w - 10;
    if (Visible(label) && [label isDescendantOfView:host]) {
        CGRect text = [label convertRect:label.bounds toView:host];
        if (CGRectGetMinX(text) > 34 && CGRectGetMinX(text) < w / 3)
            left = CGRectGetMinX(text) - 9;
        // Tighten only a simple single-line cell. Rich content keeps its full width.
        if ((!out || compact) && !Visible(name) && h < 43 && text.size.height > 10 &&
            h - text.size.height < 17) {
            CGSize size = [label sizeThatFits:CGSizeMake(text.size.width, CGFLOAT_MAX)];
            if (size.width > 4 && size.height <= text.size.height + 2)
                right = MIN(right, MAX(left + 45, text.origin.x + size.width + 16));
        }
    } else if ([cell respondsToSelector:@selector(avatarContainer)] && Visible(cell.avatarContainer)) {
        left = MAX(9, MIN(w / 5, CGRectGetMaxX([cell.avatarContainer convertRect:cell.avatarContainer.bounds
                                                                          toView:host]) +
                                     3));
    }
    // Translate a whole container, never an individual label in a rich row.
    // Keep the original width for multiline, attachment and interactive rows.
    UIView *body = [cell respondsToSelector:@selector(messageContainer)] ? cell.messageContainer : nil;
    BOOL movable = compact && body && body != host && [body isDescendantOfView:host] &&
                   CGAffineTransformIsIdentity(body.transform) && [label isDescendantOfView:body] &&
                   (!Visible(name) || [name isDescendantOfView:body]);
    if (movable && ((!out && left > 10) || (out && right < w - 10))) {
        CGFloat dx = out ? w - 6 - right : 9 - left;
        p.shifted = body;
        p.offset = CGAffineTransformMakeTranslation(dx, 0);
        body.transform = p.offset;
        left += dx;
        right += dx;
    }
    if (out)
        right = w - 5;
    shape.frame = CGRectMake(left, 1, right - left, h - 2);
    shape.layer.cornerRadius = MIN(16, (h - 2) * 0.44);
    shape.layer.maskedCorners = kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner |
                                (out ? kCALayerMinXMaxYCorner : kCALayerMaxXMaxYCorner);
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
      base(cell, s);
      @try {
          PaintRow((UITableViewCell<TKPresentation> *)cell);
      } @catch (NSException *error) {
          ClearRow(cell);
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
    if (!request || request.length > 512 || [request isEqual:previousTheme])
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
