import AVFoundation
import Foundation

/// Transcribes/translates audio files using Groq's Whisper API.
enum WhisperAPI {

    private static let spellingGuidePrefixes = ["spelling guide:", "spelling guide："]
    private static let singleTermEchoMinDurationSeconds: TimeInterval = 6.0

    private enum PromptEchoKind {
        case none
        case full
        case partialBoundary
    }
    
    /// Transcribe an audio file (keep original language)
    static func transcribe(
        fileURL: URL,
        apiKey: String,
        model: String = "whisper-large-v3-turbo",
        language: String? = nil,
        prompt: String? = nil,
        completion: @escaping (String) -> Void
    ) {
        callWhisperWithFallback(
            endpoint: "transcriptions",
            fileURL: fileURL,
            apiKey: apiKey,
            model: model,
            language: language,
            prompt: prompt,
            completion: completion
        )
    }
    
    /// Translate audio to English (any language → English)
    /// Note: whisper-large-v3-turbo doesn't support translate, must use whisper-large-v3
    static func translate(
        fileURL: URL,
        apiKey: String,
        model: String = "whisper-large-v3",
        prompt: String? = nil,
        completion: @escaping (String) -> Void
    ) {
        callWhisperWithFallback(
            endpoint: "translations",
            fileURL: fileURL,
            apiKey: apiKey,
            model: "whisper-large-v3",  // force v3, turbo doesn't support translate
            language: nil,  // translations endpoint doesn't use language
            prompt: prompt,
            completion: completion
        )
    }

    // MARK: - Prompt-Echo Detection & Retry

    static func isPromptEcho(
        _ text: String,
        prompt: String?,
        audioDurationSeconds: TimeInterval? = nil
    ) -> Bool {
        classifyPromptEcho(text, prompt: prompt, audioDurationSeconds: audioDurationSeconds) != .none
    }

