//
// MAXReframeFilter.mm — FxPlug implementation scaffold.
// Links ReframeCore for Metal reframe. Build with Xcode + FxPlug SDK.
//

#import "MAXReframeFilter.h"

#if __has_include(<FxPlug/FxPlugSDK.h>)

#import <Metal/Metal.h>
@import ReframeCore;

static NSString *const kParamPan = @"pan";
static NSString *const kParamTilt = @"tilt";
static NSString *const kParamRoll = @"roll";
static NSString *const kParamFOV = @"fov";
static NSString *const kParamProjection = @"projection";
static NSString *const kParamHorizonLock = @"horizonLock";

@implementation MAXReframeFilter {
    id<MTLDevice> _device;
    ReframeEngine *_engine;
}

- (instancetype)initWithAPIManager:(id<PROAPIAccessing>)apiManager {
    self = [super init];
    if (self) {
        _device = MTLCreateSystemDefaultDevice();
        NSError *err = nil;
        _engine = [[ReframeEngine alloc] initWithDevice:_device error:&err];
        (void)err;
    }
    return self;
}

- (BOOL)addParametersWithError:(NSError * _Nullable *)error {
    // Host will call parameter creation APIs from FxPlug; placeholder ranges:
    // pan -180..180, tilt -90..90, roll -180..180, fov 20..160,
    // projection menu, horizonLock bool.
    return YES;
}

- (BOOL)renderOutput:(id<FxImageTile>)output
            withInfo:(FxRenderInfo)renderInfo
               error:(NSError * _Nullable *)error {
    // 1. Get input equirect tile as Metal texture
    // 2. Read keyframable params at renderInfo.frame
    // 3. Call [_engine reframeWithEquirect:...]
    // 4. Copy result into output tile
    // Full wiring requires FxPlug Metal image tile APIs available in the SDK.
    return YES;
}

#pragma mark - FxOnScreenControl

- (BOOL)mouseDown:(NSPoint)loc withModifiers:(NSUInteger)mods error:(NSError **)error {
    return YES;
}

- (BOOL)mouseDragged:(NSPoint)loc withModifiers:(NSUInteger)mods error:(NSError **)error {
    // Map drag delta → pan/tilt scaled by current FOV (see plan §3.3).
    return YES;
}

- (BOOL)mouseUp:(NSPoint)loc withModifiers:(NSUInteger)mods error:(NSError **)error {
    return YES;
}

@end

#else

@implementation MAXReframeFilter
@end

#endif
