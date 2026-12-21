import Darwin
import Foundation

// The caller has already been authenticated by audit token and signing hash.
@_cdecl("dbb_sync_hosts")
func syncHosts(_ bytes: UnsafeRawPointer?, _ length: Int) -> Int32 {
    guard getuid() == 0, geteuid() == 0 else { return EPERM }
    guard (0...ManagedHosts.limit).contains(length), length == 0 || bytes != nil else { return EINVAL }
    return autoreleasepool {
        let body = bytes.map { Data(bytes: $0, count: length) } ?? Data()
        do {
            try ManagedHosts.update(file: "/private/etc/hosts", payload: body, owner: 0)
            return 0
        } catch let failure as ManagedHosts.Failure { return failure.code }
        catch { return EIO }
    }
}
