//
//  NanoMuseHandsWorker.swift
//  nanoMuse
//
//  Blocking Hands work (the Rust launcher and PKInProcess) runs on a thread of its own with a
//  large stack. Swift concurrency worker threads have about 544 KB; the launcher's async stack
//  (idevice, TLS, TSS) overflowed it and the task died on the stack guard page (crash log:
//  EXC_BAD_ACCESS / KERN_PROTECTION_FAILURE, "Could not determine thread index for stack guard
//  region", thread com.apple.root.user-initiated-qos.cooperative). An 8 MB thread keeps the
//  blocking work off the cooperative pool.
//

import Foundation

enum NanoMuseHandsWorker {
    /// Runs `body` on a fresh thread with an 8 MB stack and returns its result.
    static func run<T>(_ body: @escaping () -> T) async -> T {
        await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            let thread = Thread {
                continuation.resume(returning: body())
            }
            thread.stackSize = 8 * 1024 * 1024
            thread.start()
        }
    }
}
