import SwiftUI
import PeelCore
import PeelUI

// MARK: - The screen

/// Payments (Tom, 2026-11-27; the board's "Payments as a column"): the
/// history as a column beside the rail, as the chat list is on Chats, and
/// beside it the wallet: the balance with Deposit and Withdraw, whose forms
/// open as a card under them (`PaymentCard`), or a payment's details
/// when one is picked. Older pages load as the list scrolls; ⌃⌘S puts the
/// list away; an invoice dropped on the window opens Withdraw.
struct PaymentsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.appearsActive) private var appearsActive
    /// The list put away (⌃⌘S, `ColumnToggle`): the wallet full width.
    @AppStorage("paymentsListHidden") private var listHidden = false

    enum Pane: Equatable {
        case detail(String)
        case messageFees(DailyMessageFees.ID)
        case receive
        case pay
    }

    @State private var feed: PaymentsFeed
    @State private var pane: Pane?
    /// What Withdraw holds, kept while it is closed and reopened.
    @State private var invoiceText = ""
    init(model: AppModel) {
        _feed = State(initialValue: PaymentsFeed(model: model))
    }

    private var items: [PaymentItem] { feed.items }

    var body: some View {
        HStack(spacing: 0) {
            if !listHidden {
                PaymentsColumn(feed: feed, pane: $pane)
            }
            Group {
                switch pane {
                case .detail(let id):
                    detail(id)
                case .messageFees(let id):
                    messageFeesDetail(id)
                default:
                    wallet
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            // Beside the list its header starts at its edge; with the list
            // away, where MainView starts a page at the rail.
            .transformEnvironment(\.headerLeadingInset) { if !listHidden { $0 = 0 } }
        }
        .task(id: feed.paging.limit) { await feed.follow() }
        .task(id: feed.refreshTrigger) { await feed.refreshSoon() }
        // Seen only once the window is in front: until then the row keeps
        // its "+350" and the notification stays.
        .onChange(of: model.money.unseen.isEmpty == false && appearsActive, initial: true) { _, seeing in
            if seeing { feed.seeArrivals() }
        }
        .dropDestination(for: String.self) { texts, _ in
            guard let text = texts.first, (try? Invoice(text)) != nil else { return false }
            invoiceText = text.trimmed
            pane = .pay
            return true
        }
        .onExitCommand { pane = nil }
    }

    /// The balance, Deposit and Withdraw, and the open one's form under them.
    private var wallet: some View {
        VStack(spacing: 0) {
            DetailHeader(title: String(localized: "Wallet"))
            ScrollView {
                VStack(spacing: Theme.Space.lg) {
                    WalletBalance()
                    HStack(spacing: Theme.Space.sm) {
                        WalletButton(title: String(localized: "Deposit"), systemImage: "arrow.down", variant: .primary,
                                     opens: .receive, pane: $pane)
                        WalletButton(title: String(localized: "Withdraw"), systemImage: "arrow.up", variant: .outline,
                                     opens: .pay, pane: $pane)
                    }
                    switch pane {
                    case .receive:
                        ReceivePane { pane = nil }
                    case .pay:
                        PayInvoicePane(text: $invoiceText, history: items, show: { pane = .detail($0) }) { pane = nil }
                    default:
                        EmptyView()
                    }
                }
                .frame(maxWidth: 440)
                .padding(.top, 70)
                .padding(.bottom, Theme.Space.xl)
                .frame(maxWidth: .infinity)
            }
        }
    }

    /// A payment picked in the list, beside it; its close goes back to the wallet.
    @ViewBuilder private func detail(_ id: String) -> some View {
        if let item = items.first(where: { $0.id == id }) {
            PaymentDetailPane(item: item) { pane = nil }
        } else {
            PaneFrame(title: String(localized: "Payment"), close: { pane = nil }) {
                Text("This payment is gone.")
                    .font(Theme.font(13))
                    .foregroundStyle(Theme.secondaryText)
            }
        }
    }
    /// A day's summarized message fees picked in the list; its close goes back to the wallet.
    @ViewBuilder private func messageFeesDetail(_ id: DailyMessageFees.ID) -> some View {
        if let summary = feed.messageFees(id: id) {
            MessageFeesDetailPane(summary: summary, openPayment: { pane = .detail($0) }) { pane = nil }
        } else {
            PaneFrame(title: String(localized: "Message fees", table: "Shared"), close: { pane = nil }) {
                Text("This payment is gone.")
                    .font(Theme.font(13))
                    .foregroundStyle(Theme.secondaryText)
            }
        }
    }
}

/// The history beside the rail, at the chat list's width: newest first,
/// grouped by time, a row picked opening its details beside it.
private struct PaymentsColumn: View {
    @Environment(AppModel.self) private var model
    let feed: PaymentsFeed
    @Binding var pane: PaymentsView.Pane?
    /// The chat list's width, so the column's edge holds still going between them.
    @AppStorage("sidebarWidth") private var width = PaneDivider.columnStandard

    private var entries: [PaymentListEntry] { feed.entries }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                ColumnHeader(title: String(localized: "Payments")) { EmptyView() }
                list
            }
            .frame(width: width)
            .background(Theme.sidebar)
            PaneDivider.column($width)
        }
    }

    @ViewBuilder private var list: some View {
        if entries.isEmpty {
            EmptyState(feed.problem ?? (model.connection == .connected ? String(localized: "No payments yet.") : String(localized: "Not connected.")))
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    let sections = Dictionary(grouping: entries) { PaymentSection($0.date) }
                    ForEach(PaymentSection.allCases, id: \.self) { section in
                        if let rows = sections[section] {
                            SectionHeader(section.title)
                                .padding(.horizontal, Theme.Space.md)
                                .padding(.top, 18)
                                .padding(.bottom, 6)
                            ForEach(rows) { entry in
                                Group {
                                    switch entry {
                                    case .payment(let item):
                                        PaymentListRow(item: item, section: section, selected: pane == .detail(item.id),
                                                       lit: entry.isLit(in: feed.lit)) {
                                            pane = pane == .detail(item.id) ? nil : .detail(item.id)
                                        }
                                    case .messageFees(let summary):
                                        MessageFeesListRow(summary: summary, section: section, selected: pane == .messageFees(summary.id),
                                                           lit: entry.isLit(in: feed.lit)) {
                                            pane = pane == .messageFees(summary.id) ? nil : .messageFees(summary.id)
                                        }
                                    }
                                }
                                .onAppear { if entry.id == entries.last?.id { Task { await feed.loadOlder() } } }
                            }
                        }
                    }
                    if feed.loadingOlder || (feed.problem != nil && feed.paging.hasMore) {
                        HStack(spacing: Theme.Space.sm) {
                            if feed.loadingOlder { ProgressView().controlSize(.small) }
                            Text(feed.loadingOlder ? String(localized: "Loading older payments") : feed.problem ?? "")
                                .muted()
                        }
                        .padding(Theme.Space.md)
                    }
                }
                .frame(maxWidth: 720, alignment: .leading)
                .padding(.horizontal, Theme.Space.sm)
                .padding(.bottom, Theme.Space.lg)
            }
            .overlay(alignment: .bottom) {
                // More below: the list fades out rather than stopping at an edge.
                LinearGradient(colors: [Theme.sidebar.opacity(0), Theme.sidebar], startPoint: .top, endPoint: .bottom)
                    .frame(height: 28)
                    .allowsHitTesting(false)
            }
        }
    }
}

/// The wallet's balance, large: read here so a change to it redraws only
/// this, not the list beside it.
private struct WalletBalance: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 4) {
            Text("Balance")
                .font(Theme.font(12))
                .foregroundStyle(Theme.tertiaryText)
            BigAmount(amount: model.money.shownMsat.map { Sats.number(msat: $0) } ?? "–",
                      size: 44, unitSize: 18, spacing: 8)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Deposit and Withdraw under the balance: Deposit filled, Withdraw
/// outlined, each opening its form below and ringed while it is open.
private struct WalletButton: View {
    let title: String
    let systemImage: String
    let variant: PeelButton.Variant
    let opens: PaymentsView.Pane
    @Binding var pane: PaymentsView.Pane?

    var body: some View {
        let open = pane == opens
        Button { pane = open ? nil : opens } label: {
            Label(title, systemImage: systemImage)
                .frame(minWidth: 120)
        }
        .buttonStyle(.peel(variant))
        .overlay {
            if open {
                RoundedRectangle(cornerRadius: Theme.Radius.control + 3, style: .continuous)
                    .strokeBorder(Theme.accent.opacity(0.5), lineWidth: 3)
                    .padding(-3)
                    .allowsHitTesting(false)
            }
        }
    }
}
