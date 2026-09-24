#include "coords.hpp"
#include <hyprland/src/Compositor.hpp>
#include <hyprland/src/config/ConfigValue.hpp>
#include <hyprland/src/config/shared/workspace/WorkspaceRuleManager.hpp>
#include <hyprland/src/debug/log/Logger.hpp>
#include <hyprland/src/desktop/Workspace.hpp>
#include <hyprland/src/desktop/state/FocusState.hpp>
#include <hyprland/src/desktop/state/ViewState.hpp>
#include <hyprland/src/desktop/state/WindowState.hpp>
#include <hyprland/src/desktop/view/LayerSurface.hpp>
#include <hyprland/src/desktop/view/Window.hpp>
#include <hyprland/src/managers/SeatManager.hpp>
#include <hyprland/src/managers/SessionLockManager.hpp>
#include <hyprland/src/managers/eventLoop/EventLoopManager.hpp>
#include <hyprland/src/managers/eventLoop/EventLoopTimer.hpp>
#include <hyprland/src/event/EventBus.hpp>
#include <hyprland/src/devices/IPointer.hpp>
#include <hyprland/src/output/Monitor.hpp>
#include <hyprland/src/state/MonitorState.hpp>
#include <hyprland/src/state/MonitorQuery.hpp>
#include <hyprland/src/state/WorkspaceState.hpp>
#include <hyprland/src/state/WorkspaceQuery.hpp>
#include <hyprland/src/state/WorkspacePlacementController.hpp>
#include <hyprland/src/desktop/state/GlobalWindowController.hpp>
#include <hyprland/src/layout/LayoutManager.hpp>
#include <hyprland/src/managers/KeybindManager.hpp>
#include <hyprland/src/managers/input/InputManager.hpp>
#include <hyprland/src/plugins/HookSystem.hpp>
#include <hyprland/src/plugins/PluginAPI.hpp>
#include <hyprland/protocols/wlr-layer-shell-unstable-v1.hpp>
#include <lua.hpp>
#include <format>
#include <set>

#include <algorithm>
#include <array>
#include <charconv>
#include <optional>
#include <sstream>
#include <string>
#include <vector>

static HANDLE              g_handle               = nullptr;
static CHyprSignalListener g_workspaceActiveHook;
static CHyprSignalListener g_monitorFocusedHook;
static CHyprSignalListener g_monitorDestroyedHook;
static CHyprSignalListener g_workspaceMoveHook;
static CHyprSignalListener g_monitorPreRemovedHook;
static CHyprSignalListener g_monitorAddedHook;
static CHyprSignalListener g_monitorRemovedHook;
static bool               g_internalSync         = false;
static std::string         g_lastFocusedMonitor   = "DP-1";
static CFunctionHook*      g_mouseBindHook        = nullptr;
// Window whose Super+drag was cut short by a key press while the mouse
// button is still held (Hyprland ends any mouse bind on the first key event).
static PHLWINDOWREF        g_interruptedDrag;
static int                 g_hookCalls = 0, g_hookCaptures = 0;
static CHyprSignalListener g_mouseButtonHook;
static std::set<uint32_t>  g_heldButtons; // свои: InputManager::hasHeldButtons() сбрасывается при endDragTarget (0.56)

namespace {
    // Desks live on an unbounded 3D grid, home is (0, 0, 0); see coords.hpp for how a desk
    // and a monitor make a workspace id. Keep in sync with HyprlandData.qml,
    // custom/desk_coords.lua and the workspace rules in custom/general.lua.
    struct SyncedMonitor {
        const char* name;
        int         index; // in the high bits of the workspace id
    };

    constexpr std::array<SyncedMonitor, 4> SYNC_SET{{
        {"DP-1", 0},
        {"HDMI-A-1", 1},
        {"moonlight", 2},
        {"eDP-1", 3}, // built-in laptop panel (Asahi MacBook)
    }};
    constexpr int MONITOR_COUNT = static_cast<int>(SYNC_SET.size());

    // Position in the grid, shared by every synced monitor.
    using Slot = coords::Desk;

    // Slot of the last successful sync: where every synced monitor is supposed to be.
    std::optional<Slot> g_currentSlot;

    struct SyncGuard {
        SyncGuard() {
            g_internalSync = true;
        }
        ~SyncGuard() {
            g_internalSync = false;
        }
    };

    SDispatchResult ok() {
        return {};
    }

    SDispatchResult fail(const std::string& error) {
        return {.passEvent = false, .success = false, .error = error};
    }

    PHLMONITOR monitorByName(const std::string& name) {
        return State::monitorState()->query().name(name).run();
    }

