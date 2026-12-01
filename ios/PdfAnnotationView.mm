#import "PdfAnnotationView.h"

#import <react/renderer/components/RNPdfAnnotationViewSpec/ComponentDescriptors.h>
#import <react/renderer/components/RNPdfAnnotationViewSpec/EventEmitters.h>
#import <react/renderer/components/RNPdfAnnotationViewSpec/Props.h>
#import <react/renderer/components/RNPdfAnnotationViewSpec/RCTComponentViewHelpers.h>

#import "RCTFabricComponentsPlugins.h"

using namespace facebook::react;

@interface PdfAnnotationView () <RCTPdfAnnotationViewViewProtocol>

@end

@implementation PdfAnnotationView {
    CustomPdfView * _view;
    PKCanvasView * _canvasView;
    PencilKitCoordinator * _pencilKitCoordinator;
    RoundedTriangleAnnotation *firstLinkAnnotation;
    NSUInteger firstLinkPageIndex;
    NSUInteger _thumbnailGeneration;
    // The annotation file currently loaded into _canvasView. Diff-based
    // annotationFile handling misses reloads when a recycled view's
    // remembered props equal the new ones (same game reopened), leaving the
    // canvas empty while ink sits on disk.
    NSString *_loadedCanvasAnnotationFile;
    // The annotation file the props ask for; loaded once the canvas is on
    // screen with a size (see loadCanvasDrawingIfReady).
    NSString *_wantedCanvasAnnotationFile;
    // Zoom the reader chose, as a multiple of size-to-fit, and the page it was
    // chosen on. Page turns (buttons or swipes) re-apply it instead of letting
    // the new page come in fitted.
    CGFloat _userZoom;
    NSInteger _zoomPageIndex;
    CGRect _lastPageRect;
    // Canvas mode: the React view can be far larger than the screen (a whole
    // table) and is panned and zoomed by an ancestor transform. PencilKit
    // allocates its render buffers at the canvas view's own size, so a canvas
    // as big as the table cost gigabytes. The canvas view therefore only ever
    // covers the part of _canvasHost that is on screen, scrolled and zoomed
    // so its content stays where it belongs (see syncCanvasViewport).
    UIView *_canvasHost;
    CADisplayLink *_viewportLink;
    BOOL _applyingViewport;
    CGFloat _canvasZoom;
    CGFloat _seenHostScale;
    CFTimeInterval _hostScaleChangedAt;
    CGRect _appliedVisible;
    CGFloat _appliedZoom;
    CGPoint _wantedCanvasOffset;
}

// Never recycle: Fabric deletes-then-creates in one commit and hands the new
// instance the same native view (LIFO pool). Its PencilKitCoordinator kept the
// previous tab's ink canvases, so strokes leaked between tabs, and with
// unchanged props the new tab's ink was never reloaded ("pages deleted").
// A fresh view per mount loads its own document and ink.
+ (BOOL)shouldBeRecycled
{
    return NO;
}

- (PKCanvasViewDrawingPolicy)resolvedDrawingPolicyForToolPickerVisible:(BOOL)toolPickerVisible {
    if (!toolPickerVisible) {
        return PKCanvasViewDrawingPolicyPencilOnly;
    }
    return UIPencilInteraction.prefersPencilOnlyDrawing
        ? PKCanvasViewDrawingPolicyPencilOnly
        : PKCanvasViewDrawingPolicyAnyInput;
}

- (void)applyCanvasDrawingPolicy:(BOOL)drawWithFinger {
    const auto &props = *std::static_pointer_cast<PdfAnnotationViewProps const>(_props);
    BOOL toolPickerVisible = props.iosToolPickerVisible;
    _canvasView.drawingPolicy = [self resolvedDrawingPolicyForToolPickerVisible:toolPickerVisible];
    [_pencilKitCoordinator applyDrawingPolicyToVisibleCanvases];
}

- (void)applyClearBackgroundToScrollViews:(UIView *)view {
    for (UIView *subview in view.subviews) {
        if ([subview isKindOfClass:[UIScrollView class]] || [NSStringFromClass(subview.class) containsString:@"PageViewController"]) {
            subview.backgroundColor = [UIColor clearColor];
        }
        [self applyClearBackgroundToScrollViews:subview];
    }
}

- (void)applyAllowedTouchTypes:(NSArray<NSNumber *> *)types toView:(UIView *)view {
    for (UIGestureRecognizer *recognizer in view.gestureRecognizers) {
        recognizer.allowedTouchTypes = types;
    }
    for (UIView *subview in view.subviews) {
        [self applyAllowedTouchTypes:types toView:subview];
    }
}

// With iosPencilAlwaysDraws + iosFingerPassthrough set (and the tool picker
// hidden), only pencil touches may drive the PDF view's internal gestures;
// finger touches fall through to ancestor views (e.g. React Native pan/zoom
// handlers behind a background PDF). Without iosFingerPassthrough, fingers
// keep interacting with the PDF view itself (scroll, zoom, page swipe) while
// the pencil draws.
- (void)refreshPencilTouchFiltering {
    const auto &props = *std::static_pointer_cast<PdfAnnotationViewProps const>(_props);
    if (!props.iosPencilAlwaysDraws || !props.iosFingerPassthrough || props.canvasMode) {
        return;
    }
    BOOL pencilOnly = !props.iosToolPickerVisible;
    NSArray<NSNumber *> *types = pencilOnly
        ? @[@(UITouchTypePencil)]
        : @[@(UITouchTypeDirect), @(UITouchTypeIndirect), @(UITouchTypePencil), @(UITouchTypeIndirectPointer)];
    [self applyAllowedTouchTypes:types toView:_view];
}

// Aspect-fit of the current page in this view's bounds, inside PDFKit's page
// margins: what scaleFactorForSizeToFit returns when the view overlaps no safe area.
- (CGFloat)boundsFit {
    PDFPage *page = _view.currentPage;
    if (!page) return 0;
    CGRect box = [page boundsForBox:_view.displayBox];
    BOOL quarterTurn = (page.rotation / 90) % 2 != 0;
    CGFloat pw = quarterTurn ? box.size.height : box.size.width;
    CGFloat ph = quarterTurn ? box.size.width : box.size.height;
    const auto &props = *std::static_pointer_cast<const PdfAnnotationViewProps>(_props);
    if (props.iosFillView) {
        // Full bleed: cover the view, with no margin around the page
        CGFloat w = self.bounds.size.width;
        CGFloat h = self.bounds.size.height;
        if (pw <= 0 || ph <= 0 || w <= 0 || h <= 0) return 0;
        return MAX(w / pw, h / ph);
    }
    UIEdgeInsets m = _view.displaysPageBreaks ? _view.pageBreakMargins : UIEdgeInsetsZero;
    CGFloat w = self.bounds.size.width - m.left - m.right;
    CGFloat h = self.bounds.size.height - m.top - m.bottom;
    if (pw <= 0 || ph <= 0 || w <= 0 || h <= 0) return 0;
    return MIN(w / pw, h / ph);
}

