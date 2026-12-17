import SwiftUI

/// Left sidebar: search bar ("+" at the right end creates a session) + session groups. The port list and Runbook are in the title bar above (`TitleBarView`).
///
/// Layout after the sidebar of the Claude desktop app: this column runs from the top of the window to the bottom (the toolbar is above it, see `ContentView`),
/// content is laid directly in the column, no longer wrapped in cards. The width is given by `ContentView` (draggable, `IMuxMetric.sidebarWidthRange`).
/// The Runbook was originally the second tab here (the "Sessions / Runbook" segmented bar), later a row in the menu group, and since 2026-10-28 a button in the title bar,
/// with the content all in the main area (spec 2026-10-22-imux-runbook-main-view-design): the sidebar only does navigation, the Finder sidebar's rule.
/// The bottom row is the settings menu (`SidebarSettingsMenu`), same as the bottom of the left column in the Claude desktop app; when there are commands stopped along with the terminal,
/// a restart card (`SidebarRestartCard`) sits above it.
/// Without an injected `CommandBookCoordinator` (tests) there is no settings menu, and only the session list is shown.
struct SidebarView: View {
    let model: AppModel
    let activity: WindowActivity
    let health: SessionStatusBoard
    let actions: SessionMenuActions
    var ports: PortForensicsModel? = nil
    var isRunbookOpen = false
    @Environment(CommandBookCoordinator.self) private var commandBook: CommandBookCoordinator?

    var body: some View {
        VStack(spacing: 0) {
            SessionSidebar(model: model, activity: activity, health: health, actions: actions,
                           processes: commandBook?.paneProcesses, ports: ports,
                           runbook: commandBook.map { RunbookRowState(isOpen: isRunbookOpen, document: $0.store.document) })
            if let commandBook {
                Spacer(minLength: 0)
                if commandBook.showsBanner, let offer = commandBook.offer {
                    SidebarRestartCard(offer: offer, onOpen: commandBook.presentLaunchSheet,
                                       onDismiss: commandBook.dismissBanner)
                }
                SidebarSettingsMenu(updateAvailable: commandBook.updates.needsAttention) { commandBook.presentSettings($0) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}
