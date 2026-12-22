#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dispatch/dispatch.h>
#import <mach/mach.h>
#import <mach/arm/thread_status.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <substrate.h>
#include <string>
#import <pthread.h>
#import <dlfcn.h>
#import <stdatomic.h>
#import <stdbool.h>
#import <stdint.h>
#import <stdarg.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <fcntl.h>
#import <unistd.h>
#import <time.h>
#import <math.h>
#import <limits.h>
#import <errno.h>

// Only this app's process and its Documents directory are accessed.
// Version 0.6 validates the executable from the live method address, not dyld index.
// Scalar tap processing is preferred; guarded point-snapshot fallback is tap-only.
// Real drags are completed synchronously.
// It never changes GPS, maps, account data, licensing, networking, or the app executable.
static int logFD = -1;
static _Atomic unsigned int lineCount;
static _Atomic bool mainPingPending;
static _Atomic bool appActive;
static _Atomic uint64_t lastMainNS;
static _Atomic uint64_t uiEvents;
static _Atomic uint64_t renderFrames;
static _Atomic uintptr_t mainThreadPort;
static dispatch_source_t watchdog;
static _Thread_local unsigned int uiDispatchDepth;
static BOOL hasSendEventHook;
static BOOL hasTouchHook;
static BOOL hasScalarHook;
static NSString *touchStatus = @"WAIT";
static NSString *lastPath = @"--";
static __weak UILabel *statusLabel;
static Ivar receiverIvar, touchesIvar, countIvar;
static IMP updateTouchesIMP;
static BOOL hasGPSHook;
static BOOL shownLoadBadge;
static NSString *keyboardStatus = @"WAIT";
static NSString *keyInputStatus = @"CHECKING";
static BOOL didProbeKeyInput;
static _Atomic bool didDumpExecutable;
static _Atomic bool didDumpMetadata;
static char nativeKeyboardOverrideKey;
static _Thread_local unsigned int deferredCompletionDepth;
static uintptr_t navImageBase;
static _Atomic unsigned int gpsEmptyReturns;
static const unsigned int maxLines = 2400;

static uint64_t monotonicNS(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t) != 0) return 0;
    return (uint64_t)t.tv_sec * 1000000000ULL + (uint64_t)t.tv_nsec;
}

static void trace(const char *fmt, ...) {
    if (logFD < 0) return;
    if (atomic_fetch_add_explicit(&lineCount, 1, memory_order_relaxed) >= maxLines) return;
    char line[640];
    int prefix = snprintf(line, sizeof(line), "%.3f ", monotonicNS() / 1e9);
    if (prefix < 0 || prefix >= (int)sizeof(line) - 2) return;
    va_list args;
    va_start(args, fmt);
    int body = vsnprintf(line + prefix, sizeof(line) - (size_t)prefix - 1, fmt, args);
    va_end(args);
    if (body < 0) return;
    size_t n = strnlen(line, sizeof(line) - 2);
    line[n++] = '\n';
    // A single append write per line; no Objective-C calls or locks in the logger.
    (void)write(logFD, line, n);
}

static Method ownMethod(Class cls, SEL sel) {
    if (!cls) return NULL;
    unsigned int n = 0;
    Method *methods = class_copyMethodList(cls, &n);
    Method found = NULL;
    for (unsigned int i = 0; i < n; i++) {
        if (method_getName(methods[i]) == sel) { found = methods[i]; break; }
    }
    free(methods);
    return found;
}

static BOOL returnTypeIs(Method method, char expected) {
    char buf[128] = {0};
    method_getReturnType(method, buf, sizeof(buf));
    return buf[0] == expected;
}

static BOOL objectArg(Method method, unsigned int position) {
    char buf[128] = {0};
    method_getArgumentType(method, position, buf, sizeof(buf));
    return buf[0] == '@';
}

static void hookSendEvent(void) {
    Class cls = [UIApplication class];
    SEL sel = @selector(sendEvent:);
    Method m = ownMethod(cls, sel);
    if (!m || method_getNumberOfArguments(m) != 3 || !returnTypeIs(m, 'v') || !objectArg(m, 2)) {
        trace("skip UIApplication.sendEvent: ABI mismatch");
        return;
    }
    IMP original = method_getImplementation(m);
    IMP hook = imp_implementationWithBlock(^(id self, UIEvent *event) {
        // Do not record text, coordinates, route details, or touch contents.
        BOOL touchEvent = (event.type == UIEventTypeTouches);
        BOOL boundary = NO;
        if (touchEvent) {
            atomic_fetch_add_explicit(&uiEvents, 1, memory_order_relaxed);
            for (UITouch *touch in event.allTouches) {
                if (touch.phase == UITouchPhaseBegan || touch.phase == UITouchPhaseEnded ||
                    touch.phase == UITouchPhaseCancelled) { boundary = YES; break; }
            }
        }
        if (boundary) trace("UIApplication sendEvent begin");
        ++uiDispatchDepth;
        @try {
            ((void (*)(id, SEL, id))original)(self, sel, event);
        } @finally {
            --uiDispatchDepth;
        }
        if (boundary) trace("UIApplication sendEvent returned");
    });
    if (hook) {
        method_setImplementation(m, hook);
        hasSendEventHook = YES;
        trace("hook UIApplication.sendEvent:");
    }
}

static void hookTouch(Class cls, const char *selectorName) {
    if (!cls) return;
    SEL sel = sel_registerName(selectorName);
    Method m = ownMethod(cls, sel);
    if (!m) return;
    if (method_getNumberOfArguments(m) != 4 || !returnTypeIs(m, 'v') ||
        !objectArg(m, 2) || !objectArg(m, 3)) {
        trace("skip %s.%s ABI mismatch", class_getName(cls), selectorName);
        return;
    }
    IMP original = method_getImplementation(m);
    const char *className = class_getName(cls);
    IMP hook = imp_implementationWithBlock(^(id self, id touches, id event) {
        trace("%s %s begin", className, selectorName);
        ((void (*)(id, SEL, id, id))original)(self, sel, touches, event);
        trace("%s %s returned", className, selectorName);
    });
    if (hook) {
        method_setImplementation(m, hook);
        trace("hook %s.%s", className, selectorName);
    }
}

static void hookAppTouchMethods(void) {
    const char *classes[] = {"ApplicationView", "ApplicationWindow", "ApplicationViewController"};
    const char *selectors[] = {
        "touchesBegan:withEvent:", "touchesEnded:withEvent:", "touchesCancelled:withEvent:",
        "proceedTouchesBegan:withEvent:"
    };
    for (size_t i = 0; i < sizeof(classes) / sizeof(classes[0]); ++i) {
        Class cls = objc_getClass(classes[i]);
        trace("class %s %s", classes[i], cls ? "found" : "not present");
        if (cls) {
            for (size_t j = 0; j < sizeof(selectors) / sizeof(selectors[0]); ++j)
                hookTouch(cls, selectors[j]);
        }
    }
}


// Crash trace: UIApplication -> ApplicationView touchesEnded -> app modal
// handler -> nested CFRunLoopRunInMode, which waits for a completion flag.
// Do not bypass or mutate the app's modal state. Deliver its original touch
// completion once, outside the active UIKit sendEvent call.
static void completeAfterUIKit(dispatch_block_t callback, unsigned int attempt) {
    CFRunLoopTimerRef timer = CFRunLoopTimerCreateWithHandler(
        kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + 0.002, 0, 0, 0,
        ^(CFRunLoopTimerRef unused) {
            (void)unused;
            if (uiDispatchDepth != 0 && attempt < 25) {
                completeAfterUIKit(callback, attempt + 1);
                return;
            }
            if (uiDispatchDepth != 0)
                trace("deferral fallback: UIKit still dispatching");
            callback();
        });
    if (!timer) {
        trace("deferral fallback: timer allocation failed");
        callback();
        return;
    }
    CFRunLoopAddTimer(CFRunLoopGetMain(), timer, kCFRunLoopCommonModes);
    CFRelease(timer);
    CFRunLoopWakeUp(CFRunLoopGetMain());
}

// Same verified one-touch end path as ApplicationView: read the current point,
// clear the stored touch, update count, and call the receiver's actual vtable
// entry at +32. No vtable writes and no deferred UITouch/UIEvent objects.
typedef void (*NVTouchUp)(void *, int32_t, int32_t);
static BOOL verifyNavitelImage(const struct mach_header_64 *h);
static uintptr_t touchImageBase;
static __weak UIView *trackedView;
static __weak UITouch *trackedTouch;
static CGPoint startPoint;
static BOOL dragging;
static uint64_t gestureSerial;

static BOOL methodInApp(Method m) {
    if (!m) return NO;
    Dl_info info = {0};
    IMP imp = method_getImplementation(m);
    return dladdr((const void *)imp, &info) && (uintptr_t)info.dli_fbase == touchImageBase;
}

static void refreshStatus(void) {
    if (statusLabel)
        statusLabel.text = [NSString stringWithFormat:@"NavitelFix 1.0.1 | Touch:%@ GPS:%@\nKeyboard:%@\nKeyTarget:%@\nLast:%@",
            touchStatus, hasGPSHook ? @"OK" : @"SKIP", keyboardStatus, keyInputStatus, lastPath];
}
static void reportPath(NSString *path) {
    if (!pthread_main_np()) return;
    lastPath=path;
    refreshStatus();
}

static void *ivarAddress(UIView *view, Ivar ivar, size_t n) {
    if (!view || !ivar) return NULL;
    ptrdiff_t offset = ivar_getOffset(ivar);
    size_t size = class_getInstanceSize(object_getClass(view));
    if (offset < 0 || (size_t)offset > size || size-(size_t)offset < n) return NULL;
    return (unsigned char *)(__bridge void *)view + offset;
}

static void *receiverForView(UIView *view) {
    void *receiver = NULL;
    void *address = ivarAddress(view, receiverIvar, sizeof(receiver));
    if (address) memcpy(&receiver, address, sizeof(receiver));
    return receiver;
}

static BOOL readableRange(const void *ptr, size_t bytes) {
    if (!ptr) return NO;
    vm_address_t address = (vm_address_t)ptr;
    vm_size_t size = 0;
    vm_region_basic_info_data_64_t info = {0};
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object = MACH_PORT_NULL;
    kern_return_t kr = vm_region_64(mach_task_self(), &address, &size,
        VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &count, &object);
    if (object != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), object);
    uintptr_t p = (uintptr_t)ptr;
    return kr == KERN_SUCCESS && (info.protection & VM_PROT_READ) &&
        p >= (uintptr_t)address && p-(uintptr_t)address <= size &&
        bytes <= size-(p-(uintptr_t)address);
}