// PencilKit attaches an edit menu ("Select All / Insert Space") that a single finger tap
// on the canvas pops up, even with drawing off. Selection editing isn't used here; strip it.
+ (void)removeEditMenu:(UIView *)view {
    if (@available(iOS 16.0, *)) {
        for (id<UIInteraction> interaction in [view.interactions copy]) {
            if ([interaction isKindOfClass:[UIEditMenuInteraction class]]) [view removeInteraction:interaction];
        }
    }
    for (UIView *sub in view.subviews) [self removeEditMenu:sub];
}

// PDFKit centers a page smaller than its view by offsetting the page's frame
// inside a per-page zoom scroll view, but only when that scroll view lays out.
// A scale set after that layout (a board fitted once React Native gives the view
// its size) left the page at the old origin, a few points off its ink, until a
// rotation or resize forced another pass. Center it ourselves.
+ (void)centerPagesIn:(UIView *)view {
    if ([view isKindOfClass:[UIScrollView class]]) {
        UIScrollView *scroll = (UIScrollView *)view;
        UIView *page = [scroll.delegate respondsToSelector:@selector(viewForZoomingInScrollView:)]
            ? [scroll.delegate viewForZoomingInScrollView:scroll] : nil;
        if (page && page.superview == scroll) {
            CGRect f = page.frame;
            CGPoint origin = CGPointMake(MAX(0, (scroll.bounds.size.width - f.size.width) / 2),
                                         MAX(0, (scroll.bounds.size.height - f.size.height) / 2));
            if (fabs(f.origin.x - origin.x) > 0.01 || fabs(f.origin.y - origin.y) > 0.01) {
                f.origin = origin;
                page.frame = f;
            }
            return;
        }
    }
    for (UIView *sub in view.subviews) [self centerPagesIn:sub];
}

// A page taller than the view (zoomed in, or shown full bleed) opens at its top,
// like turning to a new page of a book. PDFKit otherwise leaves a freshly turned
// page wherever its scroll view happened to start, which read as "panned down".
+ (void)scrollPagesToTopIn:(UIView *)view {
    if ([view isKindOfClass:[UIScrollView class]]) {
        UIScrollView *scroll = (UIScrollView *)view;
        UIView *page = [scroll.delegate respondsToSelector:@selector(viewForZoomingInScrollView:)]
            ? [scroll.delegate viewForZoomingInScrollView:scroll] : nil;
        if (page && page.superview == scroll) {
            if (scroll.contentSize.height > scroll.bounds.size.height + 0.5) {
                CGFloat x = MAX(0, (scroll.contentSize.width - scroll.bounds.size.width) / 2);
                [scroll setContentOffset:CGPointMake(x, -scroll.adjustedContentInset.top) animated:NO];
            }
            return;
        }
    }
    for (UIView *sub in view.subviews) [self scrollPagesToTopIn:sub];
}

+ (void)disableSafeAreaInsets:(UIView *)view {
    view.insetsLayoutMarginsFromSafeArea = NO;
    if ([view isKindOfClass:[UIScrollView class]]) {
        ((UIScrollView *)view).contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    }
    for (UIView *sub in view.subviews) [self disableSafeAreaInsets:sub];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    // Same for PDFKit's internal scroll views (created lazily, nested below the
    // PDFView): the page must not drift with the safe area while its ink stays
    // fixed. Opening a sidebar on the unfolded iPhone Duo moved the board's
    // overlap with the inner screen's safe area and pushed the page down.
    [PdfAnnotationView disableSafeAreaInsets:_view];
    [PdfAnnotationView removeEditMenu:_canvasView];
    [self syncCanvasViewport];
    [self loadCanvasDrawingIfReady];
    // PDFKit creates gesture recognizers lazily (page view controller, per-page
    // overlays), so re-apply the filter whenever layout runs.
    [self refreshPencilTouchFiltering];
    // Hold the page at a fit computed from this view's own size. PDFKit's
    // scaleFactorForSizeToFit subtracts whatever safe area the view overlaps
    // (the home indicator, the Duo's strip), so a board page shrank ~5% and
    // slid whenever the camera moved the board across the screen edge, while
    // its ink, in fixed table coordinates, stayed put. Also re-fits on resizes
    // (a Duo unfolding, rotation, a split pane). A reader's zoom is kept
    // relative to the fit.
    [self holdPageAtFitSoon];
    [self emitPageRectSoon];
}

// PDFKit re-fits on its own whenever it shows a new page, using its
// safe-area-reduced fit, and each page gets a fresh internal scroll view that
// insets by the safe area again: a journal page shrank ~5% the first time it
// was turned. Everything layoutSubviews pins (insets, fit, centering) has to be
// pinned again then, so run it again: now, and once more after PDFKit has had
// time to create and lay out the new page's views.
- (void)relayoutSoon {
    dispatch_async(dispatch_get_main_queue(), ^{ [self setNeedsLayout]; });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self setNeedsLayout];
    });
}

- (void)holdPageAtFitSoon {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self->_view.document || !self->_view.currentPage) return;
        CGFloat fit = [self boundsFit];
        CGFloat zoom = self->_userZoom > 1.01 ? self->_userZoom : 1.0;
        CGFloat target = MIN(fit * zoom, self->_view.maxScaleFactor);
        if (fit > 0 && fabs(self->_view.scaleFactor - target) > 0.0005) {
            self->_view.minScaleFactor = fit;
            self->_view.scaleFactor = target;
        }
    });
}

// Lets JS place overlays exactly on the page instead of guessing PDFKit's
// fit and margins. Deferred so PDFKit has finished its own layout pass.
- (void)emitPageRectSoon {
    dispatch_async(dispatch_get_main_queue(), ^{
        [PdfAnnotationView centerPagesIn:self->_view];
        PDFPage *page = self->_view.currentPage;
        if (!page || self->_eventEmitter == nullptr) return;
        CGRect r = [self->_view convertRect:[page boundsForBox:self->_view.displayBox] fromPage:page];
        r = [self->_view convertRect:r toView:self];
        if (CGRectIsEmpty(r) || CGRectEqualToRect(r, self->_lastPageRect)) return;
        self->_lastPageRect = r;
        PdfAnnotationViewEventEmitter::OnPageRect event = PdfAnnotationViewEventEmitter::OnPageRect{r.origin.x, r.origin.y, r.size.width, r.size.height};
        std::dynamic_pointer_cast<const PdfAnnotationViewEventEmitter>(self->_eventEmitter)->onPageRect(event);
    });
}

- (void)updateCanvasToolPickerVisibility:(BOOL)visible {
    dispatch_async(dispatch_get_main_queue(), ^{
        MyPDFKitToolPickerModel *model = [MyPDFKitToolPickerModel sharedInstance];
        self->_canvasView.drawingPolicy = [self resolvedDrawingPolicyForToolPickerVisible:visible];
        if (visible) {
            [model.toolPicker addObserver:self->_canvasView];
        } else {
            [model.toolPicker removeObserver:self->_canvasView];
        }
        [self->_canvasView becomeFirstResponder];
        [model.toolPicker setVisible:visible forFirstResponder:self->_canvasView];
    });
}

