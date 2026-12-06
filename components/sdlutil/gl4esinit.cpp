// EGL does not work reliably for feature detection.
// Instead, we initialize gl4es manually.
#ifdef OPENMW_GL4ES_MANUAL_INIT
#include "gl4esinit.h"

// For glHint
#include <GL/gl.h>

#include <SDL_syswm.h>

extern "C"
{

#include <gl4es/gl4eshint.h>
#include <gl4es/gl4esinit.h>

    static SDL_Window* gWindow;

    void openmw_gl4es_GetMainFBSize(int* width, int* height)
    {
        SDL_GetWindowSize(gWindow, width, height);
    }

    void openmw_gl4es_init(SDL_Window* window)
    {
        gWindow = window;
        set_getprocaddress(SDL_GL_GetProcAddress);
        set_getmainfbsize(openmw_gl4es_GetMainFBSize);
        initialize_gl4es();

#ifdef SDL_VIDEO_DRIVER_UIKIT
        // On iOS and tvOS the screen is SDL's own framebuffer object, not framebuffer 0
        SDL_SysWMinfo info;
        SDL_VERSION(&info.version);
        if (SDL_GetWindowWMInfo(window, &info) && info.subsystem == SDL_SYSWM_UIKIT)
        {
            set_screen_fbo(info.info.uikit.framebuffer);
            set_screen_renderbuffer(info.info.uikit.colorbuffer);
        }
#endif

        // merge glBegin/glEnd in beams and console
        glHint(GL_BEGINEND_HINT_GL4ES, 1);
        // dxt unpacked to 16-bit looks ugly
        glHint(GL_AVOID16BITS_HINT_GL4ES, 1);
    }

    void openmw_gl4es_before_swap()
    {
#ifdef SDL_VIDEO_DRIVER_UIKIT
        // UIKit presents whichever renderbuffer is bound
        bind_screen_renderbuffer();
#endif
    }

} // extern "C"

#endif // OPENMW_GL4ES_MANUAL_INIT
