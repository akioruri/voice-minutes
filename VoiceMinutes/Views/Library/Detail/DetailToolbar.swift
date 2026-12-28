import Foundation
import SwiftUI

struct DetailToolbar: ToolbarContent {
    let formats: [MeetingExportKind]
    let exporting: Bool
    let onExport: (MeetingExportKind) -> Void

    var body: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Menu {
                ForEach(formats) { kind in
                    Button {
                        onExport(kind)
                    } label: {
                        Label(kind.title, systemImage: kind.systemImage)
                    }
                }
            } label: {
                if exporting {
                    ProgressView().controlSize(.small)
                } else {
                    Label(
                        InterfaceLanguage.current.text("common.export"),
                        systemImage: "square.and.arrow.up"
                    )
                    .labelStyle(.iconOnly)
                    .symbolRenderingMode(.hierarchical)
                }
            }
            .disabled(formats.isEmpty || exporting)
            .help(InterfaceLanguage.current.text("common.export"))
        }
    }
}
