import Foundation

actor AssemblyAIRealtimeProvider: RealtimeTranscriptionProvider {
    private let session: URLSession
    private var requestAuthorization: RequestAuthorization?
    private var socket: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var eventHandler: (@Sendable (RealtimeTranscriptionEvent) -> Void)?
    private var turns: [String] = []
    private var turnIDs: [Int] = []
    private var terminated = false
    private var ready = false
    private var connectionError: String?
    private var language: String?
    private var pendingAudio = RealtimePendingAudioBuffer()
    private var generation = 0

    init(session: URLSession = ProviderHTTP.session) { self.session = session }

    // The v3 WS API takes keyterms_prompt as a connection query parameter
    // holding a JSON-encoded array. Server limits: at most 100 terms, each 50
    // characters or fewer (longer terms are ignored; more than 100 errors the
    // session), so both limits are enforced before the value is encoded.
    static func keytermsQueryValue(for terms: [String]) -> String? {
        var seen = Set<String>()
        let limited = terms.compactMap { term -> String? in
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 50,
                  seen.insert(trimmed.lowercased()).inserted else { return nil }
            return trimmed
        }
        .prefix(100)
        guard !limited.isEmpty else { return nil }
        let data = try? JSONSerialization.data(withJSONObject: Array(limited))
        return data.flatMap { String(data: $0, encoding: .utf8) }
    }

    func connect(
        configuration: RealtimeTranscriptionConfiguration,
        onEvent: @escaping @Sendable (RealtimeTranscriptionEvent) -> Void
    ) async throws {
        requestAuthorization = configuration.requestAuthorization
        try requestAuthorization?.check()
        await cancel()
        eventHandler = onEvent
        turns.removeAll()
        turnIDs.removeAll()
        terminated = false
        ready = false
        connectionError = nil
        language = configuration.language
        let generation = self.generation
        var components = URLComponents(string: "wss://streaming.assemblyai.com/v3/ws")!
        var query = [
            URLQueryItem(name: "sample_rate", value: String(configuration.sampleRate)),
            URLQueryItem(name: "encoding", value: "pcm_s16le"),
            URLQueryItem(name: "format_turns", value: "true"),
        ]
        query.append(URLQueryItem(name: "speech_model", value: configuration.model.isEmpty ? "universal-3-6-pro" : configuration.model))
        let keyterms = Self.keytermsQueryValue(for: configuration.preferredTerms)
        if let keyterms {
            query.append(URLQueryItem(name: "keyterms_prompt", value: keyterms))
        }
        components.queryItems = query
        // The key goes in the Authorization header (no Bearer prefix, per the
        // v3 streaming docs); a token query parameter would leak it into proxy
        // and system connection logs.
        var request = URLRequest(url: components.url!)
        request.setValue(configuration.apiKey, forHTTPHeaderField: "Authorization")
        let socket = session.webSocketTask(with: request)
        self.socket = socket
        try requestAuthorization?.check()
        let terms = keyterms.flatMap { $0.data(using: .utf8) }
            .flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
        configuration.requestTrace?.submitted(provider: "assemblyai", model: configuration.model.isEmpty ? "universal-3-6-pro" : configuration.model,
            language: nil, terms: terms, requestedTerms: configuration.preferredTerms, mechanism: "keyterms_prompt")
        socket.resume()
        receiveTask = Task { [weak self] in
            await self?.receiveLoop(socket, generation: generation)
        }
        let ready = try await RealtimeSocketSession.waitForCondition(
            timeout: .seconds(15),
            pollInterval: .milliseconds(25),
            isSatisfied: { self.ready },
            terminalError: { connectionError },
            onTick: { try ensureCurrent(socket: socket, generation: generation) }
        )
        if let connectionError {
            await cancel()
            throw BailianRealtimeError.protocolError(connectionError)
        }
        guard ready else {
            await cancel()
            throw RealtimeProviderError.timedOut(provider: "AssemblyAI")
        }
    }

    func send(pcm16: Data) async throws {
        try requestAuthorization?.check()
        guard ready, let socket, socket.state == .running else {
            appendPending(pcm16)
            return
        }
        try await socket.send(.data(pcm16), authorization: requestAuthorization)
    }

    func finish() async throws -> String {
        // Audit P2-3: leading audio truncated past the 15 s confirmation
        // budget invalidates the realtime transcript.
        if pendingAudio.leadingAudioDropped {
            await cancel()
            throw RealtimePendingAudioError.leadingAudioDropped
        }
        guard let socket else { throw RealtimeIncompleteError(partialText: joinedTranscript(), reason: "Connection closed before finalization") }
        let generation = self.generation
        try await socket.send(.string(#"{"type":"Terminate"}"#), authorization: requestAuthorization)
        try ensureCurrent(socket: socket, generation: generation)
        // Audit P2-4: shared finalize budget — falls through to best-partial
        // when `Termination` never arrives.
        let terminatedInTime = try await RealtimeSocketSession.waitForCondition(
            timeout: .seconds(RealtimeSocketSession.defaultFinalizeTimeoutSeconds),
            isSatisfied: { terminated },
            terminalError: { connectionError },
            onTick: { try ensureCurrent(socket: socket, generation: generation) }
        )
        if let connectionError {
            await cancel()
            throw BailianRealtimeError.protocolError(connectionError)
        }
        let text = joinedTranscript()
        await cancel()
        guard terminatedInTime else { throw RealtimeIncompleteError(partialText: text, reason: "AssemblyAI finalization timed out") }
        return text
    }

    func cancel() async {
        generation += 1
        receiveTask?.cancel()
        receiveTask = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        eventHandler = nil
        ready = false
        connectionError = nil
        pendingAudio = RealtimePendingAudioBuffer()
    }

    private func receiveLoop(_ socket: URLSessionWebSocketTask, generation: Int) async {
        do {
            while isCurrent(socket: socket, generation: generation), !Task.isCancelled {
                let message = try await socket.receive(timeout: .seconds(60))
                guard isCurrent(socket: socket, generation: generation), !Task.isCancelled else { return }
                let data: Data
                switch message {
                case .data(let value): data = value
                case .string(let value): data = Data(value.utf8)
                @unknown default: continue
                }
                guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let parsed = Self.parseMessage(payload) else { continue }
                switch parsed {
                case .begin:
                    ready = true
                    try await flushPendingAudio(socket, generation: generation)
                case .turn(let transcript, let endOfTurn, let isFormatted, let turnOrder):
                    if endOfTurn {
                        Self.mergeTurn(
                            transcript,
                            isFormatted: isFormatted,
                            turnOrder: turnOrder,
                            into: &turns,
                            ids: &turnIDs
                        )
                        eventHandler?(.final(joinedTranscript()))
                    } else {
                        eventHandler?(.partial(stable: joinedTranscript(), active: transcript))
                    }
                case .termination:
                    terminated = true
                    eventHandler?(.sessionFinished(joinedTranscript()))
                case .error(let message):
                    connectionError = message
                    eventHandler?(.error(message))
                }
            }
        } catch {
            if isCurrent(socket: socket, generation: generation), !Task.isCancelled,
               !RealtimeSocketSession.isBenignReceiveError(afterTerminalState: terminated) {
                connectionError = error.localizedDescription
                eventHandler?(.error(error.localizedDescription))
            }
        }
    }

    enum ServerMessage: Equatable, Sendable {
        case begin
        case turn(transcript: String, endOfTurn: Bool, isFormatted: Bool, turnOrder: Int)
        case termination
        case error(String)
    }

    // Static so fixture tests can decode real protocol samples without a socket.
    nonisolated static func parseMessage(_ payload: [String: Any]) -> ServerMessage? {
        switch payload["type"] as? String {
        case "Begin": return .begin
        case "Turn":
            guard let transcript = payload["transcript"] as? String, !transcript.isEmpty,
                  let turnOrder = payload["turn_order"] as? Int, turnOrder >= 0 else { return nil }
            return .turn(
                transcript: transcript,
                endOfTurn: payload["end_of_turn"] as? Bool == true,
                isFormatted: payload["turn_is_formatted"] as? Bool == true,
                turnOrder: turnOrder
            )
        case "Termination": return .termination
        case "Error": return .error(ProviderErrorSanitizer.message(from: (try? JSONSerialization.data(withJSONObject: payload)) ?? Data(), statusCode: 400))
        default: return nil
        }
    }

    // The formatted re-delivery of a turn replaces the unformatted duplicate
    // instead of appending it twice.
    nonisolated static func mergeTurn(
        _ transcript: String,
        isFormatted: Bool,
        turnOrder: Int,
        into turns: inout [String],
        ids: inout [Int]
    ) {
        if let index = ids.firstIndex(of: turnOrder) {
            if isFormatted { turns[index] = transcript }
        } else {
            let index = ids.firstIndex(where: { $0 > turnOrder }) ?? ids.count
            turns.insert(transcript, at: index)
            ids.insert(turnOrder, at: index)
        }
    }

    // AssemblyAI turns carry no joining hints; TranscriptJoiner drops the
    // space between CJK turns instead of gluing "你好 世界".
    private func joinedTranscript() -> String {
        turns.reduce("") { TranscriptJoiner.join($0, $1, language: language) }
    }

    private func appendPending(_ data: Data) {
        pendingAudio.append(data)
    }

    private func flushPendingAudio(_ socket: URLSessionWebSocketTask, generation: Int) async throws {
        for frame in pendingAudio.detachAll() {
            try ensureCurrent(socket: socket, generation: generation)
            try await socket.send(.data(frame), authorization: requestAuthorization)
        }
    }

    private func ensureCurrent(socket: URLSessionWebSocketTask, generation: Int) throws {
        guard isCurrent(socket: socket, generation: generation), !Task.isCancelled else {
            throw CancellationError()
        }
    }

    private func isCurrent(socket: URLSessionWebSocketTask, generation: Int) -> Bool {
        generation == self.generation && self.socket === socket
    }
}
