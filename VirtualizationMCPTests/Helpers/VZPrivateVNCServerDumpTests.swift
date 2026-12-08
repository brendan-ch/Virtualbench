import ObjectiveC
import XCTest
@testable import VirtualizationMCP

/// Dumps the private VZ VNC server surface: method lists with return types
/// and property attributes, so the ObjC bridging in
/// `VNCScreencaptureService.startHostServer` matches the real selectors.
final class VZPrivateVNCServerDumpTests: XCTestCase {
    func testDumpPrivateVNCServerSurface() {
        for className in ["_VZVNCServer", "_VZVNCAuthenticationSecurityConfiguration",
                          "VZVirtualMachine", "VZGraphicsDevice", "VZMacGraphicsDevice"] {
            guard let cls = NSClassFromString(className) else {
                print("=== \(className): NOT FOUND")
                continue
            }
            print("=== \(className)")
            var methodCount: UInt32 = 0
            guard let methods = class_copyMethodList(cls, &methodCount) else { continue }
            for index in 0..<Int(methodCount) {
                let method = methods[index]
                let name = String(cString: sel_getName(method_getName(method)))
                let returnType = String(cString: method_copyReturnType(method))
                print("  - \(name) returns \(returnType)")
            }
            var propertyCount: UInt32 = 0
            guard let properties = class_copyPropertyList(cls, &propertyCount) else { continue }
            for index in 0..<Int(propertyCount) {
                let nameC = property_getName(properties[index])
                let attributes = property_getAttributes(properties[index]).map { String(cString: $0) } ?? "?"
                print("  @ \(String(cString: nameC)) \(attributes)")
            }
        }
    }
}
