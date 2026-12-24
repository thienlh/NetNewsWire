//
//  HTMLDocumentFetcher.swift
//  ArticleExtractor
//

import CoreFoundation
import Foundation
import os
import RSWeb

struct FetchedHTMLDocument: Sendable {
	let html: String
	let finalURL: URL
	let data: Data
}

enum HTMLTextDecoder {

	static func decode(data: Data, responseTextEncodingName: String? = nil) -> String {
		if let bomDecoded = decodeUsingBOM(data) {
			return bomDecoded
		}

		if let responseTextEncodingName,
		   let encoding = stringEncoding(forCharsetName: responseTextEncodingName),
		   let decoded = String(data: data, encoding: encoding) {
			return decoded
		}

		if let metaCharset = sniffMetaCharset(in: data),
		   let encoding = stringEncoding(forCharsetName: metaCharset),
		   let decoded = String(data: data, encoding: encoding) {
			return decoded
		}

		if let utf8 = String(data: data, encoding: .utf8) {
			return utf8
		}

		if let windows1252 = String(data: data, encoding: .windowsCP1252) {
			return windows1252
		}

		return String(decoding: data, as: UTF8.self)
	}

	static func sniffMetaCharset(in data: Data, maxScanBytes: Int = 4096) -> String? {
		let prefix = data.prefix(maxScanBytes)
		guard let header = String(data: prefix, encoding: .isoLatin1) else {
			return nil
		}

		let metaPattern = #"<meta\b[^>]*>"#
		guard let metaRegex = try? NSRegularExpression(pattern: metaPattern, options: [.caseInsensitive]) else {
			return nil
		}

		let charsetPattern = #"(?:^|[\s;"'])\bcharset\s*=\s*["']?\s*([A-Za-z0-9._-]+)"#
		guard let charsetRegex = try? NSRegularExpression(pattern: charsetPattern, options: [.caseInsensitive]) else {
			return nil
		}

		let nsHeader = header as NSString
		let matches = metaRegex.matches(in: header, range: NSRange(location: 0, length: nsHeader.length))

		for match in matches {
			let tag = nsHeader.substring(with: match.range)
			let nsTag = tag as NSString
			if let charsetMatch = charsetRegex.firstMatch(in: tag, range: NSRange(location: 0, length: nsTag.length)),
			   charsetMatch.numberOfRanges > 1 {
				let candidate = nsTag.substring(with: charsetMatch.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
				if !candidate.isEmpty {
					return candidate
				}
			}
		}

		return nil
	}

	static func stringEncoding(forCharsetName name: String) -> String.Encoding? {
		let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
		guard !normalized.isEmpty else {
			return nil
		}

		// Per WHATWG HTML encoding spec, ISO-8859-1 / Latin-1 / US-ASCII labels map to Windows-1252.
		switch normalized {
		case "utf-8", "utf8":
			return .utf8
		case "iso-8859-1", "iso_8859-1", "iso8859-1", "iso88591", "latin1", "latin-1", "l1", "us-ascii", "ascii", "windows-1252", "cp1252", "x-cp1252":
			return .windowsCP1252
		default:
			break
		}

		let cfEncoding = CFStringConvertIANACharSetNameToEncoding(normalized as CFString)
		guard cfEncoding != kCFStringEncodingInvalidId else {
			return nil
		}

		let nsEncoding = CFStringConvertEncodingToNSStringEncoding(cfEncoding)
		return String.Encoding(rawValue: nsEncoding)
	}

	private static func decodeUsingBOM(_ data: Data) -> String? {
		if data.count >= 3, data[data.startIndex] == 0xEF, data[data.startIndex + 1] == 0xBB, data[data.startIndex + 2] == 0xBF {
			let body = data.dropFirst(3)
			return String(data: body, encoding: .utf8)
		}
		if data.count >= 2, data[data.startIndex] == 0xFE, data[data.startIndex + 1] == 0xFF {
			return String(data: data, encoding: .utf16BigEndian)
		}
		if data.count >= 2, data[data.startIndex] == 0xFF, data[data.startIndex + 1] == 0xFE {
			return String(data: data, encoding: .utf16LittleEndian)
		}
		return nil
	}
}

final class HTMLDocumentFetcher: Sendable {

	static let shared = HTMLDocumentFetcher()
	static let defaultMaxResponseBytes = 10 * 1024 * 1024
	static let defaultTimeoutInterval: TimeInterval = 25
	static let browserUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

	private let session: URLSession
	let maxResponseBytes: Int
	let timeoutInterval: TimeInterval

