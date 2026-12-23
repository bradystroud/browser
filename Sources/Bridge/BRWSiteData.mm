#import "BRWSiteData.h"

#import <AppKit/AppKit.h>

#include <map>
#include <string>
#include <vector>

#include "include/cef_browser.h"
#include "include/cef_cookie.h"
#include "include/cef_devtools_message_observer.h"
#include "include/cef_parser.h"
#include "include/cef_registration.h"
#include "include/wrapper/cef_helpers.h"

#import "BRWClientHandler.h"
#import "BRWEngineInternal.h"
#import "BRWStringUtil.h"

@implementation BRWSiteCookie {
  NSString *_domain;
  NSString *_path;
  NSString *_name;
  NSDate *_expires;
  BOOL _httpOnly;
  BOOL _secure;
  NSString *_sameSite;
}

- (instancetype)initWithDomain:(NSString *)domain
                          path:(NSString *)path
                          name:(NSString *)name
                       expires:(NSDate *)expires
                      httpOnly:(BOOL)httpOnly
                        secure:(BOOL)secure
                      sameSite:(NSString *)sameSite {
  self = [super init];
  if (self) {
    _domain = [domain copy];
    _path = [path copy];
    _name = [name copy];
    _expires = expires;
    _httpOnly = httpOnly;
    _secure = secure;
    _sameSite = [sameSite copy];
  }
  return self;
}

- (NSString *)domain { return _domain; }
- (NSString *)path { return _path; }
- (NSString *)name { return _name; }
- (NSDate *)expires { return _expires; }
- (BOOL)httpOnly { return _httpOnly; }
- (BOOL)secure { return _secure; }
- (NSString *)sameSite { return _sameSite; }

@end

namespace {

// Chromium answers a cookie or DevTools request on the UI thread, and the app
// completes all of them on the main thread, which is the same thread here.
// A command that never answers still has to end, so each operation has this
// long before it reports failure.
constexpr int64_t kOperationTimeoutSeconds = 10;

BRWSiteCookie *MakeCookie(const CefCookie &cookie) {
  NSDate *expires = nil;
  if (cookie.has_expires) {
    cef_time_t time = {};
    if (cef_time_from_basetime(cookie.expires, &time)) {
      expires = [NSDate dateWithTimeIntervalSince1970:CefTime(time).GetDoubleT()];
    }
  }
  NSString *sameSite = nil;
  switch (cookie.same_site) {
    case CEF_COOKIE_SAME_SITE_LAX_MODE: sameSite = @"lax"; break;
    case CEF_COOKIE_SAME_SITE_STRICT_MODE: sameSite = @"strict"; break;
    case CEF_COOKIE_SAME_SITE_NO_RESTRICTION: sameSite = @"none"; break;
    default: break;
  }
  // The value is never read: it must not be able to leave this file.
  return [[BRWSiteCookie alloc] initWithDomain:ToNSString(CefString(&cookie.domain)) ?: @""
                                          path:ToNSString(CefString(&cookie.path)) ?: @""
                                          name:ToNSString(CefString(&cookie.name)) ?: @""
                                       expires:expires
                                      httpOnly:cookie.httponly ? YES : NO
                                        secure:cookie.secure ? YES : NO
                                      sameSite:sameSite];
}

// Collects every cookie (or, with a predicate, deletes and collects the ones
// it accepts). The destructor is the end of the visit: Chromium releases the
// visitor after the last cookie, and also when there were none, which Visit
// alone never reports.
class CookieVisitor : public CefCookieVisitor {
 public:
  using Predicate = BOOL (^)(NSString *domain, NSString *name);
  using Done = void (^)(NSArray<BRWSiteCookie *> *cookies, BOOL ok);

  CookieVisitor(Predicate predicate, Done done)
      : predicate_([predicate copy]), done_([done copy]), cookies_([NSMutableArray array]) {}

  void MarkFailed() { ok_ = false; }

  bool Visit(const CefCookie &cookie, int count, int total, bool &deleteCookie) override {
    BRWSiteCookie *item = MakeCookie(cookie);
    if (predicate_) {
      if (!predicate_(item.domain, item.name)) {
        return true;
      }
      deleteCookie = true;
    }
    [cookies_ addObject:item];
    return true;
  }

  ~CookieVisitor() override {
    Done done = done_;
    NSArray<BRWSiteCookie *> *cookies = cookies_;
    BOOL ok = ok_ ? YES : NO;
    dispatch_async(dispatch_get_main_queue(), ^{
      done(cookies, ok);
    });
  }

 private:
  Predicate predicate_;
  Done done_;
  NSMutableArray<BRWSiteCookie *> *cookies_;
  bool ok_ = true;

  IMPLEMENT_REFCOUNTING(CookieVisitor);
};

class FlushCallback : public CefCompletionCallback {
 public:
  explicit FlushCallback(void (^done)(void)) : done_([done copy]) {}
  void OnComplete() override { done_(); }

