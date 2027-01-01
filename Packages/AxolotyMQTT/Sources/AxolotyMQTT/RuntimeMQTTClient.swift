// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import Foundation
@preconcurrency import MQTTNIO
import NIO
import NIOConcurrencyHelpers

#if canImport(Network)
import Network
import NIOTransportServices
#else
import NIOSSL
#endif

/// The transport-only callback surface used by ``MQTTBinding``.
protocol RuntimeMQTTClientDelegate: AnyObject, Sendable {
    func runtimeMQTTClientDidBecomeOnline()
    func runtimeMQTTClientDidBecomeOffline()
    func runtimeMQTTClientDidReceive(topic: String, payload: [UInt8])
    func runtimeMQTTClientDidReceiveOversized(topic: String, payloadByteCount: Int)
    func runtimeMQTTClientDidFail(_ error: Error)
    /// Called before the callback that reports the lost connection.
    ///
    /// - Parameter count: Publications that no ping answer has confirmed.
    func runtimeMQTTClientMayHaveLost(_ count: UInt64)
}

/// The transport operations consumed by ``MQTTBinding``.
///
/// This internal seam keeps broker I/O replaceable in adapter tests. Production
/// callers still receive the concrete ``RuntimeMQTTClient`` through the public
/// binding initializer.
protocol RuntimeMQTTClientAdapter: AnyObject, Sendable {
    func connect(will: RuntimeTransportLastWill?)
    /// Closes the connection and waits for an in-flight connect attempt.
    ///
    /// When this returns, a connect issued before the call must have settled
    /// and any connection it created must be closed. The wait is bounded by
    /// the carrier's TCP connect timeout. A broker that does not answer or does
    /// not read cannot hold it up. A later `connect` remains valid.
    func disconnect() async
    func publish(topic: String, payload: [UInt8]) async throws

    /// Subscribes to one topic filter.
    ///
    /// - Returns: `false` when the broker answered but refused the filter.
    func subscribe(_ topic: String) async throws -> Bool

    func unsubscribe(_ topic: String) async throws

    /// Reports the connection as failed when the broker does not answer a ping.
    ///
    /// A route change that fails is not a lost connection. After one, this
    /// finds a broker that disappeared without closing the connection.
    ///
    /// - Returns: Whether the broker answered.
    @discardableResult
    func reportUnresponsiveBroker() async -> Bool
}

// @unchecked: MQTTClient and EventLoopGroup provide their own cross-thread lifecycle guarantees.
/// A bounded MQTT-NIO adapter for the structured runtime.
///
/// This type owns only the broker socket and copies publish data at the
/// synchronous MQTT callback boundary. Protocol parsing and lifecycle policy
/// remain in ``AxolotyRuntime``.
final class RuntimeMQTTClient: RuntimeMQTTClientAdapter, @unchecked Sendable {
    private let lock = NIOLock()
    private let delegate: RuntimeMQTTClientDelegate
    private let maximumPayloadBytes: Int
    private let qos: MQTTQoS = .atMostOnce

    private let eventLoopGroup: EventLoopGroup
    private let configuration: MQTTBindingConfiguration
    private let clientIdentifier = "axoloty-runtime-\(UUID().uuidString)"
    /// Replaced when `shutDownClient(if:)` closed its connection.
    private var client: MQTTClient
    private let pingInterval: TimeAmount
    private let disconnectTimeout: TimeAmount
    private var intentionalDisconnect = false
    private var connectAttempt: EventLoopFuture<Bool>?
    /// Identifies the newest `connect`, so that a late ping result cannot be
    /// taken for a loss of a newer connection.
    private var connectionNumber: UInt64 = 0
    private var isLossReported = false
    /// Publications written to the newest connection.
    private var written: UInt64 = 0
    /// Those that a ping answer has confirmed, or that were reported as lost.
    private var settled: UInt64 = 0
    private var keepAlive: RepeatedTask?