	init(
		session: URLSession? = nil,
		maxResponseBytes: Int = HTMLDocumentFetcher.defaultMaxResponseBytes,
		timeoutInterval: TimeInterval = HTMLDocumentFetcher.defaultTimeoutInterval
	) {
		self.maxResponseBytes = maxResponseBytes
		self.timeoutInterval = timeoutInterval
		if let session {
			self.session = session
		} else {
			let config = URLSessionConfiguration.ephemeral
			config.timeoutIntervalForRequest = timeoutInterval
			config.timeoutIntervalForResource = timeoutInterval
			config.httpShouldSetCookies = false
			self.session = URLSession(configuration: config)
		}
	}

	func fetch(url: URL) async throws -> FetchedHTMLDocument {
		var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeoutInterval)
		request.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
		request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
		request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")

		let (data, response) = try await fetchDataWithLimit(for: request)

		guard response.statusIsOK else {
			throw WebserviceError.httpError(
				status: response.forcedStatusCode,
				responseBody: URLSession.responseBodyForError(data)
			)
		}

		let finalURL = response.url ?? url
		let html = HTMLTextDecoder.decode(data: data, responseTextEncodingName: response.textEncodingName)
		return FetchedHTMLDocument(html: html, finalURL: finalURL, data: data)
	}

	static func validateResponseSize(_ byteCount: Int64, maxBytes: Int = defaultMaxResponseBytes) throws {
		if byteCount > Int64(maxBytes) {
			throw ArticleExtractorError.responseTooLarge(maxBytes: maxBytes)
		}
	}

	private func fetchDataWithLimit(for request: URLRequest) async throws -> (Data, URLResponse) {
		let delegate = SizeLimitedDownloadDelegate(maxBytes: maxResponseBytes)
		let task = session.dataTask(with: request)
		task.delegate = delegate

		return try await withTaskCancellationHandler {
			try await withCheckedThrowingContinuation { continuation in
				let shouldStart = delegate.attachContinuation(continuation)
				guard shouldStart else {
					return
				}
				if Task.isCancelled {
					task.cancel()
					return
				}
				task.resume()
			}
		} onCancel: {
			task.cancel()
		}
	}
}

private final class SizeLimitedDownloadDelegate: NSObject, URLSessionDataDelegate, Sendable {

	private struct State: @unchecked Sendable {
		var data = Data()
		var response: URLResponse?
		var continuation: CheckedContinuation<(Data, URLResponse), Error>?
		var completed = false
		var completedResult: Result<(Data, URLResponse), Error>?
		var exceededLimit = false
	}

	private let maxBytes: Int
	private let lock = OSAllocatedUnfairLock(initialState: State())

	init(maxBytes: Int) {
		self.maxBytes = maxBytes
	}

	func attachContinuation(_ continuation: CheckedContinuation<(Data, URLResponse), Error>) -> Bool {
		let earlyResult: Result<(Data, URLResponse), Error>? = lock.withLock { state in
			if state.completed, let result = state.completedResult {
				state.completedResult = nil
				return result
			}
			state.continuation = continuation
			return nil
		}

		if let earlyResult {
			continuation.resume(with: earlyResult)
			return false
		}
		return true
	}

	func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
		let disposition: URLSession.ResponseDisposition = lock.withLock { state in
			state.response = response
			if response.expectedContentLength > Int64(maxBytes) {
				state.exceededLimit = true
				return .cancel
			}
			return .allow
		}
		completionHandler(disposition)
	}

	func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
		let shouldCancel: Bool = lock.withLock { state in
			if state.exceededLimit {
				return true
			}
			if state.data.count + data.count > maxBytes {
				state.exceededLimit = true
				state.data.removeAll(keepingCapacity: false)
				return true
			}
			state.data.append(data)
			return false
		}
		if shouldCancel {
			dataTask.cancel()
		}
	}

	func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
		let pair: (CheckedContinuation<(Data, URLResponse), Error>?, Result<(Data, URLResponse), Error>) = lock.withLock { state in
			let result: Result<(Data, URLResponse), Error>
			if state.exceededLimit {
				result = .failure(ArticleExtractorError.responseTooLarge(maxBytes: maxBytes))
			} else if let error {
				result = .failure(error)
			} else if let response = state.response {
				result = .success((state.data, response))
			} else {
				result = .failure(URLError(.badServerResponse))
			}

			state.completed = true
			let continuation = state.continuation
			state.continuation = nil
			if continuation == nil {
				state.completedResult = result
			}
			return (continuation, result)
		}

		pair.0?.resume(with: pair.1)
	}
}