+ (ComponentDescriptorProvider)componentDescriptorProvider
{
    return concreteComponentDescriptorProvider<PdfAnnotationViewComponentDescriptor>();
}

- (instancetype)initWithFrame:(CGRect)frame
{
    if (self = [super initWithFrame:frame]) {
        static const auto defaultProps = std::make_shared<const PdfAnnotationViewProps>();
        _props = defaultProps;

        _view = [[CustomPdfView alloc] initWithFrame:frame];
        _view.displayMode = kPDFDisplaySinglePage;
        _view.displayDirection = kPDFDisplayDirectionHorizontal;
        _view.autoScales = true;
        _canvasView = [[PKCanvasView alloc] initWithFrame:frame];
        _canvasView.overrideUserInterfaceStyle = UIUserInterfaceStyleLight;
        _canvasView.backgroundColor = [UIColor clearColor];
        _canvasView.opaque = NO;
        _canvasView.delegate = self;
        // PKCanvasView is a scroll view: left to UIKit, it insets its content by
        // whatever safe area (e.g. the iPhone Duo's camera cutout) its frame
        // overlaps, so ink shifted whenever the layout moved the canvas (opening
        // a sidebar, returning from another screen). Ink must stay put.
        _canvasView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
        // React Native pans and zooms the canvas itself; the canvas must never
        // scroll on its own (see scrollViewDidScroll:)
        _canvasView.scrollEnabled = NO;
        _canvasView.minimumZoomScale = 1;
        _canvasView.maximumZoomScale = 1;
        _canvasView.bouncesZoom = NO;
        _canvasView.pinchGestureRecognizer.enabled = NO;
        _canvasView.showsVerticalScrollIndicator = NO;
        _canvasView.showsHorizontalScrollIndicator = NO;
        _canvasHost = [[UIView alloc] initWithFrame:frame];
        _canvasHost.backgroundColor = [UIColor clearColor];
        _canvasHost.opaque = NO;
        [_canvasHost addSubview:_canvasView];
        _canvasZoom = 1;
        _appliedZoom = 0;
        _appliedVisible = CGRectNull;
        _pencilKitCoordinator = [[PencilKitCoordinator alloc] init];
        _pencilKitCoordinator.delegate = self;
        if (@available(iOS 16.0, *)) {
            _view.pageOverlayViewProvider = _pencilKitCoordinator;
        }

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handlePageChange:)
                                                     name:PDFViewPageChangedNotification
                                                   object:_view];
        _userZoom = 1.0;
        _zoomPageIndex = -1;
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleScaleChange:)
                                                     name:PDFViewScaleChangedNotification
                                                   object:_view];

        UITapGestureRecognizer *tapRecognizer = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleTap:)];
        tapRecognizer.numberOfTapsRequired = 1;
        tapRecognizer.cancelsTouchesInView = NO;
        [_view addGestureRecognizer:tapRecognizer];

        UILongPressGestureRecognizer *longPressRecognizer = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleLongPress:)];
        longPressRecognizer.minimumPressDuration = 0.25;
        [_view addGestureRecognizer:longPressRecognizer];

        [_view usePageViewController:true withViewOptions:NULL];

        self.contentView = _view;
        [self applyCanvasDrawingPolicy:YES];
        [self updateThumbnailMode:false];
    }

    return self;
}

- (void)didMoveToWindow
{
    [super didMoveToWindow];
    [self updateViewportLink];
    [self syncCanvasViewport];
    [self loadCanvasDrawingIfReady];
    const auto &props = *std::static_pointer_cast<PdfAnnotationViewProps const>(_props);
    if (props.canvasMode) {
        [self updateCanvasToolPickerVisibility:props.iosToolPickerVisible];
    }
}

// PDFKit's PDFPageBackgroundManager renders page images for the current
// document on a private queue. If the document deallocates while a draw is
// in flight the render comes back nil and PDFDocumentViewController raises
// on that queue — an uncatchable SIGABRT (seen in TestFlight build 13,
// recieveBackgroundImage:atBackgroundQuality:forPage: during tab switches).
// Park the outgoing document for a grace period before any swap so
// in-flight draws complete against a live document.
- (void)retireCurrentDocument
{
    PDFDocument *outgoing = _view.document;
    if (outgoing == nil) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        (void)outgoing; // strong capture holds the document until now
    });
}

// Fabric recycles native views across mounts; without a full reset a recycled
// view leaks the previous document, ink, and markup state into whatever
// mounts next (e.g. a game with no PDF showing the prior game's board).
- (void)prepareForRecycle
{
    [super prepareForRecycle];
    _thumbnailGeneration++; // invalidate any pending thumbnail snapshot
    [self retireCurrentDocument];
    _view.document = nil;
    _loadedCanvasAnnotationFile = nil;
    _wantedCanvasAnnotationFile = nil;
    [self setCanvasDrawingQuietly:[[PKDrawing alloc] init]];
    if (@available(iOS 16.0, *)) {
        [_view setInMarkupMode:NO];
    }
    MyPDFKitToolPickerModel *model = [MyPDFKitToolPickerModel sharedInstance];
    [model.toolPicker removeObserver:_canvasView];
    self.contentView = _view;
    firstLinkAnnotation = nil;
}

- (void)handleLongPress:(UILongPressGestureRecognizer *)gestureRecognizer {
    const auto &props = *std::static_pointer_cast<PdfAnnotationViewProps const>(_props);
    if (props.canvasMode) return;
    if (gestureRecognizer.state != UIGestureRecognizerStateBegan) return;

    CGPoint locationInView = [gestureRecognizer locationInView:_view];
    PDFPage *currentPage = _view.currentPage;

    if (!currentPage) return;

    CGPoint locationOnPage = [_view convertPoint:locationInView toPage:currentPage];

    for (PDFAnnotation *annotation in currentPage.annotations) {
        if (CGRectContainsPoint(annotation.bounds, locationOnPage)) {
            [currentPage removeAnnotation:annotation];

            if (props.autoSave) {
                NSString * filePath = [[NSString alloc] initWithUTF8String: props.annotationFile.c_str()];
                [_pencilKitCoordinator prepareForPersistance:(MyPDFDocument *)_view.document];
                [(MyPDFDocument* )_view.document saveDrawingsToDisk:filePath];
            }
            break;
        }
    }
}

- (void)handleDoubleTap:(UITapGestureRecognizer *)sender {
}

