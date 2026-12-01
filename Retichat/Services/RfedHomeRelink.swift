//
//  RfedHomeRelink.swift
//  Retichat
//
//  A request on home's rfed.link that gets no answer links home again, once
//  (James, 2026-11-30: "Yes, fix them"). That day the home node stopped
//  answering requests on the links clients already held, while a link opened
//  afresh was answered at once; this app kept its link, and every request on
//  it went unanswered until the app was restarted.
//
//  The rule, as the web client has it (Retichat-js 272191e): when a request
//  on the link this device holds to its home node, while home is the node in
//  use, gets no answer within its own deadline (5 s on a fast route,
//  DESIGN_PRINCIPLES.md §1), that link is closed and home is linked again:
//  once, on that event, with no timer of its own. The request is not sent
//  again: its caller has its failure, as before, and the next event or the
//  user's next action uses the new link, which says its hello as every new
//  link does. The link so opened is marked: a request on it that gets no
//  answer either is handled as before, with no second relink, until a request
//  on it other than its hello is answered.
//
//  Never on a slow route: a request there has no deadline of ours, so it is
//  never unanswered in this sense; its own failure already tears the link
//  down (app-links `request_failed`), and the next request opens a fresh one.
//  Never the hello: app-links says it on each new link, never through
//  RfedLink.request, and a hello that goes unanswered is RfedBackup's
//  (RFed-spec-next RFed.md §7.3). Not the backup's link while it serves, and
//  not while RfedBackup judges home's link (a start or a wake): the hello said
//  there decides, and closing the link under it would end it unanswered, a
//  home down of this app's own making. Nor does the close for a relink count
//  as a link that went down: RfedLink does not tell RfedBackup of it.
//
//  The decision alone lives here (Foundation only, no stack; with LxmfClient's
//  AppLinkRequestOutcome, how the FFI reports a request's end), so
//  tests/RfedHomeRelinkTests.swift runs it; RfedLink keeps one per node and
//  does what it decides.
//

import Foundation

/// The relink rule's state for one node's rfed.link.
nonisolated struct RfedHomeRelink: Equatable {
    /// How a request on the link ended, as far as the rule goes.
    enum Outcome: Equatable {
        /// The node answered it (a refusal is an answer too).
        case answered
        /// No answer within the request's own deadline; the link was left as it was.
        case unanswered
        /// Anything else: the request's own failure (app-links tore the link
        /// down under it), no link ACTIVE in time, or not sent at all.
        case failed

        /// The rule's reading of how the FFI reported the request's end
        /// (LxmfClient's `AppLinkRequestOutcome`).
        init(_ request: AppLinkRequestOutcome) {
            switch request {
            case .answered: self = .answered
            case .unanswered: self = .unanswered
            case .failed, .notSent: self = .failed
            }
        }
    }

    /// Why a request's outcome changes nothing.
    enum Reason: Equatable {
        /// Not home's link, or home is not the node in use (the backup serves).
        case notHome
        /// It went on a link that has been replaced since: closed for a relink,
        /// or gone down. Several requests unanswered together relink once.
        case oldLink
        /// Answered on an unmarked link, or a failure other than no answer.
        case asBefore
        /// No answer on the link a relink opened, before any request there
        /// was answered: handled as before, with no second relink.
        case marked
        /// RfedBackup judges home's link (a start or a wake): the hello said
        /// there decides whether home is down.
        case judging
    }

    /// What RfedLink does after a request's outcome.
    enum Decision: Equatable {
        /// Close home's link and link home again, now.
        case relink
        /// A request on the link a relink opened was answered: the mark ends,
        /// and a later request with no answer may relink once again.
        case markEnded
        /// Nothing beyond the handling there was before this rule.
        case nothing(Reason)
    }

    /// The link's generation: a new one each time it is closed for a relink
    /// or goes down otherwise. An outcome counts only on the generation its
    /// request was sent on.
    private(set) var generation: UInt64 = 0
    /// The generation a relink opened, until a request on it is answered.
    private(set) var markedGeneration: UInt64?
    /// The closes made for a relink whose event (NONE) is still to come.
    /// Until it comes, every down event is the replaced link's: app-links
    /// reports nothing more of a link once it is closed, and the new link's
    /// events come after the close's.
    private(set) var ownClosesToCome = 0

    /// Whether the link now held is one a relink opened, with no request on
    /// it answered yet.
    var marked: Bool { markedGeneration == generation }

    /// The outcome of a request sent on generation `sentOn`. `homeInUse`: the
    /// request went on home's link, and home is the node in use.
    /// `judging`: RfedBackup is judging home's link now.
    mutating func decide(_ outcome: Outcome, sentOn: UInt64, homeInUse: Bool, judging: Bool) -> Decision {
        guard homeInUse else { return .nothing(.notHome) }
        guard sentOn == generation else { return .nothing(.oldLink) }
        switch outcome {
        case .answered:
            guard marked else { return .nothing(.asBefore) }
            markedGeneration = nil
            return .markEnded
        case .failed:
            return .nothing(.asBefore)
        case .unanswered:
            if marked { return .nothing(.marked) }
            if judging { return .nothing(.judging) }
            generation &+= 1
            markedGeneration = generation
            return .relink
        }
    }

    /// RfedLink closes the link for the relink decided. `reported`: app-links
    /// reports that close at once, as NONE (it held the link: the status
    /// read before the close was not NONE).
    mutating func closing(reported: Bool) {
        if reported { ownClosesToCome += 1 }
    }

    /// The link went down: closed (NONE, `closed`) or failed (DISCONNECTED).
    /// True while a relink's close is still to be reported, and for that
    /// report itself: the replaced link's events, no link that went down, so
    /// RfedBackup is not told. Otherwise a new generation: an outcome still
    /// to come is from the link that went, and a mark goes with its link.
    mutating func linkDown(closed: Bool) -> Bool {
        if ownClosesToCome > 0 {
            if closed { ownClosesToCome -= 1 }
            return true
        }
        generation &+= 1
        return false
    }

    /// The stack stopped: an outcome still to come is from a link of the old
    /// stack, and a close's event may never come.
    mutating func stackStopped() {
        generation &+= 1
        markedGeneration = nil
        ownClosesToCome = 0
    }
}
