#include "controllernav.hpp"

#include <algorithm>
#include <cmath>
#include <limits>

#include <MyGUI_Button.h>
#include <MyGUI_ComboBox.h>
#include <MyGUI_EditBox.h>
#include <MyGUI_Gui.h>
#include <MyGUI_InputManager.h>
#include <MyGUI_ListBox.h>
#include <MyGUI_ScrollBar.h>
#include <MyGUI_ScrollView.h>
#include <MyGUI_TabControl.h>

#include "../mwbase/environment.hpp"
#include "../mwbase/inputmanager.hpp"
#include "../mwbase/windowmanager.hpp"

#include <components/esm/refid.hpp>

namespace MWGui
{
    namespace
    {
        // a widget that's part of another control (the arrows of a slider, the button of a drop-down list,
        // the scroll bar of a list) isn't an item of its own
        bool isPartOfControl(MyGUI::Widget* widget)
        {
            for (MyGUI::Widget* p = widget->getParent(); p != nullptr; p = p->getParent())
            {
                if (p->castType<MyGUI::ScrollBar>(false) || p->castType<MyGUI::ComboBox>(false)
                    || p->castType<MyGUI::EditBox>(false))
                    return true;
            }
            return false;
        }

        bool insideList(MyGUI::Widget* widget)
        {
            for (MyGUI::Widget* p = widget->getParent(); p != nullptr; p = p->getParent())
                if (p->castType<MyGUI::ListBox>(false) || p->castType<MyGUI::ScrollView>(false))
                    return true;
            return false;
        }

        bool usable(MyGUI::Widget* widget)
        {
            return widget->getInheritedVisible() && widget->getInheritedEnabled() && widget->getWidth() > 2
                && widget->getHeight() > 2;
        }

        MyGUI::ScrollView* scrollParent(MyGUI::Widget* widget)
        {
            for (MyGUI::Widget* p = widget->getParent(); p != nullptr; p = p->getParent())
                if (auto* sv = p->castType<MyGUI::ScrollView>(false))
                    return sv;
            return nullptr;
        }

        void playClick()
        {
            MWBase::Environment::get().getWindowManager()->playSound(ESM::RefId::stringRefId("Menu Click"));
        }
    }

    ControllerNavigator::ControllerNavigator(MyGUI::Widget* owner, Collector collect)
        : mOwner(owner)
        , mCollect(std::move(collect))
    {
    }

    ControllerNavigator::~ControllerNavigator() = default; // the frame is the owner window's child

    bool ControllerNavigator::isInteractive(MyGUI::Widget* widget)
    {
        if (widget->castType<MyGUI::ComboBox>(false))
            return true;
        if (widget->castType<MyGUI::ScrollBar>(false))
            return !insideList(widget) && !isPartOfControl(widget);
        if (widget->castType<MyGUI::Button>(false))
            return !isPartOfControl(widget);
        return false;
    }

    void ControllerNavigator::collectInteractive(MyGUI::Widget* root, std::vector<MyGUI::Widget*>& out)
    {
        if (!root || !root->getInheritedVisible())
            return;
        for (size_t i = 0; i < root->getChildCount(); ++i)
        {
            MyGUI::Widget* child = root->getChildAt(i);
            if (!child->getInheritedVisible())
                continue;
            if (isInteractive(child) && usable(child))
                out.push_back(child);
            // a drop-down list or slider is one item: don't look inside
            if (!child->castType<MyGUI::ComboBox>(false) && !child->castType<MyGUI::ScrollBar>(false))
                collectInteractive(child, out);
        }
    }

    void ControllerNavigator::collectTooltips(MyGUI::Widget* root, std::vector<MyGUI::Widget*>& out)
    {
        if (!root || !root->getInheritedVisible())
            return;
        for (size_t i = 0; i < root->getChildCount(); ++i)
        {
            MyGUI::Widget* child = root->getChildAt(i);
            if (!child->getInheritedVisible())
                continue;
            if (!child->getUserString("ToolTipType").empty() && usable(child))
                out.push_back(child);
            else
                collectTooltips(child, out);
        }
    }

    void ControllerNavigator::clear()
    {
        mFocused = nullptr;
        if (mFrame)
            mFrame->setVisible(false);
    }

