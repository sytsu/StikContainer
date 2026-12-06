//
//  LCTweakSideloadView.swift
//  LiveContainerSwiftUI
//
//  Pick an .ipa and tweaks, inject them, and hand the result to SideStore (or share it).
//

import SwiftUI
import UniformTypeIdentifiers

struct LCTweakSideloadView: View {
    @Binding var isPresented: Bool
    // Asks before closing multitasking apps to open SideStore.
    var appModelDelegate: LCAppModelDelegate?

    private enum ImportKind {
        case ipa, tweaks
    }
    @State private var importKind = ImportKind.ipa
    @State private var importerPresented = false

    @State private var ipaURL: URL?
    @State private var tweaks: [LCTweakSideloadItem] = []
    @State private var lcTweakFolders: [String] = []
    @State private var didAppear = false

    @State private var isImporting = false
    @State private var buildProgress: Progress?
    @State private var progressObserver: NSKeyValueObservation?
    @State private var fraction = 0.0
    @State private var result: LCTweakSideloadResult?

    @State private var errorShow = false
    @State private var errorInfo = ""
    @State private var shareShow = false

    init(isPresented: Binding<Bool>, appModelDelegate: LCAppModelDelegate? = nil) {
        _isPresented = isPresented
        self.appModelDelegate = appModelDelegate
    }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    Button {
                        pick(.ipa)
                    } label: {
                        Label(ipaURL?.lastPathComponent ?? "lc.tweakSideload.chooseIpa".loc, systemImage: "doc.badge.plus")
                    }
                    .disabled(isBusy)
                } header: {
                    Text("lc.tweakSideload.app".loc)
                }

                Section {
                    if tweaks.isEmpty {
                        Text("lc.tweakSideload.noTweaks".loc)
                            .foregroundColor(.secondary)
                    }
                    ForEach($tweaks) { $tweak in
                        Toggle(isOn: $tweak.isEnabled) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(tweak.name)
                                Text(tweak.source)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .disabled(isBusy)
                    }
                    .onDelete { offsets in
                        if !isBusy {
                            tweaks.remove(atOffsets: offsets)
                            result = nil
                        }
                    }
                    Button {
                        pick(.tweaks)
                    } label: {
                        Label("lc.tweakSideload.addFiles".loc, systemImage: "plus")
                    }
                    .disabled(isBusy)
                    Menu {
                        Button("lc.tweakSideload.globalTweaks".loc) {
                            addFromLiveContainer(folder: nil)
                        }
                        ForEach(lcTweakFolders, id: \.self) { folder in
                            Button(folder) {
                                addFromLiveContainer(folder: folder)
                            }
                        }
                    } label: {
                        Label("lc.tweakSideload.addFromLC".loc, systemImage: "wrench.and.screwdriver")
                    }
                    .disabled(isBusy)
                } header: {
                    Text("lc.tweakSideload.tweaks".loc)
                } footer: {
                    Text("lc.tweakSideload.footer".loc)
                }

                Section {
                    if let buildProgress {
                        ProgressView(value: fraction) {
                            Text("lc.tweakSideload.building".loc)
                        }
                        Button("lc.common.cancel".loc, role: .destructive) {
                            buildProgress.cancel()
                        }
                    } else {
                        Button {
                            build()
                        } label: {
                            Label("lc.tweakSideload.build".loc, systemImage: "hammer")
                        }
                        .disabled(ipaURL == nil || !tweaks.contains(where: \.isEnabled) || isImporting)
                    }
                }

                if let result {
                    Section {
                        Text(result.ipaURL.lastPathComponent)
                        ForEach(result.notes, id: \.self) { note in
                            Text(note)
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                        if UserDefaults.sideStoreExist() {
                            Button {
                                installWithSideStore(result.ipaURL)
                            } label: {
                                Label("lc.tweakSideload.installWithSideStore".loc, systemImage: "arrow.down.app")
                            }
                        }
                        Button {
                            shareShow = true
                        } label: {
                            Label("lc.tweakSideload.share".loc, systemImage: "square.and.arrow.up")
                        }
                    } header: {
                        Text("lc.tweakSideload.ready".loc)
                    }
                    if !result.warnings.isEmpty {
                        Section {
                            ForEach(result.warnings, id: \.self) { warning in
                                Label(warning, systemImage: "exclamationmark.triangle")
                                    .foregroundColor(.orange)
                            }
                        } header: {
                            Text("lc.tweakSideload.warnings".loc)
                        }
                    }
                }
            }
            .navigationTitle("lc.tweakSideload.title".loc)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("lc.common.done".loc) {
                        isPresented = false
                    }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .fileImporter(isPresented: $importerPresented,
                      allowedContentTypes: importKind == .ipa ? [.ipa, .tipa] : [.dylib, .lcFramework],
                      allowsMultipleSelection: importKind == .tweaks) { picked in
            switch picked {
            case .success(let urls):
                importFiles(urls, kind: importKind)
            case .failure(let error):
                showError(error.localizedDescription)
            }
        }
        .alert("lc.common.error".loc, isPresented: $errorShow) {
            Button("lc.common.ok".loc, action: {})
        } message: {
            Text(errorInfo)
        }
        .sheet(isPresented: $shareShow) {
            if let url = result?.ipaURL {
                ActivityViewController(activityItems: [url])
            }
        }
        .onAppear {
            if !didAppear {
                didAppear = true
                LCTweakSideloader.cleanUp()
            }
            lcTweakFolders = loadTweakFolders()
        }
        .onDisappear {
            buildProgress?.cancel()
        }
    }

    private var isBusy: Bool {
        buildProgress != nil
    }

    private func pick(_ kind: ImportKind) {
        importKind = kind
        importerPresented = true
    }

    private func showError(_ message: String) {
        errorInfo = message
        errorShow = true
    }

    private func importFiles(_ urls: [URL], kind: ImportKind) {
        isImporting = true
        Task.detached(priority: .userInitiated) {
            var copies: [URL] = []
            var failure: String?
            for url in urls {
                do {
                    copies.append(try LCTweakSideloader.importCopy(of: url))
                } catch {
                    failure = error.localizedDescription
                }
            }
            let imported = copies
            let message = failure
            await MainActor.run {
                isImporting = false
                result = nil
                if kind == .ipa {
                    if let copy = imported.first {
                        ipaURL = copy
                    }
                } else {
                    tweaks += imported.map { LCTweakSideloadItem(url: $0, source: "lc.tweakSideload.fromFiles".loc) }
                }
                if let message {
                    showError(message)
                }
            }
        }
    }

    private func loadTweakFolders() -> [String] {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: LCPath.tweakPath.path)) ?? []
        return names.filter { name in
            var isDirectory: ObjCBool = false
            let path = LCPath.tweakPath.appendingPathComponent(name).path
            return fm.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue &&
                !name.hasSuffix(".framework") && !name.hasSuffix(LCTweakItem.disabledSuffix)
        }.sorted()
    }

    // Global tweaks are the ones directly in the Tweaks folder; a folder brings everything in it.
    private func addFromLiveContainer(folder: String?) {
        let found: [URL]
        let source: String
        if let folder {
            found = LCTweakSideloader.tweaks(inFolder: LCPath.tweakPath.appendingPathComponent(folder))
            source = "lc.tweakSideload.fromLCFolder %@".localizeWithFormat(folder)
        } else {
            found = LCTweakSideloader.tweaks(inFolder: LCPath.tweakPath).filter {
                $0.deletingLastPathComponent().standardizedFileURL == LCPath.tweakPath.standardizedFileURL
            }
            source = "lc.tweakSideload.globalTweaks".loc
        }
        let new = found.filter { url in !tweaks.contains(where: { $0.url == url }) }
        if new.isEmpty {
            showError("lc.tweakSideload.noTweaksFound".loc)
            return
        }
        tweaks += new.map { LCTweakSideloadItem(url: $0, source: source) }
        result = nil
    }

    private func build() {
        guard let ipaURL else { return }
        let chosen = tweaks.filter(\.isEnabled).map(\.url)
        let progress = Progress(totalUnitCount: 100)
        fraction = 0
        result = nil
        buildProgress = progress
        progressObserver = progress.observe(\.fractionCompleted) { p, _ in
            DispatchQueue.main.async {
                fraction = p.fractionCompleted
            }
        }
        Task.detached(priority: .userInitiated) {
            var built: LCTweakSideloadResult?
            var failure: String?
            do {
                built = try LCTweakSideloader.build(ipaURL: ipaURL, tweaks: chosen, progress: progress)
            } catch {
                failure = error.localizedDescription
            }
            let output = built
            let cancelled = progress.isCancelled
            let message = failure
            await MainActor.run {
                progressObserver = nil
                buildProgress = nil
                result = output
                if let message, !cancelled {
                    showError(message)
                }
            }
        }
    }

    // The same way an extra LiveContainer is installed: SideStore opens the .ipa and installs it.
    private func installWithSideStore(_ ipa: URL) {
        do {
            let bookmark = try ipa.bookmarkData(options: URL.BookmarkCreationOptions(rawValue: 1 << 11),
                                                includingResourceValuesForKeys: nil, relativeTo: nil)
            LCUtils.appGroupUserDefault.set(bookmark, forKey: "LCLaunchExtensionFileBookmark")
            isPresented = false
            // The app list can only ask about running apps once this sheet is gone.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [appModelDelegate] in
                LCUtils.openSideStore(delegate: appModelDelegate, urlStr: ipa.absoluteString)
            }
        } catch {
            showError(error.localizedDescription)
        }
    }
}
