import Foundation
let h = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_NOW)
typealias F = @convention(c) () -> Int32
if let p = dlsym(h, "SACLockScreenImmediate") { print("asked to lock:", unsafeBitCast(p, to: F.self)()) } else { print("no such name") }