    bool mouseButtonsHeld() {
        return !g_heldButtons.empty();
    }

    void onMouseButton(const IPointer::SButtonEvent& e, Event::SCallbackInfo&) {
        if (e.state == WL_POINTER_BUTTON_STATE_PRESSED)
            g_heldButtons.insert(e.button);
        else {
            g_heldButtons.erase(e.button);
            if (g_heldButtons.empty())
                g_interruptedDrag.reset();
        }
    }

    // If the user was dragging a window with the mouse when the switch
    // keybind fired, take that window along to the newly active workspace.
    // Keeps the record while the button stays held so repeated switches
    // keep carrying the same window.
    void carryInterruptedDrag(const PHLWORKSPACE& workspace) {
        const auto window = g_interruptedDrag.lock();
        if (!window)
            return;

        if (!mouseButtonsHeld() || !Desktop::View::validMapped(window) || window->m_pinned) {
            g_interruptedDrag.reset();
            return;
        }

        if (!workspace || window->m_workspace == workspace)
            return;

        Desktop::globalWindowController()->moveWindowToWorkspace(window, workspace);
        Desktop::focusState()->fullWindowFocus(window, Desktop::FOCUS_REASON_KEYBIND);
    }

    // Index of a synced monitor, -1 for any other output.
    int indexForMonitor(const PHLMONITOR& monitor) {
        if (!monitor)
            return -1;
        for (const auto& entry : SYNC_SET) {
            if (monitor->m_name == entry.name)
                return entry.index;
        }
        return -1;
    }

    bool isGridWorkspace(const WORKSPACEID id) {
        return coords::decode(id, MONITOR_COUNT).has_value();
    }

    WORKSPACEID workspaceIdFor(const Slot slot, const int index) {
        return static_cast<WORKSPACEID>(coords::encode(index, slot));
    }

    // The desk of a workspace, if it is a grid workspace of the monitor with that index.
    std::optional<Slot> slotOfWorkspaceOn(const WORKSPACEID id, const int index) {
        const auto decoded = coords::decode(id, MONITOR_COUNT);
        if (index < 0 || !decoded || decoded->monitor != index)
            return std::nullopt;
        return decoded->desk;
    }

    std::optional<Slot> slotOfWorkspace(const WORKSPACEID id) {
        if (const auto decoded = coords::decode(id, MONITOR_COUNT); decoded)
            return decoded->desk;
        return std::nullopt;
    }

    PHLMONITOR currentMonitor() {
        if (!g_lastFocusedMonitor.empty()) {
            if (const auto byName = monitorByName(g_lastFocusedMonitor); byName)
                return byName;
        }

        if (g_pCompositor) {
            if (const auto byCursor = State::monitorState()->query().vec(g_pInputManager->getMouseCoordsInternal()).run(); byCursor)
                return byCursor;

            const auto& mons = State::monitorState()->monitors();
            if (!mons.empty())
                return mons.front();
        }

        return nullptr;
    }

    Slot chooseSlot() {
        // Only a synced monitor tells the slot: an output outside the set (the fallback
        // output, a nested session) can show any workspace the rules bind elsewhere.
        if (const auto current = currentMonitor(); current && indexForMonitor(current) >= 0) {
            if (const auto slot = slotOfWorkspace(current->activeWorkspaceID()); slot)
                return *slot;
        }

        if (g_currentSlot)
            return *g_currentSlot;

        for (const auto& entry : SYNC_SET) {
            if (const auto monitor = monitorByName(entry.name); monitor) {
                if (const auto slot = slotOfWorkspaceOn(monitor->activeWorkspaceID(), entry.index); slot)
                    return *slot;
            }
        }

        return {}; // home
    }

    PHLWORKSPACE ensureWorkspaceOnMonitor(const PHLMONITOR& monitor, const WORKSPACEID id) {
        if (!monitor || !g_pCompositor)
            return nullptr;

        auto workspace = State::workspaceState()->query().id(id).run();
        if (!workspace)
            workspace = State::workspaceState()->create(id, monitor->m_id, "", true);
        if (!workspace)
            return nullptr;

        const auto workspaceMonitor = workspace->m_monitor.lock();
        if (!workspaceMonitor || workspaceMonitor->m_id != monitor->m_id)
            State::workspacePlacementController()->moveWorkspaceToMonitor(workspace, monitor, true);

        return workspace;
    }

