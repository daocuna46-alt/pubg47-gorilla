// Tweak.mm — PUBG Mobile iOS 4.7 overlay (UE4) — arm64 sideload dylib
// Offset thành viên: trích từ SDK_4.7_64_bit. GWorld: dò động trong __DATA.
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <mach/mach.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import <math.h>
#import <string.h>
#import <dispatch/dispatch.h>

// SDK công khai không ship mach/mach_vm.h -> tự khai báo 3 hàm vm_* cần dùng
extern "C" {
kern_return_t vm_read_overwrite(vm_map_t target_task, vm_address_t address, vm_size_t size,
                                vm_address_t data, vm_size_t *outsize);
kern_return_t vm_write(vm_map_t target_task, vm_address_t address, vm_address_t data, vm_size_t dataCnt);
kern_return_t vm_protect(vm_map_t target_task, vm_address_t address, vm_size_t size,
                         boolean_t set_maximum, vm_prot_t new_protection);
}
#ifndef VM_PROT_READ
#define VM_PROT_READ 1
#endif
#ifndef VM_PROT_WRITE
#define VM_PROT_WRITE 2
#endif
#ifndef VM_PROT_COPY
#define VM_PROT_COPY 0x10
#endif

// ===================== OFFSET 4.7 (từ SDK) =====================
// UWorld
static const uintptr_t W_PERSISTENT_LEVEL = 0x30;
static const uintptr_t W_GAMESTATE        = 0x428;
static const uintptr_t W_GAMEINSTANCE     = 0x470;
// ULevel
static const uintptr_t LV_OWNING_WORLD    = 0xc0;
// AGameStateBase: TArray<APlayerState*> (ptr @0, Num @8, Max @12)
static const uintptr_t GS_PLAYER_ARRAY    = 0x4c8;
// APlayerState / UAEPlayerState / STExtraPlayerState
static const uintptr_t PS_PAWN_PRIVATE    = 0x528;
static const uintptr_t PS_CAMPID          = 0x6c0;  // int, team
static const uintptr_t PS_LIVE_STATE      = 0x13f4; // uint8, 5=InDied, 6=Offline
static const uintptr_t PS_HEALTH          = 0x142c; // float
static const uintptr_t PS_HEALTH_MAX      = 0x1430; // float
// APawn / AController / APlayerController
static const uintptr_t PAWN_CONTROLLER    = 0x4e8;
static const uintptr_t CTRL_CONTROL_ROT   = 0x4e0; // Rotator: pitch, yaw, roll
static const uintptr_t PC_CAMERA_MGR      = 0x548;
// APlayerCameraManager: CameraCache(0x520) -> POV(0x10) = MinimalViewInfo
static const uintptr_t PM_CAMERA_POV      = 0x530;
static const uintptr_t POV_ROT            = 0x18;
static const uintptr_t POV_FOV            = 0x24;
// AActor / RepMovement / Capsule
static const uintptr_t ACTOR_REPMOVE      = 0x110;
static const uintptr_t REPMOVE_LOC        = 0x18;  // -> actor + 0x128
static const uintptr_t ACTOR_ROOTCOMP     = 0x208;
static const uintptr_t CAPSULE_HALF_H     = 0x9f8;
// ===============================================================

typedef struct { float x, y, z; } V3;
typedef struct { float pitch, yaw, roll; } Rot;
typedef struct { V3 feet, head, center; float hp, hpmax, dist; int camp; uintptr_t pawn; } Ent;

static Ent gSnap[64];
static int gSnapN;
static V3 gCamLoc; static Rot gCamRot; static float gCamFov = 90.f;
static uintptr_t gLocalCtrl;
static os_unfair_lock gLock = OS_UNFAIR_LOCK_INIT;
static uintptr_t gSlot;                 // địa chỉ ô nhớ chứa con trỏ GWorld
static bool gEsp = true, gBox = true, gLine = true, gHpBar = true, gDistTag = true, gAim = false;
static float gMaxDist = 300.f, gAimFov = 90.f;

static inline uintptr_t P(uintptr_t v) { return v & 0x0000FFFFFFFFFFFFULL; }

static inline bool rd(uintptr_t a, void *o, size_t n) {
    a = P(a);
    if (a < 0x100000000ULL || a >= 0x0000FFFFFFFFF000ULL) return false;
    vm_size_t got = 0;
    return vm_read_overwrite(mach_task_self(), (vm_address_t)a, (vm_size_t)n,
                             (vm_address_t)o, &got) == KERN_SUCCESS && got == (vm_size_t)n;
}
template <class T> static inline T R(uintptr_t a) { T v{}; rd(a, &v, sizeof(T)); return v; }

