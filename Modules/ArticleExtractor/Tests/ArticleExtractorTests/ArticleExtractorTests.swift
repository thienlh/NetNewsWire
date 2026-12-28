//
//  ArticleExtractorTests.swift
//  ArticleExtractorTests
//
//  Created by Brent Simmons on 12/3/26.
//

import Foundation
import os
import Testing

@testable import ArticleExtractor

@MainActor struct ArticleExtractorTests {

	private static let sampleArticleHTML = """
	<!doctype html>
	<html lang="en">
	<head>
		<meta charset="utf-8">
		<title>Local Reader View Arrives — Example News</title>
		<meta name="description" content="A deep dive into running webxtract directly inside NetNewsWire.">
		<meta property="og:title" content="Local Reader View Arrives">
		<meta property="og:image" content="https://example.com/images/hero.jpg">
		<meta property="article:published_time" content="2026-12-20T14:30:00Z">
		<meta name="author" content="Jane Doe">
	</head>
	<body>
		<header>
			<nav>
				<a href="/">Home</a>
				<a href="/world">World</a>
				<a href="/tech">Technology</a>
				<a href="/subscribe">Subscribe</a>
			</nav>
		</header>
		<main>
			<article>
				<h1>Local Reader View Arrives</h1>
				<div class="byline">By <a rel="author" href="/authors/jane-doe">Jane Doe</a></div>
				<time datetime="2026-12-20T14:30:00Z">December 20, 2026</time>
				<figure>
					<img src="/images/hero.jpg" alt="Reader View Hero">
				</figure>
				<p>Running article extraction locally eliminates the need for a remote proxy server and gives every reader instant, private Reader View support directly on their Mac or iPhone.</p>
				<p>Because the page HTML is fetched directly from the publisher and processed inside an isolated non-persistent web view, there are no third-party API credentials required and no external extraction service to rate-limit requests.</p>
				<p>The extractor preserves structured headings, paragraphs, code blocks, and inline links while removing navigation menus, promotional banners, and unrelated footer clutter so long-form articles remain comfortable to read.</p>
			</article>
		</main>
		<aside class="promo">Subscribe to our daily newsletter for breaking updates.</aside>
		<footer>
			<p>Copyright 2026 Example News Corp. All rights reserved.</p>
		</footer>
	</body>
	</html>
	"""

	// MARK: - WebxtractEngine Tests

	@Test func extractsArticleMetadataAndCleanHTML() async throws {
		let engine = WebxtractEngine()
		let finalURL = URL(string: "https://example.com/2026/12/local-reader-view")!

		let extracted = try await engine.extract(html: Self.sampleArticleHTML, url: finalURL)

		#expect(extracted.url == finalURL.absoluteString)
		#expect(extracted.title == "Local Reader View Arrives")
		#expect(extracted.author?.contains("Jane Doe") == true)
		#expect(extracted.datePublished?.hasPrefix("2026-12-20") == true)
		#expect(extracted.leadImageURL == "https://example.com/images/hero.jpg")
		#expect(extracted.domain == "example.com")
		#expect(extracted.excerpt == "A deep dive into running webxtract directly inside NetNewsWire.")
		#expect((extracted.wordCount ?? 0) >= 50)

		let content = try #require(extracted.content)
		#expect(content.contains("eliminates the need for a remote proxy server"))
		#expect(content.contains("no third-party API credentials required"))
		#expect(!content.contains("Subscribe to our daily newsletter"))
	}

	@Test func recoversAfterWebContentProcessTermination() async throws {
		let engine = WebxtractEngine()
		let url = URL(string: "https://example.com/posts/recovery")!

		let first = try await engine.extract(html: Self.sampleArticleHTML, url: url)
		#expect(first.title == "Local Reader View Arrives")

		engine.simulateContentProcessTermination()

		let second = try await engine.extract(html: Self.sampleArticleHTML, url: url)
		#expect(second.title == "Local Reader View Arrives")
		#expect(second.content?.contains("isolated non-persistent web view") == true)
	}

