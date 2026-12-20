import SwiftUI
import UIKit
import SwiftTerm

/// The live terminal screen (SwiftTerm). Keys go to the model, which sends
/// them to the shell; the shell's bytes come back through `attach`.
///
/// This file deliberately imports nothing from Fleet beyond the model, so
/// SwiftTerm's type names never meet FleetCore's.
struct FleetTerminalSurface: UIViewRepresentable {
    let model: FleetTerminalModel

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
    }

    func makeUIView(context: Context) -> TerminalView {
        // Monospaced at the reader's body size (no fixed point size).
        let size = UIFont.preferredFont(forTextStyle: .body).pointSize
        let view = TerminalView(frame: .zero, font: UIFont.monospacedSystemFont(ofSize: size, weight: .regular))
        view.terminalDelegate = context.coordinator
        view.accessibilityIdentifier = "fleet.terminal.surface"
        model.attach { [weak view] bytes in
            view?.feed(byteArray: ArraySlice(bytes))
        }
        Task { @MainActor in
            _ = view.becomeFirstResponder()
        }
        return view
    }

    func updateUIView(_ uiView: TerminalView, context: Context) {}

    static func dismantleUIView(_ uiView: TerminalView, coordinator: Coordinator) {
        coordinator.model.detach()
    }

    @MainActor
    final class Coordinator: NSObject, @preconcurrency TerminalViewDelegate {
        let model: FleetTerminalModel

        init(model: FleetTerminalModel) {
            self.model = model
        }

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            model.send(Data(data))
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            model.resize(columns: newCols, rows: newRows)
        }

        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        // Links in terminal output are not opened from here.
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
        func bell(source: TerminalView) {}
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        // A program on the server may not write or read this iPhone's
        // clipboard (OSC 52). Copying by hand still works.
        func clipboardCopy(source: TerminalView, content: Data) {}
        func clipboardRead(source: TerminalView) -> Data? { nil }
    }
}