- (void)handleTap:(UITapGestureRecognizer *)sender {
    if (sender.state != UIGestureRecognizerStateEnded) return;

    const auto &props = *std::static_pointer_cast<PdfAnnotationViewProps const>(_props);
    if (props.canvasMode) {
        CGPoint touchLocation = [sender locationInView:_canvasHost];
        PdfAnnotationViewEventEmitter::OnTap event = PdfAnnotationViewEventEmitter::OnTap{touchLocation.x, touchLocation.y};
        if (_eventEmitter != nullptr) {
           std::dynamic_pointer_cast<const PdfAnnotationViewEventEmitter>(_eventEmitter)
            ->onTap(event);
        }
        return;
    }

    CGPoint touchLocation = [sender locationInView:_view];
    CGFloat screenWidth = _view.bounds.size.width;
    bool addLink = props.brushSettings.type == PdfAnnotationViewType::Link;

    PDFPage *currentPage = _view.currentPage;
    CGPoint convertedPoint = [_view convertPoint:touchLocation toPage:currentPage];

    if (addLink) {
        NSUInteger currentPageIndex = [_view.document indexForPage:currentPage];
        Float size = props.brushSettings.size;
        RoundedTriangleAnnotation *linkAnnotation = [[RoundedTriangleAnnotation alloc] initWithBounds:CGRectMake(convertedPoint.x - size / 2, convertedPoint.y - size / 2, size, size) forType:PDFAnnotationSubtypeWidget withProperties:nil];
        linkAnnotation.backgroundColor = [self hexStringToColor:[NSString stringWithUTF8String:props.brushSettings.color.c_str()]];


        [currentPage addAnnotation:linkAnnotation];


        if (!firstLinkAnnotation) {
            firstLinkAnnotation = linkAnnotation;
            firstLinkPageIndex = currentPageIndex;
        } else {
            PDFDestination *dest1 = [[PDFDestination alloc] initWithPage:[_view.document pageAtIndex:currentPageIndex] atPoint:CGPointZero];
            PDFDestination *dest2 = [[PDFDestination alloc] initWithPage:[_view.document pageAtIndex:firstLinkPageIndex] atPoint:CGPointZero];

            firstLinkAnnotation.rotation = firstLinkPageIndex > currentPageIndex ? 0 : 180;
            linkAnnotation.rotation = firstLinkPageIndex > currentPageIndex ? 180 : 0;

            firstLinkAnnotation.action = [[PDFActionGoTo alloc] initWithDestination:dest1];
            linkAnnotation.action = [[PDFActionGoTo alloc] initWithDestination:dest2];
            linkAnnotation.backgroundColor = [linkAnnotation.backgroundColor colorWithAlphaComponent:CGColorGetAlpha(linkAnnotation.backgroundColor.CGColor) * 0.5];

            firstLinkAnnotation = nil;

            PdfAnnotationViewEventEmitter::OnLinkCompleted event = PdfAnnotationViewEventEmitter::OnLinkCompleted{static_cast<int>(firstLinkPageIndex), static_cast<int>(currentPageIndex)};
            if (_eventEmitter != nullptr) {
               std::dynamic_pointer_cast<const PdfAnnotationViewEventEmitter>(_eventEmitter)
                ->onLinkCompleted(event);
            }

            if (props.autoSave) {
                NSString * filePath = [[NSString alloc] initWithUTF8String: props.annotationFile.c_str()];
                [_pencilKitCoordinator prepareForPersistance:(MyPDFDocument *)_view.document];
                [(MyPDFDocument* )_view.document saveDrawingsToDisk:filePath];
            }
        }
        [_view layoutDocumentView];
        return;
    }

    NSArray<PDFAnnotation *> *annotations = [currentPage annotations];
    for (PDFAnnotation *annotation in annotations) {
        if (CGRectContainsPoint(annotation.bounds, convertedPoint)) {
            if ([annotation isKindOfClass:[PDFAnnotation class]] && annotation.action) {
                if ([annotation.action isKindOfClass:[PDFActionGoTo class]]) {
                    PDFActionGoTo *goToAction = (PDFActionGoTo *)annotation.action;
                    [_view performSelector:@selector(goToDestination:) withObject:goToAction.destination afterDelay:0.1];
                    return;
                }
            }
        }
    }

    NSInteger delta = 0;
    // Tap-edge page turning is disabled in pencil-always-draws mode: a pencil
    // tap near the page edge is drawing input, not navigation.
    bool pageNavigationEnabled = props.pageNavigationEnabled && !props.iosPencilAlwaysDraws;
    if (pageNavigationEnabled && touchLocation.x < screenWidth * 0.25 && !addLink) {
        delta = -1;
    } else if (pageNavigationEnabled && touchLocation.x > screenWidth * 0.75 && !addLink) {
        delta = 1;
    } else {
        if (_view.currentSelection) {
            [_view clearSelection];
            return;
        }
        
        PdfAnnotationViewEventEmitter::OnTap event = PdfAnnotationViewEventEmitter::OnTap{touchLocation.x, touchLocation.y};
        if (_eventEmitter != nullptr) {
           std::dynamic_pointer_cast<const PdfAnnotationViewEventEmitter>(_eventEmitter)
            ->onTap(event);
        }
    }

    if (currentPage) {
        NSUInteger currentIndex = [currentPage.document indexForPage:currentPage];
        NSUInteger nextIndex = currentIndex + delta;
        if (nextIndex >= 0 && nextIndex < _view.document.pageCount) {
            [_view goToPage:[currentPage.document pageAtIndex:nextIndex]];
        } else {
            PdfAnnotationViewEventEmitter::OnDocumentFinished event = PdfAnnotationViewEventEmitter::OnDocumentFinished{delta > 0};
            if (_eventEmitter != nullptr) {
               std::dynamic_pointer_cast<const PdfAnnotationViewEventEmitter>(_eventEmitter)
                ->onDocumentFinished(event);
            }
        }
    }
}

- (void)updateCanvasMode:(bool)isCanvasMode {
    const auto &props = *std::static_pointer_cast<PdfAnnotationViewProps const>(_props);
    if (isCanvasMode) {
        self.contentView = _canvasHost;
        [self syncCanvasViewport];
        [self updateViewportLink];
        [self applyCanvasDrawingPolicy:props.drawWithFinger];
        [self updateCanvasToolPickerVisibility:props.iosToolPickerVisible];
        if (_eventEmitter != nullptr) {
            PdfAnnotationViewEventEmitter::OnPageCount countEvent = PdfAnnotationViewEventEmitter::OnPageCount{1};
            PdfAnnotationViewEventEmitter::OnPageChange pageEvent = PdfAnnotationViewEventEmitter::OnPageChange{0};
            std::dynamic_pointer_cast<const PdfAnnotationViewEventEmitter>(_eventEmitter)->onPageCount(countEvent);
            std::dynamic_pointer_cast<const PdfAnnotationViewEventEmitter>(_eventEmitter)->onPageChange(pageEvent);
        }
    } else {
        self.contentView = _view;
        [self updateViewportLink];
    }
}

#pragma mark - Canvas viewport

