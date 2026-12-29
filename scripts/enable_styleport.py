from pathlib import Path

p = Path("project.yml")
text = p.read_text(encoding="utf-8").replace("\r\n", "\n")

vendor_root = Path("Vendor/StylePortCore")
sources_dir = vendor_root / "Sources"
profiles_dir = vendor_root / "Resources" / "Profiles"
if not profiles_dir.is_dir():
    found = sorted([d for d in vendor_root.rglob("Profiles") if d.is_dir()])
    profiles_dir = found[0] if found else profiles_dir

if "Vendor/StylePortCore" not in text:
    extra = [
        "      - path: FreshCam",
        "        excludes:",
        '          - "**/*.md"',
    ]
    if sources_dir.is_dir():
        extra.extend([
            "      - path: Vendor/StylePortCore/Sources",
            "        excludes:",
            '          - "**/*.md"',
        ])
    else:
        extra.extend([
            "      - path: Vendor/StylePortCore",
            "        excludes:",
            '          - "**/*.md"',
            '          - "**/Package.swift"',
            '          - "**/Tests/**"',
            '          - "**/Profiles/**"',
        ])
    if profiles_dir.is_dir():
        extra.extend([
            f"      - path: {profiles_dir.as_posix()}",
            "        buildPhase: resources",
            "        type: folder",
        ])
    if (vendor_root / "LICENSE").is_file():
        extra.extend(["      - path: Vendor/StylePortCore/LICENSE", "        buildPhase: resources"])
    if Path("NOTICE.md").is_file():
        extra.extend(["      - path: NOTICE.md", "        buildPhase: resources"])
    old_block = '      - path: FreshCam\n        excludes:\n          - "**/*.md"'
    if old_block in text:
        text = text.replace(old_block, "\n".join(extra), 1)

if "HAS_STYLE_PORT_CORE" not in text:
    text = text.replace(
        "        SWIFT_STRICT_CONCURRENCY: complete",
        '        SWIFT_STRICT_CONCURRENCY: complete\n        OTHER_SWIFT_FLAGS: "$(inherited) -DHAS_STYLE_PORT_CORE"',
        1,
    )

p.write_text(text, encoding="utf-8", newline="\n")
print("Enabled Vendor/StylePortCore + HAS_STYLE_PORT_CORE in project.yml")
