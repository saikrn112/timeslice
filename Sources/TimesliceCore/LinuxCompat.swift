// What Linux's Foundation lacks, so the web server (`TimesliceServer`) runs this same Core.
//
// Nothing here compiles on macOS or iOS. The alternative was reimplementing the merge, takeover and
// day-boundary rules in another language, which is how two devices silently start to disagree.
#if os(Linux)
@_exported import FoundationNetworking

/// `AppSettings` is an `ObservableObject` for SwiftUI's benefit. The server has no views to refresh.
public protocol ObservableObject: AnyObject {}

/// Storage only. `didSet` on the wrapped property still runs, which is all `AppSettings` relies on.
@propertyWrapper
public struct Published<Value> {
    public var wrappedValue: Value
    public init(wrappedValue: Value) { self.wrappedValue = wrappedValue }
}
#endif