// Check the exact instructions of the original end path that we reproduce.
// This intentionally does not depend on the GPS import table's layout.
static BOOL verifiedEndInstructions(IMP imp) {
    static const uint32_t prologue[] = {0x6dbb23e9,0xa9015ff8,0xa90257f6,0xa9034ff4,0xa9047bfd};
    static const uint32_t dispatch[] = {0xf8776a60,0xf9400008,0x1e780101,0xf9401103,0x1e780122,0x14000031};
    const void *body=(const void *)imp;
    const void *call=(const void *)((uintptr_t)imp + 0xe4);
    return readableRange(body,sizeof(prologue)) && readableRange(call,sizeof(dispatch)) &&
        memcmp(body,prologue,sizeof(prologue))==0 && memcmp(call,dispatch,sizeof(dispatch))==0;
}

static NVTouchUp verifiedReceiverUp(void *receiver) {
    uintptr_t table = 0, target = 0;
    if (!readableRange(receiver,sizeof(table))) {trace("touch: receiver unreadable");return NULL;}
    memcpy(&table,receiver,sizeof(table));
    if (table < touchImageBase+0x1064000ULL || table >= touchImageBase+0x1240000ULL ||
        !readableRange((const void *)table,5*sizeof(uintptr_t))) {
        trace("touch: receiver table unavailable");return NULL;
    }
    // Exact entry used by the verified ARM64 original. Check that the target
    // is executable code in this same app, not an unrelated injected method.
    memcpy(&target,(const void *)(table+32),sizeof(target));
    Dl_info info={0};
    if (target < touchImageBase+0x4000ULL || target >= touchImageBase+0x1064000ULL ||
        (target&3) || !dladdr((const void *)target,&info) ||
        (uintptr_t)info.dli_fbase!=touchImageBase) {
        trace("touch: unexpected receiver entry");return NULL;
    }
    trace("touch: actual completion offset=0x%llx",(unsigned long long)(target-touchImageBase));
    return (NVTouchUp)target;
}

static BOOL validPoint(CGPoint p) {
    return isfinite(p.x) && isfinite(p.y) && fabs(p.x) < INT32_MAX && fabs(p.y) < INT32_MAX;
}

static double pointDistance(CGPoint a, CGPoint b) {
    return hypot(a.x-b.x, a.y-b.y);
}

static UITouch *singleTouch(NSSet *touches, UIEvent *event) {
    if (![NSThread isMainThread] || uiDispatchDepth == 0 ||
        ![touches isKindOfClass:[NSSet class]] || touches.count != 1 ||
        ![event isKindOfClass:[UIEvent class]] || event.type != UIEventTypeTouches) return nil;
    id candidate = touches.anyObject;
    return [candidate isKindOfClass:[UITouch class]] ? candidate : nil;
}

static int activeCount(UIView *view) {
    int n = -1;
    void *address = ivarAddress(view, countIvar, sizeof(n));
    if (address) memcpy(&n, address, sizeof(n));
    return n;
}

static BOOL matchingSingleTouch(UIView *view, UITouch *touch) {
    if (activeCount(view) != 1 || !touch) return NO;
    void *slots = ivarAddress(view, touchesIvar, 2*sizeof(void *));
    if (!slots) return NO;
    const void *stored[2] = {NULL, NULL};
    memcpy(stored, slots, sizeof(stored));
    return stored[0] == (__bridge const void *)touch && stored[1] == NULL;
}

static void clearTracking(void) {
    trackedView = nil;
    trackedTouch = nil;
    dragging = NO;
}

// If the native scalar layout cannot be proven, keep the original app code,
// but snapshot the point before UIKit returns. The override is consumed by
// exactly one matching locationInView: read; it cannot remain active through
// the nested modal event loop. No global change to other touches.
static BOOL hasSnapshotHook;
static __unsafe_unretained UITouch *snapshotTouch;
static __unsafe_unretained UIView *snapshotView;
static CGPoint snapshotPoint;
static BOOL snapshotActive;

static void installPointSnapshot(void) {
    SEL sel=@selector(locationInView:);
    Method m=class_getInstanceMethod([UITouch class],sel);
    if (!m || method_getNumberOfArguments(m)!=3 || !objectArg(m,2)) return;
    char result[128]={0};
    method_getReturnType(m,result,sizeof(result));
    if (strncmp(result,"{CGPoint=",9)!=0) return;
    IMP original=method_getImplementation(m);
    IMP hook=imp_implementationWithBlock(^CGPoint(UITouch *self,UIView *view) {
        if (pthread_main_np() && snapshotActive && snapshotTouch==self && snapshotView==view) {
            snapshotActive=NO;
            trace("touch: snapshot point consumed");
            reportPath(@"POINT-OK");
            return snapshotPoint;
        }
        return ((CGPoint(*)(id,SEL,id))original)(self,sel,view);
    });
    if (hook) {method_setImplementation(m,hook);hasSnapshotHook=YES;}
}

static BOOL touchMethodABI(Method m) {
    return m && method_getNumberOfArguments(m)==4 && returnTypeIs(m,'v') &&
        objectArg(m,2) && objectArg(m,3);
}

static void hookTouchCompletion(void) {
    Class cls=objc_getClass("ApplicationView");
    SEL beginSel=sel_registerName("proceedTouchesBegan:withEvent:");
    SEL moveSel=sel_registerName("proceedTouchesMoved:withEvent:");
    SEL endSel=sel_registerName("proceedTouchesEnd:withEvent:");
    SEL updateSel=sel_registerName("updateActiveTouches");
    Method begin=ownMethod(cls,beginSel), move=ownMethod(cls,moveSel),
        end=ownMethod(cls,endSel), update=ownMethod(cls,updateSel);
    if (!hasSendEventHook || !touchMethodABI(end)) {
        touchStatus=@"SKIP-E";trace("touch: end ABI unavailable");return;
    }
    // v0.4's end hook used dladdr on this actual implementation. The image
    // index/GPS section test in 0.5 incorrectly prevented touch hook setup.
    IMP endIMP=method_getImplementation(end);
    Dl_info info={0};
    if (!dladdr((const void *)endIMP,&info) || !info.dli_fbase ||
        (uintptr_t)endIMP-(uintptr_t)info.dli_fbase != 0xa8fe1cULL) {
        touchStatus=@"SKIP-O";trace("touch: end offset changed");return;
    }
    touchImageBase=(uintptr_t)info.dli_fbase;
    if (!touchMethodABI(begin) || !touchMethodABI(move) ||
        !methodInApp(begin) || !methodInApp(move)) {
        touchStatus=@"SKIP-B";trace("touch: begin/move ABI or image mismatch");return;
    }
    receiverIvar=class_getInstanceVariable(cls,"m_pEventReciever");
    touchesIvar=class_getInstanceVariable(cls,"m_pTouches");
    countIvar=class_getInstanceVariable(cls,"m_nActiveTouches");
    const char *rt=receiverIvar?ivar_getTypeEncoding(receiverIvar):NULL;
    const char *tt=touchesIvar?ivar_getTypeEncoding(touchesIvar):NULL;
    const char *ct=countIvar?ivar_getTypeEncoding(countIvar):NULL;
    BOOL ivarsOK=rt && rt[0]=='^' && tt && !strncmp(tt,"[2@",3) &&
        tt[strlen(tt)-1]==']' && ct && !strcmp(ct,"i") &&
        ivar_getOffset(touchesIvar)==ivar_getOffset(receiverIvar)+16 &&
        ivar_getOffset(countIvar)==ivar_getOffset(touchesIvar)+16;
    BOOL updateOK=methodInApp(update) && method_getNumberOfArguments(update)==2 && returnTypeIs(update,'v');
    BOOL signatureOK=verifiedEndInstructions(endIMP);
    hasScalarHook=ivarsOK && updateOK && signatureOK;
    if (hasScalarHook) updateTouchesIMP=method_getImplementation(update);
    trace("touch: real method base; ivars=%d update=%d instructions=%d",ivarsOK,updateOK,signatureOK);
    installPointSnapshot();
    touchStatus=hasScalarHook ? @"LIVE" : (hasSnapshotHook ? @"POINT" : @"TAP");
    IMP oldBegin = method_getImplementation(begin), oldMove = method_getImplementation(move),
        oldEnd = method_getImplementation(end);

    IMP newBegin = imp_implementationWithBlock(^(UIView *self, NSSet *touches, UIEvent *event) {
        UITouch *t = singleTouch(touches,event);
        ++gestureSerial;
        clearTracking();
        if (t && t.phase == UITouchPhaseBegan && (!hasScalarHook || activeCount(self)==0)) {
            CGPoint p = [t locationInView:t.view];
            if (validPoint(p)) { trackedView=self; trackedTouch=t; startPoint=p; }
        }
        ((void(*)(id,SEL,id,id))oldBegin)(self,beginSel,touches,event);
    });
    IMP newMove = imp_implementationWithBlock(^(UIView *self, NSSet *touches, UIEvent *event) {
        UITouch *t = singleTouch(touches,event);
        if (t && self==trackedView && t==trackedTouch && (!hasScalarHook || matchingSingleTouch(self,t))) {
            CGPoint p = [t locationInView:t.view];
            if (validPoint(p)) {
                // Below this small radius, keep normal finger jitter from
                // becoming a scroll. Once classified as a drag, never filter it.
                if (!dragging && pointDistance(startPoint,p)<=5.0) return;
                dragging = YES;
            }
        } else if (self==trackedView) {
            clearTracking();
        }
        ((void(*)(id,SEL,id,id))oldMove)(self,moveSel,touches,event);
    });
    IMP newEnd=imp_implementationWithBlock(^(UIView *self,NSSet *touches,UIEvent *event) {
        void (*invoke)(id,SEL,id,id)=(void(*)(id,SEL,id,id))oldEnd;
        UITouch *t=singleTouch(touches,event);
        BOOL tracked=t && self==trackedView && t==trackedTouch;
        UIView *coordinateView=t.view;
        CGPoint point=t?[t locationInView:coordinateView]:CGPointZero;
        BOOL tap=tracked && !dragging && validPoint(point) && pointDistance(startPoint,point)<=5.0;
        if (tap) point=startPoint;
        if (self==trackedView) clearTracking();

        if (!t || t.phase!=UITouchPhaseEnded || !validPoint(point)) {
            reportPath(@"PASS");invoke(self,endSel,touches,event);return;
        }
        // Never defer a known drag or unclassified/multitouch completion.
        if (!tap) {
            reportPath(tracked?@"DRAG":@"PASS");
            trace("touch: non-tap end synchronous tracked=%d",tracked);
            invoke(self,endSel,touches,event);return;
        }

        uint64_t serial=gestureSerial;
        if (hasScalarHook && matchingSingleTouch(self,t)) {
            void *receiver=receiverForView(self);
            NVTouchUp callback=verifiedReceiverUp(receiver);
            void *slots=ivarAddress(self,touchesIvar,2*sizeof(void *));
            if (callback && slots) {
                const void *empty=NULL;
                memcpy(slots,&empty,sizeof(empty));
                ((void(*)(id,SEL))updateTouchesIMP)(self,updateSel);
                int32_t x=(int32_t)point.x, y=(int32_t)point.y;
                reportPath(@"XY");
                trace("touch: native tap captured");
                completeAfterUIKit(^{
                    if (serial!=gestureSerial || receiverForView(self)!=receiver ||
                        verifiedReceiverUp(receiver)!=callback) {
                        reportPath(@"STALE");trace("touch: obsolete tap skipped");return;
                    }
                    ++deferredCompletionDepth;
                    @try {callback(receiver,x,y);}
                    @finally {--deferredCompletionDepth;}
                    trace("touch: native tap returned");
                },0);
                return;
            }
        }

        // A tap-only fallback to the proven 0.3 menu workaround. Use the
        // captured original point for the one deferred coordinate read.
        // If another gesture started, do not apply a stale release.
        NSSet *held=[touches copy];
        UIEvent *heldEvent=event;
        reportPath(hasSnapshotHook?@"POINT":@"TAP");
        trace("touch: tap-only compatibility fallback");
        completeAfterUIKit(^{
            if (serial!=gestureSerial) {reportPath(@"STALE");trace("touch: stale fallback skipped");return;}
            snapshotTouch=t;
            snapshotView=coordinateView;
            snapshotPoint=point;
            snapshotActive=hasSnapshotHook;
            ++deferredCompletionDepth;
            @try {invoke(self,endSel,held,heldEvent);}
            @finally {
                if (snapshotActive) reportPath(@"POINT-MISS");
                snapshotActive=NO;snapshotTouch=nil;snapshotView=nil;
                --deferredCompletionDepth;
            }
            trace("touch: tap fallback returned");
        },0);
    });
    if (!newBegin || !newMove || !newEnd) {touchStatus=@"SKIP-H";trace("touch: hook allocation");return;}
    method_setImplementation(begin,newBegin);
    method_setImplementation(move,newMove);
    method_setImplementation(end,newEnd);
    hasTouchHook = YES;
    trace("compat: tap-only path installed scalar=%d snapshot=%d",hasScalarHook,hasSnapshotHook);
    NSLog(@"[NavitelFix] 0.6.0 tap-only path installed");
}

