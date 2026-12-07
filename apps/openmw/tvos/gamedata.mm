// The game's data files for the shareable build: players can't be given Morrowind, so the app downloads their own
// copy from their game server (propylon.py, the same one that keeps saves) into the cache, and again whenever tvOS
// clears it. Adapted from the Arx Libertatis tvOS port (platform/SaveSync.mm, ArxGameData).

#include "gamedata.hpp"

#include <algorithm>
#include <filesystem>
#include <fstream>
#include <memory>
#include <sstream>

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <CommonCrypto/CommonDigest.h>

#include <components/debug/debuglog.hpp>

#include "../../mwiniimporter/importer.hpp"

//! In savesync.mm: finds the game server by Bonjour; its root URL, e.g. http://host:8737/
@interface OMWServerFinder : NSObject
+ (NSURL*)findWithin:(NSTimeInterval)timeout;
@end

namespace
{
    const NSTimeInterval DiscoveryTimeout = 3;
    // the first listing of a game's data makes the server hash every file (2 GB on a Raspberry Pi: minutes)
    const NSTimeInterval ListingTimeout = 600;
    const NSTimeInterval RequestTimeout = 30;
    const NSTimeInterval RetryInterval = 5;

    enum class Phase
    {
        Searching, // no server found yet
        NoData, // a server, but without this game's files (or without Morrowind.esm)
        NoIni, // Morrowind.esm, but not the Morrowind.ini next to its Data Files folder
        Downloading,
        Failed, // a download broke off; trying again
        Done,
    };

