import Foundation
import RexProtocol

var failed = false
for request in Request.allCases {
    do {
        let count = try Control().count(request)
        print("\(request.rawValue) OK (\(count))")
    } catch {
        print("\(request.rawValue) failed")
        failed = true
    }
}
exit(failed ? 1 : 0)
