//
//  WebxtractEngine.swift
//  ArticleExtractor
//

import Foundation
import WebKit

@MainActor
final class WebxtractEngine {

	static let shared = WebxtractEngine()

	private var webView: WKWebView?
	private var navigationProxy: NavigationProxy?
	private var loadTask: Task<WKWebView, Error>?
	private var loadContinuation: CheckedContinuation<Void, Error>?
	private var cachedScriptData: Data?

	init() {}

	func extract(html: String, url: URL?) async throws -> ExtractedArticle {
		do {
			return try await performExtraction(html: html, url: url)
		} catch let error as WKError where error.code == .webContentProcessTerminated {
			reset()
			return try await performExtraction(html: html, url: url)
		}
	}

	func reset() {
		let pendingContinuation = loadContinuation
		loadContinuation = nil
		pendingContinuation?.resume(throwing: ArticleExtractorError.extractionFailed("Web content process terminated"))

		loadTask?.cancel()
		loadTask = nil

		webView?.navigationDelegate = nil
		webView?.stopLoading()
		webView = nil
		navigationProxy = nil
	}

	func simulateContentProcessTermination() {
		guard let webView else {
			reset()
			return
		}
		navigationProxy?.webViewWebContentProcessDidTerminate(webView)
	}

	private func performExtraction(html: String, url: URL?) async throws -> ExtractedArticle {
		let webView = try await ensureLoadedWebView()

		let rawResult = try await webView.callAsyncJavaScript(
			Self.extractionScript,
			arguments: [
				"html": html,
				"url": url?.absoluteString ?? ""
			],
			in: nil,
			contentWorld: .page
		)

		guard let jsonString = rawResult as? String,
			  let jsonData = jsonString.data(using: .utf8) else {
			throw ArticleExtractorError.extractionFailed("Unexpected response from article extractor")
		}

		let envelope = try JSONDecoder().decode(WebxtractEnvelope.self, from: jsonData)
		if let errorPayload = envelope.error {
			if errorPayload.code == "emptyInput" {
				throw ArticleExtractorError.noContent
			}
			if errorPayload.code == "inputTooLarge" {
				throw ArticleExtractorError.responseTooLarge(maxBytes: HTMLDocumentFetcher.defaultMaxResponseBytes)
			}
			throw ArticleExtractorError.extractionFailed(errorPayload.message ?? "Article extraction failed")
		}

		guard let result = envelope.result else {
			throw ArticleExtractorError.noContent
		}

		return try Self.mapResult(result, finalURL: url)
	}

	private func ensureLoadedWebView() async throws -> WKWebView {
		if let webView, loadTask == nil {
			return webView
		}

		if let loadTask {
			return try await loadTask.value
		}

		let scriptData = try loadScriptData()
		let proxy = makeNavigationProxy()
		let task = Task<WKWebView, Error> { @MainActor in
			let configuration = WKWebViewConfiguration()
			configuration.websiteDataStore = .nonPersistent()

			let schemeHandler = WebxtractSchemeHandler(scriptData: scriptData)
			configuration.setURLSchemeHandler(schemeHandler, forURLScheme: WebxtractSchemeHandler.scheme)

			let webView = WKWebView(frame: .zero, configuration: configuration)
			webView.navigationDelegate = proxy
			self.webView = webView
			self.navigationProxy = proxy

			do {
				try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
					self.loadContinuation = continuation
					webView.load(URLRequest(url: WebxtractSchemeHandler.indexURL))
				}
			} catch {
				self.reset()
				throw error
			}

			self.loadTask = nil
			return webView
		}

