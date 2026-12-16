//
//  FileShareView.swift
//  boringNotch
//
//  Created by Alexander on 2025-09-24.
//

import AppKit
import Defaults
import SwiftUI
import UniformTypeIdentifiers

struct FileShareView: View {
    @EnvironmentObject private var vm: BoringViewModel
    @StateObject private var quickShare = QuickShareService.shared
    @Default(.quickShareProvider) var quickShareProvider: String

    @State private var hostView: NSView?
    @State private var interactionNonce: UUID = .init()
    @State private var isProcessing = false
    
    private var selectedProvider: QuickShareProvider {
        quickShare.availableProviders.first(where: { $0.id == quickShareProvider }) ?? QuickShareProvider(id: "System Share Menu", imageData: nil, supportsRawText: true)
    }

    var body: some View {
        dropArea
            .background(NSViewHost(view: $hostView))
            .onDrop(
                of: DropInfo.lingyuAcceptedDropTypes,
                delegate: LingYuFileDropDelegate(isTargeted: $vm.dropZoneTargeting) { providers in
                    interactionNonce = .init()
                    vm.dropEvent = true
                    Task { await handleDrop(providers) }
                    return true
                }
            )
            .onTapGesture {
                Task {
                    await handleClick()
                }
            }
    }

    private var dropArea: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(vm.dropZoneTargeting ? IslandStyle.cyan.opacity(0.12) : IslandStyle.card)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(vm.dropZoneTargeting ? IslandStyle.cyan : IslandStyle.hairline,
                                      lineWidth: vm.dropZoneTargeting ? 1.5 : IslandStyle.stroke)
                )

            // Content
            VStack(spacing: 5) {
                ZStack {
                    Circle()
                        .fill(Color.white.opacity(
                            vm.dropZoneTargeting ? 0.14 : 0.09
                        ))
                        .frame(width: 40, height: 40)
                    Group {
                        if let imgData = selectedProvider.imageData, let nsImg = NSImage(data: imgData) {
                            Image(nsImage: nsImg)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                        } else {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 20, weight: .semibold))
                        }
                    }
                    .frame(width: 24, height: 24)
                    .foregroundStyle(
                        vm.dropZoneTargeting ? IslandStyle.cyan : IslandStyle.secondary
                    )
                    .scaleEffect(
                        vm.dropZoneTargeting ? 1.06 : 1.0
                    )
                    .animation(.spring(response: 0.34, dampingFraction: 0.78), value: vm.dropZoneTargeting)
                }

                Text(selectedProvider.id == "AirDrop" ? "隔空投送" : (selectedProvider.id == "System Share Menu" ? "系统分享" : selectedProvider.id))
                    .font(.system(size: 10.5, weight: .semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .foregroundColor(.white.opacity(0.8))

            }
            .padding(6)
            
            // Loading overlay
            if isProcessing || quickShare.isPickerOpen {
                RoundedRectangle(cornerRadius: 12)
                    .fill(.black.opacity(0.3))
                    .overlay(
                        ProgressView()
                            .progressViewStyle(CircularProgressViewStyle(tint: .white))
                            .scaleEffect(0.8)
                    )
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 12))
    }

    // MARK: - Actions

    private func handleDrop(_ providers: [NSItemProvider]) async {
        isProcessing = true
        defer { isProcessing = false }
        await quickShare.shareDroppedFiles(providers, using: selectedProvider, from: hostView)
    }
    
    private func handleClick() async {
        await quickShare.showFilePicker(for: selectedProvider, from: hostView)
    }
}

// MARK: - Host NSView extractor for anchoring share sheet

private struct NSViewHost: NSViewRepresentable {
    @Binding var view: NSView?
    
    func makeNSView(context: Context) -> NSView {
        let v = NSView(frame: .zero)
        DispatchQueue.main.async { self.view = v }
        return v
    }
    
    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { self.view = nsView }
    }
}
