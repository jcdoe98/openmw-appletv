// Keeps a folder in step with the save server on the Mac (propylon.py), found by Bonjour.
// From the Arx Libertatis tvOS port (platform/SaveSync.mm).

#include "savesync.hpp"

#import <Foundation/Foundation.h>
#include <TargetConditionals.h>
#include <CommonCrypto/CommonDigest.h>

#include <components/debug/debuglog.hpp>

/*
 * How the two sides are reconciled: the last version of each file both sides agreed on is remembered (by its
 * SHA-256, in a small state file next to the folder). A side whose copy still matches that hasn't changed it, so
 * the other side's change wins; if both changed, the local copy wins, and the server keeps the one it replaces.
 * The server never throws a save away, so a wrong guess here costs nothing that can't be got back.
 */

static NSString * const ServiceType = @"_gamesaves._tcp.";
static const NSTimeInterval DiscoveryTimeout = 3;
static const NSTimeInterval RequestTimeout = 10;
static const NSTimeInterval ScanInterval = 5;
//! A file written to more recently than this may still be being saved, so it waits for the next scan
static const NSTimeInterval SettleTime = 2;
//! How long a search for the server is good for, so syncs started together share one
static const NSTimeInterval RememberFound = 10;

//! Finds the save server by Bonjour; its root URL, e.g. http://host:8737/
@interface OMWServerFinder : NSObject <NSNetServiceBrowserDelegate, NSNetServiceDelegate>
+ (NSURL *)findWithin:(NSTimeInterval)timeout;
@end

@implementation OMWServerFinder {
	NSNetServiceBrowser * m_browser;
	NSNetService * m_service;
	NSURL * m_root;
	BOOL m_searching;
}

/*!
 * Looks for the server for up to `timeout` seconds, running this thread's run loop meanwhile. The answer is
 * remembered for a few seconds, so the several syncs started together look only once.
 */
+ (NSURL *)findWithin:(NSTimeInterval)timeout {
#if TARGET_OS_SIMULATOR
	// testing: a test server (e.g. http://localhost:8738/) instead of the real one, so tests leave real saves alone
	if(const char * test = getenv("OPENMW_TEST_SERVER"))
		return [NSURL URLWithString:@(test)];
#endif
	static NSURL * s_root = nil;
	static NSDate * s_when = nil;
	static NSLock * s_lock = [[NSLock alloc] init];
	[s_lock lock];
	if(!s_when || [s_when timeIntervalSinceNow] < -RememberFound) {
		OMWServerFinder * finder = [[OMWServerFinder alloc] init];
		s_root = [finder searchWithin:timeout];
		s_when = [NSDate date];
	}
	NSURL * root = s_root;
	[s_lock unlock];
	return root;
}