    NSString* sha256OfFile(NSString* file)
    {
        NSFileHandle* handle = [NSFileHandle fileHandleForReadingAtPath:file];
        if (!handle)
            return nil;
        CC_SHA256_CTX context;
        CC_SHA256_Init(&context);
        for (;;)
        {
            @autoreleasepool
            {
                NSData* chunk = [handle readDataOfLength:1 << 20];
                if (chunk.length == 0)
                    break;
                CC_SHA256_Update(&context, chunk.bytes, static_cast<CC_LONG>(chunk.length));
            }
        }
        [handle closeFile];
        unsigned char digest[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256_Final(digest, &context);
        NSMutableString* hex = [NSMutableString stringWithCapacity:2 * CC_SHA256_DIGEST_LENGTH];
        for (unsigned char byte : digest)
            [hex appendFormat:@"%02x", byte];
        return hex;
    }
}

/*
 * What was downloaded and verified is noted (by SHA-256) in a small state file, so a launch with everything in
 * place only compares that against the server's list. Without a server, the files already here are used if the
 * state file says they're complete.
 */
@interface OMWGameData : NSObject
@property (readonly) NSString* dataFolder; // the folder holding Morrowind.esm, once known
@property (readonly) NSString* iniFile; // Morrowind.ini, once known
//! The mods from the server (Propylon's GET /mods/v1/openmw): {"mods": [{"path", "archives"...}], "content": [...]}
@property (readonly) NSDictionary* mods;
@end

@implementation OMWGameData {
    NSString* m_game;
    NSString* m_folder;
    NSString* m_stateFile;
    NSURLSession* m_session;
    NSURLSession* m_listingSession;
    NSMutableDictionary<NSString*, NSArray*>* m_have; // path -> [size, sha256] downloaded and verified
    NSLock* m_lock;
    NSURLSessionTask* m_task; // the download under way
    uint64_t m_done; // bytes of the files already in place
    uint64_t m_total;
    Phase m_phase;
    NSString* m_host;
    NSString* m_dataFolder;
    NSString* m_iniFile;
    NSDictionary* m_mods;
    NSString* m_modsFile;
}

- (instancetype)initWithGame:(NSString*)game folder:(NSString*)folder
{
    if ((self = [super init]))
    {
        m_game = game;
        m_folder = folder;
        m_stateFile = [folder stringByAppendingPathComponent:[NSString stringWithFormat:@".gamedata-%@.json", game]];
        m_modsFile = [folder stringByAppendingPathComponent:[NSString stringWithFormat:@".mods-%@.json", game]];
        NSURLSessionConfiguration* config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        config.timeoutIntervalForRequest = RequestTimeout;
        m_session = [NSURLSession sessionWithConfiguration:config];
        NSURLSessionConfiguration* listingConfig = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        listingConfig.timeoutIntervalForRequest = ListingTimeout;
        m_listingSession = [NSURLSession sessionWithConfiguration:listingConfig];
        m_lock = [[NSLock alloc] init];
        m_phase = Phase::Searching;
        NSData* state = [NSData dataWithContentsOfFile:m_stateFile];
        NSDictionary* have = state ? [NSJSONSerialization JSONObjectWithData:state options:0 error:nil] : nil;
        m_have = [have isKindOfClass:[NSDictionary class]] ? [have mutableCopy] : [NSMutableDictionary dictionary];
        [[NSFileManager defaultManager] createDirectoryAtPath:folder
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
    }
    return self;
}

- (NSString*)dataFolder
{
    [m_lock lock];
    NSString* folder = m_dataFolder;
    [m_lock unlock];
    return folder;
}

- (NSString*)iniFile
{
    [m_lock lock];
    NSString* file = m_iniFile;
    [m_lock unlock];
    return file;
}

- (NSDictionary*)mods
{
    [m_lock lock];
    NSDictionary* mods = m_mods;
    [m_lock unlock];
    return mods;
}

//! The folders (relative to the download folder) of the mods to use
static NSArray<NSString*>* modPaths(NSDictionary* mods)
{
    NSMutableArray* paths = [NSMutableArray array];
    NSArray* list = [mods[@"mods"] isKindOfClass:[NSArray class]] ? mods[@"mods"] : @[];
    for (NSDictionary* mod in list)
        if ([mod isKindOfClass:[NSDictionary class]] && [mod[@"path"] isKindOfClass:[NSString class]])
            [paths addObject:mod[@"path"]];
    return paths;
}

//! The server's mod list; an older server without one, or a failed request, means no mods
- (NSDictionary*)fetchModsFrom:(NSURL*)root
{
    NSString* game =
        [m_game stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet];
    NSURL* url = [NSURL URLWithString:[NSString stringWithFormat:@"mods/v1/%@", game] relativeToURL:root];
    __block NSData* body = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [[m_listingSession dataTaskWithURL:url
                     completionHandler:^(NSData* data, NSURLResponse* response, NSError* error) {
                         if (!error && [response isKindOfClass:[NSHTTPURLResponse class]]
                             && static_cast<NSHTTPURLResponse*>(response).statusCode == 200)
                             body = data;
                         dispatch_semaphore_signal(done);
                     }] resume];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    NSDictionary* mods = body ? [NSJSONSerialization JSONObjectWithData:body options:0 error:nil] : nil;
    if (![mods isKindOfClass:[NSDictionary class]])
        return @{};
    [body writeToFile:m_modsFile atomically:YES];
    return mods;
}

- (void)setPhase:(Phase)phase
{
    [m_lock lock];
    m_phase = phase;
    [m_lock unlock];
}

//! Whether a file noted as downloaded is still here, at its size (tvOS clears caches by deleting files)
- (BOOL)stillHave:(NSString*)path
{
    NSArray* have = m_have[path];
    NSDictionary* attributes =
        [[NSFileManager defaultManager] attributesOfItemAtPath:[m_folder stringByAppendingPathComponent:path]
                                                         error:nil];
    return have && attributes && [have[0] isEqual:@(attributes.fileSize)];
}

//! The folder (relative to the download folder) that holds Morrowind.esm in this list of paths, or nil
static NSString* esmFolder(NSArray<NSString*>* paths)
{
    for (NSString* path in paths)
        if ([path.lastPathComponent caseInsensitiveCompare:@"Morrowind.esm"] == NSOrderedSame)
            return [path stringByDeletingLastPathComponent];
    return nil;
}

//! Morrowind.ini in this list: in the folder that holds Data Files (a whole Morrowind folder), or next to the esm
static NSString* iniPath(NSArray<NSString*>* paths, NSString* esmDir)
{
    NSString* parent = [esmDir stringByDeletingLastPathComponent];
    for (NSString* path in paths)
    {
        NSString* dir = [path stringByDeletingLastPathComponent];
        if ([path.lastPathComponent caseInsensitiveCompare:@"Morrowind.ini"] == NSOrderedSame
            && ([dir isEqualToString:parent] || [dir isEqualToString:esmDir]))
            return path;
    }
    return nil;
}

//! Only what the game reads: the Data Files folder, Morrowind.ini and the mods in use (not the manuals, installers,
//! mod options left out and so on)
static BOOL wanted(NSString* path, NSString* esmDir, NSString* ini, NSArray<NSString*>* mods)
{
    if ([path isEqualToString:ini] || esmDir.length == 0 || [path hasPrefix:[esmDir stringByAppendingString:@"/"]])
        return YES;
    for (NSString* mod in mods)
        if ([path hasPrefix:[mod stringByAppendingString:@"/"]])
            return YES;
    return NO;
}

- (void)noteDataFolder:(NSArray<NSString*>*)paths
{
    NSString* relative = esmFolder(paths);
    NSString* ini = relative ? iniPath(paths, relative) : nil;
    [m_lock lock];
    m_dataFolder = relative ? [m_folder stringByAppendingPathComponent:relative] : nil;
    m_iniFile = ini ? [m_folder stringByAppendingPathComponent:ini] : nil;
    [m_lock unlock];
}

- (BOOL)download:(NSString*)path from:(NSURL*)base size:(NSNumber*)size hash:(NSString*)hash
{
    NSString* escaped =
        [path stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet];
    NSString* file = [m_folder stringByAppendingPathComponent:path];
    NSString* partial = [file stringByAppendingString:@".download"];
    NSFileManager* fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:[file stringByDeletingLastPathComponent]
        withIntermediateDirectories:YES
                         attributes:nil
                              error:nil];
    __block BOOL ok = NO;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    NSURLSessionDownloadTask* task = [m_session
          downloadTaskWithURL:[NSURL URLWithString:escaped relativeToURL:base]
        completionHandler:^(NSURL* location, NSURLResponse* response, NSError* error) {
            if (!error && location && [response isKindOfClass:[NSHTTPURLResponse class]]
                && static_cast<NSHTTPURLResponse*>(response).statusCode == 200)
            {
                // the downloaded file is gone once this returns
                [fm removeItemAtPath:partial error:nil];
                ok = [fm moveItemAtURL:location toURL:[NSURL fileURLWithPath:partial] error:nil];
            }
            dispatch_semaphore_signal(done);
        }];
    [m_lock lock];
    m_task = task;
    [m_lock unlock];
    [task resume];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    [m_lock lock];
    m_task = nil;
    [m_lock unlock];
    if (ok && ![sha256OfFile(partial) isEqualToString:hash])
    {
        Log(Debug::Warning) << "Game data: " << path.UTF8String << " arrived damaged";
        ok = NO;
    }
    if (ok)
    {
        [fm removeItemAtPath:file error:nil];
        ok = [fm moveItemAtPath:partial toPath:file error:nil];
    }
    if (!ok)
    {
        [fm removeItemAtPath:partial error:nil];
        return NO;
    }
    m_have[path] = @[ size, hash ];
    [[NSJSONSerialization dataWithJSONObject:m_have options:0 error:nil] writeToFile:m_stateFile atomically:YES];
    return YES;
}

//! Brings the files here in step with the server's list; NO if that didn't work out (the phase says why)
- (BOOL)fetchFrom:(NSURL*)root
{
    NSString* game =
        [m_game stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet];
    NSURL* base = [NSURL URLWithString:[NSString stringWithFormat:@"data/v1/%@/", game] relativeToURL:root];
    __block NSData* listing = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [[m_listingSession dataTaskWithURL:base
                     completionHandler:^(NSData* data, NSURLResponse* response, NSError* error) {
                         if (!error && [response isKindOfClass:[NSHTTPURLResponse class]]
                             && static_cast<NSHTTPURLResponse*>(response).statusCode == 200)
                             listing = data;
                         dispatch_semaphore_signal(done);
                     }] resume];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    NSDictionary* json = listing ? [NSJSONSerialization JSONObjectWithData:listing options:0 error:nil] : nil;
    NSArray* files = [json isKindOfClass:[NSDictionary class]] ? json[@"files"] : nil;
    NSMutableArray<NSString*>* paths = [NSMutableArray array];
    if ([files isKindOfClass:[NSArray class]])
        for (NSDictionary* file in files)
            if ([file isKindOfClass:[NSDictionary class]] && [file[@"path"] isKindOfClass:[NSString class]])
                [paths addObject:file[@"path"]];
    NSString* esmDir = esmFolder(paths);
    if (!esmDir)
    {
        Log(Debug::Warning) << "Game data: the server has no Morrowind.esm for " << m_game.UTF8String;
        [self setPhase:Phase::NoData];
        return NO;
    }
    NSString* ini = iniPath(paths, esmDir);
    if (!ini)
    {
        Log(Debug::Warning) << "Game data: the server has Morrowind.esm but no Morrowind.ini";
        [self setPhase:Phase::NoIni];
        return NO;
    }
    [self noteDataFolder:paths];
    NSDictionary* mods = [self fetchModsFrom:root];
    NSArray<NSString*>* modFolders = modPaths(mods);
    [m_lock lock];
    m_mods = mods;
    [m_lock unlock];

    NSMutableArray* missing = [NSMutableArray array];
    uint64_t total = 0, have = 0;
    for (NSDictionary* file in files)
    {
        if (![file isKindOfClass:[NSDictionary class]] || !file[@"path"] || !file[@"size"] || !file[@"sha256"])
            continue;
        if (!wanted(file[@"path"], esmDir, ini, modFolders))
            continue;
        total += [file[@"size"] unsignedLongLongValue];
        if ([self stillHave:file[@"path"]] && [m_have[file[@"path"]][1] isEqualToString:file[@"sha256"]])
            have += [file[@"size"] unsignedLongLongValue];
        else
            [missing addObject:file];
    }
    [m_lock lock];
    m_total = total;
    m_done = have;
    m_phase = missing.count ? Phase::Downloading : Phase::Done;
    [m_lock unlock];
    if (missing.count)
        Log(Debug::Info) << "Game data: downloading " << missing.count << " of " << files.count << " files, "
                         << ((total - have) >> 20) << " MB";
    for (NSDictionary* file in missing)
    {
        if (![self download:file[@"path"] from:base size:file[@"size"] hash:file[@"sha256"]])
        {
            Log(Debug::Warning) << "Game data: couldn't download " << [file[@"path"] UTF8String];
            [self setPhase:Phase::Failed];
            return NO;
        }
        [m_lock lock];
        m_done += [file[@"size"] unsignedLongLongValue];
        [m_lock unlock];
    }
    return YES;
}

//! Everything noted as downloaded is still here (for playing without the server)
- (BOOL)complete
{
    if (m_have.count == 0)
        return NO;
    for (NSString* path in m_have)
        if (![self stillHave:path])
            return NO;
    return YES;
}

//! The background thread: fetches what's missing, retrying until it has everything
- (void)run
{
    for (;;)
    {
        @autoreleasepool
        {
            NSURL* root = [OMWServerFinder findWithin:DiscoveryTimeout];
            [m_lock lock];
            m_host = root.host;
            [m_lock unlock];
            if (root && [self fetchFrom:root])
            {
                Log(Debug::Info) << "Game data: all here";
                break;
            }
            if (!root)
            {
                if ([self complete])
                {
                    Log(Debug::Warning) << "Game data: no server found; using the files already here";
                    [self noteDataFolder:m_have.allKeys];
                    NSData* saved = [NSData dataWithContentsOfFile:m_modsFile];
                    NSDictionary* mods = saved ? [NSJSONSerialization JSONObjectWithData:saved options:0 error:nil] : nil;
                    [m_lock lock];
                    m_mods = [mods isKindOfClass:[NSDictionary class]] ? mods : @{};
                    [m_lock unlock];
                    break;
                }
                [self setPhase:Phase::Searching];
            }
            [NSThread sleepForTimeInterval:RetryInterval];
        }
    }
    [self setPhase:Phase::Done];
}

- (Phase)phase:(uint64_t&)done total:(uint64_t&)total host:(NSString* __autoreleasing*)host
{
    [m_lock lock];
    const Phase phase = m_phase;
    total = m_total;
    done = m_done + (m_task ? static_cast<uint64_t>(std::max<int64_t>(m_task.countOfBytesReceived, 0)) : 0);
    *host = m_host;
    [m_lock unlock];
    return phase;
}

@end

namespace
{
    // The status screen, in UIKit: it's up before the game opens its window (and its fonts are in the data)
    struct StatusScreen
    {
        UIWindow* mWindow;
        UILabel* mTitle;
        UILabel* mStatus;
        UILabel* mHelp;
        UIProgressView* mBar;

