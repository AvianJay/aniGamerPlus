"""flutter_app/tool/discord_social_sdk.py: provisioning of the proprietary SDK.

Uses a fake SDK archive with the official layout; the real binaries are never
needed (or allowed) in this repository.
"""
import hashlib
import importlib.util
import io
import json
import os
import stat
import urllib.error
import zipfile
from pathlib import Path

import pytest

TOOL = Path(__file__).resolve().parents[1] / 'flutter_app' / 'tool' / 'discord_social_sdk.py'
SECRET_URL = 'https://downloads.example.invalid/very-secret-token/sdk-android.zip'

PAYLOAD = {
    'discord_social_sdk/License-Notices.txt': b'notices',
    'discord_social_sdk/lib/release/discord_partner_sdk.aar': b'fake aar' * 100,
    'discord_social_sdk/lib/release/discord_partner_sdk.xcframework/Info.plist': b'plist',
    'discord_social_sdk/lib/release/discord_partner_sdk.xcframework/ios-arm64/'
    'discord_partner_sdk.framework/discord_partner_sdk': b'macho' * 50,
    'discord_social_sdk/lib/release/discord_partner_sdk.xcframework/ios-arm64/'
    'discord_partner_sdk.framework/Headers/discordpp.h': b'// header',
}
NOISE = {
    'discord_social_sdk/lib/debug/discord_partner_sdk.aar': b'debug build',
    'discord_social_sdk/bin/release/discord_partner_sdk.dll': b'windows',
}


def sha(data):
    return hashlib.sha256(data).hexdigest()


def write_zip(path, members, symlinks=()):
    with zipfile.ZipFile(path, 'w') as archive:
        for name, data in members.items():
            archive.writestr(name, data)
        for name, target in symlinks:
            info = zipfile.ZipInfo(name)
            info.external_attr = (stat.S_IFLNK | 0o777) << 16
            archive.writestr(info, target)
    return path


@pytest.fixture
def tool(tmp_path, monkeypatch):
    spec = importlib.util.spec_from_file_location('discord_social_sdk_tool', TOOL)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    plugin = tmp_path / 'plugin'
    plugin.mkdir()
    official = write_zip(tmp_path / 'DiscordSocialSdk-9.9.1.zip', {**PAYLOAD, **NOISE},
                         symlinks=[('discord_social_sdk/lib/release/x.framework/Current', 'A')])
    lock = {
        'version': '9.9.1',
        'archives': {
            'original': {'name': official.name, 'sha256': sha(official.read_bytes())},
            'android': {'name': 'discord_social_sdk-9.9.1-android.zip', 'sha256': ''},
            'ios': {'name': 'discord_social_sdk-9.9.1-ios.zip', 'sha256': ''},
        },
        'files': {name: sha(data) for name, data in PAYLOAD.items()},
    }
    (plugin / 'sdk.lock.json').write_text(json.dumps(lock), encoding='utf-8')
    monkeypatch.setattr(module, 'PLUGIN', plugin)
    monkeypatch.setattr(module, 'LOCK_PATH', plugin / 'sdk.lock.json')
    for name in ('ZIP', 'DIR', 'ANDROID_URL', 'ANDROID_SHA256', 'IOS_URL', 'IOS_SHA256',
                 'AUTH_HEADER'):
        monkeypatch.delenv(f'DISCORD_SOCIAL_SDK_{name}', raising=False)
    module.official = official
    return module


def installed_aar(tool):
    return (tool.PLUGIN / 'android' / 'third_party' / 'm2' / 'com' / 'discord' / 'socialsdk'
            / 'discord_partner_sdk' / '9.9.1' / 'discord_partner_sdk-9.9.1.aar')


