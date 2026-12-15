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
    @ObservedObject var fileSearch = FastFileSearchManager.shared
    @StateObject private var quickLookService = QuickLookService()
    @FocusState private var searchFocused: Bool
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
        .onChange(of: searchFocused) { _, focused in
            fileSearch.wantsKeyboardFocus = focused
        }
        .onDisappear {
            fileSearch.wantsKeyboardFocus = false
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
        let isSearchingQuery = !fileSearch.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let shelfURLs = tvm.items.compactMap(\.fileURL)

        return VStack(spacing: 5) {
            // Top Action Bar OUTSIDE the dashed drop-zone (1:1 Windows ShelfTabView clean layout)
            HStack(spacing: 5) {
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.62))
                    TextField("搜全盘文件，搜完直接拖走…", text: $fileSearch.query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 10))
                        .foregroundStyle(.white)
                        .focused($searchFocused)
                        .onTapGesture {
                            fileSearch.activateNotchKeyboardFocus()
                            searchFocused = true
                        }
                    if fileSearch.isSearching {
                        ProgressView().controlSize(.mini).scaleEffect(0.65)
                    } else if !fileSearch.query.isEmpty {
                        Button {
                            fileSearch.clearSearch()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.55))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(
                    Capsule()
                        .fill(Color.white.opacity(0.09))
                        .overlay(Capsule().strokeBorder(searchFocused ? Color.effectiveAccent.opacity(0.75) : Color.white.opacity(0.12), lineWidth: 0.8))
                )

                if !isSearchingQuery {
                    Button { FileWorkspace.show() } label: { Image(systemName: "arrow.down.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.cyan).help("下载中心")
                    Button {
                        let urls = selection.selectedIDs.isEmpty ? shelfURLs : selection.selectedItems(in: tvm.items).compactMap(\.fileURL)
                        FileWorkspace.show(urls)
                    } label: { Image(systemName: "link") }
                    .buttonStyle(.plain).foregroundStyle(.mint).help("文件操作链 · 优先使用选中项")
                }
                if isSearchingQuery {
                    HStack(spacing: 2.5) {
                        ForEach(FileSearchCategory.allCases) { cat in
                            let active = fileSearch.category == cat
                            Button {
                                withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) {
                                    fileSearch.category = cat
                                }
                            } label: {
                                Text(cat.label)
                                    .font(.system(size: 9, weight: active ? .bold : .medium))
                                    .foregroundStyle(active ? .white : .white.opacity(0.65))
                                    .padding(.horizontal, 5.5)
                                    .padding(.vertical, 3)
                                    .background(Capsule().fill(active ? Color.effectiveAccent.opacity(0.45) : Color.white.opacity(0.07)))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .fixedSize()
                } else if !shelfURLs.isEmpty {
                    HStack(spacing: 4) {
                        Button {
                            SmartFileManager.shared.loadFromShelf(shelfURLs)
                        } label: {
                            HStack(spacing: 2.5) {
                                Image(systemName: "wand.and.stars")
                                    .font(.system(size: 8.5, weight: .bold))
                                Text("智能处理")
                                    .font(.system(size: 9.2, weight: .semibold))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3.5)
                            .background(
                                Capsule()
                                    .fill(Color.purple.opacity(0.32))
                                    .overlay(Capsule().strokeBorder(Color.purple.opacity(0.6), lineWidth: 0.7))
                            )
                        }
                        .buttonStyle(.plain)
                        .help("将暂存架文件送入 Clop 风格智能压缩 / 去 EXIF / 批量重命名打包")

                        Button {
                            ArchiveManager.shared.loadFromShelf(shelfURLs)
                        } label: {
                            HStack(spacing: 2.5) {
                                Image(systemName: "archivebox.fill")
                                    .font(.system(size: 8.5, weight: .bold))
                                Text("打包")
                                    .font(.system(size: 9.2, weight: .semibold))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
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
                                HStack(spacing: 2.5) {
                                    Image(systemName: "bolt.fill")
                                        .font(.system(size: 8.5, weight: .bold))
                                    Text("直传 \(peer.deviceName)")
                                        .font(.system(size: 9.2, weight: .semibold))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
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
                    .fixedSize()
                }
            }

            // Pure, unobstructed dashed drop-zone & cards container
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
                    if isSearchingQuery {
                        searchResultsContent
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                    } else {
                        content
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                    }
                }
                .transaction { transaction in
                    transaction.animation = vm.animation
                }
                .contentShape(Rectangle())
                .onTapGesture { selection.clear() }
        }
        .onChange(of: fileSearch.focusTrigger) { _, _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                fileSearch.activateNotchKeyboardFocus()
                searchFocused = true
            }
        }
    }

    @ViewBuilder
    private var searchResultsContent: some View {
        if fileSearch.isSearching && fileSearch.results.isEmpty {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("正在极速检索 Spotlight…")
                    .font(.system(size: 11))
                    .foregroundStyle(.gray)
            }
        } else if fileSearch.results.isEmpty {
            VStack(spacing: 4) {
                Text("未找到匹配文件")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.gray)
                Text("支持按文件名关键词或上方分类筛选")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.gray.opacity(0.75))
            }
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(fileSearch.results) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Image(nsImage: fileSearch.icon(forPath: item.path))
                                    .resizable()
                                    .frame(width: 22, height: 22)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.name)
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                    Text("\(item.formattedSize) · \(item.directory)")
                                        .font(.system(size: 8.5))
                                        .foregroundStyle(.gray)
                                        .lineLimit(1)
                                }
                            }

                            HStack(spacing: 4) {
                                Text("拖走")
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .foregroundStyle(Color.effectiveAccent)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Capsule().fill(Color.effectiveAccent.opacity(0.18)))
                                Spacer(minLength: 0)
                                Button { fileSearch.addToShelf(item) } label: {
                                    Image(systemName: "plus.circle")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.white.opacity(0.8))
                                }
                                .buttonStyle(.plain)
                                .help("收入暂存架")

                                Button { fileSearch.revealInFinder(item) } label: {
                                    Image(systemName: "folder")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.white.opacity(0.8))
                                }
                                .buttonStyle(.plain)
                                .help("在访达中显示")

                                Button { fileSearch.openItem(item) } label: {
                                    Image(systemName: "eye")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.white.opacity(0.8))
                                }
                                .buttonStyle(.plain)
                                .help("打开文件")
                            }
                        }
                        .padding(7)
                        .frame(width: 158)
                        .background(
                            RoundedRectangle(cornerRadius: 10)
                                .fill(Color.white.opacity(0.08))
                                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.white.opacity(0.14), lineWidth: 0.7))
                        )
                        .onDrag { fileSearch.dragProvider(for: item) }
                    }
                }
            }
        }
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
                    
                    Text("拖拽文件到这里暂存")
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