    bool applySlot(const Slot slot) {
        if (!coords::inRange(slot))
            return false;

        const auto focused = currentMonitor();
        if (!focused)
            return false;

        struct Pending {
            PHLMONITOR   monitor;
            PHLWORKSPACE workspace;
            bool         isFocused;
        };

        // Guard the whole sync operation, not just changeWorkspace().
        // ensureWorkspaceOnMonitor() may emit workspace.active via
        // moveWorkspaceToMonitor(), which would otherwise recurse back into
        // onWorkspaceActive() and crash Hyprland.
        SyncGuard guard;

        std::vector<Pending> pending;
        pending.reserve(SYNC_SET.size());

        for (const auto& entry : SYNC_SET) {
            const auto monitor = monitorByName(entry.name);
            if (!monitor || !monitor->m_enabled)
                continue;
            const auto workspace = ensureWorkspaceOnMonitor(monitor, workspaceIdFor(slot, entry.index));
            if (!workspace)
                return false;
            pending.push_back({monitor, workspace, monitor->m_name == focused->m_name});
        }

        if (pending.empty())
            return false;

        // The focused monitor may sit outside the sync set (the headless
        // "moonlight" output, e.g. after a Moonlight stream or a window there
        // grabbing focus). Every entry would then be switched with noFocus and
        // keyboard focus would stay on the previous workspace's window until
        // the mouse moved. Promote the first synced monitor instead so exactly
        // one changeWorkspace() hands out focus.
        if (std::none_of(pending.begin(), pending.end(), [](const Pending& p) { return p.isFocused; }))
            pending.front().isFocused = true;

        // Apply non-focused monitors first with noFocus so they never steal
        // keyboard focus, then the focused one last with noFocus=false so it
        // hands focus to its last-focused window. noMouseMove stays true on
        // every monitor: no cursor warp, no simulated mouse movement (which is
        // what used to make focus appear only after the mouse was nudged).
        for (const auto& p : pending) {
            if (p.isFocused)
                continue;
            p.monitor->changeWorkspace(p.workspace, false, true, true);
        }
        for (const auto& p : pending) {
            if (!p.isFocused)
                continue;
            p.monitor->changeWorkspace(p.workspace, false, true, false);
            carryInterruptedDrag(p.workspace);
        }

        g_currentSlot = slot;
        return true;
    }

    // Where a switch or a move goes, from the current desk:
    //   xrel N, yrel N, zrel N   N desks along that axis (x right, y down, z towards the viewer)
    //   rel N                    the same as xrel N
    //   znum Z                   the layer z, same x and y
    //   at X Y Z                 that desk
    //   num N                    cell N (1..200) of the 20 x 10 sheet the grid used to be, on the
    //                            current layer: the row of home is cells 1..20, home is cell 11.
    //                            Kept for the Super+1..0 binds, which go where they always went.
    // The grid has no edges to wrap around or stop at; only the range of the coordinates
    // themselves (-256..255) ends it, and a step beyond that is refused.
    Slot parseArgs(const std::string& args, const Slot current) {
        std::istringstream iss(args);
        std::string        modeString;
        int                value = 0;

        iss >> modeString >> value;
        if (!iss)
            throw std::runtime_error("expected '<xrel|yrel|zrel|rel|znum|num> <value>' or 'at <x> <y> <z>'");

        Slot target = current;
        if (modeString == "xrel" || modeString == "rel")
            target.x += value;
        else if (modeString == "yrel")
            target.y += value;
        else if (modeString == "zrel")
            target.z += value;
        else if (modeString == "znum")
            target.z = value;
        else if (modeString == "at") {
            target.x = value;
            iss >> target.y >> target.z;
            if (!iss)
                throw std::runtime_error("expected 'at <x> <y> <z>'");
        } else if (modeString == "num") {
            const auto desk = coords::fromLegacyCell(value, current.z);
            if (!desk)
                throw std::runtime_error("cell out of range (1..200)");
            target = *desk;
        } else
            throw std::runtime_error("mode must be 'xrel', 'yrel', 'zrel', 'rel', 'znum', 'at' or 'num'");

        if (!coords::inRange(target))
            throw std::runtime_error("that is beyond the coordinate range (-256..255)");
        return target;
    }

    SDispatchResult dispatchSwitch(const std::string& args) {
        try {
            if (!applySlot(parseArgs(args, chooseSlot())))
                return fail("failed to switch synced workspaces");
            return ok();
        } catch (const std::exception& e) {
            return fail(e.what());
        }
    }

    SDispatchResult dispatchSync(const std::string&) {
        if (!applySlot(chooseSlot()))
            return fail("failed to resync workspaces");
        return ok();
    }

