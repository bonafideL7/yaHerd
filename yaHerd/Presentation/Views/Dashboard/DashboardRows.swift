import LucideIcons
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

struct DashboardAlertRow: View {
    let alert: DashboardAlert
    let colorForSeverity: (DashboardAlertSeverity) -> Color

    var body: some View {
        HStack(spacing: 12) {
            if let icon = UIImage(lucideId: alert.icon) {
                Image(uiImage: icon.scaled(to: CGSize(width: 22, height: 22)))
                    .renderingMode(.template)
                    .foregroundStyle(colorForSeverity(alert.severity))
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(alert.title)
                    .font(.headline)
                if let message = alert.message {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }
}