// The CPU report identifies the GPS worker's CFRunLoopRunInMode call at
// main-image offset 0xa9556c (return address 0xa95570). Its requested timeout
// is 0.1 s, but a run loop without registered sources returns immediately.
// Preserve the original return value and actual location services; only add
// a 100 ms idle wait when that exact background call returns Finished fast.
// Rebind one verified, writable lazy-symbol pointer in the Navitel image;
// no text patching, system-wide interposition, or write-protection changes.
typedef SInt32 (*NVRunLoop)(CFRunLoopMode, CFTimeInterval, Boolean);
static NVRunLoop originalRunLoop;
static SInt32 navRunLoop(CFRunLoopMode mode, CFTimeInterval seconds, Boolean afterSource) {
    uintptr_t caller = (uintptr_t)__builtin_return_address(0);
    uintptr_t rel = caller >= navImageBase ? caller - navImageBase : UINTPTR_MAX;
    BOOL worker = rel == 0xa95570 && !pthread_main_np();
    BOOL relevantModal = rel == 0xa8e054 && pthread_main_np() &&
                         (uiDispatchDepth != 0 || deferredCompletionDepth != 0);
    if (relevantModal)
        trace("modal wait enter depth=%u deferred=%u seconds=%.3f",
              uiDispatchDepth, deferredCompletionDepth, seconds);
    uint64_t start = worker ? monotonicNS() : 0;
    SInt32 result = originalRunLoop(mode, seconds, afterSource);
    if (relevantModal)
        trace("modal wait returned result=%d", (int)result);
    if (worker && result == kCFRunLoopRunFinished && monotonicNS() - start < 10000000ULL) {
        unsigned int count = atomic_fetch_add_explicit(&gpsEmptyReturns, 1, memory_order_relaxed) + 1;
        if (count == 1 || count % 100 == 0)
            trace("GPS empty-run-loop backoff count=%u", count);
        const struct timespec delay = { .tv_sec = 0, .tv_nsec = 100000000L };
        (void)nanosleep(&delay, NULL);
    }
    return result;
}

static BOOL verifyNavitelImage(const struct mach_header_64 *h) {
    static const unsigned char expectedUUID[16] = {
        0x45,0x86,0x80,0x7c,0x13,0x08,0x3d,0x12,
        0xb2,0xf4,0x4a,0x33,0x49,0x96,0x26,0x3a
    };
    if (!h || h->magic != MH_MAGIC_64 || h->cputype != CPU_TYPE_ARM64 ||
        h->filetype != MH_EXECUTE || h->sizeofcmds > 1000000 || h->ncmds > 3000)
        return NO;
    const unsigned char *ptr = (const unsigned char *)(h+1);
    const unsigned char *end = ptr + h->sizeofcmds;
    BOOL uuidOK = NO, segmentOK = NO;
    for (uint32_t i=0; i<h->ncmds; ++i) {
        if (ptr + sizeof(struct load_command) > end) return NO;
        const struct load_command *lc = (const struct load_command *)ptr;
        if (lc->cmdsize < sizeof(*lc) || lc->cmdsize > (size_t)(end-ptr)) return NO;
        if (lc->cmd == LC_UUID && lc->cmdsize >= sizeof(struct uuid_command)) {
            const struct uuid_command *u = (const struct uuid_command *)lc;
            uuidOK = memcmp(u->uuid, expectedUUID, sizeof(expectedUUID)) == 0;
        } else if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(struct segment_command_64)) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            if (seg->nsects <= (lc->cmdsize-sizeof(*seg))/sizeof(struct section_64)) {
                const struct section_64 *sec = (const struct section_64 *)(seg+1);
                for (uint32_t j=0; j<seg->nsects; ++j) {
                    if (!strncmp(sec[j].sectname,"__la_symbol_ptr",16) &&
                        sec[j].addr == 0x101064b30ULL && sec[j].size >= 0x318ULL &&
                        (sec[j].flags & SECTION_TYPE) == S_LAZY_SYMBOL_POINTERS &&
                        (seg->initprot & VM_PROT_WRITE))
                        segmentOK = YES;
                }
            }
        }
        ptr += lc->cmdsize;
    }
    return uuidOK && segmentOK;
}

static BOOL writablePointer(const void *ptr) {
    vm_address_t address = (vm_address_t)ptr;
    vm_size_t size = 0;
    vm_region_basic_info_data_64_t info = {0};
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object = MACH_PORT_NULL;
    kern_return_t kr = vm_region_64(mach_task_self(), &address, &size,
                        VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &count, &object);
    if (object != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), object);
    uintptr_t target = (uintptr_t)ptr;
    return kr == KERN_SUCCESS && target >= (uintptr_t)address &&
           (target-(uintptr_t)address) <= size &&
           size-(target-(uintptr_t)address) >= sizeof(uintptr_t) &&
           (info.protection & VM_PROT_WRITE) != 0;
}

static void hookGPSRunLoop(void) {
    const struct mach_header_64 *h = touchImageBase ? (const struct mach_header_64 *)touchImageBase : (const struct mach_header_64 *)_dyld_get_image_header(0);
    if (!verifyNavitelImage(h)) { trace("skip GPS hook: image verification"); return; }
    navImageBase = (uintptr_t)h;
    uintptr_t *slot = (uintptr_t *)(navImageBase + 0x1064e40ULL);
    if (!writablePointer(slot)) { trace("skip GPS hook: import slot not writable"); return; }
    void *real = dlsym(RTLD_DEFAULT, "CFRunLoopRunInMode");
    Dl_info info = {0};
    if (!real || !dladdr(real, &info) || !info.dli_fname ||
        !strstr(info.dli_fname, "CoreFoundation")) {
        trace("skip GPS hook: no CoreFoundation implementation");
        return;
    }

    uintptr_t current = __atomic_load_n(slot, __ATOMIC_ACQUIRE);
    if (current != (uintptr_t)real && current != navImageBase + 0xcc49fcULL) {
        trace("skip GPS hook: import already redirected");
        return;
    }
    originalRunLoop = (NVRunLoop)real;
    // Avoid overwriting a concurrent change to the import entry.
    if (!__atomic_compare_exchange_n(slot, &current, (uintptr_t)&navRunLoop, false,
                                     __ATOMIC_RELEASE, __ATOMIC_RELAXED)) {
        trace("skip GPS hook: import changed during setup");
        return;
    }
    hasGPSHook = YES;
    trace("GPS run-loop hook installed for exact worker callsite");
}



// Main-menu shortcuts. The original menu builder is verified for Navitel
// 9.10.1715 (UUID checked by verifyNavitelImage). We add items through the
// same native menu-list vtable method used by the four stock tiles.
typedef void (*NVMenuAddItemFn)(void *, void *, void *, void *, void *, uint32_t, uintptr_t);
typedef void (*NVFullScreenMenuCtorFn)(void *, void *, void *, void *, void *, void *, void *, void *);
typedef void (*NVMainMenuBuilderFn)(void *, void *, void *, void *, void *, void *, void *, void *);

static NVMenuAddItemFn originalMenuAddItem;
static NVFullScreenMenuCtorFn originalFullScreenMenuCtor;
static NVMainMenuBuilderFn originalMainMenuBuilder;
typedef BOOL (*NVFindNearestDialogHelperFn)(void *, void *, BOOL);
static NVFindNearestDialogHelperFn originalFindNearestDialogHelper;
static _Thread_local BOOL insideMainMenuBuilder;
static BOOL mainMenuOpen;
static void *mainMenuListObject;
static void **mainMenuOriginalVtable;
static void **mainMenuVtableCopy;
static BOOL mainMenuShortcutsAdded;
static _Atomic bool mainMenuHooksInstalled;

static uintptr_t navRuntimeAddress(uintptr_t preferredAddress) {
    if (!navImageBase || preferredAddress < 0x100000000ULL) return 0;
    return navImageBase + (preferredAddress - 0x100000000ULL);
}

