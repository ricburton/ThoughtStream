// swift-tools-version: 5.9
import PackageDescription
import Foundation

// A synced checkout can contain "Name 2.swift" alongside "Name.swift".
// Keep both on disk without compiling duplicate declarations. An unpaired
// numbered source is still a real input to the target.
private func duplicateSources(in directory: String) -> [String] {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent(directory)
    let names = Set((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [])
    let suffix = " 2.swift"
    return names.filter { $0.hasSuffix(suffix) && names.contains(String($0.dropLast(suffix.count)) + ".swift") }.sorted()
}

let package = Package(
    name: "ThoughtStream",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "ThoughtStream", targets: ["ThoughtStream"])],
    dependencies: [.package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1")],
    targets: [
        .target(name: "GitDiff", path: "Sources/GitDiff", exclude: ["UPSTREAM.md", "LICENSE"]),
        .executableTarget(name: "ThoughtStream", dependencies: ["GitDiff", .product(name: "Sparkle", package: "Sparkle")],
                          path: "Sources/Unfold", exclude: ["Renderer"] + duplicateSources(in: "Sources/Unfold"),
                          resources: [.copy("Tools"), .copy("ThirdPartyNotices"), .copy("ModelBrandIcons")],
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]),
        .testTarget(name: "ThoughtStreamTests", dependencies: ["ThoughtStream"], path: "Tests/UnfoldTests",
                    exclude: duplicateSources(in: "Tests/UnfoldTests"))
    ]
)