    SDispatchResult dispatchMove(const std::string& args) {
        try {
            const auto current = currentMonitor();
            if (!current)
                return fail("no focused monitor");

            const auto target = parseArgs(args, chooseSlot());
            const auto index = indexForMonitor(current);
            if (index < 0)
                return fail("focused monitor is outside sync set");

            if (!g_pKeybindManager)
                return fail("keybind manager is unavailable");

            const auto dispatcher = g_pKeybindManager->m_dispatchers.find("movetoworkspacesilent");
            if (dispatcher == g_pKeybindManager->m_dispatchers.end())
                return fail("movetoworkspacesilent dispatcher not found");

            return dispatcher->second(std::to_string(workspaceIdFor(target, index)));
        } catch (const std::exception& e) {
            return fail(e.what());
        }
    }

    // togglespecialworkspace with drag carry: the window whose Super+drag
    // was interrupted by this keybind follows into the special workspace
    // that just opened, or back onto the regular workspace when it closed.
    SDispatchResult dispatchToggleSpecial(const std::string& args) {
        if (!g_pKeybindManager)
            return fail("keybind manager is unavailable");

        const auto dispatcher = g_pKeybindManager->m_dispatchers.find("togglespecialworkspace");
        if (dispatcher == g_pKeybindManager->m_dispatchers.end())
            return fail("togglespecialworkspace dispatcher not found");

        const auto result = dispatcher->second(args);
        if (!result.success)
            return result;

        const auto monitor = Desktop::focusState()->monitor();
        if (!monitor)
            return result;

        const auto target = monitor->m_activeSpecialWorkspace ? monitor->m_activeSpecialWorkspace : monitor->m_activeWorkspace;
        carryInterruptedDrag(target);
        return result;
    }

    using ChangeMouseBindModeFn = SDispatchResult (*)(const eMouseBindMode);

    SDispatchResult hkChangeMouseBindMode(const eMouseBindMode mode) {
        ++g_hookCalls;
        if (mode != MBIND_INVALID) {
            g_interruptedDrag.reset();
        } else if (g_layoutManager) {
            const auto& drag   = g_layoutManager->dragController();
            const auto  target = drag->target();
            if (target && target->window() && drag->mode() == MBIND_MOVE && mouseButtonsHeld())
                g_interruptedDrag = target->window(), ++g_hookCaptures;
            else
                g_interruptedDrag.reset();
        }
        return reinterpret_cast<ChangeMouseBindModeFn>(g_mouseBindHook->m_original)(mode);
    }

    void installMouseBindHook(HANDLE handle) {
        for (const auto& match : HyprlandAPI::findFunctionsByName(handle, "changeMouseBindMode")) {
            if (!match.demangled.contains("CKeybindManager::changeMouseBindMode"))
                continue;
            g_mouseBindHook = HyprlandAPI::createFunctionHook(handle, match.address, reinterpret_cast<void*>(&hkChangeMouseBindMode));
            if (g_mouseBindHook && g_mouseBindHook->hook())
                return;
            if (g_mouseBindHook)
                HyprlandAPI::removeFunctionHook(handle, g_mouseBindHook);
            g_mouseBindHook = nullptr;
            break;
        }
        HyprlandAPI::addNotification(handle, "[hyprwssync] could not hook changeMouseBindMode; drag carry disabled", CHyprColor{1.0, 0.6, 0.2, 1.0}, 5000);
    }

    void onMonitorFocused(const PHLMONITOR& monitor) {
        if (monitor)
            g_lastFocusedMonitor = monitor->m_name;
    }

    // Synced monitors placed in the grid. The workspace Hyprland gives a connecting monitor is
    // its own pick (the first free id, or a workspace the rules bind to it, taken over from the
    // fallback output at login), and Hyprland activates it before monitor.added fires, so until
    // a monitor is placed its workspace changes must not drag the other monitors along.
    std::set<std::string> g_placed;


    std::optional<Slot> defaultSlotFor(const PHLMONITOR& monitor) {
        const auto  name = Config::workspaceRuleMgr()->getDefaultWorkspaceFor(*monitor);
        WORKSPACEID id   = 0;
        const auto [end, ec] = std::from_chars(name.data(), name.data() + name.size(), id);
        if (ec != std::errc{} || end != name.data() + name.size())
            return std::nullopt;
        return slotOfWorkspaceOn(id, indexForMonitor(monitor));
    }

    // A connecting synced monitor joins the current slot; the first one (login) opens its
    // default workspace rule. The slot is not read from the other monitors: connecting a
    // monitor can switch them too (see restoreSlot).
    void placeMonitor(const std::string& name) {
        if (g_placed.contains(name))
            return;
        const auto monitor = monitorByName(name);
        if (!monitor || !monitor->m_enabled)
            return;

        auto slot = g_currentSlot;
        if (!slot)
            slot = defaultSlotFor(monitor);
        if (!slot)
            slot = slotOfWorkspace(monitor->activeWorkspaceID());
        g_placed.insert(name);
        if (!slot)
            return;

        Log::logger->log(Log::DEBUG, "[hyprwssync] monitor {} placed at x={} y={} z={}", name, slot->x, slot->y, slot->z);
        applySlot(*slot);
    }

