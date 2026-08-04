//
// MAXReframeFilter.h — FxPlug filter shell for Final Cut Pro / Motion.
// Requires Apple FxPlug SDK (ships with Xcode).
//

#import <Foundation/Foundation.h>

#if __has_include(<FxPlug/FxPlugSDK.h>)
#import <FxPlug/FxPlugSDK.h>

@interface MAXReframeFilter : NSObject <FxFilter, FxOnScreenControl>
@end

#else
// Stub so the repo remains readable without the SDK installed.
@interface MAXReframeFilter : NSObject
@end
#endif