static void menuAddItemHook(void *self, void *label, void *iconNormal,
                            void *iconPressed, void *iconExtra,
                            uint32_t itemID, uintptr_t extra) {
    NVMenuAddItemFn original = originalMenuAddItem;
    if (!original) return;
    original(self, label, iconNormal, iconPressed, iconExtra, itemID, extra);

    if (self != mainMenuListObject || itemID != 0x1027 || mainMenuShortcutsAdded)
        return;

    uintptr_t currentIcon = navRuntimeAddress(0x101219e28ULL);       // sm_find_nearest.png
    uintptr_t currentPressed = navRuntimeAddress(0x101219e68ULL);    // sm_find_nearest_p.png
    uintptr_t cursorIcon = navRuntimeAddress(0x10121b4e8ULL);        // sm_near_cursor.png
    uintptr_t cursorPressed = navRuntimeAddress(0x10121b528ULL);    // sm_near_cursor_p.png

    if (!readableRange((const void *)currentIcon, 0x20) ||
        !readableRange((const void *)currentPressed, 0x20) ||
        !readableRange((const void *)cursorIcon, 0x20) ||
        !readableRange((const void *)cursorPressed, 0x20)) {
        trace("main menu shortcuts: icon resource pointers are not readable");
        return;
    }

    std::wstring currentLabel = L"Current location";
    std::wstring cursorLabel = L"Cursor";
    // These are the original FindNearestMenuExecutor command IDs:
    // 0x103e = Current location, 0x1043 = Cursor.
    original(self, &currentLabel, (void *)currentIcon, (void *)currentPressed,
             (void *)currentIcon, 0x103e, 0);
    original(self, &cursorLabel, (void *)cursorIcon, (void *)cursorPressed,
             (void *)cursorIcon, 0x1043, 0);
    mainMenuShortcutsAdded = YES;
    trace("main menu shortcuts: appended Current location (0x103e) and Cursor (0x1043)");
}

static void patchMainMenuList(void *dialog) {
    if (!dialog || !readableRange((const uint8_t *)dialog + 0x150, sizeof(void *))) {
        trace("main menu shortcuts: dialog/list field unreadable");
        return;
    }
    void *listObject = NULL;
    memcpy(&listObject, (const uint8_t *)dialog + 0x150, sizeof(listObject));
    if (!listObject || !readableRange(listObject, sizeof(void *))) {
        trace("main menu shortcuts: native menu-list object unavailable");
        return;
    }
    void **vtable = NULL;
    memcpy(&vtable, listObject, sizeof(vtable));
    const size_t vtableBytes = 0x400;
    if (!vtable || !readableRange(vtable, vtableBytes)) {
        trace("main menu shortcuts: menu-list vtable unreadable");
        return;
    }
    const size_t addSlot = 0x148 / sizeof(void *);
    void *addFunction = vtable[addSlot];
    Dl_info info = {0};
    if (!addFunction || !dladdr(addFunction, &info) ||
        (uintptr_t)info.dli_fbase != navImageBase) {
        trace("main menu shortcuts: unexpected native add-item method");
        return;
    }

    void **copy = (void **)malloc(vtableBytes);
    if (!copy) {
        trace("main menu shortcuts: vtable copy allocation failed");
        return;
    }
    memcpy(copy, vtable, vtableBytes);
    originalMenuAddItem = (NVMenuAddItemFn)addFunction;
    mainMenuOriginalVtable = vtable;
    mainMenuVtableCopy = copy;
    mainMenuListObject = listObject;
    mainMenuShortcutsAdded = NO;
    copy[addSlot] = (void *)&menuAddItemHook;
    memcpy(listObject, &copy, sizeof(copy));
    trace("main menu shortcuts: patched menu-list add method list=%p vtable=%p add=%p",
          listObject, vtable, addFunction);
}

static void fullScreenMenuCtorHook(void *self, void *a1, void *a2, void *a3,
                                   void *a4, void *a5, void *a6, void *a7) {
    if (originalFullScreenMenuCtor)
        originalFullScreenMenuCtor(self, a1, a2, a3, a4, a5, a6, a7);
    if (insideMainMenuBuilder) {
        mainMenuOpen = YES;
        if (!mainMenuListObject) patchMainMenuList(self);
    } else {
        // The original Find submenu is another FullScreenMenuDlg. Once it is
        // opened, its Current location/Cursor entries retain their old flow.
        mainMenuOpen = NO;
    }
}

static void restoreMainMenuListVtable(void) {
    if (mainMenuListObject && mainMenuOriginalVtable &&
        readableRange(mainMenuListObject, sizeof(void *))) {
        void **current = NULL;
        memcpy(&current, mainMenuListObject, sizeof(current));
        if (current == mainMenuVtableCopy)
            memcpy(mainMenuListObject, &mainMenuOriginalVtable, sizeof(mainMenuOriginalVtable));
    }
    free(mainMenuVtableCopy);
    mainMenuVtableCopy = NULL;
    mainMenuOriginalVtable = NULL;
    mainMenuListObject = NULL;
    originalMenuAddItem = NULL;
    mainMenuShortcutsAdded = NO;
}

static void mainMenuBuilderHook(void *self, void *a1, void *a2, void *a3,
                                void *a4, void *a5, void *a6, void *a7) {
    if (!originalMainMenuBuilder) return;
    restoreMainMenuListVtable();
    mainMenuOpen = NO;
    insideMainMenuBuilder = YES;
    originalMainMenuBuilder(self, a1, a2, a3, a4, a5, a6, a7);
    insideMainMenuBuilder = NO;
    if (!mainMenuShortcutsAdded)
        trace("main menu shortcuts: stock Settings item was not observed; no shortcut rows added");
    restoreMainMenuListVtable();
}



// The original Current location/Cursor actions first create a category picker.
// For the two main-menu shortcuts only, build that same native request object,
// select its first (All types) category entry, and invoke the original result
// action directly. The regular Find submenu keeps its original category picker.
static BOOL findNearestDialogHelperHook(void *self, void *parent, BOOL isCursor) {
    if (!mainMenuOpen || !originalFindNearestDialogHelper)
        return originalFindNearestDialogHelper
            ? originalFindNearestDialogHelper(self, parent, isCursor) : NO;

    mainMenuOpen = NO; // consume the main-menu-only direct-search state
    uint8_t dialogStorage[0x1b0] __attribute__((aligned(16))) = {0};
    void *dialog = dialogStorage;

    typedef void (*NVCtorFn)(void *, BOOL);
    typedef void (*NVSetParentFn)(void *, void *);
    typedef void (*NVDirectResultFn)(void *, void *);
    typedef void (*NVDtorFn)(void *);

    NVCtorFn ctor = (NVCtorFn)navRuntimeAddress(0x10008b53cULL);
    NVSetParentFn setParent = (NVSetParentFn)navRuntimeAddress(0x1002f00fcULL);
    NVDirectResultFn openResults = (NVDirectResultFn)navRuntimeAddress(0x10008b8a0ULL);
    NVDtorFn dtor = (NVDtorFn)navRuntimeAddress(0x1002f01d4ULL);

    if (!ctor || !setParent || !openResults || !dtor) {
        trace("direct All types: native helper address unavailable; falling back");
        return originalFindNearestDialogHelper(self, parent, isCursor);
    }

    ctor(dialog, isCursor);
    setParent(dialog, parent);

    void *list = NULL;
    if (readableRange((const uint8_t *)dialog + 0x170, sizeof(void *)))
        memcpy(&list, (const uint8_t *)dialog + 0x170, sizeof(list));

    void *indexArray = NULL;
    void *itemArray = NULL;
    if (list && readableRange((const uint8_t *)list + 0x490, sizeof(void *)) &&
        readableRange((const uint8_t *)list + 0x4d0, sizeof(void *))) {
        memcpy(&indexArray, (const uint8_t *)list + 0x490, sizeof(indexArray));
        memcpy(&itemArray, (const uint8_t *)list + 0x4d0, sizeof(itemArray));
    }

    void *entry = NULL;
    uint64_t itemIndex = UINT64_MAX;
    if (indexArray && readableRange(indexArray, sizeof(void *))) {
        memcpy(&entry, indexArray, sizeof(entry)); // category row zero = All types
        if (entry && readableRange((const uint8_t *)entry + 8, sizeof(itemIndex)))
            memcpy(&itemIndex, (const uint8_t *)entry + 8, sizeof(itemIndex));
    }

    void *item = NULL;
    if (itemArray && itemIndex != UINT64_MAX && itemIndex < 0x10000) {
        const uint8_t *itemSlot = (const uint8_t *)itemArray + itemIndex * 16 + 8;
        if (readableRange(itemSlot, sizeof(item)))
            memcpy(&item, itemSlot, sizeof(item));
    }

    if (item && readableRange(item, 0x10)) {
        trace("direct All types: opening native results (cursor=%d, item=%p)",
              (int)isCursor, item);
        openResults(dialog, item);
        dtor(dialog);
        return YES;
    }

    trace("direct All types: category row lookup failed; restoring original picker");
    dtor(dialog);
    return originalFindNearestDialogHelper(self, parent, isCursor);
}

static void installMainMenuHooks(void) {
    if (atomic_exchange_explicit(&mainMenuHooksInstalled, true, memory_order_relaxed)) return;
    if (!navImageBase) {
        trace("main menu shortcuts: Navitel image base unavailable");
        return;
    }
    void *ctor = (void *)navRuntimeAddress(0x10008dbb0ULL);
    void *builder = (void *)navRuntimeAddress(0x1002ab804ULL);
    Dl_info info = {0};
    if (!ctor || !builder ||
        !dladdr(ctor, &info) || (uintptr_t)info.dli_fbase != navImageBase ||
        !dladdr(builder, &info) || (uintptr_t)info.dli_fbase != navImageBase) {
        trace("main menu shortcuts: native entry-point verification failed");
        return;
    }
    MSHookFunction(ctor, (void *)&fullScreenMenuCtorHook,
                   (void **)&originalFullScreenMenuCtor);
    MSHookFunction(builder, (void *)&mainMenuBuilderHook,
                   (void **)&originalMainMenuBuilder);
    void *nearestHelper = (void *)navRuntimeAddress(0x10008b484ULL);
    if (nearestHelper && dladdr(nearestHelper, &info) &&
        (uintptr_t)info.dli_fbase == navImageBase) {
        MSHookFunction(nearestHelper, (void *)&findNearestDialogHelperHook,
                       (void **)&originalFindNearestDialogHelper);
    }
    if (originalFullScreenMenuCtor && originalMainMenuBuilder &&
        originalFindNearestDialogHelper)
        trace("main menu shortcuts: menu builder, dialog constructor, and direct All types hooks installed");
    else
        trace("main menu shortcuts: hook installation incomplete");
}



