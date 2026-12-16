import Combine
import SwiftUI

/// What a pill displays and how it behaves when clicked.
struct PillContent {
    /// The label shown in the pill. Also used for the tooltip and accessibility label.
    var text: String

    /// The background color of the pill, and the color of its dot when collapsed.
    var tint: Color

    /// The color of the text and icon.
    var foreground: Color = .primary

    /// An optional icon shown before the text, laid out in a 14x14 frame.
    var icon: AnyView?

    /// Text whose width is reserved for the label so the pill doesn't resize
    /// as the text changes, e.g. "Downloading: 100%" for a progress label.
    /// When nil, the width of `text` is used.
    var reservedWidthText: String?

    /// The content of the popover shown when the pill is clicked.
    var popover: AnyView?

    /// Called when the pill is clicked. When set, this replaces toggling the popover.
    var action: (() -> Void)?
}

/// The app-wide source of truth for the pills shown in terminal windows.
///
/// Anything that wants to show a pill posts its content here under a category.
/// Windows decide where the pills are placed (titlebar accessory or overlay).
///
/// - Important:
///    * **Posting is best effort**: if no window can host a pill, nothing is shown.
///    * **Each category shows at most one pill**: posting another pill in the same
/// category replaces it.
///    * **Pills of different categories are shown together**: one pill is expanded
///    and the others are collapsed to dots. The expanded pill is the highest priority
///    one, and among equal priorities the oldest, so a newly posted pill never collapses
///    one of the same priority.
@MainActor final class PillCenter: ObservableObject {
    /// Groups pills that replace each other.
    struct Category: Hashable {
        enum Priority: Int, Comparable {
            case low
            case normal
            /// Reserved for the update pill.
            case high

            static func < (lhs: Self, rhs: Self) -> Bool {
                lhs.rawValue < rhs.rawValue
            }
        }

        let name: String
        var priority: Priority = .normal
    }

    struct Entry: Identifiable {
        let category: Category
        let content: PillContent

        var id: Category { category }
    }

    /// All active pills in display priority order: highest priority first, and
    /// oldest first among equal priorities.
    @Published private(set) var entries: [Entry] = []

    /// The pill shown expanded, if any.
    var primary: Entry? { entries.first }

    private var bindings: [Category: AnyCancellable] = [:]

    /// Post a pill, or replace the content of the pill in the same category.
    /// Replacing keeps the pill's position among pills of equal priority.
    /// The pill is displayed only where a window can host it.
    func post(_ content: PillContent, category: Category) {
        var copy = entries
        defer {
            entries = copy
        }
        if let index = copy.firstIndex(where: { $0.category == category }) {
            copy[index] = Entry(category: category, content: content)
            return
        }

        copy.append(Entry(category: category, content: content))
        copy.sort(by: { $0.category.priority > $1.category.priority })
    }

    /// Withdraw the pill in the given category.
    func withdraw(_ category: Category) {
        entries.removeAll { $0.category == category }
    }

    /// Drive the pill in the given category from a publisher. A nil value
    /// withdraws the pill. Binding again with the same category replaces the
    /// previous binding.
    func bind<P: Publisher>(_ category: Category, to publisher: P)
    where P.Output == PillContent?, P.Failure == Never {
        bindings[category] = publisher.sink { [weak self] content in
            guard let self else { return }
            if let content {
                post(content, category: category)
            } else {
                withdraw(category)
            }
        }
    }

    /// Remove category's bindings.
    func unbind(_ category: Category) {
        bindings[category] = nil
    }
}