    void ControllerNavigator::focusFirst()
    {
        std::vector<MyGUI::Widget*> items;
        mCollect(items);
        if (std::find(items.begin(), items.end(), mFocused) != items.end())
        {
            setFocus(mFocused);
            return;
        }
        mFocused = nullptr;
        MyGUI::Widget* best = nullptr;
        for (MyGUI::Widget* w : items)
        {
            const MyGUI::IntCoord c = w->getAbsoluteCoord();
            if (!best || c.top < best->getAbsoluteTop() - 4
                || (std::abs(c.top - best->getAbsoluteTop()) <= 4 && c.left < best->getAbsoluteLeft()))
                best = w;
        }
        if (best)
            setFocus(best);
        else
            clear();
    }

    bool ControllerNavigator::onButton(const SDL_ControllerButtonEvent& arg)
    {
        // the items may have changed (another tab, a rebuilt list): forget a focus that's gone
        std::vector<MyGUI::Widget*> items;
        mCollect(items);
        if (std::find(items.begin(), items.end(), mFocused) == items.end())
        {
            clear();
            if (arg.button == SDL_CONTROLLER_BUTTON_DPAD_UP || arg.button == SDL_CONTROLLER_BUTTON_DPAD_DOWN
                || arg.button == SDL_CONTROLLER_BUTTON_DPAD_LEFT || arg.button == SDL_CONTROLLER_BUTTON_DPAD_RIGHT)
            {
                focusFirst();
                return mFocused != nullptr;
            }
            return false;
        }

        switch (arg.button)
        {
            case SDL_CONTROLLER_BUTTON_DPAD_UP:
                move(0, -1);
                return true;
            case SDL_CONTROLLER_BUTTON_DPAD_DOWN:
                move(0, 1);
                return true;
            case SDL_CONTROLLER_BUTTON_DPAD_LEFT:
                if (!adjust(-1))
                    move(-1, 0);
                return true;
            case SDL_CONTROLLER_BUTTON_DPAD_RIGHT:
                if (!adjust(1))
                    move(1, 0);
                return true;
            case SDL_CONTROLLER_BUTTON_A:
                activate();
                return true;
            default:
                return false;
        }
    }

    void ControllerNavigator::move(int dx, int dy)
    {
        std::vector<MyGUI::Widget*> items;
        mCollect(items);
        const MyGUI::IntCoord from = mFocused->getAbsoluteCoord();
        const float fx = from.left + from.width / 2.f;
        const float fy = from.top + from.height / 2.f;

        MyGUI::Widget* best = nullptr;
        float bestScore = std::numeric_limits<float>::max();
        for (MyGUI::Widget* w : items)
        {
            if (w == mFocused)
                continue;
            const MyGUI::IntCoord c = w->getAbsoluteCoord();
            const float cx = c.left + c.width / 2.f;
            const float cy = c.top + c.height / 2.f;
            float along, across;
            if (dy != 0)
            {
                along = (cy - fy) * dy;
                // horizontal gap between the two (0 when they overlap side to side)
                across = static_cast<float>(
                    std::max(0, std::max(c.left, from.left) - std::min(c.left + c.width, from.left + from.width)));
            }
            else
            {
                along = (cx - fx) * dx;
                across = static_cast<float>(
                    std::max(0, std::max(c.top, from.top) - std::min(c.top + c.height, from.top + from.height)));
            }
            if (along <= 4)
                continue;
            const float score = along + across * 3;
            if (score < bestScore)
            {
                bestScore = score;
                best = w;
            }
        }
        if (best)
        {
            setFocus(best);
            playClick();
        }
    }

    bool ControllerNavigator::adjust(int direction)
    {
        if (auto* bar = mFocused->castType<MyGUI::ScrollBar>(false))
        {
            const size_t range = bar->getScrollRange();
            if (range < 2)
                return true;
            const size_t step = std::max<size_t>(1, (range - 1) / 20);
            const size_t pos = bar->getScrollPosition();
            size_t next = pos;
            if (direction < 0)
                next = pos > step ? pos - step : 0;
            else
                next = std::min(range - 1, pos + step);
            if (next != pos)
            {
                bar->setScrollPosition(next);
                bar->eventScrollChangePosition(bar, next);
            }
            return true;
        }
        if (auto* combo = mFocused->castType<MyGUI::ComboBox>(false))
        {
            const size_t count = combo->getItemCount();
            if (count == 0)
                return true;
            size_t index = combo->getIndexSelected();
            if (index == MyGUI::ITEM_NONE)
                index = 0;
            else if (direction < 0)
                index = index > 0 ? index - 1 : 0;
            else
                index = std::min(count - 1, index + 1);
            if (index != combo->getIndexSelected())
            {
                combo->setIndexSelected(index);
                combo->eventComboChangePosition(combo, index);
                playClick();
            }
            return true;
        }
        return false;
    }