// Follows the host across the screen while it is in a window: nothing tells a
// view that an ancestor's transform changed, so look once a frame.
- (void)updateViewportLink {
    const auto &props = *std::static_pointer_cast<PdfAnnotationViewProps const>(_props);
    BOOL wanted = props.canvasMode && self.window != nil;
    if (wanted && !_viewportLink) {
        _viewportLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(viewportTick:)];
        [_viewportLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    } else if (!wanted && _viewportLink) {
        [_viewportLink invalidate];
        _viewportLink = nil;
    }
}

- (void)viewportTick:(CADisplayLink *)link {
    [self syncCanvasViewport];
}

// Lays the canvas view over the visible part of the host. Content
// coordinates (where ink is stored) are host coordinates: with the canvas
// zoomed to z, shown at 1/z and scrolled to visible.origin * z, a content
// point c lands on host point c. z tracks the host's scale on screen, so
// PencilKit renders ink at screen resolution whatever the table's zoom, into
// buffers no larger than the screen.
- (void)syncCanvasViewport {
    const auto &props = *std::static_pointer_cast<PdfAnnotationViewProps const>(_props);
    if (!props.canvasMode || !self.window || _canvasView.superview != _canvasHost) return;
    // Never move the canvas under a stroke in progress. (Asked of the
    // recogniser rather than tracked from the delegate callbacks: a missed
    // "ended" would leave the ink stranded while the table moves on.)
    UIGestureRecognizerState drawing = _canvasView.drawingGestureRecognizer.state;
    if (drawing == UIGestureRecognizerStateBegan || drawing == UIGestureRecognizerStateChanged) return;
    CGRect host = _canvasHost.bounds;
    if (CGRectIsEmpty(host)) return;
    CGRect visible = CGRectIntersection(CGRectIntegral([_canvasHost convertRect:self.window.bounds fromView:nil]), host);
    if (CGRectIsNull(visible) || visible.size.width < 1 || visible.size.height < 1) return;

    CGRect probe = [_canvasHost convertRect:CGRectMake(0, 0, 100, 100) toView:nil];
    CGFloat scale = sqrt(fabs(probe.size.width * probe.size.height)) / 100.0;
    if (!isfinite(scale) || scale <= 0) scale = 1;
    scale = MAX(0.1, MIN(8.0, scale));
    CFTimeInterval now = CACurrentMediaTime();
    if (fabs(scale - _seenHostScale) > 0.001 * scale) {
        _seenHostScale = scale;
        _hostScaleChangedAt = now;
    }
    // Re-rendering at a new zoom is the costly part: wait for a pinch to
    // settle, unless the canvas has drifted far from screen resolution.
    CGFloat drift = _canvasZoom / scale;
    BOOL settled = now - _hostScaleChangedAt > 0.2;
    if (_appliedZoom == 0 || (settled && fabs(drift - 1) > 0.01) || drift > 1.6 || drift < 0.4) {
        _canvasZoom = scale;
    }
    CGFloat z = _canvasZoom;
    if (z == _appliedZoom && CGRectEqualToRect(visible, _appliedVisible)
        && CGSizeEqualToSize(_canvasView.contentSize, CGSizeMake(host.size.width * z, host.size.height * z))) return;

    _applyingViewport = YES;
    if (fabs(_canvasView.zoomScale - z) > 0.0001) {
        // Open the range just far enough to reach z, then close it again:
        // a scroll view whose minimum and maximum differ switches its own
        // pinch recogniser back on, and that swallowed the two-finger
        // gestures React Native zooms the table with.
        _canvasView.minimumZoomScale = MIN(z, _canvasView.minimumZoomScale);
        _canvasView.maximumZoomScale = MAX(z, _canvasView.maximumZoomScale);
        _canvasView.zoomScale = z;
        _canvasView.minimumZoomScale = z;
        _canvasView.maximumZoomScale = z;
    }
    if (_canvasView.pinchGestureRecognizer.enabled) _canvasView.pinchGestureRecognizer.enabled = NO;
    CGSize contentSize = CGSizeMake(host.size.width * z, host.size.height * z);
    if (!CGSizeEqualToSize(_canvasView.contentSize, contentSize)) _canvasView.contentSize = contentSize;
    _wantedCanvasOffset = CGPointMake(visible.origin.x * z, visible.origin.y * z);
    _canvasView.transform = CGAffineTransformMakeScale(1 / z, 1 / z);
    _canvasView.bounds = CGRectMake(_wantedCanvasOffset.x, _wantedCanvasOffset.y,
                                    ceil(visible.size.width * z), ceil(visible.size.height * z));
    // The view's on-host size is bounds / z; pin its top-left to the visible rect's.
    _canvasView.center = CGPointMake(visible.origin.x + _canvasView.bounds.size.width / z / 2,
                                     visible.origin.y + _canvasView.bounds.size.height / z / 2);
    _applyingViewport = NO;
    _appliedZoom = z;
    _appliedVisible = visible;
}

// PencilKit renders ink in tiles and only re-renders the ones whose strokes
// changed. Given its drawing before the canvas was in a window with a size
// (props arrive before layout), it sometimes left a tile blank and, the strokes
// never changing again, kept it blank: a square of ink missing on a board's
// first open or on returning to its tab. So hold the file until the canvas is
// on screen and sized, and assign the drawing then.
- (void)loadCanvasDrawingIfReady {
    if (!_wantedCanvasAnnotationFile || [_wantedCanvasAnnotationFile isEqualToString:_loadedCanvasAnnotationFile]) return;
    if (!self.window || CGRectIsEmpty(_canvasView.bounds)) return;
    [self loadCanvasDrawingFromDisk:_wantedCanvasAnnotationFile];
    _loadedCanvasAnnotationFile = _wantedCanvasAnnotationFile;
}

- (void)saveCanvasDrawingToDisk:(NSString *)filePath {
    // A canvas still waiting for its ink holds nothing worth saving, and
    // writing it would erase the file it is about to load.
    if (_wantedCanvasAnnotationFile && ![_wantedCanvasAnnotationFile isEqualToString:_loadedCanvasAnnotationFile]) return;
    if ([filePath hasPrefix:@"file://"]) {
        filePath = [filePath stringByReplacingOccurrencesOfString:@"file://" withString:@""];
    }
    NSData *data = [_canvasView.drawing dataRepresentation];
    [data writeToFile:filePath atomically:YES];
}

// Programmatic drawing assignment fires canvasViewDrawingDidChange, and with
// autoSave that echo writes the just-assigned (possibly empty) drawing back
// over the file — erasing real ink. Detach the delegate around assignments.
- (void)setCanvasDrawingQuietly:(PKDrawing *)drawing {
    _canvasView.delegate = nil;
    _canvasView.drawing = drawing;
    _canvasView.delegate = self;
}

