#import <Foundation/Foundation.h>

/// Runs `block`; returns the reason when it raised an Objective-C exception, else nil. Swift cannot catch these: uncaught, they end the process.
FOUNDATION_EXPORT NSString *_Nullable WSTTCatchException(void (NS_NOESCAPE ^_Nonnull block)(void));
