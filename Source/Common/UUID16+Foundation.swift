// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyWire
import Foundation

extension UUID16 {
    /// Creates a UUID with the bytes of a Foundation `UUID`.
    ///
    /// - Parameter uuid: The Foundation value.
    public init(_ uuid: UUID) {
        self.init(bytes: uuid.uuid)
    }
}

extension UUID {
    /// Creates a Foundation `UUID` with the bytes of a `UUID16`.
    ///
    /// - Parameter uuid: The wire value.
    public init(_ uuid: UUID16) {
        self.init(uuid: uuid.bytes)
    }
}
