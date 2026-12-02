// Downlevel: rewrites web content inside com.apple.WebKit.Networking so newer sites work on
// older WebKit. Hooks WebKit's NSURLSession delegate (WKNetworkSessionDelegate):
//  - text/html: injects shim.js as the first script (after <head>), patches CSP to allow it by
//    hash, strips integrity="" attributes.
//  - text/css: buffers the file and runs the shim's CSS fixer over it in a JSContext.
// Logs: idevicesyslog -m '[Downlevel]'  (or a log archive / Console.app)

#import <Foundation/Foundation.h>
#import <JavaScriptCore/JavaScriptCore.h>
#import <CommonCrypto/CommonDigest.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <os/log.h>
#include <stdlib.h>
#include "dlhtml.h"
#include "shim.inc"  // generated from shim.js: shim_js[], shim_js_len

static os_log_t DLLog;
#define DL(fmt, ...) os_log(DLLog, "[Downlevel] " fmt, ##__VA_ARGS__)

typedef NS_ENUM(NSInteger, DLMode) { DLModePass = 0, DLModeHTML, DLModeCSS };

@interface DLTask : NSObject
@property (nonatomic) DLMode mode;
@property (nonatomic) BOOL injected;
@property (nonatomic, strong) NSMutableData *buf;
@property (nonatomic) unsigned long long bytesIn, bytesOut, chunks;
@property (nonatomic) size_t stripped;
@end
@implementation DLTask
@end

static const void *kTaskKey = &kTaskKey;
static NSData *DLScriptTag;     // <script>shim</script>
static NSString *DLShimSource;
static NSString *DLCSPSource;   // 'sha256-...'