    /// - Parameters:
    ///   - pingIntervalMS: Time between keepalive pings. It is shorter than the
    ///     30 second keepalive that the broker enforces.
    ///   - disconnectTimeoutMS: Time that a DISCONNECT may take to reach the
    ///     socket before the connection is closed without it.
    init(
        configuration: MQTTBindingConfiguration,
        delegate: RuntimeMQTTClientDelegate,
        pingIntervalMS: Int64 = 25_000,
        disconnectTimeoutMS: Int64 = 1_000
    ) throws {
        self.delegate = delegate
        self.configuration = configuration
        self.maximumPayloadBytes = configuration.maximumPayloadBytes
        self.pingInterval = .milliseconds(pingIntervalMS)
        self.disconnectTimeout = .milliseconds(disconnectTimeoutMS)
        self.eventLoopGroup = Self.makeEventLoopGroup(usesTLS: configuration.usesTLS)
        self.client = Self.makeClient(
            configuration: configuration, identifier: clientIdentifier, eventLoopGroup: eventLoopGroup
        )
        addListeners(to: client)
    }

    private static func makeEventLoopGroup(usesTLS: Bool) -> EventLoopGroup {
#if os(macOS)
        // Network.framework waits on ECONNREFUSED and MQTTNIO exposes no
        // waitForActivity option. Use sockets for plain TCP so connect fails
        // with the refusal. Apple TLS still requires Transport Services.
        if !usesTLS { return MultiThreadedEventLoopGroup(numberOfThreads: 1) }
#endif
#if canImport(Network)
        return NIOTSEventLoopGroup(loopCount: 1)
#else
        return MultiThreadedEventLoopGroup(numberOfThreads: 1)
#endif
    }

    private static func makeClient(
        configuration: MQTTBindingConfiguration,
        identifier: String,
        eventLoopGroup: EventLoopGroup
    ) -> MQTTClient {
        // `timeout` bounds the wait for a broker acknowledgement. Leaving it
        // `nil` -- the library default -- schedules no timeout task at all, so
        // a SUBACK or UNSUBACK that never arrives suspends the caller forever.
        // A broker that vanishes without resetting the connection leaves that
        // wait unbounded, which wedges `reconnect()` at the
        // `deactivateProfileInterest(namespace:)` it starts with.
        //
        // MQTTNIO keeps the connection open when its own ping is not answered,
        // and has no listener for that. `startKeepAlive()` replaces that ping.
        let mqttConfiguration = MQTTClient.Configuration(
            disablePing: true,
            keepAliveInterval: .seconds(30),
            connectTimeout: .milliseconds(Int64(configuration.connectionTimeoutMS)),
            timeout: .milliseconds(Int64(configuration.operationTimeoutMS)),
            userName: configuration.username,
            password: configuration.password,
            useSSL: configuration.usesTLS,
            tlsConfiguration: tlsConfiguration(usesTLS: configuration.usesTLS)
        )
        return MQTTClient(
            host: configuration.host,
            port: Int(configuration.port),
            identifier: identifier,
            eventLoopGroupProvider: .shared(eventLoopGroup),
            logger: nil,
            configuration: mqttConfiguration
        )
    }

    private func addListeners(to client: MQTTClient) {
        client.addPublishListener(named: "axoloty-runtime") { [weak self] result in
            self?.handlePublish(result)
        }
        client.addCloseListener(named: "axoloty-runtime") { [weak self] _ in
            self?.handleClose()
        }
    }

    deinit {
        lock.withLock {
            intentionalDisconnect = true
            keepAlive?.cancel()
        }
        client.shutdown(queue: .global()) { _ in }
        eventLoopGroup.shutdownGracefully { _ in }
    }

    private var currentClient: MQTTClient { lock.withLock { client } }

