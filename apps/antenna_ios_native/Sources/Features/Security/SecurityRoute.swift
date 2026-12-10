// SPDX-License-Identifier: AGPL-3.0-only
// Settings → Security: the real page needs the real core's host (PIN, Face ID, owner keys); over the fake core
// (screenshots, UI tests) Settings shows its placeholder instead.

import SwiftUI

struct SecurityRoute<Leading: View>: View {
    @Environment(CoreHost.self) private var host: CoreHost?
    private let leading: Leading

    init(@ViewBuilder leading: () -> Leading) { self.leading = leading() }

    var body: some View {
        if host != nil { SecurityView { leading } } else { SecurityViewPlaceholder { leading } }
    }
}

extension SecurityRoute where Leading == EmptyView {
    init() { self.init { EmptyView() } }
}