        StatusScreen()
        {
            // with the scene life cycle (tvOS 27 requires it) a window shows only when it belongs to the scene
            UIWindowScene* scene = nil;
            for (UIScene* s in UIApplication.sharedApplication.connectedScenes)
                if ([s isKindOfClass:[UIWindowScene class]])
                    scene = static_cast<UIWindowScene*>(s);
            mWindow = scene ? [[UIWindow alloc] initWithWindowScene:scene]
                            : [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
            mWindow.frame = scene ? scene.coordinateSpace.bounds : UIScreen.mainScreen.bounds;
            mWindow.windowLevel = UIWindowLevelNormal + 1;
            UIViewController* controller = [[UIViewController alloc] init];
            UIView* view = controller.view;
            view.frame = mWindow.bounds;
            view.backgroundColor = UIColor.blackColor;
            const CGFloat width = view.bounds.size.width;
            const CGFloat margin = 160;
            auto label = [&](CGFloat y, CGFloat height, CGFloat size, UIColor* colour) {
                UILabel* l = [[UILabel alloc] initWithFrame:CGRectMake(margin, y, width - 2 * margin, height)];
                l.textColor = colour;
                l.font = [UIFont systemFontOfSize:size];
                l.numberOfLines = 0;
                l.textAlignment = NSTextAlignmentCenter;
                [view addSubview:l];
                return l;
            };
            UIColor* gold = [UIColor colorWithRed:0.87 green:0.79 blue:0.62 alpha:1];
            mTitle = label(260, 80, 64, gold);
            mTitle.text = @"Morrowind";
            mStatus = label(400, 120, 40, UIColor.whiteColor);
            mBar = [[UIProgressView alloc] initWithFrame:CGRectMake(margin * 2, 560, width - 4 * margin, 20)];
            mBar.progressTintColor = gold;
            mBar.trackTintColor = [UIColor colorWithWhite:0.25 alpha:1];
            [view addSubview:mBar];
            mHelp = label(620, 300, 30, [UIColor colorWithWhite:0.7 alpha:1]);
            mWindow.rootViewController = controller;
            [mWindow makeKeyAndVisible];
        }

        void show(Phase phase, uint64_t done, uint64_t total, NSString* host)
        {
            NSString* where = host ? [NSString stringWithFormat:@"http://%@:8737", host] : @"";
            mBar.hidden = phase != Phase::Downloading && phase != Phase::Failed;
            switch (phase)
            {
                case Phase::Searching:
                    mStatus.text = @"Looking for your game server…";
                    mHelp.text = @"Start Propylon on the computer that runs Atvloadly. It needs to be on the same "
                                 @"network as this Apple TV.";
                    break;
                case Phase::NoData:
                    mStatus.text = [NSString
                        stringWithFormat:@"Found your game server (%@), but not your Morrowind files.", host];
                    mHelp.text = [NSString stringWithFormat:@"Copy your whole Morrowind folder (the one with Data "
                                                            @"Files and Morrowind.ini in it) into GameData/openmw on "
                                                            @"that computer. Open %@ in a browser there to check. "
                                                            @"This screen carries on by itself.",
                                           where];
                    break;
                case Phase::NoIni:
                    mStatus.text = @"Found your Morrowind files, but not Morrowind.ini.";
                    mHelp.text = [NSString stringWithFormat:@"Copy your whole Morrowind folder into GameData/openmw on "
                                                            @"that computer, not just Data Files: the game needs "
                                                            @"Morrowind.ini too. Open %@ in a browser there to check.",
                                           where];
                    break;
                case Phase::Downloading:
                case Phase::Failed:
                    mStatus.text = [NSString stringWithFormat:@"Copying your Morrowind files: %llu of %llu MB",
                                             done >> 20, total >> 20];
                    mBar.progress = total ? static_cast<float>(static_cast<double>(done) / total) : 0.f;
                    mHelp.text = phase == Phase::Failed
                        ? @"The connection broke off. Trying again…"
                        : @"Only needed the first time, and again if tvOS clears the app's space.";
                    break;
                case Phase::Done:
                    mStatus.text = @"Starting…";
                    mHelp.text = @"";
                    break;
            }
        }

        ~StatusScreen()
        {
            mWindow.hidden = YES;
            mWindow = nil;
        }
    };