    func connect(will: RuntimeTransportLastWill?) {
        let mqttWill: (topicName: String, payload: ByteBuffer, qos: MQTTQoS, retain: Bool)? = will.map {
            var buffer = ByteBufferAllocator().buffer(capacity: $0.payload.count)
            buffer.writeBytes($0.payload)
            return (topicName: $0.topic, payload: buffer, qos: .atMostOnce, retain: false)
        }
        // Publish the connect future under the same lock that clears the
        // intentional-disconnect flag. A concurrent disconnect then either sees
        // the attempt or runs before it began; it cannot capture an empty slot
        // and let the connection settle unowned.
        let attempt: EventLoopFuture<Bool> = lock.withLock {
            intentionalDisconnect = false
            isLossReported = false
            connectionNumber &+= 1
            written = 0
            settled = 0
            let future = client.connect(cleanSession: true, will: mqttWill)
            connectAttempt = future
            return future
        }
        attempt.whenComplete { [weak self] result in
            switch result {
            case .success:
                self?.startKeepAlive()
                self?.delegate.runtimeMQTTClientDidBecomeOnline()
            case let .failure(error):
                self?.delegate.runtimeMQTTClientDidFail(error)
            }
        }
    }

    func disconnect() async {
        let (client, pending) = lock.withLock { () -> (MQTTClient, EventLoopFuture<Bool>?) in
            intentionalDisconnect = true
            keepAlive?.cancel()
            keepAlive = nil
            return (self.client, connectAttempt)
        }
        // Publications can still be written between the report of a loss and
        // this call. The connection does not carry them any more.
        if lock.withLock({ isLossReported }) { reportPossibleLoss() }
        // Intentional teardown is not a transport failure. In particular, a
        // clean reconnect may begin while the old connection has already
        // disappeared; forwarding that expected no-connection result would
        // race and fail the fresh start continuation.
        var isClosed = await closeConnection(of: client)
        guard let pending else { return }
        // A connect that has not assigned a connection yet ignores the
        // disconnect. Repeat it, because the attempt would otherwise wait for a
        // CONNACK until its timeout. Keep the future visible until it settles so
        // a concurrent caller, such as the start failure path and stop, waits
        // for the same attempt instead of treating it as already handled.
        let isSettled = NIOLockedValueBox(false)
        pending.whenComplete { _ in isSettled.withLockedValue { $0 = true } }
        while !isClosed, !isSettled.withLockedValue({ $0 }) {
            // Unlike `Task.sleep`, this also waits in a cancelled task.
            try? await eventLoopGroup.next().scheduleTask(in: .milliseconds(10)) {}.futureResult.get()
            isClosed = await closeConnection(of: client)
        }
        _ = try? await pending.get()
        lock.withLock {
            if connectAttempt === pending { connectAttempt = nil }
        }
        // No socket may outlive this call without an owner.
        await closeConnection(of: client)
    }

    /// Sends a DISCONNECT and closes the connection of one client.
    ///
    /// MQTTNIO closes the connection after it has written the DISCONNECT. If the
    /// broker does not read, a publication that is not written holds that back
    /// without a limit. The connection then closes without a DISCONNECT, which
    /// also fails the publication.
    ///
    /// - Returns: Whether there was a connection and the DISCONNECT was written.
    @discardableResult
    private func closeConnection(of client: MQTTClient) async -> Bool {
        let isFinished = NIOLockedValueBox(false)
        let forcedClose = eventLoopGroup.next().scheduleTask(in: disconnectTimeout) {
            // The broker does not read, so it may not have read the last ones.
            if self.shutDownClient(if: { !isFinished.withLockedValue { $0 } && self.client === client }) {
                self.reportPossibleLoss()
            }
        }
        // The shutdown makes this fail, because it closes the connection.
        let isClosed = (try? await client.disconnect()) != nil
        lock.withLock { isFinished.withLockedValue { $0 = true } }
        forcedClose.cancel()
        return isClosed
    }

