import Intents
import os
import UIKit
import TeaThreeKit

/// SiriKit messaging, so one breath does it: "Hey Siri, message Clanker
/// saying I had a burrito for lunch." The only recipient is the
/// Clanker, so whatever name Siri heard (or none) resolves to it. Delivery is
/// the same fire-and-forget drop as the "Tell Clanker" shortcut: queued if
/// the server can't be reached.
final class SendMessageHandler: NSObject, INSendMessageIntentHandling {
    static let clanker = INPerson(
        personHandle: INPersonHandle(value: "clanker", type: .unknown),
        nameComponents: nil,
        displayName: "Clanker",
        image: nil,
        contactIdentifier: nil,
        customIdentifier: "clanker"
    )

    /// Asks for Siri access once, and teaches Siri the name "Clanker".
    /// Only with the SiriKit entitlement: without it, INPreferences raises an
    /// exception and kills the app.
    static func prepare() {
        guard isAvailable else { return }
        if INPreferences.siriAuthorizationStatus() == .notDetermined {
            INPreferences.requestSiriAuthorization { _ in }
        }
        let name = INSpeakableString(vocabularyIdentifier: "clanker", spokenPhrase: "Clanker", pronunciationHint: "clanker")
        INVocabulary.shared().setVocabulary(NSOrderedSet(object: name), of: .contactName)
    }

    /// Tells iOS a message went to Clanker in this app, so Siri learns that
    /// "message Clanker" means here rather than Messages.
    static func donate(_ text: String) {
        guard isAvailable else { return }
        let intent = INSendMessageIntent(
            recipients: [clanker], outgoingMessageType: .outgoingMessageText, content: text,
            speakableGroupName: nil, conversationIdentifier: "clanker", serviceName: nil, sender: nil, attachments: nil
        )
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .outgoing
        interaction.donate(completion: nil)
    }

    /// Whether this build's profile grants SiriKit, which "message Clanker" needs.
    static let isAvailable: Bool = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url) else { return false }
        return data.range(of: Data("com.apple.developer.siri".utf8)) != nil
    }()

    func resolveRecipients(for intent: INSendMessageIntent) async -> [INSendMessageRecipientResolutionResult] {
        let heard = (intent.recipients ?? []).map(\.displayName).joined(separator: ", ")
        Self.note("recipients: \(heard.isEmpty ? "none" : heard)")
        return [.success(with: Self.clanker)]
    }

    func resolveContent(for intent: INSendMessageIntent) async -> INStringResolutionResult {
        guard let content = intent.content?.trimmingCharacters(in: .whitespacesAndNewlines), !content.isEmpty else {
            Self.note("message: none yet, asking")
            return .needsValue()
        }
        Self.note("message: \(content.count) characters")
        return .success(with: content)
    }

    func handle(intent: INSendMessageIntent) async -> INSendMessageIntentResponse {
        guard let content = intent.content?.trimmingCharacters(in: .whitespacesAndNewlines), !content.isEmpty else {
            Self.note("send: no message")
            return INSendMessageIntentResponse(code: .failure, userActivity: nil)
        }
        let service = Shared.service
        guard service.isPaired else {
            Self.note("send: not paired")
            return INSendMessageIntentResponse(code: .failureRequiringAppLaunch, userActivity: nil)
        }
        // Siri gives up after a few seconds, and connecting can take longer.
        // So the message is saved first, under the id it's sent with: if
        // sending outlasts Siri it still goes out, now or from the outbox.
        let id = UUID().uuidString
        service.store.enqueue(content, source: .siri, id: id)
        // Whichever finishes first, the send or the timer, answers Siri. The
        // trail gets the timeout only while the send is pending, and the
        // outcome whenever it comes, before the background time ends.
        let settled = OSAllocatedUnfairLock(initialState: false)
        let code = await withCheckedContinuation { (continuation: CheckedContinuation<INSendMessageIntentResponseCode, Never>) in
            Task { @MainActor in
                await Self.withBackgroundTime {
                    let (code, outcome) = await Self.send(content, id: id, service: service)
                    let first = settled.withLock { done in
                        Self.note(outcome)
                        defer { done = true }
                        return !done
                    }
                    if first { continuation.resume(returning: code) }
                }
            }
            Task {
                try? await Task.sleep(for: .seconds(6))
                let first = settled.withLock { done in
                    if !done { Self.note("send: still going when Siri stopped waiting") }
                    defer { done = true }
                    return !done
                }
                if first { continuation.resume(returning: .success) }
            }
        }
        return INSendMessageIntentResponse(code: code, userActivity: nil)
    }

    /// Keeps the app running after Siri lets go, so a slow send can finish.
    /// If iOS ends that time first, the message stays in the outbox.
    private static func withBackgroundTime<T>(_ work: () async -> T) async -> T {
        let id = OSAllocatedUnfairLock(initialState: UIBackgroundTaskIdentifier.invalid)
        let end: @MainActor @Sendable () -> Void = {
            let ending = id.withLock { current in defer { current = .invalid }; return current }
            if ending != .invalid { UIApplication.shared.endBackgroundTask(ending) }
        }
        let started = UIApplication.shared.beginBackgroundTask(withName: "Siri message") { end() }
        id.withLock { $0 = started }
        defer { end() }
        return await work()
    }

    /// Sends one saved message: Siri's answer, and how it went for the trail.
    private static func send(_ content: String, id: String, service: TeaThreeService) async -> (INSendMessageIntentResponseCode, String) {
        do {
            try await service.copilot().send(content, source: .siri, requestID: id)
            service.store.removeFromOutbox(id: id)
            return (.success, "send: delivered")
        } catch let error as T3Error {
            switch error {
            case .unauthorized, .needsModel:
                // Kept: it goes out once the app is fixed up.
                return (.failureRequiringAppLaunch, "send: \(error.errorDescription ?? "needs the app"), saved")
            case .transport, .protocolMismatch:
                // The server may have it; the outbox resends under the same id.
                return (.success, "send: not confirmed (\(error.errorDescription ?? "no answer")), saved for later")
            default:
                service.store.removeFromOutbox(id: id)
                return (.failure, "send: refused: \(error.errorDescription ?? "unknown error")")
            }
        } catch {
            return (.success, "send: \(error.localizedDescription), saved for later")
        }
    }

    // MARK: Trail

    /// What Siri asked of the app most recently, shown in Settings, since
    /// Siri's own error ("I couldn't send the message") doesn't say which step failed.
    /// One line per step, newest last. A string so Settings can watch it with @AppStorage.
    nonisolated static let trailKey = "siri.trail"

    nonisolated static func note(_ step: String) {
        let lines = (UserDefaults.standard.string(forKey: trailKey) ?? "").split(separator: "\n").map(String.init)
        let line = "\(Date().formatted(date: .omitted, time: .standard))  \(step)"
        UserDefaults.standard.set((lines + [line]).suffix(12).joined(separator: "\n"), forKey: trailKey)
    }
}

/// Hands SiriKit intents to their in-app handlers.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handlerFor intent: INIntent) -> Any? {
        guard intent is INSendMessageIntent else { return nil }
        SendMessageHandler.note("Siri reached Clanker")
        return SendMessageHandler()
    }
}
