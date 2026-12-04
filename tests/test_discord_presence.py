"""Retired encrypted Discord user-token sync: migration and endpoint behaviour.

The Flutter app now uses the official Discord Social SDK (OAuth2 tokens stay on
the device). Ciphertext that older app versions stored on the server can never
be decrypted or converted by the server, so it is purged on load and the old
endpoint answers 410 Gone.
"""
import base64
import copy
import json

import pytest
from fastapi.testclient import TestClient
from starlette.requests import Request

import Dashboard.Server as server


def legacy_envelope():
    b64 = lambda length: base64.b64encode(b'x' * length).decode('ascii')
    return {'v': 1, 'kdf': 'pbkdf2-sha256', 'iterations': 600000,
            'salt': b64(16), 'nonce': b64(12), 'ciphertext': b64(100), 'mac': b64(16)}


def settings():
    return {'dashboard': {'user_control': {
        'enabled': True, 'allow_register': False, 'default_user': []}}}


@pytest.fixture
def stored(tmp_path, monkeypatch):
    """Real userdata.json persistence seeded with legacy ciphertext."""
    current = settings()
    path = tmp_path / 'userdata.json'
    monkeypatch.setattr(server, 'userdata_path', str(path))
    monkeypatch.setattr(server.Config, 'read_settings', lambda *a, **k: current)
    monkeypatch.setattr(server, '_get_current_settings', lambda: current)
    users = [
        {'username': 'alice', 'password_hash': server._hash_password('alicepw1'),
         'token': 'alice-session', 'videotimes': {'1': 10}, 'role': 'user',
         'discord_presence': legacy_envelope()},
        {'username': 'bob', 'password_hash': server._hash_password('bobpw123'),
         'token': 'bob-session', 'videotimes': {}, 'role': 'admin'},
    ]
    path.write_text(json.dumps({'users': users}), encoding='utf-8')
    return path


def test_legacy_ciphertext_is_purged_on_first_load_and_persisted(stored):
    data = server.load_user_data()
    assert all('discord_presence' not in user for user in data['users'])
    on_disk = json.loads(stored.read_text(encoding='utf-8'))
    assert all('discord_presence' not in user for user in on_disk['users'])
    alice = next(u for u in on_disk['users'] if u['username'] == 'alice')
    # Nothing else about the account changes.
    assert alice['token'] == 'alice-session'
    assert alice['videotimes'] == {'1': 10}
    assert server._verify_password(alice, 'alicepw1')
    before = stored.read_text(encoding='utf-8')
    server.load_user_data()
    assert stored.read_text(encoding='utf-8') == before


def test_purged_field_never_reaches_account_responses(stored):
    client = TestClient(server.app)
    client.cookies.set('token', 'alice-session')
    info = client.post('/userinfo', json={'action': 'get'}).json()
    assert info['username'] == 'alice'
    assert 'discord_presence' not in info
    client.cookies.set('token', 'bob-session')
    listing = client.get('/usermanage', params={'format': 'json'}).json()
    assert all('discord_presence' not in user for user in listing['users'])


@pytest.mark.parametrize('method', ['get', 'put', 'delete'])
def test_retired_endpoint_answers_gone_without_reading_the_body(stored, monkeypatch, method):
    async def forbidden_parse(self):
        raise AssertionError('request body parsed')
    monkeypatch.setattr(Request, 'json', forbidden_parse)
    client = TestClient(server.app)
    for cookie in (None, 'alice-session'):
        client.cookies.clear()
        if cookie:
            client.cookies.set('token', cookie)
        kwargs = {'json': legacy_envelope()} if method == 'put' else {}
        result = getattr(client, method)('/user/discord', **kwargs)
        assert result.status_code == 410
        assert result.headers['cache-control'] == 'no-store'
        assert '官方授權' in result.json()['message']
    # A late upload from an old app version is not stored either.
    assert all('discord_presence' not in user
               for user in server.load_user_data()['users'])


def test_normalization_drops_the_field_from_any_record():
    user = {'username': 'carol', 'password_hash': 'x', 'token': 't', 'videotimes': {},
            'role': 'user', 'discord_presence': {'anything': True}}
    normalized, changed = server._normalize_user(copy.deepcopy(user))
    assert changed is True
    assert 'discord_presence' not in normalized
    again, changed = server._normalize_user(normalized)
    assert changed is False
    assert again == normalized