 private:
  void (^done_)(void);
  IMPLEMENT_REFCOUNTING(FlushCallback);
};

CefRefPtr<CefCookieManager> CookieManagerForProfile(NSString *profileId) {
  if (profileId.length == 0) {
    return nullptr;
  }
  CefRefPtr<CefRequestContext> context = BRWGetOrCreateProfileContext(ToStdString(profileId));
  return context ? context->GetCookieManager(nullptr) : nullptr;
}

// Whether Chromium reads `origin` (`http(s)://host`) as exactly that host.
// An origin it parses differently could be treated as opaque, and an opaque
// origin is matched as "everything" by some storage clearers, so anything
// that does not round-trip is never sent.
bool OriginReadsAsExpected(NSString *origin) {
  NSRange separator = [origin rangeOfString:@"://"];
  if (separator.location == NSNotFound) {
    return false;
  }
  NSString *scheme = [origin substringToIndex:separator.location];
  NSString *authority = [origin substringFromIndex:NSMaxRange(separator)];
  if (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"]) {
    return false;
  }
  CefURLParts parts;
  if (!CefParseURL(ToStdString(origin), parts)) {
    return false;
  }
  auto strip = [](std::string host) {
    if (host.size() >= 2 && host.front() == '[' && host.back() == ']') {
      return host.substr(1, host.size() - 2);
    }
    return host;
  };
  const std::string expected = ToLowerASCII(strip(ToStdString(authority)));
  const std::string host = ToLowerASCII(strip(CefString(&parts.host).ToString()));
  const std::string path = CefString(&parts.path).ToString();
  return ToLowerASCII(CefString(&parts.scheme).ToString()) == ToStdString(scheme) && !expected.empty() &&
         host == expected && CefString(&parts.port).empty() && CefString(&parts.username).empty() &&
         CefString(&parts.query).empty() && (path.empty() || path == "/");
}

// Sends one DevTools `Storage.clearDataForOrigin` per origin through a live
// browser's own session and reports each answer. The registration lives as
// long as this object, and the timer in Start() keeps the object alive until
// every origin has answered or the operation times out.
class StorageClearer : public CefDevToolsMessageObserver {
 public:
  using Done = void (^)(NSArray<NSString *> *cleared, NSDictionary<NSString *, NSString *> *failed);

  StorageClearer(CefRefPtr<CefBrowser> browser, NSArray<NSString *> *origins, Done done)
      : browser_(browser),
        origins_(origins),
        done_([done copy]),
        cleared_([NSMutableArray array]),
        failed_([NSMutableDictionary dictionary]) {}

  void Start() {
    registration_ = browser_->GetHost()->AddDevToolsMessageObserver(this);
    starting_ = true;
    for (NSString *origin in origins_) {
      if (detached_) {
        break;
      }
      if (!OriginReadsAsExpected(origin)) {
        failed_[origin] = @"Chromium reads this host differently, so it was not cleared";
        continue;
      }
      CefRefPtr<CefDictionaryValue> params = CefDictionaryValue::Create();
      params->SetString("origin", ToStdString(origin));
      // Only types Chromium clears for the one origin: shared storage and
      // interest groups are purged profile-wide whatever the origin, and the
      // shader cache is the whole partition's.
      params->SetString("storageTypes",
                        "file_systems,indexeddb,local_storage,service_workers,cache_storage,"
                        "storage_buckets");
      // Id 0 lets CEF number the command; the id it returns is the one the
      // result carries. The result can arrive before this call returns, so
      // answers for ids not yet claimed wait in early_ until the call does.
      const int id = browser_->GetHost()->ExecuteDevToolsMethod(0, "Storage.clearDataForOrigin", params);
      if (id == 0) {
        failed_[origin] = @"Chromium refused the request";
        continue;
      }
      auto early = early_.find(id);
      if (early != early_.end()) {
        Record(origin, early->second);
        early_.erase(early);
      } else {
        pending_[id] = origin;
      }
    }
    starting_ = false;
    early_.clear();
    // Nothing needs the browser after the last command is sent, and the
    // timer below must not keep a closed tab's browser alive.
    browser_ = nullptr;
    if (detached_) {
      // Every origin that has no answer, sent or not, loses it with the tab.
      for (NSString *origin in origins_) {
        if (![cleared_ containsObject:origin] && !failed_[origin]) {
          failed_[origin] = @"the tab closed before Chromium answered";
        }
      }
      pending_.clear();
    }
    if (pending_.empty()) {
      Finish();
      return;
    }
    CefRefPtr<StorageClearer> self = this;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kOperationTimeoutSeconds * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{
      self->FailPending(@"Chromium did not answer in time");
    });
  }

  void OnDevToolsMethodResult(CefRefPtr<CefBrowser> browser,
                              int message_id,
                              bool success,
                              const void *result,
                              size_t result_size) override {
    auto it = pending_.find(message_id);
    if (it != pending_.end()) {
      NSString *origin = it->second;
      pending_.erase(it);
      Record(origin, success);
      // Start() finishes after its loop; a reply to an earlier command can
      // empty pending_ while later ones are still to be sent.
      if (pending_.empty() && !starting_) {
        Finish();
      }
    } else if (starting_) {
      // Possibly one of ours, answered inline; an id that is never claimed
      // belongs to another observer and is dropped with early_.
      early_[message_id] = success;
    }
  }