// Coordinate clipboard paste support. This is isolated to the visible
// "By coordinates" form; it does not alter touch processing or GPS handling.
static __weak UITextField *coordinateLatitudeField;
static __weak UITextField *coordinateLongitudeField;
static __weak UIControl *coordinatePasteControl;
static __weak UIButton *coordinatePasteOverlay;
static dispatch_source_t coordinatePasteMonitor;
static id coordinatePasteTarget;
static char coordinatePasteAttachedKey;
static const NSInteger coordinatePasteOverlayTag = 0x4e565046;

@interface NVCoordinatePasteTarget : NSObject
- (void)pasteCoordinates:(id)sender;
@end

static NSString *coordinateCapture(NSString *text, NSTextCheckingResult *match, NSUInteger index) {
    NSRange range = [match rangeAtIndex:index];
    if (range.location == NSNotFound || NSMaxRange(range) > text.length) return nil;
    return [text substringWithRange:range];
}

static double coordinateNumber(NSString *text) {
    return [[text stringByReplacingOccurrencesOfString:@"," withString:@"."] doubleValue];
}

static NSString *formattedCoordinate(double value, BOOL latitude) {
    if (!isfinite(value) || fabs(value) > (latitude ? 90.0 : 180.0)) return nil;
    char hemisphere = latitude ? (value < 0 ? 'S' : 'N') : (value < 0 ? 'W' : 'E');
    double absolute = fabs(value);
    NSInteger degrees = (NSInteger)floor(absolute);
    double minutes = (absolute - (double)degrees) * 60.0;
    if (minutes >= 59.9995) { degrees++; minutes = 0.0; }
    if (degrees > (latitude ? 90 : 180)) return nil;
    return [NSString stringWithFormat:@"%c%ld%C%.3f\'", hemisphere, (long)degrees, (unichar)0x00B0, minutes];
}

static BOOL parseCoordinateClipboard(NSString *raw, NSString **latitudeText, NSString **longitudeText) {
    if (latitudeText) *latitudeText = nil;
    if (longitudeText) *longitudeText = nil;
    if (![raw isKindOfClass:[NSString class]] || raw.length == 0) return NO;

    NSString *pattern =
      @"(?i)(?:([NSEW])\\s*([+-]?\\d{1,3}(?:[\\.,]\\d+)?)\\s*(?:[\\u00B0\\u00BAd]\\s*)?(?:(\\d{1,2}(?:[\\.,]\\d+)?)\\s*(?:['\\u2032m]\\s*)?(?:(\\d{1,2}(?:[\\.,]\\d+)?)\\s*(?:[\"\\u2033s]\\s*)?)?)|([+-]?\\d{1,3}(?:[\\.,]\\d+)?)\\s*(?:[\\u00B0\\u00BAd]\\s*)?(?:(\\d{1,2}(?:[\\.,]\\d+)?)\\s*(?:['\\u2032m]\\s*)?(?:(\\d{1,2}(?:[\\.,]\\d+)?)\\s*(?:[\"\\u2033s]\\s*)?)?)\\s*([NSEW]))";
    NSError *error = nil;
    NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:pattern
                                                                            options:NSRegularExpressionCaseInsensitive
                                                                              error:&error];
    BOOL found = NO;
    if (regex && !error) {
        NSArray<NSTextCheckingResult *> *matches =
            [regex matchesInString:raw options:0 range:NSMakeRange(0, raw.length)];
        for (NSTextCheckingResult *match in matches) {
            NSString *hemisphere = coordinateCapture(raw, match, 1);
            NSString *degreesString = coordinateCapture(raw, match, 2);
            NSString *minutesString = coordinateCapture(raw, match, 3);
            NSString *secondsString = coordinateCapture(raw, match, 4);
            if (!hemisphere.length) {
                degreesString = coordinateCapture(raw, match, 5);
                minutesString = coordinateCapture(raw, match, 6);
                secondsString = coordinateCapture(raw, match, 7);
                hemisphere = coordinateCapture(raw, match, 8);
            }
            if (!hemisphere.length || !degreesString.length) continue;

            double degrees = coordinateNumber(degreesString);
            double minutes = minutesString.length ? coordinateNumber(minutesString) : 0.0;
            double seconds = secondsString.length ? coordinateNumber(secondsString) : 0.0;
            if (!isfinite(degrees) || !isfinite(minutes) || !isfinite(seconds) ||
                minutes < 0.0 || minutes >= 60.0 || seconds < 0.0 || seconds >= 60.0) continue;

            unichar h = [[hemisphere uppercaseString] characterAtIndex:0];
            BOOL isLatitude = (h == 'N' || h == 'S');
            double value = fabs(degrees) + minutes / 60.0 + seconds / 3600.0;
            if (h == 'S' || h == 'W' || degrees < 0.0) value = -value;
            NSString *formatted = formattedCoordinate(value, isLatitude);
            if (!formatted) continue;
            if (isLatitude && latitudeText) *latitudeText = formatted;
            if (!isLatitude && longitudeText) *longitudeText = formatted;
            found = YES;
        }
    }
    if (found) return YES;

    // Also accept common decimal-degree pairs such as "27.8652, 42.42737".
    NSRegularExpression *decimalRegex =
        [NSRegularExpression regularExpressionWithPattern:@"([+-]?\\d{1,3}(?:\\.\\d+)?)\\s*[,;]\\s*([+-]?\\d{1,3}(?:\\.\\d+)?)"
                                                  options:0 error:nil];
    NSTextCheckingResult *decimalMatch =
        [decimalRegex firstMatchInString:raw options:0 range:NSMakeRange(0, raw.length)];
    if (decimalMatch) {
        double first = coordinateNumber(coordinateCapture(raw, decimalMatch, 1));
        double second = coordinateNumber(coordinateCapture(raw, decimalMatch, 2));
        if (fabs(first) > 90.0 && fabs(second) <= 90.0) {
            double swap = first; first = second; second = swap;
        }
        NSString *lat = formattedCoordinate(first, YES);
        NSString *lon = formattedCoordinate(second, NO);
        if (lat && lon) {
            if (latitudeText) *latitudeText = lat;
            if (longitudeText) *longitudeText = lon;
            return YES;
        }
    }
    return NO;
}

static void collectCoordinateViews(UIView *view, NSMutableArray<UITextField *> *fields,
                                   NSMutableArray<UILabel *> *labels, NSMutableArray<UIControl *> *controls) {
    if (!view || view.hidden || view.alpha < 0.01) return;
    if ([view isKindOfClass:[UITextField class]]) [fields addObject:(UITextField *)view];
    if ([view isKindOfClass:[UILabel class]]) [labels addObject:(UILabel *)view];
    if ([view isKindOfClass:[UIControl class]] && ![view isKindOfClass:[UITextField class]])
        [controls addObject:(UIControl *)view];
    for (UIView *child in view.subviews)
        collectCoordinateViews(child, fields, labels, controls);
}

static CGRect coordinateRectInWindow(UIView *view, UIWindow *window) {
    return [view convertRect:view.bounds toView:window];
}

static UITextField *nearestCoordinateField(NSArray<UITextField *> *fields, UIWindow *window,
                                           CGFloat y, UITextField *exclude) {
    UITextField *best = nil;
    CGFloat bestDistance = CGFLOAT_MAX;
    for (UITextField *field in fields) {
        if (field == exclude) continue;
        CGRect frame = coordinateRectInWindow(field, window);
        CGFloat distance = fabs(CGRectGetMidY(frame) - y);
        if (distance < bestDistance) { bestDistance = distance; best = field; }
    }
    return best;
}

static UIControl *findAdjacentCoordinateControl(NSArray<UIControl *> *controls, UIWindow *window,
                                                  CGRect first, CGRect second) {
    CGFloat right = MAX(CGRectGetMaxX(first), CGRectGetMaxX(second));
    CGFloat centerY = (CGRectGetMidY(first) + CGRectGetMidY(second)) * 0.5;
    UIControl *best = nil;
    CGFloat bestScore = CGFLOAT_MAX;
    for (UIControl *control in controls) {
        if ([control isKindOfClass:[UITextField class]] ||
            ([control isKindOfClass:[UIButton class]] && control.tag == coordinatePasteOverlayTag)) continue;
        CGRect frame = coordinateRectInWindow(control, window);
        CGFloat width = CGRectGetWidth(frame), height = CGRectGetHeight(frame);
        CGFloat yDistance = fabs(CGRectGetMidY(frame) - centerY);
        if (width < 24.0 || width > 100.0 || height < 20.0 || height > 90.0 ||
            yDistance > 55.0 || CGRectGetMinX(frame) < right - 12.0) continue;
        CGFloat score = yDistance + fabs(CGRectGetMinX(frame) - right);
        if (score < bestScore) { bestScore = score; best = control; }
    }
    return best;
}

