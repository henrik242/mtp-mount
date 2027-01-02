// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import IOKit
import IOUSBHost
import os

private let log = Logger(subsystem: MtpAgentConfig.logSubsystem, category: "usb")

/// IOReturn values used below (the IOKit macros aren't visible to Swift).
private enum IOReturnCode {
    static let success: Int32 = 0
    static let aborted = Int32(bitPattern: 0xE000_02EB)
    static let timeout = Int32(bitPattern: 0xE000_02D6)
}

/// Finds MTP interfaces in the IOKit registry and opens them with IOUSBHost.
final class NativeMtpBus: MtpBus {
    /// Interface services from the last `detect()`, by device location.
    private var services: [UInt64: io_service_t] = [:]

    deinit { services.values.forEach { IOObjectRelease($0) } }

    func detect() throws -> [RawDeviceInfo] {
        services.values.forEach { IOObjectRelease($0) }
        services = [:]
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostInterface"),
                                           &iterator) == KERN_SUCCESS else {
            throw MtpError(.failed, "Couldn't list USB interfaces.")
        }
        defer { IOObjectRelease(iterator) }
        var found: [RawDeviceInfo] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            guard Self.isMTPInterface(service),
                  let location = Self.number(service, "locationID", inParents: true),
                  services[UInt64(location)] == nil else {
                IOObjectRelease(service)
                continue
            }
            let info = RawDeviceInfo(location: UInt64(location),
                                     vendor: UInt16(truncatingIfNeeded: Self.number(service, "idVendor", inParents: true) ?? 0),
                                     product: UInt16(truncatingIfNeeded: Self.number(service, "idProduct", inParents: true) ?? 0))
            services[info.location] = service
            found.append(info)
        }
        return found
    }

    func open(_ info: RawDeviceInfo) throws -> MtpDevice {
        guard let service = services[info.location] else {
            throw MtpError(.noDevice, "The device is no longer attached.")
        }
        return try NativeMtpDevice(transport: USBTransport(service: service))
    }

    // MARK: - Registry

    /// Vendors whose MTP interface is vendor-specific without "MTP" in its name.
    private static let knownMTPVendors: Set<Int> = [0x091E]   // Garmin

    /// PTP/MTP: the Still Image class (PTP, also used by MTP devices and by
    /// phones in PTP mode), or a vendor-specific interface named "MTP"
    /// (Android) or from a known MTP vendor, with bulk in/out + interrupt.
    private static func isMTPInterface(_ service: io_service_t) -> Bool {
        let cls = number(service, "bInterfaceClass") ?? -1
        let sub = number(service, "bInterfaceSubClass") ?? -1
        let proto = number(service, "bInterfaceProtocol") ?? -1
        if cls == 6 && sub == 1 && proto == 1 { return true }
        guard cls == 0xFF, number(service, "bNumEndpoints") == 3 else { return false }
        let name = [string(service, "kUSBString"), string(service, "USB Interface Name")]
            .compactMap { $0 }.joined(separator: " ")
        if name.localizedCaseInsensitiveContains("MTP") { return true }
        return knownMTPVendors.contains(number(service, "idVendor", inParents: true) ?? -1)
    }

    private static func property(_ service: io_service_t, _ key: String, inParents: Bool) -> Any? {
        let options = inParents ? IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents) : 0
        return IORegistryEntrySearchCFProperty(service, kIOServicePlane, key as CFString, kCFAllocatorDefault, options)
    }

    private static func number(_ service: io_service_t, _ key: String, inParents: Bool = false) -> Int? {
        (property(service, key, inParents: inParents) as? NSNumber)?.intValue
    }

    private static func string(_ service: io_service_t, _ key: String) -> String? {
        property(service, key, inParents: false) as? String
    }
}