  void OnDevToolsAgentDetached(CefRefPtr<CefBrowser> browser) override {
    if (starting_) {
      // Detached inline while commands are still being sent: Start() fails
      // everything unanswered once its loop ends.
      detached_ = true;
      return;
    }
    FailPending(@"the tab closed before Chromium answered");
  }

 private:
  void Record(NSString *origin, bool success) {
    if (success) {
      [cleared_ addObject:origin];
    } else {
      failed_[origin] = @"Chromium could not clear it";
    }
  }

  void FailPending(NSString *reason) {
    for (const auto &entry : pending_) {
      failed_[entry.second] = reason;
    }
    pending_.clear();
    Finish();
  }

  void Finish() {
    if (finished_) {
      return;
    }
    finished_ = true;
    // Dropped on the next turn, not inside the observer callback that may be
    // running right now.
    CefRefPtr<CefRegistration> registration = registration_;
    registration_ = nullptr;
    Done done = done_;
    NSArray<NSString *> *cleared = cleared_;
    NSDictionary<NSString *, NSString *> *failed = failed_;
    dispatch_async(dispatch_get_main_queue(), ^{
      (void)registration;
      done(cleared, failed);
    });
  }

  CefRefPtr<CefBrowser> browser_;
  NSArray<NSString *> *origins_;
  Done done_;
  NSMutableArray<NSString *> *cleared_;
  NSMutableDictionary<NSString *, NSString *> *failed_;
  std::map<int, NSString *> pending_;
  std::map<int, bool> early_;
  bool starting_ = false;
  bool detached_ = false;
  CefRefPtr<CefRegistration> registration_;
  bool finished_ = false;

  IMPLEMENT_REFCOUNTING(StorageClearer);
};

}  // namespace

@implementation BRWSiteData

+ (void)listCookiesForProfileId:(NSString *)profileId
                     completion:(void (^)(NSArray<BRWSiteCookie *> *, BOOL))completion {
  CefRefPtr<CefCookieManager> manager = CookieManagerForProfile(profileId);
  if (!manager) {
    dispatch_async(dispatch_get_main_queue(), ^{
      completion(@[], NO);
    });
    return;
  }
  CefRefPtr<CookieVisitor> visitor = new CookieVisitor(nil, completion);
  if (!manager->VisitAllCookies(visitor)) {
    visitor->MarkFailed();
  }
}

+ (void)deleteCookiesForProfileId:(NSString *)profileId
                         matching:(BOOL (^)(NSString *, NSString *))predicate
                       completion:(void (^)(NSArray<BRWSiteCookie *> *, BOOL, BOOL))completion {
  CefRefPtr<CefCookieManager> manager = CookieManagerForProfile(profileId);
  if (!manager) {
    dispatch_async(dispatch_get_main_queue(), ^{
      completion(@[], NO, YES);
    });
    return;
  }
  // The visitor deletes the cookie it is looking at, so the cookie that is
  // reported is the one that went, however its domain, path and secure flag
  // would have had to be spelled as a URL.
  CefRefPtr<CookieVisitor> visitor = new CookieVisitor(predicate, ^(NSArray<BRWSiteCookie *> *deleted, BOOL ok) {
    if (!ok || deleted.count == 0) {
      completion(deleted, ok, YES);
      return;
    }
    // Chromium writes deletions lazily; a quit right after would bring the
    // cookies back.
    __block BOOL finished = NO;
    void (^finish)(BOOL) = ^(BOOL saved) {
      if (finished) {
        return;
      }
      finished = YES;
      completion(deleted, YES, saved);
    };
    if (!manager->FlushStore(new FlushCallback(^{ finish(YES); }))) {
      finish(NO);
      return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kOperationTimeoutSeconds * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{ finish(NO); });
  });
  if (!manager->VisitAllCookies(visitor)) {
    visitor->MarkFailed();
  }
}

+ (void)clearStorageForProfileId:(NSString *)profileId
                         origins:(NSArray<NSString *> *)origins
                      completion:(void (^)(BRWSiteStorageOutcome, NSArray<NSString *> *,
                                           NSDictionary<NSString *, NSString *> *))completion {
  CefRefPtr<CefBrowser> browser = BRWClientHandler::LiveBrowserForProfile(ToStdString(profileId));
  if (!browser) {
    dispatch_async(dispatch_get_main_queue(), ^{
      completion(BRWSiteStorageOutcomeNoBrowser, @[], @{});
    });
    return;
  }
  CefRefPtr<StorageClearer> clearer =
      new StorageClearer(browser, origins, ^(NSArray<NSString *> *cleared, NSDictionary<NSString *, NSString *> *failed) {
        completion(BRWSiteStorageOutcomeAttempted, cleared, failed);
      });
  clearer->Start();
}

@end
