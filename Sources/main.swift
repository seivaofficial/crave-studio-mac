import AppKit
import Darwin

umask(0o077)
if Settings.demo {
  do {
    try Settings.checkDemo()
    exit(0)
  } catch {
    fputs("Demo failed. Check local queue.\n", stderr)
    exit(1)
  }
}
guard Settings.valid(Settings.origin) else {
  fputs("Invalid queue address.\n", stderr)
  exit(1)
}
if CommandLine.arguments == [CommandLine.arguments[0], "--enroll"] {
  do {
    print(try Vault.enrollmentDigest())
    exit(0)
  } catch {
    fputs("Enrollment failed. Check Keychain access.\n", stderr)
    exit(1)
  }
}
do { try Storage.prepare() } catch { exit(1) }
let lock = open(
  Storage.directory.appendingPathComponent("studio.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600
)
guard lock >= 0 else { exit(1) }
guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { exit(0) }
let app = NSApplication.shared
let delegate = StudioApp()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
