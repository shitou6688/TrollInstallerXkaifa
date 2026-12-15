"""Read-only inventory of integration gaps; does not establish device support."""
import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def read(path):
    return (ROOT / path).read_text(encoding="utf-8")


def collect():
    installer = read("TrollInstallerX/Installer/Installation.swift")
    direct = installer.split("func doDirectInstall", 1)[1].split("func doIndirectInstall", 1)[0]
    exploit = read("TrollInstallerX/Models/Exploit.swift")
    primitives = read("TrollInstallerX/Exploitation/libjailbreak/primitives_external.h")
    header = read("TrollInstallerX/Exploitation/libjailbreak/primitives_IOSurface.h")
    implementation = read("TrollInstallerX/Exploitation/libjailbreak/primitives_IOSurface.m")
    library = "\n".join(p.read_text(encoding="utf-8") for p in sorted(
        (ROOT / "TrollInstallerX/Exploitation/libjailbreak").glob("*"))
        if p.suffix in {".c", ".h", ".m"})
    device = read("TrollInstallerX/Models/Device.swift")
    ui = read("TrollInstallerX/UI/MainView.swift")
    return {
        "kind": "source_inventory_only_not_runtime_validation",
        "upstream": json.loads(Path(__file__).with_name("upstream-evidence.json").read_text(encoding="utf-8"))["upstream"],
        "current_integration": {
            "direct_calls_dmafail": "dmaFail.initialise()" in direct,
            "swift_callback_returns_bool": "@convention(c) () -> Bool" in exploit,
            "has_physical_write_callback": "(*physwritebuf)" in primitives,
            "has_cache_mode_mapping": "IOSurface_map_withCacheMode" in library,
            "has_minimum_safe_read_size": "krwMinSafeReadSize" in primitives,
            "iosurface_header_signature": re.search(r"[^\n]*IOSurface_map\([^;]+;", header).group(0).strip(),
            "iosurface_implementation_signature": re.search(r"[^\n]*IOSurface_map\([^\n]+", implementation).group(0).strip(),
            "m2_local_flag_used_outside_assignment": len(re.findall(r"\bisM2\b", device)) > 2,
            "contains_forced_indirect_test_flag": "TIX_FORCE_INDIRECT_TEST" in ui,
        },
        "new_backends_integrated": False,
        "target_device_tests_completed": False,
    }


if __name__ == "__main__":
    print(json.dumps(collect(), ensure_ascii=False, indent=2))
