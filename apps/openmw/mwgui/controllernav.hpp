#ifndef OPENMW_MWGUI_CONTROLLERNAV_H
#define OPENMW_MWGUI_CONTROLLERNAV_H

#include <functional>
#include <vector>

#include <SDL_events.h>

namespace MyGUI
{
    class Widget;
}

namespace MWGui
{
    // tvOS port: D-pad focus for windows that upstream leaves to the pointer (Options, Stats).
    // The D-pad moves to the nearest item on screen in that direction; the focused item gets a frame and the
    // pointer is moved onto it, so its hover look and tooltip show as with a mouse. A clicks it; left/right
    // change sliders and drop-down lists in place.
    class ControllerNavigator
    {
    public:
        // returns the items that can take focus, in any order
        using Collector = std::function<void(std::vector<MyGUI::Widget*>&)>;

        // owner: the window the frame belongs to (it hides and moves with it)
        ControllerNavigator(MyGUI::Widget* owner, Collector collect);
        ~ControllerNavigator();

        // true if the event was used
        bool onButton(const SDL_ControllerButtonEvent& arg);
        // focus the first item (top left) if nothing is focused
        void focusFirst();
        void clear();
        MyGUI::Widget* focused() const { return mFocused; }

        // the widget types the Options window can work with; for collectors
        static bool isInteractive(MyGUI::Widget* widget);
        static void collectInteractive(MyGUI::Widget* root, std::vector<MyGUI::Widget*>& out);
        static void collectTooltips(MyGUI::Widget* root, std::vector<MyGUI::Widget*>& out);

    private:
        void move(int dx, int dy);
        void setFocus(MyGUI::Widget* widget);
        bool adjust(int direction);
        void activate();
        void updateFrame();

        MyGUI::Widget* mOwner;
        Collector mCollect;
        MyGUI::Widget* mFocused = nullptr;
        MyGUI::Widget* mFrame = nullptr;
    };
}

#endif