- (void)loadCanvasDrawingFromDisk:(NSString *)filePath {
    if ([filePath hasPrefix:@"file://"]) {
        filePath = [filePath stringByReplacingOccurrencesOfString:@"file://" withString:@""];
    }
    NSData *data = [NSData dataWithContentsOfFile:filePath];
    if (!data) {
        [self setCanvasDrawingQuietly:[[PKDrawing alloc] init]];
        return;
    }
    NSError *error = nil;
    PKDrawing *drawing = [[PKDrawing alloc] initWithData:data error:&error];
    if (!error && drawing) {
        [self setCanvasDrawingQuietly:drawing];
    }
}

- (void)handleScaleChange:(NSNotification *)notification {
    // Only zoom changes on the page the zoom was set on count as the reader's
    // choice; the new page fitting itself during a turn doesn't
    if (!_view.document || !_view.currentPage) return;
    NSInteger index = (NSInteger)[_view.document indexForPage:_view.currentPage];
    CGFloat fit = [self boundsFit];
    if (_zoomPageIndex < 0) _zoomPageIndex = index;
    if (index == _zoomPageIndex && fit > 0) {
        _userZoom = _view.scaleFactor / fit;
    }
    // A scale below the reader's zoom is PDFKit re-fitting, not the reader
    if (_userZoom <= 1.01) [self relayoutSoon];
    [self emitPageRectSoon];
}

- (void)handlePageChange:(NSNotification *)notification {
    NSUInteger index = [_view.document indexForPage:_view.currentPage];
    _zoomPageIndex = (NSInteger)index;
    [self relayoutSoon];
    PdfAnnotationViewEventEmitter::OnPageChange event = PdfAnnotationViewEventEmitter::OnPageChange{(int)index};
    if (_eventEmitter != nullptr) {
       std::dynamic_pointer_cast<const PdfAnnotationViewEventEmitter>(_eventEmitter)
        ->onPageChange(event);
     }
    // New pages bring freshly created overlay canvases and recognizers.
    dispatch_async(dispatch_get_main_queue(), ^{
        [self refreshPencilTouchFiltering];
    });
    // After the new page has been laid out and held at its fit or the reader's zoom
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.16 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [PdfAnnotationView scrollPagesToTopIn:self->_view];
    });
    [self emitPageRectSoon];
}

