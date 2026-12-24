//
//  ArticleExtractor.swift
//  ArticleExtractor
//
//  Created by Maurice Parker on 9/18/19.
//  Copyright © 2019 Ranchero Software. All rights reserved.
//

import Foundation
import RSWeb
import ActivityLog
import ErrorLog

public enum ArticleExtractorState: Sendable {
	case ready
	case processing
	case failedToParse
	case complete
	case cancelled
}

public enum ArticleExtractorError: LocalizedError, Sendable {
	case noContent
	case responseTooLarge(maxBytes: Int)
	case extractionFailed(String)
	case missingBundleResource

	public var errorDescription: String? {
		switch self {
		case .noContent:
			"No article content found"
		case .responseTooLarge(let maxBytes):
			"Article exceeds the maximum supported size (\(maxBytes / (1024 * 1024)) MB)"
		case .extractionFailed(let message):
			message
		case .missingBundleResource:
			"Article extraction script could not be loaded"
		}
	}
}

@MainActor public protocol ArticleExtractorDelegate {
	func articleExtractionDidFail(with: Error)
	func articleExtractionDidComplete(extractedArticle: ExtractedArticle)
}

@MainActor public final class ArticleExtractor {
	public let articleLink: String
	public private(set) var article: ExtractedArticle?
	public private(set) var state = ArticleExtractorState.ready

	private let delegate: ArticleExtractorDelegate
	private let url: URL
	private let fetcher: HTMLDocumentFetcher
	private let engine: WebxtractEngine
	private var extractionTask: Task<Void, Never>?
	private var activityID: Int?

	private static let errorLogSourceID = 103

	public convenience init?(_ articleLink: String, delegate: ArticleExtractorDelegate) {
		self.init(articleLink, delegate: delegate, fetcher: .shared, engine: .shared)
	}

	init?(_ articleLink: String, delegate: ArticleExtractorDelegate, fetcher: HTMLDocumentFetcher, engine: WebxtractEngine) {
		let articleLinkToUse = ArticleExtractor.specialCaseExtractionLink(for: articleLink) ?? articleLink
		guard let url = URL(string: articleLinkToUse),
			  let scheme = url.scheme?.lowercased(),
			  scheme == "http" || scheme == "https" else {
			return nil
		}

		self.articleLink = articleLink
		self.delegate = delegate
		self.url = url
		self.fetcher = fetcher
		self.engine = engine
	}

	public func process() {
		state = .processing

		let activityID = ActivityLog.shared.createActivity(owner: .articleExtractor, kind: .extractArticle(articleURL: articleLink))
		ActivityLog.shared.didStart(id: activityID)
		self.activityID = activityID

		let targetURL = url
		let fetcher = fetcher
		let engine = engine

		extractionTask = Task {
			do {
				let fetched = try await fetcher.fetch(url: targetURL)
				guard state != .cancelled, !Task.isCancelled else {
					return
				}

				let extractedArticle = try await engine.extract(html: fetched.html, url: fetched.finalURL)
				guard state != .cancelled, !Task.isCancelled else {
					return
				}

				article = extractedArticle
				state = .complete
				ActivityLog.shared.didComplete(id: activityID, message: ActivityLog.dataSizeMessage(fetched.data))
				delegate.articleExtractionDidComplete(extractedArticle: extractedArticle)
			} catch {
				guard state != .cancelled, !Task.isCancelled else {
					return
				}
				state = .failedToParse
				ActivityLog.shared.didFail(id: activityID, error: error)
				postErrorLogNotification(error)
				delegate.articleExtractionDidFail(with: error)
			}
		}
	}

	public func cancel() {
		if state == .processing, let activityID {
			ActivityLog.shared.didFail(id: activityID, error: CocoaError(.userCancelled))
		}
		state = .cancelled
		extractionTask?.cancel()
	}

	/// Returns a URL string optimized for extraction, applying site-specific transformations where needed.
	static func specialCaseExtractionLink(for articleLink: String) -> String? {
		guard let url = URL(string: articleLink),
			  let host = url.host()?.lowercased() else {
			return nil
		}

		// Naver Blog desktop URLs use a JavaScript-heavy SPA that extractors can't parse.
		// The mobile site (m.blog.naver.com) renders as static HTML and works correctly.
		if host == "blog.naver.com" {
			var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
			components?.host = "m.blog.naver.com"
			components?.query = nil
			if let mobileURL = components?.url {
				return mobileURL.absoluteString
			}
		}

		return nil
	}
}

private extension ArticleExtractor {

	func postErrorLogNotification(_ error: Error, fileName: String = #fileID, functionName: String = #function, lineNumber: Int = #line) {
		let userInfo = ErrorLogUserInfoKey.userInfo(sourceName: "Reader View", sourceID: Self.errorLogSourceID, operation: "Extracting article: \(articleLink)", errorMessage: Self.errorLogMessage(error), fileName: fileName, functionName: functionName, lineNumber: lineNumber)
		NotificationCenter.default.post(name: .appDidEncounterError, object: self, userInfo: userInfo)
	}

	static func errorLogMessage(_ error: Error) -> String {
		error.localizedDescription + (WebserviceError.serverResponseSuffix(for: error) ?? "")
	}
}