    // The user openmw.cfg: the copied Data Files folder, the masters found there, and what OpenMW's ini importer
    // (apps/mwiniimporter, which the PC launcher runs) takes from the player's Morrowind.ini: the archives and the
    // game's fallback values (weather, lighting, level-up texts...)
    void writeUserConfig(
        NSString* folder, NSString* dataFolder, NSString* iniFile, NSDictionary* mods, const std::string& userConfig)
    {
        NSFileManager* fm = [NSFileManager defaultManager];
        std::ostringstream cfg;
        cfg << "# Written by the app at each start, from the game files it copied from your game server.\n";
        cfg << "data=\"" << dataFolder.UTF8String << "\"\n";
        // the masters in load order, as far as they're there
        for (NSString* master in @[ @"Morrowind.esm", @"Tribunal.esm", @"Bloodmoon.esm" ])
            for (NSString* name in [fm contentsOfDirectoryAtPath:dataFolder error:nil])
                if ([name caseInsensitiveCompare:master] == NSOrderedSame)
                    cfg << "content=" << name.UTF8String << "\n";

        // the mods, in load order (later folders win), and their plugins in the order the server worked out (masters
        // first; plugins whose masters are missing left out, since the game won't start with them)
        NSArray* modList = [mods[@"mods"] isKindOfClass:[NSArray class]] ? mods[@"mods"] : @[];
        std::ostringstream archives;
        for (NSString* path in modPaths(mods))
            cfg << "data=\"" << [folder stringByAppendingPathComponent:path].UTF8String << "\"\n";
        NSArray* content = [mods[@"content"] isKindOfClass:[NSArray class]] ? mods[@"content"] : @[];
        for (NSString* name in content)
            if ([name isKindOfClass:[NSString class]])
                cfg << "content=" << name.UTF8String << "\n";
        for (NSDictionary* mod in modList)
            if ([mod isKindOfClass:[NSDictionary class]] && [mod[@"path"] isKindOfClass:[NSString class]]
                && [mod[@"archives"] isKindOfClass:[NSArray class]])
                for (NSString* name in mod[@"archives"])
                    if ([name isKindOfClass:[NSString class]])
                        archives << "fallback-archive=" << name.UTF8String << "\n";
        if (modList.count)
            Log(Debug::Info) << "Game data: " << modPaths(mods).count << " mods, " << content.count << " plugins";

        try
        {
            MwIniImporter importer;
            importer.setInputEncoding(ToUTF8::WINDOWS_1252);
            const MwIniImporter::multistrmap ini = importer.loadIniFile(std::filesystem::path(iniFile.UTF8String));
            MwIniImporter::multistrmap imported;
            importer.merge(imported, ini);
            importer.mergeFallback(imported, ini);
            importer.importArchives(imported, ini);
            MwIniImporter::writeToFile(cfg, imported);
        }
        catch (const std::exception& e)
        {
            Log(Debug::Error) << "Game data: couldn't import " << iniFile.UTF8String << ": " << e.what();
        }

        NSString* path = @(userConfig.c_str());
        [fm createDirectoryAtPath:[path stringByDeletingLastPathComponent]
            withIntermediateDirectories:YES
                             attributes:nil
                                  error:nil];
        // the mods' archives after the game's own (from the ini)
        cfg << archives.str();
        std::ofstream(userConfig, std::ios::binary) << cfg.str();
        Log(Debug::Info) << "Game data: wrote " << userConfig;
    }
}

namespace TVOS
{
    bool hasBundledGameData()
    {
        NSString* esm = [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"Content/Data Files/Morrowind.esm"];
        return [[NSFileManager defaultManager] fileExistsAtPath:esm];
    }

    void ensureGameData(const std::string& game, const std::string& folder, const std::string& userConfig)
    {
        OMWGameData* data = [[OMWGameData alloc] initWithGame:@(game.c_str()) folder:@(folder.c_str())];
        [NSThread detachNewThreadSelector:@selector(run) toTarget:data withObject:nil];

        // the status screen only if it's going to take a moment: a launch with everything here goes straight on
        std::unique_ptr<StatusScreen> screen;
        NSDate* screenAt = [NSDate dateWithTimeIntervalSinceNow:1.5];
        for (;;)
        {
            @autoreleasepool
            {
                uint64_t done = 0, total = 0;
                NSString* host = nil;
                const Phase phase = [data phase:done total:total host:&host];
                if (phase == Phase::Done && data.dataFolder && data.iniFile)
                    break;
                if (!screen && [screenAt timeIntervalSinceNow] < 0)
                    screen = std::make_unique<StatusScreen>();
                if (screen)
                    screen->show(phase, done, total, host);
                [[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode
                                      beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
            }
        }
        screen.reset();
        writeUserConfig(@(folder.c_str()), data.dataFolder, data.iniFile, data.mods, userConfig);
    }
}