- (void)updateProps:(Props::Shared const &)props oldProps:(Props::Shared const &)oldProps
{
    const auto &oldViewProps = *std::static_pointer_cast<PdfAnnotationViewProps const>(_props);
    const auto &newViewProps = *std::static_pointer_cast<PdfAnnotationViewProps const>(props);

    if (oldViewProps.pdfUrl != newViewProps.pdfUrl) {
        NSString * pdfUrl = [[NSString alloc] initWithUTF8String: newViewProps.pdfUrl.c_str()];
        if ([pdfUrl hasPrefix:@"file://"]) {
            pdfUrl = [pdfUrl stringByReplacingOccurrencesOfString:@"file://" withString:@""];
        }
        pdfUrl = [pdfUrl stringByRemovingPercentEncoding];
        NSURL* url = [NSURL fileURLWithPath:pdfUrl isDirectory:NO];
        [self retireCurrentDocument];
        _view.document = [[MyPDFDocument alloc] initWithURL:url];
        dispatch_async(dispatch_get_main_queue(), ^{
            PdfAnnotationViewEventEmitter::OnPageCount result = PdfAnnotationViewEventEmitter::OnPageCount{(int)self->_view.document.pageCount};
            if (self->_eventEmitter != nullptr) {
                std::dynamic_pointer_cast<const PdfAnnotationViewEventEmitter>(self->_eventEmitter)
                ->onPageCount(result);
             }
        });

        CGFloat loadFit = [self boundsFit] > 0 ? [self boundsFit] : _view.scaleFactorForSizeToFit;
        _view.minScaleFactor = loadFit;
        _view.maxScaleFactor = 4.0;
        _view.scaleFactor = loadFit;
        dispatch_async(dispatch_get_main_queue(), ^{
            const auto &loadedProps = *std::static_pointer_cast<PdfAnnotationViewProps const>(self->_props);
            if (loadedProps.iosPencilAlwaysDraws && !loadedProps.canvasMode) {
                if (@available(iOS 16.0, *)) {
                    [self->_view setInMarkupMode:YES];
                }
            }
            NSString * bg = [[NSString alloc] initWithUTF8String: loadedProps.backgroundColor.c_str()];
            if ([bg isEqualToString:@"transparent"]) {
                [self applyClearBackgroundToScrollViews:self->_view];
            }
            [self refreshPencilTouchFiltering];
        });
    }
    if (oldViewProps.canvasMode != newViewProps.canvasMode) {
        [self updateCanvasMode:newViewProps.canvasMode];
    }
    if (oldViewProps.drawWithFinger != newViewProps.drawWithFinger) {
        [self applyCanvasDrawingPolicy:newViewProps.drawWithFinger];
    }
    if ((oldViewProps.brushSettings.size != newViewProps.brushSettings.size || oldViewProps.brushSettings.type != newViewProps.brushSettings.type || oldViewProps.brushSettings.color != newViewProps.brushSettings.color || oldViewProps.brushSettings.lineal != newViewProps.brushSettings.lineal)) {
        if (newViewProps.canvasMode) {
            NSString * colorString = [[NSString alloc] initWithUTF8String: newViewProps.brushSettings.color.c_str()];
            UIColor *toolColor = [self hexStringToColor:colorString];
            PKTool *tool;
            switch (newViewProps.brushSettings.type) {
                case PdfAnnotationViewType::PressurePen:
                    tool = [[PKInkingTool alloc] initWithInkType:PKInkTypePencil color:toolColor width:newViewProps.brushSettings.size];
                    break;
                case PdfAnnotationViewType::Highlighter:
                    tool = [[PKInkingTool alloc] initWithInkType:PKInkTypeMarker color:toolColor width:newViewProps.brushSettings.size];
                    break;
                case PdfAnnotationViewType::Eraser:
                    if (@available(iOS 16.4, *)) {
                        tool = [[PKEraserTool alloc] initWithEraserType:PKEraserTypeVector width:newViewProps.brushSettings.size];
                    } else {
                        tool = [[PKEraserTool alloc] initWithEraserType:PKEraserTypeVector];
                    }
                    break;
                case PdfAnnotationViewType::Marker:
                default:
                    tool = [[PKInkingTool alloc] initWithInkType:PKInkTypePen color:toolColor width:newViewProps.brushSettings.size];
                    break;
            }
            _canvasView.tool = tool;
            [_canvasView setRulerActive:newViewProps.brushSettings.lineal];
        } else if (@available(iOS 16.0, *)) {
            [_view setInMarkupMode:newViewProps.brushSettings.type != PdfAnnotationViewType::None && newViewProps.brushSettings.type != PdfAnnotationViewType::Link];
            [_pencilKitCoordinator setDrawingTool:_view.currentPage brushSettings:newViewProps.brushSettings];
        } else {
            [_pencilKitCoordinator setDrawingTool:_view.currentPage brushSettings:newViewProps.brushSettings];
        }
    }
    if (oldViewProps.iosToolPickerVisible != newViewProps.iosToolPickerVisible) {
        if (newViewProps.canvasMode) {
            [self updateCanvasToolPickerVisibility:newViewProps.iosToolPickerVisible];
        } else if (@available(iOS 16.0, *)) {
            // In pencil-always-draws mode markup stays on so the pencil can
            // draw with the tool picker hidden.
            [_view setInMarkupMode:(newViewProps.iosToolPickerVisible || newViewProps.iosPencilAlwaysDraws)];
            [_pencilKitCoordinator setToolPickerVisible:_view.currentPage isVisible:newViewProps.iosToolPickerVisible];
        } else {
            [_pencilKitCoordinator setToolPickerVisible:_view.currentPage isVisible:newViewProps.iosToolPickerVisible];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [self refreshPencilTouchFiltering];
        });
    }
    if (oldViewProps.iosPencilAlwaysDraws != newViewProps.iosPencilAlwaysDraws) {
        if (!newViewProps.canvasMode) {
            if (@available(iOS 16.0, *)) {
                [_view setInMarkupMode:(newViewProps.iosToolPickerVisible || newViewProps.iosPencilAlwaysDraws)];
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [self refreshPencilTouchFiltering];
        });
    }
    if (oldViewProps.annotationFile != newViewProps.annotationFile) {
        NSString * filePath = [[NSString alloc] initWithUTF8String: newViewProps.annotationFile.c_str()];
        if (newViewProps.canvasMode) {
            _wantedCanvasAnnotationFile = filePath;
            [self loadCanvasDrawingIfReady];
        } else {
            [(MyPDFDocument* )_view.document loadDrawingsFromDisk:filePath];
            [_pencilKitCoordinator updateDrawings:(MyPDFDocument *)_view.document];
        }
    }
    if (oldViewProps.iosFillView != newViewProps.iosFillView) {
        // A page that bleeds to the edges has no gutter around it
        _view.displaysPageBreaks = !newViewProps.iosFillView;
        if (newViewProps.iosFillView) _view.pageBreakMargins = UIEdgeInsetsZero;
        [self setNeedsLayout];
    }
    if (oldViewProps.iosDarkInk != newViewProps.iosDarkInk) {
        _canvasView.overrideUserInterfaceStyle = newViewProps.iosDarkInk
            ? UIUserInterfaceStyleDark
            : UIUserInterfaceStyleLight;
    }
    if (oldViewProps.thumbnailMode != newViewProps.thumbnailMode) {
        [self updateThumbnailMode:newViewProps.thumbnailMode];
    }
    if (oldViewProps.pageNavigationEnabled != newViewProps.pageNavigationEnabled) {
        [_view usePageViewController:newViewProps.pageNavigationEnabled withViewOptions:NULL];
    }
    if (oldViewProps.backgroundColor != newViewProps.backgroundColor) {
        NSString * hexColor = [[NSString alloc] initWithUTF8String: newViewProps.backgroundColor.c_str()];
        if ([hexColor isEqualToString:@"transparent"]) {
            _view.backgroundColor = [UIColor clearColor];
            [self applyClearBackgroundToScrollViews:_view];
        } else {
            _view.backgroundColor = [self hexStringToColor:hexColor];
        }
        _view.pageShadowsEnabled = false;
    }

    // --- Recycled-view invariants ---------------------------------------
    // Diff-based handlers above miss stale native state when a recycled
    // view's remembered props happen to match the new ones. Enforce the
    // final configuration unconditionally: a canvas view never shows a PDF
    // document, and a PDF view with a URL always has its document loaded.
    _canvasView.overrideUserInterfaceStyle = newViewProps.iosDarkInk
        ? UIUserInterfaceStyleDark
        : UIUserInterfaceStyleLight;
    _pencilKitCoordinator.strokeRefiner.shapeRecognitionEnabled = newViewProps.iosShapeRecognition;
    _pencilKitCoordinator.strokeRefiner.smoothStrokesEnabled = newViewProps.iosSmoothStrokes;
    if (newViewProps.canvasMode) {
        if (_view.document != nil) {
            [self retireCurrentDocument];
            _view.document = nil;
        }
        if (self.contentView != _canvasHost) {
            [self updateCanvasMode:true];
        }
        // Reload ink whenever the canvas doesn't hold this file's drawing —
        // covers first mount and recycled views whose remembered props match
        // the new ones (where the diff above never fires).
        if (!newViewProps.annotationFile.empty()) {
            NSString *filePath = [[NSString alloc] initWithUTF8String: newViewProps.annotationFile.c_str()];
            _wantedCanvasAnnotationFile = filePath;
            [self loadCanvasDrawingIfReady];
        }
    } else if (!newViewProps.pdfUrl.empty() && _view.document == nil) {
        NSString * pdfUrl = [[NSString alloc] initWithUTF8String: newViewProps.pdfUrl.c_str()];
        if ([pdfUrl hasPrefix:@"file://"]) {
            pdfUrl = [pdfUrl stringByReplacingOccurrencesOfString:@"file://" withString:@""];
        }
        pdfUrl = [pdfUrl stringByRemovingPercentEncoding];
        NSURL* url = [NSURL fileURLWithPath:pdfUrl isDirectory:NO];
        _view.document = [[MyPDFDocument alloc] initWithURL:url];
        dispatch_async(dispatch_get_main_queue(), ^{
            PdfAnnotationViewEventEmitter::OnPageCount result = PdfAnnotationViewEventEmitter::OnPageCount{(int)self->_view.document.pageCount};
            if (self->_eventEmitter != nullptr) {
                std::dynamic_pointer_cast<const PdfAnnotationViewEventEmitter>(self->_eventEmitter)->onPageCount(result);
            }
        });
    }

    [super updateProps:props oldProps:oldProps];
}

- (void)pencilKitCoordinatorDrawingDidChange:(PencilKitCoordinator *)coordinator {
    const auto &props = *std::static_pointer_cast<PdfAnnotationViewProps const>(_props);
    if (!props.autoSave) {
        return;
    }
    NSString * filePath = [[NSString alloc] initWithUTF8String: props.annotationFile.c_str()];
    if (props.canvasMode) {
        [self saveCanvasDrawingToDisk:filePath];
    } else {
        [_pencilKitCoordinator prepareForPersistance:(MyPDFDocument *)_view.document];
        [(MyPDFDocument* )_view.document saveDrawingsToDisk:filePath];
    }
}