    // After the event that revealed the monitor, once Hyprland has finished connecting it.
    void schedulePlacement(const PHLMONITOR& monitor) {
        const std::string name = monitor->m_name;
        if (g_pEventLoopManager)
            g_pEventLoopManager->doLater([name] { placeMonitor(name); });
        else
            placeMonitor(name);
    }

    void onMonitorAdded(const PHLMONITOR& monitor) {
        if (monitor && indexForMonitor(monitor) >= 0 && !g_placed.contains(monitor->m_name))
            schedulePlacement(monitor);
    }

    void onMonitorGone(const PHLMONITOR& monitor) {
        if (monitor && g_placed.erase(monitor->m_name))
            Log::logger->log(Log::DEBUG, "[hyprwssync] monitor {} is leaving", monitor->m_name);
    }

    // When a monitor connects, Hyprland moves the workspaces the rules bind to a synced monitor
    // onto it (ensureWorkspacesOnAssignedMonitors) and, if such a workspace was shown on its
    // old monitor (the fallback output at login), switches the synced monitor to it without
    // workspace.active. Put placed monitors that left the current slot for another grid
    // workspace back; a named or special workspace the user opened is left alone.
    void restoreSlot() {
        if (!g_currentSlot)
            return;
        for (const auto& entry : SYNC_SET) {
            if (!g_placed.contains(entry.name))
                continue;
            const auto monitor = monitorByName(entry.name);
            if (!monitor || !isGridWorkspace(monitor->activeWorkspaceID()))
                continue;
            if (monitor->activeWorkspaceID() != workspaceIdFor(*g_currentSlot, entry.index)) {
                Log::logger->log(Log::DEBUG, "[hyprwssync] {} was switched to workspace {} behind the sync: restoring x={} y={} z={}", entry.name,
                                 monitor->activeWorkspaceID(), g_currentSlot->x, g_currentSlot->y, g_currentSlot->z);
                applySlot(*g_currentSlot);
                return;
            }
        }
    }

    void onWorkspaceMoveToMonitor(const PHLWORKSPACE&, const PHLMONITOR& monitor) {
        if (g_internalSync || !monitor || indexForMonitor(monitor) < 0)
            return;
        if (g_pEventLoopManager)
            g_pEventLoopManager->doLater([] { restoreSlot(); });
    }

    void onWorkspaceActive(const PHLWORKSPACE& workspace) {
        if (g_internalSync || !workspace)
            return;

        const auto monitor = workspace->m_monitor.lock();
        if (!monitor)
            return;

        // Outputs outside the sync set (the fallback output, a nested session) never lead the
        // sync, and a monitor that is not placed yet gets placed instead.
        if (indexForMonitor(monitor) < 0)
            return;
        if (!g_placed.contains(monitor->m_name)) {
            Log::logger->log(Log::DEBUG, "[hyprwssync] workspace {} on unplaced monitor {}: placing", workspace->m_id, monitor->m_name);
            schedulePlacement(monitor);
            return;
        }
        Log::logger->log(Log::DEBUG, "[hyprwssync] workspace {} active on {}: syncing", workspace->m_id, monitor->m_name);

        const auto slot = slotOfWorkspace(workspace->m_id);
        if (!slot)
            return;

        g_lastFocusedMonitor = monitor->m_name;
        applySlot(*slot);
    }

    // ---- Strict focus-follows-mouse ----
    // With follow_mouse = 1 Hyprland re-evaluates focus only when the pointer
    // actually moves (simulated movement is ignored once the mouse has been
    // idle for 0.5 s). Everything else that hands out focus picks a window
    // from history or from the layout: switching workspaces (last focused
    // window), toggling a special workspace, closing a window (layout
    // neighbour), an overview or launcher closing. Keyboard focus then sits on
    // one window while the cursor rests over another until the mouse is
    // nudged. After those events re-run the pointer hit test and focus the
    // window under the cursor.
    //
    // Left alone on purpose:
    //  - a newly opened window and explicit keyboard focus (movefocus,
    //    focuswindow, group tabs) keep focus until the pointer moves;
    //  - nothing under the cursor (empty workspace, bar or panel, outside the
    //    windows of an open special workspace): Hyprland's choice stays,
    //    a forced refocus there would drop keyboard focus altogether.
    namespace strict_focus {
        constexpr auto RETRY_INTERVAL = std::chrono::milliseconds(50);
        constexpr int  MAX_RETRIES    = 30; // layout animations settle well within 1.5 s

