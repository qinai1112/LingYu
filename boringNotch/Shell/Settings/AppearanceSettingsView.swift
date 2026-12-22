import AVFoundation
import Defaults
import EventKit
import KeyboardShortcuts
import LaunchAtLogin
import SwiftUI
import SwiftUIIntrospect

struct Appearance: View {
    @ObservedObject var coordinator = BoringViewCoordinator.shared
    @Default(.mirrorShape) var mirrorShape
    @Default(.sliderColor) var sliderColor
    @Default(.useMusicVisualizer) var useMusicVisualizer
    @Default(.customVisualizers) var customVisualizers
    @Default(.selectedVisualizer) var selectedVisualizer
    @Default(.notchSurfaceMaterial) var notchSurfaceMaterial
    @Default(.notchExpandedSize) var notchExpandedSize
    @Default(.homeWidgetDockEnabled) var homeWidgetDockEnabled
    @Default(.homePlayerSkin) var homePlayerSkin
    @Default(.homeClockSkin) var homeClockSkin
    @Default(.closedNotchCenterStyle) var closedNotchCenterStyle
    @Default(.closedNotchCenterMicroWidget) var closedCenterMicroWidget
    @Default(.closedNotchLeftMicroWidget) var closedLeftMicroWidget
    @Default(.closedNotchRightMicroWidget) var closedRightMicroWidget
    @Default(.closedNotchRightCapsuleIndependent) var rightCapsuleIndependent
    @Default(.closedNotchRightCapsuleLeftWidget) var rightCapsuleLeftWidget
    @Default(.closedNotchRightCapsuleRightWidget) var rightCapsuleRightWidget
    @Default(.homeLauncherAppPaths) var homeLauncherAppPaths