def test_installs_only_needed_files_from_the_official_zip(tool):
    assert tool.main(['install', '--platform', 'all', '--zip', str(tool.official)]) == 0
    aar = installed_aar(tool)
    assert aar.read_bytes() == PAYLOAD['discord_social_sdk/lib/release/discord_partner_sdk.aar']
    pom = aar.with_suffix('.pom').read_text(encoding='utf-8')
    assert '<artifactId>discord_partner_sdk</artifactId>' in pom
    framework = tool.PLUGIN / 'ios' / 'Frameworks' / 'discord_partner_sdk.xcframework'
    assert (framework / 'ios-arm64' / 'discord_partner_sdk.framework' / 'discord_partner_sdk').is_file()
    assert (tool.PLUGIN / 'ios' / 'Frameworks' / 'License-Notices.txt').read_bytes() == b'notices'
    every = [p.name for p in tool.PLUGIN.rglob('*') if p.is_file()]
    assert 'discord_partner_sdk.dll' not in every
    assert sum(1 for p in tool.PLUGIN.rglob('*.aar')) == 1  # no debug AAR
    assert tool.main(['verify']) == 0


def test_tampered_installation_fails_verification(tool, capsys):
    tool.main(['install', '--platform', 'android', '--zip', str(tool.official)])
    installed_aar(tool).write_bytes(b'not the pinned SDK')
    assert tool.main(['verify', '--platform', 'android']) == 1
    assert 'does not match sdk.lock.json' in capsys.readouterr().err
    assert tool.main(['verify', '--platform', 'ios']) == 1  # never installed


def test_unpinned_archive_is_rejected_before_extraction(tool, tmp_path, capsys):
    other = write_zip(tmp_path / 'other.zip', PAYLOAD)
    other.write_bytes(other.read_bytes() + b'\0')  # same files, different archive bytes
    assert tool.main(['install', '--platform', 'android', '--zip', str(other)]) == 1
    assert 'not pinned' in capsys.readouterr().err
    assert not (tool.PLUGIN / 'android').exists()
    # An explicitly trusted checksum works, and the payload pins still apply.
    digest = sha(other.read_bytes())
    assert tool.main(['install', '--platform', 'android', '--zip', str(other),
                      '--sha256', digest]) == 0


def test_payload_must_match_the_pins(tool, tmp_path, capsys):
    bad = dict(PAYLOAD)
    bad['discord_social_sdk/lib/release/discord_partner_sdk.aar'] = b'evil'
    archive = write_zip(tmp_path / 'bad.zip', bad)
    digest = sha(archive.read_bytes())
    assert tool.main(['install', '--platform', 'android', '--zip', str(archive),
                      '--sha256', digest]) == 1
    assert 'does not match the pinned SHA-256' in capsys.readouterr().err
    assert not installed_aar(tool).exists()


def test_path_traversal_is_rejected(tool, tmp_path, capsys):
    archive = write_zip(tmp_path / 'evil.zip', {**PAYLOAD, '../../escape.txt': b'x'})
    assert tool.main(['install', '--zip', str(archive), '--sha256',
                      sha(archive.read_bytes())]) == 1
    assert 'unsafe path' in capsys.readouterr().err
    assert not (tmp_path.parent / 'escape.txt').exists()


def test_package_is_reproducible_and_installable(tool, tmp_path, capsys):
    first, second = tmp_path / 'one', tmp_path / 'two'
    assert tool.main(['package', '--zip', str(tool.official), '--out', str(first)]) == 0
    assert tool.main(['package', '--zip', str(tool.official), '--out', str(second)]) == 0
    for name in ('discord_social_sdk-9.9.1-android.zip', 'discord_social_sdk-9.9.1-ios.zip'):
        assert (first / name).read_bytes() == (second / name).read_bytes()
    android = first / 'discord_social_sdk-9.9.1-android.zip'
    names = zipfile.ZipFile(android).namelist()
    assert names == ['discord_social_sdk/License-Notices.txt',
                     'discord_social_sdk/lib/release/discord_partner_sdk.aar']
    assert tool.main(['install', '--platform', 'android', '--zip', str(android),
                      '--sha256', sha(android.read_bytes())]) == 0


