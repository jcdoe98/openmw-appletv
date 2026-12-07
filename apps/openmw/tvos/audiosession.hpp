#ifndef OPENMW_APPS_OPENMW_TVOS_AUDIOSESSION_H
#define OPENMW_APPS_OPENMW_TVOS_AUDIOSESSION_H

namespace TVOS
{
    /// Sets up the app's audio session (category Ambient) and activates it before OpenAL starts, then keeps it
    /// working: tvOS interrupts an app's session (Siri, another app's audio, AirPlay, the TV or receiver switching
    /// inputs), and Apple's OpenAL stays silent until the app reactivates it. Without this, every sound effect
    /// failed with "AL error Unknown Internal Error" for whole sessions (2026-12-03, 2026-12-06).
    void startAudioSession();
}

#endif
