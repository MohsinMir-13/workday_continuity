// swift-tools-version: 5.9

import PackageDescription

let package = Package(
  name: "workday_local_storage",
  platforms: [
    .iOS("13.0")
  ],
  products: [
    .library(name: "workday-local-storage", targets: ["workday_local_storage"])
  ],
  dependencies: [],
  targets: [
    .target(name: "workday_local_storage", dependencies: [])
  ]
)
