import Observation
import SwiftUI

/// States shorter than this only flicker, so the window does not show them.
let steadyDelay = Duration.milliseconds(250)

extension View {
    /// Blocks clicks at once, but dims the content only when the block lasts.
    func steadyDisabled(_ disabled: Bool, blocksClicks: Bool = true) -> some View {
        modifier(SteadyDisabled(disabled: disabled, blocksClicks: blocksClicks))
    }
}

private struct SteadyDisabled: ViewModifier {
    let disabled: Bool
    let blocksClicks: Bool
    @State private var dimmed: Bool

    init(disabled: Bool, blocksClicks: Bool) {
        self.disabled = disabled; self.blocksClicks = blocksClicks
        _dimmed = State(initialValue: disabled)
    }
    func body(content: Content) -> some View {
        content.disabled(disabled && dimmed)
            .allowsHitTesting(!blocksClicks || !disabled || dimmed)
            .task(id: disabled) {
                guard disabled != dimmed else { return }
                if disabled { do { try await Task.sleep(for: steadyDelay) } catch { return } }
                dimmed = disabled
            }
    }
}

/// Keeps showing the last value while a new one is prepared, unless that takes long.
@MainActor @Observable final class HeldValue<Value> {
    @ObservationIgnored private var last: Value?
    @ObservationIgnored private var key: AnyHashable?
    @ObservationIgnored private var expiry: Task<Void, Never>?
    private var expirations = 0

    /// A value never outlives the `key` it belongs to, such as the sources it describes.
    func callAsFunction(_ value: Value?, for key: AnyHashable? = nil) -> Value? {
        _ = expirations
        if value != nil || key != self.key {
            expiry?.cancel(); expiry = nil
            last = value; self.key = key
        } else if last != nil, expiry == nil {
            expiry = Task { [weak self] in
                do { try await Task.sleep(for: steadyDelay) } catch { return }
                self?.last = nil; self?.expiry = nil; self?.expirations += 1
            }
        }
        return last
    }
}
