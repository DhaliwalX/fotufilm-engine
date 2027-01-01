import Foundation
#if canImport(Android)
// Foundation carries math.h onto Android but not the POSIX headers this file is written against.
import Android
#elseif os(Windows)
import WinSDK
#endif

/// A buffer that a large render can hold for its whole duration without spending the process's
/// memory allowance on it. iOS kills an app for the *dirty* pages it holds, not for the address
/// space it has mapped.
public final class MappedBuffer: @unchecked Sendable {
    public enum StoragePreference: Sendable {
        /// Large buffers use temporary files to limit resident memory.
        case automatic
        /// Keep a buffer in memory only within the caller's explicit allowance.
        /// Larger buffers retain automatic storage; allocation failure may use a file.
        case memory(upTo: Int)
        /// Limits anonymous memory for this allocation. Sizes above the cap must use a
        /// temporary file or fail; they never fall back to anonymous memory. A zero or
        /// negative cap requires file backing even below `mappingThreshold`.
        /// Sizes at or below the cap try memory first and may fall back to a file.
        /// This does not limit aggregate allocations or the residency of mapped pages.
        case boundedMemory(upTo: Int)
    }

    /// Above this, a buffer is worth putting on disk.
    public static let mappingThreshold = 32 << 20

    public let byteCount: Int
    /// False when this fell back to — or never left — anonymous memory.
    public let isMapped: Bool
    /// The allowance reserved by this allocation, including an explicit memory preference.
    public var residentByteCount: Int { isMapped ? 0 : byteCount }
    public let baseAddress: UnsafeMutableRawPointer
    /// The backing file, kept open for `write`; -1 when not mapped, and always on Windows.
    private let descriptor: Int32
    /// Whether the memory is whole pages from the kernel and not the allocator's.
    private let isPaged: Bool
    /// From here on, anonymous memory is taken from the kernel. The allocator may keep a large block
    /// for its next user, where it still counts against the app.
    static let pagedThreshold = 1 << 20

    /// The bytes that are this buffer's own from `baseAddress`: whole pages of a mapping, and for an
    /// allocator's block no more than were asked for.
    public var ownedByteCount: Int {
        #if canImport(Darwin)
        guard isMapped || isPaged else { return byteCount }
        let page = Int(getpagesize())
        return (byteCount + page - 1) / page * page
        #else
        return byteCount
        #endif
    }

    /// Allocates `byteCount` bytes using the requested per-allocation storage policy.
    public convenience init?(byteCount: Int, storage: StoragePreference = .automatic) {
        self.init(byteCount: byteCount, storage: storage, allocation: .system)
    }

    /// Per-call resource factories keep allocation-failure tests independent of process globals.
    /// Successful factories must retain the standard malloc/free and mmap/munmap ownership.
    struct Allocation {
        var memory: (Int) -> UnsafeMutableRawPointer?
        var file: (Int) -> (UnsafeMutableRawPointer, Int32)?
        /// Zeroed whole pages, which `munmap` gives back; nil where there are none to have.
        var pages: (Int) -> UnsafeMutableRawPointer? = MappedBuffer.pages

        static var system: Self {
            Self(memory: { malloc($0) }, file: MappedBuffer.map)
        }
    }

    init?(byteCount: Int, storage: StoragePreference, allocation: Allocation) {
        guard byteCount > 0 else { return nil }
        self.byteCount = byteCount
        let prefersMemory: Bool
        let requiresMapping: Bool
        switch storage {
        case .automatic:
            prefersMemory = false; requiresMapping = false
        case .memory(let limit):
            prefersMemory = byteCount <= limit; requiresMapping = false
        case .boundedMemory(let limit):
            prefersMemory = byteCount <= max(0, limit)
            requiresMapping = !prefersMemory
        }
        if requiresMapping || (!prefersMemory && byteCount >= Self.mappingThreshold) {
            if let (mapped, descriptor) = allocation.file(byteCount) {
                baseAddress = mapped
                self.descriptor = descriptor
                isMapped = true
                isPaged = false
                return
            }
            guard !requiresMapping else { return nil }
        }
        if byteCount >= Self.pagedThreshold, let paged = allocation.pages(byteCount) {
            baseAddress = paged
            descriptor = -1
            isMapped = false
            isPaged = true
            return
        }
        guard let memory = allocation.memory(byteCount) else {
            guard prefersMemory, let (mapped, descriptor) = allocation.file(byteCount) else { return nil }
            baseAddress = mapped
            self.descriptor = descriptor
            isMapped = true
            isPaged = false
            return
        }
        memory.initializeMemory(as: UInt8.self, repeating: 0, count: byteCount)
        baseAddress = memory
        descriptor = -1
        isMapped = false
        isPaged = false
    }

    deinit {
        if isMapped {
            #if os(Windows)
            UnmapViewOfFile(baseAddress)
            #elseif !os(WASI)
            munmap(baseAddress, byteCount)
            close(descriptor)
            #endif
        } else if isPaged {
            #if canImport(Darwin)
            munmap(baseAddress, byteCount)
            #endif
        } else {
            free(baseAddress)
        }
    }

