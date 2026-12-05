import SwiftUI

/// A button that hands its value to `choose` when pressed: a tab, a menu's row, a row's own
/// button. Its action is `pick`, so a test presses it without a window.
struct ChoiceButton<Value, Label: View>: View {
    let value: Value
    let choose: (Value) -> Void
    @ViewBuilder let label: Label

    var body: some View {
        Button(action: pick) { label }
    }

    func pick() {
        choose(value)
    }
}
