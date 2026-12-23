// Cookie and site-storage operations on a CEF profile's request context.
// This header must never import a CEF header or reference a CEF type -- it is
// part of the Swift bridging header, like BRWEngine.h and BRWBrowser.h.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// One cookie as the bridge reports it. There is deliberately no value
/// property: a cookie's value never leaves the engine layer.
@interface BRWSiteCookie : NSObject
@property (nonatomic, readonly, copy) NSString *domain;
@property (nonatomic, readonly, copy) NSString *path;
@property (nonatomic, readonly, copy) NSString *name;
/// Nil for a session cookie.
@property (nonatomic, readonly, nullable) NSDate *expires;
@property (nonatomic, readonly) BOOL httpOnly;
@property (nonatomic, readonly) BOOL secure;
/// "lax", "strict" or "none"; nil when the cookie names no policy.
@property (nonatomic, readonly, copy, nullable) NSString *sameSite;
- (instancetype)init NS_UNAVAILABLE;
@end

/// What `+clearStorage...` did for a profile.
typedef NS_ENUM(NSInteger, BRWSiteStorageOutcome) {
    /// No tab of the profile is open, so there was no DevTools session to
    /// send the commands through; nothing was attempted.
    BRWSiteStorageOutcomeNoBrowser,
    /// Every origin was attempted; see `cleared` and `failed`.
    BRWSiteStorageOutcomeAttempted,
};

/// Request-context operations for one profile. Every method runs on, and
/// completes on, the main thread. Private (ephemeral) contexts are never
/// reachable: only a profile id the engine keeps a context for.
@interface BRWSiteData : NSObject

/// Every cookie in the profile's context. `ok` is NO when Chromium refused
/// to enumerate them, in which case `cookies` is empty.
+ (void)listCookiesForProfileId:(NSString *)profileId
                     completion:(void (^)(NSArray<BRWSiteCookie *> *cookies, BOOL ok))completion
    NS_SWIFT_NAME(listCookies(profileId:completion:));

/// Deletes each cookie whose domain and name `predicate` accepts, flushes the store,
/// and reports the cookies it deleted. `saved` is YES only when Chromium
/// confirmed the flush: a deletion it has not written yet can come back
/// after a crash or a quit that skips engine shutdown.
+ (void)deleteCookiesForProfileId:(NSString *)profileId
                         matching:(BOOL (^)(NSString *domain, NSString *name))predicate
                       completion:(void (^)(NSArray<BRWSiteCookie *> *deleted, BOOL ok, BOOL saved))completion
    NS_SWIFT_NAME(deleteCookies(profileId:matching:completion:));

/// Clears file systems, IndexedDB, local storage, service workers, cache
/// storage and storage buckets for each origin (`http(s)://host`), through a
/// live tab of the profile. It does not touch cookies, the HTTP cache,
/// session storage, shared storage, interest groups or the shader cache:
/// Chromium cannot clear the last three for one origin. An origin Chromium
/// parses to a different host is never sent. `failed` maps an origin to a
/// user-facing reason.
+ (void)clearStorageForProfileId:(NSString *)profileId
                         origins:(NSArray<NSString *> *)origins
                      completion:(void (^)(BRWSiteStorageOutcome outcome,
                                           NSArray<NSString *> *cleared,
                                           NSDictionary<NSString *, NSString *> *failed))completion
    NS_SWIFT_NAME(clearStorage(profileId:origins:completion:));

@end

NS_ASSUME_NONNULL_END