	@Test func emptyAndNonHTMLInputThrowCleanErrors() async {
		let engine = WebxtractEngine()
		let url = URL(string: "https://example.com/empty")!

		await #expect(throws: ArticleExtractorError.self) {
			_ = try await engine.extract(html: "   \n  ", url: url)
		}

		await #expect(throws: ArticleExtractorError.self) {
			_ = try await engine.extract(html: "plain text with no markup", url: url)
		}

		await #expect(throws: ArticleExtractorError.self) {
			_ = try await engine.extract(
				html: "<!doctype html><html><head><title>Empty</title></head><body></body></html>",
				url: url
			)
		}

		await #expect(throws: ArticleExtractorError.self) {
			_ = try await engine.extract(
				html: "<!doctype html><html><head><title>Nav</title></head><body><header><nav><a href=\"/\">Home</a><a href=\"/about\">About</a></nav></header><footer>Copyright</footer></body></html>",
				url: url
			)
		}
	}

	// MARK: - Charset Decoding Tests

	@Test func decodesHTTPCharsetAndMetaCharsetAndFallbacks() throws {
		// 1. Windows-1252 bytes with smart quotes and accented character (not valid UTF-8)
		let win1252Bytes = Data([0x3C, 0x70, 0x3E, 0x93, 0x43, 0x61, 0x66, 0xE9, 0x94, 0x3C, 0x2F, 0x70, 0x3E]) // <p>“Café”</p>

		let viaHTTPHeader = HTMLTextDecoder.decode(data: win1252Bytes, responseTextEncodingName: "iso-8859-1")
		#expect(viaHTTPHeader == "<p>\u{201C}Caf\u{00E9}\u{201D}</p>")

		let viaFallback = HTMLTextDecoder.decode(data: win1252Bytes, responseTextEncodingName: nil)
		#expect(viaFallback == "<p>\u{201C}Caf\u{00E9}\u{201D}</p>")

		// 2. <meta charset="shift_jis">
		let shiftJISString = "<html><head><meta charset=\"shift_jis\"></head><body><p>日本語テスト</p></body></html>"
		let shiftJISData = try #require(shiftJISString.data(using: .shiftJIS))
		#expect(HTMLTextDecoder.sniffMetaCharset(in: shiftJISData) == "shift_jis")
		#expect(HTMLTextDecoder.decode(data: shiftJISData, responseTextEncodingName: nil).contains("日本語テスト"))

		// 3. <meta http-equiv="Content-Type" content="text/html; charset=windows-1252">
		let metaHttpEquivPrefix = Data("<html><head><meta http-equiv=\"Content-Type\" content=\"text/html; charset=windows-1252\"></head><body>".utf8)
		let metaHttpEquivData = metaHttpEquivPrefix + win1252Bytes + Data("</body></html>".utf8)
		#expect(HTMLTextDecoder.sniffMetaCharset(in: metaHttpEquivData) == "windows-1252")
		#expect(HTMLTextDecoder.decode(data: metaHttpEquivData, responseTextEncodingName: nil).contains("\u{201C}Caf\u{00E9}\u{201D}"))

		// 4. UTF-8 BOM
		let bomData = Data([0xEF, 0xBB, 0xBF]) + Data("<p>Hello — world</p>".utf8)
		#expect(HTMLTextDecoder.decode(data: bomData, responseTextEncodingName: nil) == "<p>Hello — world</p>")
	}

	// MARK: - Size Limit & Fetcher Tests

	@Test func validateResponseSizeEnforcesLimit() throws {
		try HTMLDocumentFetcher.validateResponseSize(1024, maxBytes: 1024)

		#expect(throws: ArticleExtractorError.self) {
			try HTMLDocumentFetcher.validateResponseSize(1025, maxBytes: 1024)
		}
	}

	@Test func fetcherRejectsOversizedResponsesAndTracksFinalURL() async throws {
		let config = URLSessionConfiguration.ephemeral
		config.protocolClasses = [MockHTTPURLProtocol.self]
		let session = URLSession(configuration: config)
		let fetcher = HTMLDocumentFetcher(session: session, maxResponseBytes: 512, timeoutInterval: 10)

		// Oversized via Content-Length header
		let largeHeaderURL = URL(string: "https://mock.test/too-large-header")!
		MockHTTPURLProtocol.register(url: largeHeaderURL) { _ in
			let response = HTTPURLResponse(
				url: largeHeaderURL,
				statusCode: 200,
				httpVersion: "HTTP/1.1",
				headerFields: ["Content-Type": "text/html; charset=utf-8", "Content-Length": "2048"]
			)!
			return (response, Data(repeating: 0x41, count: 2048))
		}

		await #expect(throws: ArticleExtractorError.self) {
			_ = try await fetcher.fetch(url: largeHeaderURL)
		}

		// Oversized streamed body without Content-Length
		let largeBodyURL = URL(string: "https://mock.test/too-large-stream")!
		MockHTTPURLProtocol.register(url: largeBodyURL) { _ in
			let response = HTTPURLResponse(
				url: largeBodyURL,
				statusCode: 200,
				httpVersion: "HTTP/1.1",
				headerFields: ["Content-Type": "text/html; charset=utf-8"]
			)!
			return (response, Data(repeating: 0x42, count: 600))
		}

		await #expect(throws: ArticleExtractorError.self) {
			_ = try await fetcher.fetch(url: largeBodyURL)
		}

		// Valid response verifying browser User-Agent & final URL
		let okURL = URL(string: "https://mock.test/article")!
		let canonicalURL = URL(string: "https://mock.test/canonical-article")!
		MockHTTPURLProtocol.register(url: okURL) { request in
			#expect(request.value(forHTTPHeaderField: "User-Agent") == HTMLDocumentFetcher.browserUserAgent)
			let body = Data("<p>Hello</p>".utf8)
			let response = HTTPURLResponse(
				url: canonicalURL,
				statusCode: 200,
				httpVersion: "HTTP/1.1",
				headerFields: ["Content-Type": "text/html; charset=utf-8"]
			)!
			return (response, body)
		}

		let fetched = try await fetcher.fetch(url: okURL)
		#expect(fetched.finalURL == canonicalURL)
		#expect(fetched.html == "<p>Hello</p>")
	}

	// MARK: - ArticleExtractor Contract Tests

	@Test func specialCaseLinkRewritesNaverBlogToMobile() {
		let desktop = "https://blog.naver.com/exampleuser/22334455?fromRss=true"
		let transformed = ArticleExtractor.specialCaseExtractionLink(for: desktop)
		#expect(transformed == "https://m.blog.naver.com/exampleuser/22334455")
	}

	@Test func rejectsInvalidOrNonHTTPSchemes() {
		let delegate = RecordingDelegate()
		#expect(ArticleExtractor("ftp://example.com/file", delegate: delegate) == nil)
		#expect(ArticleExtractor("not a url", delegate: delegate) == nil)
		#expect(ArticleExtractor("https://example.com/post", delegate: delegate) != nil)
	}

	@Test func endToEndArticleExtractorCompletesWithDelegate() async throws {
		let config = URLSessionConfiguration.ephemeral
		config.protocolClasses = [MockHTTPURLProtocol.self]
		let session = URLSession(configuration: config)
		let fetcher = HTMLDocumentFetcher(session: session)
		let engine = WebxtractEngine()

		let articleURL = URL(string: "https://mock.test/full-article")!
		let sampleHTML = Self.sampleArticleHTML
		MockHTTPURLProtocol.register(url: articleURL) { _ in
			let body = Data(sampleHTML.utf8)
			let response = HTTPURLResponse(
				url: articleURL,
				statusCode: 200,
				httpVersion: "HTTP/1.1",
				headerFields: ["Content-Type": "text/html; charset=utf-8"]
			)!
			return (response, body)
		}

		let delegate = RecordingDelegate()
		let extractor = try #require(ArticleExtractor(articleURL.absoluteString, delegate: delegate, fetcher: fetcher, engine: engine))
		#expect(extractor.state == .ready)

		let extracted = try await delegate.waitForResult {
			extractor.process()
		}

		#expect(extractor.state == .complete)
		#expect(extractor.article == extracted)
		#expect(extracted.title == "Local Reader View Arrives")
		#expect(extracted.url == articleURL.absoluteString)
	}

	@Test func httpErrorTransitionsExtractorToFailedToParse() async throws {
		let config = URLSessionConfiguration.ephemeral
		config.protocolClasses = [MockHTTPURLProtocol.self]
		let session = URLSession(configuration: config)
		let fetcher = HTMLDocumentFetcher(session: session)
		let engine = WebxtractEngine()

		let missingURL = URL(string: "https://mock.test/missing-page")!
		MockHTTPURLProtocol.register(url: missingURL) { _ in
			let response = HTTPURLResponse(
				url: missingURL,
				statusCode: 404,
				httpVersion: "HTTP/1.1",
				headerFields: ["Content-Type": "text/plain"]
			)!
			return (response, Data("Not Found".utf8))
		}

		let delegate = RecordingDelegate()
		let extractor = try #require(ArticleExtractor(missingURL.absoluteString, delegate: delegate, fetcher: fetcher, engine: engine))

		await #expect(throws: Error.self) {
			_ = try await delegate.waitForResult {
				extractor.process()
			}
		}

		#expect(extractor.state == .failedToParse)
		#expect(extractor.article == nil)
	}

	@Test func cancellingArticleExtractorSuppressesDelegateCallbacks() async throws {
		let config = URLSessionConfiguration.ephemeral
		config.protocolClasses = [MockHTTPURLProtocol.self]
		let session = URLSession(configuration: config)
		let fetcher = HTMLDocumentFetcher(session: session)
		let engine = WebxtractEngine()

		let articleURL = URL(string: "https://mock.test/cancelled-article")!
		let sampleHTML = Self.sampleArticleHTML
		MockHTTPURLProtocol.register(url: articleURL) { _ in
			let response = HTTPURLResponse(
				url: articleURL,
				statusCode: 200,
				httpVersion: "HTTP/1.1",
				headerFields: ["Content-Type": "text/html; charset=utf-8"]
			)!
			return (response, Data(sampleHTML.utf8))
		}

		let delegate = RecordingDelegate()
		let extractor = try #require(ArticleExtractor(articleURL.absoluteString, delegate: delegate, fetcher: fetcher, engine: engine))
		extractor.process()
		extractor.cancel()

		try await Task.sleep(for: .milliseconds(100))

		#expect(extractor.state == .cancelled)
		#expect(delegate.callbackCount == 0)
	}
}

