import Perception
import Foundation
import OpenScreensCore

/// The app's asking for a star: where the question stands and whether it is
/// on show.
///
/// ``SupportPrompt`` holds the rule. This keeps what it decides in the
/// settings, follows the links, and leaves tests and demonstrations out of
/// it. Nothing here is sent anywhere: whether a star was given is not known
/// to the app, only that its link was followed.
@Perceptible
public final class SupportModel {
    @PerceptionIgnored private let settings: AppSettings
    /// A test or a demonstration, where nothing is counted and nothing asked.
    /// A test of the question itself turns this off.
    @PerceptionIgnored var isQuiet: Bool

    /// Thanks are on show: the link was followed from the question, and
    /// what is left to say is who to follow.
    public private(set) var isThanking = false
    /// The app has asked in another place since it was opened, which is
    /// enough for one run of it.
    var hasAskedThisRun = false

    init(settings: AppSettings, isQuiet: Bool) {
        self.settings = settings
        self.isQuiet = isQuiet
        #if DEBUG
        // Lets a scripted launch show the question, or its thanks, for a
        // picture of it and to try its buttons. The question is made due in
        // the settings, so that what is tried is what people get.
        switch ProcessInfo.processInfo.environment["OPENSCREENS_SUPPORT"] {
        case "ask":
            self.isQuiet = false
            var prompt = SupportPrompt()
            let wait = SupportPrompt.Rule.timeBeforeAsking
            let sessions = SupportPrompt.Rule.sessionsBeforeAsking
            for index in 0..<sessions {
                prompt.sessionUsed(
                    connectedFor: SupportPrompt.Rule.usefulSessionLength,
                    at: .now - Double(sessions - index) * wait)
            }
            settings.supportPrompt = prompt
        case "thanks":
            self.isQuiet = false
            isThanking = true
        case "count":
            // Counts the sessions of a scripted launch as it would anyone's.
            self.isQuiet = false
        default:
            break
        }
        #endif
    }

    /// What the library shows of the question, if anything.
    public enum Showing: Equatable, Sendable {
        case question
        case thanks
    }

    public var showing: Showing? {
        guard !isQuiet, !hasAskedThisRun else { return nil }
        if isThanking { return .thanks }
        return settings.supportPrompt.isAsking ? .question : nil
    }

    /// Whether the link to the project's page has been followed from the
    /// app before. Where it has, the app points to it without asking.
    public var hasFollowedStarLink: Bool {
        settings.supportPrompt.starLinkFollowed != nil
    }

    /// A session was closed by its user while it was connected, or the app
    /// was left with it open.
    ///
    /// - Returns: Whether it was counted, which a session is once.
    @discardableResult
    func sessionUsed(connectedFor duration: TimeInterval) -> Bool {
        guard !isQuiet else { return false }
        return settings.supportPrompt.sessionUsed(connectedFor: duration)
    }

    /// The link to the project's page was followed.
    ///
    /// - Parameter fromQuestion: From the question in the library, which
    ///   then says thanks in the same place.
    public func followedStarLink(fromQuestion: Bool = false) {
        guard !isQuiet else { return }
        if fromQuestion { isThanking = true }
        settings.supportPrompt.followStarLink()
    }

    /// The answer to the question was "not now".
    public func notNow() {
        guard !isQuiet else { return }
        settings.supportPrompt.decline()
    }

    /// The thanks have been read.
    public func done() {
        isThanking = false
    }
}
