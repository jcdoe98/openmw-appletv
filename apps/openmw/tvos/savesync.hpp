#ifndef OPENMW_APPS_OPENMW_TVOS_SAVESYNC_H
#define OPENMW_APPS_OPENMW_TVOS_SAVESYNC_H

#include <string>

namespace TVOS
{
    /// Keeps `folder` in step with the save server's copy for `game`: brings both sides together now (if the server
    /// answers within a few seconds), then uploads changes from a background thread. Without a server it does
    /// nothing until one turns up. tvOS may clear the folder, since it lives in the cache: the server keeps it.
    void startSaveSync(const std::string& game, const std::string& folder);
}

#endif
