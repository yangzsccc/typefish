import XCTest
@testable import TypeFish

final class WhisperAPIPromptEchoTests: XCTestCase {
    private let twoTermPrompt = "Spelling guide: 刘俊言, Manual Name"
    private let singleTermPrompt = "Spelling guide: 刘俊言"

    func testDetectsExactPromptBodyEcho() {
        XCTAssertTrue(WhisperAPI.isPromptEcho("刘俊言, Manual Name", prompt: twoTermPrompt))
        XCTAssertTrue(WhisperAPI.isPromptEcho("刘俊言，Manual Name。", prompt: twoTermPrompt))
        XCTAssertTrue(WhisperAPI.isPromptEcho("  manual name, 刘俊言  ", prompt: twoTermPrompt))
    }

    func testDetectsSpellingGuidePrefixLeak() {
        XCTAssertTrue(WhisperAPI.isPromptEcho("Spelling guide: 刘俊言, Manual Name", prompt: twoTermPrompt))
        XCTAssertTrue(WhisperAPI.isPromptEcho("spelling guide: 刘俊言", prompt: singleTermPrompt))
    }

    func testDetectsRepeatedSinglePromptTerm() {
        XCTAssertTrue(WhisperAPI.isPromptEcho("刘俊言 刘俊言 刘俊言", prompt: singleTermPrompt))
        XCTAssertTrue(WhisperAPI.isPromptEcho("刘俊言, 刘俊言", prompt: singleTermPrompt))
        XCTAssertTrue(WhisperAPI.isPromptEcho("刘俊言刘俊言", prompt: singleTermPrompt))
    }

    func testPreservesLegitimateSingleTermOnShortOrUnknownRecording() {
        XCTAssertFalse(WhisperAPI.isPromptEcho("刘俊言", prompt: singleTermPrompt, audioDurationSeconds: 2.0))
        XCTAssertFalse(WhisperAPI.isPromptEcho("刘俊言", prompt: singleTermPrompt, audioDurationSeconds: nil))
        XCTAssertFalse(WhisperAPI.isPromptEcho("Claude Code", prompt: "Spelling guide: Claude, Claude Code", audioDurationSeconds: 2.5))
    }

    func testDetectsSinglePromptTermOnLongRecording() {
        XCTAssertTrue(WhisperAPI.isPromptEcho("刘俊言", prompt: singleTermPrompt, audioDurationSeconds: 12.0))
        XCTAssertTrue(WhisperAPI.isPromptEcho("Manual Name.", prompt: twoTermPrompt, audioDurationSeconds: 6.0))
    }

    func testDetectsTrailingPromptPairAfterSentenceBoundary() {
        let raw = " A blue ribbon. A green leaf. 刘俊言, Manual Name"
        XCTAssertTrue(WhisperAPI.isPromptEcho(raw, prompt: twoTermPrompt, audioDurationSeconds: 44.5))
    }

    func testDoesNotFlagNormalSpeechContainingLearnedOrSimilarTerms() {
        XCTAssertFalse(WhisperAPI.isPromptEcho("我觉得刘俊言就是音乐小说", prompt: twoTermPrompt, audioDurationSeconds: 4.0))
        XCTAssertFalse(
            WhisperAPI.isPromptEcho(
                "我用 Claude Code 写了一个脚本",
                prompt: "Spelling guide: Claude, Claude Code, ChatGPT",
                audioDurationSeconds: 8.0
            )
        )
        XCTAssertFalse(WhisperAPI.isPromptEcho("Claudette", prompt: "Spelling guide: Claude", audioDurationSeconds: 10.0))
        XCTAssertFalse(WhisperAPI.isPromptEcho("我知道这个use case很难", prompt: twoTermPrompt, audioDurationSeconds: 22.7))
    }