        enum class Outcome {
            Done,
            Retry,
        };

        bool                             g_enabled = true;
        bool                             g_queued  = false;
        int                              g_retries = 0;
        int                              g_applied = 0;
        UP<SEventLoopDoLaterLock>        g_later;
        SP<CEventLoopTimer>              g_retryTimer;
        std::vector<CHyprSignalListener> g_listeners;

        // Focus given to a new window or by the keyboard is honoured while the
        // pointer stays where it was right after that focus change.
        bool                    g_hold = false;
        std::optional<Vector2D> g_holdPos;

        bool layoutAnimating(const PHLMONITOR& monitor) {
            for (const auto& workspace : {monitor->m_activeWorkspace, monitor->m_activeSpecialWorkspace}) {
                if (workspace && workspace->m_renderOffset->isBeingAnimated())
                    return true;
            }

            for (const auto& w : Desktop::windowState()->windows()) {
                if (w->m_isMapped && w->m_monitor.lock() == monitor && (w->positionAnimation()->isBeingAnimated() || w->sizeAnimation()->isBeingAnimated()))
                    return true;
            }

            return false;
        }

        Outcome apply(bool ignoreAnimations) {
            static auto PFOLLOWMOUSE = CConfigValue<Config::INTEGER>("input:follow_mouse");
            if (*PFOLLOWMOUSE != 1)
                return Outcome::Done;

            // Lock screen, exclusive layers (overview, launcher), open popup
            // menus (a refocus would dismiss them), pointer constraints.
            if (g_pSessionLockManager->isSessionLocked() || !g_pInputManager->m_exclusiveLSes.empty() || g_pSeatManager->m_seatGrab || g_pInputManager->isConstrained())
                return Outcome::Done;

            if (mouseButtonsHeld() || g_layoutManager->dragController()->target())
                return Outcome::Done;

            const auto coords = g_pInputManager->getMouseCoordsInternal();

            if (g_hold) {
                if (!g_holdPos) {
                    g_holdPos = coords.floor();
                    return Outcome::Done;
                }
                if (*g_holdPos == coords.floor())
                    return Outcome::Done;
                g_hold = false;
            }

            const auto monitor = State::monitorState()->query().vec(coords).run();
            if (!monitor)
                return Outcome::Done;

            // Hit testing uses current (animated) geometry; wait for the layout to settle.
            if (!ignoreAnimations && layoutAnimating(monitor))
                return Outcome::Retry;

            Vector2D surfaceCoords;
            PHLLS    layer;
            for (const auto level : {ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY, ZWLR_LAYER_SHELL_V1_LAYER_TOP}) {
                if (Desktop::viewState()->hitTest().layerSurfaceAt(coords, &monitor->m_layerSurfaceLayers[level], &surfaceCoords, &layer))
                    return Outcome::Done;
            }

            const auto target = Desktop::viewState()->hitTest().windowAt(
                coords, Desktop::View::RESERVED_EXTENTS | Desktop::View::INPUT_EXTENTS | Desktop::View::ALLOW_FLOATING | Desktop::View::FOLLOW_MOUSE_CHECK);
            if (!target || target == Desktop::focusState()->window() || target->m_ruleApplicator->noFollowMouse().valueOrDefault())
                return Outcome::Done;

            const auto focused = Desktop::focusState()->window();
            Log::logger->log(Log::DEBUG, "[hyprwssync] strict focus: {} -> {} (under cursor)", focused ? focused->m_class : std::string{"-"}, target->m_class);
            g_pInputManager->refocus();
            ++g_applied;
            return Outcome::Done;
        }

        void tick() {
            g_queued = false;
            if (!g_enabled)
                return;

            // Past the retry budget decide on the current geometry anyway.
            if (apply(g_retries >= MAX_RETRIES) == Outcome::Retry) {
                ++g_retries;
                g_retryTimer->updateTimeout(RETRY_INTERVAL);
                return;
            }

            g_retries = 0;
        }

        void request() {
            if (!g_enabled || !g_pEventLoopManager || g_queued)
                return;

            g_queued  = true;
            g_retries = 0;
            g_later   = g_pEventLoopManager->doLaterLock([] { tick(); });
        }