    let icons: [String] = ["logo2"]
    @State private var selectedIcon: String = "logo2"
    @State private var selectedListVisualizer: CustomVisualizer? = nil
    @State private var isPresented: Bool = false
    @State private var name: String = ""
    @State private var url: String = ""
    @State private var speed: CGFloat = 1.0
    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("壳体材质")
                        .font(.callout.weight(.medium))
                    HStack(spacing: 10) {
                        ForEach(NotchSurfaceMaterial.allCases) { item in
                            SettingsVisualOptionCard(
                                title: item.displayName,
                                subtitle: item == .pure ? "纯黑零透" : (item == .smoked ? "沉稳雾面" : "45° 镜面玻璃"),
                                isSelected: notchSurfaceMaterial == item,
                                action: {
                                    withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) {
                                        notchSurfaceMaterial = item
                                    }
                                }
                            ) {
                                ZStack {
                                    LinearGradient(
                                        colors: item == .pure
                                            ? [Color(white: 0.14), Color(white: 0.08)]
                                            : [Color(red: 0.18, green: 0.42, blue: 0.88), Color(red: 0.56, green: 0.34, blue: 0.84)],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(
                                            item == .pure
                                                ? Color.black
                                                : (item == .smoked ? Color.black.opacity(0.80) : Color(red: 0.08, green: 0.11, blue: 0.18).opacity(0.52))
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                .strokeBorder(
                                                    IslandStyle.liquidGlassBorder(
                                                        topLeadingOpacity: item == .liquid ? 0.65 : (item == .smoked ? 0.30 : 0.18),
                                                        midOpacity: 0.08,
                                                        bottomTrailingOpacity: item == .liquid ? 0.35 : 0.12
                                                    ),
                                                    lineWidth: 1
                                                )
                                        )
                                        .frame(width: 58, height: 22)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 2)

                VStack(alignment: .leading, spacing: 8) {
                    Text("灵屿展开态尺寸")
                        .font(.callout.weight(.medium))
                    HStack(spacing: 10) {
                        ForEach(NotchExpandedSizePreset.allCases) { preset in
                            let barW: CGFloat = preset == .standard ? 46 : (preset == .large ? 60 : 74)
                            let barH: CGFloat = preset == .standard ? 16 : (preset == .large ? 21 : 26)
                            let dimText = "\(Int(preset.openSize.width)) × \(Int(preset.openSize.height))"
                            SettingsVisualOptionCard(
                                title: preset.displayName,
                                subtitle: dimText,
                                isSelected: notchExpandedSize == preset,
                                action: {
                                    withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) {
                                        notchExpandedSize = preset
                                    }
                                }
                            ) {
                                ZStack(alignment: .top) {
                                    Color.primary.opacity(0.05)
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(
                                            notchExpandedSize == preset
                                                ? Color.accentColor.opacity(0.28)
                                                : Color.primary.opacity(0.16)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .strokeBorder(
                                                    notchExpandedSize == preset ? Color.accentColor.opacity(0.75) : Color.primary.opacity(0.22),
                                                    lineWidth: 1
                                                )
                                        )
                                        .frame(width: barW, height: barH)
                                        .padding(.top, 7)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 2)

                Defaults.Toggle(key: .enableAlbumAmbientGlow) {
                    Text("专辑封面动态环境流光（切歌柔和色调过渡）")
                }

                Picker("收起态中间主岛形态", selection: $closedNotchCenterStyle) {
                    ForEach(ClosedNotchCenterStyle.allCases) { style in
                        Text(style.displayName).tag(style)
                    }
                }
                .pickerStyle(.segmented)

                Defaults.Toggle(key: .notchMinimalHeaderStyle) {
                    Text("顶栏极简胶囊模式（仅当前选中项展开中文标题，零抖动）")
                }

                Defaults.Toggle(key: .notchShowFloatingLock) {
                    Text("顶栏显示展开锁定按钮（固定展开，按 Esc 随时解锁收起）")
                }

                Picker("空闲主岛微状态 · 左槽", selection: $closedLeftMicroWidget) {
                    ForEach(ClosedNotchMicroWidget.allCases) { item in
                        Text(item.displayName).tag(item)
                    }
                }

                Picker("空闲主岛微状态 · 右槽", selection: $closedRightMicroWidget) {
                    ForEach(ClosedNotchMicroWidget.allCases) { item in
                        Text(item.displayName).tag(item)
                    }
                }

                Defaults.Toggle(key: .closedNotchRightCapsuleIndependent) {
                    Text("播歌时右侧弹出胶囊独立配置（关闭则与空闲主岛共用，也可直接右键胶囊切换）")
                }

                if rightCapsuleIndependent {
                    Picker("右侧弹出胶囊 · 左槽", selection: $rightCapsuleLeftWidget) {
                        ForEach(ClosedNotchMicroWidget.allCases) { item in
                            Text(item.displayName).tag(item)
                        }
                    }

                    Picker("右侧弹出胶囊 · 右槽", selection: $rightCapsuleRightWidget) {
                        ForEach(ClosedNotchMicroWidget.allCases) { item in
                            Text(item.displayName).tag(item)
                        }
                    }
                }

                Defaults.Toggle(key: .homeWidgetDockEnabled) {
                    Text("首页横向组件栏（9 款组件，顶栏圆钮可编辑排序与显隐）")
                }

                if homeWidgetDockEnabled {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("首页播放器外观")
                            .font(.callout.weight(.medium))
                        HStack(spacing: 10) {
                            ForEach(HomePlayerSkin.allCases) { skin in
                                SettingsVisualOptionCard(
                                    title: skin.displayName,
                                    subtitle: skin == .cassette ? "分体透明磁带机" : "封面弥散与居中播控",
                                    isSelected: homePlayerSkin == skin,
                                    action: {
                                        withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) {
                                            homePlayerSkin = skin
                                        }
                                    }
                                ) {
                                    ZStack {
                                        LinearGradient(
                                            colors: skin == .cassette
                                                ? [Color(red: 0.14, green: 0.15, blue: 0.19), Color(red: 0.08, green: 0.09, blue: 0.11)]
                                                : [Color(red: 0.14, green: 0.28, blue: 0.48), Color(red: 0.24, green: 0.14, blue: 0.36)],
                                            startPoint: .topLeading,
                                            endPoint: .bottomTrailing
                                        )
                                        if skin == .cassette {
                                            HStack(spacing: 10) {
                                                Circle().stroke(Color.white.opacity(0.7), lineWidth: 2).frame(width: 14, height: 14)
                                                Circle().stroke(Color.white.opacity(0.7), lineWidth: 2).frame(width: 14, height: 14)
                                                RoundedRectangle(cornerRadius: 4).fill(Color.orange).frame(width: 14, height: 14)
                                            }
                                        } else {
                                            HStack(spacing: 8) {
                                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                    .fill(LinearGradient(colors: [.cyan, .purple], startPoint: .topLeading, endPoint: .bottomTrailing))
                                                    .frame(width: 22, height: 22)
                                                VStack(alignment: .leading, spacing: 4) {
                                                    Capsule().fill(Color.white.opacity(0.85)).frame(width: 34, height: 3.5)
                                                    Capsule().fill(Color.white.opacity(0.45)).frame(width: 24, height: 3)
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 2)

                    VStack(alignment: .leading, spacing: 8) {
                        Text("首页时钟外观")
                            .font(.callout.weight(.medium))
                        HStack(spacing: 10) {
                            ForEach(HomeClockSkin.allCases) { skin in
                                SettingsVisualOptionCard(
                                    title: skin.displayName,
                                    subtitle: skin == .saturn ? "深邃星空星环" : "清新晴空渐变",
                                    isSelected: homeClockSkin == skin,
                                    action: {
                                        withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) {
                                            homeClockSkin = skin
                                        }
                                    }
                                ) {
                                    ZStack {
                                        LinearGradient(
                                            colors: skin == .saturn
                                                ? [Color(red: 0.05, green: 0.07, blue: 0.14), Color(red: 0.12, green: 0.14, blue: 0.28)]
                                                : [Color(red: 0.24, green: 0.62, blue: 0.96), Color(red: 0.56, green: 0.82, blue: 0.99)],
                                            startPoint: .topLeading,
                                            endPoint: .bottomTrailing
                                        )
                                        Text("09:41")
                                            .font(.system(size: 14, weight: .bold, design: .rounded))
                                            .monospacedDigit()
                                            .foregroundStyle(.white)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 2)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("快捷启动应用（点击图标替换，最多 6 个）")
                                .font(.callout)
                            Spacer()
                            if !homeLauncherAppPaths.isEmpty {
                                Button("恢复默认") {
                                    homeLauncherAppPaths = []
                                }
                                .controlSize(.small)
                            }
                        }
                        let currentApps = HomeAppLauncherCatalog.resolvedAppPaths(from: homeLauncherAppPaths)
                        HStack(spacing: 10) {
                            ForEach(Array(currentApps.enumerated()), id: \.offset) { idx, path in
                                let name = FileManager.default.displayName(atPath: path).replacingOccurrences(of: ".app", with: "")
                                Button {
                                    if let newPath = HomeAppLauncherCatalog.pickApplicationPath() {
                                        var updated = currentApps
                                        updated[idx] = newPath
                                        homeLauncherAppPaths = updated
                                    }
                                } label: {
                                    VStack(spacing: 2) {
                                        Image(nsImage: HomeAppLauncherCatalog.cachedIcon(for: path))
                                            .resizable()
                                            .frame(width: 28, height: 28)
                                        Text(name)
                                            .font(.caption2)
                                            .lineLimit(1)
                                            .frame(width: 48)
                                    }
                                }
                                .buttonStyle(.plain)
                                .help("点击替换 \(name)")
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("灵屿视效与首页组件")
            }

            Section {
                Toggle("Always show tabs", isOn: $coordinator.alwaysShowTabs)
                Defaults.Toggle(key: .settingsIconInNotch) {
                    Text("Show settings icon in notch")
                }
                Defaults.Toggle(key: .enableShadow) {
                    Text("灵动岛窗口阴影")
                }

            } header: {
                Text("General")
            }

            Section {
                Defaults.Toggle(key: .coloredSpectrogram) {
                    Text("Colored spectrogram")
                }
                Defaults
                    .Toggle("Player tinting", key: .playerColorTinting)
                Defaults.Toggle(key: .lightingEffect) {
                    Text("Enable blur effect behind album art")
                }
                Picker("Slider color", selection: $sliderColor) {
                    ForEach(SliderColorEnum.allCases, id: \.self) { option in
                        Text(option.localizedTitle)
                    }
                }
            } header: {
                Text("Media")
            }

            Section {
                List {
                    ForEach(customVisualizers, id: \.self) { visualizer in
                        HStack {
                            LottieView(
                                url: visualizer.url, speed: visualizer.speed,
                                loopMode: .loop
                            )
                            .frame(width: 30, height: 30, alignment: .center)
                            Text(visualizer.name)
                            Spacer(minLength: 0)
                            if selectedVisualizer == visualizer {
                                Text("selected")
                                    .font(.caption)
                                    .fontWeight(.medium)
                                    .foregroundStyle(.secondary)
                                    .padding(.trailing, 8)
                            }
                        }
                        .buttonStyle(PlainButtonStyle())
                        .padding(.vertical, 2)
                        .background(
                            selectedListVisualizer != nil
                                ? selectedListVisualizer == visualizer
                                    ? Color.effectiveAccent : Color.clear : Color.clear,
                            in: RoundedRectangle(cornerRadius: 5)
                        )
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if selectedListVisualizer == visualizer {
                                selectedListVisualizer = nil
                                return
                            }
                            selectedListVisualizer = visualizer
                        }
                    }
                }
                .safeAreaPadding(
                    EdgeInsets(top: 5, leading: 0, bottom: 5, trailing: 0)
                )
                .frame(minHeight: 120)
                .actionBar {
                    HStack(spacing: 5) {
                        Button {
                            name = ""
                            url = ""
                            speed = 1.0
                            isPresented.toggle()
                        } label: {
                            Image(systemName: "plus")
                                .foregroundStyle(.secondary)
                                .contentShape(Rectangle())
                        }
                        Divider()
                        Button {
                            if let visualizer = selectedListVisualizer {
                                selectedListVisualizer = nil
                                if let idx = customVisualizers.firstIndex(of: visualizer) {
                                    customVisualizers.remove(at: idx)
                                }
                                if visualizer == selectedVisualizer && !customVisualizers.isEmpty {
                                    selectedVisualizer = customVisualizers[0]
                                }
                            }
                        } label: {
                            Image(systemName: "minus")
                                .foregroundStyle(.secondary)
                                .contentShape(Rectangle())
                        }
                    }
                }
                .controlSize(.small)
                .buttonStyle(PlainButtonStyle())
                .overlay {
                    if customVisualizers.isEmpty {
                        Text("No custom visualizer")
                            .foregroundStyle(Color(.secondaryLabelColor))
                            .padding(.bottom, 22)
                    }
                }
                .sheet(isPresented: $isPresented) {
                    VStack(alignment: .leading) {
                        Text("Add new visualizer")
                            .font(.largeTitle.bold())
                            .padding(.vertical)
                        TextField("Name", text: $name)
                        TextField("Lottie JSON URL", text: $url)
                        HStack {
                            Text("Speed")
                            Spacer(minLength: 80)
                            Text("\(speed, specifier: "%.1f")s")
                                .multilineTextAlignment(.trailing)
                                .foregroundStyle(.secondary)
                            Slider(value: $speed, in: 0...2, step: 0.1)
                        }
                        .padding(.vertical)
                        HStack {
                            Button {
                                isPresented.toggle()
                            } label: {
                                Text("Cancel")
                                    .frame(maxWidth: .infinity, alignment: .center)
                            }

                            Button {
                                let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                                let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !trimmedName.isEmpty,
                                      let parsedURL = URL(string: trimmedURL),
                                      let scheme = parsedURL.scheme?.lowercased(),
                                      (scheme == "http" || scheme == "https") else {
                                    return
                                }
                                let visualizer: CustomVisualizer = .init(
                                    UUID: UUID(),
                                    name: trimmedName,
                                    url: parsedURL,
                                    speed: speed
                                )

                                if !customVisualizers.contains(visualizer) {
                                    customVisualizers.append(visualizer)
                                }

                                isPresented.toggle()
                            } label: {
                                Text("Add")
                                    .frame(maxWidth: .infinity, alignment: .center)
                            }
                            .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || URL(string: url.trimmingCharacters(in: .whitespacesAndNewlines))?.scheme == nil)
                            .buttonStyle(BorderedProminentButtonStyle())
                        }
                    }
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                    .controlSize(.extraLarge)
                    .padding()
                }
            } header: {
                HStack(spacing: 0) {
                    Text("Custom visualizers (Lottie)")
                    if !Defaults[.customVisualizers].isEmpty {
                        Text(" – \(Defaults[.customVisualizers].count)")
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section {
                Defaults.Toggle(key: .showMirror) {
                    Text("Enable boring mirror")
                }
                    .disabled(!checkVideoInput())
                Picker("Mirror shape", selection: $mirrorShape) {
                    Text("Circle")
                        .tag(MirrorShapeEnum.circle)
                    Text("Square")
                        .tag(MirrorShapeEnum.rectangle)
                }
                Defaults.Toggle(key: .showNotHumanFace) {
                    Text("Show cool face animation while inactive")
                }
            } header: {
                HStack {
                    Text("Additional features")
                }
            }
        }
        .accentColor(.effectiveAccent)
        .navigationTitle("Appearance")
    }

    func checkVideoInput() -> Bool {
        if AVCaptureDevice.default(for: .video) != nil {
            return true
        }

        return false
    }
}

// MARK: - Accent Circle Button Component
struct AccentCircleButton: View {
    let isSelected: Bool
    let color: Color
    var isSystemDefault: Bool = false
    var isMulticolor: Bool = false
    let action: () -> Void
    
    var body: some View {
        Button(action: action) {
            ZStack {
                // Color circle
                Circle()
                    .fill(color)
                    .frame(width: 32, height: 32)
                
                // Subtle border
                Circle()
                    .strokeBorder(Color.primary.opacity(0.15), lineWidth: 1)
                    .frame(width: 32, height: 32)
                
                // Apple-style highlight ring around the middle when selected
                if isSelected {
                    Circle()
                        .strokeBorder(
                            Color.white.opacity(0.5),
                            lineWidth: 2
                        )
                        .frame(width: 28, height: 28)
                }
            }
        }
        .buttonStyle(.plain)
        .help(isSystemDefault ? "Use your macOS system accent color" : "")
    }
}
