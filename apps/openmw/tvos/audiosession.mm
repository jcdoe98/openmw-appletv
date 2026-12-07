// The app's audio session for Apple's OpenAL on tvOS (see audiosession.hpp). OpenMW opens OpenAL itself; this only
// activates the session, and around an interruption takes OpenAL's context off and puts it back after reactivating
// the session, as Apple's OpenAL sample code does (MusicCube, CubePlayback.m). Notifications arrive on the main
// thread, which is also where SDL runs the game, so this doesn't race the game's own OpenAL calls.

#include "audiosession.hpp"

#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#include <OpenAL/alc.h>

#include <components/debug/debuglog.hpp>

namespace
{
    ALCcontext* gSuspendedContext = nullptr;

    void activate(const char* why)
    {
        NSError* error = nil;
        if (![AVAudioSession.sharedInstance setActive:YES error:&error])
            Log(Debug::Warning) << "Audio session: couldn't activate (" << why << "): "
                                << error.localizedDescription.UTF8String;
    }

    /// Puts OpenAL's context back after the session was reactivated; with no interruption pending, makes the
    /// current context current again, which Apple's OpenAL needs after the audio route changed.
    void resumeOpenAL()
    {
        ALCcontext* context = gSuspendedContext ? gSuspendedContext : alcGetCurrentContext();
        gSuspendedContext = nullptr;
        if (context)
        {
            alcMakeContextCurrent(context);
            alcProcessContext(context);
        }
    }
}

void TVOS::startAudioSession()
{
    AVAudioSession* session = AVAudioSession.sharedInstance;
    NSError* error = nil;
    // Ambient: game sound that mixes with other audio rather than taking it over, and isn't stopped by it
    if (![session setCategory:AVAudioSessionCategoryAmbient error:&error])
        Log(Debug::Warning) << "Audio session: couldn't set the category: " << error.localizedDescription.UTF8String;
    activate("start");

    NSNotificationCenter* center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:AVAudioSessionInterruptionNotification object:session queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification* note) {
                        const auto type = static_cast<AVAudioSessionInterruptionType>(
                            [note.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue]);
                        if (type == AVAudioSessionInterruptionTypeBegan)
                        {
                            Log(Debug::Info) << "Audio session: interrupted";
                            if (ALCcontext* context = alcGetCurrentContext())
                            {
                                gSuspendedContext = context;
                                alcMakeContextCurrent(nullptr);
                            }
                        }
                        else
                        {
                            Log(Debug::Info) << "Audio session: interruption ended";
                            activate("after an interruption");
                            resumeOpenAL();
                        }
                    }];
    // back from the home screen or another app: a missed "ended" notification is common, so reactivate anyway
    [center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification*) {
                        activate("app active");
                        resumeOpenAL();
                    }];
    [center addObserverForName:AVAudioSessionRouteChangeNotification object:session queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification* note) {
                        Log(Debug::Info) << "Audio session: output changed (reason "
                                         << [note.userInfo[AVAudioSessionRouteChangeReasonKey] unsignedIntegerValue]
                                         << ")";
                        activate("output changed");
                        resumeOpenAL();
                    }];
    [center addObserverForName:AVAudioSessionMediaServicesWereResetNotification object:session
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification*) {
                        // the system's audio server restarted: OpenAL's device is gone and only a restart brings it
                        // back; log it so a silent session can be told apart from an interruption
                        Log(Debug::Warning) << "Audio session: the system's audio services were reset";
                        activate("media services reset");
                    }];
}