        void onActive(const PHLWINDOW& window, Desktop::eFocusReason reason) {
            Log::logger->log(Log::DEBUG, "[hyprwssync] strict focus: active {} reason {} hold {}", window ? window->m_class : std::string{"-"}, static_cast<int>(reason), g_hold);
            switch (reason) {
                // Pointer-driven: already under the cursor.
                case Desktop::FOCUS_REASON_FFM:
                case Desktop::FOCUS_REASON_CLICK: return;

                case Desktop::FOCUS_REASON_NEW_WINDOW:
                case Desktop::FOCUS_REASON_KEYBIND:
                case Desktop::FOCUS_REASON_DISPATCH_FOCUSWINDOW:
                case Desktop::FOCUS_REASON_DISPATCH_MOVEWINDOWINTOGROUP:
                case Desktop::FOCUS_REASON_SWITCH_TO_WINDOW_SOFT:
                case Desktop::FOCUS_REASON_SWITCH_TO_WINDOW_HARD:
                case Desktop::FOCUS_REASON_GROUP_CURRENT_WINDOW_CHANGE:
                    if (window) {
                        g_hold = true;
                        g_holdPos.reset();
                        request();
                        return;
                    }
                    break;

                default: break;
            }

            // Workspace change, special toggle, unmap, activation, layout state:
            // supersedes any held explicit focus.
            g_hold = false;
            request();
        }

        void init() {
            g_retryTimer = makeShared<CEventLoopTimer>(std::nullopt, [](SP<CEventLoopTimer>, void*) { tick(); }, nullptr);
            g_pEventLoopManager->addTimer(g_retryTimer);

            auto& events = Event::bus()->m_events;
            g_listeners.push_back(events.window.active.listen(onActive));
            // Layout changes that can put another window under a resting cursor.
            g_listeners.push_back(events.window.close.listen([](const PHLWINDOW&) { request(); }));
            g_listeners.push_back(events.window.moveToWorkspace.listen([](const PHLWINDOW&, const PHLWORKSPACE&) { request(); }));
            g_listeners.push_back(events.window.floating.listen([](const PHLWINDOW&) { request(); }));
            g_listeners.push_back(events.window.fullscreen.listen([](const PHLWINDOW&) { request(); }));
            g_listeners.push_back(events.workspace.active.listen([](const PHLWORKSPACE&) { request(); }));
            g_listeners.push_back(events.workspace.specialActive.listen([](const PHLWORKSPACE&, const PHLMONITOR&) { request(); }));
            g_listeners.push_back(events.layer.closed.listen([](const PHLLS&) { request(); }));
            g_listeners.push_back(events.monitor.layoutChanged.listen([] { request(); }));
        }

        void exit() {
            g_listeners.clear();
            g_later.reset();
            if (g_retryTimer) {
                g_retryTimer->cancel();
                if (g_pEventLoopManager)
                    g_pEventLoopManager->removeTimer(g_retryTimer);
                g_retryTimer.reset();
            }
            g_queued  = false;
            g_retries = 0;
            g_hold    = false;
            g_holdPos.reset();
        }
    }
}

APICALL EXPORT std::string PLUGIN_API_VERSION() {
    return HYPRLAND_API_VERSION;
}

    // ---- Lua bridge: hl.plugin.hyprwssync.<fn>("args") -> same handlers as the dispatchers ----
    template <SDispatchResult (*FN)(const std::string&)>
    int luaCall(lua_State* L) {
        const char* raw  = lua_tolstring(L, 1, nullptr);
        const auto  res  = FN(raw ? std::string{raw} : std::string{});
        lua_pushboolean(L, res.success);
        if (res.success)
            return 1;
        lua_pushstring(L, res.error.c_str());
        return 2;
    }

int luaStatus(lua_State* L) {
    const auto w    = g_interruptedDrag.lock();
    const auto slot = chooseSlot();
    lua_pushstring(L, std::format("hook={} calls={} captures={} interrupted={} buttonsHeld={} strictFocus={} strictFocusApplied={} strictFocusHold={} x={} y={} z={}", g_mouseBindHook != nullptr,
                                  g_hookCalls, g_hookCaptures, w ? w->m_class : std::string{"-"}, mouseButtonsHeld(), strict_focus::g_enabled, strict_focus::g_applied,
                                  strict_focus::g_hold, slot.x, slot.y, slot.z)
                          .c_str());
    return 1;
}

// hl.plugin.hyprwssync.strict_focus("on" | "off") -> "on" | "off"; no argument just reports.
int luaStrictFocus(lua_State* L) {
    if (const char* raw = lua_tolstring(L, 1, nullptr); raw) {
        const std::string arg{raw};
        if (arg == "on")
            strict_focus::g_enabled = true;
        else if (arg == "off")
            strict_focus::g_enabled = false;
    }
    lua_pushstring(L, strict_focus::g_enabled ? "on" : "off");
    return 1;
}