static void detachCoordinatePasteControl(void) {
    if (coordinatePasteControl && coordinatePasteTarget) {
        [coordinatePasteControl removeTarget:coordinatePasteTarget
                                      action:@selector(pasteCoordinates:)
                            forControlEvents:UIControlEventTouchUpInside];
        objc_setAssociatedObject(coordinatePasteControl, &coordinatePasteAttachedKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    coordinatePasteControl = nil;
    [coordinatePasteOverlay removeFromSuperview];
    coordinatePasteOverlay = nil;
    coordinateLatitudeField = nil;
    coordinateLongitudeField = nil;
}

static void refreshCoordinatePasteUI(void) {
    if (![NSThread isMainThread]) return;
    UIWindow *window = [UIApplication sharedApplication].keyWindow;
    if (!window) { detachCoordinatePasteControl(); return; }

    NSMutableArray<UITextField *> *fields = [NSMutableArray array];
    NSMutableArray<UILabel *> *labels = [NSMutableArray array];
    NSMutableArray<UIControl *> *controls = [NSMutableArray array];
    collectCoordinateViews(window, fields, labels, controls);

    UILabel *latitudeLabel = nil, *longitudeLabel = nil;
    BOOL hasCoordinateTitle = NO;
    for (UILabel *label in labels) {
        NSString *value = label.text ?: label.accessibilityLabel ?: @"";
        if ([value rangeOfString:@"latitude" options:NSCaseInsensitiveSearch].location != NSNotFound)
            latitudeLabel = label;
        if ([value rangeOfString:@"longitude" options:NSCaseInsensitiveSearch].location != NSNotFound)
            longitudeLabel = label;
        if ([value rangeOfString:@"by coordinates" options:NSCaseInsensitiveSearch].location != NSNotFound)
            hasCoordinateTitle = YES;
    }
    for (UITextField *field in fields) {
        NSString *value = [NSString stringWithFormat:@"%@ %@", field.placeholder ?: @"",
                           field.accessibilityLabel ?: @""];
        if ([value rangeOfString:@"latitude" options:NSCaseInsensitiveSearch].location != NSNotFound)
            latitudeLabel = latitudeLabel ?: (UILabel *)field;
        if ([value rangeOfString:@"longitude" options:NSCaseInsensitiveSearch].location != NSNotFound)
            longitudeLabel = longitudeLabel ?: (UILabel *)field;
    }

    BOOL coordinateScreen = (latitudeLabel && longitudeLabel) || (hasCoordinateTitle && fields.count >= 2);
    if (!coordinateScreen || fields.count < 2) {
        detachCoordinatePasteControl();
        return;
    }

    UITextField *latitude = nil, *longitude = nil;
    if (latitudeLabel && longitudeLabel &&
        [latitudeLabel isKindOfClass:[UIView class]] && [longitudeLabel isKindOfClass:[UIView class]]) {
        latitude = nearestCoordinateField(fields, window,
            CGRectGetMidY(coordinateRectInWindow((UIView *)latitudeLabel, window)), nil);
        longitude = nearestCoordinateField(fields, window,
            CGRectGetMidY(coordinateRectInWindow((UIView *)longitudeLabel, window)), latitude);
    }
    if (!latitude || !longitude) {
        NSArray<UITextField *> *sorted = [fields sortedArrayUsingComparator:^NSComparisonResult(UITextField *a, UITextField *b) {
            CGFloat ay = CGRectGetMidY(coordinateRectInWindow(a, window));
            CGFloat by = CGRectGetMidY(coordinateRectInWindow(b, window));
            return ay < by ? NSOrderedAscending : (ay > by ? NSOrderedDescending : NSOrderedSame);
        }];
        CGFloat bestScore = CGFLOAT_MAX;
        for (NSUInteger i = 0; i < sorted.count; ++i) {
            CGRect a = coordinateRectInWindow(sorted[i], window);
            for (NSUInteger j = i + 1; j < sorted.count; ++j) {
                CGRect b = coordinateRectInWindow(sorted[j], window);
                CGFloat dy = CGRectGetMidY(b) - CGRectGetMidY(a);
                if (dy < 14.0 || dy > 100.0) continue;
                CGFloat dx = fabs(CGRectGetMinX(a) - CGRectGetMinX(b));
                CGFloat score = fabs(dy - 38.0) + dx;
                if (score < bestScore) { bestScore = score; latitude = sorted[i]; longitude = sorted[j]; }
            }
        }
    }
    if (!latitude || !longitude || latitude == longitude) {
        detachCoordinatePasteControl();
        return;
    }

    coordinateLatitudeField = latitude;
    coordinateLongitudeField = longitude;
    CGRect first = coordinateRectInWindow(latitude, window);
    CGRect second = coordinateRectInWindow(longitude, window);
    UIControl *candidate = findAdjacentCoordinateControl(controls, window, first, second);

    if (candidate) {
        [coordinatePasteOverlay removeFromSuperview];
        coordinatePasteOverlay = nil;
        if (coordinatePasteControl != candidate) {
            detachCoordinatePasteControl();
            coordinateLatitudeField = latitude;
            coordinateLongitudeField = longitude;
            coordinatePasteControl = candidate;
        }
        if (![objc_getAssociatedObject(candidate, &coordinatePasteAttachedKey) boolValue]) {
            [candidate addTarget:coordinatePasteTarget action:@selector(pasteCoordinates:)
                forControlEvents:UIControlEventTouchUpInside];
            objc_setAssociatedObject(candidate, &coordinatePasteAttachedKey, @YES,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return;
    }

    if (coordinatePasteControl) detachCoordinatePasteControl();
    coordinateLatitudeField = latitude;
    coordinateLongitudeField = longitude;
    UIButton *button = coordinatePasteOverlay;
    if (!button) {
        button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.tag = coordinatePasteOverlayTag;
        [button setTitle:@"Paste" forState:UIControlStateNormal];
        button.titleLabel.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightSemibold];
        button.backgroundColor = [UIColor colorWithWhite:0.88 alpha:0.98];
        button.layer.cornerRadius = 5.0;
        button.layer.borderWidth = 1.0;
        button.layer.borderColor = [UIColor colorWithWhite:0.58 alpha:1.0].CGColor;
        [button addTarget:coordinatePasteTarget action:@selector(pasteCoordinates:)
          forControlEvents:UIControlEventTouchUpInside];
        [window addSubview:button];
        coordinatePasteOverlay = button;
    }
    CGFloat x = MAX(CGRectGetMaxX(first), CGRectGetMaxX(second)) + 5.0;
    CGFloat width = 50.0, height = 40.0;
    x = MIN(x, window.bounds.size.width - width - 5.0);
    CGFloat centerY = (CGRectGetMidY(first) + CGRectGetMidY(second)) * 0.5;
    button.frame = CGRectMake(MAX(4.0, x), centerY - height * 0.5, width, height);
    [window bringSubviewToFront:button];
}

static UITextField *findActiveCoordinateField(UIView *view) {
    if ([view isFirstResponder] && [view isKindOfClass:[UITextField class]])
        return (UITextField *)view;
    for (UIView *child in view.subviews) {
        UITextField *found = findActiveCoordinateField(child);
        if (found) return found;
    }
    return nil;
}

static void setCoordinateFieldText(UITextField *field, NSString *value) {
    if (!field || !value.length) return;
    field.text = value;
    [field sendActionsForControlEvents:UIControlEventEditingChanged];
}

static void refreshNativeKeyboard(void) {
    if (![NSThread isMainThread]) return;
    UIWindow *window = [UIApplication sharedApplication].keyWindow;
    if (!window) return;
    NSMutableArray<UITextField *> *fields = [NSMutableArray array];
    NSMutableArray<UILabel *> *labels = [NSMutableArray array];
    NSMutableArray<UIControl *> *controls = [NSMutableArray array];
    collectCoordinateViews(window, fields, labels, controls);
    BOOL found = NO, cleared = NO, active = NO, overridden = NO;
    CGFloat limit = MIN(380.0, window.bounds.size.height * 0.48);
    for (UITextField *field in fields) {
        if (field.hidden || field.alpha < 0.05) continue;
        CGRect frame = coordinateRectInWindow(field, window);
        if (CGRectGetMidY(frame) > limit && !field.isFirstResponder && !field.inputView) continue;
        found = YES;
        if (field.inputView) {
            field.inputView = nil;
            field.keyboardType = UIKeyboardTypeDefault;
            field.autocorrectionType = UITextAutocorrectionTypeDefault;
            field.spellCheckingType = UITextSpellCheckingTypeDefault;
            objc_setAssociatedObject(field, &nativeKeyboardOverrideKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if (field.isFirstResponder) [field reloadInputViews];
            cleared = YES;
            trace("native keyboard: cleared custom UITextField inputView");
        }
        if (field.isFirstResponder && !field.inputView) active = YES;
        if ([objc_getAssociatedObject(field, &nativeKeyboardOverrideKey) boolValue]) overridden = YES;
    }
    NSString *next = active ? @"NATIVE INPUT ACTIVE" :
        ((cleared || overridden) ? @"OVERRIDE APPLIED" :
        (found ? @"UIKit field found" : @"NO UIKit field (custom UI)"));
    if (![keyboardStatus isEqualToString:next]) {
        keyboardStatus = next;
        trace("native keyboard status: %s", keyboardStatus.UTF8String);
        refreshStatus();
    }
}

@implementation NVCoordinatePasteTarget
- (void)pasteCoordinates:(id)sender {
    NSString *raw = [UIPasteboard generalPasteboard].string;
    if (![raw isKindOfClass:[NSString class]] || raw.length == 0) {
        trace("coordinate paste: clipboard empty");
        return;
    }

    NSString *latitude = nil, *longitude = nil;
    BOOL parsed = parseCoordinateClipboard(raw, &latitude, &longitude);
    if (parsed && latitude.length && longitude.length) {
        setCoordinateFieldText(coordinateLatitudeField, latitude);
        setCoordinateFieldText(coordinateLongitudeField, longitude);
        trace("coordinate paste: latitude and longitude");
    } else if (parsed && latitude.length) {
        setCoordinateFieldText(coordinateLatitudeField, latitude);
        trace("coordinate paste: latitude");
    } else if (parsed && longitude.length) {
        setCoordinateFieldText(coordinateLongitudeField, longitude);
        trace("coordinate paste: longitude");
    } else {
        UIWindow *window = [UIApplication sharedApplication].keyWindow;
        UITextField *active = window ? findActiveCoordinateField(window) : nil;
        if (!active) active = coordinateLatitudeField ?: coordinateLongitudeField;
        if (active) {
            setCoordinateFieldText(active, [raw stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]]);
            trace("coordinate paste: raw text to active field");
        } else {
            [[UIApplication sharedApplication] sendAction:@selector(paste:)
                to:nil from:sender forEvent:nil];
            trace("coordinate paste: standard responder action");
        }
    }
    UINotificationFeedbackGenerator *feedback = [[UINotificationFeedbackGenerator alloc] init];
    [feedback notificationOccurred:UINotificationFeedbackTypeSuccess];
}
@end

static void inspectInputViewTree(UIView *view, unsigned int *reported) {
    if (!view || *reported >= 80) return;
    const char *name = class_getName(object_getClass(view));
    if (name && (strstr(name, "ApplicationView") || strstr(name, "Edit") ||
                 strstr(name, "Search") || strstr(name, "Keyboard") ||
                 strstr(name, "TextField") || strstr(name, "TextView"))) {
        trace("input view class=%s first=%d canFirst=%d uiKey=%d hidden=%d",
              name, view.isFirstResponder, view.canBecomeFirstResponder,
              class_conformsToProtocol(object_getClass(view), @protocol(UIKeyInput)),
              view.hidden);
        ++(*reported);
    }
    for (UIView *child in view.subviews) inspectInputViewTree(child, reported);
}

static void inspectInputRuntime(void) {
    if (didProbeKeyInput || ![NSThread isMainThread]) return;
    didProbeKeyInput = YES;
    Class appView = objc_getClass("ApplicationView");
    if (appView) {
        BOOL conforms = class_conformsToProtocol(appView, @protocol(UIKeyInput));
        BOOL ownInsert = ownMethod(appView, @selector(insertText:)) != NULL;
        BOOL ownDelete = ownMethod(appView, @selector(deleteBackward)) != NULL;
        Method canFirst = class_getInstanceMethod(appView, @selector(canBecomeFirstResponder));
        trace("ApplicationView key probe uiKey=%d ownInsert=%d ownDelete=%d canFirstMethod=%d",
              conforms, ownInsert, ownDelete, canFirst != NULL);
        keyInputStatus = [NSString stringWithFormat:@"AppView UIKeyInput:%@",
                          conforms ? @"YES" : @"NO"];
    } else {
        trace("ApplicationView class not found at runtime");
        keyInputStatus = @"AppView not found";
    }

    int count = objc_getClassList(NULL, 0);
    if (count > 0 && count < 50000) {
        __unsafe_unretained Class *classes = (__unsafe_unretained Class *)calloc((size_t)count, sizeof(Class));
        if (classes) {
            int actual = objc_getClassList(classes, count);
            unsigned int logged = 0;
            for (int i = 0; i < actual && logged < 100; ++i) {
                Class cls = classes[i];
                const char *name = class_getName(cls);
                if (!name) continue;
                BOOL named = strstr(name, "ApplicationView") || strstr(name, "Edit") ||
                             strstr(name, "Search") || strstr(name, "Keyboard") ||
                             strstr(name, "Input") || strstr(name, "Text");
                BOOL insert = ownMethod(cls, @selector(insertText:)) != NULL;
                BOOL remove = ownMethod(cls, @selector(deleteBackward)) != NULL;
                if (named || insert || remove) {
                    trace("input class=%s uiKey=%d ownInsert=%d ownDelete=%d",
                          name, class_conformsToProtocol(cls, @protocol(UIKeyInput)),
                          insert, remove);
                    ++logged;
                }
            }
            trace("input runtime classes=%d logged=%u", actual, logged);
            free(classes);
        }
    }

    UIWindow *window = [UIApplication sharedApplication].keyWindow;
    unsigned int reported = 0;
    inspectInputViewTree(window, &reported);
    trace("input view candidates=%u", reported);
    refreshStatus();
}

static void startCoordinatePasteMonitor(void) {
    if (coordinatePasteMonitor) return;
    coordinatePasteTarget = [NVCoordinatePasteTarget new];
    coordinatePasteMonitor = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                     dispatch_get_main_queue());
    dispatch_source_set_timer(coordinatePasteMonitor,
        dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2),
        NSEC_PER_SEC / 2, NSEC_PER_SEC / 10);
    dispatch_source_set_event_handler(coordinatePasteMonitor, ^{
        @autoreleasepool { refreshCoordinatePasteUI(); refreshNativeKeyboard(); }
    });
    dispatch_resume(coordinatePasteMonitor);
}

static void showLoadBadge(unsigned int retry) {
    if (shownLoadBadge) return;
    UIWindow *window = [UIApplication sharedApplication].keyWindow;
    if (!window || !window.bounds.size.width) {
        if (retry < 8) {
            CFRunLoopTimerRef timer = CFRunLoopTimerCreateWithHandler(
                kCFAllocatorDefault, CFAbsoluteTimeGetCurrent()+0.5, 0, 0, 0,
                ^(CFRunLoopTimerRef t){ (void)t; showLoadBadge(retry+1); });
            if (timer) {
                CFRunLoopAddTimer(CFRunLoopGetMain(), timer, kCFRunLoopCommonModes);
                CFRelease(timer);
            }
        }
        return;
    }
    shownLoadBadge = YES;
    CGFloat width = MIN(window.bounds.size.width - 20.0, 300.0);
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(
        (window.bounds.size.width-width)/2.0,
        MAX(window.safeAreaInsets.top+4.0, 30.0), width, 68.0)];
    statusLabel=label;
    label.numberOfLines=4;
    refreshStatus();
    label.backgroundColor = [UIColor colorWithWhite:0 alpha:0.84];
    label.textColor = UIColor.whiteColor;
    label.textAlignment = NSTextAlignmentCenter;
    label.font = [UIFont boldSystemFontOfSize:12];
    label.adjustsFontSizeToFitWidth = YES;
    label.minimumScaleFactor = 0.7;
    label.userInteractionEnabled = NO;
    label.accessibilityElementsHidden = YES;
    label.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin|UIViewAutoresizingFlexibleRightMargin;
    [window addSubview:label];
    [window bringSubviewToFront:label];
    trace("visible load marker touch=%d scalar=%d gps=%d", hasTouchHook, hasScalarHook, hasGPSHook);
    CFRunLoopTimerRef removeTimer = CFRunLoopTimerCreateWithHandler(
        kCFAllocatorDefault, CFAbsoluteTimeGetCurrent()+25.0, 0, 0, 0,
        ^(CFRunLoopTimerRef t){ (void)t; [label removeFromSuperview]; });
    if (removeTimer) {
        CFRunLoopAddTimer(CFRunLoopGetMain(), removeTimer, kCFRunLoopCommonModes);
        CFRelease(removeTimer);
    } else [label removeFromSuperview];
}

