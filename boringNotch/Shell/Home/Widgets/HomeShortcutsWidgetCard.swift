import AppKit
import Combine
import Defaults
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 9. Home LingYu Quick Power Actions Card (2x2 Tactile Grid)

struct HomeShortcutsWidgetCard: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject private var coordinator = BoringViewCoordinator.shared

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.11, green: 0.11, blue: 0.15).opacity(0.94),
                    Color(red: 0.06, green: 0.07, blue: 0.09).opacity(0.96)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 5) {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color(red: 0.98, green: 0.74, blue: 0.24))
                    Text("灵屿快键")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.90))
                    Spacer(minLength: 0)
                }

                Grid(horizontalSpacing: 6, verticalSpacing: 6) {
                    GridRow {
                        actionTile(icon: "camera.viewfinder", title: "截屏", tint: Color.cyan) {
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.98, blendDuration: 0)) {
                                vm.close()
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                                ScreenshotManager.shared.startInteractiveScreenshot()
                            }
                        }
                        actionTile(icon: "record.circle", title: "录屏", tint: Color(red: 0.96, green: 0.32, blue: 0.32)) {
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.98, blendDuration: 0)) {
                                vm.close()
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                                ScreenRecorderManager.shared.startRecordingFlow()
                            }
                        }
                    }
                    GridRow {
                        actionTile(icon: "rectangle.center.inset.filled", title: "居中", tint: Color(red: 0.56, green: 0.72, blue: 1.0)) {
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.98, blendDuration: 0)) {
                                vm.close()
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                                WindowCenterManager.shared.startWindowSelection()
                            }
                        }
                        actionTile(icon: "paperplane.fill", title: "快传", tint: Color(red: 0.24, green: 0.84, blue: 0.64)) {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                                coordinator.currentView = .transfer
                            }
                        }
                    }
                }
                .frame(maxHeight: .infinity)
            }
            .padding(11)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous)
                .strokeBorder(
                    IslandStyle.liquidGlassBorder(topLeadingOpacity: 0.28, midOpacity: 0.05, bottomTrailingOpacity: 0.13),
                    lineWidth: 0.95
                )
        )
    }

    private func actionTile(icon: String, title: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.90))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(tint.opacity(0.14))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(tint.opacity(0.28), lineWidth: 0.8)
                    )
            )
        }
        .buttonStyle(NotchTactileButtonStyle(pressedScale: 0.94))
    }
}
