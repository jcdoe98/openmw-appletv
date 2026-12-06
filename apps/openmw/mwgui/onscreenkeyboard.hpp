#ifndef OPENMW_MWGUI_ONSCREENKEYBOARD_H
#define OPENMW_MWGUI_ONSCREENKEYBOARD_H

#include <string>
#include <vector>

#include <SDL_events.h>

namespace MyGUI
{
    class Button;
    class EditBox;
    class Widget;
}

namespace MWGui
{
    /// A keyboard drawn by the game and worked with a controller, for platforms whose own on-screen keyboard
    /// takes over the screen (tvOS). It types straight into the edit box that has key focus:
    /// the d-pad moves, A types, X deletes, Y changes case, Start accepts the text and B closes the keyboard.
    class OnScreenKeyboard
    {
    public:
        OnScreenKeyboard();
        ~OnScreenKeyboard();

        void open(MyGUI::EditBox* edit);
        void close();
        bool isOpen() const { return mEdit != nullptr; }

        /// Handles a controller button while the keyboard is open; true if it was used
        bool onControllerButton(const SDL_ControllerButtonEvent& arg);

    private:
        struct Key
        {
            MyGUI::Button* mButton;
            std::string mLower;
            std::string mUpper;
        };

        void build();
        void moveSelection(int rows, int columns);
        void select(size_t row, size_t column);
        void press();
        void type(const std::string& text);
        void erase();
        void setUpperCase(bool upper);
        bool targetStillFocused() const;

        MyGUI::Widget* mRoot = nullptr;
        std::vector<std::vector<Key>> mRows;
        size_t mRow = 1;
        size_t mColumn = 0;
        bool mUpper = false;
        MyGUI::EditBox* mEdit = nullptr;
    };
}

#endif
