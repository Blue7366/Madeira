// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation
import UIKit

/// An Xbox PC / Microsoft Store game the account owns or can install via Game Pass.
struct XboxOwnedGame: Codable, Identifiable, Hashable, Sendable {
    var productId: String
    var title: String
    var cover: URL?
    var wide: URL?
    var isGamePass: Bool
    var id: String { productId }
}

/// An Xbox game Madeira installed: where and how it starts.
struct XboxInstalledGame: Codable, Sendable {
    var productId: String
    var title: String
    /// The install folder, relative to drive_c ("XboxGames/<Folder>").
    var folder: String
    /// The program, relative to the install folder, with "/" separators.
    var launchExe: String
    var installBytes: Int64
    var programPath: String { folder + "/" + launchExe }
}

struct XboxDownloadProgress: Equatable, Sendable {
    enum Phase: String, Equatable, Sendable { case preparing, downloading, finishing }
    var phase: Phase = .preparing
    var doneBytes: UInt64 = 0
    var totalBytes: UInt64 = 0
    var status: String = "Preparing…"
    var fraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1, Double(doneBytes) / Double(totalBytes))
    }
}

private struct XboxAccountPayload: Decodable {
    let puid: String
    let username: String
    let gamertag: String?
}

private struct XboxLibraryPayload: Codable {
    let subscription: String?
    let items: [XboxOwnedGame]
}

private struct XboxManifestPayload: Decodable {
    let title: String
    let launchExe: String
    let installBytes: UInt64
}

@MainActor final class XboxLibrary: ObservableObject {
    static let shared = XboxLibrary()

    /// Off with `env.MADEIRA_XBOX = 0`.
    static var enabled: Bool { SteamSignIn.flag("MADEIRA_XBOX", default: true) }

    @Published private(set) var signedIn = false
    @Published private(set) var accountName: String?
    @Published private(set) var subscriptionName: String?
    @Published private(set) var owned: [XboxOwnedGame] = []
    @Published private(set) var installed: [String: XboxInstalledGame] = [:]
    @Published private(set) var refreshing = false
    @Published private(set) var libraryUpdated: Date?
    @Published var error: String?

    struct Download: Equatable {
        enum State: Equatable { case queued, active, paused, failed(String) }
        var state: State
        var progress = XboxDownloadProgress()
    }
    @Published private(set) var downloads: [String: Download] = [:]
    private var queue: [String] = []
    private var active: (id: String, task: Task<Void, Never>, cancelFlag: UnsafeMutablePointer<Int32>)?
    private var started = false
    private var xodusReady = false
    private lazy var background = SteamDownloadBackground(source: "Xbox", suffix: "xbox")

    private init() { loadInstalled() }

    var hasActiveDownload: Bool { downloads.values.contains { $0.state == .active || $0.state == .queued } }
    func game(_ productId: String) -> XboxOwnedGame? { owned.first { $0.productId == productId } }

    // MARK: Files

