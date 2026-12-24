import SwiftUI

/// An open sheet keeps the Mac from logging out or shutting down unless its
/// window says otherwise. Put this behind the content of a sheet that loses
/// nothing when BitMatch quits.
struct SheetAllowsLogOut: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Marker() }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class Marker: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.preventsApplicationTerminationWhenModal = false
        }
    }
}