static void hookRender(void) {
    Class cls = objc_getClass("EAGLContext");
    SEL sel = sel_registerName("presentRenderbuffer:");
    Method m = ownMethod(cls, sel);
    char arg[128] = {0};
    if (m && method_getNumberOfArguments(m) == 3)
        method_getArgumentType(m, 2, arg, sizeof(arg));
    if (!m || method_getNumberOfArguments(m) != 3 ||
        !(returnTypeIs(m, 'B') || returnTypeIs(m, 'c')) || arg[0] != 'I') {
        trace("skip EAGLContext.presentRenderbuffer: absent or ABI mismatch");
        return;
    }
    IMP original = method_getImplementation(m);
    IMP hook = imp_implementationWithBlock(^BOOL(id self, unsigned int target) {
        BOOL result = ((BOOL (*)(id, SEL, unsigned int))original)(self, sel, target);
        if (result) atomic_fetch_add_explicit(&renderFrames, 1, memory_order_relaxed);
        return result;
    });
    if (hook) {
        method_setImplementation(m, hook);
        trace("hook EAGLContext.presentRenderbuffer:");
    }
}

static void sampleMainThread(void) {
#if defined(__arm64__) || defined(__aarch64__)
    thread_t thread = (thread_t)atomic_load_explicit(&mainThreadPort, memory_order_relaxed);
    if (thread == MACH_PORT_NULL) return;
    arm_thread_state64_t state;
    mach_msg_type_number_t count = ARM_THREAD_STATE64_COUNT;
    kern_return_t kr = thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t)&state, &count);
    if (kr != KERN_SUCCESS) {
        trace("main thread sample unavailable (%d)", kr);
        return;
    }
    uintptr_t pc = (uintptr_t)arm_thread_state64_get_pc(state);
    Dl_info info = {0};
    if (pc && dladdr((const void *)pc, &info) && info.dli_fname && info.dli_fbase) {
        const char *base = strrchr(info.dli_fname, '/');
        trace("main thread sample image=%s offset=0x%llx symbol=%s",
              base ? base + 1 : info.dli_fname,
              (unsigned long long)(pc - (uintptr_t)info.dli_fbase),
              info.dli_sname ? info.dli_sname : "(stripped)");
    } else {
        trace("main thread sample pc=0x%llx", (unsigned long long)pc);
    }
#endif
}

static void startWatchdog(void) {
    dispatch_queue_t queue = dispatch_queue_create("com.mfxsmax.navitelfix.watchdog", DISPATCH_QUEUE_SERIAL);
    watchdog = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    dispatch_source_set_timer(watchdog, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
                              NSEC_PER_SEC, NSEC_PER_SEC / 10);
    __block uint64_t previousFrames = 0;
    __block uint64_t previousEvents = 0;
    __block unsigned int stuckTicks = 0;
    dispatch_source_set_event_handler(watchdog, ^{
        if (atomic_load_explicit(&lineCount, memory_order_relaxed) >= maxLines) {
            dispatch_source_cancel(watchdog);
            return;
        }
        if (!atomic_load_explicit(&appActive, memory_order_relaxed)) { stuckTicks = 0; return; }
        uint64_t now = monotonicNS();
        uint64_t last = atomic_load_explicit(&lastMainNS, memory_order_relaxed);
        uint64_t age = now >= last ? now - last : 0;
        uint64_t frames = atomic_load_explicit(&renderFrames, memory_order_relaxed);
        uint64_t events = atomic_load_explicit(&uiEvents, memory_order_relaxed);
        trace("tick main_age_ms=%llu events_delta=%llu frames_delta=%llu",
              (unsigned long long)(age / 1000000ULL),
              (unsigned long long)(events - previousEvents),
              (unsigned long long)(frames - previousFrames));
        previousFrames = frames; previousEvents = events;
        if (last && age >= 3000000000ULL) {
            if (++stuckTicks <= 3 || stuckTicks % 5 == 0) sampleMainThread();
        } else stuckTicks = 0;
        // At most one pending ping if the main queue is actually blocked.
        if (!atomic_exchange_explicit(&mainPingPending, true, memory_order_relaxed)) {
            dispatch_async(dispatch_get_main_queue(), ^{
                atomic_store_explicit(&lastMainNS, monotonicNS(), memory_order_relaxed);
                atomic_store_explicit(&mainPingPending, false, memory_order_relaxed);
            });
        }
    });
    dispatch_resume(watchdog);
}


