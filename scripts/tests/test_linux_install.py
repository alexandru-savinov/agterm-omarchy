#!/usr/bin/env python3
"""Exercise the installer with a staged payload, without Swift or a graphical session."""
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import socket
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class PersonalInstallTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.work = Path(self.temp.name).resolve()
        self.repo = self.work / 'checkout'
        for name in ('scripts/install-linux.sh', 'scripts/run-linux.sh', 'linux/swift-env.sh'):
            target = self.repo / name
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / name, target)
        (self.repo / 'agterm-linux').mkdir()
        self.prefix = self.work / 'prefix with spaces'
        self.env = dict(os.environ, HOME=str(self.work / 'home'), XDG_DATA_HOME=str(self.work / 'data'))
        self.env.pop('PREFIX', None)
        self.env.pop('SWIFT', None)
        self.env.pop('XDG_CONFIG_HOME', None)
        self.stage = self.repo / 'scripts/stage-linux.sh'
        self.stage.write_text('''#!/usr/bin/env bash
set -eu
[[ "${FAIL_STAGE:-0}" != 1 ]] || exit 42
mkdir -p "$1/bin" "$1/lib" "$1/share/agterm/agent-skill" "$1/share/agterm/agent-status" \
  "$1/share/ghostty/shell-integration" "$1/share/terminfo/x" "$1/share/applications" \
  "$1/share/pixmaps" "$1/share/icons/hicolor/scalable/actions"
for name in agterm-linux agterm-linux.bin agtermctl agtermctl.bin zmx; do
  printf '#!/bin/sh\\nprintf fixture\\n' > "$1/bin/$name"
  chmod 755 "$1/bin/$name"
done
printf library > "$1/lib/libswiftCore.so"
printf theme > "$1/share/ghostty/theme"
printf entry > "$1/share/terminfo/x/xterm-ghostty"
printf icon > "$1/share/pixmaps/io.github.melonamin.agterm.png"
printf icon > "$1/share/icons/hicolor/scalable/actions/agterm-quick-symbolic.svg"
[[ "${OLD_ICON:-0}" != 1 ]] || printf icon > "$1/share/icons/hicolor/scalable/actions/agterm-old-symbolic.svg"
printf hook > "$1/share/agterm/agent-status/hook.sh"
cat > "$1/share/applications/io.github.melonamin.agterm.desktop" <<'DESKTOP'
[Desktop Entry]
Exec=agterm-linux
[Desktop Action QuickTerminal]
Exec=agterm-linux --desktop-action=quick-terminal
DESKTOP
''')
        self.stage.chmod(0o755)

        # The staged executables are fixtures, so never pass them to the host's real ldd.
        tools = self.work / 'ldd-tools'
        tools.mkdir()
        self.ldd_log = self.work / 'ldd.log'
        self.env['PATH'] = f'{tools}:{self.env["PATH"]}'
        self.stub_ldd()

    def stub_ldd(self, probe=''):
        ldd = self.work / 'ldd-tools/ldd'
        replacement = ldd.with_suffix('.new')
        replacement.write_text(
            '#!/bin/sh\n'
            'printf "%s|%s|%s|%s|%s|%s\\n" "$1" "$LC_ALL" "$LD_LIBRARY_PATH" '
            '"${LD_PRELOAD-unset}" "${LD_AUDIT-unset}" "${GLIBC_TUNABLES-unset}" '
            f'>> {shlex.quote(str(self.ldd_log))}\n'
            + probe
            + r"""printf '\tlibswiftCore.so => %s/libswiftCore.so (0x1000)\n' "${LD_LIBRARY_PATH%%:*}"
""")
        replacement.chmod(0o755)
        replacement.replace(ldd)

    def install(self, *args, success=True):
        result = subprocess.run(['bash', str(self.repo / 'scripts/install-linux.sh'),
                                 '--prefix', str(self.prefix), *args],
                                env=self.env, text=True, capture_output=True)
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        return result

    def test_removal_prints_recovery_for_configured_claude_hooks(self):
        self.install('--no-build')
        launcher = self.prefix / 'lib/agterm/bin/agterm-agent-status'
        launcher.write_text('#!/bin/sh\nexit 0\n')
        launcher.chmod(0o755)
        result = self.install('--uninstall')
        self.assertIn('reinstall agterm or delete the entries by hand', result.stdout)

    def test_complete_payload_survives_checkout_removal(self):
        self.install('--no-build')
        shutil.rmtree(self.repo)
        payload = self.prefix / 'lib/agterm'
        for name in ('bin/zmx', 'lib/libswiftCore.so', 'share/agterm/agent-status/hook.sh',
                     'share/terminfo/x/xterm-ghostty', 'share/ghostty/theme'):
            self.assertTrue((payload / name).is_file(), name)
        self.assertEqual((self.prefix / 'bin/agtermctl').resolve(), payload / 'bin/agtermctl')
        self.assertTrue((self.prefix / 'share/pixmaps/io.github.melonamin.agterm.png').exists())
        desktop = (self.prefix / 'share/applications/io.github.melonamin.agterm.desktop').read_text()
        self.assertIn(f'Exec="{self.prefix}/bin/agterm-linux"\n', desktop)
        self.assertIn(f'Exec="{self.prefix}/bin/agterm-linux" --desktop-action=quick-terminal', desktop)

    def test_staging_failure_preserves_existing_install(self):
        self.install('--no-build', '--software-rendering')
        marker = self.prefix / 'lib/agterm/keep'
        marker.write_text('old installation')
        self.env['FAIL_STAGE'] = '1'
        self.install('--no-build', '--default-rendering', success=False)
        self.assertEqual(marker.read_text(), 'old installation')
        self.assertEqual((self.prefix / 'lib/agterm/share/agterm/RENDERER').read_text(), 'software\n')
        self.assertTrue((self.prefix / 'bin/agtermctl').exists())
        self.assertEqual(list((self.prefix / 'lib').glob('.agterm-install.*')), [])

    def test_reinstall_replaces_payload_without_touching_unrelated_files(self):
        self.install('--no-build')
        (self.prefix / 'lib/agterm/old').touch()
        unrelated = self.prefix / 'share/pixmaps/unrelated.png'
        unrelated.write_text('preserve')
        self.install('--no-build')
        self.assertFalse((self.prefix / 'lib/agterm/old').exists())
        self.assertEqual(unrelated.read_text(), 'preserve')

    def test_explicit_swift_and_compat_environment(self):
        swift = self.work / 'chosen-swift'
        swift.write_text('#!/usr/bin/env bash\nprintf "%s\\n" "$@" > "$HOME/swift-args"\nprintf "%s" "$LD_LIBRARY_PATH" > "$HOME/swift-libs"\n')
        swift.chmod(0o755)
        Path(self.env['HOME']).mkdir()
        compat = Path(self.env['XDG_DATA_HOME']) / 'agterm/swift-compat'
        compat.mkdir(parents=True)
        self.env.update(SWIFT=str(swift), LD_LIBRARY_PATH='/existing/library')
        self.install()
        self.assertEqual((Path(self.env['HOME']) / 'swift-args').read_text(), 'build\n-c\nrelease\n')
        self.assertEqual((Path(self.env['HOME']) / 'swift-libs').read_text(), f'{compat}:/existing/library')
        self.assertEqual(list(compat.iterdir()), [])

    def test_run_selects_requested_build_configuration(self):
        output = self.work / 'release product'
        output.mkdir()
        executable = output / 'AgtermLinux'
        executable.write_text('#!/usr/bin/env bash\nprintf "%s\\n" "$AGTERM_GHOSTTY_RESOURCES" "$AGTERM_ZMX_PATH" > "$HOME/launched"\n')
        executable.chmod(0o755)
        swift = self.work / 'chosen-swift'
        swift.write_text('#!/usr/bin/env bash\n[[ "$*" == "build -c release"* ]] || exit 11\nif [[ "$*" == *--show-bin-path ]]; then printf "%s\\n" "$FAKE_BIN"; fi\n')
        swift.chmod(0o755)
        Path(self.env['HOME']).mkdir()
        self.env.update(SWIFT=str(swift), FAKE_BIN=str(output))
        result = subprocess.run(['bash', str(self.repo / 'scripts/run-linux.sh'), '-c', 'release'],
                                env=self.env, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((Path(self.env['HOME']) / 'launched').read_text().splitlines(), [
            str(self.repo / 'agterm-linux/vendor/ghostty/share/ghostty'),
            str(self.repo / 'agterm-linux/vendor/zmx/zmx')])

    def test_invalid_option_does_not_create_install(self):
        self.install('--bogus', success=False)
        self.assertFalse(self.prefix.exists())

    def test_renderer_default_selection_preservation_and_reset(self):
        marker = self.prefix / 'lib/agterm/share/agterm/RENDERER'
        self.install('--no-build')
        self.assertEqual(marker.read_text(), 'default\n')
        # An installation predating the marker keeps normal renderer behavior on upgrade.
        marker.unlink()
        self.install('--no-build')
        self.assertEqual(marker.read_text(), 'default\n')
        self.install('--no-build', '--software-rendering')
        self.assertEqual(marker.read_text(), 'software\n')
        self.install('--no-build')
        self.assertEqual(marker.read_text(), 'software\n')
        self.install('--no-build', '--default-rendering')
        self.assertEqual(marker.read_text(), 'default\n')
        self.install('--no-build')
        self.assertEqual(marker.read_text(), 'default\n')

    def test_invalid_renderer_marker_is_not_executed_or_silently_replaced(self):
        self.install('--no-build')
        marker = self.prefix / 'lib/agterm/share/agterm/RENDERER'
        injected = self.work / 'must-not-exist'
        content = f'software\ntouch "{injected}"\n'
        marker.write_text(content)
        result = self.install('--no-build', success=False)
        self.assertIn('invalid installed renderer mode', result.stderr)
        self.assertEqual(marker.read_text(), content)
        self.assertFalse(injected.exists())
        self.install('--no-build', '--default-rendering')
        self.assertEqual(marker.read_text(), 'default\n')

    def test_conflicting_renderer_options_do_not_create_install(self):
        self.install('--no-build', '--software-rendering', '--default-rendering', success=False)
        self.assertFalse(self.prefix.exists())

    def files(self):
        return sorted(str(path.relative_to(self.prefix)) for path in self.prefix.rglob('*'))

    def test_uninstall_leaves_the_prefix_empty(self):
        self.install('--no-build')
        for cache in ('share/icons/hicolor/icon-theme.cache', 'share/applications/mimeinfo.cache',
                      'share/applications/intent.cache'):
            (self.prefix / cache).write_text('cache')
        self.assertIn('share/agterm/INSTALLED_FILES', [str(path.relative_to(self.prefix / 'lib/agterm'))
                                                      for path in (self.prefix / 'lib/agterm').rglob('*')])
        result = self.install('--uninstall')
        self.assertEqual(self.files(), [])
        self.assertTrue(self.prefix.is_dir())
        self.assertIn('renderer choice is not kept', result.stdout)

    def test_uninstall_keeps_unrelated_files_state_and_config(self):
        self.install('--no-build')
        unrelated = ['share/pixmaps/unrelated.png', 'share/icons/hicolor/scalable/actions/other-symbolic.svg',
                     'share/icons/hicolor/icon-theme.cache', 'bin/other-tool']
        for name in unrelated:
            (self.prefix / name).write_text('preserve')
        state = Path(self.env['XDG_DATA_HOME']) / 'agterm'
        config = Path(self.env['HOME']) / '.config/agterm'
        for directory in (state, config):
            directory.mkdir(parents=True)
            (directory / 'keep').write_text('user')
        self.install('--uninstall')
        self.assertEqual(self.files(), sorted(['bin', 'share', 'share/icons', 'share/icons/hicolor',
                                               'share/icons/hicolor/scalable',
                                               'share/icons/hicolor/scalable/actions', 'share/pixmaps',
                                               *unrelated]))
        self.assertTrue((state / 'keep').exists())
        self.install('--no-build')
        result = self.install('--uninstall', '--purge-state')
        self.assertFalse(state.exists())
        self.assertTrue((config / 'keep').exists())
        self.assertIn(f'Kept configuration in {config}', result.stdout)

    def test_uninstall_of_an_install_without_manifest_uses_its_payload(self):
        self.install('--no-build')
        (self.prefix / 'lib/agterm/share/agterm/INSTALLED_FILES').unlink()
        self.install('--uninstall')
        self.assertEqual(self.files(), [])

    def test_uninstall_refuses_a_manifest_entry_outside_installer_paths(self):
        self.install('--no-build')
        outside = self.work / 'outside'
        outside.write_text('preserve')
        manifest = self.prefix / 'lib/agterm/share/agterm/INSTALLED_FILES'
        for entry in ('bin/../../outside', '/etc/passwd', 'lib/agterm/bin/zmx'):
            with self.subTest(entry=entry):
                manifest.write_text(f'bin/agtermctl\n{entry}\n')
                result = self.install('--uninstall', success=False)
                self.assertIn('refusing manifest entry', result.stderr)
                self.assertTrue((self.prefix / 'bin/agtermctl').is_symlink())
                self.assertTrue((self.prefix / 'lib/agterm/bin/zmx').exists())
        self.assertEqual(outside.read_text(), 'preserve')

    def assert_still_installed(self):
        for name in ('bin/agterm-linux', 'bin/agtermctl'):
            self.assertTrue((self.prefix / name).is_symlink(), name)
        self.assertTrue((self.prefix / 'share/applications/io.github.melonamin.agterm.desktop').is_file())
        self.assertTrue((self.prefix / 'lib/agterm/bin/zmx').is_file())

    def test_uninstall_refuses_an_empty_or_truncated_manifest_and_removes_nothing(self):
        self.install('--no-build')
        manifest = self.prefix / 'lib/agterm/share/agterm/INSTALLED_FILES'
        complete = manifest.read_text()
        for kind, text, reason in (('empty', '', 'is incomplete (it is empty)'),
                                   ('cut mid-line', complete[:len('bin/agterm-li')], 'is incomplete (it ends mid-line)'),
                                   ('cut at a line', 'bin/agterm-linux\n', 'is incomplete (it does not list'),
                                   ('no trailing newline', complete.rstrip('\n'), 'is incomplete (it ends mid-line)'),
                                   ('blank line', '\n' + complete, 'is malformed (it has blank')):
            with self.subTest(kind=kind):
                manifest.write_text(text)
                result = self.install('--uninstall', success=False)
                self.assertIn(reason, result.stderr)
                self.assertIn('nothing was removed', result.stderr)
                self.assert_still_installed()
        manifest.write_text(complete)
        self.install('--uninstall')
        self.assertEqual(self.files(), [])

    def test_reinstall_over_a_malformed_manifest_uses_the_payload(self):
        self.install('--no-build')
        (self.prefix / 'lib/agterm/share/agterm/INSTALLED_FILES').write_text('')
        result = self.install('--no-build')
        self.assertIn('ignoring incomplete', result.stderr)
        self.install('--uninstall')
        self.assertEqual(self.files(), [])

    def test_uninstall_refuses_bin_entries_the_installer_never_writes(self):
        self.install('--no-build')
        tool = self.prefix / 'bin/other-tool'
        tool.write_text('preserve')
        manifest = self.prefix / 'lib/agterm/share/agterm/INSTALLED_FILES'
        manifest.write_text(manifest.read_text() + 'bin/other-tool\n')
        result = self.install('--uninstall', success=False)
        self.assertIn("refusing manifest entry outside the installer's paths: 'bin/other-tool'", result.stderr)
        self.assertEqual(tool.read_text(), 'preserve')
        self.assert_still_installed()

    def test_uninstall_keeps_directories_that_existed_before_install(self):
        self.use_cache_tools()
        for name in ('bin', 'share/applications', 'share/icons/hicolor', 'lib'):
            (self.prefix / name).mkdir(parents=True)
        self.install('--no-build')
        self.assertTrue((self.prefix / 'share/applications/mimeinfo.cache').is_file(), 'install refreshes')
        self.install('--uninstall')
        self.assertEqual(self.files(), ['bin', 'lib', 'share', 'share/applications', 'share/icons',
                                        'share/icons/hicolor'])

    def test_uninstall_removes_every_desktop_database_cache(self):
        self.use_cache_tools()
        self.install('--no-build')
        self.assertTrue((self.prefix / 'share/applications/intent.cache').is_file(), 'install refreshes')
        self.install('--uninstall')
        self.assertEqual(self.files(), [])

    def test_uninstall_refreshes_caches_that_still_index_other_entries(self):
        self.use_cache_tools()
        self.install('--no-build')
        other = self.prefix / 'share/applications/other.desktop'
        other.write_text('[Desktop Entry]\n')
        icon = self.prefix / 'share/icons/hicolor/scalable/actions/other-symbolic.svg'
        icon.write_text('icon')
        for cache in ('share/applications/mimeinfo.cache', 'share/applications/intent.cache',
                      'share/icons/hicolor/icon-theme.cache'):
            (self.prefix / cache).write_text('stale')
        self.install('--uninstall')
        self.assertEqual((self.prefix / 'share/applications/mimeinfo.cache').read_text(), 'regenerated\n')
        self.assertEqual((self.prefix / 'share/applications/intent.cache').read_text(), 'regenerated\n')
        self.assertEqual((self.prefix / 'share/icons/hicolor/icon-theme.cache').read_text(), 'regenerated\n')
        self.assertTrue(other.is_file() and icon.is_file())

    def use_cache_tools(self):
        # Stand-ins for desktop-file-utils and GTK, so these tests behave the same with or without them.
        tools = self.work / 'cache-tools'
        tools.mkdir()
        # update-desktop-database 0.29 writes intent.cache beside mimeinfo.cache.
        for name, caches in (('update-desktop-database', ('mimeinfo.cache', 'intent.cache')),
                             ('gtk-update-icon-cache', ('icon-theme.cache',))):
            tool = tools / name
            tool.write_text(f'#!{sys.executable}\nimport pathlib, sys\n'
                            f'for cache in {caches!r}:\n'
                            f'    pathlib.Path(sys.argv[-1], cache).write_text("regenerated\\n")\n')
            tool.chmod(0o755)
        self.env['PATH'] = f'{tools}:{self.env["PATH"]}'

    def test_reinstall_keeps_the_record_of_directories_the_first_install_created(self):
        self.install('--no-build')
        self.install('--no-build')
        record = (self.prefix / 'lib/agterm/share/agterm/INSTALLED_DIRS').read_text().splitlines()
        self.assertIn('bin', record)
        self.assertIn('lib', record)
        self.install('--uninstall')
        self.assertEqual(self.files(), [])

    def test_uninstall_of_an_install_without_directory_record_prunes_nothing(self):
        self.install('--no-build')
        (self.prefix / 'lib/agterm/share/agterm/INSTALLED_DIRS').unlink()
        self.install('--uninstall')
        self.assertFalse((self.prefix / 'bin/agtermctl').exists())
        self.assertFalse((self.prefix / 'lib/agterm').exists())
        self.assertTrue((self.prefix / 'bin').is_dir(), 'directories of unknown origin are kept')

    def test_relative_prefix_resolves_with_cdpath_set(self):
        self.install('--no-build')
        elsewhere = self.work / 'elsewhere'
        (elsewhere / self.prefix.name).mkdir(parents=True)
        self.env['CDPATH'] = f'{elsewhere}:.'
        result = subprocess.run(['bash', str(self.repo / 'scripts/install-linux.sh'), '--prefix', self.prefix.name,
                                 '--uninstall'], cwd=self.work, env=self.env, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.files(), [])
        self.assertTrue((elsewhere / self.prefix.name).is_dir())

    def test_embedded_python_ignores_modules_in_the_working_directory(self):
        planted = self.work / 'planted'
        planted.mkdir()
        marker = self.work / 'planted-module-ran'
        (planted / 'json.py').write_text(f'open({str(marker)!r}, "w").close()\nfrom _json import *\n')
        self.env['PYTHONPATH'] = str(planted)
        result = subprocess.run(['bash', str(self.repo / 'scripts/install-linux.sh'), '--prefix', str(self.prefix),
                                 '--no-build'], cwd=planted, env=self.env, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.install('--uninstall')
        self.assertFalse(marker.exists(), 'installer code must not import from cwd or PYTHONPATH')

    def test_uninstall_reports_the_configuration_path_the_app_uses(self):
        self.install('--no-build')
        self.env['XDG_CONFIG_HOME'] = str(self.work / 'xdg-config')
        result = self.install('--uninstall')
        self.assertIn(f'Kept configuration in {self.env["HOME"]}/.config/agterm.', result.stdout)
        self.assertNotIn('xdg-config', result.stdout)

    def test_uninstall_without_python_names_uninstall_and_removes_nothing(self):
        self.install('--no-build')
        tools = self.work / 'no-python'
        tools.mkdir()
        (tools / 'dirname').symlink_to(shutil.which('dirname'))
        self.env['PATH'] = str(tools)
        result = subprocess.run([shutil.which('bash'), str(self.repo / 'scripts/install-linux.sh'),
                                 '--prefix', str(self.prefix), '--uninstall'],
                                env=self.env, text=True, capture_output=True)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('python3 is required to uninstall', result.stderr)
        self.assertNotIn('desktop entries', result.stderr)
        self.assert_still_installed()

    def test_uninstall_option_errors_change_nothing(self):
        for args in (('--uninstall',), ('--purge-state',), ('--uninstall', '--no-build'),
                     ('--uninstall', '--software-rendering'), ('--uninstall', '--payload', str(self.work))):
            with self.subTest(args=args):
                self.install(*args, success=False)
                self.assertFalse(self.prefix.exists())

    def test_reinstall_removes_icons_the_new_payload_dropped(self):
        old = self.prefix / 'share/icons/hicolor/scalable/actions/agterm-old-symbolic.svg'
        self.env['OLD_ICON'] = '1'
        self.install('--no-build')
        self.assertTrue(old.exists())
        del self.env['OLD_ICON']
        self.install('--no-build')
        self.assertFalse(old.exists())
        self.assertTrue((old.parent / 'agterm-quick-symbolic.svg').exists())

    def test_payload_installs_an_extracted_archive_without_building_or_staging(self):
        archive = self.work / 'extracted/agterm-stage'
        subprocess.run(['bash', str(self.stage), str(archive)], check=True)
        (archive / 'bin/agterm-linux').chmod(0o755)
        self.env.update(FAIL_STAGE='1', SWIFT=str(self.work / 'missing-swift'), LD_LIBRARY_PATH='/existing/library',
                        LD_PRELOAD='', LD_AUDIT='', GLIBC_TUNABLES='')
        (Path(self.env['XDG_DATA_HOME']) / 'agterm/swift-compat').mkdir(parents=True)
        result = self.install('--payload', str(archive), '--software-rendering')
        self.assertIn('Installed agterm-linux and agtermctl', result.stdout)
        checks = [line.split('|') for line in self.ldd_log.read_text().splitlines()]
        self.assertEqual([Path(binary).name for binary, *_ in checks], ['agterm-linux.bin', 'agtermctl.bin'])
        for binary, locale, library_path, preload, audit, tunables in checks:
            staged = Path(binary).parents[1]
            self.assertEqual(staged.name, 'payload')
            self.assertEqual(staged.parent.parent, self.prefix / 'lib')
            self.assertEqual(locale, 'C')
            self.assertEqual(library_path, str(staged / 'lib'))
            self.assertEqual((preload, audit, tunables), ('unset', 'unset', 'unset'))
        payload = self.prefix / 'lib/agterm'
        self.assertEqual((payload / 'bin/zmx').read_bytes(), (archive / 'bin/zmx').read_bytes())
        self.assertEqual((payload / 'share/agterm/RENDERER').read_text(), 'software\n')
        self.assertFalse((archive / 'share/agterm/RENDERER').exists())
        self.assertIn(f'Exec="{self.prefix}/bin/agterm-linux"\n',
                      (self.prefix / 'share/applications/io.github.melonamin.agterm.desktop').read_text())
        self.install('--uninstall')
        self.assertEqual(self.files(), [])

    def test_payload_with_missing_libraries_leaves_no_install(self):
        archive = self.work / 'archive'
        subprocess.run(['bash', str(self.stage), str(archive)], check=True)
        self.stub_ldd(r"""
if [ "${1##*/}" = agterm-linux.bin ]; then
    printf '\t%s => not found\n' \
        libwebkitgtk-6.0.so.4 libjavascriptcoregtk-6.0.so.1 libgtk-4.so.1 libunknown.so.2
    exit 0
fi
""")
        result = self.install('--payload', str(archive), success=False)
        for library in ('libwebkitgtk-6.0.so.4', 'libjavascriptcoregtk-6.0.so.1'):
            self.assertRegex(result.stderr, rf'{re.escape(library)}[^\n]+webkitgtk-6\.0')
        self.assertRegex(result.stderr, r'libgtk-4\.so\.1[^\n]+gtk4')
        self.assertIn('libunknown.so.2\n', result.stderr)
        self.assertNotIn('Installed agterm-linux', result.stdout)
        self.assertFalse((self.prefix / 'lib/agterm').exists())
        self.assertFalse((self.prefix / 'bin').exists())
        self.assertFalse((self.prefix / 'share/applications').exists())
        self.assertEqual(list((self.prefix / 'lib').glob('.agterm-install.*')), [])

    def test_payload_rejects_webkit_available_only_on_callers_library_path(self):
        archive = self.work / 'archive'
        subprocess.run(['bash', str(self.stage), str(archive)], check=True)
        caller_lib = self.work / 'caller lib'
        caller_lib.mkdir()
        library = 'libwebkitgtk-6.0.so.4'
        (caller_lib / library).touch()
        self.env['LD_LIBRARY_PATH'] = str(caller_lib)

        self.stub_ldd(f"""
if [ "${{1##*/}}" = agterm-linux.bin ]; then
    IFS=:
    set -f
    for dir in $LD_LIBRARY_PATH; do
        if [ -f "$dir/{library}" ]; then
            printf '%s => %s/%s (0x1000)\\n' '{library}' "$dir" '{library}'
            exit 0
        fi
    done
    printf '%s => not found\\n' '{library}'
fi
""")

        result = self.install('--payload', str(archive), success=False)
        self.assertIn(f'{library} (Arch/Omarchy package: webkitgtk-6.0)', result.stderr)
        self.assertFalse((self.prefix / 'lib/agterm').exists())
        self.assertFalse((self.prefix / 'bin').exists())
        self.assertFalse((self.prefix / 'share/applications').exists())

    def test_payload_loader_failure_preserves_existing_install(self):
        self.install('--no-build', '--software-rendering')
        marker = self.prefix / 'lib/agterm/keep'
        marker.write_text('old installation')
        desktop = self.prefix / 'share/applications/io.github.melonamin.agterm.desktop'
        before = desktop.stat()
        archive = self.work / 'archive'
        subprocess.run(['bash', str(self.stage), str(archive)], check=True)
        self.stub_ldd(r"""
if [ "${1##*/}" = agtermctl.bin ]; then
    printf '%s\n' 'not a dynamic executable'
    exit 1
fi
""")
        result = self.install('--payload', str(archive), '--default-rendering', success=False)
        self.assertIn('agtermctl.bin', result.stderr)
        self.assertIn('not a dynamic executable', result.stderr)
        self.assertEqual(marker.read_text(), 'old installation')
        self.assertEqual((self.prefix / 'lib/agterm/share/agterm/RENDERER').read_text(), 'software\n')
        self.assertEqual(desktop.stat().st_ino, before.st_ino)
        self.assert_still_installed()
        self.assertEqual(list((self.prefix / 'lib').glob('.agterm-install.*')), [])

    def test_payload_rejects_fatal_loader_diagnostics_at_exit_zero(self):
        archive = self.work / 'archive'
        subprocess.run(['bash', str(self.stage), str(archive)], check=True)
        diagnostics = (
            ('version', 1, "/usr/lib/libc.so.6: version `GLIBC_2.99' not found (required by the executable)", ''),
            ('loading', 2, 'error while loading shared libraries: libfixture.so: invalid ELF header', ''),
            ('other', 1, 'ld.so: failed to map segment from shared object', ''),
            ('mixed', 2, 'symbol lookup error: undefined symbol: fixture_symbol',
             '\tlibwebkitgtk-6.0.so.4 => not found'),
        )
        for case, stream, diagnostic, missing in diagnostics:
            with self.subTest(case=case):
                self.stub_ldd()
                self.install('--no-build', '--software-rendering')
                payload = self.prefix / 'lib/agterm'
                marker = payload / 'keep'
                marker.write_text('old installation')
                desktop = self.prefix / 'share/applications/io.github.melonamin.agterm.desktop'
                before = desktop.stat()
                self.stub_ldd(f"""
if [ "${{1##*/}}" = agtermctl.bin ]; then
    printf '%s\\n' {shlex.quote(missing)}
    printf '%s: %s\\n' "$1" {shlex.quote(diagnostic)} >&{stream}
    printf '\\tlibc.so.6 => /usr/lib/libc.so.6 (0x2000)\\n'
    exit 0
fi
""")
                result = self.install('--payload', str(archive), '--default-rendering', success=False)
                self.assertIn('agtermctl.bin', result.stderr)
                self.assertIn(diagnostic, result.stderr)
                if missing:
                    self.assertIn('libwebkitgtk-6.0.so.4 (Arch/Omarchy package: webkitgtk-6.0)', result.stderr)
                self.assertNotIn('Installed agterm-linux', result.stdout)
                self.assertEqual(marker.read_text(), 'old installation')
                self.assertEqual((payload / 'share/agterm/RENDERER').read_text(), 'software\n')
                self.assertEqual(desktop.stat().st_ino, before.st_ino)
                self.assert_still_installed()
                self.assertEqual(list((self.prefix / 'lib').glob('.agterm-install.*')), [])

    def test_payload_accepts_resolved_libraries_with_nonfatal_loader_warnings(self):
        archive = self.work / 'archive'
        subprocess.run(['bash', str(self.stage), str(archive)], check=True)
        self.stub_ldd(r"""
printf '\tlinux-vdso.so.1 (0x2000)\n\t/lib64/ld-linux-x86-64.so.2 (0x3000)\n'
printf '%s\n' "ERROR: ld.so: object '/usr/lib/optional.so' from /etc/ld.so.preload cannot be preloaded (cannot open shared object file): ignored."
printf '%s\n' "$1: /usr/lib/libfixture.so: no version information available (required by $1)" >&2
""")
        self.install('--payload', str(archive))
        self.assert_still_installed()

    def test_payload_without_ldd_warns_and_installs(self):
        archive = self.work / 'archive'
        subprocess.run(['bash', str(self.stage), str(archive)], check=True)
        tools = self.work / 'no-ldd'
        tools.mkdir()
        for name in ('bash', 'dirname', 'python3', 'mkdir', 'mktemp', 'cp', 'rm', 'mv'):
            (tools / name).symlink_to(shutil.which(name))
        self.env['PATH'] = str(tools)
        result = self.install('--payload', str(archive))
        self.assertIn('warning: ldd', result.stderr)
        self.assert_still_installed()

    def test_payload_must_be_an_agterm_payload(self):
        for args in (('--payload', str(self.work)), ('--payload',), ('--payload', str(self.work), '--no-build')):
            with self.subTest(args=args):
                self.install(*args, success=False)
                self.assertFalse(self.prefix.exists())

    def test_desktop_entry_gets_try_exec_in_the_main_group_only(self):
        self.install('--no-build')
        lines = (self.prefix / 'share/applications/io.github.melonamin.agterm.desktop').read_text().splitlines()
        self.assertEqual([line for line in lines if line.startswith('TryExec=')],
                         [f'TryExec={self.prefix}/bin/agterm-linux'])
        self.assertLess(lines.index(f'TryExec={self.prefix}/bin/agterm-linux'), lines.index('[Desktop Action QuickTerminal]'))

    def test_warns_when_the_prefix_is_off_the_xdg_data_path(self):
        warning = 'is not on XDG_DATA_HOME or XDG_DATA_DIRS'
        self.assertIn(warning, self.install('--no-build').stderr)
        self.env['XDG_DATA_DIRS'] = f'/usr/share:{self.prefix}/share'
        self.assertNotIn(warning, self.install('--no-build').stderr)
        del self.env['XDG_DATA_DIRS']
        self.env['XDG_DATA_HOME'] = str(self.prefix / 'share')
        self.assertNotIn(warning, self.install('--no-build').stderr)


class PayloadStageTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.work = Path(self.temp.name).resolve()
        self.repo = self.work / 'repo'
        (self.repo / 'scripts').mkdir(parents=True)
        shutil.copy2(ROOT / 'scripts/stage-linux.sh', self.repo / 'scripts/stage-linux.sh')
        self.icon_fallbacks = Path('agterm-linux/Resources/icon-fallbacks')
        shutil.copytree(ROOT / self.icon_fallbacks, self.repo / self.icon_fallbacks)
        shutil.copy2(ROOT / 'scripts/linux-notices.py', self.repo / 'scripts/linux-notices.py')
        shutil.copytree(ROOT / 'packaging/linux/notices', self.repo / 'packaging/linux/notices')
        shutil.copytree(ROOT / 'packaging/linux/licenses', self.repo / 'packaging/linux/licenses')
        profile = self.repo / 'packaging/linux/keymaps/omarchy.conf'
        profile.parent.mkdir()
        profile.write_text('# inert package fixture\n')
        (self.repo / 'linux').mkdir()
        for name in ('ghostty-resources.env', 'egl-compat.c'):
            shutil.copy2(ROOT / 'linux' / name, self.repo / 'linux' / name)
        shutil.copytree(ROOT / 'linux/patches', self.repo / 'linux/patches')
        shutil.copytree(ROOT / 'scripts/ghostty-patches', self.repo / 'scripts/ghostty-patches')
        shutil.copy2(ROOT / 'LICENSE', self.repo / 'LICENSE')
        for name in ('verify-linux-resources.sh', 'verify-linux-zmx-cache.sh'):
            script = self.repo / 'scripts' / name
            script.write_text('#!/bin/sh\nexit 0\n')
            script.chmod(0o755)
        # Fixture binaries are text probes; test_linux_runpath.py covers the ELF rewrite itself.
        self.runpath_calls = self.work / 'runpath-calls.json'
        (self.repo / 'scripts/linux-runpath.py').write_text(
            'import json, sys\nwith open(%r, "a") as log:\n    log.write(json.dumps(sys.argv[1:]) + "\\n")\n'
            % str(self.runpath_calls))
        for directory in ('agterm-linux/.build/release/agterm-linux_AgtermLinux.resources/live-prefill',
                          'agterm-linux/.build/release/agterm-linux_AgtermLinux.resources/hud',
                          'agterm-linux/vendor/ghostty/share/ghostty',
                          'agterm-linux/vendor/ghostty/share/terminfo',
                          'agterm-linux/vendor/zmx', 'agterm/Resources/agent-status',
                          'agterm/Resources/markdown', 'plugins/agterm/skills/agterm', 'agterm/AppIcon.icon/Assets',
                          'packaging/linux'):
            (self.repo / directory).mkdir(parents=True, exist_ok=True)
        for name in ('AgtermLinux', 'agtermctl-linux', 'agterm-linux_AgtermLinux.resources/hud/hud.sh',
                     'agterm-linux_AgtermLinux.resources/live-prefill/.zshenv'):
            (self.repo / 'agterm-linux/.build/release' / name).write_text('fixture')
        for name in ('zmx', 'LICENSE'):
            (self.repo / 'agterm-linux/vendor/zmx' / name).write_text('fixture')
        subprocess.run([sys.executable, str(self.repo / 'scripts/linux-notices.py'), 'cache-ghostty',
                        str(self.repo / 'agterm-linux/vendor/ghostty/share/licenses/ghostty'),
                        str(self.repo / 'packaging/linux/notices/ghostty')], check=True)
        shutil.copy2(ROOT / 'packaging/linux/io.github.melonamin.agterm.desktop', self.repo / 'packaging/linux')
        self.compat = self.work / 'agterm/swift-compat'
        self.compat.mkdir(parents=True)
        (self.compat / 'libncurses.so.6').write_text('real compatible library')
        self.bin = self.work / 'bin'
        self.bin.mkdir()
        ldd = self.bin / 'ldd'
        ldd.write_text('#!/bin/sh\nprintf "%s\\n" "$FAKE_DEPENDENCIES"\n')
        ldd.chmod(0o755)
        # The wrappers here run text probes. test_linux_egl_compat.py covers the real ELF loader.
        cc = self.bin / 'cc'
        cc.write_text(f'#!{sys.executable}\n' + '''import pathlib, sys
pathlib.Path(next(arg for arg in sys.argv[1:] if arg.endswith('.c'))).read_bytes()
pathlib.Path(sys.argv[sys.argv.index('-o') + 1]).write_text('fixture EGL shim')
''')
        cc.chmod(0o755)
        self.env = dict(os.environ, PATH=str(self.bin) + ':' + os.environ['PATH'],
                        AGTERM_PACKAGE_COMMIT='fixture', AGTERM_DISABLE_EGL_COMPAT='1', CC=str(cc),
                        FAKE_DEPENDENCIES=f'libncurses.so.6 => {self.compat}/libncurses.so.6 (0x123)')
        self.destination = self.work / 'payload'

    def stage(self):
        return subprocess.run(['bash', str(self.repo / 'scripts/stage-linux.sh'), str(self.destination)],
                              env=self.env, text=True, capture_output=True)

    def test_staged_claude_adapter_sees_the_hook_callers_process(self):
        result = self.stage()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        adapter = self.destination / 'share/agterm/agent-status/agterm-claude-status.sh'
        adapter.write_text('#!/bin/bash\nprintf "%s %s\n" "$PPID" "$FIXTURE_CALLER" > "$HOME/parent"\n')
        adapter.chmod(0o755)
        result = subprocess.run(
            ['bash', '-c', 'export FIXTURE_CALLER=$$; "$@"; :', '_',
             str(self.destination / 'bin/agterm-agent-status'), 'blocked'],
            env=dict(self.env, HOME=str(self.work), AGTERM_SESSION_ID='fixture'),
            text=True, capture_output=True, timeout=6,
        )
        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, '', ''))
        actual, caller = (self.work / 'parent').read_text().split()
        self.assertEqual(actual, caller)

    def test_staged_claude_launcher_bounds_an_unresponsive_socket(self):
        result = self.stage()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        adapter = self.destination / 'share/agterm/agent-status/agterm-claude-status.sh'
        shutil.copy2(ROOT / 'agterm/Resources/agent-status/agterm-claude-status.sh', adapter)
        shutil.copy2(ROOT / 'agterm/Resources/agent-status/agterm-agent-status.sh', adapter.parent)
        adapter.chmod(0o755)
        (adapter.parent / 'agterm-agent-status.sh').chmod(0o755)
        cli = self.destination / 'bin/agtermctl'
        cli.write_text(f'#!{sys.executable}\n' + '''import os, socket
with socket.socket(socket.AF_UNIX) as peer:
    peer.connect(os.environ['AGTERM_SOCKET'])
    peer.sendall(b'fixture status')
    peer.recv(1)
''')
        cli.chmod(0o755)
        with tempfile.TemporaryDirectory(dir='/tmp') as directory, socket.socket(socket.AF_UNIX) as server:
            address = str(Path(directory) / 'control.sock')
            server.bind(address)
            server.listen()
            server.settimeout(1)
            result = subprocess.run([str(self.destination / 'bin/agterm-agent-status'), 'blocked'],
                                    env=dict(self.env, HOME=directory, AGTERM_SESSION_ID='fixture', AGTERM_SOCKET=address),
                                    input='{}', text=True, capture_output=True, timeout=6)
            with server.accept()[0] as peer:
                peer.settimeout(1)
                self.assertEqual(peer.recv(100), b'fixture status')
                self.assertEqual(peer.recv(100), b'')
        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, '', ''))

    def test_staged_claude_launcher_sends_status_without_timeout(self):
        result = self.stage()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        adapter = self.destination / 'share/agterm/agent-status/agterm-claude-status.sh'
        adapter.write_text('#!/bin/sh\nexec "$AGTERMCTL" "$@"\n')
        adapter.chmod(0o755)
        client = self.destination / 'bin/agtermctl'
        client.write_text('#!/bin/sh\nprintf "%s\\n" "$@" > "$HOME/status"\n')
        client.chmod(0o755)
        watchdog = self.destination / 'bin/agterm-agent-status-ctl'
        # Exercise a missing system binary without changing /usr/bin on the test host.
        missing = shlex.quote(str(self.work / 'missing-timeout'))
        watchdog.write_text(watchdog.read_text().replace('/usr/bin/timeout', missing))
        result = subprocess.run(
            [str(self.destination / 'bin/agterm-agent-status'), 'blocked'],
            env=dict(self.env, HOME=str(self.work), AGTERM_SESSION_ID='fixture'),
            text=True, capture_output=True, timeout=6,
        )
        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, '', ''))
        self.assertEqual((self.work / 'status').read_text(), 'blocked\n')

    def test_hidden_prefill_resource_is_staged_and_required(self):
        result = self.stage()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.destination / 'bin/agterm-linux_AgtermLinux.resources/live-prefill/.zshenv').read_text(),
                         'fixture')
        shutil.rmtree(self.destination)
        (self.repo / 'agterm-linux/.build/release/agterm-linux_AgtermLinux.resources/live-prefill/.zshenv').unlink()
        result = self.stage()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('no agterm-linux resource bundle', result.stderr)

    def test_stages_omarchy_keymap_as_an_inert_resource(self):
        result = self.stage()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        profile = self.destination / 'share/agterm/keymaps/omarchy.conf'
        self.assertEqual(profile.read_bytes(),
                         (self.repo / 'packaging/linux/keymaps/omarchy.conf').read_bytes())
        self.assertFalse((self.destination / 'keymap.conf').exists())

    def test_stages_icon_fallbacks_inside_the_app_payload(self):
        relative = Path('hicolor/scalable/actions')
        result = self.stage()
        self.assertEqual(result.returncode, 0, result.stderr)
        staged = self.destination / 'share/agterm/icon-fallbacks' / relative
        for name in (
            'application-x-addon', 'applications-graphics', 'folder-open', 'go-down', 'go-up',
            'input-keyboard', 'preferences-desktop-display', 'preferences-system-notifications',
            'preferences-system', 'starred', 'utilities-terminal', 'view-restore', 'web-browser',
        ):
            with self.subTest(icon=name):
                file = f'{name}-symbolic.svg'
                self.assertEqual((staged / file).read_bytes(), (ROOT / self.icon_fallbacks / relative / file).read_bytes())
                self.assertFalse((self.destination / 'share/icons' / relative / file).exists())

    def test_bundles_compatibility_library(self):
        result = self.stage()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        shutil.rmtree(self.repo)
        shutil.rmtree(self.compat)
        self.assertEqual((self.destination / 'lib/libncurses.so.6').read_text(), 'real compatible library')
        self.assertTrue((self.destination / 'bin/zmx').is_file())
        notices = self.destination / 'share/licenses/agterm'
        self.assertEqual((notices / 'LICENSE').read_bytes(), (ROOT / 'LICENSE').read_bytes())
        self.assertTrue((notices / 'swift-foundation/NOTICE.txt').is_file())
        self.assertTrue((notices / 'icu-76.1/LICENSE').is_file())
        provenance = json.loads((notices / 'payload.json').read_text())
        self.assertEqual({entry['file'] for entry in provenance['bundled_libraries']},
                         {'libagterm-egl-compat.so', 'libncurses.so.6'})
        self.assertNotIn('libagterm-egl-compat.so', provenance['unresolved_libraries'])

    def test_rewrites_executable_runpath_and_checks_every_staged_elf(self):
        result = self.stage()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        calls = [json.loads(line) for line in self.runpath_calls.read_text().splitlines()]
        self.assertEqual(calls[0], ['set', '$ORIGIN/../lib', str(self.destination / 'bin/agterm-linux.bin'),
                                    str(self.destination / 'bin/agtermctl.bin')])
        self.assertEqual(calls[1][0], 'check')
        self.assertTrue({str(self.destination / 'bin/zmx'), str(self.destination / 'lib/libncurses.so.6'),
                         str(self.destination / 'bin/agterm-linux.bin'),
                         str(self.destination / 'lib/libagterm-egl-compat.so')} <= set(calls[1][1:]))
        self.assertEqual(len(calls), 2)

    def test_named_upstream_version_stages_server_install_metadata(self):
        shutil.copytree(ROOT / 'packaging/linux/server', self.repo / 'packaging/linux/server')
        self.env['AGTERM_UPSTREAM_VERSION'] = '0.43.0'
        result = self.stage()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        metadata = self.destination / 'share/agterm'
        self.assertEqual((metadata / 'VERSION').read_text(), 'dev\n')
        self.assertEqual((metadata / 'UPSTREAM_VERSION').read_text(), '0.43.0\n')
        self.assertEqual((metadata / 'agterm-server.sha256').read_bytes(),
                         (ROOT / 'packaging/linux/server/v0.43.0.sha256').read_bytes())

    def test_named_upstream_version_without_checksums_fails_before_staging(self):
        self.env['AGTERM_UPSTREAM_VERSION'] = '0.0.1'
        result = self.stage()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('no agterm-server checksums', result.stderr)
        self.assertFalse(self.destination.exists())

    def test_desktop_entry_is_staged_once_under_share_applications(self):
        result = self.stage()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual([path.relative_to(self.destination) for path in self.destination.rglob('*.desktop')],
                         [Path('share/applications/io.github.melonamin.agterm.desktop')])

    def git(self, directory, *args):
        env = dict(self.env, GIT_AUTHOR_NAME='fixture', GIT_AUTHOR_EMAIL='fixture@invalid',
                   GIT_COMMITTER_NAME='fixture', GIT_COMMITTER_EMAIL='fixture@invalid',
                   GIT_CONFIG_GLOBAL='/dev/null', GIT_CONFIG_NOSYSTEM='1')
        return subprocess.run(['git', '-C', str(directory), *args], env=env, text=True,
                              capture_output=True, check=True).stdout.strip()

    def test_source_archive_without_git_fails_before_staging(self):
        del self.env['AGTERM_PACKAGE_COMMIT']
        result = self.stage()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('cannot determine the source commit', result.stderr)
        self.assertFalse(self.destination.exists(), 'nothing may be staged without a source commit')

    def test_source_archive_inside_unrelated_checkout_does_not_borrow_its_head(self):
        del self.env['AGTERM_PACKAGE_COMMIT']
        self.git(self.work, 'init', '-q')
        self.git(self.work, 'commit', '-q', '--allow-empty', '-m', 'unrelated')
        result = self.stage()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('cannot determine the source commit', result.stderr)

    def test_git_checkout_records_full_head_commit(self):
        del self.env['AGTERM_PACKAGE_COMMIT']
        self.git(self.repo, 'init', '-q')
        self.git(self.repo, 'commit', '-q', '--allow-empty', '-m', 'fixture')
        result = self.stage()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.destination / 'share/agterm/COMMIT').read_text(),
                         self.git(self.repo, 'rev-parse', 'HEAD') + '\n')

    def test_explicit_commit_override_is_recorded_and_must_be_one_word(self):
        result = self.stage()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.destination / 'share/agterm/COMMIT').read_text(), 'fixture\n')
        shutil.rmtree(self.destination)
        self.env['AGTERM_PACKAGE_COMMIT'] = 'two\nlines'
        self.assertNotEqual(self.stage().returncode, 0)
        self.assertFalse(self.destination.exists())

    def test_rejects_missing_runtime_library(self):
        self.env['FAKE_DEPENDENCIES'] += '\nlibxml2.so.2 => not found'
        result = self.stage()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('cannot stage unresolved shared libraries:', result.stderr)
        self.assertFalse((self.destination / 'bin/agterm-linux').exists())

    def stage_probe_wrappers(self):
        # The actual staging code writes both wrappers around harmless environment/argv probes.
        probe = f'#!{sys.executable}\n' + '''import json, os, sys
print(json.dumps({"renderer": os.environ.get("LIBGL_ALWAYS_SOFTWARE"), "args": sys.argv[1:]}))
'''
        for binary in ('AgtermLinux', 'agtermctl-linux'):
            (self.repo / 'agterm-linux/.build/release' / binary).write_text(probe)
        result = self.stage()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def launch_probe(self, name, *args, renderer='0', launcher=None):
        env = dict(self.env)
        env.pop('LIBGL_ALWAYS_SOFTWARE', None)
        if renderer is not None:
            env['LIBGL_ALWAYS_SOFTWARE'] = renderer
        result = subprocess.run([str(launcher or self.destination / 'bin' / name), *args],
                                env=env, text=True, capture_output=True, timeout=15)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return json.loads(result.stdout)

    def test_default_wrapper_preserves_inherited_renderer_and_arguments(self):
        self.stage_probe_wrappers()
        marker = self.destination / 'share/agterm/RENDERER'
        args = ('--desktop-action=new-window', 'path with spaces', '$(literal); argument')
        for mode in (None, 'default'):
            if mode:
                marker.write_text(mode + '\n')
            for renderer in (None, '0', '1'):
                for name in ('agterm-linux', 'agtermctl'):
                    with self.subTest(mode=mode, renderer=renderer, name=name):
                        self.assertEqual(self.launch_probe(name, *args, renderer=renderer),
                                         {'renderer': renderer, 'args': list(args)})

    def test_software_wrapper_survives_relocation_and_covers_desktop_actions(self):
        self.stage_probe_wrappers()
        (self.destination / 'share/agterm/RENDERER').write_text('software\n')
        relocated = self.work / 'relocated payload with spaces'
        self.destination.rename(relocated)
        self.destination = relocated
        shutil.rmtree(self.repo)
        launcher = self.work / 'command-link'
        launcher.symlink_to(os.path.relpath(self.destination / 'bin/agterm-linux', launcher.parent))
        self.assertEqual(self.launch_probe('agterm-linux', 'path with spaces', launcher=launcher),
                         {'renderer': '1', 'args': ['path with spaces']})
        desktop = self.destination / 'share/applications/io.github.melonamin.agterm.desktop'
        actions = [shlex.split(line[5:]) for line in desktop.read_text().splitlines()
                   if line.startswith('Exec=')]
        self.assertGreater(len(actions), 1)
        for executable, *args in actions:
            self.assertEqual(executable, 'agterm-linux')
            self.assertEqual(self.launch_probe(executable, *args), {'renderer': '1', 'args': args})
        self.assertEqual(self.launch_probe('agtermctl', 'tree'), {'renderer': '0', 'args': ['tree']})
        (self.destination / 'share/agterm/RENDERER').write_text('default\n')
        self.assertEqual(self.launch_probe('agterm-linux'), {'renderer': '0', 'args': []})

    LAUNCHER_VARIABLES = ('LD_LIBRARY_PATH', 'LIBGL_ALWAYS_SOFTWARE', 'AGTERM_ZMX_PATH',
                          'AGTERM_GHOSTTY_RESOURCES', 'AGTERM_VERSION', 'AGTERM_COMMIT')

    def launch_environment_probe(self, **caller):
        """Run the staged agterm-linux launcher over a binary that reports its whole environment."""
        probe = f'#!{sys.executable}\n' + 'import json, os\nprint(json.dumps(dict(os.environ)))\n'
        (self.destination / 'bin/agterm-linux.bin').write_text(probe)
        env = {key: value for key, value in self.env.items()
               if key not in self.LAUNCHER_VARIABLES and not key.startswith('AGTERM_ORIG_')}
        env.update(caller)
        result = subprocess.run([str(self.destination / 'bin/agterm-linux')], env=env, text=True,
                                capture_output=True, timeout=15)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return json.loads(result.stdout)

    def staged_software_launcher(self):
        self.stage_probe_wrappers()
        (self.destination / 'share/agterm/RENDERER').write_text('software\n')
        for name in ('VERSION', 'COMMIT'):
            (self.destination / 'share/agterm' / name).write_text('fixture\n')
        self.assertTrue((self.destination / 'share/ghostty').is_dir())

    def test_launcher_records_caller_values_it_overrides(self):
        # Issue #270: children must get these back, so the launcher has to say what they were.
        self.staged_software_launcher()
        caller = {name: f'caller {name} value' for name in self.LAUNCHER_VARIABLES}
        caller['LD_LIBRARY_PATH'] = '/home/user/lib:/opt/vendor lib'
        seen = self.launch_environment_probe(**caller)
        self.assertEqual(seen['LD_LIBRARY_PATH'], f'{self.destination}/lib:/home/user/lib:/opt/vendor lib')
        self.assertEqual(seen['LIBGL_ALWAYS_SOFTWARE'], '1')
        self.assertEqual(seen['AGTERM_ZMX_PATH'], f'{self.destination}/bin/zmx')
        for name, value in caller.items():
            with self.subTest(name=name):
                self.assertEqual(seen.get('AGTERM_ORIG_' + name), value)
        self.assertEqual(seen['AGTERM_ORIG_UNSET'], '')
        self.assertEqual(seen['AGTERM_ORIG_SET'], '1')

    def test_launcher_lists_variables_the_caller_never_had(self):
        self.staged_software_launcher()
        seen = self.launch_environment_probe()
        self.assertEqual(seen['AGTERM_ORIG_UNSET'].split(' '), [
            'LD_LIBRARY_PATH', 'AGTERM_GHOSTTY_RESOURCES', 'AGTERM_VERSION', 'AGTERM_COMMIT',
            'AGTERM_ZMX_PATH', 'LIBGL_ALWAYS_SOFTWARE'])
        self.assertEqual(sorted(key for key in seen if key.startswith('AGTERM_ORIG_')),
                         ['AGTERM_ORIG_SET', 'AGTERM_ORIG_UNSET'])
        self.assertEqual(seen['AGTERM_ORIG_SET'], '1')
        self.assertEqual(seen['LD_LIBRARY_PATH'], f'{self.destination}/lib')

    def test_launcher_records_an_empty_caller_value_as_set(self):
        self.staged_software_launcher()
        seen = self.launch_environment_probe(LD_LIBRARY_PATH='', LIBGL_ALWAYS_SOFTWARE='')
        self.assertEqual(seen['AGTERM_ORIG_LD_LIBRARY_PATH'], '')
        self.assertEqual(seen['AGTERM_ORIG_LIBGL_ALWAYS_SOFTWARE'], '')
        self.assertNotIn('LD_LIBRARY_PATH', seen['AGTERM_ORIG_UNSET'].split(' '))

    def test_launcher_clears_bookkeeping_inherited_from_an_outer_agterm(self):
        self.staged_software_launcher()
        # A pane of an outer agterm hands on its record blanked, marker included (AGTERM_ORIG_SET="").
        seen = self.launch_environment_probe(AGTERM_ORIG_STALE='outer', AGTERM_ORIG_UNSET='STALE_NAME',
                                             AGTERM_ORIG_LD_LIBRARY_PATH='/outer/lib', AGTERM_ORIG_SET='')
        self.assertEqual(seen['AGTERM_ORIG_SET'], '1')
        self.assertNotIn('AGTERM_ORIG_STALE', seen)
        self.assertNotIn('STALE_NAME', seen['AGTERM_ORIG_UNSET'].split(' '))
        self.assertNotIn('AGTERM_ORIG_LD_LIBRARY_PATH', seen)

    def test_default_launcher_leaves_renderer_out_of_the_bookkeeping(self):
        self.stage_probe_wrappers()
        for caller in ({}, {'LIBGL_ALWAYS_SOFTWARE': '0'}):
            with self.subTest(caller=caller):
                seen = self.launch_environment_probe(**caller)
                self.assertEqual(seen.get('LIBGL_ALWAYS_SOFTWARE'), caller.get('LIBGL_ALWAYS_SOFTWARE'))
                self.assertNotIn('AGTERM_ORIG_LIBGL_ALWAYS_SOFTWARE', seen)
                self.assertNotIn('LIBGL_ALWAYS_SOFTWARE', seen.get('AGTERM_ORIG_UNSET', '').split(' '))

    def test_wrapper_only_honors_exact_software_data_marker(self):
        self.stage_probe_wrappers()
        marker = self.destination / 'share/agterm/RENDERER'
        injected = self.work / 'must-not-exist'
        for content in ('software-extra\n', f'software\ntouch "{injected}"\n',
                        f'$(touch "{injected}")\n', ' software\n'):
            with self.subTest(content=content):
                marker.write_text(content)
                self.assertEqual(self.launch_probe('agterm-linux')['renderer'], '0')
                self.assertFalse(injected.exists())


if __name__ == '__main__':
    unittest.main()
