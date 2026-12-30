import Foundation

/// A value that a false server changes on its own thread while the test reads it. Each read and each change, also
/// `append` and `+=`, has the lock.
@dynamicMemberLookup
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var inner: Value

    init(_ value: Value) { inner = value }

    var value: Value {
        get { lock.withLock { inner } }
        _modify {
            lock.lock()
            defer { lock.unlock() }
            yield &inner
        }
    }

    subscript<Part>(dynamicMember part: WritableKeyPath<Value, Part>) -> Part {
        get { lock.withLock { inner[keyPath: part] } }
        _modify {
            lock.lock()
            defer { lock.unlock() }
            yield &inner[keyPath: part]
        }
    }
}