@MainActor
private final class RecordingDelegate: ArticleExtractorDelegate {
	private var continuation: CheckedContinuation<ExtractedArticle, Error>?
	private(set) var callbackCount = 0

	func waitForResult(trigger: () -> Void) async throws -> ExtractedArticle {
		try await withCheckedThrowingContinuation { continuation in
			self.continuation = continuation
			trigger()
		}
	}

	func articleExtractionDidFail(with error: Error) {
		callbackCount += 1
		continuation?.resume(throwing: error)
		continuation = nil
	}

	func articleExtractionDidComplete(extractedArticle: ExtractedArticle) {
		callbackCount += 1
		continuation?.resume(returning: extractedArticle)
		continuation = nil
	}
}

private final class MockHTTPURLProtocol: URLProtocol, @unchecked Sendable {
	typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

	private static let handlers = OSAllocatedUnfairLock<[URL: Handler]>(initialState: [:])

	static func register(url: URL, handler: @escaping Handler) {
		handlers.withLock { $0[url] = handler }
	}

	override class func canInit(with request: URLRequest) -> Bool {
		guard let url = request.url else { return false }
		return handlers.withLock { $0[url] != nil }
	}

	override class func canonicalRequest(for request: URLRequest) -> URLRequest {
		request
	}

	override func startLoading() {
		guard let url = request.url,
			  let handler = Self.handlers.withLock({ $0[url] }) else {
			client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
			return
		}

		do {
			let (response, data) = try handler(request)
			client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
			if !data.isEmpty {
				client?.urlProtocol(self, didLoad: data)
			}
			client?.urlProtocolDidFinishLoading(self)
		} catch {
			client?.urlProtocol(self, didFailWithError: error)
		}
	}

	override func stopLoading() {}
}
