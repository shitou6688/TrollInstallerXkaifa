"""Exercise the production preloader on macOS with a controlled native downloader."""
from pathlib import Path
import subprocess
import tempfile

source = Path('TrollInstallerX/Installer/Installation.swift').read_text()
# KernelPreloader.startPreload() calls kernelCacheIsUsable(), which is defined
# near the top of Installation.swift, outside the class extraction range.
# Extract it too so the harness compiles against the real implementation.
def extract_func(name):
    start = source.index('func ' + name)
    end = source.index('\n}\n', start) + len('\n}\n')
    return source[start:end]

# kernelCacheIsUsable depends on currentKernelIdentity; KernelPreloader
# publish path calls writeKernelCacheMeta. Extract all three real impls.
kernel_cache_usable = '\n'.join(extract_func(name) for name in [
    'currentKernelIdentity', 'kernelIndexEntryFingerprint',
    'kernelIndexGeneratedAt', 'parseKernelIndexData',
    'loadBundledKernelIndex', 'validatedServerKernelIndex',
    'loadCachedServerKernelIndex', 'bestLocalKernelIndex',
    'currentKernelIndexEntry', 'kernelCacheCRC32',
    'writeKernelCacheMeta', 'kernelCacheIsUsable',
])
preloader = kernel_cache_usable + '\n' + source[source.index('class KernelPreloader {'):source.index('\nfunc checkForMDCUnsandbox')]
stub = r'''
import Foundation
let fileManager = FileManager.default
let mode = CommandLine.arguments[1]
let root = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
try fileManager.createDirectory(atPath: root, withIntermediateDirectories: true)
defer { try? fileManager.removeItem(atPath: root) }
let docsDir = root
let serverKernelIndexCachePath = root + "/KernelIndex.server.plist"
let kernelPreloadPath = root + "/preload"
let kernelPath = root + (mode == "save-failure" ? "/missing/kernel" : "/kernel")
let entered = DispatchSemaphore(value: 0)
let releaseDownload = DispatchSemaphore(value: 0)
let downloadFinished = DispatchSemaphore(value: 0)
enum Logger { static func setKernelDownloadProgress(_ progress: Double?) {} }
func checkForMDCUnsandbox() -> Bool { false }
func tryKernelIndexDownload(_ path: String, isPreload: Bool = false) -> Bool { false }
func grab_kernelcache(_ path: String) -> Bool {
    entered.signal()
    if mode == "cancelled" { releaseDownload.wait() }
    try! Data("downloaded-kernel".utf8).write(to: URL(fileURLWithPath: path))
    downloadFinished.signal()
    return true
}
'''
checks = r'''
let loader = KernelPreloader.shared
loader.startPreload()
assert(entered.wait(timeout: .now() + 5) == .success)
if mode == "cancelled" {
    loader.cancelPreload()
    try Data("foreground-kernel".utf8).write(to: URL(fileURLWithPath: kernelPath))
    releaseDownload.signal()
    let deadline = Date().addingTimeInterval(5)
    assert(downloadFinished.wait(timeout: .now() + 5) == .success)
    while fileManager.fileExists(atPath: kernelPreloadPath) && Date() < deadline {
        Thread.sleep(forTimeInterval: 0.01)
    }
    assert(try String(contentsOfFile: kernelPath) == "foreground-kernel")
    assert(!loader.status.isSuccess)
    assert(!fileManager.fileExists(atPath: kernelPreloadPath))
} else {
    let result = loader.waitForPreload(timeout: 5)
    assert(loader.status.isComplete && !loader.status.isPreloading)
    assert(result == (mode == "success"))
    assert(loader.status.isSuccess == (mode == "success"))
    assert(!fileManager.fileExists(atPath: kernelPreloadPath))
    if mode == "success" {
        assert(try String(contentsOfFile: kernelPath) == "downloaded-kernel")
    } else {
        assert(!fileManager.fileExists(atPath: kernelPath))
    }
}
print("PASS: \(mode)")
'''
# Throwing operations must be evaluated outside assert's nonthrowing autoclosure.
checks = checks.replace('assert(try String(contentsOfFile: kernelPath) == "foreground-kernel")',
                        'let contents = try String(contentsOfFile: kernelPath); assert(contents == "foreground-kernel")')
checks = checks.replace('assert(try String(contentsOfFile: kernelPath) == "downloaded-kernel")',
                        'let contents = try String(contentsOfFile: kernelPath); assert(contents == "downloaded-kernel")')
with tempfile.TemporaryDirectory() as temp:
    harness = Path(temp) / 'Preloader.swift'
    harness.write_text(stub + preloader + checks)
    for mode in ['success', 'save-failure', 'cancelled']:
        subprocess.run(['swift', '-swift-version', '5', str(harness), mode], check=True)