    /// Closes the connection of the current client without a DISCONNECT.
    ///
    /// A client cannot connect again after its shutdown. It is replaced first,
    /// so that a later connect never uses the old one.
    ///
    /// - Parameter condition: Checked under the lock. The client stays when it
    ///   is `false`.
    /// - Returns: Whether the connection was closed.
    @discardableResult
    private func shutDownClient(if condition: () -> Bool) -> Bool {
        let old = lock.withLock { () -> MQTTClient? in
            guard condition() else { return nil }
            defer {
                client = Self.makeClient(
                    configuration: configuration, identifier: clientIdentifier, eventLoopGroup: eventLoopGroup
                )
                addListeners(to: client)
            }
            return client
        }
        old?.shutdown { _ in }
        return old != nil
    }

    /// Reports the publications that no ping answer has confirmed, each once.
    private func reportPossibleLoss() {
        let count = lock.withLock { () -> UInt64 in
            defer { settled = written }
            return written - settled
        }
        if count > 0 { delegate.runtimeMQTTClientMayHaveLost(count) }
    }

    /// Closes a lost connection that is still open after a further
    /// `operationTimeoutMS`.
    ///
    /// The runtime waits for the publication in flight before it reconnects. A
    /// broker that does not read would hold that up without a limit.
    private func scheduleClose(ofLost connection: UInt64) {
        let delay = TimeAmount.milliseconds(Int64(configuration.operationTimeoutMS))
        eventLoopGroup.next().scheduleTask(in: delay) { [weak self] in
            guard let self else { return }
            // `disconnect()` or a newer connection has already ended this one.
            self.shutDownClient { !self.intentionalDisconnect && self.connectionNumber == connection }
        }
    }

    func publish(topic: String, payload: [UInt8]) async throws {
        guard payload.count <= maximumPayloadBytes else {
            throw AxolotyError.invalidArgument(
                argument: "payload",
                reason: "must not exceed \(maximumPayloadBytes) bytes"
            )
        }
        var buffer = ByteBufferAllocator().buffer(capacity: payload.count)
        buffer.writeBytes(payload)
        // Await the write future so the runtime's outbound pump can provide
        // its drain-before-stop guarantee. Returning after merely scheduling
        // the MQTT publish lets an immediate reconnect/shutdown disconnect
        // the socket before queued lifecycle publications reach the broker.
        let (client, connection) = lock.withLock { (self.client, connectionNumber) }
        do {
            try await client.publish(to: topic, payload: buffer, qos: qos, retain: false).get()
            lock.withLock { if connection == connectionNumber { written += 1 } }
        } catch {
            throw AxolotyError.network(error: error, reason: "MQTT publication failed")
        }
    }

    func subscribe(_ topic: String) async throws -> Bool {
        do {
            let acknowledgement = try await currentClient.subscribe(
                to: [MQTTSubscribeInfo(topicFilter: topic, qos: qos)]
            ).get()
            return !acknowledgement.returnCodes.contains(.failure)
        } catch {
            throw AxolotyError.network(error: error, reason: "MQTT subscription failed")
        }
    }

    func unsubscribe(_ topic: String) async throws {
        do {
            // A lost broker cannot acknowledge, and a reconnect unsubscribes
            // from each route first. It must not wait for every timeout.
            guard !lock.withLock({ isLossReported }) else { throw MQTTError.noConnection }
            _ = try await currentClient.unsubscribe(from: [topic]).get()
        } catch {
            throw AxolotyError.network(error: error, reason: "MQTT unsubscription failed")
        }
    }

    func reportUnresponsiveBroker() async -> Bool {
        let connection = lock.withLock { connectionNumber }
        return (try? await ping(connection: connection).get()) != nil
    }