static DLTask *DLTaskFor(NSURLSessionTask *task, BOOL create) {
	DLTask *t = objc_getAssociatedObject(task, kTaskKey);
	if (!t && create) {
		t = [DLTask new];
		objc_setAssociatedObject(task, kTaskKey, t, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	}
	return t;
}

// WebKit sets this private NSURLSessionConfiguration property to the client app's bundle ID.
static NSString *DLClient(NSURLSession *session) {
	NSURLSessionConfiguration *c = session.configuration;
	SEL sel = NSSelectorFromString(@"_sourceApplicationBundleIdentifier");
	if (c && [c respondsToSelector:sel]) {
		id v = ((id (*)(id, SEL))objc_msgSend)(c, sel);
		if ([v isKindOfClass:NSString.class]) return v;
	}
	return @"?";
}

#pragma mark CSS via JSContext

static dispatch_queue_t DLJSQueue;
static JSContext *DLJS;
static JSValue *DLFixFn;

static NSString *DLFixCSS(NSString *css) {
	__block NSString *out = nil;
	dispatch_sync(DLJSQueue, ^{
		if (!DLJS) {
			setenv("JSC_useJIT", "false", 0);  // no JIT entitlement in this process
			DLJS = [JSContext new];
			DLJS.exceptionHandler = ^(JSContext *ctx, JSValue *e) {
				DL("JS exception: %{public}@", e.toString);
			};
			[DLJS evaluateScript:DLShimSource];
			DLFixFn = DLJS[@"__downlevelFixCSS"];
		}
		JSValue *r = [DLFixFn callWithArguments:@[ css ]];
		if (r.isString) out = r.toString;
	});
	return out ?: css;
}

static NSData *DLTransformCSS(NSData *data, NSURL *url) {
	NSString *s = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
	if (!s) return data;
	NSString *l = s.lowercaseString;
	if (![l containsString:@"light-dark("] && ![l containsString:@"subgrid"] && ![l containsString:@"color-scheme"]) return data;
	NSString *f = DLFixCSS(s);
	if ([f isEqualToString:s]) return data;
	DL("css fixed %{public}@ (%lu -> %lu bytes)", url.absoluteString, (unsigned long)data.length, (unsigned long)f.length);
	return [f dataUsingEncoding:NSUTF8StringEncoding];
}

#pragma mark HTML

static NSData *DLProcessHTML(DLTask *t, NSData *data, BOOL final) {
	if (!t.buf) t.buf = [NSMutableData data];
	if (data) [t.buf appendData:data];
	if (!t.injected) {
		size_t ip = dl_insertion_point(t.buf.bytes, t.buf.length, final);
		if (ip == DL_NEED_MORE) return nil;
		if (t.buf.length || !final) [t.buf replaceBytesInRange:NSMakeRange(ip, 0) withBytes:DLScriptTag.bytes length:DLScriptTag.length];
		t.injected = YES;
	}
	size_t cut = dl_safe_cut(t.buf.bytes, t.buf.length, final);
	if (!cut) return nil;
	NSMutableData *out = [NSMutableData dataWithLength:cut];
	size_t s = 0;
	size_t w = dl_strip_integrity(t.buf.bytes, cut, out.mutableBytes, &s);
	t.stripped += s;
	out.length = w;
	[t.buf replaceBytesInRange:NSMakeRange(0, cut) withBytes:NULL length:0];
	return out;
}

// Add the shim's hash to whichever directive governs script elements, unless the policy
// already allows plain inline scripts (adding a hash would switch that off).
static NSString *DLPatchCSP(NSString *csp, BOOL *changed) {
	NSMutableArray *policies = [NSMutableArray array];
	for (NSString *policy in [csp componentsSeparatedByString:@","]) {
		NSMutableArray<NSString *> *dirs = [[policy componentsSeparatedByString:@";"] mutableCopy];
		NSInteger target = -1, rank = 0;
		for (NSUInteger i = 0; i < dirs.count; i++) {
			NSString *d = [dirs[i] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].lowercaseString;
			NSString *name = [d componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet].firstObject;
			NSInteger r = [name isEqualToString:@"script-src-elem"] ? 3 : [name isEqualToString:@"script-src"] ? 2 : [name isEqualToString:@"default-src"] ? 1 : 0;
			if (r > rank) { rank = r; target = i; }
		}
		if (target >= 0) {
			NSString *d = dirs[target], *l = d.lowercaseString;
			BOOL inlineOK = [l containsString:@"'unsafe-inline'"] && ![l containsString:@"'nonce-"] &&
				![l containsString:@"'sha"] && ![l containsString:@"'strict-dynamic'"];
			if (!inlineOK) {
				d = [d stringByReplacingOccurrencesOfString:@"'none'" withString:@"" options:NSCaseInsensitiveSearch range:NSMakeRange(0, d.length)];
				dirs[target] = [d stringByAppendingFormat:@" %@", DLCSPSource];
				*changed = YES;
			}
		}
		[policies addObject:[dirs componentsJoinedByString:@";"]];
	}
	return [policies componentsJoinedByString:@","];
}

static NSURLResponse *DLPatchResponse(NSHTTPURLResponse *r, BOOL *patched) {
	NSMutableDictionary *h = [r.allHeaderFields mutableCopy];
	BOOL changed = NO;
	for (NSString *k in r.allHeaderFields) {
		if ([k caseInsensitiveCompare:@"Content-Security-Policy"] == NSOrderedSame)
			h[k] = DLPatchCSP(h[k], &changed);
	}
	if (!changed) return r;
	for (NSString *k in r.allHeaderFields)
		if ([k caseInsensitiveCompare:@"Content-Length"] == NSOrderedSame) [h removeObjectForKey:k];
	NSHTTPURLResponse *n = [[NSHTTPURLResponse alloc] initWithURL:r.URL statusCode:r.statusCode HTTPVersion:@"HTTP/1.1" headerFields:h];
	*patched = n != nil;
	return n ?: r;
}

#pragma mark hooks

@interface WKNetworkSessionDelegate : NSObject <NSURLSessionDataDelegate>
@end

%hook WKNetworkSessionDelegate

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
	DLTask *t = DLTaskFor(dataTask, YES);
	NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
	NSString *mime = response.MIMEType.lowercaseString ?: @"";
	BOOL utf16 = [response.textEncodingName.lowercaseString hasPrefix:@"utf-16"];
	BOOL csp = NO;
	if (status == 200 && !utf16) {
		if ([mime isEqualToString:@"text/html"]) {
			t.mode = DLModeHTML;
			response = DLPatchResponse((NSHTTPURLResponse *)response, &csp);
		} else if ([mime isEqualToString:@"text/css"]) {
			t.mode = DLModeCSS;
		}
	}
	DL("resp client=%{public}@ task=%lu status=%ld mime=%{public}@ mode=%ld csp=%d url=%{public}@",
		DLClient(session), (unsigned long)dataTask.taskIdentifier, (long)status, mime, (long)t.mode, csp,
		response.URL.absoluteString);
	%orig(session, dataTask, response, completionHandler);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
	DLTask *t = DLTaskFor(dataTask, NO);
	if (!t || t.mode == DLModePass) {
		if (t) { t.bytesIn += data.length; t.bytesOut += data.length; t.chunks++; }
		%orig;
		return;
	}
	t.bytesIn += data.length;
	t.chunks++;
	if (t.mode == DLModeCSS) {
		if (!t.buf) t.buf = [NSMutableData data];
		[t.buf appendData:data];
		if (t.buf.length > 8 * 1024 * 1024) {  // too big to bother: give up, pass through
			NSData *all = t.buf;
			t.buf = nil;
			t.mode = DLModePass;
			t.bytesOut += all.length;
			%orig(session, dataTask, all);
		}
		return;
	}
	NSData *out = DLProcessHTML(t, data, NO);
	if (out.length) {
		t.bytesOut += out.length;
		%orig(session, dataTask, out);
	}
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
	DLTask *t = DLTaskFor(task, NO);
	if (t && t.mode != DLModePass && [task isKindOfClass:NSURLSessionDataTask.class]) {
		NSData *out = nil;
		if (!error) {
			if (t.mode == DLModeHTML) out = DLProcessHTML(t, nil, YES);
			else if (t.buf) out = DLTransformCSS(t.buf, task.originalRequest.URL);
		}
		DLMode mode = t.mode;
		t.mode = DLModePass;  // re-entrant didReceiveData below passes straight through
		t.buf = nil;
		if (out.length) {
			[self URLSession:session dataTask:(NSURLSessionDataTask *)task didReceiveData:out];
		}
		if (mode == DLModeHTML)
			DL("html task=%lu injected=%d stripped=%zu", (unsigned long)task.taskIdentifier, t.injected, t.stripped);
	}
	DL("done client=%{public}@ task=%lu in=%llu out=%llu chunks=%llu err=%{public}@",
		DLClient(session), (unsigned long)task.taskIdentifier, t.bytesIn, t.bytesOut, t.chunks,
		error ? error.localizedDescription : @"none");
	%orig;
}

