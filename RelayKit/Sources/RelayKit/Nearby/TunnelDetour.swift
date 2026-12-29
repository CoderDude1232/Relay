//
//  TunnelDetour.swift
//  RelayKit
//
//  Another way to the relay for a sealed tunnel request when this phone has no
//  connection of its own: a nearby phone passes it on (docs/NEARBY.md). The
//  request is the same sealed message the phone would have posted itself, so
//  whoever carries it learns only its size.
//

import Foundation

public final class TunnelDetour: @unchecked Sendable {
    public static let shared = TunnelDetour()

    /// Takes a sealed POST /v1/t body and returns the relay's sealed answer.
    public typealias Carrier = @Sendable (Data) async throws -> Data

    private let lock = NSLock()
    private var carrier: Carrier?

    public init() {}

    /// Set only while this phone is cut off and a nearby phone will help.
    public func set(_ carrier: Carrier?) { lock.withLock { self.carrier = carrier } }

    public var isActive: Bool { lock.withLock { carrier != nil } }

    func carrier(for request: URLRequest) -> Carrier? {
        guard let carrier = lock.withLock({ carrier }), let url = request.url,
              BridgeRequest.isEligible(method: request.httpMethod ?? "GET", path: url.path,
                                       bodySize: request.httpBody?.count ?? 0)
        else { return nil }
        return carrier
    }
}
