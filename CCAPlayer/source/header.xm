#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <substrate.h>
#include "../source/layout-geometry.h"
#include "../source/state-lease.h"
#include "../source/shell-resolver.h"
#include "../source/outer-contract.h"
static NSArray *CCASourceGraph(id source);
static BOOL CCAExpansionIsMedia(id source);
static UIViewController *CCACompactMediaControllerForSource(id source);

typedef struct CCUILayoutSize { NSUInteger width; NSUInteger height; } CCUILayoutSize;
typedef struct CCUILayoutPoint { NSUInteger x; NSUInteger y; } CCUILayoutPoint;
typedef struct CCUILayoutRect { CCUILayoutPoint origin; CCUILayoutSize size; } CCUILayoutRect;
static NSString * const kCCAPrefsDomain = @"com.local.ccaplayer.reextract";
static NSString * const kCCAMediaID = @"com.apple.mediaremote.controlcenter.nowplaying";
static const void *kCCANowPlayingLayoutModeKey = &kCCANowPlayingLayoutModeKey;
static const void *kCCAMediaRouteGlyphShrinkKey = &kCCAMediaRouteGlyphShrinkKey;
// Strong transition-bound identity; layout hooks never carry source ownership.
@interface CCAShellSourceToken : NSObject
@property(nonatomic,strong) id source;
@property(nonatomic,strong) id module;
@property(nonatomic,weak) UIViewController *owner;
@property(nonatomic) NSUInteger generation;
@property(nonatomic,copy) NSString *moduleIdentifier;
@end
@implementation CCAShellSourceToken
@end
static CCAShellSourceToken *gCCAShellSourceToken;
static BOOL CCAShellTokenIsActive(CCAShellSourceToken *token);
static BOOL gCCAEnabled = YES;
static BOOL gCCAExpandedModuleOpen = NO;
static NSString *gCCAExpandedModuleIdentifier = nil;
static NSArray<NSNumber *> *gCCASize = nil;
static id CCAPlayerPreference(NSString *key) { CFPreferencesAppSynchronize((__bridge CFStringRef)kCCAPrefsDomain); return CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key, (__bridge CFStringRef)kCCAPrefsDomain)); }
static BOOL CCAReadEnabled(void) { id v=CCAPlayerPreference(@"Enabled"); return [v isKindOfClass:[NSNumber class]] ? [v boolValue] : YES; }
static void CCALoadPrefs(void) { gCCAEnabled=CCAReadEnabled(); NSString *s=CCAPlayerPreference(@"Size"); if (![s isKindOfClass:[NSString class]]) s=@"2x2"; NSDictionary *m=@{@"2x2":@[@2,@2],@"3x2":@[@3,@2],@"2x3":@[@2,@3],@"4x1":@[@4,@1],@"4x2":@[@4,@2],@"4x4":@[@4,@4]}; gCCASize=m[s] ?: m[@"2x2"]; }
static BOOL CCAIsMediaContext(id context) { return [context respondsToSelector:@selector(moduleIdentifier)] && [((id(*)(id,SEL))objc_msgSend)(context,@selector(moduleIdentifier)) isEqual:kCCAMediaID]; }
static NSArray<NSNumber *> *CCAResizedPreviewSizeForDescendant(UIView *view) { return gCCASize; }
static NSString *CCAModuleIdentifierFromContext(id context) { return [context respondsToSelector:@selector(moduleIdentifier)] ? ((id(*)(id,SEL))objc_msgSend)(context,@selector(moduleIdentifier)) : nil; }
static BOOL CCAIsMediaTile(UIView *view) { if (!gCCAEnabled) return NO; UIView *c=nil; for (UIView *v=view;v;v=v.superview) if ([NSStringFromClass(v.class) isEqual:@"CCUIContentModuleContentContainerView"]) { c=v; break; } if (!c) return NO; if (gCCAExpandedModuleOpen) { BOOL mediaExpanding=[gCCAExpandedModuleIdentifier isEqualToString:kCCAMediaID]; if (!mediaExpanding && !gCCAExpandedModuleIdentifier.length) { @try { mediaExpanding=[[c valueForKey:@"_expanded"] boolValue]; } @catch (__unused NSException *e) {} } if (mediaExpanding) return NO; } return YES; }
