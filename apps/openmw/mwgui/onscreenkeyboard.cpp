#include "onscreenkeyboard.hpp"

#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <limits>

#include <MyGUI_Button.h>
#include <MyGUI_EditBox.h>
#include <MyGUI_Gui.h>
#include <MyGUI_InputManager.h>
#include <MyGUI_LayerManager.h>
#include <MyGUI_RenderManager.h>

#include <components/esm/refid.hpp>

#include "../mwbase/environment.hpp"
#include "../mwbase/windowmanager.hpp"

namespace MWGui
{
    namespace
    {
        // the bottom row's keys, by what they do
        const std::string sSpace = " ";
        const std::string sDelete = "\b";
        const std::string sShift = "\x0e";
        const std::string sDone = "\n";

        constexpr int sKeyWidth = 60;
        constexpr int sKeyHeight = 46;
        constexpr int sGap = 6;
        constexpr int sPadding = 18;
        constexpr int sColumns = 10;
    }

    OnScreenKeyboard::OnScreenKeyboard() = default;

    OnScreenKeyboard::~OnScreenKeyboard()
    {
        if (mRoot && MyGUI::Gui::getInstancePtr())
            MyGUI::Gui::getInstance().destroyWidget(mRoot);
    }

    void OnScreenKeyboard::build()
    {
        // a column of symbols on each side for the console (player->SetChameleon 100) and the Lua console's calls
        // and strings, one per row from the number row down to the Space row
        const std::vector<std::string> letters = { "1234567890", "qwertyuiop", "asdfghjkl'", "zxcvbnm,.-" };
        const std::string leftSymbols = "><()=";
        const std::string rightSymbols = "_\";:/";
        const int columns = sColumns + 2;
        const int width = 2 * sPadding + columns * sKeyWidth + (columns - 1) * sGap;
        const int rows = static_cast<int>(letters.size()) + 1;
        const int height = 2 * sPadding + rows * sKeyHeight + (rows - 1) * sGap;

        const MyGUI::IntSize view = MyGUI::RenderManager::getInstance().getViewSize();
        mRoot = MyGUI::Gui::getInstance().createWidget<MyGUI::Widget>("MW_Dialog",
            MyGUI::IntCoord((view.width - width) / 2, view.height - height - 40, width, height), MyGUI::Align::Default,
            "Popup");
        mRoot->setNeedKeyFocus(false);

        auto addKey = [&](int x, int y, int w, const std::string& lower, const std::string& upper,
                          const std::string& caption, std::vector<Key>& row) {
            MyGUI::Button* button = mRoot->createWidget<MyGUI::Button>(
                "MW_Button", MyGUI::IntCoord(x, y, w, sKeyHeight), MyGUI::Align::Default);
            button->setCaption(caption);
            button->setNeedKeyFocus(false);
            button->setNeedMouseFocus(false);
            row.push_back({ button, lower, upper });
        };
        auto addSymbol = [&](int x, int y, char c, std::vector<Key>& row) {
            const std::string symbol(1, c);
            addKey(x, y, sKeyWidth, symbol, symbol, symbol, row);
        };

        const int unit = sKeyWidth + sGap;
        const int rightX = sPadding + (columns - 1) * unit;
        int y = sPadding;
        for (size_t i = 0; i < letters.size(); ++i)
        {
            std::vector<Key> row;
            addSymbol(sPadding, y, leftSymbols[i], row);
            int x = sPadding + unit;
            for (char c : letters[i])
            {
                const std::string lower(1, c);
                const std::string upper(1, static_cast<char>(std::toupper(static_cast<unsigned char>(c))));
                addKey(x, y, sKeyWidth, lower, upper, lower, row);
                x += unit;
            }
            addSymbol(rightX, y, rightSymbols[i], row);
            mRows.push_back(std::move(row));
            y += sKeyHeight + sGap;
        }

        // Space takes up four keys, the rest two each, between the last two symbols
        std::vector<Key> bottom;
        addSymbol(sPadding, y, leftSymbols[letters.size()], bottom);
        int x = sPadding + unit;
        addKey(x, y, 4 * unit - sGap, sSpace, sSpace, "Space", bottom);
        x += 4 * unit;
        addKey(x, y, 2 * unit - sGap, sDelete, sDelete, "Delete", bottom);
        x += 2 * unit;
        addKey(x, y, 2 * unit - sGap, sShift, sShift, "Shift", bottom);
        x += 2 * unit;
        addKey(x, y, 2 * unit - sGap, sDone, sDone, "Done", bottom);
        addSymbol(rightX, y, rightSymbols[letters.size()], bottom);
        mRows.push_back(std::move(bottom));
    }

    void OnScreenKeyboard::open(MyGUI::EditBox* edit)
    {
        if (!edit || edit->getEditReadOnly())
        {
            close();
            return;
        }
        if (!mRoot)
            build();
        if (mEdit == edit && mRoot->getVisible())
            return;
        mEdit = edit;

        setUpperCase(edit->getOnlyText().empty());
        // something already typed (a save name): start on Done, so A keeps it (user, 2026-12-04); empty: start on Q
        if (edit->getOnlyText().empty())
            select(1, 1);
        else
            select(mRows.size() - 1, 4); // = Space Delete Shift [Done] /
        mRoot->setVisible(true);
        MyGUI::LayerManager::getInstance().upLayerItem(mRoot);
    }

