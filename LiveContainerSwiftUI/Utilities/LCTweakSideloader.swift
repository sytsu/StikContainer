//
//  LCTweakSideloader.swift
//  LiveContainerSwiftUI
//
//  Builds an .ipa with tweaks injected, to be sideloaded as a real app by SideStore (built-in or
//  not) or another installer, which signs everything in it.
//
//  The tweaks are copied into the app's Frameworks folder and the app's executable gets a weak
//  load command for each, so a tweak that can't load leaves the app running without it. Tweaks
//  built for jailbreaks link Cydia Substrate (or ElleKit, libsubstitute) at a jailbreak path:
//  those links are pointed at the ElleKit build LiveContainer ships, which is bundled along.
//

import Foundation

struct LCTweakSideloadItem: Identifiable, Hashable {
    let id = UUID()
    let url: URL
    // Where it came from, shown under its name.
    let source: String
    var isEnabled = true

    var name: String { url.lastPathComponent }
}

struct LCTweakSideloadResult {
    let ipaURL: URL
    let notes: [String]
    let warnings: [String]
}

enum LCTweakSideloader {
    static let workDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("TweakSideload", isDirectory: true)

    private static let substrateLoadPath = "@executable_path/Frameworks/CydiaSubstrate.framework/CydiaSubstrate"
    // What a tweak may link for hooking, all served by ElleKit's CydiaSubstrate.framework.
    private static let substrateLibraries: Set<String> = [
        "CydiaSubstrate.framework", "libsubstrate.dylib", "libsubstitute.dylib", "libsubstitute.0.dylib", "libellekit.dylib",
    ]

    // A copy of a file picked in Files, which is only readable while the picker's access lasts.
    static func importCopy(of url: URL) throws -> URL {
        let accessing = url.startAccessingSecurityScopedResource()
        defer {
            if accessing {
                url.stopAccessingSecurityScopedResource()
            }
        }
        let folder = workDirectory.appendingPathComponent("Inputs/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent(url.lastPathComponent)
        try FileManager.default.copyItem(at: url, to: copy)
        return copy
    }

    // The enabled .dylib files and frameworks in a LiveContainer tweak folder and its subfolders.
    static func tweaks(inFolder folder: URL) -> [URL] {
        let fm = FileManager.default
        var found: [URL] = []
        let names = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        for name in names where !name.hasSuffix(LCTweakItem.disabledSuffix) && name != "TweakLoader.dylib" {
            let url = folder.appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            fm.fileExists(atPath: url.path, isDirectory: &isDirectory)
            if name.hasSuffix(".framework") && isDirectory.boolValue {
                found.append(url)
            } else if isDirectory.boolValue {
                found += tweaks(inFolder: url)
            } else if name.hasSuffix(".dylib") {
                found.append(url)
            }
        }
        return found
    }

    // Runs for a while with a big app, so call it off the main thread; cancelling `progress` stops it.
    static func build(ipaURL: URL, tweaks: [URL], progress: Progress) throws -> LCTweakSideloadResult {
        let fm = FileManager.default
        progress.totalUnitCount = 100
        let extractProgress = Progress(parent: nil)
        progress.addChild(extractProgress, withPendingUnitCount: 40)
        let zipProgress = Progress(parent: nil)
        zipProgress.totalUnitCount = 1
        progress.addChild(zipProgress, withPendingUnitCount: 50)

        let staging = workDirectory.appendingPathComponent("Staging", isDirectory: true)
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: staging)
        }

        if extract(ipaURL.path, staging.path, extractProgress) != 0 {
            throw "lc.tweakSideload.extractError".loc
        }
        try checkCancelled(progress)
        let payload = staging.appendingPathComponent("Payload", isDirectory: true)
        guard let appName = ((try? fm.contentsOfDirectory(atPath: payload.path)) ?? []).first(where: { $0.hasSuffix(".app") }) else {
            throw "lc.tweakSideload.noAppError".loc
        }
        let appURL = payload.appendingPathComponent(appName, isDirectory: true)
        guard let info = NSDictionary(contentsOf: appURL.appendingPathComponent("Info.plist")),
              let executable = info["CFBundleExecutable"] as? String else {
            throw "lc.tweakSideload.noAppError".loc
        }
        let executableURL = appURL.appendingPathComponent(executable)
        var machOError: NSString?
        guard LCMachODylibDependencies(executableURL.path, &machOError) != nil else {
            throw (machOError as String?) ?? "lc.tweakSideload.noAppError".loc
        }
        if LCMachOIsEncrypted(executableURL.path) {
            throw "lc.tweakSideload.encryptedError".loc
        }