    void ControllerNavigator::activate()
    {
        if (mFocused->castType<MyGUI::ScrollBar>(false))
            return;
        if (auto* combo = mFocused->castType<MyGUI::ComboBox>(false))
        {
            // A steps through the choices, wrapping round
            const size_t count = combo->getItemCount();
            if (count == 0)
                return;
            size_t index = combo->getIndexSelected();
            index = (index == MyGUI::ITEM_NONE || index + 1 >= count) ? 0 : index + 1;
            combo->setIndexSelected(index);
            combo->eventComboChangePosition(combo, index);
            playClick();
            return;
        }
        // click it like the mouse would, so every kind of button (and Lua widget) does what it does
        const MyGUI::IntCoord c = mFocused->getAbsoluteCoord();
        const int x = c.left + c.width / 2;
        const int y = c.top + c.height / 2;
        MyGUI::InputManager& input = MyGUI::InputManager::getInstance();
        input.injectMouseMove(x, y, 0);
        input.injectMousePress(x, y, MyGUI::MouseButton::Left);
        input.injectMouseRelease(x, y, MyGUI::MouseButton::Left);
        // the click may have rebuilt the window (tab switch): put the frame back on whatever has the focus now
        focusFirst();
    }

    void ControllerNavigator::setFocus(MyGUI::Widget* widget)
    {
        mFocused = widget;

        // keep it in view inside a scrolled list
        if (MyGUI::ScrollView* sv = scrollParent(widget))
        {
            const MyGUI::IntCoord view = sv->getAbsoluteCoord();
            const MyGUI::IntCoord c = widget->getAbsoluteCoord();
            MyGUI::IntPoint offset = sv->getViewOffset();
            if (c.top < view.top)
                offset.top += view.top - c.top + 4;
            else if (c.top + c.height > view.top + view.height)
                offset.top -= (c.top + c.height) - (view.top + view.height) + 4;
            offset.top = std::min(0, offset.top);
            sv->setViewOffset(offset);
        }

        // hover look and tooltip, as with a mouse
        const MyGUI::IntCoord c = widget->getAbsoluteCoord();
        MWBase::WindowManager* winMgr = MWBase::Environment::get().getWindowManager();
        winMgr->setCursorVisible(false);
        winMgr->setControllerTooltipVisible(!widget->getUserString("ToolTipType").empty());
        MWBase::Environment::get().getInputManager()->warpMouseToWidget(widget);
        MyGUI::InputManager::getInstance().injectMouseMove(c.left + c.width / 2, c.top + c.height / 4, 0);
        updateFrame();
    }

    void ControllerNavigator::updateFrame()
    {
        if (!mFrame)
        {
            // a bright 2-pixel frame (the game's own box borders are too faint to see from the couch)
            mFrame = mOwner->createWidget<MyGUI::Widget>("", MyGUI::IntCoord(0, 0, 20, 20), MyGUI::Align::Default);
            mFrame->setNeedMouseFocus(false);
            const MyGUI::Colour gold(0.96f, 0.82f, 0.45f);
            const std::pair<MyGUI::IntCoord, MyGUI::Align> sides[] = {
                { { 0, 0, 20, 2 }, MyGUI::Align::Top | MyGUI::Align::HStretch },
                { { 0, 18, 20, 2 }, MyGUI::Align::Bottom | MyGUI::Align::HStretch },
                { { 0, 0, 2, 20 }, MyGUI::Align::Left | MyGUI::Align::VStretch },
                { { 18, 0, 2, 20 }, MyGUI::Align::Right | MyGUI::Align::VStretch },
            };
            for (const auto& [coord, align] : sides)
            {
                MyGUI::Widget* side = mFrame->createWidget<MyGUI::Widget>("DialogBG", coord, align);
                side->setColour(gold);
                side->setAlpha(1.f);
                side->setNeedMouseFocus(false);
            }
        }
        const MyGUI::IntCoord c = mFocused->getAbsoluteCoord();
        const MyGUI::IntPoint origin = mFrame->getParent() ? mFrame->getParent()->getAbsolutePosition() : MyGUI::IntPoint();
        mFrame->setCoord(c.left - origin.left - 3, c.top - origin.top - 3, c.width + 6, c.height + 6);
        mFrame->setVisible(true);
    }
}