- (NSURL *)searchWithin:(NSTimeInterval)timeout {
	m_searching = YES;
	m_browser = [[NSNetServiceBrowser alloc] init];
	m_browser.delegate = self;
	[m_browser searchForServicesOfType:ServiceType inDomain:@"local."];
	NSDate * deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
	while(m_searching && [deadline timeIntervalSinceNow] > 0) {
		[[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
	}
	[m_browser stop];
	m_browser = nil;
	[m_service stop];
	m_service = nil;
	return m_root;
}

- (void)netServiceBrowser:(NSNetServiceBrowser *)browser didFindService:(NSNetService *)service moreComing:(BOOL)moreComing {
	(void)browser, (void)moreComing;
	if(m_service) {
		return;
	}
	m_service = service;
	service.delegate = self;
	[service resolveWithTimeout:DiscoveryTimeout];
}

- (void)netServiceDidResolveAddress:(NSNetService *)service {
	if(!service.hostName || service.port <= 0) {
		return;
	}
	NSString * host = service.hostName;
	if([host hasSuffix:@"."]) {
		host = [host substringToIndex:host.length - 1];
	}
	m_root = [NSURL URLWithString:[NSString stringWithFormat:@"http://%@:%ld/", host, long(service.port)]];
	Log(Debug::Info) << "Found the save server " << service.name.UTF8String << " at " << m_root.absoluteString.UTF8String;
	m_searching = NO;
}

- (void)netService:(NSNetService *)service didNotResolve:(NSDictionary<NSString *, NSNumber *> *)errorDict {
	(void)errorDict;
	if(service == m_service) {
		m_service = nil;
	}
}

@end

@interface OMWSaveSync : NSObject
@end

@implementation OMWSaveSync {
	NSString * m_game;
	NSString * m_folder;
	NSString * m_stateFile;
	NSURL * m_base;
	NSURLSession * m_session;
	NSMutableDictionary<NSString *, NSString *> * m_synced; // path -> SHA-256 both sides last agreed on
	NSMutableDictionary<NSString *, NSArray *> * m_hashCache; // path -> [size, mtime, sha]
}

- (instancetype)initWithGame:(NSString *)game folder:(NSString *)folder {
	if((self = [super init])) {
		m_game = game;
		m_folder = folder;
		m_stateFile = [[folder stringByDeletingLastPathComponent]
		               stringByAppendingPathComponent:[NSString stringWithFormat:@".savesync-%@.json", game]];
		NSURLSessionConfiguration * config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
		config.timeoutIntervalForRequest = RequestTimeout;
		m_session = [NSURLSession sessionWithConfiguration:config];
		m_hashCache = [NSMutableDictionary dictionary];
		NSData * state = [NSData dataWithContentsOfFile:m_stateFile];
		NSDictionary * synced = state ? [NSJSONSerialization JSONObjectWithData:state options:0 error:nil] : nil;
		m_synced = [synced isKindOfClass:[NSDictionary class]] ? [synced mutableCopy] : [NSMutableDictionary dictionary];
		[[NSFileManager defaultManager] createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
	}
	return self;
}

// Finding the server

- (BOOL)discoverWithin:(NSTimeInterval)timeout {
	NSURL * root = [OMWServerFinder findWithin:timeout];
	if(!root) {
		m_base = nil;
		return NO;
	}
	NSString * game = [m_game stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet];
	m_base = [NSURL URLWithString:[NSString stringWithFormat:@"v1/%@/", game] relativeToURL:root];
	Log(Debug::Info) << "Save sync: using " << m_base.absoluteString.UTF8String;
	return YES;
}

// Talking to it

//! Sends a request and waits for it; nil unless the server answered 200
- (NSData *)send:(NSString *)method path:(NSString *)path body:(NSData *)body {
	NSString * escaped = [path stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet];
	NSMutableURLRequest * request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:escaped relativeToURL:m_base]];
	request.HTTPMethod = method;
	request.HTTPBody = body;
	__block NSData * result = nil;
	dispatch_semaphore_t done = dispatch_semaphore_create(0);
	[[m_session dataTaskWithRequest:request completionHandler:^(NSData * data, NSURLResponse * response, NSError * error) {
		if(!error && [response isKindOfClass:[NSHTTPURLResponse class]]
		   && static_cast<NSHTTPURLResponse *>(response).statusCode == 200) {
			result = data ? data : [NSData data];
		}
		dispatch_semaphore_signal(done);
	}] resume];
	dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
	return result;
}

// Local files

static NSString * sha256(NSData * data) {
	unsigned char digest[CC_SHA256_DIGEST_LENGTH];
	CC_SHA256(data.bytes, CC_LONG(data.length), digest);
	NSMutableString * hex = [NSMutableString stringWithCapacity:2 * CC_SHA256_DIGEST_LENGTH];
	for(unsigned char byte : digest) {
		[hex appendFormat:@"%02x", byte];
	}
	return hex;
}

/*!
 * The files in the save folder, as path -> SHA-256; files still settling are left out, unless `all`.
 * Hashes are cached by size and modification time, so a scan reads only files that changed.
 */
- (NSDictionary<NSString *, NSString *> *)localFiles:(BOOL)all {
	NSMutableDictionary * files = [NSMutableDictionary dictionary];
	NSFileManager * fm = [NSFileManager defaultManager];
	NSDirectoryEnumerator * it = [fm enumeratorAtPath:m_folder];
	for(NSString * path in it) {
		NSDictionary * attributes = it.fileAttributes;
		if(![attributes.fileType isEqualToString:NSFileTypeRegular] || [path.lastPathComponent hasPrefix:@"."]
		   || [path.pathExtension isEqualToString:@"log"]) {
			continue;
		}
		NSDate * mtime = attributes.fileModificationDate;
		if(!all && -[mtime timeIntervalSinceNow] < SettleTime) {
			continue;
		}
		NSNumber * size = @(attributes.fileSize);
		NSArray * cached = m_hashCache[path];
		if(cached && [cached[0] isEqual:size] && [cached[1] isEqual:mtime]) {
			files[path] = cached[2];
			continue;
		}
		NSData * data = [NSData dataWithContentsOfFile:[m_folder stringByAppendingPathComponent:path]];
		if(data) {
			NSString * hash = sha256(data);
			m_hashCache[path] = @[size, mtime, hash];
			files[path] = hash;
		}
	}
	return files;
}

- (void)saveState {
	NSData * data = [NSJSONSerialization dataWithJSONObject:m_synced options:0 error:nil];
	[data writeToFile:m_stateFile atomically:YES];
}

// Keeping the two sides in step

- (BOOL)upload:(NSString *)path hash:(NSString *)hash {
	NSData * data = [NSData dataWithContentsOfFile:[m_folder stringByAppendingPathComponent:path]];
	if(!data || ![self send:@"PUT" path:path body:data]) {
		return NO;
	}
	m_synced[path] = hash;
	Log(Debug::Info) << "Save sync: uploaded " << path.UTF8String;
	return YES;
}

- (BOOL)download:(NSString *)path hash:(NSString *)hash {
	NSData * data = [self send:@"GET" path:path body:nil];
	if(!data || ![sha256(data) isEqualToString:hash]) {
		return NO;
	}
	NSString * file = [m_folder stringByAppendingPathComponent:path];
	[[NSFileManager defaultManager] createDirectoryAtPath:[file stringByDeletingLastPathComponent]
	                          withIntermediateDirectories:YES attributes:nil error:nil];
	if(![data writeToFile:file atomically:YES]) {
		return NO;
	}
	m_synced[path] = hash;
	Log(Debug::Info) << "Save sync: downloaded " << path.UTF8String;
	return YES;
}

//! Brings both sides in step, including what changed on the server; NO if the server didn't answer
- (BOOL)reconcile {
	NSData * listing = [self send:@"GET" path:@"" body:nil];
	NSDictionary * json = listing ? [NSJSONSerialization JSONObjectWithData:listing options:0 error:nil] : nil;
	if(![json isKindOfClass:[NSDictionary class]]) {
		return NO;
	}
	NSMutableDictionary<NSString *, NSString *> * remote = [NSMutableDictionary dictionary];
	for(NSDictionary * file in json[@"files"]) {
		if([file isKindOfClass:[NSDictionary class]] && file[@"path"] && file[@"sha256"]) {
			remote[file[@"path"]] = file[@"sha256"];
		}
	}
	NSDictionary<NSString *, NSString *> * local = [self localFiles:YES];
	NSMutableSet * paths = [NSMutableSet setWithArray:remote.allKeys];
	[paths addObjectsFromArray:local.allKeys];
	for(NSString * path in paths) {
		NSString * mine = local[path], * theirs = remote[path], * agreed = m_synced[path];
		if(mine && theirs && [mine isEqualToString:theirs]) {
			m_synced[path] = mine;
		} else if(theirs && (!mine || [mine isEqualToString:agreed]) && !(!mine && [theirs isEqualToString:agreed])) {
			// changed on the server, or new there, and not deleted here
			[self download:path hash:theirs];
		} else if(!mine && agreed) {
			// deleted here since the last sync
			if([self send:@"DELETE" path:path body:nil]) {
				[m_synced removeObjectForKey:path];
			}
		} else if(mine) {
			// new or changed here (or changed on both sides: this copy wins, the server keeps its old one)
			[self upload:path hash:mine];
		}
	}
	[self saveState];
	return YES;
}

//! Uploads what changed here since the last scan
- (BOOL)pushChanges {
	NSDictionary<NSString *, NSString *> * local = [self localFiles:NO];
	BOOL ok = YES;
	for(NSString * path in local) {
		if(![local[path] isEqualToString:m_synced[path]]) {
			ok = [self upload:path hash:local[path]] && ok;
		}
	}
	NSDictionary<NSString *, NSString *> * all = [self localFiles:YES];
	for(NSString * path in [m_synced.allKeys copy]) {
		if(!all[path]) {
			if([self send:@"DELETE" path:path body:nil]) {
				Log(Debug::Info) << "Save sync: deleted " << path.UTF8String;
				[m_synced removeObjectForKey:path];
			} else {
				ok = NO;
			}
		}
	}
	[self saveState];
	return ok;
}

- (void)start {
	if([self discoverWithin:DiscoveryTimeout]) {
		if(![self reconcile]) {
			Log(Debug::Warning) << "Save sync: the save server didn't answer; saving locally for now";
			m_base = nil;
		}
	} else {
		Log(Debug::Warning) << "Save sync: no save server found; saving locally for now";
	}
	[NSThread detachNewThreadSelector:@selector(run) toTarget:self withObject:nil];
}

//! The background thread: pushes changes, and looks for the server again whenever it's lost
- (void)run {
	NSDate * nextSearch = [NSDate date];
	for(;;) {
		@autoreleasepool {
			[NSThread sleepForTimeInterval:ScanInterval];
			if(!m_base) {
				if([nextSearch timeIntervalSinceNow] > 0) {
					continue;
				}
				nextSearch = [NSDate dateWithTimeIntervalSinceNow:30];
				if(![self discoverWithin:DiscoveryTimeout] || ![self reconcile]) {
					m_base = nil;
					continue;
				}
			}
			if(![self pushChanges]) {
				Log(Debug::Warning) << "Save sync: lost the save server; saving locally until it's back";
				m_base = nil;
			}
		}
	}
}

@end

namespace TVOS
{
    void startSaveSync(const std::string& game, const std::string& folder)
    {
        static NSMutableDictionary<NSString*, OMWSaveSync*>* syncs = [NSMutableDictionary dictionary];
        NSString* name = @(game.c_str());
        if (syncs[name])
            return;
        OMWSaveSync* sync = [[OMWSaveSync alloc] initWithGame:name folder:@(folder.c_str())];
        syncs[name] = sync;
        [sync start];
    }
}