/// Bulk/interrupt I/O on one PTP/MTP interface via IOUSBHost.
///
/// Bulk transfers use IOUSBHost's blocking calls on the agent's queue; only
/// the event read is asynchronous, with its completions on this transport's
/// own queue. Closing destroys the interface, which aborts every pending
/// request - including the event read - so nothing outlives it.
final class USBTransport: PTPTransport {
    private let interface: IOUSBHostInterface
    private let bulkIn: IOUSBHostPipe
    private let bulkOut: IOUSBHostPipe
    private let interruptIn: IOUSBHostPipe?
    let maxPacketSize: Int
    private let ioQueue = DispatchQueue(label: "no.synth.mtpmount.agent.usb-io")
    /// How long one bulk transfer may take (a big folder can make a device
    /// think for a while before answering).
    private static let timeout: TimeInterval = 60
    /// The same until the device has answered once. A device that still has
    /// an old response to send takes no command; the next open drains it.
    private static let firstTimeout: TimeInterval = 10
    private var answered = false
    /// How long to wait for leftovers when draining at open.
    private static let drainTimeout: TimeInterval = 0.2
    /// How long draining may take in all.
    private static let drainLimit: TimeInterval = 3
    /// Set after the first failed transfer: the pipes may be halted or out of
    /// step with the device, so later I/O fails at once instead of waiting
    /// out another timeout. The owner reopens the device.
    private var broken: MtpError?

    /// The open failure last logged, so a device that stays held is logged
    /// once. Only touched on the agent's device queue.
    private static var loggedOpenFailure: String?

    private let lock = NSLock()
    private var events: [Data] = []
    private var eventsFailed = false
    private var eventFailureReported = false
    private var closed = false

    init(service: io_service_t) throws {
        let owner = Self.exclusiveOwner(service, inParents: false)
        if let held = UsbOpenFailure.heldBeforeOpen(interfaceOwner: owner, ownPID: getpid()) {
            let detail = "not opening the USB interface: \(owner.map { "\($0.name) pid \($0.pid)" } ?? "") holds it"
            if Self.loggedOpenFailure != detail {
                Self.loggedOpenFailure = detail
                log.notice("\(detail, privacy: .public)")
            }
            throw held
        }
        do {
            interface = try IOUSBHostInterface(__ioService: service, options: [], queue: ioQueue,
                                               interestHandler: nil)
        } catch {
            let interfaceOwner = Self.exclusiveOwner(service, inParents: false)
            let deviceOwner = Self.exclusiveOwner(service, inParents: true)
            let codes = UsbOpenFailure.codes(error).map { String(format: "0x%08X", UInt32(bitPattern: $0)) }
            let detail = "(\(codes.joined(separator: " < "))); "
                + "interface owner: \(interfaceOwner.map { "\($0.name) pid \($0.pid)" } ?? "none"), "
                + "device owner: \(deviceOwner.map { "\($0.name) pid \($0.pid)" } ?? "none")"
            if Self.loggedOpenFailure != detail {
                Self.loggedOpenFailure = detail
                log.notice("opening the USB interface failed \(detail, privacy: .public)")
            }
            throw UsbOpenFailure.error(for: error, interfaceOwner: interfaceOwner, deviceOwner: deviceOwner,
                                       ownPID: getpid())
        }

        var bulkInAddress: Int?, bulkOutAddress: Int?, interruptAddress: Int?
        var packet = 512
        let config = interface.configurationDescriptor
        let ifd = interface.interfaceDescriptor
        var current = UnsafeRawPointer(ifd).assumingMemoryBound(to: IOUSBDescriptorHeader.self)
        while let endpoint = IOUSBGetNextEndpointDescriptor(config, ifd, current) {
            let address = Int(endpoint.pointee.bEndpointAddress)
            let type = endpoint.pointee.bmAttributes & 0x03
            let isIn = address & 0x80 != 0
            if type == 2 && isIn {
                bulkInAddress = address
                packet = Int(UInt16(littleEndian: endpoint.pointee.wMaxPacketSize) & 0x7FF)
            } else if type == 2 {
                bulkOutAddress = address
            } else if type == 3 && isIn {
                interruptAddress = address
            }
            current = UnsafeRawPointer(endpoint).assumingMemoryBound(to: IOUSBDescriptorHeader.self)
        }
        guard let bulkInAddress, let bulkOutAddress else {
            interface.destroy()
            log.error("the MTP interface has no bulk endpoints")
            throw UsbOpenFailure.couldNotOpen
        }
        let opened = interface   // a local, so the closure below doesn't capture self early
        do {
            bulkIn = try opened.copyPipe(withAddress: bulkInAddress)
            bulkOut = try opened.copyPipe(withAddress: bulkOutAddress)
            interruptIn = try interruptAddress.map { try opened.copyPipe(withAddress: $0) }
        } catch {
            interface.destroy()
            log.error("opening the USB endpoints failed: \(error.logDescription, privacy: .public)")
            throw UsbOpenFailure.couldNotOpen
        }
        Self.loggedOpenFailure = nil
        maxPacketSize = max(packet, 64)
        drainStaleInput()
        armEventRead()
    }