    /// Pings the broker at a fixed interval until the connection ends.
    ///
    /// The pings do not depend on other traffic. A publication completes when
    /// it is written to the socket, so it does not show that the broker is
    /// still there. The next interval starts after the previous answer, so at
    /// most one of these pings is open.
    private func startKeepAlive() {
        let eventLoop = eventLoopGroup.next()
        lock.withLock {
            guard !intentionalDisconnect, !isLossReported else { return }
            let connection = connectionNumber
            keepAlive?.cancel()
            keepAlive = eventLoop.scheduleRepeatedAsyncTask(
                initialDelay: pingInterval,
                delay: pingInterval
            ) { [weak self] _ in
                self?.ping(connection: connection) ?? eventLoop.makeSucceededVoidFuture()
            }
        }
    }

    /// Sends one ping, and reports the connection as lost when its answer does
    /// not arrive in time. The close listener reports a closed connection.
    ///
    /// The broker reads in order. Its answer therefore confirms every
    /// publication that was written before the ping.
    private func ping(connection: UInt64) -> EventLoopFuture<Void> {
        let (client, writtenBefore) = lock.withLock { (self.client, written) }
        let answer = client.ping()
        answer.whenSuccess { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                if connection == self.connectionNumber { self.settled = max(self.settled, writtenBefore) }
            }
        }
        answer.whenFailure { [weak self] error in
            guard case MQTTError.timeout = error, let self,
                  self.claimLossReport(of: connection) else { return }
            self.scheduleClose(ofLost: connection)
            self.reportPossibleLoss()
            self.delegate.runtimeMQTTClientDidFail(error)
        }
        return answer
    }

    /// Ends the keepalive of a lost connection.
    ///
    /// - Parameter connection: The connection that was lost, or `nil` for the
    ///   newest one.
    /// - Returns: Whether to report the loss. It is reported once, and not for
    ///   an older connection or after `disconnect()`.
    private func claimLossReport(of connection: UInt64? = nil) -> Bool {
        lock.withLock {
            guard !intentionalDisconnect, !isLossReported,
                  connection == nil || connection == connectionNumber else { return false }
            isLossReported = true
            keepAlive?.cancel()
            keepAlive = nil
            return true
        }
    }

    static func measureBufferCopies(payload: [UInt8]) -> (outboundByteBufferCopy: Duration, inboundArrayCopy: Duration) {
        let outboundStart = ContinuousClock.now
        var buffer = ByteBufferAllocator().buffer(capacity: payload.count)
        buffer.writeBytes(payload)
        let outboundDuration = outboundStart.duration(to: .now)

        let inboundStart = ContinuousClock.now
        let copied = Array(buffer.readableBytesView)
        let inboundDuration = inboundStart.duration(to: .now)
        precondition(copied.count == payload.count)
        return (outboundDuration, inboundDuration)
    }

    private func handlePublish(_ result: Result<MQTTPublishInfo, Error>) {
        switch result {
        case let .success(info):
            let payloadBytes = info.payload.readableBytes
            // Reject oversized payloads before copying the assembled NIO
            // ByteBuffer into a Swift [UInt8]. MQTTNIO 2.13.0 buffers the full
            // MQTT packet in its decoder before this listener runs.
            guard payloadBytes <= maximumPayloadBytes else {
                delegate.runtimeMQTTClientDidReceiveOversized(
                    topic: info.topicName,
                    payloadByteCount: payloadBytes
                )
                return
            }
            let payload = Array(info.payload.readableBytesView)
            delegate.runtimeMQTTClientDidReceive(topic: info.topicName, payload: payload)
        case let .failure(error):
            delegate.runtimeMQTTClientDidFail(error)
        }
    }

    private func handleClose() {
        guard claimLossReport() else { return }
        reportPossibleLoss()
        delegate.runtimeMQTTClientDidBecomeOffline()
    }

    private static func tlsConfiguration(usesTLS: Bool) -> MQTTClient.TLSConfigurationType? {
        guard usesTLS else { return nil }
#if canImport(Network)
        return .ts(TSTLSConfiguration(certificateVerification: .fullVerification))
#else
        var configuration = TLSConfiguration.makeClientConfiguration()
        configuration.certificateVerification = .fullVerification
        return .niossl(configuration)
#endif
    }
}
