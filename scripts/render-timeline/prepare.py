import pathlib
import shutil
import sys
import re

root = pathlib.Path(sys.argv[1])
pkg = root / 'build/render-timeline-work/pkg'
target = pkg / 'Sources/RenderTimeline'
target.mkdir(parents=True, exist_ok=True)
expected = set()
app_root = root
for source in list((app_root / 'App').rglob('*.swift')) + list((root / 'scripts/render-timeline').glob('*.swift')):
    relative = source.relative_to(app_root) if source.is_relative_to(app_root / 'App') else source.relative_to(root)
    if str(relative) in ['App/KikimimiApp.swift', 'App/HeadlessRunner.swift', 'App/LiveCalendar.swift'] or str(relative).startswith('App/Update/'):
        continue
    dest = target / relative
    expected.add(dest)
    dest.parent.mkdir(parents=True, exist_ok=True)
    if source.name in ['AppEnvironment.swift', 'MenuView.swift']:
        content = source.read_text()
        old, new = ('private init(settings:', 'init(settings:') if source.name == 'AppEnvironment.swift' else ('@State private var selection: Selection?', '@State private var selection: Selection? = MenuFixture.row.map(Selection.row) ?? (MenuFixture.manual ? .manual : nil)')
        assert content.count(old) == 1, source.name + ': expected declaration missing'
        content = content.replace(old, new)
        if source.name == 'MenuView.swift':
            old_screen = '(window.screen ?? NSScreen.main)?.visibleFrame.height ?? 720'
            assert content.count(old_screen) == 1, 'MenuView screen-height expression changed'
            content = content.replace(old_screen, '900')
        if dest.is_symlink():
            dest.unlink()
        if not dest.exists() or dest.read_text() != content:
            dest.write_text(content)
    elif not dest.is_symlink() or dest.resolve() != source:
        dest.unlink(missing_ok=True)
        dest.symlink_to(source)
expected.add(target / 'CalendarModel.swift')
expected.add(target / 'RenderDefaults.swift')
for dest in target.rglob('*.swift'):
    if dest not in expected:
        dest.unlink()
products = ', '.join('.product(name: "' + name + '", package: "RecorderKit")' for name in ['RecorderCore', 'RecorderAudio', 'RecorderWhisper', 'RecorderCohere', 'RecorderSummary'])
manifest = '// swift-tools-version: 6.0\nimport PackageDescription\nlet package = Package(name: "RenderTimeline", platforms: [.macOS(.v15)], dependencies: [.package(name: "RecorderKit", path: "' + str(root / 'core') + '")], targets: [.executableTarget(name: "RenderTimeline", dependencies: [' + products + '])], swiftLanguageModes: [.v6])\n'
path = pkg / 'Package.swift'
if not path.exists() or path.read_text() != manifest:
    path.write_text(manifest)
if (root / 'core/Package.resolved').exists():
    shutil.copyfile(root / 'core/Package.resolved', pkg / 'Package.resolved')
calendar = (app_root / 'App/LiveCalendar.swift').read_text()
calendar = 'import Foundation\nimport Observation\nimport RecorderCore\n' + calendar[calendar.index('@MainActor @Observable'):]
path = target / 'CalendarModel.swift'
if not path.exists() or path.read_text() != calendar:
    path.write_text(calendar)
app = (root / 'App/KikimimiApp.swift').read_text()
main = app[app.index('Window("Kikimimi", id: "main")'):]
match = re.search(r'\.defaultSize\(width: ([0-9.]+), height: ([^)\n]+)\)', main)
assert match, 'Main Window defaultSize expression is unsupported'
defaults = 'import Foundation\n@MainActor let renderDefaultSize = CGSize(width: ' + match[1] + ', height: ' + match[2] + ')\n'
path = target / 'RenderDefaults.swift'
if not path.exists() or path.read_text() != defaults:
    path.write_text(defaults)