    /// Executes a transcription request and retries once without `prompt` if Whisper echoed the prompt.
    /// `perform` passes `nil` on request failure and `""` on an empty response.
    static func transcribeWithPromptEchoFallback(
        prompt: String?,
        audioDurationSeconds: TimeInterval?,
        perform: @escaping (String?, @escaping (String?) -> Void) -> Void,
        completion: @escaping (String) -> Void
    ) {
        perform(prompt) { firstResult in
            guard let firstText = firstResult,
                  !firstText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                completion("")
                return
            }
            guard let activePrompt = prompt, !activePrompt.isEmpty else {
                completion(firstText)
                return
            }

            let echoKind = classifyPromptEcho(
                firstText,
                prompt: activePrompt,
                audioDurationSeconds: audioDurationSeconds
            )
            guard echoKind != .none else {
                completion(firstText)
                return
            }

            Log.info("⚠️ Whisper prompt echo detected (\(firstText.prefix(60))), retrying without prompt...")
            perform(nil) { retryResult in
                switch (retryResult, echoKind) {
                case (.some(let text), _):
                    completion(text)
                case (.none, .full):
                    completion("")
                case (.none, .partialBoundary), (.none, .none):
                    completion(firstText)
                }
            }
        }
    }

    private static func classifyPromptEcho(
        _ text: String,
        prompt: String?,
        audioDurationSeconds: TimeInterval?
    ) -> PromptEchoKind {
        let parsed = parsePromptTerms(from: prompt)
        guard !parsed.ordered.isEmpty else { return .none }

        let foldedText = fold(text)
        guard !foldedText.isEmpty else { return .none }

        if parsed.hasSpellingGuidePrefix,
           spellingGuidePrefixes.contains(where: { foldedText.hasPrefix($0) }) {
            return .full
        }

        if let matchedCount = fullCoverageMatchCount(in: foldedText, termsLongestFirst: parsed.longestFirst) {
            if matchedCount >= 2 {
                return .full
            }
            if matchedCount == 1,
               let duration = audioDurationSeconds,
               duration >= singleTermEchoMinDurationSeconds {
                return .full
            }
        }

        if parsed.ordered.count >= 2 {
            let segments = sentenceSegments(of: foldedText)
            if segments.count >= 2,
               let first = segments.first,
               let last = segments.last,
               matchesAdjacentPromptRun(first, orderedTerms: parsed.ordered)
                || matchesAdjacentPromptRun(last, orderedTerms: parsed.ordered) {
                return .partialBoundary
            }
        }

        return .none
    }

    private static func parsePromptTerms(
        from prompt: String?
    ) -> (hasSpellingGuidePrefix: Bool, ordered: [String], longestFirst: [String]) {
        guard let prompt else { return (false, [], []) }
        let folded = fold(prompt)
        guard !folded.isEmpty else { return (false, [], []) }

        var body = folded
        var hasPrefix = false
        for prefix in spellingGuidePrefixes where body.hasPrefix(prefix) {
            body = String(body.dropFirst(prefix.count))
            hasPrefix = true
            break
        }

        let delimiterSet = CharacterSet(charactersIn: ",，;；\r\n")
        var seen = Set<String>()
        var ordered: [String] = []
        for piece in body.components(separatedBy: delimiterSet) {
            let cleaned = trimSeparators(piece)
            guard !cleaned.isEmpty, seen.insert(cleaned).inserted else { continue }
            ordered.append(cleaned)
        }
        return (hasPrefix, ordered, ordered.sorted { $0.count > $1.count })
    }

    private static func fullCoverageMatchCount(in text: String, termsLongestFirst: [String]) -> Int? {
        var index = text.startIndex
        var count = 0

        while index < text.endIndex {
            while index < text.endIndex, isSeparator(text[index]) {
                index = text.index(after: index)
            }
            if index == text.endIndex { break }

            var matchedEnd: String.Index?
            for term in termsLongestFirst where text[index...].hasPrefix(term) {
                let candidateEnd = text.index(index, offsetBy: term.count)
                if let firstChar = term.first, isASCIIAlphanumeric(firstChar),
                   index > text.startIndex, isASCIIAlphanumeric(text[text.index(before: index)]) {
                    continue
                }
                if let lastChar = term.last, isASCIIAlphanumeric(lastChar),
                   candidateEnd < text.endIndex, isASCIIAlphanumeric(text[candidateEnd]) {
                    continue
                }
                matchedEnd = candidateEnd
                break
            }

            guard let nextIndex = matchedEnd else { return nil }
            index = nextIndex
            count += 1
        }

        return count > 0 ? count : nil
    }

    private static func sentenceSegments(of text: String) -> [String] {
        let hardTerminators: Set<Character> = ["。", "!", "！", "?", "？", "\n", "\r"]
        var segments: [String] = []
        var current = ""
        var index = text.startIndex

        while index < text.endIndex {
            let ch = text[index]
            let nextIndex = text.index(after: index)
            let isPeriodBoundary = ch == "." && (nextIndex == text.endIndex || text[nextIndex].isWhitespace)
            if hardTerminators.contains(ch) || isPeriodBoundary {
                let cleaned = trimSeparators(current)
                if !cleaned.isEmpty { segments.append(cleaned) }
                current = ""
            } else {
                current.append(ch)
            }
            index = nextIndex
        }

        let tail = trimSeparators(current)
        if !tail.isEmpty { segments.append(tail) }
        return segments
    }

    private static func matchesAdjacentPromptRun(_ segment: String, orderedTerms: [String]) -> Bool {
        let parts = segment
            .components(separatedBy: CharacterSet(charactersIn: ",，"))
            .map(trimSeparators)
            .filter { !$0.isEmpty }
        guard parts.count >= 2, parts.count <= orderedTerms.count else { return false }

        for start in 0...(orderedTerms.count - parts.count) {
            if Array(orderedTerms[start..<(start + parts.count)]) == parts {
                return true
            }
        }
        return false
    }

    private static func fold(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).folding(
            options: [.caseInsensitive, .diacriticInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        )
    }

    private static func trimSeparators(_ value: String) -> String {
        var result = value[...]
        while let first = result.first, isSeparator(first) {
            result = result.dropFirst()
        }
        while let last = result.last, isSeparator(last) {
            result = result.dropLast()
        }
        return String(result)
    }

    private static func isSeparator(_ ch: Character) -> Bool {
        ch.unicodeScalars.allSatisfy {
            CharacterSet.whitespacesAndNewlines.contains($0)
                || CharacterSet.punctuationCharacters.contains($0)
                || CharacterSet.symbols.contains($0)
        }
    }

    private static func isASCIIAlphanumeric(_ ch: Character) -> Bool {
        ch.isASCII && (ch.isLetter || ch.isNumber)
    }

    private static func audioDurationSeconds(for fileURL: URL) -> TimeInterval? {
        guard let audioFile = try? AVAudioFile(forReading: fileURL) else { return nil }
        let sampleRate = audioFile.fileFormat.sampleRate
        guard sampleRate > 0 else { return nil }
        return Double(audioFile.length) / sampleRate
    }
    
    // MARK: - Private

    private static func callWhisperWithFallback(
        endpoint: String,
        fileURL: URL,
        apiKey: String,
        model: String,
        language: String?,
        prompt: String?,
        completion: @escaping (String) -> Void
    ) {
        let duration = audioDurationSeconds(for: fileURL)
        transcribeWithPromptEchoFallback(
            prompt: prompt,
            audioDurationSeconds: duration,
            perform: { attemptPrompt, attemptCompletion in
                callWhisper(
                    endpoint: endpoint,
                    fileURL: fileURL,
                    apiKey: apiKey,
                    model: model,
                    language: language,
                    prompt: attemptPrompt,
                    completion: attemptCompletion
                )
            },
            completion: completion
        )
    }
    
    private static func callWhisper(
        endpoint: String,
        fileURL: URL,
        apiKey: String,
        model: String,
        language: String?,
        prompt: String?,
        isRetry: Bool = false,
        completion: @escaping (String?) -> Void
    ) {
        guard let url = URL(string: "https://api.groq.com/openai/v1/audio/\(endpoint)") else {
            completion(nil)
            return
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 60
        
        let boundary = "TypeFish-\(UUID().uuidString)"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        
        var body = Data()
        
        // model
        body.appendField(boundary: boundary, name: "model", value: model)
        
        // language (transcriptions only)
        if let lang = language, !lang.isEmpty {
            body.appendField(boundary: boundary, name: "language", value: lang)
        }
        
        // prompt
        if let prompt = prompt, !prompt.isEmpty {
            body.appendField(boundary: boundary, name: "prompt", value: prompt)
        }
        
        // file
        guard let fileData = try? Data(contentsOf: fileURL) else {
            Log.info("⚠️ Failed to read audio file: \(fileURL.path)")
            completion(nil)
            return
        }
        
        let ext = fileURL.pathExtension.lowercased()
        let mimeType = ext == "m4a" ? "audio/mp4" : "audio/wav"
        
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"audio.\(ext)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: \(mimeType)\r\n\r\n".data(using: .utf8)!)
        body.append(fileData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        
        request.httpBody = body
        
        let startTime = CFAbsoluteTimeGetCurrent()
        let mode = endpoint == "translations" ? "🌐 Translate" : "🎯 Whisper"
        Log.info("\(mode): uploading \(fileData.count / 1024)KB...")
        
        URLSession.shared.dataTask(with: request) { data, response, error in
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            
            if let error = error {
                Log.info("❌ \(mode) error: \(error.localizedDescription)")
                // Auto-retry once on timeout
                if !isRetry && error.localizedDescription.contains("timed out") {
                    Log.info("🔄 \(mode): retrying after timeout...")
                    callWhisper(endpoint: endpoint, fileURL: fileURL, apiKey: apiKey, model: model, language: language, prompt: prompt, isRetry: true, completion: completion)
                    return
                }
                completion(nil)
                return
            }
            
            guard let data = data else {
                Log.info("❌ \(mode): no response")
                completion(nil)
                return
            }
            
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let text = json["text"] as? String {
                Log.info("✅ \(mode) (\(String(format: "%.1f", elapsed))s): \(text.prefix(100))...")
                completion(text)
            } else {
                let responseStr = String(data: data, encoding: .utf8) ?? "unknown"
                Log.info("❌ \(mode) bad response: \(responseStr.prefix(200))")
                completion(nil)
            }
        }.resume()
    }
}

// MARK: - Data helpers
extension Data {
    mutating func appendField(boundary: String, name: String, value: String) {
        append("--\(boundary)\r\n".data(using: .utf8)!)
        append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
        append("\(value)\r\n".data(using: .utf8)!)
    }
}
