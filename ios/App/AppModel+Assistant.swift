import Combine
import Foundation
import PendantKit

extension AppModel {
    func makeAssistant() -> Assistant {
        #if targetEnvironment(simulator)
        let assistant = MadeUpAssistant.what == nil ? realAssistant() : MadeUpAssistant.make()
        #else
        let assistant = realAssistant()
        #endif
        assistant.note = { [journal] in journal.note($0) }
        assistant.turned = { [quick, clips] in
            quick.holdChanged()
            clips.lookAgain()
        }
        assistant.microphoneIsTaken = { [weak self] in
            guard let self else { return "The app is closing." }
            if glasses.isOn { return "A personal note is running. Type your question." }
            return live.isBusy ? "The live text is on. Type your question." : nil
        }
        assistant.headset = { [weak self] in self?.glasses.headset?.id }
        assistant.willSound = { [player] in player.stop() }
        assistant.willDelete = { [weak self] in try self?.sounds.willDelete($0) }
        assistant.closed = { [weak self] in self?.sounds.changed() }
        #if targetEnvironment(simulator)
        let isMadeUp = MadeUpAssistant.what != nil
        #else
        let isMadeUp = false
        #endif
        if !isMadeUp {
            assistant.knownSince = { [weak self] in self?.seen.since }
            assistant.sources = { [weak self] in self?.recordingsForTheAssistant }
            assistantTools.note = { [journal] in journal.note($0) }
            assistant.extras = assistantTools
            assistantTools.askMac = { [weak self] in
                guard let link = self?.library.link else { throw MacError.problem("no-link") }
                return try await MacClient(link).assistantOffer()
            }
        }
        // A recording that the person plays goes before the voice.
        assistantPlayer = player.$isPlaying.sink { [weak assistant] in if $0 { assistant?.playerBegan() } }
        return assistant
    }

    /// All that this iPhone knows now. `AssistantSources` decides what may go out.
    var recordingsForTheAssistant: AssistantSources {
        AssistantSources(library: sounds.knowsDeletions ? library.ofTheMac : nil, libraryCame: library.date, changes: library.changes?.items, shown: library.recordings, deleted: sounds.deletedHere,
                         sessions: Set(assistant.sessions.map(\.id)), seen: seen.rows, local: library.local, texts: quick.texts,
                         sounds: glasses.recordings.map { .init(recording: $0, device: Glasses.device, lines: clips.lines(of: $0.id)) }, live: live.lines + live.changing, lastLiveNote: glasses.liveNote, noteDevice: Glasses.device, knownSince: seen.since)
    }

    private func realAssistant() -> Assistant {
        let wire = assistantWire, tokens = chatGPTTokens, keys = AssistantKeys.keychain
        let ear = RealEar(note: { [journal] in journal.note($0) }) { [engine] in
            await engine.idle() // the drafts stop for the question
            guard case .ready(let name) = await engine.language() else { return nil }
            return name
        }
        return Assistant(ear: ear, mouth: RealMouth(), keys: keys) { provider in
            switch provider {
            case .chatGPT: ChatGPTService(wire: wire) { try await tokens.token() }
            case .claude: ClaudeService(wire: wire) {
                guard let key = try keys.load(.claude) else { throw AssistantProblem.notSignedIn }
                return String(decoding: key, as: UTF8.self)
            }
            }
        }
    }

    func makeChatGPT() -> ChatGPTConnection {
        let connection = ChatGPTConnection(assistant: assistant, wire: assistantWire, tokens: chatGPTTokens)
        connection.note = { [journal] in journal.note($0) }
        return connection
    }

    /// Its closed sessions go to the Mac with the sound of all devices.
    var assistantSource: SoundSource {
        SoundSource(outbox: RecordingOutbox(parts: assistant.store.parts, notes: Storage.notes.appendingPathComponent("assistant-sent", isDirectory: true)))
    }
}
