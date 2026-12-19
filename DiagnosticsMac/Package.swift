// swift-tools-version: 6.2
import PackageDescription

let package = Package(name:"SecureComDiagnostics", platforms:[.macOS(.v15)], targets:[
    .executableTarget(name:"SecureComDiagnostics",path:"Sources"),
    .testTarget(name:"DiagnosticsMacTests",dependencies:["SecureComDiagnostics"],path:"Tests")
])