static void dumpDecryptedMainText(void) {
    if (atomic_exchange_explicit(&didDumpExecutable, true, memory_order_relaxed)) return;
    uint32_t imageCount = _dyld_image_count();
    for (uint32_t i = 0; i < imageCount; ++i) {
        const char *imageName = _dyld_get_image_name(i);
        if (!imageName || !strstr(imageName, "/navitel.app/navitel")) continue;
        const struct mach_header *header = _dyld_get_image_header(i);
        if (!header || header->magic != MH_MAGIC_64) {
            trace("menu dump: main image is not a 64-bit Mach-O");
            return;
        }
        const struct mach_header_64 *mh = (const struct mach_header_64 *)header;
        intptr_t slide = _dyld_get_image_vmaddr_slide(i);
        const struct load_command *command =
            (const struct load_command *)((const uint8_t *)mh + sizeof(struct mach_header_64));
        for (uint32_t c = 0; c < mh->ncmds; ++c) {
            if (command->cmd == LC_SEGMENT_64) {
                const struct segment_command_64 *segment =
                    (const struct segment_command_64 *)command;
                if (strncmp(segment->segname, "__TEXT", sizeof(segment->segname)) == 0) {
                    uint64_t length = segment->filesize;
                    if (!length || length > 64ULL * 1024ULL * 1024ULL) {
                        trace("menu dump: invalid __TEXT size=%llu", (unsigned long long)length);
                        return;
                    }
                    uintptr_t address = (uintptr_t)((intptr_t)segment->vmaddr + slide);
                    NSString *documents = NSSearchPathForDirectoriesInDomains(
                        NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
                    if (!documents.length) {
                        trace("menu dump: Documents path unavailable");
                        return;
                    }
                    NSString *path = [documents stringByAppendingPathComponent:
                                      @"NavitelFix-navitel-text.bin"];
                    int fd = open(path.fileSystemRepresentation,
                                  O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
                    if (fd < 0) {
                        trace("menu dump: open failed errno=%d", errno);
                        return;
                    }
                    uint64_t offset = 0;
                    BOOL ok = YES;
                    while (offset < length) {
                        size_t chunk = (size_t)MIN(1024ULL * 1024ULL, length - offset);
                        ssize_t written = write(fd, (const void *)(address + (uintptr_t)offset), chunk);
                        if (written <= 0) {
                            trace("menu dump: write failed errno=%d offset=%llu",
                                  errno, (unsigned long long)offset);
                            ok = NO;
                            break;
                        }
                        offset += (uint64_t)written;
                    }
                    (void)fsync(fd);
                    close(fd);
                    trace("menu dump: %s bytes=%llu image=%s",
                          ok ? "complete" : "partial",
                          (unsigned long long)offset, imageName);
                    return;
                }
            }
            command = (const struct load_command *)((const uint8_t *)command + command->cmdsize);
        }
        trace("menu dump: __TEXT segment not found");
        return;
    }
    trace("menu dump: Navitel executable image not found");
}


typedef struct __attribute__((packed)) {
    char magic[8];
    uint32_t version;
    uint32_t sectionCount;
} NavitelMetadataDumpHeader;

typedef struct __attribute__((packed)) {
    char segment[16];
    char section[16];
    uint64_t vmaddr;
    uint64_t size;
} NavitelMetadataSectionHeader;

static BOOL writeBytesFully(int fd, const void *buffer, size_t length) {
    const uint8_t *bytes = (const uint8_t *)buffer;
    size_t done = 0;
    while (done < length) {
        ssize_t n = write(fd, bytes + done, length - done);
        if (n <= 0) return NO;
        done += (size_t)n;
    }
    return YES;
}

static BOOL metadataSectionAllowed(const char *name) {
    static const char *const allowed[] = {
        "__const", "__cfstring", "__objc_classlist", "__objc_nlclslist",
        "__objc_catlist", "__objc_nlcatlist", "__objc_protolist",
        "__objc_imageinfo", "__objc_const", "__objc_selrefs",
        "__objc_protorefs", "__objc_classrefs", "__objc_superrefs",
        "__objc_ivar", "__objc_data"
    };
    for (size_t i = 0; i < sizeof(allowed)/sizeof(allowed[0]); ++i)
        if (strncmp(name, allowed[i], 16) == 0) return YES;
    return NO;
}

// Export only static read-only metadata sections. Mutable __data/__bss and
// runtime application state are intentionally excluded from this diagnostic.
static void dumpNavitelMetadata(void) {
    if (atomic_exchange_explicit(&didDumpMetadata, true, memory_order_relaxed)) return;
    uint32_t imageCount = _dyld_image_count();
    for (uint32_t i = 0; i < imageCount; ++i) {
        const char *imageName = _dyld_get_image_name(i);
        if (!imageName || !strstr(imageName, "/navitel.app/navitel")) continue;
        const struct mach_header *header = _dyld_get_image_header(i);
        if (!header || header->magic != MH_MAGIC_64) {
            trace("metadata dump: main image is not a 64-bit Mach-O");
            return;
        }
        const struct mach_header_64 *mh = (const struct mach_header_64 *)header;
        intptr_t slide = _dyld_get_image_vmaddr_slide(i);
        struct {
            const struct section_64 *section;
            const char *segmentName;
        } selected[128];
        uint32_t selectedCount = 0;
        const struct load_command *command =
            (const struct load_command *)((const uint8_t *)mh + sizeof(struct mach_header_64));
        for (uint32_t c = 0; c < mh->ncmds; ++c) {
            if (command->cmd == LC_SEGMENT_64) {
                const struct segment_command_64 *segment =
                    (const struct segment_command_64 *)command;
                if (strncmp(segment->segname, "__DATA", 16) == 0 ||
                    strncmp(segment->segname, "__DATA_CONST", 16) == 0) {
                    const struct section_64 *section =
                        (const struct section_64 *)((const uint8_t *)segment + sizeof(*segment));
                    for (uint32_t j = 0; j < segment->nsects; ++j) {
                        if (selectedCount >= sizeof(selected)/sizeof(selected[0])) break;
                        if (!metadataSectionAllowed(section[j].sectname) ||
                            !section[j].size || section[j].size > 2ULL*1024ULL*1024ULL)
                            continue;
                        uintptr_t address = (uintptr_t)((intptr_t)section[j].addr + slide);
                        if (!readableRange((const void *)address, (size_t)section[j].size)) {
                            trace("metadata dump: skip unreadable %s,%s",
                                  segment->segname, section[j].sectname);
                            continue;
                        }
                        selected[selectedCount].section = &section[j];
                        selected[selectedCount].segmentName = segment->segname;
                        ++selectedCount;
                    }
                }
            }
            command = (const struct load_command *)((const uint8_t *)command + command->cmdsize);
        }
        NSString *documents = NSSearchPathForDirectoriesInDomains(
            NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        if (!documents.length) {
            trace("metadata dump: Documents path unavailable");
            return;
        }
        NSString *path = [documents stringByAppendingPathComponent:
                          @"NavitelFix-navitel-metadata.bin"];
        int fd = open(path.fileSystemRepresentation,
                      O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
        if (fd < 0) {
            trace("metadata dump: open failed errno=%d", errno);
            return;
        }
        NavitelMetadataDumpHeader dumpHeader = {};
        memcpy(dumpHeader.magic, "NVMETA1", 7);
        dumpHeader.version = 1;
        dumpHeader.sectionCount = selectedCount;
        BOOL ok = writeBytesFully(fd, &dumpHeader, sizeof(dumpHeader));
        for (uint32_t j = 0; ok && j < selectedCount; ++j) {
            const struct section_64 *section = selected[j].section;
            NavitelMetadataSectionHeader sectionHeader = {};
            strncpy(sectionHeader.segment, selected[j].segmentName, sizeof(sectionHeader.segment)-1);
            strncpy(sectionHeader.section, section->sectname, sizeof(sectionHeader.section)-1);
            sectionHeader.vmaddr = (uint64_t)((intptr_t)section->addr + slide);
            sectionHeader.size = section->size;
            ok = writeBytesFully(fd, &sectionHeader, sizeof(sectionHeader));
            uintptr_t address = (uintptr_t)sectionHeader.vmaddr;
            uint64_t remaining = section->size;
            while (ok && remaining) {
                size_t chunk = (size_t)MIN(65536ULL, remaining);
                if (!readableRange((const void *)address, chunk) ||
                    !writeBytesFully(fd, (const void *)address, chunk)) {
                    ok = NO;
                    trace("metadata dump: write failed section=%s offset=%llu errno=%d",
                          section->sectname,
                          (unsigned long long)(section->size - remaining), errno);
                    break;
                }
                address += chunk;
                remaining -= chunk;
            }
            if (ok) trace("metadata dump: wrote %s,%s bytes=%llu",
                          selected[j].segmentName, section->sectname,
                          (unsigned long long)section->size);
        }
        (void)fsync(fd);
        close(fd);
        trace("metadata dump: %s sections=%u image=%s",
              ok ? "complete" : "partial", selectedCount, imageName);
        return;
    }
    trace("metadata dump: Navitel executable image not found");
}

static void openLocalLog(void) {
    NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (!documents.length) return;
    NSString *current = [documents stringByAppendingPathComponent:@"NavitelFix-diagnostic.log"];
    NSString *previous = [documents stringByAppendingPathComponent:@"NavitelFix-diagnostic.previous.log"];
    // Overwrite only this tweak's own previous recording; never other documents.
    if ([[NSFileManager defaultManager] fileExistsAtPath:current]) {
        (void)rename(current.fileSystemRepresentation, previous.fileSystemRepresentation);
    }
    logFD = open(current.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND | O_CLOEXEC, 0600);
}

__attribute__((constructor)) static void NavitelFixInit(void) {
    @autoreleasepool {
        if (![[NSBundle mainBundle].bundleIdentifier isEqualToString:@"su.navitel.app"]) return;
        NSString *version = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        if (![version isEqualToString:@"9.10.1715"]) return;
        openLocalLog();
        trace("NavitelFix 1.0.3 loaded; native main-menu shortcut injection enabled");
        dispatch_async(dispatch_get_main_queue(), ^{
            atomic_store_explicit(&mainThreadPort, (uintptr_t)mach_thread_self(), memory_order_relaxed);
            atomic_store_explicit(&lastMainNS, monotonicNS(), memory_order_relaxed);
            atomic_store_explicit(&appActive, [UIApplication sharedApplication].applicationState == UIApplicationStateActive,
                                  memory_order_relaxed);
            NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
            [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil
                         usingBlock:^(NSNotification *note) {
                (void)note;
                atomic_store_explicit(&lastMainNS, monotonicNS(), memory_order_relaxed);
                atomic_store_explicit(&appActive, true, memory_order_relaxed);
                trace("application active");
                showLoadBadge(0);
            }];
            [nc addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil
                         usingBlock:^(NSNotification *note) {
                (void)note;
                atomic_store_explicit(&appActive, false, memory_order_relaxed);
                trace("application inactive");
            }];
            hookSendEvent();
            hookTouchCompletion();
            hookAppTouchMethods();
            hookGPSRunLoop();
            installMainMenuHooks();
            hookRender();
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ inspectInputRuntime(); });
            startCoordinatePasteMonitor();
            trace("diagnostic ready");
            startWatchdog();
            // The on-disk App Store executable is still FairPlay-encrypted.
            // Copy its already mapped/decrypted __TEXT from memory off the main queue.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                           dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                @autoreleasepool { dumpDecryptedMainText(); dumpNavitelMetadata(); }
            });
            showLoadBadge(0);
        });
    }
}
