from pathlib import Path

p = Path("project.yml")
text = p.read_text(encoding="utf-8")

if "Vendor/StylePortCore" not in text:
    extra = [
        "      - path: FreshCam",
        "        excludes:",
        '          - "**/*.md"',
        "      - path: Vendor/StylePortCore",
        "        excludes:",
        '          - "**/*.md"',
        '          - "**/Package.swift"',
        '          - "**/Tests/**"',
    ]
    if Path("Vendor/StylePortCore/Profiles").is_dir():
        extra.extend(["      - path: Vendor/StylePortCore/Profiles", "        type: folder"])
    if Path("Vendor/StylePortCore/LICENSE").is_file():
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