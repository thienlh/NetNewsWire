// swift-tools-version:6.2
import PackageDescription

let package = Package(
	name: "ArticleExtractor",
	platforms: [.macOS(.v15), .iOS(.v18)],
	products: [
		.library(
			name: "ArticleExtractor",
			type: .dynamic,
			targets: ["ArticleExtractor"])
	],
	dependencies: [
		.package(path: "../RSWeb"),
		.package(path: "../ActivityLog"),
		.package(path: "../ErrorLog")
	],
	targets: [
		.target(
			name: "ArticleExtractor",
			dependencies: [
				"RSWeb",
				"ActivityLog",
				"ErrorLog"
			],
			resources: [
				.copy("Resources/webxtract.browser.mjs"),
				.copy("Resources/LICENSE"),
				.copy("Resources/THIRD_PARTY_LICENSES.txt")
			],
			swiftSettings: [
				.enableUpcomingFeature("NonisolatedNonsendingByDefault"),
				.enableUpcomingFeature("InferIsolatedConformances"),
				.unsafeFlags(["-warnings-as-errors"])
			]
		),
		.testTarget(
			name: "ArticleExtractorTests",
			dependencies: ["ArticleExtractor"],
			swiftSettings: [.swiftLanguageMode(.v6)]
		)
	]
)
