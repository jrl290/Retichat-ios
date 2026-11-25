//
//  RfedCollect.swift
//  Retichat
//
//  What RFed holds for this device, collected as the home node's hello lists
//  it (RFed-spec-next RFed.md §3.2), in one order (James, 2026-11-05:
//  "distro and propagation should be first"): the Distro queue, then LXMF,
//  then the channels; over a slow route only those with push on, the ones
//  RFed wakes this device for, and the others wait until they are opened
//  (RfedHello).
//
//  It is how a device that holds no link to RFed (RfedLink.holdsNoLink)
//  collects: on a wake from RFed over the mesh (MeshWake.swift), and at the
//  6-hour check. A link the device opens for its requests says the hello
//  itself. The collection is one run on rfed.link (RfedLink.holding): the link
//  opens once for it and closes when it ends.
//
//  One collection at a time. A link that opens while one runs was opened by
//  it, and is covered by it; a wake while one runs may name a message stored
//  after its pulls passed, so the collection runs once more when it ends.
//
//  The backup node (RFed-spec-next RFed.md §7.3; RfedBackup): each
//  collection links home again, and that link is judged; one that cannot be
//  made activates the backup, whose run collects next. A wake that names the
//  backup collects there too.
//

import Foundation
import UIKit

final class RfedCollect {
    private let repository: ChatRepository
    private let channelClient: RfedChannelClient
    private var turns = Turns()
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// A wake named the backup node: the next collection goes there too.
    private var backupNamed = false

    init(repository: ChatRepository, channelClient: RfedChannelClient) {
        self.repository = repository
        self.channelClient = channelClient
    }

    /// Collect, unless a collection runs. `why` is for the log; `linkOpened`:
    /// asked by a link opening; `naming`: the link address of the node a
    /// wake names (home's or the backup's, §6.3).
    func request(why: String, linkOpened: Bool = false, naming node: Data? = nil) {
        if let node, RfedBackup.shared.isBackup(link: node) { backupNamed = true }
        guard turns.ask(linkOpened: linkOpened) else { return }
        beginBackgroundTime()
        Task {
            var reason = why
            repeat {
                await collect(why: reason)
                reason = "a wake came while collecting"
            } while turns.next()
            // Paths and ratchets learned, kept before iOS suspends the app.
            repository.persist()
            endBackgroundTime()
        }
    }

    /// The hello on the home node's link, said again or on a link opened for
    /// it: its answer lists what waits, and RfedHello pulls it in James's
    /// order (RFed-spec-next RFed.md §3.2). Returns when that run has ended.
    private func collect(why: String) async {
        let prefs = UserPreferences.shared
        let named = backupNamed
        backupNamed = false
        // A wake that names the backup: there with the hello it is owed (RfedBackup.woken).
        let backup = prefs.effectiveRfedBackupNodeIdentityHash
        if named, RfedBackup.shared.woken(naming: backup, sayHello: false) {
            print("[RfedCollect] collecting at the backup node (\(why)): the hello says what waits")
            await RfedHello.shared.collect(nodeHex: backup)
        }
        // Home, linked again at each wake: a link that cannot be made turns to the backup (§7.3).
        let node = prefs.effectiveRfedNodeIdentityHash
        print("[RfedCollect] collecting (\(why)): the hello says what waits")
        RfedBackup.shared.linkingHome()
        await RfedHello.shared.collect(nodeHex: node)
        let inUse = prefs.rfedNodeInUse
        if inUse != RfedLink.normal(node), !named {
            print("[RfedCollect] home could not be linked: collecting at the backup node in its place")
            await RfedHello.shared.collect(nodeHex: inUse)
        }
    }

    /// Time to finish when the app is in the background. iOS may still
    /// suspend it; the collection goes on when the app resumes.
    private func beginBackgroundTime() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "RfedCollect") { [weak self] in
            MainActor.assumeIsolated { self?.endBackgroundTime() }
        }
    }

    private func endBackgroundTime() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    /// One collection at a time; a wake while one runs has it run once more.
    struct Turns {
        private var running = false
        private var again = false

        /// True: the caller collects. False: the running collection covers
        /// it, or runs again for it.
        mutating func ask(linkOpened: Bool) -> Bool {
            if running {
                if !linkOpened { again = true }
                return false
            }
            running = true
            return true
        }

        /// Whether to collect again; when not, the collection has ended.
        mutating func next() -> Bool {
            if again {
                again = false
                return true
            }
            running = false
            return false
        }
    }
}