    func testFallbackRetriesWithoutPromptOnFullEchoAndRecoversTranscript() {
        let expectation = expectation(description: "recover transcript")
        var receivedPrompts: [String?] = []
        let recovered = "我知道这个use case其实很难给出一个真正准确的结果"

        WhisperAPI.transcribeWithPromptEchoFallback(
            prompt: twoTermPrompt,
            audioDurationSeconds: 22.7,
            perform: { prompt, done in
                receivedPrompts.append(prompt)
                done(prompt == nil ? recovered : "刘俊言, Manual Name")
            },
            completion: { result in
                XCTAssertEqual(result, recovered)
                expectation.fulfill()
            }
        )

        waitForExpectations(timeout: 1.0)
        XCTAssertEqual(receivedPrompts, [twoTermPrompt, nil])
    }

    func testFallbackDiscardsPureEchoWhenPromptlessRetryFailsOrReturnsEmpty() {
        for retryResponse in [nil, ""] as [String?] {
            let expectation = expectation(description: "discard echo for \(String(describing: retryResponse))")
            WhisperAPI.transcribeWithPromptEchoFallback(
                prompt: twoTermPrompt,
                audioDurationSeconds: 29.6,
                perform: { prompt, done in
                    done(prompt == nil ? retryResponse : "刘俊言, Manual Name")
                },
                completion: { result in
                    XCTAssertEqual(result, "")
                    expectation.fulfill()
                }
            )
            waitForExpectations(timeout: 1.0)
        }
    }

    func testFallbackHandlesPartialBoundaryLeakRetryOutcomes() {
        let leaked = " A blue ribbon. A green leaf. 刘俊言, Manual Name"
        let cleaned = " A blue ribbon. A green leaf."

        let recoveredExp = expectation(description: "replace with retry text")
        WhisperAPI.transcribeWithPromptEchoFallback(
            prompt: twoTermPrompt,
            audioDurationSeconds: 44.5,
            perform: { prompt, done in done(prompt == nil ? cleaned : leaked) },
            completion: { result in
                XCTAssertEqual(result, cleaned)
                recoveredExp.fulfill()
            }
        )

        let networkErrExp = expectation(description: "keep partial text on nil network error")
        WhisperAPI.transcribeWithPromptEchoFallback(
            prompt: twoTermPrompt,
            audioDurationSeconds: 44.5,
            perform: { prompt, done in done(prompt == nil ? nil : leaked) },
            completion: { result in
                XCTAssertEqual(result, leaked)
                networkErrExp.fulfill()
            }
        )

        let silenceExp = expectation(description: "return empty on confirmed empty retry")
        WhisperAPI.transcribeWithPromptEchoFallback(
            prompt: twoTermPrompt,
            audioDurationSeconds: 44.5,
            perform: { prompt, done in done(prompt == nil ? "" : leaked) },
            completion: { result in
                XCTAssertEqual(result, "")
                silenceExp.fulfill()
            }
        )

        waitForExpectations(timeout: 1.0)
    }

    func testFallbackDoesNotRetryCleanTranscriptOrNilPrompt() {
        var cleanPrompts: [String?] = []
        let cleanExp = expectation(description: "no retry on clean transcript")
        WhisperAPI.transcribeWithPromptEchoFallback(
            prompt: twoTermPrompt,
            audioDurationSeconds: 10.0,
            perform: { prompt, done in
                cleanPrompts.append(prompt)
                done("我觉得刘俊言就是音乐小说")
            },
            completion: { result in
                XCTAssertEqual(result, "我觉得刘俊言就是音乐小说")
                cleanExp.fulfill()
            }
        )

        var nilPrompts: [String?] = []
        let nilExp = expectation(description: "no retry when prompt nil")
        WhisperAPI.transcribeWithPromptEchoFallback(
            prompt: nil,
            audioDurationSeconds: 22.7,
            perform: { prompt, done in
                nilPrompts.append(prompt)
                done("刘俊言, Manual Name")
            },
            completion: { result in
                XCTAssertEqual(result, "刘俊言, Manual Name")
                nilExp.fulfill()
            }
        )

        waitForExpectations(timeout: 1.0)
        XCTAssertEqual(cleanPrompts, [twoTermPrompt])
        XCTAssertEqual(nilPrompts, [nil])
    }
}