def test_extracted_directory_source(tool, tmp_path):
    root = tmp_path / 'extracted'
    for name, data in PAYLOAD.items():
        path = root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
    assert tool.main(['install', '--dir', str(root)]) == 0
    assert tool.main(['install', '--dir', str(root / 'discord_social_sdk')]) == 0


def test_download_requires_https_and_checksum_and_never_prints_the_url(
        tool, tmp_path, monkeypatch, capsys):
    monkeypatch.setenv('DISCORD_SOCIAL_SDK_ANDROID_URL', SECRET_URL.replace('https', 'http'))
    monkeypatch.setenv('DISCORD_SOCIAL_SDK_ANDROID_SHA256', 'a' * 64)
    assert tool.main(['install', '--platform', 'android']) == 1
    monkeypatch.setenv('DISCORD_SOCIAL_SDK_ANDROID_URL', SECRET_URL)
    monkeypatch.setenv('DISCORD_SOCIAL_SDK_ANDROID_SHA256', '')
    assert tool.main(['install', '--platform', 'android']) == 1

    def refuse(request, timeout):
        assert request.get_header('Authorization') == 'Bearer hidden'
        raise urllib.error.HTTPError(request.full_url, 403, 'Forbidden', {}, None)

    monkeypatch.setenv('DISCORD_SOCIAL_SDK_ANDROID_SHA256', 'a' * 64)
    monkeypatch.setenv('DISCORD_SOCIAL_SDK_AUTH_HEADER', 'Authorization: Bearer hidden')
    monkeypatch.setattr(tool.urllib.request, 'urlopen', refuse)
    assert tool.main(['install', '--platform', 'android']) == 1
    output = capsys.readouterr()
    for secret in ('very-secret-token', 'example.invalid', 'hidden'):
        assert secret not in output.out + output.err
    assert 'HTTP 403' in output.err


def test_download_checksum_is_verified_before_extraction(tool, monkeypatch, capsys):
    android = tool.PLUGIN.parent / 'pkg'
    tool.main(['package', '--zip', str(tool.official), '--out', str(android)])
    body = (android / 'discord_social_sdk-9.9.1-android.zip').read_bytes()

    class Response(io.BytesIO):
        def __enter__(self):
            return self

        def __exit__(self, *args):
            return False

    monkeypatch.setattr(tool.urllib.request, 'urlopen', lambda request, timeout: Response(body))
    monkeypatch.setenv('DISCORD_SOCIAL_SDK_ANDROID_URL', SECRET_URL)
    monkeypatch.setenv('DISCORD_SOCIAL_SDK_ANDROID_SHA256', 'b' * 64)
    assert tool.main(['install', '--platform', 'android']) == 1
    assert 'does not match the expected value' in capsys.readouterr().err
    assert not installed_aar(tool).exists()
    monkeypatch.setenv('DISCORD_SOCIAL_SDK_ANDROID_SHA256', sha(body))
    assert tool.main(['install', '--platform', 'android']) == 0
    assert installed_aar(tool).is_file()


def test_missing_configuration_explains_what_to_set(tool, capsys):
    assert tool.main(['install', '--platform', 'ios']) == 1
    error = capsys.readouterr().err
    assert 'DISCORD_SOCIAL_SDK_IOS_URL' in error
    assert 'DISCORD_SOCIAL_SDK_ZIP' in error


def test_real_lock_file_pins_version_and_platform_archives():
    lock = json.loads((TOOL.parents[1] / 'packages' / 'discord_social_sdk' / 'sdk.lock.json')
                      .read_text(encoding='utf-8'))
    assert lock['version'] == '1.11.24259'
    for key in ('original', 'android', 'ios'):
        assert len(lock['archives'][key]['sha256']) == 64
    assert 'discord_social_sdk/lib/release/discord_partner_sdk.aar' in lock['files']
    assert any(name.endswith('ios-arm64/discord_partner_sdk.framework/discord_partner_sdk')
               for name in lock['files'])
    assert all(len(value) == 64 for value in lock['files'].values())