%end

%ctor {
	DLLog = os_log_create("org.oniont.downlevel", "net");
	DLJSQueue = dispatch_queue_create("org.oniont.downlevel.js", DISPATCH_QUEUE_SERIAL);

	DLShimSource = [[NSString alloc] initWithBytes:shim_js length:shim_js_len encoding:NSUTF8StringEncoding];
	NSMutableData *tag = [NSMutableData dataWithBytes:"<script>" length:8];
	[tag appendBytes:shim_js length:shim_js_len];
	[tag appendBytes:"</script>" length:9];
	DLScriptTag = tag;
	unsigned char hash[CC_SHA256_DIGEST_LENGTH];
	CC_SHA256(shim_js, (CC_LONG)shim_js_len, hash);
	DLCSPSource = [NSString stringWithFormat:@"'sha256-%@'",
		[[NSData dataWithBytes:hash length:sizeof hash] base64EncodedStringWithOptions:0]];

	Class cls = objc_getClass("WKNetworkSessionDelegate");
	DL("loaded in %{public}@ pid=%d, WKNetworkSessionDelegate=%{public}s, shim=%u bytes",
		NSProcessInfo.processInfo.processName, getpid(), cls ? "found" : "MISSING", shim_js_len);
	if (!cls) return;
	SEL sels[] = {
		@selector(URLSession:dataTask:didReceiveResponse:completionHandler:),
		@selector(URLSession:dataTask:didReceiveData:),
		@selector(URLSession:task:didCompleteWithError:),
	};
	for (size_t i = 0; i < sizeof(sels) / sizeof(*sels); i++) {
		if (!class_getInstanceMethod(cls, sels[i])) {
			DL("missing method %{public}s, not hooking", sel_getName(sels[i]));
			return;
		}
	}
	%init;
	DL("hooks installed");
}
