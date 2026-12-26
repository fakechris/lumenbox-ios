import Foundation
import LumenBoxRelay

/// Runs the abstract `/api/v1` transport over one encrypted multiplexed session, so the same
/// generated API calls work on direct HTTPS and on relayed `Noise_IK` streams (`docs/110 §0.3`).
public struct RelayMuxTransport: APITransport {
    public let mux: RelayMux

    public init(mux: RelayMux) {
        self.mux = mux
    }

    public func send(_ request: TransportRequest) async throws -> TransportResponse {
        var headers = request.headers
        if let trace = request.sendTrace {
            headers["x-lumenbox-send-trace"] = trace
        }
        if let idempotencyKey = request.idempotencyKey {
            headers["idempotency-key"] = idempotencyKey
        }
        let response = try await mux.request(
            VirtualHttpRequest(
                method: request.method,
                path: request.path,
                headers: headers,
                body: request.body
            )
        )
        return TransportResponse(statusCode: response.status, headers: response.headers, body: response.body)
    }
}
