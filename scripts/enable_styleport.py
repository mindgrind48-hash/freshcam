from pathlib import Path

p = Path("project.yml")
text = p.read_text(encoding="utf-8").replace("\r\n", "\n")

if "Vendor/StylePortCore" not in text:
    vendor_root = Path("Vendor/StylePortCore")
    profiles_dirs = sorted([d for d in vendor_root.rglob("Profiles") if d.is_dir()])
    excludes = [
        '          - "**/*.md"',
        '          - "**/Package.swift"',
        '          - "**/Tests/**"',
    ]
    for pd in profiles_dirs:
        rel_inside = pd.relative_to(vendor_root).as_posix()
        excludes.append(f'          - "{rel_inside}/**"')

    extra = [
        "      - path: FreshCam",
        "        excludes:",
        '          - "**/*.md"',
        "      - path: Vendor/StylePortCore",
        "        excludes:",
    ] + excludes

    for pd in profiles_dirs:
        extra.extend([
            f"      - path: {pd.as_posix()}",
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