    private static func pages(byteCount: Int) -> UnsafeMutableRawPointer? {
        #if canImport(Darwin)
        let memory = mmap(nil, byteCount, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)
        return memory == MAP_FAILED ? nil : memory
        #else
        return nil
        #endif
    }

    /// Maps a temporary file, or nil if any step of it fails.
    private static func map(byteCount: Int) -> (UnsafeMutableRawPointer, Int32)? {
        #if os(WASI)
        // WebAssembly linear memory cannot map files. Policies that require mapping fail;
        // other policies retain their existing allocator fallback above.
        return nil
        #elseif os(Windows)
        // A section backed by the paging file: Windows writes its pages out under pressure, as it
        // would a temporary file's, and there is no file to clean up. The view keeps the section
        // alive once its handle is closed.
        let size = UInt64(byteCount)
        guard let section = CreateFileMappingW(INVALID_HANDLE_VALUE, nil, DWORD(PAGE_READWRITE),
                                               DWORD(size >> 32), DWORD(size & 0xffff_ffff), nil)
        else { return nil }
        defer { CloseHandle(section) }
        guard let mapped = MapViewOfFile(section, DWORD(FILE_MAP_READ | FILE_MAP_WRITE), 0, 0,
                                         SIZE_T(byteCount)) else { return nil }
        return (mapped, -1)
        #else
        let path = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("fotufilm-\(UUID().uuidString)")
        let descriptor = open(path, O_RDWR | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { return nil }
        unlink(path)
        guard ftruncate(descriptor, off_t(byteCount)) == 0 else {
            close(descriptor)
            return nil
        }
        let mapped = mmap(nil, byteCount, PROT_READ | PROT_WRITE,
                          MAP_SHARED, descriptor, 0)
        // `MAP_FAILED` is `((void *)-1)`, a cast Swift does not import as a constant on every
        // platform, and `mmap` comes back optional on some of them and not on others. The failure
        // it reports is the same one either way.
        guard let mapped = mapped as UnsafeMutableRawPointer?,
              Int(bitPattern: mapped) != -1 else {
            close(descriptor)
            return nil
        }
        return (mapped, descriptor)
        #endif
    }

    /// Stores `count` bytes at `byteOffset` through the file rather than the mapping. Writing a
    /// large mapping dirties its pages faster than the kernel will write them back, and it
    /// answers by stalling the writer — an iPhone spent thirty seconds of a forty-second
    /// rasterise stopped that way — where the file's own write path streams them out. The
    /// mapping sees the bytes the same: it is the same page cache.
    public func write(from source: UnsafeRawPointer, byteOffset: Int, byteCount count: Int) {
        let stored = store(from: source, byteOffset: byteOffset, byteCount: count)
        guard stored < count, count > 0, byteOffset >= 0, byteOffset + count <= byteCount else { return }
        // The mapping is still the truth of the buffer; what the file would not take goes in through it.
        baseAddress.advanced(by: byteOffset + stored).copyMemory(
            from: source.advanced(by: stored), byteCount: count - stored)
    }

    /// `write` for bytes that can stay where they are: returns how many the buffer took, which is fewer than
    /// `count` when the disk is full. Putting the rest in through the mapping would then only hold it in memory.
    public func store(from source: UnsafeRawPointer, byteOffset: Int, byteCount count: Int) -> Int {
        guard count > 0, byteOffset >= 0, byteOffset + count <= byteCount else { return 0 }
        guard isMapped else {
            baseAddress.advanced(by: byteOffset).copyMemory(from: source, byteCount: count)
            return count
        }
        #if os(Windows)
        baseAddress.advanced(by: byteOffset).copyMemory(from: source, byteCount: count)
        return count
        #else
        var written = 0
        while written < count {
            let result = pwrite(descriptor, source.advanced(by: written), count - written,
                                off_t(byteOffset + written))
            if result <= 0 {
                if result < 0 && errno == EINTR { continue }
                break
            }
            written += result
        }
        return written
        #endif
    }

    /// Asks the kernel to begin writing this range back.
    public func flush(byteOffset: Int, byteCount count: Int) {
        #if !os(WASI) && !os(Windows)
        guard isMapped, count > 0, byteOffset >= 0,
              byteOffset + count <= byteCount else { return }
        let page = Int(getpagesize())
        let start = byteOffset - byteOffset % page
        msync(baseAddress.advanced(by: start), byteOffset - start + count,
              MS_ASYNC)
        #endif
    }

    /// The buffer as the one element type it holds.
    public func bound<T>(to type: T.Type) -> UnsafeMutableBufferPointer<T> {
        let count = byteCount / MemoryLayout<T>.stride
        return UnsafeMutableBufferPointer(
            start: baseAddress.bindMemory(to: type, capacity: count),
            count: count)
    }

    /// What automatic storage of this size reserves. Use `residentByteCount` for an allocation
    /// that supplies an explicit storage preference or may have fallen back to memory.
    public static func residentBytes(_ byteCount: Int) -> Int {
        #if os(WASI)
        return byteCount
        #else
        byteCount >= mappingThreshold ? 0 : byteCount
        #endif
    }
}