APICALL EXPORT PLUGIN_DESCRIPTION_INFO PLUGIN_INIT(HANDLE handle) {
    g_handle = handle;

    const std::string serverHash = __hyprland_api_get_hash();
    const std::string clientHash = __hyprland_api_get_client_hash();
    if (serverHash != clientHash)
        throw std::runtime_error("hyprwssync version mismatch with running Hyprland");

    if (!HyprlandAPI::addDispatcherV2(handle, "hyprwssync:switch", dispatchSwitch))
        throw std::runtime_error("failed to register dispatcher hyprwssync:switch");
    if (!HyprlandAPI::addDispatcherV2(handle, "hyprwssync:move", dispatchMove))
        throw std::runtime_error("failed to register dispatcher hyprwssync:move");
    if (!HyprlandAPI::addDispatcherV2(handle, "hyprwssync:sync", dispatchSync))
        throw std::runtime_error("failed to register dispatcher hyprwssync:sync");
    if (!HyprlandAPI::addDispatcherV2(handle, "hyprwssync:togglespecial", dispatchToggleSpecial))
        throw std::runtime_error("failed to register dispatcher hyprwssync:togglespecial");

    HyprlandAPI::addLuaFunction(handle, "hyprwssync", "status", &luaStatus);
    HyprlandAPI::addLuaFunction(handle, "hyprwssync", "switch", &luaCall<dispatchSwitch>);
    HyprlandAPI::addLuaFunction(handle, "hyprwssync", "move", &luaCall<dispatchMove>);
    HyprlandAPI::addLuaFunction(handle, "hyprwssync", "sync", &luaCall<dispatchSync>);
    HyprlandAPI::addLuaFunction(handle, "hyprwssync", "togglespecial", &luaCall<dispatchToggleSpecial>);
    HyprlandAPI::addLuaFunction(handle, "hyprwssync", "strict_focus", &luaStrictFocus);

    installMouseBindHook(handle);

    g_mouseButtonHook    = Event::bus()->m_events.input.mouse.button.listen(onMouseButton);
    g_monitorFocusedHook = Event::bus()->m_events.monitor.focused.listen(onMonitorFocused);
    g_workspaceActiveHook = Event::bus()->m_events.workspace.active.listen(onWorkspaceActive);
    g_monitorAddedHook     = Event::bus()->m_events.monitor.added.listen(onMonitorAdded);
    // preRemoved: Hyprland gives a disconnecting monitor a new workspace while it moves its
    // workspaces away, and that must not lead the sync.
    g_monitorPreRemovedHook = Event::bus()->m_events.monitor.preRemoved.listen(onMonitorGone);
    g_monitorRemovedHook   = Event::bus()->m_events.monitor.removed.listen(onMonitorGone);
    g_monitorDestroyedHook = Event::bus()->m_events.monitor.destroyMon.listen(onMonitorGone);
    g_workspaceMoveHook    = Event::bus()->m_events.workspace.moveToMonitor.listen(onWorkspaceMoveToMonitor);

    // Loaded into a running session: the monitors that are already there count as placed.
    if (g_pCompositor) {
        for (const auto& entry : SYNC_SET) {
            if (monitorByName(entry.name))
                g_placed.insert(entry.name);
        }
        if (!g_placed.empty())
            g_currentSlot = chooseSlot();
    }

    strict_focus::init();

    if (const auto monitor = currentMonitor(); monitor)
        g_lastFocusedMonitor = monitor->m_name;

    return {
        .name        = "hyprwssync",
        .description = "Synchronized dual-monitor workspace switching without cursor warps; keyboard focus stays on the window under the cursor",
        .author      = "Codex",
        .version     = "0.4.0",
    };
}

APICALL EXPORT void PLUGIN_EXIT() {
    strict_focus::exit();
    g_mouseButtonHook.reset();
    g_heldButtons.clear();
    g_workspaceActiveHook.reset();
    g_monitorFocusedHook.reset();
    g_monitorAddedHook.reset();
    g_monitorRemovedHook.reset();
    g_monitorDestroyedHook.reset();
    g_workspaceMoveHook.reset();
    g_monitorPreRemovedHook.reset();
    g_placed.clear();
    g_currentSlot.reset();
    if (g_mouseBindHook) {
        HyprlandAPI::removeFunctionHook(g_handle, g_mouseBindHook);
        g_mouseBindHook = nullptr;
    }
    g_interruptedDrag.reset();
    g_internalSync       = false;
    g_lastFocusedMonitor = SYNC_SET.front().name;
    g_handle             = nullptr;
}