        // Copy the tweaks in.
        struct Injected {
            let name: String
            let binary: URL
            let loadPath: String
            let isFramework: Bool
        }
        let frameworks = appURL.appendingPathComponent("Frameworks", isDirectory: true)
        try fm.createDirectory(at: frameworks, withIntermediateDirectories: true)
        var injected: [Injected] = []
        var warnings: [String] = []
        var notes: [String] = []
        for tweak in tweaks {
            let name = tweak.lastPathComponent
            if injected.contains(where: { $0.name == name }) {
                warnings.append("lc.tweakSideload.duplicate %@".localizeWithFormat(name))
                continue
            }
            let isFramework = tweak.pathExtension.lowercased() == "framework"
            let destination = frameworks.appendingPathComponent(name)
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.copyItem(at: tweak, to: destination)
            var binary = destination
            var loadPath = "@executable_path/Frameworks/\(name)"
            if isFramework {
                let frameworkInfo = NSDictionary(contentsOf: destination.appendingPathComponent("Info.plist"))
                let frameworkExecutable = frameworkInfo?["CFBundleExecutable"] as? String ?? tweak.deletingPathExtension().lastPathComponent
                binary = destination.appendingPathComponent(frameworkExecutable)
                loadPath += "/\(frameworkExecutable)"
            }
            var error: NSString?
            if LCMachODylibDependencies(binary.path, &error) == nil {
                throw "lc.tweakSideload.notMachOError %@".localizeWithFormat(name) + (error.map { "\n\n\($0)" } ?? "")
            }
            injected.append(Injected(name: name, binary: binary, loadPath: loadPath, isFramework: isFramework))
        }
        let provided = Dictionary(injected.map { ($0.name, $0.loadPath) }, uniquingKeysWith: { first, _ in first })

        // Point what the tweaks link at where it is in the app.
        var needsSubstrate = false
        var linked = Set<String>()
        for item in injected {
            var replacements: [String: String] = [:]
            for dependency in LCMachODylibDependencies(item.binary.path, nil) ?? [] {
                let key = libraryKey(dependency)
                var target = dependency
                if substrateLibraries.contains(key) {
                    needsSubstrate = true
                    target = substrateLoadPath
                } else if let providedPath = provided[key] {
                    target = providedPath
                } else if isSystemLibrary(dependency) || exists(dependency, app: appURL, loader: item.binary) {
                    // Found where it is.
                } else if fm.fileExists(atPath: frameworks.appendingPathComponent(key).path) {
                    // The app has it, but the tweak looks somewhere else.
                    target = key.hasSuffix(".framework")
                        ? "@executable_path/Frameworks/\(key)/\((dependency as NSString).lastPathComponent)"
                        : "@executable_path/Frameworks/\(key)"
                } else {
                    warnings.append("lc.tweakSideload.missingDependency %@ %@".localizeWithFormat(item.name, dependency))
                }
                if target != dependency {
                    replacements[dependency] = target
                }
                linked.insert(target)
            }
            if !replacements.isEmpty, let error = LCMachOEditDylibs(item.binary.path, replacements, nil, false) {
                throw error
            }
        }

        if needsSubstrate && !fm.fileExists(atPath: frameworks.appendingPathComponent("CydiaSubstrate.framework").path) {
            let ownSubstrate = Bundle.main.bundleURL.appendingPathComponent("Frameworks/CydiaSubstrate.framework", isDirectory: true)
            if fm.fileExists(atPath: ownSubstrate.path) {
                try fm.copyItem(at: ownSubstrate, to: frameworks.appendingPathComponent("CydiaSubstrate.framework"))
                notes.append("lc.tweakSideload.substrateAdded".loc)
            } else {
                warnings.append("lc.tweakSideload.noSubstrate".loc)
            }
        }

        // Load the tweaks with the app. A framework a tweak links is loaded by that tweak.
        for item in injected where !(item.isFramework && linked.contains(item.loadPath)) {
            if let error = LCMachOEditDylibs(executableURL.path, [:], item.loadPath, true) {
                throw error
            }
        }
        try checkCancelled(progress)
        progress.completedUnitCount += 10

        let output = workDirectory.appendingPathComponent("Output", isDirectory: true)
        try? fm.removeItem(at: output)
        try fm.createDirectory(at: output, withIntermediateDirectories: true)
        var fileName = info["CFBundleDisplayName"] as? String ?? info["CFBundleName"] as? String ?? executable
        if let version = info["CFBundleShortVersionString"] as? String, !version.isEmpty {
            fileName += " \(version)"
        }
        fileName = (fileName + " (Tweaked)").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        let ipa = output.appendingPathComponent("\(fileName).ipa")
        if let error = LCWriteZipArchive(staging.path, ipa.path, zipProgress) {
            throw error
        }
        return LCTweakSideloadResult(ipaURL: ipa, notes: notes, warnings: warnings)
    }

    // Removes what earlier builds and picks left behind.
    static func cleanUp() {
        try? FileManager.default.removeItem(at: workDirectory)
    }

    private static func checkCancelled(_ progress: Progress) throws {
        if progress.isCancelled {
            throw "Cancelled"
        }
    }

    // "Foo.framework" for a framework's binary, else the file name.
    private static func libraryKey(_ path: String) -> String {
        let components = path.split(separator: "/").map(String.init)
        return components.first(where: { $0.hasSuffix(".framework") }) ?? components.last ?? path
    }

    private static func isSystemLibrary(_ path: String) -> Bool {
        return path.hasPrefix("/System/") || path.hasPrefix("/usr/lib/") || path.hasPrefix("@rpath/libswift")
    }

    // Whether a path relative to the app or to the library that links it names a file.
    private static func exists(_ path: String, app: URL, loader: URL) -> Bool {
        let fm = FileManager.default
        if path.hasPrefix("@executable_path/") {
            return fm.fileExists(atPath: app.appendingPathComponent(String(path.dropFirst("@executable_path/".count))).path)
        }
        if path.hasPrefix("@loader_path/") {
            return fm.fileExists(atPath: loader.deletingLastPathComponent().appendingPathComponent(String(path.dropFirst("@loader_path/".count))).path)
        }
        return false
    }
}