- (void)updateThumbnailMode:(bool) isThumbnail {
    // The generation guard keeps a pending async snapshot from stamping a
    // stale PDF image onto a view that has since been recycled or
    // reconfigured (e.g. reused as another game's ink canvas).
    NSUInteger generation = ++_thumbnailGeneration;
    if (isThumbnail) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self->_thumbnailGeneration) return;
            if (!self->_props) return;
            const auto &props = *std::static_pointer_cast<PdfAnnotationViewProps const>(self->_props);
            if (!props.thumbnailMode) return;
            PDFDocument *document = self->_view.document;
            if (document) {
                PDFPage *firstPage = [document pageAtIndex:0];
                UIImage *thumbnailImage = [firstPage thumbnailOfSize:self->_view.frame.size forBox:kPDFDisplayBoxMediaBox];
                UIImageView *imageView = [[UIImageView alloc] initWithImage:thumbnailImage];
                imageView.frame = self->_view.frame;
                self.contentView = imageView;
            }
        });
    } else {
        self.contentView = _view;
    }
}

- (void)handleCommand:(const NSString *)commandName args:(const NSArray *)args {
    if ([commandName isEqual:@"saveAnnotations"]) {
        if (args.count == 0) {
            return NSLog(@"Missing parameter for loading annotations!");
        }
        const auto &props = *std::static_pointer_cast<PdfAnnotationViewProps const>(_props);
        if (props.canvasMode) {
            [self saveCanvasDrawingToDisk:(NSString *)args[0]];
        } else {
            [_pencilKitCoordinator prepareForPersistance:(MyPDFDocument *)_view.document];
            [(MyPDFDocument* )_view.document saveDrawingsToDisk:(NSString*) args[0]];
        }
    }
    if ([commandName isEqual:@"loadAnnotations"]) {
        if (args.count == 0) {
            return NSLog(@"Missing parameter for loading annotations!");
        }
        const auto &props = *std::static_pointer_cast<PdfAnnotationViewProps const>(_props);
        if (props.canvasMode) {
            [self loadCanvasDrawingFromDisk:(NSString *)args[0]];
        } else {
            [(MyPDFDocument* )_view.document loadDrawingsFromDisk:(NSString*) args[0]];
            [_pencilKitCoordinator updateDrawings:(MyPDFDocument *)_view.document];
        }
    }
    if ([commandName isEqual:@"undo"]) {
        const auto &props = *std::static_pointer_cast<PdfAnnotationViewProps const>(_props);
        if (props.canvasMode) {
            [[_canvasView undoManager] undo];
        } else {
            [_pencilKitCoordinator undo:_view.currentPage];
        }
    }
    if ([commandName isEqual:@"redo"]) {
        const auto &props = *std::static_pointer_cast<PdfAnnotationViewProps const>(_props);
        if (props.canvasMode) {
            [[_canvasView undoManager] redo];
        } else {
            [_pencilKitCoordinator redo:_view.currentPage];
        }
    }
    if ([commandName isEqual:@"clear"]) {
        const auto &props = *std::static_pointer_cast<PdfAnnotationViewProps const>(_props);
        if (props.canvasMode) {
            [_canvasView setDrawing:[[PKDrawing alloc] init]];
        } else {
            PDFPage *currentPage = _view.currentPage;
            if (currentPage) {
                NSArray<PDFAnnotation *> *annotations = [currentPage annotations];
                if (!annotations) return;
                for (PDFAnnotation *annotation in annotations) {
                    if ([annotation isKindOfClass:[RoundedTriangleAnnotation class]]) {
                        [currentPage removeAnnotation:annotation];
                    }
                }
            }
            [_pencilKitCoordinator clear:_view.currentPage];
        }
    }
    if ([commandName isEqual:@"setPage"]) {
        if (args.count == 0) {
            return NSLog(@"Missing parameter page!");
        }
        id firstElement = [args objectAtIndex:0];
        if ([firstElement respondsToSelector:@selector(integerValue)]) {
            NSInteger firstInt = [firstElement integerValue];
            [_view goToPage:[_view.document pageAtIndex:firstInt]];
        }
    }
}

// A PKCanvasView is a scroll view, and it could come up scrolled (it loads its
// drawing before React Native gives it its final size), drawing every stroke
// offset from the board underneath until a later layout pass reset it. In
// canvas mode the canvas is exactly the view's size, so pin it at the origin.
- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    // The canvas scrolls only where syncCanvasViewport puts it; anything else
    // (UIKit making room for the tool picker, say) is put back.
    if (scrollView == _canvasView && !_applyingViewport && _appliedZoom > 0
        && !CGPointEqualToPoint(scrollView.contentOffset, _wantedCanvasOffset)) {
        _applyingViewport = YES;
        scrollView.contentOffset = _wantedCanvasOffset;
        _applyingViewport = NO;
    }
}

- (void)canvasViewDidBeginUsingTool:(PKCanvasView *)canvasView {
    [_pencilKitCoordinator.strokeRefiner canvasViewDidBeginUsingTool:canvasView];
}

- (void)canvasViewDidEndUsingTool:(PKCanvasView *)canvasView {
    [_pencilKitCoordinator.strokeRefiner canvasViewDidEndUsingTool:canvasView];
}

- (void)canvasViewDrawingDidChange:(PKCanvasView *)canvasView {
    // Shape recognition / handwriting clean-up of a freshly drawn stroke.
    // The echo of a refinement's own drawing assignment is skipped; the
    // change that started it saves the refined drawing below.
    if (_pencilKitCoordinator.strokeRefiner.isApplyingRefinement) return;
    [_pencilKitCoordinator.strokeRefiner canvasViewDrawingDidChange:canvasView];
    const auto &props = *std::static_pointer_cast<PdfAnnotationViewProps const>(_props);
    if (!props.autoSave || !props.canvasMode) {
        return;
    }
    NSString * filePath = [[NSString alloc] initWithUTF8String: props.annotationFile.c_str()];
    [self saveCanvasDrawingToDisk:filePath];
}

Class<RCTComponentViewProtocol> PdfAnnotationViewCls(void)
{
    return PdfAnnotationView.class;
}

- (UIColor *)hexStringToColor:(NSString *)colorString {
    // Ensure the string starts with "#" and has the correct length (8 characters for AARRGGBB format)
    if ([colorString hasPrefix:@"#"] && (colorString.length == 9 || colorString.length == 7)) {
        // Remove the "#" and process the hex string
        NSString *hexString = [colorString substringFromIndex:1];
        unsigned int hexValue;
        NSScanner *scanner = [NSScanner scannerWithString:hexString];
        [scanner scanHexInt:&hexValue];

        // Extract alpha, red, green, and blue components
        CGFloat alpha = ((hexValue >> 24) & 0xFF) / 255.0;
        CGFloat red = ((hexValue >> 16) & 0xFF) / 255.0;
        CGFloat green = ((hexValue >> 8) & 0xFF) / 255.0;
        CGFloat blue = (hexValue & 0xFF) / 255.0;

        if (hexString.length == 8) {
            return [UIColor colorWithRed:red green:green blue:blue alpha:alpha];
        }
        if (hexString.length == 6) {
            return [UIColor colorWithRed:red green:green blue:blue alpha:1];
        }
    }

    // If the string is not a valid hex color with alpha or RGB, return default color (black)
    return [UIColor blackColor];
}

@end
