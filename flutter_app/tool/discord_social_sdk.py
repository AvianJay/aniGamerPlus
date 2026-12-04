#!/usr/bin/env python3
"""Provision the proprietary Discord Social SDK for local and CI builds.

The SDK is not redistributable, so it never lives in this repository. This
tool packages, downloads, verifies and installs only the files the Flutter
plugin in ``packages/discord_social_sdk`` needs:

    package  Split the official SDK ZIP into small per-platform archives.
    install  Install from an official ZIP, a platform archive, an extracted
             SDK directory, or a private URL (CI), after checking SHA-256.
    verify   Check that the installed files match the pinned hashes.
    status   Print what is installed, without failing.

Every file that ends up in a build is pinned by SHA-256 in
``packages/discord_social_sdk/sdk.lock.json``. Archive checksums are checked
before extraction; installed files are checked again afterwards.

Download URLs and authentication headers are read from the environment only
and are never printed, so they stay out of CI logs:

    DISCORD_SOCIAL_SDK_ANDROID_URL / DISCORD_SOCIAL_SDK_ANDROID_SHA256
    DISCORD_SOCIAL_SDK_IOS_URL     / DISCORD_SOCIAL_SDK_IOS_SHA256
    DISCORD_SOCIAL_SDK_AUTH_HEADER  optional, e.g. "Authorization: Bearer ..."

Local development can instead point at the official download:

    DISCORD_SOCIAL_SDK_ZIP=/path/DiscordSocialSdk-1.11.24259.zip
    DISCORD_SOCIAL_SDK_DIR=/path/to/extracted (contains discord_social_sdk/)
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import stat
import sys
import tempfile
import urllib.error
import urllib.request
import zipfile
from pathlib import Path, PurePosixPath

ROOT = Path(__file__).resolve().parent.parent
PLUGIN = ROOT / 'packages' / 'discord_social_sdk'
LOCK_PATH = PLUGIN / 'sdk.lock.json'

PREFIX = 'discord_social_sdk/'
NOTICES = 'discord_social_sdk/License-Notices.txt'
AAR = 'discord_social_sdk/lib/release/discord_partner_sdk.aar'
XCFRAMEWORK = 'discord_social_sdk/lib/release/discord_partner_sdk.xcframework/'

# Gradle reads the AAR from this Maven layout; see android/build.gradle.
MAVEN_GROUP = 'com.discord.socialsdk'
MAVEN_ARTIFACT = 'discord_partner_sdk'

MAX_ARCHIVE_BYTES = 1024 * 1024 * 1024  # The official ZIP is ~790 MB.
FIXED_TIME = (1980, 1, 1, 0, 0, 0)


class SdkError(Exception):
    """A user-facing failure. Messages never include URLs or credentials."""


def load_lock() -> dict:
    with open(LOCK_PATH, encoding='utf-8') as handle:
        return json.load(handle)


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with open(path, 'rb') as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b''):
            digest.update(chunk)
    return digest.hexdigest()


def platform_members(lock: dict, platform: str) -> list[str]:
    """Archive paths needed by one platform (always with the notices)."""
    files = sorted(lock['files'])
    if platform == 'android':
        wanted = [AAR]
    elif platform == 'ios':
        wanted = [name for name in files if name.startswith(XCFRAMEWORK)]
    else:
        raise SdkError(f'unknown platform {platform!r}')
    missing = [name for name in wanted if name not in lock['files']]
    if missing or not wanted:
        raise SdkError(f'sdk.lock.json does not pin the {platform} files')
    return [NOTICES] + wanted


def platforms_of(value: str) -> list[str]:
    return ['android', 'ios'] if value == 'all' else [value]


def safe_member(name: str) -> PurePosixPath:
    path = PurePosixPath(name)
    if path.is_absolute() or '..' in path.parts or '\\' in name:
        raise SdkError(f'archive contains an unsafe path: {name}')
    return path


# ---------------------------------------------------------------- sources


class Source:
    """Read-only access to SDK files keyed by their path in the official ZIP."""

    def read_to(self, name: str, target: Path) -> None:
        raise NotImplementedError

    def has(self, name: str) -> bool:
        raise NotImplementedError

    def close(self) -> None:
        pass


class ZipSource(Source):
    def __init__(self, path: Path):
        self._zip = zipfile.ZipFile(path)
        self._entries = {}
        for info in self._zip.infolist():
            if info.is_dir():
                continue
            safe_member(info.filename)
            # Symlinks are only used by the macOS framework, which we skip.
            if stat.S_ISLNK(info.external_attr >> 16):
                continue
            self._entries[info.filename] = info

    def has(self, name: str) -> bool:
        return name in self._entries

    def read_to(self, name: str, target: Path) -> None:
        target.parent.mkdir(parents=True, exist_ok=True)
        with self._zip.open(self._entries[name]) as src, open(target, 'wb') as dst:
            shutil.copyfileobj(src, dst, 1024 * 1024)

    def close(self) -> None:
        self._zip.close()


class DirSource(Source):
    def __init__(self, path: Path):
        # Accept either the directory holding discord_social_sdk/ or that folder.
        if (path / 'discord_social_sdk').is_dir():
            path = path / 'discord_social_sdk'
        if path.name != 'discord_social_sdk' or not path.is_dir():
            raise SdkError('DISCORD_SOCIAL_SDK_DIR must contain discord_social_sdk/')
        self._base = path.parent

    def _path(self, name: str) -> Path:
        return self._base.joinpath(*safe_member(name).parts)

    def has(self, name: str) -> bool:
        path = self._path(name)
        return path.is_file() and not path.is_symlink()

    def read_to(self, name: str, target: Path) -> None:
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(self._path(name), target)


def check_archive(path: Path, lock: dict, expected: str | None) -> None:
    """Refuse to open an archive whose checksum is not explicitly trusted."""
    size = path.stat().st_size
    if size > MAX_ARCHIVE_BYTES:
        raise SdkError('SDK archive is unexpectedly large; refusing to extract it')
    actual = sha256_file(path)
    if expected:
        if actual != expected.strip().lower():
            raise SdkError('SDK archive SHA-256 does not match the expected value')
        return
    known = {entry['sha256'] for entry in lock['archives'].values()}
    if actual not in known:
        raise SdkError(
            'SDK archive SHA-256 is not pinned in sdk.lock.json. Use the official '
            f"DiscordSocialSdk-{lock['version']}.zip or the platform archives "
            'produced by `package`, or pass --sha256 for a re-packaged archive.')


def download(url: str, expected: str, target: Path, lock: dict) -> None:
    if not expected or len(expected.strip()) != 64:
        raise SdkError('a 64-character SHA-256 is required for downloaded SDK archives')
    request = urllib.request.Request(url, headers={
        'User-Agent': 'agp-discord-social-sdk-fetch/1',
    })
    header = os.environ.get('DISCORD_SOCIAL_SDK_AUTH_HEADER', '').strip()
    if header:
        name, sep, value = header.partition(':')
        if not sep or not name.strip() or not value.strip():
            raise SdkError('DISCORD_SOCIAL_SDK_AUTH_HEADER must look like "Name: value"')
        request.add_header(name.strip(), value.strip())
    try:
        with urllib.request.urlopen(request, timeout=120) as response, \
                open(target, 'wb') as handle:
            received = 0
            while True:
                chunk = response.read(1024 * 1024)
                if not chunk:
                    break
                received += len(chunk)
                if received > MAX_ARCHIVE_BYTES:
                    raise SdkError('SDK download exceeded the size limit')
                handle.write(chunk)
    except urllib.error.HTTPError as error:
        # The exception text can contain the URL; report only the status.
        raise SdkError(f'SDK download failed with HTTP {error.code}') from None
    except (urllib.error.URLError, OSError, TimeoutError) as error:
        raise SdkError(f'SDK download failed ({type(error).__name__})') from None
    check_archive(target, lock, expected)


# ---------------------------------------------------------------- install


def maven_dir(version: str) -> Path:
    return (PLUGIN / 'android' / 'third_party' / 'm2' / Path(*MAVEN_GROUP.split('.'))
            / MAVEN_ARTIFACT / version)


def install_targets(platform: str, lock: dict) -> dict[str, Path]:
    """Where each archive member goes inside the plugin (all git-ignored)."""
    version = lock['version']
    if platform == 'android':
        return {
            AAR: maven_dir(version) / f'{MAVEN_ARTIFACT}-{version}.aar',
            NOTICES: PLUGIN / 'android' / 'third_party' / 'assets'
            / 'discord_social_sdk' / 'License-Notices.txt',
        }
    frameworks = PLUGIN / 'ios' / 'Frameworks'
    targets = {NOTICES: frameworks / 'License-Notices.txt'}
    for name in platform_members(lock, 'ios'):
        if name.startswith(XCFRAMEWORK):
            relative = PurePosixPath(name).relative_to(XCFRAMEWORK)
            targets[name] = frameworks / 'discord_partner_sdk.xcframework' / Path(*relative.parts)
    return targets


def stamp_path(platform: str) -> Path:
    if platform == 'android':
        return PLUGIN / 'android' / 'third_party' / 'sdk-version.txt'
    return PLUGIN / 'ios' / 'Frameworks' / 'sdk-version.txt'


def install_root(platform: str) -> Path:
    return PLUGIN / ('android/third_party' if platform == 'android' else 'ios/Frameworks')


POM = '''<?xml version="1.0" encoding="UTF-8"?>
<!-- Generated by tool/discord_social_sdk.py for a local, git-ignored repository. -->
<project xmlns="http://maven.apache.org/POM/4.0.0"
         xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
         xsi:schemaLocation="http://maven.apache.org/POM/4.0.0 http://maven.apache.org/xsd/maven-4.0.0.xsd">
  <modelVersion>4.0.0</modelVersion>
  <groupId>{group}</groupId>
  <artifactId>{artifact}</artifactId>
  <version>{version}</version>
  <packaging>aar</packaging>
</project>
'''


def install_platform(source: Source, platform: str, lock: dict) -> None:
    version = lock['version']
    members = platform_members(lock, platform)
    missing = [name for name in members if not source.has(name)]
    if missing:
        raise SdkError(f'the SDK source is missing {len(missing)} {platform} file(s), '
                       f'for example {missing[0]}')
    root = install_root(platform)
    root.parent.mkdir(parents=True, exist_ok=True)
    staging = Path(tempfile.mkdtemp(prefix=f'.{platform}-', dir=root.parent))
    try:
        targets = install_targets(platform, lock)
        for name in members:
            relative = targets[name].relative_to(root)
            target = staging / relative
            source.read_to(name, target)
            if name in lock['files'] and sha256_file(target) != lock['files'][name]:
                raise SdkError(f'{name} does not match the pinned SHA-256')
        if platform == 'android':
            pom = staging / maven_dir(version).relative_to(root) / f'{MAVEN_ARTIFACT}-{version}.pom'
            pom.write_text(POM.format(group=MAVEN_GROUP, artifact=MAVEN_ARTIFACT,
                                      version=version), encoding='utf-8')
        (staging / stamp_path(platform).relative_to(root)).write_text(version + '\n', encoding='utf-8')
        if root.exists():
            shutil.rmtree(root)
        staging.rename(root)
    finally:
        if staging.exists():
            shutil.rmtree(staging, ignore_errors=True)
    print(f'Installed Discord Social SDK {version} for {platform}.')


def verify_platform(platform: str, lock: dict) -> list[str]:
    version = lock['version']
    problems = []
    stamp = stamp_path(platform)
    if not stamp.is_file() or stamp.read_text(encoding='utf-8').strip() != version:
        problems.append(f'{platform}: SDK {version} is not installed')
        return problems
    for name, target in install_targets(platform, lock).items():
        expected = lock['files'].get(name)
        if not target.is_file():
            problems.append(f'{platform}: missing {target.relative_to(PLUGIN)}')
        elif expected and sha256_file(target) != expected:
            problems.append(f'{platform}: {target.relative_to(PLUGIN)} does not match sdk.lock.json')
    return problems


def open_source(args, platform: str, lock: dict, scratch: Path) -> Source:
    """Pick the first configured source: CLI, local env, then private URL."""
    zip_path = args.zip or os.environ.get('DISCORD_SOCIAL_SDK_ZIP')
    dir_path = args.dir or os.environ.get('DISCORD_SOCIAL_SDK_DIR')
    if zip_path:
        path = Path(zip_path).expanduser()
        if not path.is_file():
            raise SdkError('the SDK ZIP does not exist')
        check_archive(path, lock, args.sha256)
        return ZipSource(path)
    if dir_path:
        return DirSource(Path(dir_path).expanduser())
    key = platform.upper()
    url = os.environ.get(f'DISCORD_SOCIAL_SDK_{key}_URL', '').strip()
    if url:
        if not url.lower().startswith('https://'):
            raise SdkError(f'DISCORD_SOCIAL_SDK_{key}_URL must be an https:// URL')
        target = scratch / f'{platform}.zip'
        download(url, os.environ.get(f'DISCORD_SOCIAL_SDK_{key}_SHA256', ''), target, lock)
        return ZipSource(target)
    raise SdkError(
        f'no Discord Social SDK source configured for {platform}. Set '
        f'DISCORD_SOCIAL_SDK_ZIP, DISCORD_SOCIAL_SDK_DIR, or '
        f'DISCORD_SOCIAL_SDK_{key}_URL with DISCORD_SOCIAL_SDK_{key}_SHA256 '
        '(see docs/discord-social-sdk.md).')


def cmd_install(args) -> None:
    lock = load_lock()
    with tempfile.TemporaryDirectory(prefix='discord-sdk-') as scratch:
        for platform in platforms_of(args.platform):
            source = open_source(args, platform, lock, Path(scratch))
            try:
                install_platform(source, platform, lock)
            finally:
                source.close()
    cmd_verify(args)


def cmd_verify(args) -> None:
    lock = load_lock()
    problems = [p for platform in platforms_of(args.platform)
                for p in verify_platform(platform, lock)]
    if problems:
        raise SdkError('Discord Social SDK verification failed:\n  ' + '\n  '.join(problems)
                       + '\nRun `python3 tool/discord_social_sdk.py install` '
                       '(see docs/discord-social-sdk.md).')
    print(f"Discord Social SDK {lock['version']} verified for {args.platform}.")


def cmd_status(_args) -> None:
    lock = load_lock()
    for platform in ('android', 'ios'):
        problems = verify_platform(platform, lock)
        print(problems[0] if problems else f'{platform}: ok')


# ---------------------------------------------------------------- package


def cmd_package(args) -> None:
    """Write reproducible per-platform archives from the official ZIP."""
    lock = load_lock()
    source_path = Path(args.zip).expanduser()
    check_archive(source_path, lock, args.sha256)
    out = Path(args.out).expanduser()
    out.mkdir(parents=True, exist_ok=True)
    source = ZipSource(source_path)
    try:
        for platform in ('android', 'ios'):
            name = lock['archives'][platform]['name']
            target = out / name
            with tempfile.TemporaryDirectory(prefix='discord-sdk-') as scratch:
                with zipfile.ZipFile(target, 'w', zipfile.ZIP_STORED) as archive:
                    for member in platform_members(lock, platform):
                        local = Path(scratch) / 'member'
                        source.read_to(member, local)
                        expected = lock['files'].get(member)
                        if expected and sha256_file(local) != expected:
                            raise SdkError(f'{member} does not match the pinned SHA-256')
                        info = zipfile.ZipInfo(member, FIXED_TIME)
                        info.external_attr = (stat.S_IFREG | 0o644) << 16
                        info.create_system = 3
                        with open(local, 'rb') as handle:
                            archive.writestr(info, handle.read(), zipfile.ZIP_STORED)
            digest = sha256_file(target)
            print(f'{name}  {target.stat().st_size} bytes  sha256={digest}')
            pinned = lock['archives'][platform].get('sha256')
            if pinned and pinned != digest:
                print(f'  note: differs from sdk.lock.json ({pinned})', file=sys.stderr)
    finally:
        source.close()


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    sub = parser.add_subparsers(dest='command', required=True)

    install = sub.add_parser('install', help='install the SDK into the plugin')
    install.add_argument('--platform', choices=('android', 'ios', 'all'), default='all')
    install.add_argument('--zip', help='official SDK ZIP or a platform archive')
    install.add_argument('--dir', help='extracted SDK directory')
    install.add_argument('--sha256', help='expected archive SHA-256 (re-packaged archives)')
    install.set_defaults(func=cmd_install)

    verify = sub.add_parser('verify', help='check installed files against sdk.lock.json')
    verify.add_argument('--platform', choices=('android', 'ios', 'all'), default='all')
    verify.set_defaults(func=cmd_verify)

    status = sub.add_parser('status', help='show what is installed')
    status.set_defaults(func=cmd_status)

    package = sub.add_parser('package', help='split the official ZIP per platform')
    package.add_argument('--zip', required=True, help='official DiscordSocialSdk-<version>.zip')
    package.add_argument('--out', required=True, help='output directory')
    package.add_argument('--sha256', help='expected SHA-256 if not pinned')
    package.set_defaults(func=cmd_package)

    args = parser.parse_args(argv)
    try:
        args.func(args)
    except SdkError as error:
        print(f'error: {error}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