    void OnScreenKeyboard::close()
    {
        mEdit = nullptr;
        if (mRoot)
            mRoot->setVisible(false);
    }

    bool OnScreenKeyboard::targetStillFocused() const
    {
        return mEdit && MyGUI::InputManager::getInstance().getKeyFocusWidget() == mEdit;
    }

    void OnScreenKeyboard::select(size_t row, size_t column)
    {
        mRows[mRow][mColumn].mButton->setStateSelected(false);
        mRow = row;
        mColumn = std::min(column, mRows[mRow].size() - 1);
        mRows[mRow][mColumn].mButton->setStateSelected(true);
    }

    void OnScreenKeyboard::moveSelection(int rows, int columns)
    {
        const int rowCount = static_cast<int>(mRows.size());
        if (rows != 0)
        {
            const size_t row = static_cast<size_t>((static_cast<int>(mRow) + rows + rowCount) % rowCount);
            // the key in the new row nearest the current one (rows mix wide and narrow keys)
            const MyGUI::IntCoord current = mRows[mRow][mColumn].mButton->getCoord();
            const int center = current.left + current.width / 2;
            size_t nearest = 0;
            int nearestDistance = std::numeric_limits<int>::max();
            for (size_t i = 0; i < mRows[row].size(); ++i)
            {
                const MyGUI::IntCoord coord = mRows[row][i].mButton->getCoord();
                const int distance = std::abs(coord.left + coord.width / 2 - center);
                if (distance < nearestDistance)
                {
                    nearest = i;
                    nearestDistance = distance;
                }
            }
            select(row, nearest);
        }
        if (columns != 0)
        {
            const int count = static_cast<int>(mRows[mRow].size());
            select(mRow, static_cast<size_t>((static_cast<int>(mColumn) + columns + count) % count));
        }
    }

    void OnScreenKeyboard::setUpperCase(bool upper)
    {
        mUpper = upper;
        for (std::vector<Key>& row : mRows)
            for (Key& key : row)
                if (key.mLower.size() == 1 && key.mLower != sSpace && key.mLower != sDelete && key.mLower != sShift
                    && key.mLower != sDone)
                    key.mButton->setCaption(mUpper ? key.mUpper : key.mLower);
    }

    void OnScreenKeyboard::type(const std::string& text)
    {
        MyGUI::UString current = mEdit->getOnlyText();
        if (mEdit->getMaxTextLength() > 0 && current.size() >= mEdit->getMaxTextLength())
            return;
        current.append(MyGUI::UString(text));
        mEdit->setOnlyText(current);
        mEdit->setTextCursor(current.size());
        mEdit->eventEditTextChange(mEdit);
        // like a phone keyboard: a capital to start, then lower case
        if (mUpper && text != sSpace)
            setUpperCase(false);
    }

    void OnScreenKeyboard::erase()
    {
        MyGUI::UString current = mEdit->getOnlyText();
        if (current.empty())
            return;
        current.erase(current.size() - 1);
        mEdit->setOnlyText(current);
        mEdit->setTextCursor(current.size());
        mEdit->eventEditTextChange(mEdit);
    }

    void OnScreenKeyboard::press()
    {
        const Key& key = mRows[mRow][mColumn];
        if (key.mLower == sDelete)
            erase();
        else if (key.mLower == sShift)
            setUpperCase(!mUpper);
        else if (key.mLower == sDone)
        {
            MyGUI::EditBox* edit = mEdit;
            close();
            edit->eventEditSelectAccept(edit);
        }
        else
            type(mUpper ? key.mUpper : key.mLower);
    }

    bool OnScreenKeyboard::onControllerButton(const SDL_ControllerButtonEvent& arg)
    {
        if (!isOpen())
            return false;
        if (!targetStillFocused())
        {
            close();
            return false;
        }

        MWBase::WindowManager* winMgr = MWBase::Environment::get().getWindowManager();
        switch (arg.button)
        {
            case SDL_CONTROLLER_BUTTON_DPAD_UP:
                moveSelection(-1, 0);
                break;
            case SDL_CONTROLLER_BUTTON_DPAD_DOWN:
                moveSelection(1, 0);
                break;
            case SDL_CONTROLLER_BUTTON_DPAD_LEFT:
                moveSelection(0, -1);
                break;
            case SDL_CONTROLLER_BUTTON_DPAD_RIGHT:
                moveSelection(0, 1);
                break;
            case SDL_CONTROLLER_BUTTON_A:
                winMgr->playSound(ESM::RefId::stringRefId("Menu Click"));
                press();
                break;
            case SDL_CONTROLLER_BUTTON_X:
                erase();
                break;
            case SDL_CONTROLLER_BUTTON_Y:
                setUpperCase(!mUpper);
                break;
            case SDL_CONTROLLER_BUTTON_START:
            {
                MyGUI::EditBox* edit = mEdit;
                close();
                edit->eventEditSelectAccept(edit);
                break;
            }
            case SDL_CONTROLLER_BUTTON_B:
                close();
                break;
            default:
                break;
        }
        // everything else is held back while typing
        return true;
    }
}