    /// Who holds `service` for exclusive use, per the registry's
    /// `UsbExclusiveOwner`. With `inParents`, the entries above it (the
    /// device) are searched as well.
    private static func exclusiveOwner(_ service: io_service_t, inParents: Bool) -> UsbOwner? {
        let options = inParents ? IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents) : 0
        guard let value = IORegistryEntrySearchCFProperty(service, kIOServicePlane, "UsbExclusiveOwner" as CFString,
                                                          kCFAllocatorDefault, options) as? String else { return nil }
        return UsbOwner(registryValue: value)
    }

    /// Read off whatever an earlier session left unread. Android won't accept
    /// a new command while its last response is still queued, so a leftover
    /// from a timed-out or killed session would stall every later open.
    private func drainStaleInput() {
        // The camera service can leave a list of all files on the phone.
        let deadline = Date().addingTimeInterval(Self.drainLimit)
        var total = 0
        var more = true
        while more, Date() < deadline {
            autoreleasepool {
                guard let io = try? ioBuffer(maxPacketSize * 32) else { more = false; return }
                let (status, moved) = submit(bulkIn, io, timeout: Self.drainTimeout)
                total += moved
                // An empty packet can come between the data and the response.
                more = status == IOReturnCode.success || moved > 0
            }
        }
        if total > 0 { log.notice("discarded \(total) stale bytes from the device\(more ? "; there are more" : "", privacy: .public)") }
    }

    deinit { close() }

    // MARK: - PTPTransport

    func write(_ data: Data) throws {
        try Self.drained { try self.writeOnce(data) }
    }

    func read(capacity: Int) throws -> Data {
        try Self.drained { try self.readOnce(capacity: capacity) }
    }

    /// Run `body` in its own autorelease pool. IOUSBHost's I/O buffers are
    /// autoreleased, and a serial queue drains its pool only when it goes
    /// idle: during a long run of requests (a reimport lists thousands of
    /// folders) the buffers pile up until the kernel has none left. The body
    /// throws outside the pool's closure, which doesn't throw.
    private static func drained<T>(_ body: () throws -> T) throws -> T {
        var result: Result<T, Error>?
        autoreleasepool {
            do {
                result = .success(try body())
            } catch {
                result = .failure(error)
            }
        }
        guard let result else { throw MtpError(.disconnected, "The USB transfer didn't run.") }
        return try result.get()
    }

    private func writeOnce(_ data: Data) throws {
        var buffer: NSMutableData?
        if !data.isEmpty {
            let io = try ioBuffer(data.count)
            // No withUnsafeBytes closure here: Xcode 26.6 compiled it to leave
            // the buffer in the Swift error register (x21), so every write
            // "threw" its own buffer and over-released it.
            data.copyBytes(to: io.mutableBytes.assumingMemoryBound(to: UInt8.self), count: data.count)
            buffer = io
        }
        let sent = try transfer(bulkOut, buffer)
        if sent != data.count {
            throw MtpError(.disconnected, "Short USB write (\(sent) of \(data.count) bytes).")
        }
    }

    private func readOnce(capacity: Int) throws -> Data {
        let io = try ioBuffer(capacity)
        let received = try transfer(bulkIn, io)
        answered = true
        return Data(bytes: io.bytes, count: received)
    }

    func takeEvents() -> [Data]? {
        lock.lock()
        defer { lock.unlock() }
        if eventsFailed {
            // Report the failure once; afterwards there are simply no events.
            if eventFailureReported { return [] }
            eventFailureReported = true
            return nil
        }
        defer { events = [] }
        return events
    }

    func cancelTransaction(_ transactionID: UInt32) throws {
        // Recovering mid-transfer needs a class-specific Cancel request plus
        // pipe resets; reopening the session is simpler and just as effective.
        throw MtpError(.disconnected, "Transfer cancelled; the session will be reopened.")
    }

    func close() {
        lock.lock()
        let wasClosed = closed
        closed = true
        lock.unlock()
        if !wasClosed { interface.destroy() }
    }

    // MARK: - I/O

    private func ioBuffer(_ size: Int) throws -> NSMutableData {
        do {
            return try interface.ioData(withCapacity: size)
        } catch {
            throw MtpError(.disconnected, "Couldn't allocate a USB buffer: \(error.localizedDescription)")
        }
    }

    /// One synchronous transfer; returns the number of bytes moved. The first
    /// failure breaks the transport for good.
    private func transfer(_ pipe: IOUSBHostPipe, _ buffer: NSMutableData?) throws -> Int {
        if let broken { throw broken }
        let (status, moved) = submit(pipe, buffer, timeout: answered ? Self.timeout : Self.firstTimeout)
        guard status == IOReturnCode.success else {
            let e = MtpError(.disconnected, status == IOReturnCode.timeout
                ? "The device didn't answer. Unlock it, and on a phone allow access to its data if asked."
                : String(format: "USB transfer failed (IOReturn 0x%08X).", UInt32(bitPattern: status)))
            broken = e
            throw e
        }
        return moved
    }

    /// One blocking request; returns its status and the bytes moved.
    private func submit(_ pipe: IOUSBHostPipe, _ buffer: NSMutableData?,
                        timeout: TimeInterval) -> (IOReturn, Int) {
        var moved = 0
        do {
            try pipe.__sendIORequest(with: buffer, bytesTransferred: &moved, completionTimeout: timeout)
            return (IOReturnCode.success, moved)
        } catch {
            return (IOReturn(truncatingIfNeeded: (error as NSError).code), moved)
        }
    }

    /// Keep one interrupt read outstanding; each completion queues an event
    /// and re-arms it. Runs on `ioQueue`.
    private func armEventRead() {
        guard let pipe = interruptIn else {
            lock.lock(); eventsFailed = true; lock.unlock()
            log.notice("device has no event endpoint; changes made on the device appear after a reconnect")
            return
        }
        let buffer: NSMutableData
        do {
            buffer = try ioBuffer(max(maxPacketSize, 64))
        } catch {
            lock.lock(); eventsFailed = true; lock.unlock()
            return
        }
        do {
            try pipe.enqueueIORequest(with: buffer, completionTimeout: 0) { [weak self] status, bytes in
                guard let self else { return }
                self.lock.lock()
                if self.closed {
                    self.lock.unlock()
                    return
                }
                if status == IOReturnCode.success {
                    if bytes > 0 { self.events.append(Data(bytes: buffer.bytes, count: bytes)) }
                    self.lock.unlock()
                    self.armEventRead()
                } else {
                    if status != IOReturnCode.aborted { self.eventsFailed = true }
                    self.lock.unlock()
                }
            }
        } catch {
            lock.lock(); eventsFailed = true; lock.unlock()
        }
    }
}
