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
    @State private var scrolledSearchId: String? = nil
    private let spacing: CGFloat = 8

    var body: some View {
        HStack(spacing: 8) {
            FileShareView()
                .frame(width: 82)
                .environmentObject(vm)
            panel
                .onDrop(
                    of: DropInfo.lingyuAcceptedDropTypes,
                    delegate: LingYuFileDropDelegate(isTargeted: $vm.dragDetectorTargeting, targetView: .shelf) { providers in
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
        BoringViewCoordinator.shared.confirmShelfDrop()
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
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(IslandStyle.inset)
                        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(searchFocused ? IslandStyle.cyan : IslandStyle.hairline, lineWidth: IslandStyle.stroke))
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
                } else if !tvm.items.isEmpty {
                    let activeURLs: [URL] = {
                        let sel = selection.selectedItems(in: tvm.items).compactMap(\.fileURL)
                        return sel.isEmpty ? shelfURLs : sel
                    }()
                    let allSelected = selection.selectedIDs.count == tvm.items.count && !tvm.items.isEmpty
                    HStack(spacing: 4) {
                        Button {
                            selection.toggleSelectAll(tvm.items)
                        } label: {
                            HStack(spacing: 2.5) {
                                Image(systemName: allSelected ? "checkmark.circle.fill" : "checkmark.circle")
                                    .font(.system(size: 8.5, weight: .bold))
                                Text(allSelected ? "取消全选" : "全选")
                                    .font(.system(size: 9.2, weight: .semibold))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(allSelected ? .white : .white.opacity(0.85))
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 3.5)
                            .background(
                                Capsule()
                                    .fill(allSelected ? Color.effectiveAccent.opacity(0.40) : Color.white.opacity(0.10))
                                    .overlay(Capsule().strokeBorder(allSelected ? Color.effectiveAccent.opacity(0.70) : Color.white.opacity(0.16), lineWidth: 0.7))
                            )
                        }
                        .buttonStyle(.plain)
                        .help(allSelected ? "取消全选暂存架项目" : "全选暂存架全部项目（便于批量拖拽、智能处理或打包）")

                        if !activeURLs.isEmpty {
                            Button {
                                SmartFileManager.shared.loadFromShelf(activeURLs)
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
                                ArchiveManager.shared.loadFromShelf(activeURLs)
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
                            .help("把暂存架里的文件/文件夹一键打包为 ZIP / 7Z")

                            if let peer = transferManager.peers.first {
                                Button {
                                    transferManager.sendFiles(activeURLs, to: peer)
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

                        Button {
                            withAnimation(.easeOut(duration: 0.18)) {
                                tvm.clearAll()
                            }
                        } label: {
                            HStack(spacing: 2.5) {
                                Image(systemName: "trash")
                                    .font(.system(size: 8.5, weight: .bold))
                                Text("清空")
                                    .font(.system(size: 9.2, weight: .semibold))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(Color(red: 0.98, green: 0.48, blue: 0.48))
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 3.5)
                            .background(
                                Capsule()
                                    .fill(Color.red.opacity(0.18))
                                    .overlay(Capsule().strokeBorder(Color.red.opacity(0.35), lineWidth: 0.7))
                            )
                        }
                        .buttonStyle(.plain)
                        .help("仅清空暂存架列表，不删除磁盘原文件")
                    }
                    .fixedSize()
                }
            }

            // Highlight the drop zone only while it is a target.
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(IslandStyle.inset)
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(
                            vm.dragDetectorTargeting
                                ? IslandStyle.cyan
                                : IslandStyle.hairline,
                            style: StrokeStyle(lineWidth: vm.dragDetectorTargeting ? 1.5 : IslandStyle.stroke)
                        )
                }
                .overlay {
                    if isSearchingQuery {
                        searchResultsContent
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                    } else {
                        content
                            .padding(.horizontal, 7)
                            .padding(.vertical, 6)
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
                        .id(item.id)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollPosition(id: $scrolledSearchId)
            .onChange(of: scrolledSearchId) { _, newId in
                if let newId {
                    NotchInteractionCoordinator.shared.rememberScrollItem(newId, forPage: "fileSearch")
                }
            }
            .onAppear {
                if scrolledSearchId == nil,
                   let saved = NotchInteractionCoordinator.shared.rememberedScrollItem(forPage: "fileSearch"),
                   fileSearch.results.contains(where: { $0.id == saved }) {
                    scrolledSearchId = saved
                }
            }
            .onChange(of: fileSearch.results.count) { _, _ in
                if scrolledSearchId == nil,
                   let saved = NotchInteractionCoordinator.shared.rememberedScrollItem(forPage: "fileSearch"),
                   fileSearch.results.contains(where: { $0.id == saved }) {
                    scrolledSearchId = saved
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
                        .foregroundStyle(IslandStyle.secondary)
                        .font(.system(size: 12, design: .rounded))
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
                .padding(.vertical, -4)
                .scrollIndicators(.never)
                .onDrop(
                    of: DropInfo.lingyuAcceptedDropTypes,
                    delegate: LingYuFileDropDelegate(isTargeted: $vm.dragDetectorTargeting, targetView: .shelf) { providers in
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