		self.loadTask = task
		do {
			return try await task.value
		} catch {
			if self.loadTask != nil {
				self.reset()
			}
			throw error
		}
	}

	private func makeNavigationProxy() -> NavigationProxy {
		NavigationProxy(
			onFinish: { [weak self] in
				self?.completeLoad(with: .success(()))
			},
			onFail: { [weak self] error in
				self?.completeLoad(with: .failure(error))
			},
			onTerminate: { [weak self] in
				self?.reset()
			}
		)
	}

	private func completeLoad(with result: Result<Void, Error>) {
		guard let continuation = loadContinuation else {
			return
		}
		loadContinuation = nil
		continuation.resume(with: result)
	}

	private func loadScriptData() throws -> Data {
		if let cachedScriptData {
			return cachedScriptData
		}
		guard let scriptURL = Bundle.module.url(forResource: "webxtract.browser", withExtension: "mjs") else {
			throw ArticleExtractorError.missingBundleResource
		}
		let data = try Data(contentsOf: scriptURL)
		cachedScriptData = data
		return data
	}

	static func mapResult(_ result: WebxtractResultPayload, finalURL: URL?) throws -> ExtractedArticle {
		guard let html = result.html?.trimmingCharacters(in: .whitespacesAndNewlines),
			  !html.isEmpty,
			  hasRenderableContent(html: html, wordCount: result.wordCount) else {
			throw ArticleExtractorError.noContent
		}

		let resolvedURL = finalURL?.absoluteString
		let domain = normalizedString(result.domain) ?? finalURL?.host()

		return ExtractedArticle(
			title: normalizedString(result.title),
			author: normalizedString(result.author),
			datePublished: normalizedString(result.publishedAt),
			dek: nil,
			leadImageURL: normalizedString(result.image),
			content: html,
			nextPageURL: nil,
			url: resolvedURL,
			domain: domain,
			excerpt: normalizedString(result.description),
			wordCount: result.wordCount,
			direction: nil,
			totalPages: nil,
			renderedPages: nil
		)
	}

	private static func normalizedString(_ value: String?) -> String? {
		guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
			return nil
		}
		return trimmed
	}

	private static func hasRenderableContent(html: String, wordCount: Int?) -> Bool {
		if let wordCount, wordCount > 0 {
			return true
		}
		let mediaPattern = #"<(?:img|video|audio|svg|iframe|table|pre)\b"#
		if html.range(of: mediaPattern, options: [.regularExpression, .caseInsensitive]) != nil {
			return true
		}
		let stripped = html.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
			.trimmingCharacters(in: .whitespacesAndNewlines)
		return !stripped.isEmpty
	}

	private static let extractionScript = """
	try {
		const mod = await window.__webxtractReady;
		const targetURL = url && url.length > 0 ? url : null;
		const extracted = await mod.extract(html, { url: targetURL, formats: ["html"] });
		return JSON.stringify({
			result: {
				isArticle: Boolean(extracted.isArticle),
				extractorType: extracted.extractorType ?? null,
				title: extracted.title ?? null,
				author: extracted.author ?? null,
				publishedAt: extracted.publishedAt || extracted.published || null,
				image: extracted.image ?? null,
				domain: extracted.domain ?? null,
				description: extracted.description ?? null,
				wordCount: typeof extracted.wordCount === "number" ? extracted.wordCount : null,
				html: extracted.html ?? null
			}
		});
	} catch (error) {
		return JSON.stringify({
			error: {
				code: error && typeof error.code === "string" ? error.code : "extractError",
				message: error && typeof error.message === "string" ? error.message : String(error)
			}
		});
	}
	"""
}

struct WebxtractResultPayload: Decodable, Sendable {
	let isArticle: Bool
	let extractorType: String?
	let title: String?
	let author: String?
	let publishedAt: String?
	let image: String?
	let domain: String?
	let description: String?
	let wordCount: Int?
	let html: String?
}

private struct WebxtractErrorPayload: Decodable, Sendable {
	let code: String?
	let message: String?
}

private struct WebxtractEnvelope: Decodable, Sendable {
	let result: WebxtractResultPayload?
	let error: WebxtractErrorPayload?
}

@MainActor
private final class NavigationProxy: NSObject, WKNavigationDelegate {

	private let onFinish: @MainActor () -> Void
	private let onFail: @MainActor (Error) -> Void
	private let onTerminate: @MainActor () -> Void

	init(
		onFinish: @escaping @MainActor () -> Void,
		onFail: @escaping @MainActor (Error) -> Void,
		onTerminate: @escaping @MainActor () -> Void
	) {
		self.onFinish = onFinish
		self.onFail = onFail
		self.onTerminate = onTerminate
	}

	func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
		onFinish()
	}

	func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
		onFail(error)
	}

	func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
		onFail(error)
	}

	func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
		onTerminate()
	}
}

@MainActor
private final class WebxtractSchemeHandler: NSObject, WKURLSchemeHandler {

	static let scheme = "webxtract"
	static let indexURL = URL(string: "webxtract://app/index.html")!
	static let scriptPath = "/webxtract.browser.mjs"

	private let scriptData: Data

	init(scriptData: Data) {
		self.scriptData = scriptData
	}

	func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
		guard let url = urlSchemeTask.request.url else {
			urlSchemeTask.didFailWithError(URLError(.badURL))
			return
		}

		let data: Data
		let contentType: String

		switch url.path {
		case "/", "/index.html":
			data = Data(Self.indexHTML.utf8)
			contentType = "text/html; charset=utf-8"
		case Self.scriptPath:
			data = scriptData
			contentType = "text/javascript; charset=utf-8"
		default:
			let response = HTTPURLResponse(
				url: url,
				statusCode: 404,
				httpVersion: "HTTP/1.1",
				headerFields: ["Content-Type": "text/plain; charset=utf-8"]
			)!
			urlSchemeTask.didReceive(response)
			urlSchemeTask.didFinish()
			return
		}

		let response = HTTPURLResponse(
			url: url,
			statusCode: 200,
			httpVersion: "HTTP/1.1",
			headerFields: [
				"Content-Type": contentType,
				"Content-Length": "\(data.count)",
				"Access-Control-Allow-Origin": "*"
			]
		)!
		urlSchemeTask.didReceive(response)
		urlSchemeTask.didReceive(data)
		urlSchemeTask.didFinish()
	}

	func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
		// Responses are completed synchronously in start(_:).
	}

	private static let indexHTML = """
	<!doctype html>
	<html>
	<head>
	<meta charset="utf-8">
	<script>
	window.__webxtractReady = import("webxtract://app/webxtract.browser.mjs");
	</script>
	</head>
	<body></body>
	</html>
	"""
}
