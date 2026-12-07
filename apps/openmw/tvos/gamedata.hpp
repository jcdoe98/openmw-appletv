#ifndef OPENMW_APPS_OPENMW_TVOS_GAMEDATA_H
#define OPENMW_APPS_OPENMW_TVOS_GAMEDATA_H

#include <string>

namespace TVOS
{
    /// Whether this build carries the game's data files itself (the personal build) or gets them from the
    /// player's game server (the shareable build).
    bool hasBundledGameData();

    /// Shareable build: makes sure the game's data files are in `folder`, downloading what's missing from the game
    /// server (propylon.py, found by Bonjour) while a status screen shows what's happening and what to do if
    /// something's missing. Returns once everything is here; then writes `userConfig` (the user openmw.cfg) with the
    /// data folder and the content files found (Morrowind, plus Tribunal and Bloodmoon if they're there).
    void ensureGameData(const std::string& game, const std::string& folder, const std::string& userConfig);
}

#endif
