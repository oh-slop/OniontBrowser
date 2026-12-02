// Downlevel, stage 1: prove injection into com.apple.WebKit.Networking and log
// every response that passes through WebKit's NSURLSession delegate.
//
// Read logs with:  idevicesyslog -m '[Downlevel]'   (or Console.app / `oslog` on device)

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <os/log.h>

static os_log_t DLLog;
#define DL(fmt, ...) os_log(DLLog, "[Downlevel] " fmt, ##__VA_ARGS__)

static const void *kBytesKey = &kBytesKey;
static const void *kChunksKey = &kChunksKey;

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

static unsigned long long DLGet(id obj, const void *key) {
	return [objc_getAssociatedObject(obj, key) unsignedLongLongValue];
}

static void DLAdd(id obj, const void *key, unsigned long long n) {
	objc_setAssociatedObject(obj, key, @(DLGet(obj, key) + n), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

%hook WKNetworkSessionDelegate

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
	NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
	DL("resp client=%{public}@ task=%lu status=%ld mime=%{public}@ len=%lld url=%{public}@",
		DLClient(session), (unsigned long)dataTask.taskIdentifier, (long)status,
		response.MIMEType ?: @"-", response.expectedContentLength, response.URL.absoluteString);
	%orig;
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
	DLAdd(dataTask, kBytesKey, data.length);
	DLAdd(dataTask, kChunksKey, 1);
	%orig;
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
	DL("done client=%{public}@ task=%lu bytes=%llu chunks=%llu err=%{public}@",
		DLClient(session), (unsigned long)task.taskIdentifier,
		DLGet(task, kBytesKey), DLGet(task, kChunksKey),
		error ? error.localizedDescription : @"none");
	%orig;
}

%end

%ctor {
	DLLog = os_log_create("org.oniont.downlevel", "net");
	Class cls = objc_getClass("WKNetworkSessionDelegate");
	DL("loaded in %{public}@ pid=%d, WKNetworkSessionDelegate=%{public}s",
		NSProcessInfo.processInfo.processName, getpid(), cls ? "found" : "MISSING");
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
