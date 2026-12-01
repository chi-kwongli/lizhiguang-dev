"""Offline Windows PowerShell 5.1 regression tests; never touches the installed repo.

python tests/test_auto_sync.py --artifacts D:/wwwroot/jkm-bi/.thinkrail/context/_skill-auto-sync
Creates a fresh timestamped fixture directory and leaves it for inspection.
"""
import argparse
import pathlib
import shutil
import subprocess
import time
import unittest

SOURCE = pathlib.Path(__file__).resolve().parents[1]
PARSER = argparse.ArgumentParser()
PARSER.add_argument('--artifacts', required=True, type=pathlib.Path)
ARGS = PARSER.parse_args()
RUN = ARGS.artifacts.resolve() / ('regression-' + str(time.time_ns()))
RUN.mkdir(parents=True)


def git(root, *args, check=True):
    result = subprocess.run(['git', '-C', str(root), *args], capture_output=True,
                            text=True, encoding='utf-8', errors='replace')
    if check and result.returncode:
        raise AssertionError(result.stderr)
    return result.stdout.strip()


class AutoSyncTests(unittest.TestCase):
    def setUp(self):
        self.base = RUN / self._testMethodName
        self.root = self.base / 'skill'
        self.root.mkdir(parents=True)
        shutil.copytree(SOURCE / 'scripts', self.root / 'scripts')
        (self.root / 'references').mkdir()
        for name, text in {'SKILL.md': 'initial\n', 'README.md': 'initial\n',
                           'CHANGELOG.md': '# Changes\n', '.gitignore': '*.log\n',
                           'references/learning-log.md': 'baseline\n'}.items():
            (self.root / name).write_text(text, encoding='utf-8')
        git(self.root, 'init', '-b', 'main')
        git(self.root, 'config', 'user.name', 'Offline Test')
        git(self.root, 'config', 'user.email', 'test@example.invalid')
        git(self.root, 'add', '.')
        git(self.root, 'commit', '-m', 'fixture')
        self.remote = self.base / 'remote.git'
        git(self.base, 'init', '--bare', '--initial-branch=main', str(self.remote))
        git(self.root, 'remote', 'add', 'origin', str(self.remote))
        git(self.root, 'push', '-u', 'origin', 'main')
        self.log = self.base / 'watch.log'
        self.children = []
        self.handles = []

    def tearDown(self):
        for child in self.children:
            if child.poll() is None:
                # Kill the fixture process tree only, never installed watchers.
                subprocess.run(['taskkill', '/PID', str(child.pid), '/T', '/F'],
                               capture_output=True)
                child.wait(timeout=15)
        for handle in self.handles:
            handle.close()

    def command(self, script, *args):
        return ['powershell.exe', '-NoProfile', '-NonInteractive', '-ExecutionPolicy',
                'Bypass', '-File', str(self.root / 'scripts' / script),
                '-Remote', str(self.remote), *args]

    def sync(self, *args):
        return subprocess.run(self.command('sync-github.ps1', *args), capture_output=True)

    def watcher(self, *args):
        output = open(self.base / ('process-' + str(len(self.children)) + '.log'), 'wb')
        self.handles.append(output)
        child = subprocess.Popen(self.command('watch-and-sync.ps1', '-LogPath', str(self.log), *args),
                                 stdout=output, stderr=subprocess.STDOUT)
        self.children.append(child)
        return child

    def head(self):
        return git(self.root, 'rev-parse', 'HEAD')

    def remote_head(self):
        return git(self.remote, 'rev-parse', 'main')

    def wait(self, predicate, seconds=20):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            if predicate():
                return
            time.sleep(.5)
        self.fail('Timed out; inspect ' + str(self.base))

    def test_startup_and_subsequent_changes_singleton_ignored(self):
        initial = self.head()
        (self.root / 'SKILL.md').write_text('startup dirt\n', encoding='utf-8')
        (self.root / 'references/learning-log.md').write_text('preserve dirt\n', encoding='utf-8')
        (self.root / 'ignored.log').write_text('not uploaded', encoding='utf-8')
        (self.root / 'private.txt').write_text('not uploaded', encoding='utf-8')
        watcher = self.watcher()
        self.wait(lambda: self.remote_head() != initial)
        self.assertIsNone(watcher.poll())
        first = self.head()
        self.assertNotIn('private.txt', git(self.root, 'ls-tree', '-r', '--name-only', 'HEAD'))
        self.assertNotIn('ignored.log', git(self.root, 'ls-tree', '-r', '--name-only', 'HEAD'))
        self.assertEqual((self.root / 'references/learning-log.md').read_text(), 'preserve dirt\n')
        self.assertEqual(git(self.remote, 'show', 'main:references/learning-log.md'), 'preserve dirt')
        duplicate = self.watcher('-Once')
        self.assertEqual(duplicate.wait(timeout=15), 0)
        (self.root / 'README.md').write_text('after start\n', encoding='utf-8')
        self.wait(lambda: self.remote_head() != first)
        second = self.head()
        changelog = (self.root / 'CHANGELOG.md').read_bytes()
        (self.root / 'ignored.log').write_text('ignored again', encoding='utf-8')
        (self.root / 'private.txt').write_text('private again', encoding='utf-8')
        time.sleep(7)
        self.assertEqual(self.head(), second)
        self.assertEqual((self.root / 'CHANGELOG.md').read_bytes(), changelog)
        self.assertEqual(int(git(self.root, 'rev-list', '--count', initial + '..HEAD')), 2)

    def test_ahead_only_retry_failed_push_no_duplicate_commit(self):
        (self.root / 'README.md').write_text('ahead\n', encoding='utf-8')
        git(self.root, 'add', 'README.md')
        git(self.root, 'commit', '-m', 'existing ahead')
        ahead = self.head()
        changelog = (self.root / 'CHANGELOG.md').read_bytes()
        hook = self.remote / 'hooks/pre-receive'
        hook.write_text('#!/bin/sh\nexit 1\n', encoding='utf-8', newline='\n')
        self.assertNotEqual(self.sync().returncode, 0)
        child = self.watcher()
        self.wait(lambda: self.log.exists() and '30' in self.log.read_text(encoding='utf-8-sig'))
        self.assertIsNone(child.poll())
        self.assertNotEqual(self.remote_head(), ahead)
        hook.write_text('#!/bin/sh\nexit 0\n', encoding='utf-8', newline='\n')
        self.wait(lambda: self.remote_head() == ahead, seconds=45)
        self.assertEqual(self.head(), ahead)
        self.assertEqual((self.root / 'CHANGELOG.md').read_bytes(), changelog)

    def test_wrong_branch_remote_mismatch_fetch_failure(self):
        original = self.head()
        git(self.root, 'switch', '-c', 'unexpected')
        (self.root / 'SKILL.md').write_text('dirty', encoding='utf-8')
        self.assertNotEqual(self.sync().returncode, 0)
        self.assertEqual(git(self.root, 'branch', '--show-current'), 'unexpected')
        self.assertEqual(self.head(), original)
        git(self.root, 'switch', 'main')
        other = str(self.base / 'wrong.git')
        result = subprocess.run(self.command('sync-github.ps1', '-Remote', other), capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(git(self.root, 'remote', 'get-url', 'origin'), str(self.remote))
        # Break fetch without changing the configured URL or touching the network.
        moved = self.base / 'offline.git'
        self.remote.rename(moved)
        self.assertNotEqual(self.sync().returncode, 0)
        self.assertEqual(self.head(), original)
        self.assertEqual((self.root / 'CHANGELOG.md').read_text(), '# Changes\n')

    def test_dirty_push_failure_retry_and_changelog_only(self):
        hook = self.remote / 'hooks/pre-receive'
        hook.write_text('#!/bin/sh\necho opaque-hook-secret >&2\nexit 1\n', encoding='utf-8', newline='\n')
        (self.root / 'SKILL.md').write_text('dirty before failed push', encoding='utf-8')
        result = self.sync()
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn(b'opaque-hook-secret', result.stderr + result.stdout)
        committed = self.head()
        changelog = (self.root / 'CHANGELOG.md').read_bytes()
        self.assertNotEqual(self.sync().returncode, 0)
        self.assertEqual(self.head(), committed)
        self.assertEqual((self.root / 'CHANGELOG.md').read_bytes(), changelog)
        hook.write_text('#!/bin/sh\nexit 0\n', encoding='utf-8', newline='\n')
        self.assertEqual(self.sync().returncode, 0)
        self.assertEqual(self.head(), committed)
        self.assertEqual(self.remote_head(), committed)
        (self.root / 'CHANGELOG.md').write_text('manual changelog only\n', encoding='utf-8')
        self.assertEqual(self.sync().returncode, 0)
        self.assertEqual((self.root / 'CHANGELOG.md').read_text(), 'manual changelog only\n')
        final = self.head()
        self.assertEqual(self.sync().returncode, 0)
        self.assertEqual(self.head(), final)

    def test_unicode_space_paths_and_external_log_guard(self):
        (self.root / 'docs').mkdir()
        name = 'docs/中文 file.md'
        (self.root / name).write_text('unicode path', encoding='utf-8')
        self.assertEqual(self.sync().returncode, 0)
        self.assertIn('unicode path', git(self.root, 'show', 'HEAD:' + name))
        command = self.command('watch-and-sync.ps1', '-Once', '-LogPath', str(self.root / 'bad.log'))
        self.assertNotEqual(subprocess.run(command, capture_output=True).returncode, 0)
        self.assertFalse((self.root / 'bad.log').exists())

    def test_remote_advance_before_commit(self):
        peer = self.base / 'peer'
        git(self.base, 'clone', str(self.remote), str(peer))
        git(peer, 'config', 'user.name', 'Peer')
        git(peer, 'config', 'user.email', 'peer@example.invalid')
        (peer / 'README.md').write_text('remote advance', encoding='utf-8')
        git(peer, 'add', 'README.md')
        git(peer, 'commit', '-m', 'remote advance')
        git(peer, 'push', 'origin', 'main')
        before = self.head()
        (self.root / 'SKILL.md').write_text('local dirt', encoding='utf-8')
        self.assertNotEqual(self.sync().returncode, 0)
        self.assertEqual(self.head(), before)
        self.assertEqual((self.root / 'CHANGELOG.md').read_text(), '# Changes\n')


if __name__ == '__main__':
    print('Artifacts:', RUN, flush=True)
    unittest.main(argv=['test_auto_sync.py'], verbosity=2)