    static var drive: URL { LibraryModel.drive }
    static let installRoot = "XboxGames"
    private static var support: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Madeira", isDirectory: true)
    }
    private static var cacheURL: URL { support.appendingPathComponent("xbox-library.json") }
    private static var installedURL: URL { support.appendingPathComponent("xbox-installed.json") }

    static func safeName(_ text: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|\r\n\t")
        let cleaned = text.components(separatedBy: bad).joined(separator: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return cleaned.isEmpty ? "XboxGame" : cleaned
    }

    // MARK: Lifecycle & Auth

    func start() {
        guard Self.enabled, !started else { return }
        started = true
        loadCache()
        ensureInitialized()
        syncAuthState()
        if signedIn && owned.isEmpty {
            Task { await refreshLibrary(interactive: false) }
        }
    }

    func ensureInitialized() {
        guard !xodusReady else { return }
        let home = NSHomeDirectory()
        let runtime = Self.support.path
        try? FileManager.default.createDirectory(at: Self.support, withIntermediateDirectories: true)
        var errPtr: UnsafeMutablePointer<CChar>?
        let rc = madeira_xodus_init(home, runtime, &errPtr)
        if rc == 0 {
            xodusReady = true
        } else if let errPtr {
            let msg = String(cString: errPtr)
            madeira_xodus_string_free(errPtr)
            fputs("[xbox-init] \(msg)\n", stderr)
        }
    }

    func syncAuthState() {
        ensureInitialized()
        let isSigned = madeira_xodus_is_signed_in() != 0
        signedIn = isSigned
        if isSigned, let ptr = madeira_xodus_account_json() {
            let json = String(cString: ptr)
            madeira_xodus_string_free(ptr)
            if let data = json.data(using: .utf8),
               let payload = try? JSONDecoder().decode(XboxAccountPayload.self, from: data) {
                accountName = payload.gamertag ?? payload.username
            }
        } else {
            accountName = nil
        }
    }

    func loginURL(market: String = "en-US") -> URL {
        ensureInitialized()
        if let ptr = madeira_xodus_login_url(market) {
            let str = String(cString: ptr)
            madeira_xodus_string_free(ptr)
            if let url = URL(string: str) { return url }
        }
        return URL(string: "https://login.live.com/")!
    }

    enum ExchangeResult {
        case signedIn
        case inlineAuth(URL)
    }

    func exchangeDAToken(_ daJson: String, finish: Bool) async throws -> ExchangeResult {
        ensureInitialized()
        return try await Task.detached(priority: .userInitiated) {
            var inlinePtr: UnsafeMutablePointer<CChar>?
            var errPtr: UnsafeMutablePointer<CChar>?
            let rc = madeira_xodus_exchange_da_token(daJson, finish ? 1 : 0, &inlinePtr, &errPtr)
            if rc == 0 {
                return .signedIn
            } else if rc == 1, let inlinePtr {
                let urlStr = String(cString: inlinePtr)
                madeira_xodus_string_free(inlinePtr)
                if let url = URL(string: urlStr) {
                    return .inlineAuth(url)
                }
            }
            let msg: String
            if let errPtr {
                msg = String(cString: errPtr)
                madeira_xodus_string_free(errPtr)
            } else {
                msg = "Xbox sign-in failed"
            }
            throw NSError(domain: "XboxLibrary", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
        }.value
    }

    func completeSignIn() async {
        syncAuthState()
        await refreshLibrary(interactive: true)
    }

    func signOut() {
        ensureInitialized()
        madeira_xodus_sign_out()
        signedIn = false
        accountName = nil
        subscriptionName = nil
        owned = []
        libraryUpdated = nil
        try? FileManager.default.removeItem(at: Self.cacheURL)
    }

    // MARK: Library

    func refreshLibrary(interactive: Bool) async {
        guard Self.enabled else { return }
        ensureInitialized()
        syncAuthState()
        guard signedIn, !refreshing else { return }
        refreshing = true
        defer { refreshing = false }

        let market = Locale.current.region?.identifier ?? "US"
        do {
            let json = try await Task.detached(priority: .userInitiated) {
                var outPtr: UnsafeMutablePointer<CChar>?
                var errPtr: UnsafeMutablePointer<CChar>?
                let rc = madeira_xodus_fetch_library(market, &outPtr, &errPtr)
                if rc == 0, let outPtr {
                    let s = String(cString: outPtr)
                    madeira_xodus_string_free(outPtr)
                    return s
                }
                let msg = errPtr.map {
                    let s = String(cString: $0)
                    madeira_xodus_string_free($0)
                    return s
                } ?? "Failed to fetch Xbox library"
                throw NSError(domain: "XboxLibrary", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
            }.value

            if let data = json.data(using: .utf8) {
                let payload = try JSONDecoder().decode(XboxLibraryPayload.self, from: data)
                subscriptionName = payload.subscription
                owned = payload.items
                libraryUpdated = Date()
                saveCache()
                syncAuthState()
            }
        } catch {
            if interactive {
                self.error = error.localizedDescription
            }
            fputs("[xbox-library] \(error.localizedDescription)\n", stderr)
        }
    }

    // MARK: Downloads

    func install(_ productId: String) {
        guard signedIn, let game = game(productId) else { return }
        if let current = downloads[productId], current.state == .active || current.state == .queued {
            return
        }
        downloads[productId] = Download(state: .queued)
        if !queue.contains(productId) { queue.append(productId) }
        pumpQueue(titleHint: game.title)
    }

    func pause(_ productId: String) {
        if active?.id == productId, let flag = active?.cancelFlag {
            flag.pointee = 1
            active?.task.cancel()
        }
        queue.removeAll { $0 == productId }
        if var dl = downloads[productId] {
            dl.state = .paused
            downloads[productId] = dl
        }
    }

    func cancel(_ productId: String) {
        pause(productId)
        downloads.removeValue(forKey: productId)
        if installed[productId] == nil, let game = game(productId) {
            let folder = Self.drive.appendingPathComponent(Self.installRoot + "/" + Self.safeName(game.title))
            try? FileManager.default.removeItem(at: folder)
        }
    }

    func uninstall(_ productId: String) {
        if let record = installed.removeValue(forKey: productId) {
            let folder = Self.drive.appendingPathComponent(record.folder)
            try? FileManager.default.removeItem(at: folder)
            saveInstalled()
        }
    }

    func reconcileSession() {
        // Keep auth/queue state fresh after returning from a game or background.
        if started { syncAuthState() }
    }

    static func clearEnvironment() {
        unsetenv("XODUS_SOCKET")
    }

    func prepareLaunch(_ entry: LibraryEntry) {
        guard entry.xboxProductID != nil else { return }
        ensureInitialized()
        let runtimeDir = Self.support.path
        setenv("XDG_RUNTIME_DIR", runtimeDir, 1)
        setenv("XODUS_SOCKET", runtimeDir + "/xodus.sock", 1)
    }

    private func pumpQueue(titleHint: String? = nil) {
        guard active == nil, let nextId = queue.first else { return }
        queue.removeFirst()
        guard let game = game(nextId) else {
            downloads.removeValue(forKey: nextId)
            pumpQueue()
            return
        }

        let folderRel = Self.installRoot + "/" + Self.safeName(game.title)
        let destURL = Self.drive.appendingPathComponent(folderRel, isDirectory: true)
        let market = Locale.current.region?.identifier ?? "US"
        let cancelFlag = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        cancelFlag.initialize(to: 0)

        downloads[nextId] = Download(state: .active, progress: XboxDownloadProgress(phase: .preparing, doneBytes: 0, totalBytes: 0, status: "Preparing…"))
        background.downloadStarted(appID: 0, name: game.title)

        let task = Task {
            let result = await Task.detached(priority: .utility) { () -> Result<XboxManifestPayload, Error> in
                final class Box {
                    let id: String
                    init(id: String) { self.id = id }
                }
                let box = Unmanaged.passRetained(Box(id: nextId))
                defer { box.release() }

                let cb: MadeiraXodusProgressCallback = { ctx, done, total, statusPtr in
                    guard let ctx else { return }
                    let box = Unmanaged<Box>.fromOpaque(ctx).takeUnretainedValue()
                    let id = box.id
                    let status = statusPtr.map { String(cString: $0) } ?? "Downloading…"
                    Task { @MainActor in
                        guard var dl = XboxLibrary.shared.downloads[id], dl.state == .active else { return }
                        dl.progress = XboxDownloadProgress(
                            phase: total > 0 ? .downloading : .preparing,
                            doneBytes: done,
                            totalBytes: total,
                            status: status
                        )
                        XboxLibrary.shared.downloads[id] = dl
                        XboxLibrary.shared.background.progress(doneBytes: done, totalBytes: total)
                    }
                }

                var manifestPtr: UnsafeMutablePointer<CChar>?
                var errPtr: UnsafeMutablePointer<CChar>?
                let rc = madeira_xodus_install_game(
                    nextId,
                    destURL.path,
                    market,
                    cb,
                    box.toOpaque(),
                    cancelFlag,
                    &manifestPtr,
                    &errPtr
                )
                if rc == 0, let manifestPtr {
                    let json = String(cString: manifestPtr)
                    madeira_xodus_string_free(manifestPtr)
                    if let data = json.data(using: .utf8),
                       let parsed = try? JSONDecoder().decode(XboxManifestPayload.self, from: data) {
                        return .success(parsed)
                    }
                }
                let msg = errPtr.map {
                    let s = String(cString: $0)
                    madeira_xodus_string_free($0)
                    return s
                } ?? "Xbox download failed"
                return .failure(NSError(domain: "XboxLibrary", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg]))
            }.value

            cancelFlag.deallocate()
            self.active = nil

            switch result {
            case .success(let manifest):
                let record = XboxInstalledGame(
                    productId: nextId,
                    title: manifest.title.isEmpty ? game.title : manifest.title,
                    folder: folderRel,
                    launchExe: manifest.launchExe,
                    installBytes: Int64(manifest.installBytes)
                )
                self.installed[nextId] = record
                self.saveInstalled()
                self.downloads.removeValue(forKey: nextId)
                let entry = LibraryModel.shared.xboxEntry(record)
                LibraryModel.shared.save(entry)
                self.background.downloadEnded(appID: 0, name: game.title, outcome: .completed, queueEmpty: self.queue.isEmpty)
            case .failure(let err):
                let outcome: SteamDownloadBackground.Outcome
                if self.downloads[nextId]?.state != .paused {
                    self.downloads[nextId] = Download(state: .failed(err.localizedDescription))
                    outcome = .failed(err.localizedDescription)
                } else {
                    outcome = .paused
                }
                self.background.downloadEnded(appID: 0, name: game.title, outcome: outcome, queueEmpty: self.queue.isEmpty)
            }
            self.pumpQueue()
        }

        active = (nextId, task, cancelFlag)
    }

    // MARK: Persistence

    private func loadCache() {
        guard let data = try? Data(contentsOf: Self.cacheURL) else { return }
        if let payload = try? JSONDecoder().decode(XboxLibraryPayload.self, from: data) {
            subscriptionName = payload.subscription
            owned = payload.items
        } else if let items = try? JSONDecoder().decode([XboxOwnedGame].self, from: data) {
            owned = items
        }
    }

    private func saveCache() {
        try? FileManager.default.createDirectory(at: Self.support, withIntermediateDirectories: true)
        let payload = XboxLibraryPayload(subscription: subscriptionName, items: owned)
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: Self.cacheURL, options: .atomic)
        }
    }

    private func loadInstalled() {
        guard let data = try? Data(contentsOf: Self.installedURL),
              let records = try? JSONDecoder().decode([String: XboxInstalledGame].self, from: data) else { return }
        installed = records
    }

    private func saveInstalled() {
        try? FileManager.default.createDirectory(at: Self.support, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(installed) {
            try? data.write(to: Self.installedURL, options: .atomic)
        }
    }
}
