// swift-tools-version: 5.9

import PackageDescription

let package = Package(
  name: "tally_llm",
  platforms: [
    .iOS("15.0")
  ],
  products: [
    .library(
      name: "tally-llm",
      targets: ["tally_llm"]
    )
  ],
  dependencies: [],
  targets: [
    .binaryTarget(
      name: "tally_llm_native",
      path: "Frameworks/tally_llm_native.xcframework"
    ),
    .target(
      name: "tally_llm",
      dependencies: [
        .target(name: "tally_llm_native")
      ]
    ),
  ]
)
