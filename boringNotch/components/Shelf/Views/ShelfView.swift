//
//  ShelfItemView.swift
//  boringNotch
//
//  Created by Alexander on 2025-09-24.
//

import SwiftUI
import AppKit

struct ShelfView: View {
    @EnvironmentObject var vm: BoringViewModel
    @StateObject var tvm = ShelfStateViewModel.shared
    @StateObject var selection = ShelfSelectionModel.shared
    @ObservedObject var transferManager = QuickTransferManager.shared
    @StateObject private var quickLookService = QuickLookService()
    private let spacing: CGFloat = 8

    var body: some View {
        HStack(spacing: 12) {
            FileShareView()
                .aspectRatio(1, contentMode: .fit)
                .environmentObject(vm)
            panel
                .onDrop(
                    of: DropInfo.lingyuAcceptedDropTypes,
                    delegate: LingYuFileDropDelegate(isTargeted: $vm.dragDetectorTargeting) { providers in
                        handleDrop(providers: providers)
                    }
                )
        }
        // Bind Quick Look to shelf selection
        .onChange(of: selection.selectedIDs) {
            updateQuickLookSelection()
        }
        .quickLookPresenter(using: quickLookService)
    }
    
    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard !selection.isDragging else { return false }
        vm.dropEvent = true
        ShelfStateViewModel.shared.load(providers)
        return true
    }
    
    private func updateQuickLookSelection() {
        guard quickLookService.isQuickLookOpen && !selection.selectedIDs.isEmpty else { return }
        
        let selectedItems = selection.selectedItems(in: tvm.items)
        let urls: [URL] = selectedItems.compactMap { item in
            if let fileURL = item.fileURL {
                return fileURL
            }
            if case .link(let url) = item.kind {
                return url
            }
            return nil
        }
        
        if !urls.isEmpty {
            quickLookService.updateSelection(urls: urls)
        }
    }

    var panel: some View {
        RoundedRectangle(cornerRadius: 16)
            .fill(Color.black.opacity(0.001))
            .overlay {
                RoundedRectangle(cornerRadius: 16)
                    .stroke(
                        vm.dragDetectorTargeting
                            ? Color.accentColor.opacity(0.9)
                            : Color.white.opacity(0.1),
                        style: StrokeStyle(lineWidth: 3, lineCap: .round, dash: [10])
                    )
            }
            .overlay {
                content
                    .padding()
            }
            .overlay(alignment: .topTrailing) {
                if !tvm.isEmpty {
                    let shelfURLs = tvm.items.compactMap(\.fileURL)
                    if !shelfURLs.isEmpty {
                        HStack(spacing: 5) {
                            Button {
                                ArchiveManager.shared.loadFromShelf(shelfURLs)
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: "archivebox.fill")
                                        .font(.system(size: 8.5, weight: .bold))
                                    Text("打包")
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3.5)
                                .background(
                                    Capsule()
                                        .fill(Color.effectiveAccent.opacity(0.32))
                                        .overlay(Capsule().strokeBorder(Color.effectiveAccent.opacity(0.6), lineWidth: 0.7))
                                )
                            }
                            .buttonStyle(.plain)
                            .help("把暂存架里的全部文件/文件夹一键打包为 ZIP / 7Z")

                            if let peer = transferManager.peers.first {
                                Button {
                                    transferManager.sendFiles(shelfURLs, to: peer)
                                    withAnimation(.smooth) {
                                        BoringViewCoordinator.shared.currentView = .transfer
                                    }
                                } label: {
                                    HStack(spacing: 3) {
                                        Image(systemName: "bolt.fill")
                                            .font(.system(size: 8.5, weight: .bold))
                                        Text("直传 \(peer.deviceName)")
                                            .font(.system(size: 9.5, weight: .semibold))
                                            .lineLimit(1)
                                    }
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3.5)
                                    .background(
                                        Capsule()
                                            .fill(Color.cyan.opacity(0.32))
                                            .overlay(Capsule().strokeBorder(Color.cyan.opacity(0.6), lineWidth: 0.7))
                                    )
                                }
                                .buttonStyle(.plain)
                                .help("免扫码直传暂存架文件到 \(peer.deviceName)")
                            }
                        }
                        .padding(7)
                    }
                }
            }
            .transaction { transaction in
                transaction.animation = vm.animation
            }
            .contentShape(Rectangle())
            .onTapGesture { selection.clear() }
    }

    var content: some View {
        Group {
            if tvm.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "tray.and.arrow.down")
                        .symbolVariant(.fill)
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.white, .gray)
                        .imageScale(.large)
                    
                    Text("Drop files here")
                        .foregroundStyle(.gray)
                        .font(.system(.title3, design: .rounded))
                        .fontWeight(.medium)
                }
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: spacing) {
                        ForEach(tvm.items) { item in
                            ShelfItemView(item: item)
                                .environmentObject(quickLookService)
                        }
                    }
                }
                .padding(-spacing)
                .scrollIndicators(.never)
                .onDrop(
                    of: DropInfo.lingyuAcceptedDropTypes,
                    delegate: LingYuFileDropDelegate(isTargeted: $vm.dragDetectorTargeting) { providers in
                        handleDrop(providers: providers)
                    }
                )
            }
        }
        .onAppear {
            ShelfStateViewModel.shared.cleanupInvalidItems()
        }
    }
}