static inline bool wrf(uintptr_t a, float v) {
    a = P(a);
    if (a < 0x100000000ULL) return false;
    vm_protect(mach_task_self(), (vm_address_t)(a & ~(uintptr_t)0x3FFF), 0x4000, FALSE,
               VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
    return vm_write(mach_task_self(), (vm_address_t)a, (vm_address_t)&v, sizeof(v)) == KERN_SUCCESS;
}

// ---------- dò GWorld trong vùng ghi được của các image ----------
static bool validWorld(uintptr_t w) {
    if (w < 0x100000000ULL || (w & 7)) return false;
    uintptr_t lv = P(R<uintptr_t>(w + W_PERSISTENT_LEVEL));
    return lv >= 0x100000000ULL && P(R<uintptr_t>(lv + LV_OWNING_WORLD)) == w;
}

static int scoreWorld(uintptr_t w) {
    if (!validWorld(w)) return -1;
    int sc = 1;
    uintptr_t gs = P(R<uintptr_t>(w + W_GAMESTATE));
    if (gs >= 0x100000000ULL) {
        sc = 2;
        uintptr_t arr = P(R<uintptr_t>(gs + GS_PLAYER_ARRAY));
        int cnt = R<int>(gs + GS_PLAYER_ARRAY + 8);
        if (arr >= 0x100000000ULL && cnt > 0 && cnt < 200) sc = 12 + (cnt > 50 ? 5 : 0);
    }
    return sc;
}

static int gBestSc; static uintptr_t gBestSlot;

static void findWorldSlot(void) {
    gBestSc = -1; gBestSlot = 0;
    const size_t CH = 4u << 20;
    uint8_t *buf = (uint8_t *)malloc(CH);
    if (!buf) return;
    uint32_t nimg = _dyld_image_count();
    for (uint32_t ii = 0; ii < nimg && gBestSc < 12; ii++) {
        const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(ii);
        if (!mh || mh->magic != MH_MAGIC_64) continue;
        intptr_t slide = _dyld_get_image_vmaddr_slide(ii);
        const uint8_t *p = (const uint8_t *)(mh + 1);
        for (uint32_t c = 0; c < mh->ncmds && gBestSc < 12; c++) {
            const struct load_command *lc = (const struct load_command *)p;
            if (lc->cmd == LC_SEGMENT_64) {
                const struct segment_command_64 *sg = (const struct segment_command_64 *)lc;
                if ((sg->initprot & VM_PROT_WRITE) && sg->vmsize >= 0x1000 && sg->vmsize <= 0x40000000ULL) {
                    uintptr_t va = (uintptr_t)(sg->vmaddr + slide);
                    for (uintptr_t off = 0; off + 8 <= sg->vmsize && gBestSc < 12; off += CH) {
                        size_t n = (size_t)((sg->vmsize - off) < CH ? (sg->vmsize - off) : CH);
                        if (!rd(va + off, buf, n)) break;
                        for (size_t k = 0; k + 8 <= n; k += 8) {
                            uint64_t v; memcpy(&v, buf + k, 8);
                            if (v < 0x100000000ULL || v >= 0x4000000000ULL || (v & 7)) continue;
                            int sc = scoreWorld(P((uintptr_t)v));
                            if (sc > gBestSc) {
                                gBestSc = sc; gBestSlot = va + off + k;
                                if (gBestSc >= 12) break;
                            }
                        }
                    }
                }
            }
            p += lc->cmdsize;
        }
    }
    free(buf);
}

// ---------- quét player + camera 20Hz ----------
static void scanTick(void) {
    static int skip = 0;
    uintptr_t w = gSlot ? P(R<uintptr_t>(gSlot)) : 0;
    if (!gSlot || !validWorld(w)) {
        if (skip++ % 40) return;
        findWorldSlot();
        gSlot = gBestSlot;
        w = gSlot ? P(R<uintptr_t>(gSlot)) : 0;
        if (!validWorld(w)) { gSlot = 0; return; }
    }
    uintptr_t gs = P(R<uintptr_t>(w + W_GAMESTATE));
    if (gs < 0x100000000ULL) return;
    uintptr_t arr = P(R<uintptr_t>(gs + GS_PLAYER_ARRAY));
    int cnt = R<int>(gs + GS_PLAYER_ARRAY + 8);
    if (arr < 0x100000000ULL || cnt <= 0) return;
    if (cnt > 64) cnt = 64;

    // pawn local là pawn có Controller != NULL trên client
    uintptr_t lctrl = 0; int myCamp = -1;
    for (int i = 0; i < cnt && !lctrl; i++) {
        uintptr_t ps = P(R<uintptr_t>(arr + (uintptr_t)i * 8));
        if (ps < 0x100000000ULL) continue;
        uintptr_t pawn = P(R<uintptr_t>(ps + PS_PAWN_PRIVATE));
        if (pawn < 0x100000000ULL) continue;
        uintptr_t c = P(R<uintptr_t>(pawn + PAWN_CONTROLLER));
        if (c >= 0x100000000ULL) { lctrl = c; myCamp = R<int>(ps + PS_CAMPID); }
    }
    uintptr_t cm = lctrl ? P(R<uintptr_t>(lctrl + PC_CAMERA_MGR)) : 0;
    if (cm < 0x100000000ULL) return;
    uintptr_t pov = cm + PM_CAMERA_POV;
    V3 cl{}; Rot cr{}; float fov = 90.f;
    if (!rd(pov, &cl, sizeof(cl))) return;
    rd(pov + POV_ROT, &cr, sizeof(cr));
    rd(pov + POV_FOV, &fov, sizeof(fov));
    if (fov < 10.f || fov > 170.f) fov = 90.f;

    Ent tmp[64]; int n = 0;
    for (int i = 0; i < cnt && n < 64; i++) {
        uintptr_t ps = P(R<uintptr_t>(arr + (uintptr_t)i * 8));
        if (ps < 0x100000000ULL) continue;
        int camp = R<int>(ps + PS_CAMPID);
        if (myCamp >= 0 && camp == myCamp) continue;
        uint8_t live = R<uint8_t>(ps + PS_LIVE_STATE);
        if (live == 5 || live == 6) continue;
        uintptr_t pawn = P(R<uintptr_t>(ps + PS_PAWN_PRIVATE));
        if (pawn < 0x100000000ULL) continue;
        V3 loc{};
        if (!rd(pawn + ACTOR_REPMOVE + REPMOVE_LOC, &loc, sizeof(loc))) continue;
        if (!isfinite(loc.x) || !isfinite(loc.y) || !isfinite(loc.z)) continue;
        uintptr_t root = P(R<uintptr_t>(pawn + ACTOR_ROOTCOMP));
        float hh = root >= 0x100000000ULL ? R<float>(root + CAPSULE_HALF_H) : 88.f;
        if (hh < 20.f || hh > 300.f) hh = 88.f;

        Ent e{}; e.pawn = pawn; e.camp = camp; e.center = loc;
        e.feet.x = loc.x; e.feet.y = loc.y; e.feet.z = loc.z - hh;
        e.head.x = loc.x; e.head.y = loc.y; e.head.z = loc.z + hh * 0.92f;
        e.hp = R<float>(ps + PS_HEALTH);
        e.hpmax = R<float>(ps + PS_HEALTH_MAX);
        if (e.hpmax < 1.f) e.hpmax = 100.f;
        float dx = loc.x - cl.x, dy = loc.y - cl.y, dz = loc.z - cl.z;
        e.dist = sqrtf(dx*dx + dy*dy + dz*dz) * 0.01f;
        if (e.dist > gMaxDist) continue;
        tmp[n++] = e;
    }
    os_unfair_lock_lock(&gLock);
    memcpy(gSnap, tmp, sizeof(Ent) * n);
    gSnapN = n; gCamLoc = cl; gCamRot = cr; gCamFov = fov; gLocalCtrl = lctrl;
    os_unfair_lock_unlock(&gLock);
}

// ---------- chiếu world -> màn hình (pinhole, FOV ngang của UE) ----------
static bool w2s(V3 pt, V3 cam, Rot r, float fovDeg, CGSize sz, CGPoint *o) {
    float yaw = r.yaw * 0.017453292f, pit = r.pitch * 0.017453292f;
    float cy = cosf(yaw), sy = sinf(yaw), cp = cosf(pit), sp = sinf(pit);
    V3 fwd = { cp * cy, cp * sy, sp };
    V3 rgt = { -sy, cy, 0.f };
    V3 up  = { -sp * cy, -sp * sy, cp };
    float dx = pt.x - cam.x, dy = pt.y - cam.y, dz = pt.z - cam.z;
    float zc = dx*fwd.x + dy*fwd.y + dz*fwd.z;
    if (zc < 1.f) return false;
    float xc = dx*rgt.x + dy*rgt.y;
    float yc = dx*up.x + dy*up.y + dz*up.z;
    float th = tanf(fovDeg * 0.5f * 0.017453292f);
    float asp = (float)(sz.width / sz.height);
    float nx = xc / (zc * th);
    float ny = yc / (zc * (th / asp));
    o->x = (nx * 0.5f + 0.5f) * sz.width;
    o->y = (0.5f - ny * 0.5f) * sz.height;
    return true;
}

// ---------- aim: ghi thẳng ControlRotation (Controller + 0x4e0) ----------
static void aimAt(V3 tgt) {
    uintptr_t ctrl = gLocalCtrl;
    if (!ctrl) return;
    uintptr_t cm = P(R<uintptr_t>(ctrl + PC_CAMERA_MGR));
    if (cm < 0x100000000ULL) return;
    V3 cl{};
    if (!rd(cm + PM_CAMERA_POV, &cl, sizeof(cl))) return;
    float dx = tgt.x - cl.x, dy = tgt.y - cl.y, dz = tgt.z - cl.z;
    float flat = sqrtf(dx*dx + dy*dy);
    if (flat < 1.f) return;
    const float D = 57.2957795f;
    wrf(ctrl + CTRL_CONTROL_ROT,     atan2f(dz, flat) * D); // pitch, dương = ngẩng
    wrf(ctrl + CTRL_CONTROL_ROT + 4, atan2f(dy, dx)   * D); // yaw
}

// ---------- phần 3: UI ----------
@interface Act : NSObject
@property (nonatomic, copy) void (^fn)(id sender);
@end
@implementation Act
- (void)fire:(id)s { if (self.fn) self.fn(s); }
@end

static char kActKey, kDragKey;

@interface HoleView : UIView
@property (nonatomic, copy) NSArray<UIView *> *holes;
@end
@implementation HoleView
- (UIView *)hitTest:(CGPoint)p withEvent:(UIEvent *)e {
    for (UIView *h in self.holes) {
        if (h.hidden || h.alpha < 0.01f) continue;
        CGPoint q = [self convertPoint:p toView:h];
        if ([h pointInside:q withEvent:e]) return [super hitTest:p withEvent:e];
    }
    return nil; // xuyên qua xuống game
}
@end

@interface EspView : UIView
@end
@implementation EspView
- (instancetype)initWithFrame:(CGRect)r {
    if ((self = [super initWithFrame:r])) {
        self.backgroundColor = UIColor.clearColor;
        self.opaque = NO;
        self.userInteractionEnabled = NO;
    }
    return self;
}
- (void)drawRect:(CGRect)rect {
    os_unfair_lock_lock(&gLock);
    int n = gSnapN;
    Ent snap[64]; memcpy(snap, gSnap, sizeof(Ent) * n);
    V3 cam = gCamLoc; Rot rot = gCamRot; float fov = gCamFov;
    os_unfair_lock_unlock(&gLock);
    if (n == 0) return;
    CGSize sz = self.bounds.size;
    if (sz.width < 10 || sz.height < 10) return;
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    UIColor *ac = [UIColor colorWithRed:1.0 green:0.55 blue:0.08 alpha:0.95];
    NSDictionary *txt = @{ NSFontAttributeName: [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightBold],
                           NSForegroundColorAttributeName: UIColor.whiteColor };
    float best = gAimFov; bool hasT = false; V3 tgt = cam;
    for (int i = 0; i < n; i++) {
        Ent &e = snap[i];
        CGPoint f, h;
        if (!w2s(e.feet, cam, rot, fov, sz, &f) || !w2s(e.head, cam, rot, fov, sz, &h)) continue;
        float bh = f.y - h.y;
        if (bh < 4.f) continue;
        float bw = bh * 0.42f;
        CGRect box = CGRectMake(h.x - bw * 0.5f, h.y, bw, bh);
        if (gEsp) {
            if (gBox) { [ac setStroke]; CGContextSetLineWidth(ctx, 1.4); CGContextStrokeRect(ctx, box); }
            if (gHpBar) {
                CGFloat fr = fmaxf(0.f, fminf(1.f, e.hp / e.hpmax));
                [[UIColor colorWithWhite:0 alpha:0.55] setFill];
                CGContextFillRect(ctx, CGRectMake(h.x - bw * 0.5f - 5, h.y, 3, bh));
                [[UIColor colorWithRed:0.25 green:0.95 blue:0.45 alpha:1] setFill];
                CGContextFillRect(ctx, CGRectMake(h.x - bw * 0.5f - 5, h.y + bh * (1 - fr), 3, bh * fr));
            }
            if (gLine) {
                [ac setStroke]; CGContextSetLineWidth(ctx, 1.0);
                CGContextMoveToPoint(ctx, sz.width * 0.5f, 0);
                CGContextAddLineToPoint(ctx, CGRectGetMidX(box), CGRectGetMaxY(box));
                CGContextStrokePath(ctx);
            }
            if (gDistTag) {
                NSString *s = [NSString stringWithFormat:@"%.0fm HP%.0f", e.dist, e.hp];
                [s drawAtPoint:CGPointMake(CGRectGetMidX(box) - 26, CGRectGetMaxY(box) + 3) withAttributes:txt];
            }
        }
        if (gAim) {
            float d = hypotf(CGRectGetMidX(box) - sz.width * 0.5f, CGRectGetMidY(box) - sz.height * 0.5f);
            if (d < best) { best = d; tgt = e.head; hasT = true; }
        }
    }
    if (gAim && hasT) aimAt(tgt);
}
@end

static UILabel *mkLab(NSString *t, CGFloat s, UIColor *c, UIFontWeight w) {
    UILabel *l = [UILabel new];
    l.text = t; l.textColor = c; l.font = [UIFont systemFontOfSize:s weight:w];
    return l;
}

static UIView *buildPanel(CGFloat W) {
    UIVisualEffectView *p = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark]];
    p.layer.cornerRadius = 18;
    p.layer.cornerCurve = kCACornerCurveContinuous;
    p.layer.borderWidth = 1;
    p.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.10].CGColor;
    p.clipsToBounds = YES;
    UIColor *ac = [UIColor colorWithRed:1.0 green:0.55 blue:0.08 alpha:1];

    UIView *head = [[UIView alloc] initWithFrame:CGRectMake(0, 0, W, 42)];
    UILabel *ttl = mkLab(@"● gorilla 4.7  ·  kéo", 13, ac, UIFontWeightBold);
    ttl.frame = CGRectMake(16, 11, W - 32, 20);
    [head addSubview:ttl];
    [p addSubview:head];
    Act *dr = [Act new];
    __weak UIView *pweak = p;
    dr.fn = ^(id s) {
        UIPanGestureRecognizer *g = (UIPanGestureRecognizer *)s;
        UIView *v = pweak; if (!v || !v.superview) return;
        CGPoint t = [g translationInView:v.superview];
        v.center = CGPointMake(v.center.x + t.x, v.center.y + t.y);
        [g setTranslation:CGPointZero inView:v.superview];
    };
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:dr action:@selector(fire:)];
    [head addGestureRecognizer:pan];
    objc_setAssociatedObject(head, &kDragKey, dr, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    CGFloat y = 46;
    static const char *tNames[] = { "ESP", "Box", "Line", "Thanh máu", "Khoảng cách", "Aimbot" };
    bool *tFlags[] = { &gEsp, &gBox, &gLine, &gHpBar, &gDistTag, &gAim };
    for (int i = 0; i < 6; i++) {
        UILabel *l = mkLab([NSString stringWithUTF8String:tNames[i]], 13, UIColor.whiteColor, UIFontWeightSemibold);
        l.frame = CGRectMake(16, y, W - 90, 30);
        [p addSubview:l];
        UISwitch *sw = [[UISwitch alloc] initWithFrame:CGRectMake(W - 16 - 51, y - 3, 51, 31)];
        sw.onTintColor = ac; sw.on = *tFlags[i];
        bool *f = tFlags[i];
        Act *a = [Act new];
        a.fn = ^(id s) { *f = ((UISwitch *)s).isOn; };
        [sw addTarget:a action:@selector(fire:) forControlEvents:UIControlEventValueChanged];
        objc_setAssociatedObject(sw, &kActKey, a, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [p addSubview:sw];
        y += 38;
    }
    struct Sl { const char *name; float mn, mx; float *dst; const char *unit; };
    Sl sls[] = { { "Khoảng cách tối đa", 50, 500, &gMaxDist, "m" },
                 { "Bán kính aim", 20, 250, &gAimFov, "px" } };
    for (int i = 0; i < 2; i++) {
        Sl &d = sls[i];
        UILabel *l = mkLab([NSString stringWithUTF8String:d.name], 12, [UIColor colorWithWhite:1 alpha:0.8], UIFontWeightMedium);
        l.frame = CGRectMake(16, y, 170, 16); [p addSubview:l];
        UILabel *v = mkLab(@"", 12, ac, UIFontWeightBold);
        v.frame = CGRectMake(W - 92, y, 76, 16); v.textAlignment = NSTextAlignmentRight;
        v.text = [NSString stringWithFormat:@"%.0f%s", *d.dst, d.unit];
        [p addSubview:v];
        UISlider *s = [[UISlider alloc] initWithFrame:CGRectMake(16, y + 18, W - 32, 28)];
        s.minimumValue = d.mn; s.maximumValue = d.mx; s.value = *d.dst;
        s.minimumTrackTintColor = ac;
        s.maximumTrackTintColor = [UIColor colorWithWhite:1 alpha:0.15];
        float *dst = d.dst; const char *u = d.unit;
        Act *a = [Act new];
        a.fn = ^(id o) {
            float x = ((UISlider *)o).value; *dst = x;
            v.text = [NSString stringWithFormat:@"%.0f%s", x, u];
        };
        [s addTarget:a action:@selector(fire:) forControlEvents:UIControlEventValueChanged];
        objc_setAssociatedObject(s, &kActKey, a, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [p addSubview:s];
        y += 56;
    }
    p.frame = CGRectMake(0, 0, W, y + 8);
    return p;
}

static __weak EspView *gEspView;

@interface Driver : NSObject
@end
@implementation Driver
- (void)tick:(CADisplayLink *)l { [gEspView setNeedsDisplay]; }
@end

@interface Boot : NSObject
@end
@implementation Boot
+ (void)go {
    UIWindowScene *sc = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes)
        if ([s isKindOfClass:UIWindowScene.class]) { sc = (UIWindowScene *)s; break; }
    if (!sc) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self go]; });
        return;
    }
    UIWindow *w = [[UIWindow alloc] initWithWindowScene:sc];
    w.frame = sc.coordinateSpace.bounds;
    w.windowLevel = UIWindowLevelAlert + 20;
    w.backgroundColor = UIColor.clearColor;
    HoleView *root = [[HoleView alloc] initWithFrame:w.bounds];
    root.backgroundColor = UIColor.clearColor;
    EspView *esp = [[EspView alloc] initWithFrame:root.bounds];
    esp.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [root addSubview:esp];
    gEspView = esp;

    UIColor *ac = [UIColor colorWithRed:1.0 green:0.55 blue:0.08 alpha:1];
    const CGFloat PW = 252;
    UIView *panel = buildPanel(PW);
    panel.center = CGPointMake(w.bounds.size.width - PW * 0.5f - 14, 210);
    panel.hidden = YES;
    [root addSubview:panel];

    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    btn.frame = CGRectMake(14, 120, 46, 46);
    btn.layer.cornerRadius = 23;
    btn.backgroundColor = ac;
    btn.layer.shadowColor = UIColor.blackColor.CGColor;
    btn.layer.shadowOpacity = 0.35f;
    btn.layer.shadowRadius = 8;
    btn.layer.shadowOffset = CGSizeMake(0, 3);
    btn.titleLabel.font = [UIFont systemFontOfSize:19 weight:UIFontWeightHeavy];
    [btn setTitle:@"G" forState:UIControlStateNormal];
    [btn setTitleColor:UIColor.blackColor forState:UIControlStateNormal];
    __weak UIView *pweak2 = panel;
    Act *ba = [Act new];
    ba.fn = ^(id s) { UIView *v = pweak2; if (v) v.hidden = !v.hidden; };
    [btn addTarget:ba action:@selector(fire:) forControlEvents:UIControlEventTouchUpInside];
    objc_setAssociatedObject(btn, &kActKey, ba, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [root addSubview:btn];

    root.holes = @[btn, panel];

    UIViewController *vc = [UIViewController new];
    vc.view = root;
    w.rootViewController = vc;
    w.hidden = NO;

    static UIWindow *kw; static Driver *kd; static CADisplayLink *kl;
    kw = w; kd = [Driver new];
    kl = [CADisplayLink displayLinkWithTarget:kd selector:@selector(tick:)];
    kl.preferredFramesPerSecond = 60;
    [kl addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}
@end

__attribute__((constructor))
static void gInit(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ [Boot go]; });
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                 dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 0),
                              50ull * NSEC_PER_MSEC, 20ull * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(t, ^{ scanTick(); });
    dispatch_resume(t);
    static dispatch_source_t keep; keep = t;
}
